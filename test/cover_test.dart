// Stage 5, the cover: a gallery whose ways in to the vault's PIN screen
// show nothing, right or wrong; the strip door's rule; themes that only
// restyle; the skins in the manifest and their switch; the vault's starting
// size at setup. On a phone: integration_test/cover_device_test.dart.
import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/cover/cover_settings.dart';
import 'package:gesture_unlock/cover/cover_settings_screen.dart';
import 'package:gesture_unlock/cover/cover_theme.dart';
import 'package:gesture_unlock/cover/door.dart';
import 'package:gesture_unlock/cover/gallery_home_screen.dart';
import 'package:gesture_unlock/cover/gallery_source.dart';
import 'package:gesture_unlock/cover/skins.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/screens/cover_choices_screen.dart';
import 'package:gesture_unlock/screens/setup_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/auto_backup.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';
import 'package:xml/xml.dart';

import 'support/away.dart' show leaveApp, returnToApp;
import 'support/pins.dart';

/// The phone's pictures, without a phone.
class FakeGallery implements GallerySource {
  final List<MediaItem> items;
  MediaAccess granted;
  int asked = 0;

  /// The answer at Android's prompt, if not [granted] as it was.
  MediaAccess? atPrompt;

  /// Holds back the lists asked for from now on, until completed.
  Completer<void>? held;

  /// Lists asked for from now on can't be read.
  bool failing = false;
  FakeGallery(int n, {this.granted = MediaAccess.all})
      : items = [
          for (var i = 0; i < n; i++)
            MediaItem(
              id: i,
              uri: 'content://media/external/images/media/$i',
              name: 'IMG_$i.jpg',
              mime: 'image/jpeg',
              isVideo: i % 5 == 4,
              added: DateTime.now().subtract(Duration(hours: i * 7)),
              duration: const Duration(seconds: 12),
            ),
        ];

  @override
  Future<MediaAccess> access() async => granted;
  @override
  Future<MediaAccess> askAccess() async {
    asked++;
    return granted = atPrompt ?? granted;
  }

  @override
  Future<void> openSettings() async {}
  @override
  Future<List<MediaItem>> page(int offset, int limit) async {
    if (failing) throw PlatformException(code: 'page');
    await held?.future;
    return items.skip(offset).take(limit).toList();
  }

  @override
  Future<Uint8List?> thumbnail(MediaItem item, int size) async => null;
  @override
  Future<Uint8List?> image(MediaItem item, int maxSide) async => null;
  @override
  Future<void> share(List<MediaItem> items) async {}
  @override
  Future<bool> delete(List<MediaItem> items) async => false;
  @override
  Future<bool> get systemConfirms async => true;
  @override
  Future<void> savePhoto(Uint8List jpeg) async {}
}

/// Every route pushed.
class Pushes extends NavigatorObserver {
  final List<Route<dynamic>> pushed = [];
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => pushed.add(route);
}

const order = [3, 7, 0, 9, 1, 5, 8, 2, 6, 4];

void main() {
  group('the strip door rule', () {
    final t0 = DateTime(2026, 12, 7, 12);
    DateTime at(int ms) => t0.add(Duration(milliseconds: ms));

    test('the ten places in the order open it; any other order does not', () {
      final d = StripDoor(order);
      for (var i = 0; i < 9; i++) {
        expect(d.tap(order[i], at(i * 300)), isFalse);
      }
      expect(d.tap(order[9], at(2700)), isTrue);

      final wrong = StripDoor(order);
      final swapped = [...order]..[0] = order[1]..[1] = order[0];
      var opened = false;
      for (var i = 0; i < 10; i++) {
        opened |= wrong.tap(swapped[i], at(i * 300));
      }
      expect(opened, isFalse);
      // Nine right taps then a wrong one, or the order missing one: no.
      final short = StripDoor(order);
      for (var i = 0; i < 9; i++) {
        opened |= short.tap(order[i], at(i * 300));
      }
      opened |= short.tap(order[8], at(3000));
      expect(opened, isFalse);
    });

    test('wrong taps before the order do not spoil it (the last ten count)', () {
      final d = StripDoor(order);
      for (var i = 0; i < 7; i++) {
        d.tap(i, at(i * 200));
      }
      var opened = false;
      for (var i = 0; i < 10; i++) {
        opened = d.tap(order[i], at(2000 + i * 300));
      }
      expect(opened, isTrue);
    });

    test('a pause over five seconds starts again', () {
      final d = StripDoor(order);
      for (var i = 0; i < 5; i++) {
        d.tap(order[i], at(i * 300));
      }
      var opened = false;
      for (var i = 5; i < 10; i++) {
        opened = d.tap(order[i], at(1200 + 5100 + i * 300));
      }
      expect(opened, isFalse);
    });

    test('an order uses each of the ten places once; stored and read back', () {
      expect(StripDoor.isValidOrder(order), isTrue);
      expect(StripDoor.isValidOrder([0, 0, 1, 2, 3, 4, 5, 6, 7, 8]), isFalse);
      expect(StripDoor.isValidOrder([0, 1, 2]), isFalse);
      expect(StripDoor.isValidOrder([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]), isFalse);
      expect(() => StripDoor([1, 1, 1, 1, 1, 1, 1, 1, 1, 1]), throwsArgumentError);
      expect(StripDoor.decode(StripDoor.encode(order)), order);
      expect(StripDoor.decode('1,2,x'), isNull);
      expect(StripDoor.decode(null), isNull);
    });

    test('the title: three quick taps, not slow ones', () {
      final quick = TitleTaps();
      expect([quick.tap(at(0)), quick.tap(at(300)), quick.tap(at(600))], [false, false, true]);
      final slow = TitleTaps();
      expect([slow.tap(at(0)), slow.tap(at(900)), slow.tap(at(1800))], [false, false, false]);
    });
  });

  group('the gallery cover', () {
    late Directory tmp;
    late VaultService vault;
    late UnlockProvider unlock;
    late FakeGallery gallery;
    late Pushes pushes;
    final calls = <MethodCall>[];

    setUp(() async {
      FlutterSecureStorage.setMockInitialValues({});
      tmp = await Directory.systemTemp.createTemp('cover_test');
      vault = VaultService(
        crypto: VaultCrypto(
          binding: FixedDeviceBinding(Uint8List.fromList(List.filled(32, 9))),
          pinParams: KdfParams.testing,
          growChunks: 8,
        ),
        storageDir: () async => tmp,
      );
      gallery = FakeGallery(30);
      Gallery.source = gallery;
      CoverSettings.instance = CoverSettings(MemoryCoverStore());
      await CoverSettings.instance.load(askSkin: false);
      pushes = Pushes();
      calls.clear();
      // Haptics and system sounds go through this channel: any call is feedback.
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (c) async {
          calls.add(c);
          return null;
        },
      );
    });

    tearDown(() async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
      Gallery.source = MediaStoreGallery();
      unlock.dispose();
      await tmp.delete(recursive: true);
    });

    Future<void> start(WidgetTester t, {bool setUp = true, bool firstFrameOnly = false}) async {
      t.view.physicalSize = const Size(1080, 2340);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.runAsync(() async {
        if (setUp) {
          await vault.create(pin: pb('48291357'), initialChunks: 24);
          await vault.lock();
        }
        unlock = UnlockProvider(
          vaultService: vault,
          authService: AuthService(),
          shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
          afterLock: () async {},
        );
        for (var i = 0; i < 100 && !unlock.stateKnown; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await t.pumpWidget(MultiProvider(
        providers: [
          Provider<VaultService>.value(value: vault),
          ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
          ChangeNotifierProvider<VaultProvider>(create: (_) => VaultProvider(vaultService: vault)),
          Provider<AutoBackup>(create: (_) => AutoBackup(vaults: vault), dispose: (_, a) => a.dispose()),
        ],
        child: MaterialApp(navigatorObservers: [pushes], home: const RepaintBoundary(child: GalleryHomeScreen())),
      ));
      if (!firstFrameOnly) {
        await t.pump();
        await t.pump(const Duration(seconds: 1));
      }
      pushes.pushed.clear();
    }

    Future<void> tapStrip(WidgetTester t, List<int> places) async {
      for (final p in places) {
        await t.tap(find.byKey(Key('cover-strip-$p')));
        await t.pump(const Duration(milliseconds: 50));
      }
    }

    Future<void> tapTitle(WidgetTester t) async {
      for (var i = 0; i < 3; i++) {
        await t.tap(find.byKey(const Key('cover-title')));
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    Future<Uint8List> picture(WidgetTester t) async {
      final r = t.renderObject<RenderRepaintBoundary>(
          find.descendant(of: find.byType(MaterialApp), matching: find.byType(RepaintBoundary)).first);
      return (await t.runAsync(() async {
        final img = await r.toImage();
        return (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
      }))!;
    }

    bool lockScreenShown() => find.text('Unlock').evaluate().isNotEmpty;

    bool saysNone() => find.text('No photos or videos yet').evaluate().isNotEmpty;

    /// The next frames, one by one, look like [blank]: the very first one,
    /// drawn before anything is known, with the strip and nothing else.
    Future<void> staysBlank(WidgetTester t, Uint8List blank) async {
      for (var i = 1; i <= 8; i++) {
        await t.pump();
        expect(saysNone(), isFalse, reason: 'frame $i');
        expect(await picture(t), blank, reason: 'frame $i');
      }
    }

    /// Frame by frame to the pictures; the strip stays where it is.
    Future<void> picturesCome(WidgetTester t) async {
      final strip = t.getRect(find.byKey(const Key('cover-strip')));
      for (var i = 1; i <= 8; i++) {
        await t.pump();
        expect(saysNone(), isFalse, reason: 'frame $i');
        expect(t.getRect(find.byKey(const Key('cover-strip'))), strip, reason: 'frame $i');
      }
      await t.pump(const Duration(seconds: 1));
      expect(find.byKey(const Key('cover-item-0')), findsOneWidget);
    }

    Future<void> staysNone(WidgetTester t) async {
      for (var i = 1; i <= 8; i++) {
        await t.pump();
        expect(saysNone(), isTrue, reason: 'frame $i');
      }
      await t.pump(const Duration(seconds: 1));
      expect(saysNone(), isTrue);
    }

    void leaveAndReturn(WidgetTester t) {
      leaveApp(t);
      returnToApp(t);
    }

    testWidgets('lists the pictures by day, with the strip of ten on top; access asked only if missing', (t) async {
      await start(t);
      expect(find.text('Today'), findsOneWidget);
      expect(find.byKey(const Key('cover-item-0')), findsOneWidget);
      for (var i = 0; i < 10; i++) {
        expect(find.byKey(Key('cover-strip-$i')), findsOneWidget);
      }
      expect(gallery.asked, 0, reason: 'already allowed: no prompt');
    });

    for (final prompt in [false, true]) {
      testWidgets(
          'until the list is read the strip and nothing else, then the pictures'
          '${prompt ? '; also with access just given at Android\'s prompt' : ''}', (t) async {
        if (prompt) {
          gallery
            ..granted = MediaAccess.none
            ..atPrompt = MediaAccess.all;
        }
        gallery.held = Completer();
        await start(t, firstFrameOnly: true);
        expect(saysNone(), isFalse);
        await staysBlank(t, await picture(t));
        expect(gallery.asked, prompt ? 1 : 0);
        gallery.held!.complete();
        await picturesCome(t);
      });
    }

    testWidgets('a phone without pictures: says so once the empty list is read, not before', (t) async {
      gallery.items.clear();
      gallery.held = Completer();
      await start(t, firstFrameOnly: true);
      expect(saysNone(), isFalse);
      await staysBlank(t, await picture(t));
      final strip = t.getRect(find.byKey(const Key('cover-strip')));
      gallery.held!.complete();
      await t.pump();
      await staysNone(t);
      expect(t.getRect(find.byKey(const Key('cover-strip'))), strip);
    });

    testWidgets('a list that can\'t be read is not "none": nothing is said, and pictures already there stay', (t) async {
      gallery.failing = true;
      await start(t, firstFrameOnly: true);
      expect(saysNone(), isFalse);
      await staysBlank(t, await picture(t));
      gallery.failing = false;
      leaveAndReturn(t);
      await picturesCome(t);
      gallery.failing = true;
      leaveAndReturn(t);
      await picturesCome(t);
    });

    testWidgets('known to have none: still says so while it reads again, until there is a picture', (t) async {
      gallery.items.clear();
      await start(t);
      expect(saysNone(), isTrue);
      gallery.failing = true;
      leaveAndReturn(t);
      await staysNone(t);
      gallery.failing = false;
      for (final taken in [0, 1]) {
        gallery.held = Completer();
        leaveAndReturn(t);
        await staysNone(t);
        gallery.items.addAll(FakeGallery(taken).items);
        gallery.held!.complete();
        await t.pump();
        if (taken == 0) await staysNone(t);
      }
      await picturesCome(t);
    });

    testWidgets('access taken away and given again: what was known before no longer counts', (t) async {
      gallery.items.clear();
      await start(t, firstFrameOnly: true);
      final blank = await picture(t);
      await t.pump();
      await staysNone(t);
      gallery.granted = MediaAccess.none;
      leaveAndReturn(t);
      await t.pump();
      expect(find.byKey(const Key('cover-allow')), findsOneWidget);
      gallery
        ..granted = MediaAccess.all
        ..held = Completer()
        ..items.addAll(FakeGallery(30).items);
      await t.tap(find.byKey(const Key('cover-allow')));
      await staysBlank(t, blank);
      gallery.held!.complete();
      await picturesCome(t);
    });

    for (final (state, make) in <(String, void Function())>[
      ('is not read yet', () => gallery.held = Completer()),
      ('can\'t be read', () => gallery.failing = true),
      ('is empty', () => gallery.items.clear()),
    ]) {
      testWidgets('both ways in work while the list $state', (t) async {
        make();
        await start(t);
        await tapTitle(t);
        await t.pump(const Duration(seconds: 1));
        expect(lockScreenShown(), isTrue);
        t.state<NavigatorState>(find.byType(Navigator)).pop();
        await t.pump();
        await t.pump(const Duration(seconds: 1));
        expect(lockScreenShown(), isFalse);
        await CoverSettings.instance.setDoor(order);
        await t.pump();
        await tapStrip(t, order);
        await t.pump(const Duration(seconds: 1));
        expect(lockScreenShown(), isTrue);
      });
    }

    testWidgets('no access: Android\'s prompt at first open, and the strip is still there', (t) async {
      gallery = FakeGallery(0, granted: MediaAccess.none);
      Gallery.source = gallery;
      await start(t);
      expect(gallery.asked, 1);
      expect(find.byKey(const Key('cover-allow')), findsOneWidget);
      expect(find.byKey(const Key('cover-strip-9')), findsOneWidget);
    });

    testWidgets('default: three taps on the title open the lock screen; strip taps do nothing', (t) async {
      await start(t);
      await tapStrip(t, order);
      await t.pump(const Duration(seconds: 1));
      expect(pushes.pushed, isEmpty);
      await tapTitle(t);
      await t.pump(const Duration(seconds: 1));
      expect(lockScreenShown(), isTrue);
    });

    testWidgets('strip door on: the title does nothing, a wrong order does nothing, the order opens', (t) async {
      await CoverSettings.instance.setDoor(order);
      await start(t);
      await tapTitle(t);
      await t.pump(const Duration(seconds: 1));
      expect(pushes.pushed, isEmpty, reason: 'the title is off');
      await tapStrip(t, [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]);
      await tapStrip(t, order.reversed.toList());
      await t.pump(const Duration(seconds: 1));
      expect(pushes.pushed, isEmpty, reason: 'wrong orders');
      expect(lockScreenShown(), isFalse);
      await tapStrip(t, order);
      await t.pump(const Duration(seconds: 1));
      expect(lockScreenShown(), isTrue);
    });

    testWidgets('no feedback: strip taps, right or wrong, change nothing on screen and make no sound or vibration',
        (t) async {
      await CoverSettings.instance.setDoor(order);
      await start(t);
      final before = await picture(t);
      // A wrong order, then nine of the ten right ones, each looked at mid-tap.
      for (final p in [5, 5, 2, 9, ...order.take(9)]) {
        final g = await t.startGesture(t.getCenter(find.byKey(Key('cover-strip-$p'))));
        await t.pump(const Duration(milliseconds: 60));
        expect(await picture(t), before, reason: 'pressing place $p shows nothing');
        await g.up();
        await t.pump(const Duration(milliseconds: 60));
        expect(await picture(t), before, reason: 'after tapping place $p nothing shows');
      }
      expect(calls.where((c) => c.method.startsWith('HapticFeedback') || c.method.startsWith('SystemSound')), isEmpty);
      expect(pushes.pushed, isEmpty);
      expect(
        find.descendant(of: find.byKey(const Key('cover-strip')), matching: find.byType(InkResponse)),
        findsNothing,
        reason: 'no ripple anywhere on the strip',
      );
    });

    testWidgets('the cover looks the same whichever way in is on', (t) async {
      await start(t);
      final titleWay = await picture(t);
      await CoverSettings.instance.setDoor(order);
      await t.pump();
      expect(await picture(t), titleWay);
    });

    testWidgets('themes restyle only: every control stays where it was', (t) async {
      await start(t);
      final keys = [
        const Key('cover-title'),
        const Key('cover-menu'),
        const Key('cover-camera'),
        const Key('cover-strip-0'),
        const Key('cover-strip-9'),
        const Key('cover-item-0'),
        const Key('cover-item-5'),
      ];
      Map<Key, Rect> where() => {for (final k in keys) k: t.getRect(find.byKey(k))};
      final night = where();
      final pictures = <Uint8List>[await picture(t)];
      for (final theme in [GalleryTheme.paper, GalleryTheme.moss]) {
        await CoverSettings.instance.setTheme(theme);
        await t.pump();
        expect(where(), night, reason: theme.name);
        pictures.add(await picture(t));
      }
      expect(pictures.toSet().length, 3, reason: 'each theme looks different');
    });

    testWidgets('the theme is chosen in the cover\'s own settings and kept', (t) async {
      await start(t);
      await t.pumpWidget(const MaterialApp(home: CoverSettingsScreen()));
      await t.pump();
      await t.tap(find.byKey(const Key('cover-theme-moss')));
      await t.pump();
      expect(CoverSettings.instance.theme, GalleryTheme.moss);
      final again = CoverSettings(CoverSettings.instance.store);
      await again.load(askSkin: false);
      expect(again.theme, GalleryTheme.moss);
    });
  });

  group('choosing the way in, inside the vault', () {
    late Directory tmp;
    late VaultService vault;

    setUp(() async {
      CoverSettings.instance = CoverSettings(MemoryCoverStore());
      await CoverSettings.instance.load(askSkin: false);
      tmp = await Directory.systemTemp.createTemp('cover_choices');
      vault = VaultService(
        crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
        storageDir: () async => tmp,
      );
      await vault.create(pin: pb('48291357'), initialChunks: 16);
    });

    tearDown(() => tmp.delete(recursive: true));

    Widget choices() =>
        Provider<VaultService>.value(value: vault, child: const MaterialApp(home: CoverChoicesScreen()));

    /// The PIN, asked for each time here: Settings, which would remember
    /// it, is not under this screen.
    Future<void> ownPin(WidgetTester t) async {
      await answerPin(t, '48291357');
      for (var i = 0; i < 15; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await t.pump(const Duration(milliseconds: 50));
      }
    }

    /// Locks on the test's clock, where the PIN was checked, until the
    /// vault's file is closed.
    Future<void> done(WidgetTester t) async {
      var closed = false;
      vault.lock().whenComplete(() => closed = true).ignore();
      for (var i = 0; i < 300 && !closed; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await t.pump();
      }
      expect(closed, isTrue);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(minutes: 1));
    }

    Future<void> setOrder(WidgetTester t, List<int> places) async {
      for (final p in places) {
        await t.tap(find.byKey(Key('door-setup-$p')));
        await t.pump();
      }
    }

    testWidgets('the order, twice, then the warning: only then is it the way in', (t) async {
      t.view.physicalSize = const Size(1080, 4000);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(choices());
      await t.pump();
      await t.tap(find.byKey(const Key('door-strip')));
      await t.pumpAndSettle();
      await ownPin(t);
      // A different second order: start again.
      await setOrder(t, order);
      await setOrder(t, [order[1], order[0], ...order.skip(2)]);
      expect(find.byKey(const Key('door-setup-problem')), findsOneWidget);
      expect(CoverSettings.instance.stripDoor, isFalse);
      await setOrder(t, order);
      await setOrder(t, order);
      await t.pumpAndSettle();
      expect(find.text('No other way in'), findsOneWidget);
      expect(CoverSettings.instance.stripDoor, isFalse, reason: 'not before the warning is accepted');
      await t.tap(find.byKey(const Key('door-warning-ok')));
      await t.pumpAndSettle();
      expect(CoverSettings.instance.doorOrder, order);
      // And back to the title.
      await t.tap(find.byKey(const Key('door-title')));
      await t.pumpAndSettle();
      expect(CoverSettings.instance.stripDoor, isTrue, reason: 'not before the PIN');
      await ownPin(t);
      expect(CoverSettings.instance.stripDoor, isFalse);
      await done(t);
    });

    testWidgets('cancelling the warning keeps the title', (t) async {
      t.view.physicalSize = const Size(1080, 4000);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(choices());
      await t.pump();
      await t.tap(find.byKey(const Key('door-strip')));
      await t.pumpAndSettle();
      await ownPin(t);
      await setOrder(t, order);
      await setOrder(t, order);
      await t.pumpAndSettle();
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(CoverSettings.instance.stripDoor, isFalse);
      await done(t);
    });
  });

  group('skins', () {
    final manifest = XmlDocument.parse(File('android/app/src/main/AndroidManifest.xml').readAsStringSync());
    const android = 'http://schemas.android.com/apk/res/android';
    String? attr(XmlElement e, String n) => e.getAttribute(n, namespace: android);
    bool launcher(XmlElement e) => e
        .findAllElements('category')
        .any((c) => attr(c, 'name') == 'android.intent.category.LAUNCHER');

    test('a launcher alias of MainActivity for each of Skin.all, only the default on; MainActivity has no entry',
        () {
      final aliases = manifest.findAllElements('activity-alias').toList();
      expect([for (final a in aliases) 'com.videotrimmer.local${attr(a, 'name')}'], [for (final k in Skin.all) k.alias]);
      expect(Skin.defaultSkin.id, 'pictures');
      expect(Skin.all, contains(Skin.defaultSkin));
      for (final k in Skin.all) {
        final a = aliases.firstWhere((a) => 'com.videotrimmer.local${attr(a, 'name')}' == k.alias);
        expect(attr(a, 'targetActivity'), '.MainActivity');
        expect(attr(a, 'label'), k.label);
        expect(attr(a, 'enabled'), k == Skin.defaultSkin ? 'true' : 'false');
        expect(launcher(a), isTrue);
        final icon = attr(a, 'icon')!.replaceFirst('@mipmap/', '');
        expect(icon, 'ic_skin_${k.id}');
        final adaptive = File('android/app/src/main/res/mipmap-anydpi-v26/$icon.xml').readAsStringSync();
        for (final layer in ['background', 'foreground', 'monochrome']) {
          final d = RegExp('<$layer android:drawable="@drawable/([a-z_]+)"').firstMatch(adaptive)!.group(1);
          expect(File('android/app/src/main/res/drawable/$d.xml').existsSync(), isTrue, reason: '$icon $layer');
        }
        expect(File('android/app/src/main/res/mipmap-anydpi/$icon.xml').existsSync(), isTrue, reason: 'Android 7');
      }
      final main = manifest.findAllElements('activity').firstWhere((a) => attr(a, 'name') == '.MainActivity');
      expect(launcher(main), isFalse, reason: 'else the launcher shows a second, fixed icon');
      expect(attr(manifest.findAllElements('application').single, 'label'), Skin.appName);
    });

    test('Skins.kt knows the same aliases, in the same order', () {
      final kt = File('android/app/src/main/kotlin/com/videotrimmer/local/Skins.kt').readAsStringSync();
      final map = kt.split('val ALIASES = linkedMapOf(').last.split('\n    )').first;
      expect(
        [for (final m in RegExp(r'"(\w+)" to "\$PKG\.(\w+)"').allMatches(map)) (m[1], 'com.videotrimmer.local.${m[2]}')],
        [for (final k in Skin.all) (k.id, k.alias)],
      );
    });

    test('the first four keep their ids and aliases: a phone keeps its choice by them', () {
      expect([for (final k in Skin.all.take(4)) '${k.id} ${k.alias.split('.').last}'],
          ['pictures Pictures', 'album PhotoAlbum', 'snapshots Snapshots', 'camera MyCamera']);
    });

    test('names and drawings: no two alike, none left over, short enough for a launcher, no telling word', () {
      expect(Skin.all.length, greaterThanOrEqualTo(40));
      for (final of in <String Function(Skin)>[(k) => k.id, (k) => k.alias, (k) => k.label.toLowerCase()]) {
        expect({for (final k in Skin.all) of(k)}, hasLength(Skin.all.length));
      }
      // The words tool/apk_words_test.sh looks for in a finished APK.
      final list = RegExp(r'^WORDS = \[(.*?)^\]', multiLine: true, dotAll: true)
          .firstMatch(File('tool/apk_words.py').readAsStringSync())![1]!;
      final words = [for (final m in RegExp("'([^']+)'").allMatches(list)) m[1]!];
      expect(words, contains('vault'));
      for (final k in Skin.all) {
        expect(k.label.length, lessThanOrEqualTo(12), reason: k.label);
        final all = '${k.id} ${k.label} ${k.alias}'.toLowerCase();
        expect(words.where((w) => all.contains(w) || all.replaceAll('_', ' ').contains(w)), isEmpty, reason: k.id);
      }
      const res = 'android/app/src/main/res';
      List<String> there(String dir) => [
            for (final f in Directory('$res/$dir').listSync())
              if (f.uri.pathSegments.last.startsWith('ic_skin_')) f.uri.pathSegments.last.replaceAll('.xml', ''),
          ]..sort();
      final icons = [for (final k in Skin.all) 'ic_skin_${k.id}']..sort();
      expect(there('mipmap-anydpi-v26'), icons);
      expect(there('mipmap-anydpi'), icons);
      expect(there('drawable'), [for (final i in icons) for (final l in ['bg', 'fg', 'mono']) '${i}_$l']..sort());
      // Not one drawing in other colours: the shapes themselves differ.
      for (final l in ['fg', 'mono']) {
        final shapes = {
          for (final k in Skin.all)
            RegExp('pathData="([^"]*)"')
                .allMatches(File('$res/drawable/ic_skin_${k.id}_$l.xml').readAsStringSync())
                .map((m) => m[1])
                .join('|'),
        };
        expect(shapes, hasLength(Skin.all.length), reason: l);
      }
    });

    /// The channel's calls, with [current] in the launcher.
    List<MethodCall> channel({String current = 'pictures'}) {
      final got = <MethodCall>[];
      const ch = MethodChannel('app.trim/gallery');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, (c) async {
        got.add(c);
        if (c.method == 'skin') return {'current': current, 'pending': null};
        return null;
      });
      addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(ch, null));
      CoverSettings.instance = CoverSettings(MemoryCoverStore());
      return got;
    }

    testWidgets('choosing a skin in the vault asks Android for it', (t) async {
      final got = channel();
      t.view.physicalSize = const Size(1080, 4000);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(const MaterialApp(home: CoverChoicesScreen()));
      await t.pump();
      await t.tap(find.byKey(const Key('skin-snapshots')));
      await t.pump();
      final choose = got.where((c) => c.method == 'chooseSkin').toList();
      expect(choose, hasLength(1));
      expect(choose.single.arguments, {'id': 'snapshots'});
      expect(find.text('Shows after you leave the app'), findsOneWidget);
    });

    testWidgets('the grid: only the icons in view are asked for, and the last skin can be reached and chosen', (t) async {
      final got = channel(current: 'home_clips');
      t.view.physicalSize = const Size(1080, 2280);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      await t.pumpWidget(const MaterialApp(home: CoverChoicesScreen()));
      await t.pump();
      Finder now(String text) => find.descendant(of: find.byKey(const Key('skin-now')), matching: find.text(text));
      expect(now('Home Clips'), findsOneWidget, reason: 'the skin in the launcher is named without scrolling to it');
      expect(now('In the launcher now'), findsOneWidget);
      List<Object?> asked() => [for (final c in got) if (c.method == 'skinIcon') (c.arguments as Map)['id']];
      expect(asked().length, lessThan(Skin.all.length ~/ 1.5));
      final last = Skin.all.last;
      await t.scrollUntilVisible(find.byKey(Key('skin-${last.id}')), 300, scrollable: find.byType(Scrollable).first);
      await t.tap(find.byKey(Key('skin-${last.id}')));
      await t.pump();
      expect(got.where((c) => c.method == 'chooseSkin').single.arguments, {'id': last.id});
      expect(asked().toSet(), hasLength(Skin.all.length));
      expect(asked(), hasLength(Skin.all.length), reason: 'each icon is drawn once');
    });

    for (final (size, scale) in [(const Size(320, 568), 1.0), (const Size(360, 760), 2.0), (const Size(900, 700), 1.3)]) {
      testWidgets('the grid fits ${size.width.toInt()} dp at text size $scale', (t) async {
        channel();
        t.view.physicalSize = size;
        t.view.devicePixelRatio = 1;
        t.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(t.view.reset);
        addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
        await t.pumpWidget(const MaterialApp(home: CoverChoicesScreen()));
        await t.pump();
        await t.scrollUntilVisible(find.byKey(Key('skin-${Skin.all.last.id}')), 300, scrollable: find.byType(Scrollable).first);
        expect(t.takeException(), isNull);
      });
    }
  });

  group('starting size', () {
    test('sizes offered, in container pieces', () {
      expect(vaultSizes, [128, 256, 512, 1024, 2048]);
      expect(vaultSizes.contains(256), isTrue);
      expect(256 * 1024 * 1024 ~/ ContainerLayout.chunkSize, ContainerLayout.defaultInitialChunks);
      expect(vaultChunks(1024), 16384);
    });

    testWidgets('setup shows the sizes and the note that a small vault is a hint', (t) async {
      FlutterSecureStorage.setMockInitialValues({});
      t.view.physicalSize = const Size(1080, 6000);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      final vault = VaultService(storageDir: () async => Directory.systemTemp);
      await t.pumpWidget(MultiProvider(
        providers: [
          Provider<VaultService>.value(value: vault),
          ChangeNotifierProvider<UnlockProvider>(
            create: (_) => UnlockProvider(
              vaultService: vault,
              shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
            ),
          ),
        ],
        child: const MaterialApp(home: SetupScreen()),
      ));
      await t.pump();
      for (final mb in vaultSizes) {
        expect(find.byKey(Key('setup-size-$mb')), findsOneWidget);
      }
      expect(find.textContaining('A small vault grows sooner'), findsOneWidget);
    });
  });
}
