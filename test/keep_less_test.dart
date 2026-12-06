// Stage 4c: "Keep on this phone" against the real sync server (python +
// uvicorn, started here). Not skippable: if the server can't start, every
// test fails.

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

import 'support/pins.dart';

Uint8List noise(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

const mb = 1 << 20;

VaultItem media(String id, String mime, {DateTime? created, bool favourite = false, VaultCategory? category}) => VaultItem(
      id: id,
      title: '$id.${mime.split('/').last}',
      category: category ?? (mime.startsWith('video/') ? VaultCategory.video : VaultCategory.image),
      mimeType: mime,
      fileSizeBytes: 0,
      createdAt: created ?? DateTime(2026, 1, 1),
      updatedAt: created ?? DateTime(2026, 1, 1),
      isFavorite: favourite,
    );

/// Previews for photos, videos and recordings; none for `audio/x-none`.
class _Previews implements PreviewMaker {
  final made = <String>[];
  @override
  bool wants(IndexEntry e) => KeepSettings.isMedia(e.item);
  @override
  Future<bool> unmetered() async => true;
  @override
  Future<Preview?> make(VaultSession session, IndexEntry e) async {
    if (e.item.mimeType == 'audio/x-none') return null;
    made.add(e.item.id);
    final small = Uint8List.fromList(utf8.encode('kept copy of ${e.item.id}'));
    return Preview(MemorySyncSource(small), small.length, e.item.mimeType, () async {});
  }
}

void main() {
  late Directory tmp;
  late VaultCrypto crypto;
  late Process server;
  late Uri serverUrl;
  late Directory serverData;

  setUpAll(() async {
    serverData = await Directory.systemTemp.createTemp('keep_less_server');
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    server = await Process.start(
      'python',
      ['-m', 'uvicorn', 'app.main:create_app', '--factory', '--port', '$port', '--log-level', 'warning'],
      workingDirectory: '${Directory.current.path}/server',
      environment: {
        'SYNC_DB_URL': 'sqlite:///${serverData.path.replaceAll('\\', '/')}/sync.db',
        'SYNC_BLOB_DIR': '${serverData.path}/blobs',
        'SYNC_STAGING_DIR': '${serverData.path}/staging',
      },
    );
    server.stderr.drain<void>();
    server.stdout.drain<void>();
    serverUrl = Uri.parse('http://127.0.0.1:$port');
    final client = HttpClient();
    var up = false;
    for (var i = 0; i < 80 && !up; i++) {
      try {
        final r = await (await client.getUrl(serverUrl.resolve('/health'))).close();
        up = r.statusCode == 200;
        await r.drain<void>();
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
    client.close(force: true);
    if (!up) throw StateError('the sync server did not start (pip install -r server/requirements.txt)');
  });

  tearDownAll(() async {
    server.kill();
    await Future<void>.delayed(const Duration(milliseconds: 400));
    try {
      await serverData.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('keep_less');
    crypto = VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 64);
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  File vaultFile() => File('${tmp.path}/c.bin');
  Future<VaultSession> newVault() => VaultContainer.create(vaultFile(), crypto, pin: pb('482913'), initialChunks: 64);
  Future<VaultSession> reopen([String pin = '482913']) async =>
      (await VaultContainer(vaultFile(), crypto).unlockWithPin(pb(pin)))!;

  Future<(VaultSync, VaultSession, Uint8List)> connected() async {
    final sync = VaultSync(outbox: MemoryOutbox(), previews: _Previews());
    final s = await newVault();
    final rs = VaultSync.newRecoverySecret();
    await sync.connect(s, server: serverUrl.toString(), recoverySecret: rs);
    return (sync, s, rs);
  }

  Future<void> serverSql(String sql, List<String> args) async {
    final r = await Process.run('python', [
      '-c',
      'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute(sys.argv[2], sys.argv[3:]); c.commit()',
      '${serverData.path}/sync.db',
      sql,
      ...args,
    ]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
  }

  Future<(SyncEngine, SyncApi)> engineOn(VaultSession s, {JournalStore? journal}) async {
    final identity = SyncIdentity.fromJson(Map<String, dynamic>.from((s.extras['sync.config'] as Map)['identity'] as Map));
    final api = SyncApi(serverUrl);
    await useIdentity(api, identity);
    return (
      await SyncEngine.create(api: api, keys: await identity.keys(), journal: journal ?? MemoryJournalStore()),
      api,
    );
  }

  Set<String> released(VaultSession s) => {for (final e in s.entries) if (e.isReleased) e.item.id};

  test('by default nothing is released, however much there is', () async {
    final (sync, s, _) = await connected();
    await s.importBytes(noise(2 * mb, 1), media('v', 'video/mp4'));
    await s.importBytes(noise(mb + 10, 2), media('p', 'image/jpeg'));
    expect(VaultSync.keepSettings(s).mode, KeepMode.everything);
    for (var i = 0; i < 2; i++) {
      final r = await sync.backupAll(s);
      expect(r.released, 0);
    }
    expect(released(s), isEmpty);
    await s.close();
  });

  test('previews only: photos, videos and recordings go; notes, documents, favourites, small ones and ones with no preview stay', () async {
    final (sync, s, _) = await connected();
    final video = noise(2 * mb, 3);
    await s.importBytes(video, media('v', 'video/mp4'));
    await s.importBytes(noise(mb + 1, 4), media('p', 'image/jpeg'));
    await s.importBytes(noise(mb + 2, 5), media('rec', 'audio/mp4', category: VaultCategory.document));
    await s.importBytes(noise(mb + 3, 6), media('doc', 'application/pdf', category: VaultCategory.document));
    await s.importBytes(noise(mb + 4, 7), media('fav', 'image/jpeg', favourite: true));
    await s.importBytes(noise(mb - 1, 8), media('small', 'image/jpeg'));
    await s.importBytes(noise(mb + 5, 9), media('nopre', 'audio/x-none'));
    await s.upsertItem(media('note', 'text/plain', category: VaultCategory.note).copyWith(content: 'n'));
    await sync.backupAll(s);
    await sync.setKeep(s, KeepMode.previewsOnly);
    final usedBefore = s.usedBytes;
    final size = await vaultFile().length();
    final r = await sync.backupAll(s);
    expect(released(s), {'v', 'p', 'rec'});
    expect(r.released, 3);
    expect(r.releasedBytes, 2 * mb + mb + 1 + mb + 2);
    expect(s.usedBytes, lessThan(usedBefore - 3 * mb), reason: 'their chunks are free for new items');
    expect(await vaultFile().length(), size, reason: 'the file does not shrink in this version');
    final v = s.entryById('v')!;
    expect(utf8.decode(await s.readPreview(v).expand((b) => b).toList().then(Uint8List.fromList)), 'kept copy of v');
    // The next run has nothing more to do, and asks for no preview again.
    final again = await sync.backupAll(s);
    expect((again.released, again.uploaded, again.noData), (0, 0, 0));
    expect(s.extras[KeepSettings.noPreviewKey], contains('nopre'));
    await s.close();
  });

  test('recent: items added within 30 days stay; with a cap, recent ones go too, oldest first, while over it', () async {
    final (sync, s, _) = await connected();
    final now = DateTime.now();
    await s.importBytes(noise(2 * mb, 10), media('old1', 'video/mp4', created: now.subtract(const Duration(days: 90))));
    await s.importBytes(noise(2 * mb, 11), media('old2', 'video/mp4', created: now.subtract(const Duration(days: 40))));
    await s.importBytes(noise(2 * mb, 12), media('new1', 'video/mp4', created: now.subtract(const Duration(days: 20))));
    await s.importBytes(noise(2 * mb, 13), media('new2', 'video/mp4', created: now.subtract(const Duration(days: 2))));
    await sync.backupAll(s);
    await sync.setKeep(s, KeepMode.recent);
    await sync.backupAll(s);
    expect(released(s), {'old1', 'old2'});
    // A cap of 3 MiB for originals: new1 (the older of the recent) goes, new2 stays.
    await sync.setKeep(s, KeepMode.recent, capBytes: 3 * mb);
    await sync.backupAll(s);
    expect(released(s), {'old1', 'old2', 'new1'});
    await s.close();
  });

  group('each gate alone stops releasing', () {
    Future<(VaultSync, VaultSession)> ready() async {
      final (sync, s, _) = await connected();
      await s.importBytes(noise(2 * mb, 20), media('v', 'video/mp4'));
      await sync.backupAll(s);
      await sync.setKeep(s, KeepMode.previewsOnly);
      return (sync, s);
    }

    test('no backup connected: nothing to release against', () async {
      final sync = VaultSync(outbox: MemoryOutbox(), previews: _Previews());
      final s = await newVault();
      await s.importBytes(noise(2 * mb, 21), media('v', 'video/mp4'));
      await sync.setKeep(s, KeepMode.previewsOnly);
      await expectLater(sync.backupAll(s), throwsA(isA<SyncSetupException>()));
      expect(released(s), isEmpty);
      await s.close();
    });

    for (final kind in VaultSync.holdKinds) {
      test('an alarm standing about what the server holds: $kind', () async {
        final (sync, s) = await ready();
        await s.putExtra('sync.alarm', [BackupAlarm(kind, 1, DateTime.now()).toJson()]);
        await sync.backupAll(s);
        expect(released(s), isEmpty);
        await s.close();
      });
    }

    test('a refused pin, certificate or Orbot neither blocks releasing nor sets the hold', () async {
      final (sync, s) = await ready();
      await s.putExtra('sync.alarm', [
        BackupAlarm('pin', 1, DateTime.now()).toJson(),
        BackupAlarm('orbot', 1, DateTime.now()).toJson(),
      ]);
      // The locked phone's sender met a Wi-Fi login page: raised by this backup.
      (sync.outbox as MemoryOutbox).state!['refused'] = 'cert';
      await sync.backupAll(s);
      expect(VaultSync.alarms(s).map((a) => a.kind).toSet(), {'pin', 'orbot', 'cert'});
      expect(VaultSync.keepSettings(s).hold, isFalse);
      expect(released(s), {'v'});
      await s.close();
    });

    test('the hold, after the alarm was read; choosing the setting again lifts it', () async {
      final (sync, s) = await ready();
      await s.putExtra('sync.alarm', [BackupAlarm('junk', 1, DateTime.now()).toJson()]);
      await s.putExtra(KeepSettings.key, const KeepSettings(mode: KeepMode.previewsOnly, hold: true).toJson());
      await sync.dismissAlarm(s);
      await sync.backupAll(s);
      expect(released(s), isEmpty, reason: 'reading the alarm is not enough');
      await s.close();
      final s2 = await reopen();
      expect(VaultSync.keepSettings(s2).hold, isTrue, reason: 'survives a lock');
      await sync.setKeep(s2, KeepMode.previewsOnly);
      await sync.backupAll(s2);
      expect(released(s2), {'v'});
      await s2.close();
    });

    test('start over pending', () async {
      final (sync, s) = await ready();
      await s.putExtra('sync.retire', {'account': 'x'});
      await sync.backupAll(s);
      expect(released(s), isEmpty);
      await s.close();
    });

    test('a vault file found rolled back', () async {
      final (sync, s) = await ready();
      s.rolledBack = true;
      await sync.backupAll(s);
      expect(released(s), isEmpty);
      await s.close();
    });

    test('a session opened by the duress PIN', () async {
      var s = await newVault();
      await s.createDecoy(pin: pb('111222'));
      await s.setDuressPin(pb('999000'));
      await s.close();
      s = await reopen('999000');
      expect(s.openedByDuress, isTrue);
      final sync = VaultSync(outbox: MemoryOutbox(), previews: _Previews());
      await sync.connect(s, server: serverUrl.toString(), recoverySecret: VaultSync.newRecoverySecret());
      await s.importBytes(noise(2 * mb, 22), media('v', 'video/mp4'));
      await sync.backupAll(s);
      await sync.setKeep(s, KeepMode.previewsOnly);
      await sync.backupAll(s);
      expect(released(s), isEmpty);
      await s.close();
    });

    test('only queued: an offline backup releases nothing', () async {
      final (sync, s, _) = await connected();
      await sync.backupAll(s); // arms the queue
      await s.importBytes(noise(2 * mb, 23), media('v', 'video/mp4'));
      await sync.setKeep(s, KeepMode.previewsOnly);
      final q = await sync.backupAll(s, offline: true);
      expect(q.queued, greaterThanOrEqualTo(1), reason: 'the video (and its backup preview) went into the queue');
      expect(released(s), isEmpty);
      await s.close();
    });
  });

  test('a server that did not serve what it said it held: the run stops there, an alarm, and the hold', () async {
    final (sync, s, _) = await connected();
    for (var i = 0; i < 3; i++) {
      await s.importBytes(noise(2 * mb, 30 + i), media('v$i', 'video/mp4', created: DateTime(2026, 1, 1 + i)));
    }
    await sync.backupAll(s);
    // The server loses the first piece of v1, and still says it has it.
    final (engine, api) = await engineOn(s);
    final live = {for (final f in await engine.liveFiles()) f.fileId: f.manifestId};
    final piece = (await engine.manifestOf(live['v1']!)).pieces.first.$1;
    api.close();
    final account = sync.status(s).account!;
    final blob = File('${serverData.path}/blobs/$account/${piece.substring(0, 2)}/$piece');
    await blob.writeAsBytes(noise(await blob.length(), 99));
    sync.releasePick = (_) => [0];
    await sync.setKeep(s, KeepMode.previewsOnly);
    final r = await sync.backupAll(s);
    expect(released(s), {'v0'}, reason: 'v0 went, v1 failed its check, v2 was not tried');
    expect(r.released, 1);
    expect(VaultSync.alarms(s).map((a) => a.kind), ['unserved']);
    expect(VaultSync.keepSettings(s).hold, isTrue);
    await s.close();
  });

  test('a released item renamed (online, or offline then online) gets a new version without its content, never queued', () async {
    final (sync, s, _) = await connected();
    final video = noise(2 * mb, 40);
    await s.importBytes(video, media('v', 'video/mp4'));
    await sync.backupAll(s);
    await sync.setKeep(s, KeepMode.previewsOnly);
    await sync.backupAll(s);
    final first = s.entryById('v')!.released!;
    // Offline: nothing goes into the queue for it.
    await s.upsertItem(s.entryById('v')!.item.copyWith(title: 'renamed.mp4'));
    final outbox = sync.outbox as MemoryOutbox;
    final queuedBefore = outbox.queue.length;
    await sync.backupAll(s, offline: true);
    expect(outbox.queue.length, queuedBefore, reason: 'never through the locked queue');
    expect(s.entryById('v')!.released!.version, first.version);
    // Online: a new version with the same pieces, and the proof follows.
    final r = await sync.backupAll(s);
    expect((r.uploaded, r.noData), (0, 0));
    final moved = s.entryById('v')!.released!;
    expect(moved.version, isNot(first.version));
    expect((moved.mac, moved.size), (first.mac, first.size));
    final (engine, api) = await engineOn(s);
    final live = (await engine.liveFiles()).firstWhere((f) => f.fileId == 'v');
    expect((live.version, live.manifestId), (moved.version, moved.manifestId));
    expect((await engine.manifestOf(live.manifestId)).meta['title'], 'renamed.mp4');
    api.close();
    // And it still comes back whole.
    await sync.fetchBack(s, 'v');
    expect(await s.readAll(s.entryById('v')!), video);
    await s.close();
  });

  group('a released item renamed when the backup refuses a new version', () {
    Future<(VaultSync, VaultSession, Uint8List)> releasedRenamed(int seed) async {
      final (sync, s, _) = await connected();
      final video = noise(2 * mb, seed);
      await s.importBytes(video, media('v', 'video/mp4'));
      await sync.backupAll(s);
      await sync.setKeep(s, KeepMode.previewsOnly);
      await sync.backupAll(s);
      expect(released(s), {'v'});
      await s.upsertItem(s.entryById('v')!.item.copyWith(title: 'renamed.mp4'));
      return (sync, s, video);
    }

    Future<void> editJob(VaultSession s, void Function(Map<String, dynamic> jobs) f) async {
      final store = VaultJournalStore(s);
      final j = await store.load();
      final jobs = Map<String, dynamic>.from((j['jobs'] as Map?) ?? const {});
      f(jobs);
      j['jobs'] = jobs;
      await store.save(j);
    }

    test('the version moved on: a changed alarm, and the original fetched back', () async {
      final (sync, s, video) = await releasedRenamed(101);
      // This phone's journal says it committed a version the backup never had.
      await editJob(s, (jobs) => (jobs['v'] as Map)['version'] = 'f' * 32);
      final r = await sync.backupAll(s);
      expect(VaultSync.alarms(s).map((a) => a.kind), ['changed']);
      expect(r.fetchedBack, 1);
      expect(await s.readAll(s.entryById('v')!), video);
      await s.close();
    });

    test('pieces missing on the server: unserved, not changed, nothing fetched', () async {
      final (sync, s, _) = await releasedRenamed(102);
      final (engine, api) = await engineOn(s);
      final m = await engine.manifestOf((await engine.liveFiles()).firstWhere((f) => f.fileId == 'v').manifestId);
      api.close();
      await serverSql('delete from pieces where account_id=? and id=?', [sync.status(s).account!, m.pieces.first.$1]);
      final r = await sync.backupAll(s);
      expect(VaultSync.alarms(s).map((a) => a.kind), ['unserved']);
      expect(r.fetchedBack, 0);
      expect(s.entryById('v')!.isReleased, isTrue);
      await s.close();
    });

    test('never committed from this phone: no alarm, left for a later backup', () async {
      final (sync, s, _) = await releasedRenamed(103);
      await editJob(s, (jobs) => jobs.remove('v'));
      final r = await sync.backupAll(s);
      expect(VaultSync.alarms(s), isEmpty);
      expect(r.fetchedBack, 0);
      expect(s.entryById('v')!.isReleased, isTrue);
      await s.close();
    });
  });

  test('another phone deletes a released item: an alarm, the original fetched back and kept, said once', () async {
    final (sync, s, rs) = await connected();
    final video = noise(2 * mb, 50);
    await s.importBytes(video, media('v', 'video/mp4'));
    await sync.backupAll(s);
    await sync.setKeep(s, KeepMode.previewsOnly);
    await sync.backupAll(s);
    expect(released(s), {'v'});
    // Another phone of the account deletes it.
    final account = sync.status(s).account!;
    final api = SyncApi(serverUrl);
    final identity = await recoverAccess(api, account, rs);
    await useIdentity(api, identity);
    final other = await SyncEngine.create(api: api, keys: await identity.keys(), journal: MemoryJournalStore());
    final version = (await other.liveFiles()).firstWhere((f) => f.fileId == 'v').version;
    await other.deleteVersions('v', [version]);
    api.close();
    final r = await sync.backupAll(s);
    expect(r.fetchedBack, 1);
    expect(released(s), isEmpty);
    expect(await s.readAll(s.entryById('v')!), video, reason: 'kept, never lost silently');
    expect([for (final a in VaultSync.alarms(s)) '${a.kind}:${a.count}'], ['changed:1']);
    expect(VaultSync.keepSettings(s).hold, isTrue);
    await sync.backupAll(s);
    expect([for (final a in VaultSync.alarms(s)) '${a.kind}:${a.count}'], ['changed:1'], reason: 'said once');
    await s.close();
  });

  test('a released favourite comes back at the next backup', () async {
    final (sync, s, _) = await connected();
    final video = noise(2 * mb, 60);
    await s.importBytes(video, media('v', 'video/mp4'));
    await sync.backupAll(s);
    await sync.setKeep(s, KeepMode.previewsOnly);
    await sync.backupAll(s);
    await s.upsertItem(s.entryById('v')!.item.copyWith(isFavorite: true));
    final r = await sync.backupAll(s);
    expect(r.fetchedBack, 1);
    expect(await s.readAll(s.entryById('v')!), video);
    await s.close();
  });

  test('disconnect and start over are refused while originals are only in the backup; fetch everything back first', () async {
    final (sync, s, rs) = await connected();
    await s.importBytes(noise(2 * mb, 70), media('a', 'video/mp4'));
    await s.importBytes(noise(2 * mb, 71), media('b', 'video/mp4'));
    await sync.backupAll(s);
    await sync.setKeep(s, KeepMode.previewsOnly);
    await sync.backupAll(s);
    expect(VaultSync.releasedCount(s), 2);
    await expectLater(sync.disconnect(s), throwsA(isA<ReleasedItemsException>()));
    await expectLater(sync.startOver(s, rs, newSecret: VaultSync.newRecoverySecret()),
        throwsA(isA<ReleasedItemsException>().having((e) => e.message, 'message', contains('Fetch everything back'))));
    expect(sync.status(s).isConnected, isTrue);
    expect(sync.startOverPending(s), isFalse);
    expect(await sync.fetchAllBack(s), 2);
    expect(VaultSync.releasedCount(s), 0);
    await sync.disconnect(s);
    expect(sync.status(s).isConnected, isFalse);
    await s.close();
  });

  test('restore missing leaves released items alone; remove-from-backup refuses them', () async {
    final (sync, s, rs) = await connected();
    await s.importBytes(noise(2 * mb, 80), media('v', 'video/mp4'));
    await sync.backupAll(s);
    await sync.setKeep(s, KeepMode.previewsOnly);
    await sync.backupAll(s);
    final r = await sync.restoreMissing(s);
    expect(r.restored, 0, reason: 'the released item is here (its backup preview counts as here too)');
    expect(s.entries.where((e) => e.item.id == 'v'), hasLength(1));
    expect(s.entryById('v')!.isReleased, isTrue);
    final history = await sync.history(s);
    await expectLater(sync.removeNow(s, history.firstWhere((h) => h.fileId == 'v'), rs),
        throwsA(isA<SyncSetupException>().having((e) => e.message, 'message', contains('still in the vault'))));
    await s.close();
  });

  test('release, lock, unlock, fetch: the same bytes; a fetched item stays full size for a week', () async {
    final (sync, s, _) = await connected();
    final video = noise(3 * mb + 77, 90);
    await s.importBytes(video, media('v', 'video/mp4'));
    await sync.backupAll(s);
    await sync.setKeep(s, KeepMode.previewsOnly);
    await sync.backupAll(s);
    expect(released(s), {'v'});
    await s.close();
    final s2 = await reopen();
    expect(s2.entryById('v')!.isReleased, isTrue);
    var progress = 0.0;
    await sync.fetchBack(s2, 'v', onProgress: (p) => progress = p);
    expect(progress, 1.0);
    expect(await s2.readAll(s2.entryById('v')!), video);
    await sync.backupAll(s2);
    expect(released(s2), isEmpty, reason: 'fetched back: kept full size for 7 days');
    // A fetch stopped by the user changes nothing.
    await s2.putExtra(KeepSettings.fetchedKey, null);
    await sync.backupAll(s2);
    expect(released(s2), {'v'});
    await expectLater(sync.fetchBack(s2, 'v', cancelled: () => true), throwsA(isA<FetchCancelled>()));
    expect(s2.entryById('v')!.isReleased, isTrue);
    await s2.close();
  });
}
