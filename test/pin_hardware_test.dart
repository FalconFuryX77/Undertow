import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/pin_policy.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'support/pins.dart';

/// Stage 3b: every PIN guess costs a chain of hardware operations (T5, P6),
/// and containers written by v3.3/v3.4 still open and are upgraded in place.
///
/// The fixtures were written by the code before this change:
///   test/fixtures/container/v1.bin   (format 1, see README there)
///   test/fixtures/container/v34.bin  (v3.4 at 0408d37: real vault, decoy,
///                                     duress PIN; see README there)

/// The same keys as `FixedDeviceBinding()`, but measuring fails (a keystore
/// that refuses for a moment).
class _RefusingMeasure extends FixedDeviceBinding {
  @override
  Future<Duration> measureRound() async => throw Exception('keystore busy');
}

/// The same keys as `FixedDeviceBinding()`, but the second hardware key
/// (`db1`) fails: a keystore that refuses it, or can't make it.
class _ChainFails extends FixedDeviceBinding {
  @override
  Future<Uint8List> chain(Uint8List input, int n) async => throw KeystoreUnavailableException('db1 refused');
}

/// db1 refuses its first use, then works.
class _ChainFailsOnce extends FixedDeviceBinding {
  bool _failed = false;
  @override
  Future<Uint8List> chain(Uint8List input, int n) async {
    if (!_failed) {
      _failed = true;
      throw KeystoreUnavailableException('db1 busy');
    }
    return super.chain(input, n);
  }
}

VaultItem _meta(String id) => VaultItem(
      id: id,
      title: '$id.bin',
      category: VaultCategory.document,
      mimeType: 'application/octet-stream',
      fileSizeBytes: 0,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );

void main() {
  late Directory tmp;
  late File file;
  late FixedDeviceBinding binding;
  late VaultCrypto crypto;

  /// How the code before this change wrote containers (one HMAC, no
  /// hardware-cost slot), on the same "phone".
  late VaultCrypto oldCode;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('pin_hw');
    file = File('${tmp.path}/c.bin');
    binding = FixedDeviceBinding();
    crypto = VaultCrypto(binding: binding, pinParams: KdfParams.testing, growChunks: 8);
    oldCode = VaultCrypto(binding: binding, pinParams: KdfParams.testing, growChunks: 8, minPinLength: 1, legacyWrites: true);
  });

  tearDown(() async {
    VaultSession.debugCrashAfter = null;
    await tmp.delete(recursive: true);
  });

  Future<void> fixture(String name) => File('test/fixtures/container/$name').copy(file.path);

  Future<VaultSession?> open(String pin, {VaultCrypto? using}) => VaultContainer(file, using ?? crypto).unlockWithPin(pb(pin));

  /// Opens and closes again: null if [pin] opened nothing, else whether the
  /// slot was written again at that unlock.
  Future<bool?> tryPin(String pin) async {
    final s = await open(pin);
    if (s == null) return null;
    final rewritten = s.pinSlotRewritten;
    await s.close();
    return rewritten;
  }

  group('the hardware cost', () {
    test('rounds come from the measured cost of one round, within bounds', () {
      expect(HardwareCost.roundsFor(const Duration(milliseconds: 10)), 100);
      expect(HardwareCost.roundsFor(const Duration(microseconds: 1)), HardwareCost.maxRounds);
      expect(HardwareCost.roundsFor(Duration.zero), HardwareCost.maxRounds);
      expect(HardwareCost.roundsFor(const Duration(seconds: 3)), HardwareCost.minRounds);
      expect(HardwareCost.roundsFor(const Duration(milliseconds: 125)), 8);
    });

    test('a new container is measured once and every guess, right or wrong, runs the whole chain', () async {
      final b = FixedDeviceBinding(null, const Duration(milliseconds: 20)); // 50 rounds
      final c = VaultCrypto(binding: b, pinParams: KdfParams.testing, growChunks: 8);
      final s = await VaultContainer.create(file, c, pin: pb('12345678'), initialChunks: 16);
      expect(s.debugHardwareRounds, 50);
      await s.close();

      for (final (pin, opens) in [('00000000', false), ('12345678', true)]) {
        b.rounds.clear();
        final got = await VaultContainer(file, c).unlockWithPin(pb(pin));
        expect(got != null, opens, reason: pin);
        // One round to read the slot that holds the cost, then the full chain.
        expect(b.rounds, [1, 50], reason: 'the same work for "$pin"');
        await got?.close();
      }
    });

    test('a guess on another phone (another hardware key) opens nothing', () async {
      final s = await VaultContainer.create(file, crypto, pin: pb('12345678'), initialChunks: 16);
      await s.close();
      final elsewhere = VaultCrypto(binding: FixedDeviceBinding(Uint8List.fromList(List.filled(32, 5))), pinParams: KdfParams.testing);
      expect(await VaultContainer(file, elsewhere).unlockWithPin(pb('12345678')), isNull);
    });

    test('the single-HMAC key no longer opens a new PIN slot', () async {
      final s = await VaultContainer.create(file, crypto, pin: pb('12345678'), initialChunks: 16);
      await s.close();
      expect(await open('12345678', using: oldCode), isNull, reason: 'only the chain opens it');
      expect(await tryPin('12345678'), isFalse);
    });
  });

  group('upgrading a container written before v3.4', () {
    test('v3.4 fixture: the real PIN opens it, and it is upgraded in place', () async {
      await fixture('v34.bin');
      binding.rounds.clear();
      final s = (await open('real-pin-34'))!;
      expect(s.pinSlotRewritten, isTrue);
      expect(s.debugHardwareRounds, HardwareCost.roundsFor(binding.perRound));
      final r0 = s.entries.singleWhere((e) => e.item.id == 'r0');
      final bytes = await s.readAll(r0);
      expect(bytes.length, 70000);
      for (var k = 0; k < bytes.length; k++) {
        if (bytes[k] != (k * 3) & 0xff) fail('byte $k changed');
      }
      expect(s.hasDecoy, isTrue);
      expect(s.hasDuressPin, isTrue);
      expect(s.duressPinNeedsRenewal, isTrue, reason: 'its duress slot is still under the old key');
      await s.close();

      final again = (await open('real-pin-34'))!;
      expect(again.pinSlotRewritten, isFalse, reason: 'upgraded once');
      await again.close();
      expect(await open('real-pin-34', using: oldCode), isNull, reason: 'the old, fast key no longer opens it');
    });

    test('v3.4 fixture: the decoy PIN still works after the real vault was upgraded; the duress PIN opens nothing', () async {
      await fixture('v34.bin');
      await (await open('real-pin-34'))!.close();
      final d = (await open('decoy-pin-34'))!;
      expect(d.pinSlotRewritten, isTrue, reason: 'the decoy upgrades its own slot when its PIN is typed');
      expect(d.entries.single.item.id, 'd0');
      await d.close();
      expect(await open('decoy-pin-34', using: oldCode), isNull);

      // The duress PIN (still under the old key) opened the decoy and
      // destroyed the real vault until Stage 4d; now it opens nothing, and
      // the caller erases the phone. The container itself is untouched.
      await expectLater(open('duress-pin-34'), throwsA(isA<DuressPinEntered>()));
      final real = (await open('real-pin-34'))!;
      expect(real.duressNoticeDue, isTrue, reason: 'the vault says once what the duress PIN does now');
      await real.close();
    });

    test('v3.4 fixture: setting the duress PIN again puts it under the new key', () async {
      await fixture('v34.bin');
      final s = (await open('real-pin-34'))!;
      await s.setDuressPin(pb('new-dur-1'));
      expect(s.duressPinNeedsRenewal, isFalse);
      await s.close();
      expect(await open('duress-pin-34'), isNull, reason: 'the old duress PIN was replaced');
      await expectLater(open('new-dur-1'), throwsA(isA<DuressPinEntered>()));
    });

    test('format 1 fixture: opens with its PIN, upgrades, keeps its files', () async {
      await fixture('v1.bin');
      final s = (await open('real-pin-v1'))!;
      expect(s.pinSlotRewritten, isTrue);
      expect(s.entries.map((e) => e.item.id).toSet(), {'r0', 'r1', 'r2', 'r3'});
      await s.close();
      expect(await open('real-pin-v1', using: oldCode), isNull);
      expect(await tryPin('real-pin-v1'), isFalse);
    });

    for (final step in ['hw-slot', 'pending', 'main']) {
      test('a crash after the "$step" step of the upgrade leaves a vault that opens', () async {
        await fixture('v34.bin');
        VaultSession.debugCrashAfter = step;
        await expectLater(open('real-pin-34'), throwsStateError);
        VaultSession.debugCrashAfter = null;
        final s = (await open('real-pin-34'))!;
        expect(s.entries.single.item.id, 'r0');
        await s.close();
        // And it ends upgraded, whichever step the crash hit.
        expect(await open('real-pin-34', using: oldCode), isNull);
        final again = (await open('real-pin-34'))!;
        expect(again.pinSlotRewritten, isFalse);
        await again.close();
      });
    }

    test('if the upgrade can\'t be done (the keystore refuses), the vault still opens and upgrades later', () async {
      await fixture('v34.bin');
      final refusing = VaultCrypto(binding: _RefusingMeasure(), pinParams: KdfParams.testing, growChunks: 8);
      final s = (await VaultContainer(file, refusing).unlockWithPin(pb('real-pin-34')))!;
      expect(s.pinSlotRewritten, isFalse);
      expect(s.entries.single.item.id, 'r0');
      await s.close();
      expect(await tryPin('real-pin-34'), isTrue, reason: 'upgraded at the next unlock');
      expect(await tryPin('real-pin-34'), isFalse);
    });

    test('db1 failing: a vault from before 3.4 still opens, un-upgraded and with no slot written; later it upgrades', () async {
      await fixture('v34.bin');
      final before = await file.readAsBytes();
      final failing = VaultCrypto(binding: _ChainFails(), pinParams: KdfParams.testing, growChunks: 8);
      final s = (await VaultContainer(file, failing).unlockWithPin(pb('real-pin-34')))!;
      expect(s.debugHardwareUnknown, isTrue);
      expect(s.pinSlotRewritten, isFalse);
      expect(s.entries.single.item.id, 'r0');
      await s.close();
      final after = await file.readAsBytes();
      expect(after.sublist(0, ContainerLayout.chunkSize), before.sublist(0, ContainerLayout.chunkSize),
          reason: 'not a byte of the header changed: no hardware-cost slot, no PIN slot written');
      // A wrong PIN can't be told from a PIN under the key that can't be
      // used now: an error, not "no match".
      await expectLater(VaultContainer(file, failing).unlockWithPin(pb('wrong-pin-1')), throwsA(isA<KeystoreUnavailableException>()));
      expect(await tryPin('real-pin-34'), isTrue, reason: 'upgraded once db1 works');
    });

    test('db1 failing only for a moment: an existing hardware-cost slot is never replaced', () async {
      // The real vault is upgraded, its decoy (still under the old key) is not.
      await fixture('v34.bin');
      expect(await tryPin('real-pin-34'), isTrue);
      final header = (await file.readAsBytes()).sublist(0, ContainerLayout.chunkSize);
      // Reading the slot fails, then db1 works again within the same unlock.
      final flaky = VaultCrypto(binding: _ChainFailsOnce(), pinParams: KdfParams.testing, growChunks: 8);
      final d = (await VaultContainer(file, flaky).unlockWithPin(pb('decoy-pin-34')))!;
      expect(d.pinSlotRewritten, isFalse, reason: 'not upgraded while the cost is unknown');
      await d.close();
      expect((await file.readAsBytes()).sublist(0, ContainerLayout.chunkSize), header,
          reason: 'a new hardware-cost slot would have orphaned the real vault');
      expect(await tryPin('real-pin-34'), isFalse, reason: 'the real vault still opens');
      expect(await tryPin('decoy-pin-34'), isTrue);
    });

    test('db1 failing on an upgraded vault: an error, never "wrong PIN"', () async {
      final s = await VaultContainer.create(file, crypto, pin: pb('12345678'), initialChunks: 16);
      await s.close();
      final failing = VaultCrypto(binding: _ChainFails(), pinParams: KdfParams.testing, growChunks: 8);
      for (final pin in ['12345678', '87654321']) {
        await expectLater(VaultContainer(file, failing).unlockWithPin(pb(pin)), throwsA(isA<KeystoreUnavailableException>()), reason: pin);
      }
      expect(await tryPin('12345678'), isFalse, reason: 'nothing was changed by the failed attempts');
    });

    test('a torn write of the PIN slot itself: the pending copy still opens', () async {
      await fixture('v34.bin');
      VaultSession.debugCrashAfter = 'pending';
      await expectLater(open('real-pin-34'), throwsStateError);
      VaultSession.debugCrashAfter = null;
      // Simulate the slot write being cut off half-way: garbage in all four
      // records' main PIN slots.
      final raf = await file.open(mode: FileMode.append);
      for (var r = 0; r < ContainerLayout.recordCount; r++) {
        await raf.setPosition(ContainerLayout.recordOffset(r) + ContainerLayout.pinSlotOffset + 20);
        await raf.writeFrom(List.filled(20, 0x5a));
      }
      await raf.close();
      final s = (await open('real-pin-34'))!;
      expect(s.pinSlotRewritten, isTrue, reason: 'found in the pending position, written properly again');
      await s.close();
      expect(await tryPin('real-pin-34'), isFalse);
    });

    test('a stop code set before the upgrade is still recognised after it', () async {
      final old = await VaultContainer.create(file, oldCode, pin: pb('123456'), initialChunks: 16);
      final tag = await old.stopTag(pb('999999'));
      await old.close();
      await (await open('123456'))!.close(); // upgraded
      final seen = <String>[];
      expect(await VaultContainer(file, crypto).unlockWithPin(pb('999999'), onNoMatch: (t) async => seen.add('$t')), isNull);
      expect(seen, contains('$tag'));
    });
  });

  group('the minimum PIN length', () {
    test('is one constant, 8', () => expect(PinPolicy.minLength, 8));

    test('new PINs shorter than the minimum are refused everywhere; an existing short PIN still opens', () async {
      await expectLater(VaultContainer.create(file, crypto, pin: pb('1234567'), initialChunks: 16), throwsA(isA<PinTooShortException>()));
      // Set up by an older version with a 6-digit PIN.
      final old = await VaultContainer.create(file, oldCode, pin: pb('123456'), initialChunks: 32);
      await old.close();
      final s = (await open('123456'))!;
      expect(s.pinSlotRewritten, isTrue);
      await expectLater(s.changePin(pb('7654321')), throwsA(isA<PinTooShortException>()));
      await expectLater(s.createDecoy(pin: pb('7654321')), throwsA(isA<PinTooShortException>()));
      await s.createDecoy(pin: pb('87654321'));
      await expectLater(s.changeDecoyPin(pb('7654321')), throwsA(isA<PinTooShortException>()));
      await expectLater(s.setDuressPin(pb('7654321')), throwsA(isA<PinTooShortException>()));
      await s.changePin(pb('12345678'));
      await s.close();
      expect(await open('123456'), isNull);
      expect(await tryPin('12345678'), isFalse);
    });
  });

  group('moving a vault to another phone', () {
    test('the new phone measures its own cost; the old phone\'s slot is not used', () async {
      final s = await VaultContainer.create(file, crypto, pin: pb('11112222'), initialChunks: 32);
      await s.importBytes(Uint8List.fromList([1, 2, 3]), _meta('x'));
      final copy = File('${tmp.path}/copy.bin');
      final code = await s.exportForTransfer((offset, slot) async {
        await file.copy(copy.path);
        final raf = await copy.open(mode: FileMode.append);
        await raf.setPosition(offset);
        await raf.writeFrom(slot);
        await raf.close();
      });
      await s.close();

      final otherBinding = FixedDeviceBinding(Uint8List.fromList(List.filled(32, 3)), const Duration(milliseconds: 50));
      final other = VaultCrypto(binding: otherBinding, pinParams: KdfParams.testing, growChunks: 8);
      final dest = File('${tmp.path}/moved.bin');
      await expectLater(
        VaultContainer.completeTransfer(copy, dest, other, code, [pb('1234567')]),
        throwsA(isA<PinTooShortException>()),
      );
      await VaultContainer.completeTransfer(copy, dest, other, code, [pb('33334444')]);
      final moved = (await VaultContainer(dest, other).unlockWithPin(pb('33334444')))!;
      expect(moved.debugHardwareRounds, 20, reason: "measured on the new phone (50 ms a round)");
      expect(moved.pinSlotRewritten, isFalse);
      expect(moved.entries.single.item.id, 'x');
      await moved.close();
      CryptoPrimitives.wipe(code);
    });
  });
}
