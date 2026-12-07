// On-device tests for the vault core with the real native pieces:
// Android Keystore device binding, platform AES-GCM (cryptography_flutter),
// production Argon2id parameters, and real app storage.
//
// Run:  flutter test integration_test/vault_device_test.dart -d <device>
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/services/export_store.dart';
import 'package:gesture_unlock/services/security_channel_service.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/bulk_crypto.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'support/pins.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  const pin = 'device-test-pin-1';
  late Directory dir;

  VaultService newService() => VaultService(storageDir: () async => dir);

  Future<T> timed<T>(String label, Future<T> Function() op) async {
    final sw = Stopwatch()..start();
    final r = await op();
    // ignore: avoid_print
    print('[timing] $label: ${sw.elapsedMilliseconds} ms');
    return r;
  }

  VaultItem meta(String id, String title) => VaultItem(
        id: id,
        title: title,
        category: VaultCategory.document,
        mimeType: 'application/octet-stream',
        fileSizeBytes: 0,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );

  setUp(() async {
    final base = await getTemporaryDirectory();
    dir = await Directory('${base.path}/vault_it_${DateTime.now().microsecondsSinceEpoch}').create(recursive: true);
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  testWidgets('native crypto backend and hardware device binding are active', (tester) async {
    // ignore: avoid_print
    print('[info] Cryptography.instance = ${Cryptography.instance.runtimeType}');
    final binding = AndroidDeviceBinding();
    final a = await binding.bind(Uint8List.fromList([1, 2, 3]));
    final b = await binding.bind(Uint8List.fromList([1, 2, 3]));
    final c = await binding.bind(Uint8List.fromList([1, 2, 4]));
    expect(a.length, 32);
    expect(a, b, reason: 'same input, same hardware key');
    expect(a, isNot(c));
    // ignore: avoid_print
  });

  testWidgets('the slow hardware chain: sequential, deterministic, measured', (tester) async {
    final binding = AndroidDeviceBinding();
    final x = Uint8List.fromList(List.generate(32, (i) => i));
    final one = await binding.chain(Uint8List.fromList(x), 1);
    final two = await binding.chain(Uint8List.fromList(x), 2);
    expect(one.length, 32);
    expect(await binding.chain(Uint8List.fromList(x), 1), one, reason: 'same input, same key');
    expect(await binding.chain(Uint8List.fromList(one), 1), two, reason: 'round 2 runs on round 1');
    expect(one, isNot(await binding.bind(Uint8List.fromList(x))), reason: 'a different key from db0');
    final perRound = await binding.measureRound();
    final rounds = HardwareCost.roundsFor(perRound);
    final sw = Stopwatch()..start();
    await binding.chain(Uint8List.fromList(x), rounds);
    // ignore: avoid_print
    print('[keys] one hardware HMAC ${perRound.inMicroseconds} us; $rounds rounds took ${sw.elapsedMilliseconds} ms');
    expect(sw.elapsed, greaterThan(const Duration(milliseconds: 500)), reason: 'about a second, as calibrated');
    expect(sw.elapsed, lessThan(const Duration(seconds: 4)));
  });

  testWidgets('native batch crypto is byte-compatible with the Dart implementation', (tester) async {
    const native = AndroidBulkCrypto();
    const dart = DartBulkCrypto();
    final key = CryptoPrimitives.randomBytes(32);
    final plains = [
      Uint8List.fromList(List.generate(65508, (i) => i % 256)),
      Uint8List.fromList(List.generate(100, (i) => 255 - i)),
      Uint8List(0),
    ];
    final aads = [
      [5, 1, 2],
      [5, 3],
      [5],
    ];
    List<Uint8List> trim(List<Uint8List> fulls) => [
          for (var i = 0; i < fulls.length; i++) Uint8List.sublistView(fulls[i], 0, plains[i].length + 28),
        ];

    final sealedNative = await native.sealChunks(key, plains, aads, 65536);
    expect(sealedNative.every((c) => c.length == 65536), isTrue);
    expect(await dart.openChunks(key, trim(sealedNative), aads), plains);

    final sealedDart = await dart.sealChunks(key, plains, aads, 65536);
    expect(await native.openChunks(key, trim(sealedDart), aads), plains);

    final bad = trim(sealedNative).map(Uint8List.fromList).toList();
    bad[1][20] ^= 1;
    await expectLater(native.openChunks(key, bad, aads), throwsA(isA<TamperedDataException>()));
    // Wrong AAD (e.g. chunk moved to another position) is also refused.
    await expectLater(native.openChunks(key, trim(sealedNative), [aads[1], aads[0], aads[2]]),
        throwsA(isA<TamperedDataException>()));
  });

  testWidgets('default-size container: create, lock, unlock with production KDF', (tester) async {
    final svc = newService();
    await timed('create 256 MiB container + first index', () => svc.create(pin: pb(pin)));
    expect(await (await svc.containerFile()).length(), ContainerLayout.defaultInitialChunks * ContainerLayout.chunkSize);
    await svc.lock();

    // A brand-new service instance = an app restart. The hardware key must persist.
    final svc2 = newService();
    expect(await timed('wrong PIN attempt', () => svc2.unlockWithPin(pb('nope-nope'))), isNull);
    final s = await timed('right PIN unlock', () => svc2.unlockWithPin(pb(pin)));
    expect(s, isNotNull);
    expect(s, isNotNull);
    await svc2.lock();
  });

  testWidgets('20 MB file streams in and out intact; throughput measured', (tester) async {
    final svc = newService();
    // Big enough that the import measures encryption + IO, not container growth.
    final session = await svc.create(pin: pb(pin), initialChunks: 400);
    final rng = Random(7);
    final src = File('${dir.path}/big.bin');
    final bytes = Uint8List(20 * 1024 * 1024);
    for (var i = 0; i < bytes.length; i += 4096) {
      bytes[i] = rng.nextInt(256);
    }
    await src.writeAsBytes(bytes);

    final entry = await timed('import 20 MB', () => session.importFile(src, meta('big', 'big.bin')));
    final back = await timed('read 20 MB', () => session.readAll(entry));
    expect(back.length, bytes.length);
    expect(back, bytes);

    final out = File('${dir.path}/out.bin');
    await timed('export 20 MB', () => session.exportTo(entry, FileExportSink(out)));
    expect(await out.length(), bytes.length);
    await svc.lock();
  });

  testWidgets('tampering is detected on device', (tester) async {
    final svc = newService();
    final session = await svc.create(pin: pb(pin), initialChunks: 16);
    final src = File('${dir.path}/a.bin')..writeAsBytesSync(List.generate(10000, (i) => i % 256));
    final entry = await session.importFile(src, meta('a', 'a'));
    final chunk = entry.extents.first.start;
    await svc.lock();

    final raf = await (await svc.containerFile()).open(mode: FileMode.append);
    await raf.setPosition(chunk * ContainerLayout.chunkSize + 50);
    final b = (await raf.read(1))[0];
    await raf.setPosition(chunk * ContainerLayout.chunkSize + 50);
    await raf.writeByte(b ^ 0x80);
    await raf.close();

    final s2 = (await newService().unlockWithPin(pb(pin)))!;
    await expectLater(s2.readAll(s2.entryById('a')!), throwsA(isA<TamperedDataException>()));
    await s2.close();
  });

  testWidgets('decoy vault on device: isolation and no collateral damage', (tester) async {
    final svc = newService();
    final session = await svc.create(pin: pb(pin), initialChunks: 16);
    final realSrc = File('${dir.path}/real.bin')..writeAsBytesSync(List.generate(300000, (i) => (i * 7) % 256));
    await session.importFile(realSrc, meta('real', 'real.bin'));
    await session.upsertItem(meta('note', 'real note').copyWith(category: VaultCategory.note, content: 'evidence'));
    await timed('create decoy (one Argon2id + index)', () => session.createDecoy(pin: pb('decoy-pin-22')));
    await svc.lock();

    final d = (await newService().unlockWithPin(pb('decoy-pin-22')))!;
    expect(d.hasDecoy, isFalse);
    expect(d.entries, isEmpty);
    // Fill the decoy past its ceiling so it must grow the container on its own.
    final dSrc = File('${dir.path}/d.bin')..writeAsBytesSync(List.generate(65508 * 20, (i) => i % 251));
    await timed('decoy import that grows the container', () => d.importFile(dSrc, meta('d', 'd.bin')));
    await d.close();

    final r = (await newService().unlockWithPin(pb(pin)))!;
    expect(await r.readAll(r.entryById('real')!), await realSrc.readAsBytes());
    expect(r.entryById('note')!.item.content, 'evidence');
    expect(r.hasDecoy, isTrue);
    await r.close();
  });

  testWidgets('delete overwrites the ciphertext on device', (tester) async {
    final svc = newService();
    final session = await svc.create(pin: pb(pin), initialChunks: 16);
    final src = File('${dir.path}/x.bin')..writeAsBytesSync(List.filled(5000, 42));
    final entry = await session.importFile(src, meta('x', 'x'));
    final off = entry.extents.first.start * ContainerLayout.chunkSize;
    final file = await svc.containerFile();
    final before = (await file.readAsBytes()).sublist(off, off + 256);
    await session.delete('x');
    final after = (await file.readAsBytes()).sublist(off, off + 256);
    expect(after, isNot(before));
    await svc.lock();
  });

  testWidgets('a container written the v3.4 way opens on this phone and is upgraded; a wrong PIN costs the full chain', (tester) async {
    final file = File('${dir.path}/old.bin');
    final binding = AndroidDeviceBinding();
    // How v3.4 wrote PIN slots on this phone: Argon2id, then one HMAC with
    // the db0 key.
    final oldCode = VaultCrypto(binding: binding, minPinLength: 1, legacyWrites: true);
    final old = await VaultContainer.create(file, oldCode, pin: pb('123456'), initialChunks: 16);
    await old.importBytes(Uint8List.fromList(List.generate(5000, (i) => i & 0xff)), meta('x', 'x.bin'));
    await old.close();

    final now = VaultCrypto(binding: binding);
    final s = (await timed('first unlock (upgrade: measure + rewrite)', () => VaultContainer(file, now).unlockWithPin(pb('123456'))))!;
    expect(s.pinSlotRewritten, isTrue);
    final rounds = s.debugHardwareRounds!;
    // ignore: avoid_print
    print('[keys] hardware cost written into the container: $rounds rounds');
    expect(rounds, inInclusiveRange(HardwareCost.minRounds, HardwareCost.maxRounds));
    expect((await s.readAll(s.entryById('x')!)).length, 5000);
    await s.close();
    expect(await VaultContainer(file, oldCode).unlockWithPin(pb('123456')), isNull, reason: 'the fast path no longer opens it');

    final right = Stopwatch()..start();
    final again = (await VaultContainer(file, now).unlockWithPin(pb('123456')))!;
    right.stop();
    expect(again.pinSlotRewritten, isFalse);
    await again.close();
    final wrong = Stopwatch()..start();
    expect(await VaultContainer(file, now).unlockWithPin(pb('654321')), isNull);
    wrong.stop();
    // ignore: avoid_print
    print('[timing] right PIN ${right.elapsedMilliseconds} ms, wrong PIN ${wrong.elapsedMilliseconds} ms (Argon2id + $rounds hardware rounds each)');
    final chainOnly = Stopwatch()..start();
    await binding.chain(Uint8List(32), rounds);
    chainOnly.stop();
    // ignore: avoid_print
    print('[timing] the hardware chain alone: ${chainOnly.elapsedMilliseconds} ms');
    expect(wrong.elapsed, greaterThan(chainOnly.elapsed * 0.8), reason: 'a wrong guess runs the whole chain too');
  });

  testWidgets('exports through the native writer: listed, deleted, and a lock removes a half-written copy', (tester) async {
    final svc = newService();
    final session = await svc.create(pin: pb(pin), initialChunks: 400);
    final data = Uint8List.fromList(List.generate(12 * 1024 * 1024, (i) => (i * 31) & 0xff));
    final entry = await session.importBytes(data, meta('e', 'e.bin'));
    final out = File('${dir.path}/exported.bin');
    final uri = Uri.file(out.path).toString();
    await session.exportTo(entry, SafExportSink(uri));
    expect(await out.readAsBytes(), data);
    expect(await SafExports.exists(uri), isTrue);
    expect(await SafExports.delete(uri), DeleteOutcome.deleted);
    expect(await out.exists(), isFalse);
    expect(await SafExports.delete(uri), DeleteOutcome.gone, reason: 'honest when the copy is no longer there');
    expect(await SafExports.exists(uri), isFalse);

    // A lock during an export: the copy is gone before the lock completes.
    final record = ExportRecord(id: 'r1', location: uri, title: 'e.bin', at: DateTime.now(), size: data.length);
    final export = session
        .exportTo(entry, SafExportSink(uri),
            before: () => ExportLog.add(session, record), onFailed: () => ExportLog.remove(session, record.id))
        .then<Object?>((_) => null, onError: (Object e) => e);
    final until = DateTime.now().add(const Duration(seconds: 20));
    while (!(await out.exists() && await out.length() > 0)) {
      if (DateTime.now().isAfter(until)) fail('the export never started');
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    await svc.lock();
    final existedAfterLock = await out.exists();
    expect(await export, isA<StateError>(), reason: 'stopped by the lock');
    expect(existedAfterLock, isFalse, reason: 'deleted before the lock completed');
    final back = (await newService().unlockWithPin(pb(pin)))!;
    expect(ExportLog.records(back), isEmpty, reason: 'not listed: it was deleted');
    await back.close();
  });

  testWidgets('This phone: what the system reports', (tester) async {
    final svc = newService();
    await svc.create(pin: pb(pin), initialChunks: 16); // makes the hardware key
    final f = (await SecurityChannelService.phoneInfo())!;
    // ignore: avoid_print
    print('[phone] screenLock=${f.screenLock} key=${f.keyLevel} unlockedOnly=${f.unlockedOnly} '
        'accessibility=${f.accessibility} keyboard=${f.keyboard} system=${f.keyboardIsSystem} '
        'android=${f.release} sdk=${f.sdk} patch=${f.patch}');
    expect(f.keyLevel, isNot('none'));
    expect(f.sdk, greaterThan(20));
    expect(f.patch, matches(RegExp(r'^\d{4}-\d{2}-\d{2}$')));
    expect(f.unlockedOnly, f.sdk >= 35);
    await svc.lock();
  });
}
