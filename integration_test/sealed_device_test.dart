// Sealed mode on a phone (docs/SEALED_DESIGN.md).
//
// Run through tool/sealed_phone_test.sh, which makes the reader's key on the
// PC first (only its public half comes here, as READER_PUB), and afterwards
// joins the reader to the backup and restores it on the PC.
//
// Without SYNC_SERVER only the first test runs: that the phone computes the
// same sealed bytes as the PC (X25519, HKDF, AES-GCM, HMAC).
//
//   flutter test integration_test/sealed_device_test.dart -d <device> \
//     --dart-define=SYNC_SERVER=http://127.0.0.1:8096 --dart-define=READER_PUB=<64 hex>
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/keep_less.dart';
import 'package:gesture_unlock/sync/sealed_mode.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sync_core/sync_core.dart';

import 'support/pins.dart';

const serverUrl = String.fromEnvironment('SYNC_SERVER');
const invite = String.fromEnvironment('SYNC_INVITE');
const readerPub = String.fromEnvironment('READER_PUB');

Future<String> sha256Hex(List<int> bytes) async =>
    (await Sha256().hash(bytes)).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

// ignore: avoid_print
void say(String s) => print('[sealed] $s');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the phone seals exactly as the PC does (fixed vectors)', (tester) async {
    final v = await sealedVectors();
    for (final e in v.entries) {
      say('vector ${e.key}=${e.value}');
    }
    expect(v, expectedSealedVectors);
  });

  testWidgets('a vault sealed to the reader: backed up, then nothing readable is left here', (tester) async {
    if (serverUrl.isEmpty || readerPub.isEmpty) {
      say('skipped: no SYNC_SERVER or READER_PUB');
      return;
    }
    final base = await getTemporaryDirectory();
    final dir = await Directory('${base.path}/sealed_it_${DateTime.now().microsecondsSinceEpoch}').create(recursive: true);
    final svc = VaultService(storageDir: () async => dir);
    final session = await svc.create(pin: pb('sealdev1'), initialChunks: 512);

    VaultItem meta(String id, String title, String mime, VaultCategory c, {bool favourite = false}) => VaultItem(
          id: id,
          title: title,
          category: c,
          mimeType: mime,
          fileSizeBytes: 0,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
          isFavorite: favourite,
        );

    final rng = Random(2026);
    Uint8List random(int n) => Uint8List.fromList(List.generate(n, (_) => rng.nextInt(256)));
    final files = {
      'river crossing.mp4': (random(3 * 1024 * 1024 + 777), 'video/mp4', VaultCategory.video, false),
      'statement.pdf': (random(400000), 'application/pdf', VaultCategory.document, false),
      'keep this one.jpg': (random(1100000), 'image/jpeg', VaultCategory.image, true),
    };
    var i = 0;
    for (final MapEntry(key: name, value: (data, mime, cat, fav)) in files.entries) {
      await session.importBytes(data, meta('item-${i++}', name, mime, cat, favourite: fav));
      say('sha256 $name ${await sha256Hex(data)}');
    }
    const note = 'Met at the bridge. Not sealed: notes stay on the phone.';
    await session.upsertItem(meta('note-1', 'Field notes', 'text/plain', VaultCategory.note).copyWith(content: note));
    say('sha256 Field notes ${await sha256Hex(utf8.encode(note))}');

    final sync = VaultSync();
    final rs = VaultSync.newRecoverySecret();
    await sync.connect(session, server: serverUrl, invite: invite.isEmpty ? null : invite, recoverySecret: rs);
    final first = await sync.backupAll(session);
    expect(first.uploaded, 4);

    // The reader's announcement, as `reader join` makes it: signed with the
    // recovery code, from a device of its own. Only the public key is here.
    final account = sync.status(session).account!;
    final api = SyncApi(Uri.parse(serverUrl));
    final readerDevice = await recoverAccess(api, account, rs);
    await useIdentity(api, readerDevice);
    final re = await SyncEngine.create(api: api, keys: await readerDevice.keys(), journal: MemoryJournalStore());
    final pub = unhex(readerPub);
    await re.publishReaderKey(
        await ReaderAnnouncement.make(key: (await RecoveryKeys.fromSecret(rs)).signing, account: account, publicKey: pub));
    api.close();

    await sync.backupAll(session);
    final offer = SealedSettings.offer(session)!;
    say('offered fingerprint ${offer['fp']}');
    expect(offer['fp'], await readerFingerprint(pub));
    await sync.acceptReaderKey(session);
    expect(SealedSettings.needsStartOver(session), isTrue);

    final rs2 = VaultSync.newRecoverySecret();
    await sync.startOver(session, rs, newSecret: rs2);
    expect(SealedSettings.needsStartOver(session), isFalse);
    say('account=${sync.status(session).account}');
    // A throwaway test account: printing its recovery code lets the PC side join it.
    say('secret=${hex(rs2)}');

    final kept = await sync.backupAll(session);
    say('released ${kept.released}');
    expect(VaultSync.keepSettings(session).mode, KeepMode.nothing);
    expect(kept.released, 2, reason: 'the video and the PDF; the favourite and the note stay');
    final everything = jsonEncode([session.extras, for (final e in session.entries) e.item.toMap()]);
    for (final word in ['river crossing', 'statement']) {
      expect(everything.contains(word), isFalse, reason: '"$word" is still in the vault');
    }
    for (final e in session.entries.where((e) => e.isReleased)) {
      expect(e.fileKey, isNull);
      await expectLater(sync.fetchBack(session, e.item.id), throwsA(isA<SealedItemsException>()));
    }
    expect(session.entryById('note-1')!.item.content, note);

    // Locked and opened again: still sealed away.
    await svc.lock();
    final again = (await svc.unlockWithPin(pb('sealdev1')))!;
    expect(VaultSync.sealedCount(again), 2);
    await svc.lock();
    await dir.delete(recursive: true);
    say('phone side done');
  });
}
