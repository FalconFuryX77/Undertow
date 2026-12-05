// Moving a vault through the native copy (Android's document picker is
// skipped: a file:// address stands in for the place the user picks).
// The different-phone case (other hardware key) is covered on the PC in
// test/vault_container_test.dart.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/services/vault_mover.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'support/pins.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('move a vault and its decoy out and in through the native copy', (t) async {
    final base = await getTemporaryDirectory();
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final dirA = await Directory('${base.path}/move_a_$stamp').create();
    final dirB = await Directory('${base.path}/move_b_$stamp').create();
    final a = VaultService(storageDir: () async => dirA);
    final s = await a.create(pin: pb('old-real-pin'), initialChunks: 256);
    final now = DateTime.now();
    final data = Uint8List.fromList(List.generate(3 * 1024 * 1024 + 17, (i) => (i * 13) & 0xff));
    await s.importBytes(
      data,
      VaultItem(id: 'f1', title: 'big.bin', category: VaultCategory.document, mimeType: 'application/octet-stream',
          fileSizeBytes: data.length, createdAt: now, updatedAt: now),
    );
    await s.createDecoy(pin: pb('old-decoy-pin'));

    final out = File('${base.path}/move_$stamp.bin');
    final code = await VaultMover.moveOut(a, Uri.file(out.path).toString());
    expect(await out.length(), await (await a.containerFile()).length());
    final p = await VaultMover.progress();
    expect(p.done, p.total);
    await a.lock();

    final b = VaultService(storageDir: () async => dirB);
    final copy = await VaultMover.copyIn(b, Uri.file(out.path).toString());
    expect(await VaultContainer.transferVaultCount(copy, code), 2);
    await VaultContainer.completeTransfer(copy, await b.containerFile(), b.crypto, code, [pb('new-real-pin'), pb('new-decoy-pin')]);
    final moved = (await b.unlockWithPin(pb('new-real-pin')))!;
    expect(await moved.readAll(moved.entryById('f1')!), data);
    expect(moved.hasDecoy, isTrue);
    await b.lock();
    expect((await b.unlockWithPin(pb('new-decoy-pin')))!.entries, isEmpty);
    await b.lock();
    // ignore: avoid_print
    print('[move] ${await out.length()} bytes moved out and in; new PINs open both vaults');
    await out.delete();
    await dirA.delete(recursive: true);
    await dirB.delete(recursive: true);
  });

  testWidgets('a lock stops moving a vault out at once and leaves no copy behind', (t) async {
    final base = await getTemporaryDirectory();
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final dir = await Directory('${base.path}/move_lock_$stamp').create();
    final v = VaultService(storageDir: () async => dir);
    await v.create(pin: pb('lock-during-move'), initialChunks: 4096); // 256 MiB to copy
    final size = await (await v.containerFile()).length();
    final out = File('${base.path}/move_lock_$stamp.bin');
    final move = VaultMover.moveOut(v, Uri.file(out.path).toString()).then<Object?>((c) => c, onError: (Object e) => e);
    // Copying has begun.
    final until = DateTime.now().add(const Duration(seconds: 30));
    while (!(await out.exists() && await out.length() > 0)) {
      if (DateTime.now().isAfter(until)) fail('the copy never started');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final sw = Stopwatch()..start();
    await v.lock();
    sw.stop();
    final result = await move;
    final p = await VaultMover.progress();
    // ignore: avoid_print
    print('[move] lock took ${sw.elapsedMilliseconds} ms; ${p.done} of $size bytes had been copied');
    expect(result, isNot(isA<Uint8List>()), reason: 'no transfer code after a lock');
    expect(p.done, lessThan(size), reason: 'the copy ran to the end instead of stopping');
    expect(await out.exists(), isFalse, reason: 'the partial copy was left behind');
    await dir.delete(recursive: true);
  });
}
