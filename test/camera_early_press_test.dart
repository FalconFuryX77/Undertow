// The shutter pressed while the camera is still opening, on the vault's
// camera and on the cover's: the press counts once the camera is ready, one
// photo or one video however often it was pressed. Such a photo first waits
// for the exposure to settle. Whatever comes between, also during that wait
// (the opening fails, the screen is closed, the app is left, the vault
// locks), drops it: nothing may be taken later, or on another screen.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/cover/cover_camera_screen.dart';
import 'package:gesture_unlock/cover/gallery_source.dart';
import 'package:gesture_unlock/navigation/vault_routes.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/screens/camera_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';

import 'support/away.dart';
import 'support/pins.dart';

/// When whatever drops the press comes.
enum Moment { opening, settling }

/// The phone's camera. [hold] keeps every opening back until it is let go
/// ([ready] or [fail]), [holdSettling] every wait for the exposure.
class FakeCamera {
  static const channel = MethodChannel('app.media/camera');

  final List<String> calls = [];
  Completer<void>? _held, _settling;
  bool _video = false, _both = false;

  void hold() => _held = Completer<void>();
  void ready() => _held!.complete();
  void fail() => _held!.completeError(PlatformException(code: 'camera', message: 'in use'));

  void holdSettling() => _settling = Completer<void>();
  void settled() => _settling!.complete();
  void failSettling() => _settling!.completeError(PlatformException(code: 'camera', message: 'camera closed'));

  int count(String method) => calls.where((c) => c == method).length;

  /// Every call that takes a photo or begins a video.
  int get taken => count('photo') + count('startVideo') + count('startPlainVideo');

  Future<Object?> _answer(MethodCall call) async {
    calls.add(call.method);
    switch (call.method) {
      case 'open':
        final a = call.arguments as Map;
        await _held?.future;
        _video = a['video'] as bool;
        _both = a['both'] == true;
        return {
          'textureId': 1, 'width': 640, 'height': 480, 'sensorOrientation': 90, 'handlesRotation': true, //
          'front': a['front'], 'canSwitch': true, 'hasFlash': false, 'video': _video,
        };
      case 'settle':
        expect(_video && !_both, isFalse);
        await _settling?.future;
        return true;
      case 'photo':
        expect(_video && !_both, isFalse);
        return {'data': Uint8List.fromList(List.filled(2000, 7)), 'width': 640, 'height': 480, 'located': false};
      case 'startVideo':
        expect(_video || _both, isTrue);
        return {'id': 'aa.bin', 'audio': true};
      case 'startPlainVideo':
        expect(_video, isTrue);
        return {'audio': true};
    }
    return null;
  }

  void attach(TestDefaultBinaryMessenger m) {
    m.setMockMethodCallHandler(channel, _answer);
    // Every permission is given at once.
    m.setMockMethodCallHandler(const MethodChannel('flutter.baseflow.com/permissions/methods'),
        (call) async => call.method == 'requestPermissions' ? {for (final p in call.arguments as List) p: 1} : 1);
    // The key a video is encrypted to.
    m.setMockMethodCallHandler(const MethodChannel('app.media/rec'),
        (call) async => call.method == 'keyPair' ? {'pub': Uint8List(65), 'priv': Uint8List(67)} : null);
  }

  void detach(TestDefaultBinaryMessenger m) {
    m.setMockMethodCallHandler(channel, null);
    m.setMockMethodCallHandler(const MethodChannel('flutter.baseflow.com/permissions/methods'), null);
    m.setMockMethodCallHandler(const MethodChannel('app.media/rec'), null);
  }
}

class PhotosOnly implements GallerySource {
  int saved = 0;
  @override
  Future<void> savePhoto(Uint8List jpeg) async => saved++;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  late FakeCamera camera;
  late Directory tmp;
  late VaultService vault;
  late UnlockProvider unlock;
  late PhotosOnly gallery;
  final realGallery = Gallery.source;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    camera = FakeCamera()..attach(TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger);
    gallery = PhotosOnly();
    Gallery.source = gallery;
    tmp = await Directory.systemTemp.createTemp('early_press');
    vault = VaultService(
      crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8, minPinLength: 6),
      storageDir: () async => tmp,
    );
    unlock = UnlockProvider(
      vaultService: vault,
      authService: AuthService(),
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
      afterLock: () async {},
    );
  });

  tearDown(() async {
    camera.detach(TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger);
    Gallery.source = realGallery;
    unlock.dispose();
    if (vault.isUnlocked) await vault.lock().timeout(const Duration(seconds: 5), onTimeout: () {});
    try {
      await tmp.delete(recursive: true);
    } catch (_) {} // Windows may still hold the vault file for a moment
  });

  /// Lets the vault's file I/O (outside the test's clock) and what waits for
  /// it (inside) go on.
  Future<void> settle(WidgetTester t, {int rounds = 12}) async {
    for (var i = 0; i < rounds; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> until(WidgetTester t, bool Function() ok) async {
    for (var i = 0; i < 1000 && !ok(); i++) {
      await settle(t, rounds: 1);
    }
    expect(ok(), isTrue);
    await settle(t);
  }

  /// Presses [shutter] and leaves the camera in [moment], until [goOn].
  Future<void> press(WidgetTester t, Finder shutter, Moment moment) async {
    await t.tap(shutter);
    if (moment == Moment.opening) return t.pump();
    camera.holdSettling();
    camera.ready();
    await until(t, () => camera.count('settle') == 1);
  }

  void goOn(Moment moment) => moment == Moment.opening ? camera.ready() : camera.settled();

  /// To the end of the test: the screen gone, the vault closed and every
  /// timer (the shutter's flash, the lock's own) run out.
  Future<void> done(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    var closed = false;
    unlock.lockVault();
    unawaited(vault.lock().then((_) => closed = true));
    await until(t, () => closed);
    await t.pump(const Duration(seconds: 1));
  }

  for (final ofVault in [true, false]) {
    final name = ofVault ? "the vault's camera" : "the cover's camera";
    final shutter = find.byKey(Key(ofVault ? 'camera-photo' : 'cover-camera-shutter'));
    // (The vault's has no modes: its Video begins one.)
    final videoMode = find.byKey(Key(ofVault ? 'camera-video' : 'cover-camera-video'));
    final timer = find.byKey(Key(ofVault ? 'camera-timer' : 'cover-camera-timer'));
    final start = ofVault ? 'startVideo' : 'startPlainVideo';

    /// The camera's screen, above the cover, with its first opening held.
    Future<void> show(WidgetTester t) async {
      if (ofVault) {
        await t.runAsync(() async {
          await vault.create(pin: pb('12345678'), initialChunks: 16);
          await vault.lock();
          await unlock.verifyPin(pb('12345678'));
        });
      }
      await t.pumpWidget(MultiProvider(
        providers: [
          Provider<VaultService>.value(value: vault),
          ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
          ChangeNotifierProvider<VaultProvider>(create: (_) => VaultProvider(vaultService: vault)),
        ],
        child: RootedApp(vault: vault, home: const CoverHome()),
      ));
      camera.hold();
      unawaited(ofVault
          ? pushVaultScreen(const CameraScreen())
          : rootNavigatorKey.currentState!.push(MaterialPageRoute<void>(builder: (_) => const CoverCameraScreen())));
      await until(t, () => camera.count('open') == 1);
      expect(camera.taken, 0);
    }

    group(name, () {
      testWidgets('an early press takes one photo, however often it was pressed', (t) async {
        await show(t);
        await t.tap(shutter);
        await t.pump();
        await t.tap(shutter);
        await t.tap(shutter);
        await settle(t);
        expect(camera.taken, 0, reason: 'not before the camera is ready');
        camera.ready();
        await until(t, () => ofVault ? vault.session!.entries.isNotEmpty : gallery.saved > 0);
        expect(camera.calls, containsAllInOrder(['open', 'settle', 'photo']));
        expect(camera.count('photo'), 1);
        expect(ofVault ? vault.session!.entries.length : gallery.saved, 1);

        await t.tap(shutter); // and an ordinary press is one more, at once
        await until(t, () => camera.count('photo') == 2);
        expect(camera.count('settle'), 1);
        await done(t);
      });

      for (final settles in [true, false]) {
        testWidgets('its photo waits for the exposure${settles ? '' : ', and is taken all the same if that fails'}', (t) async {
          await show(t);
          camera.holdSettling();
          await t.tap(shutter);
          camera.ready();
          await until(t, () => camera.count('settle') == 1);
          await t.tap(shutter); // still the same press
          await t.tap(videoMode); // and still the first one
          await settle(t);
          expect(camera.taken, 0);
          settles ? camera.settled() : camera.failSettling();
          await until(t, () => camera.taken > 0);
          expect(camera.count('photo'), 1);
          expect(camera.taken, 1);
          expect(camera.count('open'), 1);
          await done(t);
        });
      }

      testWidgets('an early press begins one video, and more presses do not end it', (t) async {
        await show(t);
        if (!ofVault) {
          camera.ready();
          await until(t, () => find.byType(Texture).evaluate().isNotEmpty);
          camera.hold();
        }
        await t.tap(videoMode);
        await t.pump();
        for (var i = 0; i < 4; i++) {
          await t.tap(ofVault ? videoMode : shutter);
        }
        await settle(t);
        expect(camera.taken, 0);
        camera.ready();
        await until(t, () => timer.evaluate().isNotEmpty);
        expect(camera.count(start), 1);
        expect(camera.count('photo'), 0);
        expect(camera.count('stopVideo') + camera.count('stopPlainVideo'), 0);
        expect(camera.count('settle'), 0, reason: 'a video begins at once');
        await done(t);
      });

      testWidgets('no press, nothing taken', (t) async {
        await show(t);
        camera.ready();
        await settle(t);
        expect(find.byType(Texture), findsOneWidget);
        expect(camera.taken + camera.count('settle'), 0);
        await done(t);
      });

      testWidgets('a failed opening drops it, and the message stays', (t) async {
        await show(t);
        await t.tap(shutter);
        camera.fail();
        await settle(t);
        expect(find.textContaining("The camera couldn't start"), findsOneWidget);
        expect(camera.taken, 0);

        camera.hold(); // the next opening that works does not make up for it
        await t.tap(videoMode);
        await t.pump();
        camera.ready();
        await settle(t);
        expect(find.byType(Texture), findsOneWidget);
        // (In the vault that was a press of its own.)
        expect((camera.count('photo'), camera.taken), (0, ofVault ? 1 : 0));
        await done(t);
      });

      testWidgets('changing to a mode, or a camera, that fails to open drops it too', (t) async {
        await show(t);
        camera.ready();
        await until(t, () => find.byType(Texture).evaluate().isNotEmpty);
        await settle(t);
        camera.hold();
        if (ofVault) {
          await t.tap(find.byKey(const Key('camera-settings')));
          await settle(t);
          await t.ensureVisible(find.byKey(const Key('camera-switch')));
          await t.pump();
          await t.tap(find.byKey(const Key('camera-switch')));
          await t.tap(find.byKey(const Key('camera-panel-done')));
          await t.pump();
          expect(camera.count('open'), 2);
        } else {
          await t.tap(videoMode);
        }
        await t.tap(shutter);
        camera.fail();
        await settle(t);
        expect(find.textContaining("couldn't start"), findsOneWidget);
        expect(camera.taken, 0);
        await done(t);
      });

      testWidgets('a press after coming back to a camera still opening counts, once', (t) async {
        await show(t);
        await t.tap(shutter);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await t.pump();
        await t.tap(shutter);
        camera.ready();
        await until(t, () => camera.taken > 0);
        expect(camera.count('photo'), 1);
        await done(t);
      });

      for (final moment in Moment.values) {
        final during = ' (${moment.name})';

        testWidgets('closing the screen drops it, also while it slides out$during', (t) async {
          await show(t);
          await press(t, shutter, moment);
          await t.tap(find.byIcon(Icons.close_rounded));
          await t.pump();
          await t.pump(const Duration(milliseconds: 50));
          expect(shutter, findsOneWidget, reason: 'still sliding out');
          goOn(moment);
          await until(t, () => shutter.evaluate().isEmpty);
          expect(find.text('cover'), findsOneWidget);
          expect(camera.taken, 0);
          await done(t);
        });

        testWidgets('another screen on top drops it$during', (t) async {
          await show(t);
          await press(t, shutter, moment);
          unawaited(rootNavigatorKey.currentState!
              .push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('another')))));
          await settle(t);
          goOn(moment);
          await settle(t);
          rootNavigatorKey.currentState!.pop();
          await settle(t);
          expect(shutter, findsOneWidget);
          expect(camera.taken, 0);
          await done(t);
        });

        for (final (what, states) in [
          ('leaving the app', [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]),
          ('turning away from the app for a moment', [AppLifecycleState.inactive]),
        ]) {
          for (final backFirst in [true, false]) {
            testWidgets('$what drops it, the camera ready ${backFirst ? 'after' : 'before'} the return$during', (t) async {
              await show(t);
              await press(t, shutter, moment);
              for (final s in states) {
                t.binding.handleAppLifecycleStateChanged(s);
              }
              void back() {
                for (final s in [...states.reversed.skip(1), AppLifecycleState.resumed]) {
                  t.binding.handleAppLifecycleStateChanged(s);
                }
              }

              if (backFirst) back();
              goOn(moment);
              await settle(t);
              expect(camera.taken, 0);
              if (!backFirst) back();
              await settle(t);
              expect(camera.taken, 0);
              await done(t);
            });
          }
        }
      }
    });
  }

  for (final moment in Moment.values) {
    group('a lock (${moment.name})', () {
      Future<void> open(WidgetTester t) async {
        await t.runAsync(() async {
          await vault.create(pin: pb('12345678'), initialChunks: 16);
          await vault.lock();
          await unlock.verifyPin(pb('12345678'));
        });
        await t.pumpWidget(MultiProvider(
          providers: [
            Provider<VaultService>.value(value: vault),
            ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
            ChangeNotifierProvider<VaultProvider>(create: (_) => VaultProvider(vaultService: vault)),
          ],
          child: RootedApp(vault: vault, home: const CoverHome()),
        ));
        camera.hold();
        unawaited(pushVaultScreen(const CameraScreen()));
        await until(t, () => camera.count('open') == 1);
        await press(t, find.byKey(const Key('camera-photo')), moment);
      }

      testWidgets('as the app is left drops it', (t) async {
        await open(t);
        await lockInBackground(t, unlock);
        goOn(moment);
        await settle(t);
        returnToApp(t);
        await settle(t);
        expectOnlyTheCover();
        expect(camera.taken, 0);
        await t.pump(const Duration(seconds: 1)); // the lock's own timers
      });

      testWidgets('with the app on screen drops it', (t) async {
        await open(t);
        await lockOnScreen(t, unlock);
        goOn(moment);
        await settle(t);
        expectOnlyTheCover();
        expect(camera.taken, 0);
        await t.pump(const Duration(seconds: 1));
      });

      testWidgets('drops it before the screen is taken away', (t) async {
        await open(t);
        unawaited(vault.lock());
        goOn(moment); // the vault is closed, its screens are still there
        await t.pump();
        await settle(t);
        expectOnlyTheCover();
        expect(camera.taken, 0);
        await done(t);
      });

      testWidgets('and a new unlock drop it: the vault open now is another opening', (t) async {
        await open(t);
        // Its screen left in place, as if the lock had not reached it.
        final first = vault.session;
        vaultRoutes.stack.clear();
        // (Not inside runAsync: the lock waits for what the screen has begun,
        // which goes on by the test's clock.)
        var again = false;
        unawaited(vault.lock().then((_) => unlock.verifyPin(pb('12345678'))).then((_) => again = true));
        await until(t, () => again);
        expect(vault.session, isNot(same(first)));
        expect(vault.session, isNotNull);
        goOn(moment);
        await settle(t);
        expect(find.byKey(const Key('camera-photo')), findsOneWidget);
        expect(camera.taken, 0);
        await done(t);
      }, timeout: const Timeout(Duration(minutes: 1)));
    });
  }
}
