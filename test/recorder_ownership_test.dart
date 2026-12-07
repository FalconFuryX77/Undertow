// The hidden recorder belongs to the vault that was open last.
//
// A fake recorder stands in for the Android service: it keeps the armed
// key, a recording in progress and the staged files, and "opens" a staged
// file only for the key pair it was sealed to.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/recorder/vault_recorder.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'support/pins.dart';

class FakeRecorder {
  Uint8List? armedKey;
  Uint8List? recordingKey;
  Map<String, Object?>? armArgs;
  int pairs = 0;

  /// Staged files: id → the public key each is sealed to.
  final Map<String, Uint8List> staged = {};
  final List<String> calls = [];

  /// Answers `owner` from the public keys, as Android does for v2 files.
  /// Off, it answers nothing (as an Android build without it would).
  bool answersOwner = false;

  /// Every private key sent with `open`, by staged file id.
  final Map<String, List<String>> privateKeysSent = {};

  static String id(Uint8List pub) => pub.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  Future<Object?> handle(MethodCall call) async {
    calls.add(call.method);
    final a = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
    switch (call.method) {
      case 'status':
        return {
          'armed': armedKey != null,
          'recording': recordingKey != null,
          'startedAt': 0,
          'triggers': 0,
          'armedKey': armedKey == null ? null : await VaultRecorder.keyId(armedKey!),
          'recordingKey': recordingKey == null ? null : await VaultRecorder.keyId(recordingKey!),
        };
      case 'keyPair':
        pairs++;
        final pub = Uint8List.fromList(utf8.encode('pub-$pairs'.padRight(16, '.')));
        return {'pub': pub, 'priv': Uint8List.fromList(utf8.encode('priv-$pairs'))};
      case 'arm':
        armedKey = a['key'] as Uint8List;
        armArgs = a;
        return null;
      case 'disarm':
        // As on the phone: disarming does not end a recording in progress.
        armedKey = null;
        return null;
      case 'stop':
        await stop();
        return null;
      case 'pending':
        return [
          for (final e in staged.keys) {'id': e, 'size': 10, 'modified': 0},
        ];
      case 'owner':
        if (!answersOwner) return null;
        final pubs = (a['pubs'] as List).cast<Uint8List>();
        final i = pubs.indexWhere((p) => _same(staged[a['id']], p));
        return i >= 0 ? i : VaultRecorder.ownerNone;
      case 'open':
        privateKeysSent.putIfAbsent(a['id'] as String, () => []).add(utf8.decode(a['key'] as Uint8List));
        if (!_same(staged[a['id']], a['pub'] as Uint8List)) return null;
        return {
          'data': Uint8List.fromList(utf8.encode('audio of ${a['id']}')),
          'ext': 'm4a',
          'startedAt': DateTime(2026, 12, 5, 14, 3).millisecondsSinceEpoch,
          'durationMs': 4000,
          'complete': true,
        };
      case 'discard':
        staged.remove(a['id']);
        return null;
    }
    return null;
  }

  Future<void> stop() async {
    final k = recordingKey;
    if (k == null) return;
    staged['rec-${staged.length + 1}'] = k;
    recordingKey = null;
  }

  static bool _same(Uint8List? a, Uint8List b) => a != null && a.length == b.length && id(a) == id(b);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const realPin = '482913', decoyPin = '111222', duressPin = '999000';
  late Directory tmp;
  late VaultService vault;
  late VaultProvider provider;
  late FakeRecorder rec;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('recorder_ownership');
    vault = VaultService(
      crypto: VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
    );
    provider = VaultProvider(vaultService: vault);
    rec = FakeRecorder();
    VaultRecorder.debugAvailable = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('app.vault/recorder'), rec.handle);
    final s = await vault.create(pin: pb(realPin), initialChunks: 48);
    await s.createDecoy(pin: pb(decoyPin));
    await s.setDuressPin(pb(duressPin));
    await vault.lock();
  });

  tearDown(() async {
    VaultRecorder.debugAvailable = null;
    await vault.lock();
    provider.dispose();
    await tmp.delete(recursive: true);
  });

  /// What the hidden recorder screen does when its switch is turned on.
  Future<void> armFromScreen(VaultSession s) async {
    await VaultRecorder.arm(await RecordingKeys.publicKey(s), trigger: const TriggerSettings(button: 1, presses: 4));
    await const TriggerSettings(button: 1, presses: 4).save(s);
    await s.putExtra(RecordingKeys.armedKey, true);
  }

  Future<VaultSession> open(String pin) async {
    final s = (await vault.unlockWithPin(pb(pin)))!;
    await provider.claimRecorder();
    return s;
  }

  test('opening another vault switches the recorder off; opening its own switches it back on', () async {
    var s = await open(realPin);
    await armFromScreen(s);
    final realKey = rec.armedKey!;
    await vault.lock();
    expect(rec.armedKey, isNotNull, reason: 'it must stay armed while its own vault is locked');

    // The decoy is opened (shown to someone): nothing stays armed for the
    // vault above it.
    final d = await open(decoyPin);
    expect(rec.armedKey, isNull, reason: 'the recorder was left armed for another vault');
    expect(RecordingKeys.wantsArmed(d), isFalse);
    await vault.lock();
    expect(rec.armedKey, isNull);

    // Its own vault again: armed again, by itself, with its own settings.
    s = await open(realPin);
    expect(rec.armedKey, isNotNull, reason: 'its own vault did not switch it back on');
    expect(FakeRecorder.id(rec.armedKey!), FakeRecorder.id(realKey));
    expect(rec.armArgs!['button'], 1);
    expect(rec.armArgs!['presses'], 4);

    // Switched off by hand in its own vault: it stays off.
    await VaultRecorder.disarm();
    await s.putExtra(RecordingKeys.armedKey, null);
    await vault.lock();
    await open(realPin);
    expect(rec.armedKey, isNull);
  });

  test('a recording running for another vault is stopped and kept, never opened or deleted', () async {
    final s = await open(realPin);
    await armFromScreen(s);
    rec.recordingKey = rec.armedKey; // started with the volume keys, screen off
    await vault.lock();

    await open(decoyPin);
    expect(rec.recordingKey, isNull, reason: 'a recording went on for another vault');
    expect(rec.staged.length, 1, reason: 'what was recorded must be kept');
    expect(await provider.importRecordings(), 0);
    expect(rec.staged.length, 1, reason: 'the decoy deleted a recording it cannot read');
    await vault.lock();

    // Its own vault collects it, and names it as captured while locked.
    final again = await open(realPin);
    expect(await provider.importRecordings(), 1);
    expect(rec.staged, isEmpty);
    final item = again.entries.single.item;
    expect(item.title, contains(VaultProvider.whileLocked));
    expect(item.tags, contains(VaultProvider.whileLockedTag));
  });

  test('a recording the open vault started itself is not marked as captured while locked', () async {
    final s = await open(realPin);
    rec.staged['mine'] = await RecordingKeys.publicKey(s);
    expect(await provider.importRecordings(startedHere: true), 1);
    final item = s.entries.single.item;
    expect(item.title, isNot(contains(VaultProvider.whileLocked)));
    expect(item.tags, isNot(contains(VaultProvider.whileLockedTag)));
  });

  test('after a duress PIN, what the destroyed vault left staged is shredded, and nothing is armed', () async {
    final s = await open(realPin);
    await armFromScreen(s);
    rec.staged['evidence-1'] = rec.armedKey!;
    rec.staged['evidence-2'] = rec.armedKey!;
    await vault.lock();

    final d = await open(duressPin);
    expect(d.openedByDuress, isTrue);
    expect(rec.armedKey, isNull);
    expect(rec.staged, isEmpty, reason: 'sealed recordings nobody can open still point at the vault that is gone');
    expect(await vault.unlockWithPin(pb(realPin)), isNull, reason: 'the duress PIN must have destroyed the real vault');
  });

  test('a plain decoy unlock never shreds; a duress unlock keeps what the surviving vault can read', () async {
    final s = await open(realPin);
    rec.staged['real-1'] = await RecordingKeys.publicKey(s);
    await vault.lock();
    var d = await open(decoyPin);
    expect(d.openedByDuress, isFalse);
    final decoyKey = await RecordingKeys.publicKey(d);
    rec.staged['decoy-1'] = decoyKey;
    await vault.lock();
    expect(rec.staged.keys, containsAll(['real-1', 'decoy-1']));

    d = await open(duressPin);
    expect(rec.staged.keys, ['decoy-1']);
  });

  test('a private key goes to Android only for the staged file it opens', () async {
    final s = await open(realPin);
    rec.staged['mine'] = await RecordingKeys.publicKey(s);
    await vault.lock();
    final d = await open(decoyPin);
    rec.staged['decoys'] = await RecordingKeys.publicKey(d);
    await vault.lock();

    rec.answersOwner = true;
    rec.privateKeysSent.clear();
    await open(realPin);
    expect(await provider.importRecordings(), 1);
    expect(rec.privateKeysSent.keys, ['mine'], reason: "no private key was to go with another vault's file");
    expect(rec.privateKeysSent['mine'], hasLength(1), reason: 'only the pair the file is sealed to');
    expect(rec.staged.keys, ['decoys'], reason: "the other vault's file is left where it is");
  });
}
