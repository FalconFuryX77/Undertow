// Sealed mode in the app (docs/SEALED_DESIGN.md), against the real sync
// server (python + uvicorn, started here): the reader's key reaches the
// vault through the backup log, the owner confirms it, Start over moves the
// vault to a new account sealed, and released items leave nothing readable.

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/services/export_store.dart';
import 'package:gesture_unlock/sync/keep_less.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/previews.dart';
import 'package:gesture_unlock/sync/sealed_mode.dart';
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

VaultItem item(String id, String title, String mime, VaultCategory category, {bool favourite = false, List<String> tags = const []}) =>
    VaultItem(
      id: id,
      title: title,
      category: category,
      mimeType: mime,
      fileSizeBytes: 0,
      createdAt: DateTime(2026, 1, 1),
      updatedAt: DateTime(2026, 1, 1),
      isFavorite: favourite,
      tags: tags,
    );

class _Previews implements PreviewMaker {
  @override
  bool wants(IndexEntry e) => KeepSettings.isMedia(e.item);
  @override
  Future<bool> unmetered() async => true;
  @override
  Future<Preview?> make(VaultSession session, IndexEntry e) async {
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
    serverData = await Directory.systemTemp.createTemp('sealed_server');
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
    tmp = await Directory.systemTemp.createTemp('sealed_mode');
    crypto = VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 64);
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  Future<VaultSession> newVault() => VaultContainer.create(File('${tmp.path}/c.bin'), crypto, pin: pb('482913'), initialChunks: 64);

  Future<(VaultSync, VaultSession, Uint8List)> connected() async {
    final sync = VaultSync(outbox: MemoryOutbox(), previews: _Previews());
    final s = await newVault();
    final rs = VaultSync.newRecoverySecret();
    await sync.connect(s, server: serverUrl.toString(), recoverySecret: rs);
    return (sync, s, rs);
  }

  String account(VaultSession s) => (((s.extras['sync.config'] as Map)['identity'] as Map)['account']) as String;

  /// The reader program's side: joins [s]'s account with the recovery code
  /// and publishes [key] (signed with [signer], the recovery key unless
  /// given).
  Future<SyncEngine> readerJoins(VaultSession s, Uint8List rs, ReaderKeyPair key, {SimpleKeyPair? signer, DateTime? now}) async {
    final api = SyncApi(serverUrl);
    final id = await recoverAccess(api, account(s), rs);
    await useIdentity(api, id);
    final engine = await SyncEngine.create(api: api, keys: await id.keys(), journal: MemoryJournalStore(), readers: [key]);
    final rk = await RecoveryKeys.fromSecret(rs);
    await engine.publishReaderKey(
        await ReaderAnnouncement.make(key: signer ?? rk.signing, account: id.account, publicKey: key.publicKey, now: now));
    return engine;
  }

  test('a reader key not signed with the recovery code is never offered; one that is, is offered and changes nothing until confirmed', () async {
    final (sync, s, rs) = await connected();
    final reader = await ReaderKeyPair.generate();
    await readerJoins(s, rs, reader, signer: await Ed25519().newKeyPair());
    await sync.backupAll(s);
    expect(SealedSettings.offer(s), isNull, reason: 'a forged announcement must not be offered');
    expect(SealedSettings.isOn(s), isFalse);

    await readerJoins(s, rs, reader);
    await sync.backupAll(s);
    final offer = SealedSettings.offer(s)!;
    expect(offer['fp'], await readerFingerprint(reader.publicKey));
    expect(SealedSettings.isOn(s), isFalse, reason: 'nothing changes before the owner confirms');

    // Declined: not offered again.
    await sync.declineReaderKey(s);
    await sync.backupAll(s);
    expect(SealedSettings.offer(s), isNull);
    // A newer announcement is.
    await readerJoins(s, rs, reader, now: DateTime.now().add(const Duration(minutes: 1)));
    await sync.backupAll(s);
    expect(SealedSettings.offer(s), isNotNull);
    await s.close();
  });

  test('turned on for a vault with a backup: Start over first, then items go, leaving nothing readable; the reader gets them all', () async {
    final (sync, s, rs) = await connected();
    final video = noise(2 * mb, 1);
    final pdf = noise(300000, 2);
    final fav = noise(mb + 7, 3);
    await s.importBytes(video, item('v', 'checkpoint FILM.mp4', 'video/mp4', VaultCategory.video, tags: ['TAGRIVER']));
    await s.importBytes(pdf, item('d', 'source LETTER.pdf', 'application/pdf', VaultCategory.document));
    await s.importBytes(fav, item('f', 'favourite PHOTO.jpg', 'image/jpeg', VaultCategory.image, favourite: true));
    await s.upsertItem(item('n', 'a NOTE', 'text/plain', VaultCategory.note).copyWith(content: 'note text'));
    // Copies exported earlier, as the export list records them: one made
    // since Stage 6 (it names its item), one made before (it doesn't).
    await ExportLog.add(s, ExportRecord(id: 'x1', location: 'content://picked/1', title: 'checkpoint FILM.mp4',
        at: DateTime(2026, 2, 1), size: video.length, item: 'v'));
    await ExportLog.add(s, ExportRecord(id: 'x2', location: 'content://picked/2', title: 'source LETTER.pdf',
        at: DateTime(2026, 2, 1), size: pdf.length));
    await sync.backupAll(s);

    final reader = await ReaderKeyPair.generate();
    await readerJoins(s, rs, reader);
    await sync.backupAll(s);
    await sync.acceptReaderKey(s);
    expect(SealedSettings.isOn(s), isTrue);
    expect(SealedSettings.needsStartOver(s), isTrue, reason: 'the account holds what was backed up readable');
    expect(VaultSync.keepSettings(s).mode, KeepMode.nothing, reason: '"everything" is not offered when sealed');

    // Until Start over: nothing is released.
    final r0 = await sync.backupAll(s);
    expect(r0.released, 0);

    final rs2 = VaultSync.newRecoverySecret();
    await sync.startOver(s, rs, newSecret: rs2);
    expect(SealedSettings.needsStartOver(s), isFalse);
    expect(SealedSettings.isOn(s), isTrue, reason: 'the confirmed key carries over to the new account');

    final r1 = await sync.backupAll(s);
    expect(r1.released, 2, reason: 'the video and the PDF; never the note or the favourite');
    final released = {for (final e in s.entries) if (e.isReleased) e.item.id};
    expect(released, {'v', 'd'});
    for (final id in released) {
      final e = s.entryById(id)!;
      expect(e.fileKey, isNull);
      expect(e.item.title, SealedSettings.placeholderTitle);
      expect(e.item.tags, isEmpty);
      expect(e.item.thumbnailBase64, isNull);
    }
    expect(s.entryById('n')!.item.content, 'note text', reason: 'notes are not sealed');
    expect(s.entryById('f')!.fileKey, isNotNull, reason: 'favourites stay');

    // The export list still lists both copies (so they can be found and
    // deleted), without their names.
    expect(ExportLog.records(s).map((e) => (e.id, e.title)).toSet(),
        {('x1', SealedSettings.placeholderTitle), ('x2', SealedSettings.placeholderTitle)});
    // Nothing anywhere in the vault's settings names them any more (the
    // sync journal and the export list kept every item's details).
    final everything = jsonEncode([s.extras, for (final e in s.entries) e.item.toMap()]);
    for (final word in ['FILM', 'LETTER', 'TAGRIVER']) {
      expect(everything.contains(word), isFalse, reason: '$word is still in the vault');
    }

    // A second run changes nothing and sends nothing.
    final r2 = await sync.backupAll(s);
    expect((r2.released, r2.uploaded), (0, 0));

    // Locked and opened again: the same.
    await s.close();
    final s2 = (await VaultContainer(File('${tmp.path}/c.bin'), crypto).unlockWithPin(pb('482913')))!;
    expect({for (final e in s2.entries) if (e.isReleased) e.item.id}, {'v', 'd'});

    // This phone can't bring them back, nor move them.
    await expectLater(sync.fetchBack(s2, 'v'), throwsA(isA<SealedItemsException>()));
    expect(await sync.fetchAllBack(s2), 0);
    await expectLater(sync.startOver(s2, rs2, newSecret: VaultSync.newRecoverySecret()), throwsA(isA<SealedItemsException>()));

    // The reader, joined to the new account: everything, byte for byte.
    final r = await readerJoins(s2, rs2, reader);
    final out = await Directory('${tmp.path}/out').create();
    final files = await r.restoreAll(out);
    final byName = {for (final f in files) f.uri.pathSegments.last: await f.readAsBytes()};
    expect(byName['checkpoint FILM.mp4'], video);
    expect(byName['source LETTER.pdf'], pdf);
    expect(byName['favourite PHOTO.jpg'], fav);
    expect(utf8.decode(byName['a NOTE']!), 'note text');

    // The phone list shows the reader as a reader, not as a phone.
    final devices = await sync.devices(s2);
    final readers = devices.where((d) => d.isReader).toList();
    expect(readers.length, 1);
    expect(readers.single.isThisPhone, isFalse);

    // A new phone restoring from the code: nothing it can read is there
    // (all of it is sealed), and it is told how many it left (setup says so).
    final fresh = await VaultContainer.create(File('${tmp.path}/new.bin'), crypto, pin: pb('482913'), initialChunks: 64);
    final onNew = await VaultSync(outbox: MemoryOutbox(), previews: _Previews())
        .recoverInto(fresh, server: serverUrl.toString(), recoverySecret: rs2);
    expect(onNew.failed, isEmpty);
    expect((onNew.restored, onNew.sealed), (0, 4),
        reason: 'everything backed up since sealing is sealed, the note and the favourite too: only the phone that made them reads them');
    await fresh.close();

    // Restoring from the backup on this phone brings nothing sealed back.
    final restored = await sync.restoreMissing(s2);
    expect(restored.failed, isEmpty);

    // Disconnecting is allowed: the sealed items stay listed as sealed.
    await sync.disconnect(s2);
    expect(VaultSync.sealedCount(s2), 2);
    await s2.close();
  });

  test('sealed eligibility: any file but notes and favourites; a vault not sealed keeps the old rules', () async {
    final now = DateTime.now();
    final s = await newVault();
    final doc = await s.importBytes(noise(1000, 4), item('d', 'd.pdf', 'application/pdf', VaultCategory.document));
    final fav = await s.importBytes(noise(1000, 5), item('f', 'f.jpg', 'image/jpeg', VaultCategory.image, favourite: true));
    await s.upsertItem(item('n', 'n', 'text/plain', VaultCategory.note).copyWith(content: 'x'));
    final note = s.entryById('n')!;
    expect(KeepSettings.eligible(doc, now: now, sealed: true), isTrue);
    expect(KeepSettings.eligible(fav, now: now, sealed: true), isFalse);
    expect(KeepSettings.eligible(note, now: now, sealed: true), isFalse);
    expect(KeepSettings.eligible(doc, now: now), isFalse, reason: 'not sealed: documents never go');
    // "Nothing" set but not sealed: previews only.
    await s.putExtra(KeepSettings.key, const KeepSettings(mode: KeepMode.nothing).toJson());
    expect(VaultSync.keepSettings(s).mode, KeepMode.previewsOnly);
    await s.close();
  });
}
