// A lock, or Cancel, ends what waits for the backup server at once, whatever
// the line does: the vault's keys must not stay in memory for as long as a
// server keeps an answer back. Against the real sync server, with a line in
// between that stops, drips or refuses in the middle of a piece.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/sync/keep_less.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/previews.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/vault/vault_index.dart';
import 'package:sync_core/sync_core.dart';

import 'support/bad_line.dart';
import 'support/pins.dart';
import 'support/real_server.dart';

const mb = 1 << 20;

/// "At once", with room for a busy computer. Nothing here waits for a time
/// limit: the shortest one in the way is the 30 s a request may take.
const atOnce = Duration(seconds: 2);

Uint8List noise(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

VaultItem media(String id, String mime) => VaultItem(
      id: id,
      title: '$id.${mime.split('/').last}',
      category: ItemKind.video,
      mimeType: mime,
      fileSizeBytes: 0,
      createdAt: DateTime(2026, 1, 1),
      updatedAt: DateTime(2026, 1, 1),
    );

final kept = Uint8List.fromList(utf8.encode('a small copy'));

class _Previews implements PreviewMaker {
  @override
  bool wants(IndexEntry e) => KeepSettings.isMedia(e.item);
  @override
  Future<bool> unmetered() async => true;
  @override
  Future<Preview?> make(VaultSession session, IndexEntry e) async =>
      Preview(MemorySyncSource(kept), kept.length, e.item.mimeType, () async {});
}

void main() {
  late RealServer server;
  late BadLine line;
  late Directory tmp;
  late VaultCrypto crypto;
  late VaultSync sync;
  final video = noise(3 * mb ~/ 2 + 321, 1);

  setUpAll(() async {
    server = await RealServer.start() ?? (throw StateError('the sync server did not start (pip install -r server/requirements.txt)'));
  });
  tearDownAll(() => server.stop());

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('lock_cuts_fetch');
    crypto = VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 64);
    line = await BadLine.to(server.url);
    sync = VaultSync(outbox: MemoryOutbox(), previews: _Previews());
  });
  tearDown(() async {
    await line.stop();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<VaultSession> newVault(String name) =>
      VaultContainer.create(File('${tmp.path}/$name'), crypto, pin: pb('482913'), initialChunks: 128);
  Future<VaultSession> reopen(String name) async =>
      (await VaultContainer(File('${tmp.path}/$name'), crypto).unlockWithPin(pb('482913')))!;

  /// A vault with a video, backed up; [release]: only its small copy is
  /// left on the phone.
  Future<(VaultSession, Uint8List)> backedUp({bool release = true}) async {
    final s = await newVault('a');
    final secret = VaultSync.newRecoverySecret();
    await sync.connect(s, server: line.url.toString(), recoverySecret: secret);
    await s.importBytes(video, media('v', 'video/mp4'));
    await sync.backupAll(s);
    if (release) {
      await sync.setKeep(s, KeepMode.previewsOnly);
      expect((await sync.backupAll(s)).released, 1);
    }
    return (s, secret);
  }

  /// How [work] ended, once it has.
  Future<Object?> endOf(Future<Object?> work) => work.then<Object?>((_) => null, onError: (Object e) => e);

  /// Closes [s] (what a lock does, and what the end of the app's process
  /// waits for) and says how long that took.
  Future<Duration> lock(VaultSession s) async {
    final clock = Stopwatch()..start();
    await s.close().timeout(const Duration(seconds: 6), onTimeout: () {});
    return clock.elapsed;
  }

  /// Nothing tries to reach the server any more: not in the next seconds,
  /// in which the old retries would have (the line takes calls again).
  Future<void> quiet() async {
    await line.repair();
    final before = line.tries;
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(line.tries, before, reason: 'no further try');
  }

  Matcher lockedError() => isA<StateError>().having((e) => e.message.toLowerCase(), 'message', contains('locked during'));

  // The answers a fetch waits for: the manifest, then the pieces. The line
  // breaks in the first of those: the vault is being written to then.
  const piece = 'GET /v1/pieces/';

  for (final fault in Fault.values) {
    test('a lock ends a fetch at once: the line ${fault.name} in the middle of a piece', () async {
      final (s, _) = await backedUp();
      final used = s.usedBytes;
      final reached = line.breakAt(piece, fault, after: 1);
      final end = endOf(sync.fetchBack(s, 'v'));
      await reached;
      await Future<void>.delayed(const Duration(milliseconds: 700)); // into the retries, if it is refused
      expect(await lock(s), lessThan(atOnce));
      expect(await end.timeout(atOnce), lockedError());
      await quiet();
      // Nothing changed: still released, its small copy there, no space taken.
      final again = await reopen('a');
      final e = again.entryById('v')!;
      expect(e.isReleased, isTrue);
      expect(await again.readPreviewRange(e, 0, kept.length), kept);
      expect(again.usedBytes, used);
      await sync.fetchBack(again, 'v');
      expect(await again.readAll(again.entryById('v')!), video);
      await again.close();
    });

    test('Cancel ends a fetch at once: the line ${fault.name} in the middle of a piece', () async {
      final (s, _) = await backedUp();
      final used = s.usedBytes;
      final reached = line.breakAt(piece, fault, after: 1);
      final stop = Completer<void>();
      final end = endOf(sync.fetchBack(s, 'v', stop: stop.future));
      await reached;
      await Future<void>.delayed(const Duration(milliseconds: 700));
      stop.complete();
      expect(await end.timeout(atOnce, onTimeout: () => 'still running'), isA<FetchCancelled>());
      await quiet();
      expect(s.isOpen, isTrue);
      expect(s.entryById('v')!.isReleased, isTrue);
      expect(s.usedBytes, used);
      await sync.fetchBack(s, 'v'); // and nothing is left in its way
      expect(await s.readAll(s.entryById('v')!), video);
      await s.close();
    });

    test('a lock ends the restore of a backup at once: the line ${fault.name} in the middle of a piece', () async {
      final (old, secret) = await backedUp(release: false);
      await old.close();
      final s = await newVault('b');
      final reached = line.breakAt(piece, fault, after: 1);
      final end = endOf(sync.recoverInto(s, server: line.url.toString(), recoverySecret: secret));
      await reached;
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect(await lock(s), lessThan(atOnce));
      expect(await end.timeout(atOnce), lockedError());
      await quiet();
      final again = await reopen('b');
      expect(again.entries, isEmpty);
      expect((await sync.restoreMissing(again)).restored, 1);
      expect(await again.readAll(again.entryById('v')!), video);
      await again.close();
    });
  }

  // The other ways something comes from the server into the vault.

  test('a lock ends bringing back what is missing at once', () async {
    final (s, _) = await backedUp(release: false);
    await s.importBytes(noise(mb + 7, 2), media('w', 'video/mp4'));
    await sync.backupAll(s);
    await s.close();
    final other = await reopen('a');
    final cfg = other.extras['sync.config'];
    await other.close();
    final empty = await newVault('b');
    await empty.putExtra('sync.config', cfg);
    final reached = line.breakAt(piece, Fault.stops, after: 1);
    final end = endOf(sync.restoreMissing(empty));
    await reached;
    expect(await lock(empty), lessThan(atOnce));
    // Not "1 restored, 1 failed": the lock ended all of it.
    expect(await end.timeout(atOnce), lockedError());
    await quiet();
  });

  test('a lock that still waits for a save ends a restore too: it does not go on to the next file', () async {
    final (s, _) = await backedUp(release: false);
    await s.importBytes(noise(mb + 7, 5), media('w', 'video/mp4'));
    await sync.backupAll(s);
    final cfg = s.extras['sync.config'];
    await s.close();
    final empty = await newVault('b');
    await empty.putExtra('sync.config', cfg);
    final reached = line.breakAt(piece, Fault.stops); // the first file's manifest
    final end = endOf(sync.restoreMissing(empty));
    await reached;
    final big = noise(4 * mb, 6);
    final save = empty.importBytes(big, media('mine', 'video/mp4'));
    await lock(empty);
    // Not a finished restore in which every file failed.
    expect(await end.timeout(atOnce), lockedError());
    await save;
    final again = await reopen('b');
    expect(await again.readAll(again.entryById('mine')!), big, reason: 'the save still landed');
    expect(again.entries, hasLength(1));
    await again.close();
  });

  test('a lock ends bringing back an older version at once', () async {
    final (s, _) = await backedUp(release: false);
    final file = (await sync.history(s)).firstWhere((h) => h.fileId == 'v');
    final reached = line.breakAt(piece, Fault.stops, after: 1);
    final end = endOf(sync.restoreVersion(s, file, file.versions.first));
    await reached;
    expect(await lock(s), lessThan(atOnce));
    expect(await end.timeout(atOnce), lockedError());
    await quiet();
  });

  test('a lock ends the backup that fetches a favourite back at once', () async {
    final (s, _) = await backedUp();
    await s.upsertItem(s.entryById('v')!.item.copyWith(isFavorite: true));
    // First the pieces the backup itself asks for; then the favourite's.
    final reached = line.breakAt(piece, Fault.stops, after: 3);
    final end = endOf(sync.backupAll(s));
    await reached;
    expect(await lock(s), lessThan(atOnce));
    expect(await end.timeout(atOnce), lockedError());
    await quiet();
  });

  test('a lock does not wait for an upload either', () async {
    final (s, _) = await backedUp(release: false);
    await s.importBytes(noise(mb + 7, 3), media('w', 'video/mp4'));
    final reached = line.breakAt('PUT /v1/', Fault.stops);
    final end = endOf(sync.backupAll(s));
    await reached;
    expect(await lock(s), lessThan(atOnce));
    await line.repair();
    expect(await end.timeout(const Duration(seconds: 10)), isNotNull);
  });

  test('Cancel does not wait for the backup a fetch is queued behind', () async {
    final (s, _) = await backedUp();
    await s.importBytes(noise(mb + 7, 4), media('w', 'video/mp4'));
    final reached = line.breakAt('PUT /v1/', Fault.stops);
    final backup = endOf(sync.backupAll(s));
    await reached;
    final stop = Completer<void>();
    final end = endOf(sync.fetchBack(s, 'v', stop: stop.future));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    stop.complete();
    expect(await end.timeout(atOnce, onTimeout: () => 'still running'), isA<FetchCancelled>());
    await line.repair();
    expect(await backup.timeout(const Duration(seconds: 20)), isNull, reason: 'the backup itself goes on');
    expect(s.entryById('v')!.isReleased, isTrue);
    await s.close();
  });
}
