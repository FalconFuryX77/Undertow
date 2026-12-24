// The cover app, a gallery with a camera and a trimmer, on a real phone:
//  - the trimmer still trims (a clip of the chosen length in Movies/Clips);
//  - the gallery lists the phone's own pictures (a photo saved here shows,
//    with its thumbnail and full picture, and opens in the viewer);
//  - the strip door: a wrong order and the title do nothing, the right
//    order opens setup (no vault here);
//  - skins: choosing one is held until applied, then the launcher entry
//    switches (and back); every skin's icon is drawn, and timed; the
//    chooser shows them.
// Screenshots of the cover in each theme, every skin's icon and the chooser are saved
// to /sdcard/Download/cover-shots-<time>. The run deletes that folder, its
// own and no other, when it ends; to look at the pictures, run it with
// --dart-define=KEEP_SHOTS=true, pull them and delete the folder yourself.
//
// Run: tool/device_test.sh integration_test/cover_device_test.dart emulator-5554
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/cover/cover_settings.dart';
import 'package:gesture_unlock/cover/cover_theme.dart';
import 'package:gesture_unlock/cover/gallery_home_screen.dart';
import 'package:gesture_unlock/cover/gallery_source.dart';
import 'package:gesture_unlock/cover/skins.dart';
import 'package:gesture_unlock/cover/video_trimmer.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/screens/cover_choices_screen.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/theme/ui.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

import 'fixtures/media_fixtures.dart';

// A new folder each run: one left by an earlier install can't be written to.
final shots = '/sdcard/Download/cover-shots-${DateTime.now().millisecondsSinceEpoch}';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final boundary = GlobalKey();

  Future<void> until(WidgetTester t, bool Function() ok, String what, {int seconds = 30}) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    while (!ok()) {
      if (DateTime.now().isAfter(end)) fail('Timed out waiting for $what');
      await t.pump(const Duration(milliseconds: 200));
    }
  }

  Future<void> shot(WidgetTester t, String name) async {
    await t.pump(const Duration(milliseconds: 300));
    final png = await t.runAsync(() async {
      final r = boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final img = await r.toImage(pixelRatio: 2);
      final b = await img.toByteData(format: ui.ImageByteFormat.png);
      return b!.buffer.asUint8List();
    });
    try {
      await Directory(shots).create(recursive: true);
      await File('$shots/$name.png').writeAsBytes(png!);
    } catch (e) {
      // ignore: avoid_print
      print('[cover] screenshot $name not saved: $e');
    }
  }

  late VaultService svc;
  late UnlockProvider unlock;

  Widget app(Widget home) => MultiProvider(
        providers: [
          Provider<VaultService>.value(value: svc),
          ChangeNotifierProvider.value(value: unlock),
        ],
        child: RepaintBoundary(key: boundary, child: MaterialApp(key: UniqueKey(), home: home)),
      );

  setUpAll(() async {
    // ignore: avoid_print
    print('[cover] screenshots in $shots');
    final dir = await getTemporaryDirectory();
    final own = Directory('${dir.path}/cover_${DateTime.now().microsecondsSinceEpoch}')..createSync();
    svc = VaultService(storageDir: () async => own);
    unlock = UnlockProvider(vaultService: svc);
  });

  tearDownAll(() async {
    final dir = Directory(shots);
    if (const bool.fromEnvironment('KEEP_SHOTS') || !await dir.exists()) return;
    try {
      await dir.delete(recursive: true);
      // ignore: avoid_print
      print('[cover] $shots deleted');
    } catch (e) {
      // ignore: avoid_print
      print('[cover] $shots not deleted: $e');
    }
  });

  testWidgets('the trimmer still trims', (t) async {
    final dir = await getTemporaryDirectory();
    final src = File('${dir.path}/street_${DateTime.now().microsecondsSinceEpoch}.mp4');
    await src.writeAsBytes(base64.decode(clipMp4Base64));
    final uri = Uri.file(src.path).toString();
    final out = await VideoTrimmer.trim(uri, const Duration(milliseconds: 1000), const Duration(milliseconds: 2500), mute: true);
    final cut = await VideoTrimmer.info(out);
    expect(cut.duration.inMilliseconds, inInclusiveRange(1300, 2600));
    expect(await VideoTrimmer.delete(out), isTrue);
    await src.delete();
  });

  testWidgets('the gallery shows the phone\'s own pictures; themes; the viewer', (t) async {
    expect(await Gallery.source.access(), MediaAccess.all, reason: 'tool/device_test.sh grants READ_MEDIA_*');
    // A picture made here, saved as the cover camera saves its photos.
    final png = await t.runAsync(() async {
      final rec = ui.PictureRecorder();
      final c = Canvas(rec);
      c.drawRect(const Rect.fromLTWH(0, 0, 640, 480), Paint()..color = const Color(0xFF3B7DD8));
      c.drawCircle(const Offset(460, 140), 60, Paint()..color = const Color(0xFFFFD54F));
      final img = await rec.endRecording().toImage(640, 480);
      return (await img.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    });
    await Gallery.source.savePhoto(png!);
    final page = await Gallery.source.page(0, 20);
    final mine = page.firstWhere((m) => m.name.startsWith('IMG_') && !m.isVideo);
    expect(page.first, mine, reason: 'newest first');
    expect(await Gallery.source.thumbnail(mine, 256), isNotNull);
    expect(await Gallery.source.image(mine, 2560), isNotNull);

    CoverSettings.instance = CoverSettings(MemoryCoverStore());
    await CoverSettings.instance.load();
    try {
      await t.pumpWidget(app(const GalleryHomeScreen()));
      await until(t, () => find.byKey(const Key('cover-item-0')).evaluate().isNotEmpty, 'the grid');
      expect(find.text('Pictures'), findsOneWidget);
      expect(find.text('Today'), findsOneWidget);
      for (final theme in GalleryTheme.values) {
        await CoverSettings.instance.setTheme(theme);
        await t.pump(const Duration(seconds: 1));
        await shot(t, 'gallery-${theme.name}');
      }
      await t.tap(find.byKey(const Key('cover-item-0')));
      await until(t, () => find.byKey(const Key('viewer-pages')).evaluate().isNotEmpty, 'the viewer');
      await t.pump(const Duration(seconds: 2));
      await shot(t, 'viewer');
      expect(find.byKey(const Key('viewer-delete')), findsOneWidget);
      expect(find.byKey(const Key('viewer-share')), findsOneWidget);
    } finally {
      expect(await VideoTrimmer.delete(mine.uri), isTrue, reason: 'only the photo made here is removed');
    }
  });

  testWidgets('the strip door: wrong order and the title do nothing; the right order opens', (t) async {
    CoverSettings.instance = CoverSettings(MemoryCoverStore());
    await CoverSettings.instance.load();
    const order = [3, 7, 0, 9, 1, 5, 8, 2, 6, 4];
    await CoverSettings.instance.setDoor(order);
    await t.pumpWidget(app(const GalleryHomeScreen()));
    await until(t, () => unlock.stateKnown, 'the vault state');
    await t.pump(const Duration(seconds: 1));
    await shot(t, 'door-strip');

    Future<void> taps(List<int> places) async {
      for (final p in places) {
        await t.tap(find.byKey(Key('cover-strip-$p')));
        await t.pump(const Duration(milliseconds: 150));
      }
      await t.pump(const Duration(seconds: 1));
    }

    await taps([0, 1, 2, 3, 4, 5, 6, 7, 8, 9]);
    expect(find.byKey(const Key('setup-submit')), findsNothing, reason: 'wrong order');
    for (var i = 0; i < 3; i++) {
      await t.tap(find.byKey(const Key('cover-title')));
      await t.pump(const Duration(milliseconds: 120));
    }
    await t.pump(const Duration(seconds: 1));
    expect(find.byKey(const Key('setup-submit')), findsNothing, reason: 'the title is off while the strip is the way in');
    await taps(order);
    await until(t, () => find.byKey(const Key('setup-submit')).evaluate().isNotEmpty, 'setup through the strip');
    CoverSettings.instance = CoverSettings(MemoryCoverStore());
  });

  testWidgets('skins: every icon is drawn, and the launcher entry switches', (t) async {
    final watch = Stopwatch()..start();
    for (final k in Skin.all) {
      final png = await Skins.icon(k, size: 192);
      expect(png, isNotNull, reason: k.id);
      try {
        await Directory(shots).create(recursive: true);
        await File('$shots/icon-${k.id}.png').writeAsBytes(png!);
      } catch (_) {}
    }
    // ignore: avoid_print
    print('[cover] ${Skin.all.length} icons drawn and saved one by one in ${watch.elapsedMilliseconds} ms');
    var before = Skin.defaultSkin;
    expect((await Skins.state()).current, before);
    // The second of the list, the middle and the last.
    for (final k in [Skin.byId('album'), Skin.all[Skin.all.length ~/ 2], Skin.all.last]) {
      await Skins.choose(k);
      var s = await Skins.state();
      expect(s.current, before, reason: 'held until the app is left');
      expect(s.pending, k);
      watch.reset();
      await Skins.applyNow();
      final applied = watch.elapsedMilliseconds;
      watch.reset();
      s = await Skins.state();
      // ignore: avoid_print
      print('[cover] skin now ${s.current.id}, pending ${s.pending?.id}: switched in $applied ms, asked in ${watch.elapsedMilliseconds} ms');
      expect(s.current, k);
      expect(s.pending, isNull);
      before = k;
    }
    await Skins.choose(Skin.defaultSkin);
    await Skins.applyNow();
    expect((await Skins.state()).current, Skin.defaultSkin);
  });

  testWidgets('skins: the chooser fills with icons', (t) async {
    CoverSettings.instance = CoverSettings(MemoryCoverStore());
    final watch = Stopwatch()..start();
    await t.pumpWidget(RepaintBoundary(
      key: boundary,
      child: MaterialApp(theme: Ui.theme(), home: const CoverChoicesScreen()),
    ));
    await until(t, () => find.byType(Image).evaluate().length > 8, 'icons in view');
    // ignore: avoid_print
    print('[cover] chooser: ${find.byType(Image).evaluate().length} icons in view after ${watch.elapsedMilliseconds} ms');
    await shot(t, 'chooser-top');
    final list = find.byType(Scrollable).first;
    for (final (name, by) in [('middle', -700.0), ('end', -2000.0)]) {
      await t.drag(list, Offset(0, by));
      await t.pump(const Duration(seconds: 1));
      await shot(t, 'chooser-$name');
    }
    expect(find.byKey(Key('skin-${Skin.all.last.id}')), findsOneWidget);
  });
}
