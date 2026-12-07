import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'crypto_primitives.dart';

/// Binds key derivation to this physical device.
///
/// Two keys in the Android Keystore, both non-exportable:
///
///  * [bind]: one HMAC-SHA256 under the key `db0`, made by every version
///    since v1 (TEE or StrongBox, usable whenever the app runs). PIN slots
///    written before v3.4 depend on it, and the rollback guard uses it.
///  * [chain]: HMAC-SHA256 under the key `db1`, applied [rounds] times in a
///    row, each round on the previous round's output. Every round is a
///    separate operation inside the phone's secure hardware, so the chain
///    can't be done faster anywhere else, and can't be done at all off the
///    phone. On Android 15 and later `db1` works only while the phone is
///    unlocked. PIN slots written since v3.4 depend on it (see
///    [HardwareCost]).
abstract class DeviceBinding {
  Future<Uint8List> bind(Uint8List input);

  /// [rounds] sequential HMACs under the second hardware key.
  Future<Uint8List> chain(Uint8List input, int rounds);

  /// What one round of [chain] costs on this phone (measured now).
  Future<Duration> measureRound();

  /// Whether the keys a vault depends on exist (Stage 4d). Makes none. A
  /// container with no such key is an erased one (see VaultState).
  Future<bool> keysPresent();
}

/// How many rounds of [DeviceBinding.chain] a PIN guess costs: about
/// [target] on the phone that writes the container, never fewer than
/// [minRounds] or more than [maxRounds]. Chosen once, when the container
/// is created or first opened by v3.4, and stored in it (it can't change
/// afterwards without every PIN being entered again).
class HardwareCost {
  HardwareCost._();

  static const Duration target = Duration(seconds: 1);

  /// Even if one round is very slow (StrongBox on some phones), a guess
  /// costs at least this many hardware operations.
  static const int minRounds = 8;

  /// Bounds the unlock time if the measurement came out far too fast.
  static const int maxRounds = 20000;

  static int roundsFor(Duration perRound) {
    final us = perRound.inMicroseconds;
    if (us <= 0) return maxRounds;
    final n = (target.inMicroseconds / us).round();
    return n.clamp(minRounds, maxRounds);
  }
}

/// The phone's keystore did not do what was asked (refused, failed to make
/// a key, or answered nothing usable). Says nothing about the PIN: it must
/// never be counted as a wrong guess.
class KeystoreUnavailableException implements Exception {
  final Object? cause;
  KeystoreUnavailableException([this.cause]);
  @override
  String toString() => 'KeystoreUnavailableException: $cause';
}

const _channel = MethodChannel('app.vault/keys');

class AndroidDeviceBinding implements DeviceBinding {
  /// One keystore call: any failure becomes [KeystoreUnavailableException].
  static Future<T> _call<T>(String method, Map<String, Object?> args, bool Function(T?) ok) async {
    final T? out;
    try {
      out = await _channel.invokeMethod<T>(method, args);
    } on PlatformException catch (e) {
      throw KeystoreUnavailableException('${e.code}: ${e.message}');
    } on MissingPluginException catch (e) {
      throw KeystoreUnavailableException(e);
    }
    if (!ok(out)) throw KeystoreUnavailableException('$method gave no usable answer');
    return out as T;
  }

  @override
  Future<Uint8List> bind(Uint8List input) async {
    final out = await _call<Uint8List>('deviceHmac', {'data': input}, (o) => o != null && o.length == 32);
    // Channel results are read-only views; copy so callers can wipe them.
    return Uint8List.fromList(out);
  }

  @override
  Future<Uint8List> chain(Uint8List input, int rounds) async {
    if (rounds < 1) throw ArgumentError.value(rounds, 'rounds');
    final out = await _call<Uint8List>('hwChain', {'data': input, 'rounds': rounds}, (o) => o != null && o.length == 32);
    return Uint8List.fromList(out);
  }

  @override
  Future<Duration> measureRound() async {
    final ns = await _call<int>('hwMeasure', {}, (o) => o != null && o > 0);
    return Duration(microseconds: (ns / 1000).ceil());
  }

  @override
  Future<bool> keysPresent() => _call<bool>('keysPresent', {}, (o) => o != null);
}

/// Fallback for platforms without a native implementation (desktop,
/// tests). The secret lives in the platform secure storage, which is
/// weaker than a hardware-bound key but still not inside the container.
class SoftwareDeviceBinding implements DeviceBinding {
  static const _storageKey = 'db_k';
  final FlutterSecureStorage _storage;
  Uint8List? _secret;
  Uint8List? _chainKey;
  SoftwareDeviceBinding({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  Future<Uint8List> _key() async {
    if (_secret == null) {
      final stored = await _storage.read(key: _storageKey);
      if (stored != null) {
        _secret = base64Decode(stored);
      } else {
        _secret = CryptoPrimitives.randomBytes(32);
        await _storage.write(key: _storageKey, value: base64Encode(_secret!));
      }
    }
    return _secret!;
  }

  @override
  Future<Uint8List> bind(Uint8List input) async => CryptoPrimitives.hmacSha256(await _key(), input);

  @override
  Future<Uint8List> chain(Uint8List input, int rounds) async {
    _chainKey ??= await CryptoPrimitives.hmacSha256(await _key(), utf8.encode('db1'));
    return _softChain(_chainKey!, input, rounds);
  }

  @override
  Future<Duration> measureRound() async {
    final sw = Stopwatch()..start();
    await chain(Uint8List(32), 64);
    return Duration(microseconds: (sw.elapsedMicroseconds / 64).ceil());
  }

  @override
  Future<bool> keysPresent() async => _secret != null || await _storage.read(key: _storageKey) != null;
}

Future<Uint8List> _softChain(Uint8List key, Uint8List input, int rounds) async {
  if (rounds < 1) throw ArgumentError.value(rounds, 'rounds');
  var x = Uint8List.fromList(input);
  for (var i = 0; i < rounds; i++) {
    final next = await CryptoPrimitives.hmacSha256(key, x);
    CryptoPrimitives.wipe(x);
    x = next;
  }
  return x;
}

/// Deterministic in-memory binding for tests.
///
/// [perRound] is what [measureRound] reports, so a container made with it
/// gets `HardwareCost.roundsFor(perRound)` rounds (8 by default, to keep
/// tests fast). [rounds] records the length of every [chain] call, so tests
/// can check what a PIN guess cost.
class FixedDeviceBinding implements DeviceBinding {
  final Uint8List secret;
  final Duration perRound;
  final List<int> rounds = [];
  FixedDeviceBinding([Uint8List? secret, this.perRound = const Duration(milliseconds: 125)])
    : secret = secret ?? Uint8List(32);

  @override
  Future<Uint8List> bind(Uint8List input) {
    present = true; // as the keystore makes a key on first use
    return CryptoPrimitives.hmacSha256(secret, input);
  }

  @override
  Future<Uint8List> chain(Uint8List input, int n) async {
    present = true;
    rounds.add(n);
    final key = await CryptoPrimitives.hmacSha256(secret, utf8.encode('db1'));
    try {
      return await _softChain(key, input, n);
    } finally {
      CryptoPrimitives.wipe(key);
    }
  }

  @override
  Future<Duration> measureRound() async => perRound;

  /// Whether its "hardware keys" exist ([forget] deletes them).
  bool present = true;

  /// As the eraser deletes the phone's keys: a new secret from now on, so
  /// nothing made with the old one opens.
  void forget() {
    present = false;
    final r = CryptoPrimitives.randomBytes(secret.length);
    secret.setRange(0, secret.length, r);
  }

  @override
  Future<bool> keysPresent() async => present;
}

DeviceBinding defaultDeviceBinding() =>
    Platform.isAndroid ? AndroidDeviceBinding() : SoftwareDeviceBinding();
