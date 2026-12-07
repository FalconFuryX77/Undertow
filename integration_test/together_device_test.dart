// The features together on one vault, on a real device or emulator (each
// was tested alone before): the cover's doors, storage shells, backup,
// sealed mode with a reader on the PC, losing two shells, the duress PIN.
//
// Run through tool/together_test.sh, which installs the shells first, runs
// the server and the reader on the PC, uninstalls two shells when this test
// asks, and checks the shells' bytes from outside before and after the
// duress PIN. The test and the script talk through lines printed here
// ("[together] ...") and files the script writes into the app's folder.
//
// Small storage pieces (cap 8 MiB) so a few tens of MB span many shells.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/cover/cover_settings.dart';
import 'package:gesture_unlock/cover/gallery_source.dart';
import 'package:gesture_unlock/cover/video_trimmer.dart';
import 'package:gesture_unlock/main.dart' as app;
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/keep_less.dart';
import 'package:gesture_unlock/sync/sealed_mode.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/vault/eraser.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/shells/android_shells.dart';
import 'package:gesture_unlock/vault/shells/piece_sizes.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:sync_core/sync_core.dart';

import 'support/pins.dart';

const serverUrl = String.fromEnvironment('SYNC_SERVER');
const readerPub = String.fromEnvironment('READER_PUB');

const realPin = 'together1';
const duressPin = 'together9';
const note = 'Meet at the old mill. Notes stay on the phone.';
const mb = 1024 * 1024;

// ignore: avoid_print
void say(String s) => print('[together] $s');

Future<String> sha256Hex(List<int> bytes) async =>
    (await Sha256().hash(bytes)).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final crypto = VaultCrypto(
    binding: AndroidDeviceBinding(),
    growChunks: 16,
    shells: const AndroidShellHost(),
    pieceSizes: PieceSizes(capBytes: 8 * mb),
  );

  Future<void> waitFor(
    WidgetTester t,
    Finder f, {
    Duration timeout = const Duration(seconds: 45),
    bool gone = false,
  }) async {
    final end = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await t.pump();
      if (f.evaluate().isEmpty == gone) return;
    }
    final onScreen = find
        .byType(Text)
        .evaluate()
        .map((e) => (e.widget as Text).data)
        .whereType<String>()
        .where((s) => s.trim().isNotEmpty)
        .toSet()
        .join(' | ');
    throw TestFailure('Timed out waiting for ${gone ? 'absence of ' : ''}$f. On screen: $onScreen');
  }

  Future<void> settle(WidgetTester t, [int ms = 600]) async {
    for (var i = 0; i < ms ~/ 100; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await t.pump();
    }
  }

  Future<void> tapWhenReady(WidgetTester t, Finder f) async {
    await waitFor(t, f);
    await settle(t, 700);
    await t.ensureVisible(f);
    await settle(t, 300);
    await t.tap(f);
    await t.pump();
  }

  Future<void> enterPin(WidgetTester t, String pin) async {
    await waitFor(t, find.text('Unlock'));
    await settle(t, 500);
    await typePin(t, pin);
    await settle(t, 300);
    await tapWhenReady(t, find.text('Unlock'));
  }

  /// The default door: three quick taps on the cover's title.
  Future<void> titleDoor(WidgetTester t) async {
    final title = find.byKey(const Key('cover-title'));
    await waitFor(t, title);
    await settle(t, 700);
    for (var i = 0; i < 3; i++) {
      await t.tap(title, warnIfMissed: false);
      await t.pump(const Duration(milliseconds: 120));
    }
  }

  Future<void> stripDoor(WidgetTester t, List<int> order) async {
    await waitFor(t, find.byKey(const Key('cover-strip-0')));
    await settle(t, 700);
    for (final p in order) {
      await t.tap(find.byKey(Key('cover-strip-$p')));
      await t.pump(const Duration(milliseconds: 150));
    }
  }

  Future<void> lock(WidgetTester t) async {
    await tapWhenReady(t, find.byTooltip('Lock'));
    await waitFor(t, find.text('Add'), gone: true);
    await waitFor(t, find.byKey(const Key('cover-title')));
  }

  /// Waits until the script has written [name] into the app's folder.
  Future<void> waitForScript(WidgetTester t, String name, {int seconds = 300}) async {
    final f = File('${(await getApplicationSupportDirectory()).path}/$name');
    for (var i = 0; i < seconds * 2; i++) {
      if (await f.exists()) {
        await f.delete();
        return;
      }
      await settle(t, 500);
    }
    throw TestFailure('the script never wrote $name');
  }

  testWidgets('cover doors, shells, sealed backup, two shells lost, duress', (t) async {
    expect(serverUrl, isNotEmpty, reason: 'run through tool/together_test.sh');
    expect(readerPub, isNotEmpty, reason: 'run through tool/together_test.sh');
    final svc = VaultService(crypto: crypto);
    final container = await svc.containerFile();
    if (await container.exists()) await container.delete();
    await const FlutterSecureStorage().deleteAll();
    await CoverSettings.instance.load();
    await CoverSettings.instance.setDoor(null);
    final installed = await const AndroidShellHost().installed();
    say('shells installed: $installed');
    expect(installed.length, greaterThanOrEqualTo(6), reason: 'tool/together_test.sh installs them');

    // ── A vault made small (setup's smallest starting size, 128 MB, is
    //    larger than this test's 8 MiB pieces), then in through the cover ──
    await svc.create(pin: pb(realPin), initialChunks: 2);
    await svc.lock();
    await CoverSettings.instance.load();
    runAppWith(svc, setUp: true);
    await titleDoor(t);
    await enterPin(t, realPin);
    await waitFor(t, find.text('Add'), timeout: const Duration(seconds: 90));
    var s = svc.session!;

    // The vault locks itself after a minute without a touch; what follows
    // runs without touching the screen, as a backup does.
    final unlock = Provider.of<UnlockProvider>(t.element(find.text('Add')), listen: false);
    late final Map<String, (Uint8List, String, VaultCategory, bool)> files;
    late final List<int> used;
    await unlock.holdingInactivityLock(() async {
      // ── Material: more than the main piece holds, so it spreads over shells ──
      final rng = Random(77);
      Uint8List random(int n) => Uint8List.fromList(List.generate(n, (_) => rng.nextInt(256)));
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
      files = <String, (Uint8List, String, VaultCategory, bool)>{
        'bridge at dawn.mp4': (random(9 * mb + 123), 'video/mp4', VaultCategory.video, false),
        'patrol route.mp4': (random(7 * mb + 77), 'video/mp4', VaultCategory.video, false),
        'witness statement.pdf': (random(3 * mb + 5), 'application/pdf', VaultCategory.document, false),
        'keep on phone.jpg': (random(2 * mb + 9), 'image/jpeg', VaultCategory.image, true),
      };
      var i = 0;
      for (final MapEntry(key: name, value: (data, mime, cat, fav)) in files.entries) {
        final item = meta('t${i++}', name, mime, cat, favourite: fav);
        while (true) {
          try {
            await s.importBytes(data, item);
            break;
          } on NeedsMoreShellsException catch (e) {
            final free = await s.freeShells();
            final want = s.hasShells ? e.shells : e.shells + 2;
            if (free.length < want) throw TestFailure('needs $want more shells, ${free.length} installed');
            await s.attachShells(free.take(want).toList());
          }
        }
        say('sha256 $name ${await sha256Hex(data)}');
      }
      await s.upsertItem(meta('note', 'Field notes', 'text/plain', VaultCategory.note).copyWith(content: note));
      say('sha256 Field notes ${await sha256Hex(utf8.encode(note))}');
      used = [
        for (final p in s.storagePieces)
          if (p.shell >= 0) p.shell,
      ];
      say('pieces ${[for (final p in s.storagePieces) '${p.role}@${p.shell}:${p.bytes}'].join(',')}');
      expect(used.length, greaterThanOrEqualTo(4), reason: 'data shells and two parity shells');

      // ── Backup, then sealed to the reader on the PC ──
      final sync = VaultSync();
      final rs = VaultSync.newRecoverySecret();
      await sync.connect(s, server: serverUrl, recoverySecret: rs);
      expect((await sync.backupAll(s)).uploaded, 5);
      final account = sync.status(s).account!;
      final api = SyncApi(Uri.parse(serverUrl));
      final readerDevice = await recoverAccess(api, account, rs);
      await useIdentity(api, readerDevice);
      final re = await SyncEngine.create(api: api, keys: await readerDevice.keys(), journal: MemoryJournalStore());
      await re.publishReaderKey(
        await ReaderAnnouncement.make(
          key: (await RecoveryKeys.fromSecret(rs)).signing,
          account: account,
          publicKey: unhex(readerPub),
        ),
      );
      api.close();
      await sync.backupAll(s);
      say('offered fingerprint ${SealedSettings.offer(s)?['fp']}');
      await sync.acceptReaderKey(s);
      final rs2 = VaultSync.newRecoverySecret();
      await sync.startOver(s, rs, newSecret: rs2);
      say('secret=${hex(rs2)}');
      final kept = await sync.backupAll(s);
      say('released ${kept.released}');
      expect(VaultSync.keepSettings(s).mode, KeepMode.nothing);
      expect(kept.released, 3, reason: 'the two videos and the PDF; the favourite and the note stay');
    });

    // ── Locked, and in again through the default door ──
    await settle(t, 1500);
    await lock(t);
    await titleDoor(t);
    await enterPin(t, realPin);
    await waitFor(t, find.text('Add'));
    s = svc.session!;
    expect(VaultSync.sealedCount(s), 3);
    expect(find.text('Field notes'), findsOneWidget);
    expect(find.text('bridge at dawn.mp4'), findsNothing, reason: 'sealed items are not listed');

    // ── Once through the strip door ──
    const order = [4, 1, 8, 0, 6, 2, 9, 3, 7, 5];
    await CoverSettings.instance.setDoor(order);
    await lock(t);
    await stripDoor(t, order);
    await enterPin(t, realPin);
    await waitFor(t, find.text('Add'));
    await CoverSettings.instance.setDoor(null);

    // ── Two shells lost (the script uninstalls them), and opened again ──
    final lose = used.take(2).toList();
    await lock(t);
    say('lose shells ${lose.join(' ')}');
    await waitForScript(t, 'together_lost');
    await titleDoor(t);
    await enterPin(t, realPin);
    await waitFor(t, find.text('Add'), timeout: const Duration(seconds: 90));
    s = svc.session!;
    say('lost after reopening: ${s.lostShells}');
    expect(s.lostShells.toSet(), lose.toSet());
    final fav = s.entryById('t3')!;
    expect(
      await sha256Hex(await s.readAll(fav)),
      await sha256Hex(files['keep on phone.jpg']!.$1),
      reason: 'the favourite reads back with two shells gone',
    );
    expect(s.entryById('note')!.item.content, note);

    // ── Duress PIN at the lock screen ──
    await s.setDuressPin(pb(duressPin));
    await settle(t, 500);
    final size = await container.length();
    await lock(t);
    say('snapshot');
    await waitForScript(t, 'together_snapshot');
    await titleDoor(t);
    await enterPin(t, duressPin);
    await waitFor(t, find.text('Unlock'), gone: true, timeout: const Duration(seconds: 30));
    await waitFor(t, find.byKey(const Key('cover-title')));
    for (var k = 0; k < 600 && await PhoneEraser.pending(); k++) {
      await settle(t, 200);
    }
    expect(await PhoneEraser.pending(), isFalse);
    expect(await container.length(), size, reason: 'the vault file stays, overwritten, at its size');
    for (final pin in [realPin, duressPin]) {
      try {
        final opened = await VaultContainer(container, crypto).unlockWithPin(pb(pin));
        expect(opened, isNull, reason: 'no PIN opens anything after the erase');
      } on ShellsMissingException {
        // Nothing can be read either.
      }
    }
    // The cover is still a gallery, and its door does nothing.
    final png = await t.runAsync(() async {
      final rec = ui.PictureRecorder();
      Canvas(rec).drawRect(const Rect.fromLTWH(0, 0, 320, 240), Paint()..color = const Color(0xFF2E7D32));
      final img = await rec.endRecording().toImage(320, 240);
      return (await img.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    });
    await Gallery.source.savePhoto(png!);
    runAppWith(svc, setUp: true);
    await waitFor(t, find.byKey(const Key('cover-item-0')), timeout: const Duration(seconds: 30));
    await titleDoor(t);
    await settle(t, 1500);
    expect(find.text('Unlock'), findsNothing, reason: 'after an erase the door does nothing');
    final mine = (await Gallery.source.page(0, 5)).firstWhere((m) => m.name.startsWith('IMG_') && !m.isVideo);
    expect(await VideoTrimmer.delete(mine.uri), isTrue, reason: 'only the photo made here is removed');
    say('done');
  });
}

/// The app as main.dart starts it, with this test's vault service (small
/// storage pieces). [setUp]: a container is there (set up, or erased).
void runAppWith(VaultService svc, {bool setUp = false}) =>
    runApp(app.SecretVaultApp(isSetupComplete: setUp, vaultService: svc));
