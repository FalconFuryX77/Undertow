// "Keep on this phone" on a device, with the real preview maker (the
// isolated renderer for the photo, Media3 for the video), the real viewer
// and a real sync server reached through adb reverse.
//
// Run through tool/release_test.sh, which starts the server and removes
// everything it set up afterwards.
//
//   tool/device_test.sh integration_test/release_device_test.dart emulator-5554 \
//     --dart-define=SYNC_SERVER=http://127.0.0.1:8080
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/screens/file_viewer_screen.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/keep_less.dart';
import 'package:gesture_unlock/sync/previews.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

import 'fixtures/media_fixtures.dart';
import 'support/pins.dart';

const serverUrl = String.fromEnvironment('SYNC_SERVER');

Future<String> sha256Hex(List<int> bytes) async =>
    (await Sha256().hash(bytes)).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// A busy 3000x2000 picture, as PNG (about 330 KB: under the 1 MB a
/// release normally needs, which this run lowers).
Future<Uint8List> photoPng() async {
  final rec = ui.PictureRecorder();
  final c = ui.Canvas(rec);
  final r = Random(11);
  for (var i = 0; i < 6000; i++) {
    c.drawRect(
      ui.Rect.fromLTWH(r.nextDouble() * 3000, r.nextDouble() * 2000, 4 + r.nextDouble() * 60, 4 + r.nextDouble() * 60),
      ui.Paint()..color = ui.Color(0xFF000000 | r.nextInt(0xFFFFFF)),
    );
  }
  final img = await rec.endRecording().toImage(3000, 2000);
  return (await img.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
}

void say(String s) {
  // ignore: avoid_print
  print('[release] $s');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('previews only: originals go, kept copies open, offline says so, fetched back identical', (t) async {
    expect(serverUrl, isNotEmpty, reason: 'pass --dart-define=SYNC_SERVER=...');
    final base = await getTemporaryDirectory();
    final dir = await Directory('${base.path}/release_it_${DateTime.now().microsecondsSinceEpoch}').create(recursive: true);
    final svc = VaultService(storageDir: () async => dir);
    var s = await svc.create(pin: pb('release-device-1'), initialChunks: 512);
    final container = await svc.containerFile();

    VaultItem item(String id, String title, String mime, VaultCategory c) => VaultItem(
          id: id,
          title: title,
          category: c,
          mimeType: mime,
          fileSizeBytes: 0,
          createdAt: DateTime(2026, 1, 1),
          updatedAt: DateTime(2026, 1, 1),
        );

    final png = await photoPng();
    final mp4 = base64.decode(clipMp4Base64);
    final originals = {'photo': png, 'clip': Uint8List.fromList(mp4)};
    await s.importBytes(png, item('photo', 'street.png', 'image/png', VaultCategory.image));
    await s.importBytes(Uint8List.fromList(mp4), item('clip', 'clip.mp4', 'video/mp4', VaultCategory.video));
    for (final e in originals.entries) {
      say('in ${e.key} ${e.value.length} B sha256 ${await sha256Hex(e.value)}');
    }

    // The real preview maker. The video fixture is small (3 s), so this
    // run lowers the sizes below which nothing is released or previewed.
    final sync = VaultSync(
      previews: const PlatformPreviewMaker(imageMin: 0, videoMin: 0, audioMin: 0, maxRatio: 100),
    )..releaseMinBytes = 0;
    await sync.connect(s, server: serverUrl, recoverySecret: VaultSync.newRecoverySecret());
    final first = await sync.backupAll(s);
    expect(first.uploaded, 2);
    final size = await container.length();

    await sync.setKeep(s, KeepMode.previewsOnly);
    final second = await sync.backupAll(s);
    say('second backup: released ${second.released} (${second.releasedBytes} B)');
    expect(second.released, 2);
    expect({for (final e in s.entries) if (e.isReleased) e.item.id}, {'photo', 'clip'});
    expect(await container.length(), size, reason: 'the vault file keeps its size');

    // Lock, unlock: still released, kept copies there.
    await svc.lock();
    s = (await svc.unlockWithPin(pb('release-device-1')))!;
    for (final id in ['photo', 'clip']) {
      final rl = s.entryById(id)!.released!;
      say('kept copy of $id: ${rl.previewLength} B ${rl.previewMime}');
      expect(rl.previewKey, isNotNull);
    }

    final vault = VaultProvider(vaultService: svc);
    final unlock = UnlockProvider(vaultService: svc);
    Future<void> open(String id) => t.pumpWidget(MultiProvider(
          providers: [
            Provider<VaultService>.value(value: svc),
            ChangeNotifierProvider.value(value: vault),
            ChangeNotifierProvider.value(value: unlock),
          ],
          child: MaterialApp(key: UniqueKey(), home: FileViewerScreen(item: s.entryById(id)!.item)),
        ));
    Future<void> until(bool Function() ok, String what, {int seconds = 30}) async {
      final end = DateTime.now().add(Duration(seconds: seconds));
      while (!ok()) {
        if (DateTime.now().isAfter(end)) {
          final shown = find.byType(Text).evaluate().map((e) => (e.widget as Text).data).whereType<String>().join(' | ');
          fail('Timed out waiting for $what. On screen: $shown');
        }
        await t.pump(const Duration(milliseconds: 200));
      }
    }

    String text(String key) => (t.widget<Text>(find.byKey(Key(key)))).data ?? '';
    int secs(String clock) => clock.split(':').map(int.parse).fold(0, (a, b) => a * 60 + b);

    // The photo's kept copy opens in the viewer (decoded in the sandbox).
    await open('photo');
    await until(() => find.byKey(const Key('image-sandboxed')).evaluate().isNotEmpty ||
        find.byKey(const Key('image-error')).evaluate().isNotEmpty, 'the photo');
    expect(find.byKey(const Key('image-error')), findsNothing);
    final shown = t.widget<RawImage>(find.byKey(const Key('image-sandboxed'))).image!;
    say('photo kept copy shown at ${shown.width}x${shown.height}');
    expect(shown.width, 1600, reason: 'the kept copy, not the 3000 px original');
    expect(find.byKey(const Key('released-banner')), findsOneWidget);

    // The video's kept copy plays.
    await open('clip');
    await until(() => find.byKey(const Key('media-duration')).evaluate().isNotEmpty ||
        find.byKey(const Key('media-error')).evaluate().isNotEmpty, 'the video');
    expect(find.byKey(const Key('media-error')), findsNothing);
    expect(secs(text('media-duration')), 3);
    await until(() => secs(text('media-position')) >= 1, 'the video to play');
    say('video kept copy plays, duration ${text('media-duration')}');
    expect(find.byKey(const Key('released-banner')), findsOneWidget);

    // Offline: the fetch says only the preview is here.
    final cfg = Map<String, dynamic>.from(s.extras['sync.config'] as Map);
    await s.putExtra('sync.config', {...cfg, 'server': 'http://127.0.0.1:1'});
    await open('photo');
    await until(() => find.byKey(const Key('fetch-full')).evaluate().isNotEmpty, 'the fetch action');
    await t.tap(find.byKey(const Key('fetch-full')));
    await until(() => find.byKey(const Key('fetch-error')).evaluate().isNotEmpty, 'the offline message', seconds: 60);
    expect(text('fetch-error'), startsWith('Only the preview is on this phone.'));
    say('offline: ${text('fetch-error')}');
    await t.tap(find.byKey(const Key('fetch-close')));
    await t.pump(const Duration(milliseconds: 300));
    expect(s.entryById('photo')!.isReleased, isTrue);

    // Online: fetched through the screen, then the other through the API.
    await s.putExtra('sync.config', cfg);
    await t.tap(find.byKey(const Key('fetch-full')));
    await until(() => find.byKey(const Key('fetch-dialog')).evaluate().isEmpty, 'the fetch', seconds: 60);
    await until(() => find.byKey(const Key('released-banner')).evaluate().isEmpty, 'the full size');
    await sync.fetchBack(s, 'clip');
    for (final e in originals.entries) {
      final got = await s.readAll(s.entryById(e.key)!);
      final h = await sha256Hex(got);
      say('fetched ${e.key} ${got.length} B sha256 $h');
      expect(h, await sha256Hex(e.value), reason: e.key);
    }
    expect(await container.length(), size, reason: 'the vault file keeps its size');
    say('vault file ${await container.length()} B throughout');

    await t.pumpWidget(const SizedBox());
    await svc.lock();
    await dir.delete(recursive: true);
  });
}
