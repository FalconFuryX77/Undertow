// "Lock when I leave the app" switched off: the vault then locks after its
// idle time. A video that is filmed, sound that is recorded and what is
// played keep it open for as long as they last, but only while the app is in
// front: a phone that films in a pocket must not stay open in there.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/main.dart' show AppLifecycleScope;
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/recorder/vault_recorder.dart';
import 'package:gesture_unlock/screens/camera_panel.dart';
import 'package:gesture_unlock/screens/camera_screen.dart';
import 'package:gesture_unlock/screens/recorder_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/text/texts.g.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/viewers/media_player_view.dart';
import 'package:provider/provider.dart';
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'full_screen_video_test.dart' show Player, Vault;
import 'support/away.dart';
import 'support/pins.dart';
import 'waiting_recordings_test.dart' show FakeRecorder, Staged, noise;

const _pin = '12345678';

/// The staging area, and a recorder that records for [recordingKey].
class Recorder extends FakeRecorder {
  String? recordingKey;
  final List<String> asked = [];

  /// What it has recorded once it is told to stop.
  Staged? recorded;

  @override
  Future<Object?> handle(MethodCall call) async {
    asked.add(call.method);
    if (call.method == 'stop' && recorded != null) {
      staged['s'] = recorded!;
      sounds.add('s');
      recordingKey = null;
    }
    if (call.method != 'status' || recordingKey == null) return super.handle(call);
    return {'armed': false, 'recording': true, 'startedAt': 0, 'triggers': 0, 'recordingKey': recordingKey};
  }
}

/// Plays on and on, unless it is paused.
class Playing extends Player {
  int looks = 0, pauses = 0;
  @override
  Future<Duration> getPosition(int playerId) async => Duration(milliseconds: 50 * ++looks % 50000);
  @override
  Future<void> pause(int playerId) async => pauses++;
}

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  late Directory tmp;
  late VaultService service;
  late UnlockProvider unlock;
  late Recorder rec;
  late List<MethodCall> calls;

  /// While set, the camera closes, and a video ends, only once it completes.
  Completer<void>? cameraBusy;

  /// A video that is stopped ends with an error of the camera.
  var stopFails = false;

  /// How often a lock has asked for the end of the process.
  late int processEnds;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('idle_away');
    service = VaultService(
      crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8, minPinLength: 6),
      storageDir: () async => tmp,
    );
    final auth = AuthService();
    await auth.setAutoLockOnSwitch(false);
    unlock = UnlockProvider(
      vaultService: service,
      authService: auth,
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
      afterLock: () async => processEnds++,
    );
    await unlock.reloadSettings();
    rec = Recorder();
    calls = [];
    processEnds = 0;
    cameraBusy = null;
    stopFails = false;
    VaultRecorder.debugAvailable = true;
    messenger.setMockMethodCallHandler(const MethodChannel('app.media/rec'), rec.handle);
    messenger.setMockMethodCallHandler(const MethodChannel('app.media/camera'), (call) async {
      calls.add(call);
      if (call.method == 'close' || call.method == 'stopVideo') await cameraBusy?.future;
      if (call.method == 'stopVideo' && stopFails) throw PlatformException(code: 'camera');
      return switch (call.method) {
        'open' => {
            'textureId': 1, 'width': 640, 'height': 480, 'handlesRotation': true, 'front': false, //
            'videoLevels': {
              'standard': {'width': 1920, 'height': 1080, 'fps': 30, 'bitRate': 8000000, 'rate': 1000000, 'secondsLeft': 36000},
            },
          },
        'firstPicture' => true,
        'startVideo' => {'id': 'v1', 'audio': true, 'photo': null},
        'videoStatus' => {'recording': true, 'secondsLeft': 36000, 'bytes': 0, 'rate': 1000000, 'part': 1},
        'early' => {'on': (call.arguments as Map)['on'], 'keepsMs': 5000, 'sound': true},
        'earlyStatus' => {'on': true, 'keepsMs': 5000, 'sound': true},
        _ => null,
      };
    });
    messenger.setMockMethodCallHandler(const MethodChannel('flutter.baseflow.com/permissions/methods'),
        (call) async => call.method == 'checkPermissionStatus' ? 1 : {for (final p in call.arguments as List) p: 1});
  });

  tearDown(() async {
    VaultRecorder.debugAvailable = null;
    for (final c in ['app.media/camera', 'app.media/rec', 'flutter.baseflow.com/permissions/methods']) {
      messenger.setMockMethodCallHandler(MethodChannel(c), null);
    }
    unlock.dispose();
    if (service.isUnlocked) await service.lock().timeout(const Duration(seconds: 5), onTimeout: () {});
    try {
      await tmp.delete(recursive: true);
    } catch (_) {} // Windows may still hold the vault file for a moment
  });

  /// Lets the vault's file I/O (outside the test's clock) go on until [ok].
  Future<void> until(WidgetTester t, bool Function() ok, String what) async {
    for (var i = 0; i < 600 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 10));
    }
    expect(ok(), isTrue, reason: what);
  }

  /// What waits for the vault, not inside runAsync: the lock before it went
  /// by the test's clock, which stands still in there.
  Future<T> by<T>(WidgetTester t, Future<T> Function() f, String what) async {
    late T r;
    var done = false;
    unawaited(f().then((v) {
      r = v;
      done = true;
    }));
    await until(t, () => done, what);
    return r;
  }

  Future<void> pass(WidgetTester t, int seconds) async {
    for (var i = 0; i < 2 * seconds; i++) {
      await t.pump(const Duration(milliseconds: 500));
    }
  }

  bool there(String k) => find.byKey(Key(k)).evaluate().isNotEmpty;
  int count(String method) => calls.where((c) => c.method == method).length;

  Future<void> show(WidgetTester t, Widget screen, {VaultProvider Function(VaultService)? provider}) async {
    t.view.physicalSize = const Size(1080, 2340);
    t.view.devicePixelRatio = 2.75;
    addTearDown(t.view.reset);
    addTearDown(() => t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    await t.runAsync(() async {
      await service.create(pin: pb(_pin), initialChunks: 64);
      await RecordingKeys.publicKey(service.session!);
      await service.lock();
      await unlock.verifyPin(pb(_pin));
    });
    await t.pumpWidget(MultiProvider(
      providers: [
        Provider<VaultService>.value(value: service),
        ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
        ChangeNotifierProvider<VaultProvider>(
          create: (_) => provider?.call(service) ?? VaultProvider(vaultService: service),
          lazy: false,
        ),
      ],
      child: AppLifecycleScope(child: RootedApp(vault: service, home: const CoverHome())),
    ));
    unawaited(pushVaultScreen(screen));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
  }

  Future<void> film(WidgetTester t) async {
    await show(t, const CameraScreen());
    await until(t, () => there('camera-video') && find.byType(Texture).evaluate().isNotEmpty, 'the camera opened');
    await t.pump(const Duration(milliseconds: 500));
    await t.tap(find.byKey(const Key('camera-video')));
    await until(t, () => there('camera-timer'), 'it records');
  }

  /// In front, whatever is asked goes on far beyond the idle time, also while
  /// something of the phone lies over the app. Left, it does not, however
  /// often the app was left and come back to in time.
  Future<void> onlyInFront(WidgetTester t) async {
    final idle = unlock.inactivityTimeoutSeconds;
    expect((idle, unlock.autoLockOnSwitch), (30, false));
    await pass(t, 3 * idle);
    expect(service.isUnlocked, isTrue, reason: 'in front');
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await pass(t, 2 * idle);
    expect(service.isUnlocked, isTrue, reason: 'under the notifications, say, it is still in front');
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    for (var i = 0; i < 3; i++) {
      leaveApp(t);
      await pass(t, idle - 5);
      expect(service.isUnlocked, isTrue, reason: 'left for less than the idle time');
      returnToApp(t);
      await pass(t, 2 * idle);
      expect(service.isUnlocked, isTrue, reason: 'back in time: as before');
    }
    leaveApp(t);
    await pass(t, idle - 5);
    expect(service.isUnlocked, isTrue);
    await pass(t, 7);
    await until(t, () => !service.isUnlocked, 'left for longer');
  }

  /// The PIN again, in a process that would be a new one, with what the
  /// phone's side of the camera leaves of a video that a lock has ended: the
  /// file, cut off where the app ended, sealed to the key that the camera's
  /// screen gave it.
  Future<void> expectFilmedIsThereAtTheNextUnlock(WidgetTester t) async {
    final key = (calls.singleWhere((c) => c.method == 'startVideo').arguments as Map)['key'] as Uint8List;
    final filmed = noise(200000, 1);
    rec.staged['v1'] = Staged(key, filmed, {'complete': false});
    final later = VaultProvider(vaultService: service);
    expect(await by(t, () => unlock.verifyPin(pb(_pin)), 'the PIN was looked at'), isTrue);
    await later.loadVault(); // as the vault's own screen does at an unlock
    await until(t, () => rec.staged.isEmpty, 'it moved in');
    final entry = service.session!.entries.singleWhere((e) => e.item.category == ItemKind.video);
    expect(entry.item.fileSizeBytes, filmed.length);
    expect(entry.item.title, contains('(cut short)'));
    expect(await by(t, () => service.session!.readAll(entry), 'it was read'), filmed);
    unlock.lockVault();
    await by(t, service.lock, 'the vault locked');
    later.dispose();
    await t.pump(const Duration(seconds: 1));
  }

  Future<void> end(WidgetTester t) async {
    returnToApp(t);
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expectOnlyTheCover();
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  testWidgets('a video keeps the vault open only in front; what was filmed is there at the next unlock', (t) async {
    await film(t);
    await onlyInFront(t);
    expect((count('startVideo'), count('stopVideo')), (1, 0), reason: 'nothing ended it until then');
    await end(t);
    expect(count('close'), 1);
    // Until then no PIN opens anything.
    await until(t, () => processEnds == 1, 'the vault has closed, and the process ends');
    await expectFilmedIsThereAtTheNextUnlock(t);
  });

  // ─── A lock during a video ─────────────────────────────────
  //
  // However it comes, it waits for the vault to close and not for the camera,
  // which may take seconds to finish a file (docs/CAMERA_DESIGN.md, "A lock
  // doesn't wait for any of that").

  const idleTime = Duration(seconds: 30);
  final locks = <String, Future<void> Function(WidgetTester t)>{
    'a hard shake': (t) async => unlock.triggerPanicLock(),
    'the app is left, and locks then': (t) async {
      await AuthService().setAutoLockOnSwitch(true);
      await unlock.reloadSettings();
      leaveApp(t);
    },
    'left, asleep, and back after the idle time': (t) async {
      leaveApp(t);
      expect(service.isUnlocked, isTrue);
      await framesComingBack(t, idleTime, () => null);
    },
    'the idle time, with Stop pressed and the video still being finished, longer than that counts as use': (t) async {
      await t.tap(find.byKey(const Key('camera-stop')));
      await t.pump();
      expect(count('stopVideo'), 1);
      await pass(t, CameraScreen.finishing.inSeconds + idleTime.inSeconds - 2);
      expect(service.isUnlocked, isTrue);
      await pass(t, 4);
    },
  };
  for (final MapEntry(key: how, value: lock) in locks.entries) {
    testWidgets('a lock during a video ($how): the process ends once the vault has closed, whatever the camera still does; '
        'what was filmed is there at the next unlock', (t) async {
      await film(t);
      await pass(t, 1);
      final session = service.session!;
      final lastWrite = Completer<Uint8List>(), day = DateTime(2026, 12, 27);
      var writing = false;
      session.importStream(
        3,
        VaultItem(id: 'x', title: 'x.pdf', category: ItemKind.document, mimeType: 'application/pdf', fileSizeBytes: 3, createdAt: day, updatedAt: day),
        (_) {
          writing = true;
          return lastWrite.future;
        },
      ).ignore();
      await until(t, () => writing, 'it is being written');
      final camera = cameraBusy = Completer<void>();
      await lock(t);
      expect(service.isUnlocked, isFalse, reason: 'locked at once');
      await pass(t, 5);
      expect((session.isOpen, processEnds), (true, 0), reason: 'the vault is still closing');
      lastWrite.complete(Uint8List(3));
      await until(t, () => processEnds > 0, 'the end of the process');
      expect(session.isOpen, isFalse);
      expect(camera.isCompleted, isFalse, reason: 'the camera has not finished');
      await pass(t, 60);
      camera.complete();
      await pass(t, 5);
      if (t.binding.lifecycleState != AppLifecycleState.resumed) returnToApp(t);
      await pass(t, 1);
      expectOnlyTheCover();
      expect((processEnds, count('close'), count('startVideo')), (1, 1, 1));
      await expectFilmedIsThereAtTheNextUnlock(t);
      await t.pumpWidget(const SizedBox());
    });
  }

  // ─── A stopped video, still being finished ─────────────────

  Future<void> filmAndStop(WidgetTester t) async {
    await film(t);
    await pass(t, 1);
    cameraBusy = Completer();
    await t.tap(find.byKey(const Key('camera-stop')));
    await t.pump();
    expect(count('stopVideo'), 1);
    await t.pump(const Duration(seconds: 1)); // the button has let go
  }

  /// Nobody touches the phone from now on.
  Future<void> expectLocksAfterTheIdleTime(WidgetTester t) async {
    await pass(t, idleTime.inSeconds - 2);
    expect(service.isUnlocked, isTrue);
    await pass(t, 4);
    expect(service.isUnlocked, isFalse);
    await until(t, () => processEnds > 0, 'the process ends');
  }

  for (final fails in [false, true]) {
    testWidgets('a stopped video that takes longer than the idle time to be finished keeps the vault open; '
        'then the idle time counts from there${fails ? ', also if that fails' : ''}', (t) async {
      await filmAndStop(t);
      stopFails = fails;
      await pass(t, 6); // what was said as the video began goes
      var drawn = 0;
      final was = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (e, _) {
        if (e.widget is CameraScreen) drawn++;
      };
      await pass(t, CameraScreen.finishing.inSeconds - 10);
      debugOnRebuildDirtyWidget = was;
      expect(service.isUnlocked, isTrue);
      expect(drawn, 0, reason: 'the time shown stands still');
      cameraBusy!.complete();
      await until(t, () => there('camera-video'), 'it has ended');
      await expectLocksAfterTheIdleTime(t);
      await end(t);
    });
  }

  testWidgets('but not once the app is left', (t) async {
    await filmAndStop(t);
    await pass(t, 5);
    leaveApp(t);
    await expectLocksAfterTheIdleTime(t);
    cameraBusy!.complete();
    await end(t);
  });

  testWidgets('nor once the camera was closed', (t) async {
    await filmAndStop(t);
    await pass(t, 5);
    await t.tap(find.byKey(const Key('camera-close')));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(find.byType(CameraScreen), findsNothing);
    await expectLocksAfterTheIdleTime(t);
    cameraBusy!.complete();
    await end(t);
  });

  test('that lasts longer than the phone allows itself for it', () {
    int number(String file, String pattern) {
      final code = File('android/app/src/main/kotlin/com/videotrimmer/local/$file.kt').readAsStringSync();
      return int.parse(RegExp(pattern).allMatches(code).single.group(1)!.replaceAll('_', ''));
    }

    final lastPhoto = number('VaultCamera', r'const val LAST_SHOT_MS = ([\d_]+)L');
    final encoders = number('SoundFeed', r'const val ALL_MS = ([\d_]+)L');
    final storage = number('VideoRecorder', r'join\(EndLimit\.ALL_MS \+ ([\d_]+)\)');
    final picture = 1000 * number('VaultCamera', r'''await\((\d+), TimeUnit\.SECONDS\)\) \{ "the camera session didn't start" \}''');
    expect(CameraScreen.finishing.inMilliseconds, greaterThan(lastPhoto + encoders + storage + picture));
  });

  // ─── Left, and the phone asleep ────────────────────────────

  /// What of the vault is there, seen or not.
  Set<Type> ofTheVault() => {
        for (final type in [CameraScreen, CameraPanel, RecorderScreen, Dialog, SnackBar])
          if (find.byType(type, skipOffstage: false).evaluate().isNotEmpty) type,
      };

  Future<void> tap(WidgetTester t, String key) async {
    await t.ensureVisible(find.byKey(Key(key)));
    await t.pump();
    await t.tap(find.byKey(Key(key)));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
  }

  Future<void> openCamera(WidgetTester t) async {
    await show(t, const CameraScreen());
    await until(t, () => there('camera-video') && find.byType(Texture).evaluate().isNotEmpty, 'the camera opened');
    await t.pump(const Duration(milliseconds: 500));
  }

  /// What is open as the app is left; whether something of the vault goes on
  /// by itself then; and what of it is there.
  final doing = <String, (Future<void> Function(WidgetTester t), bool, Set<Type>)>{
    'a video is filmed': (film, true, {CameraScreen}),
    'a video is filmed in the dark': (
      (t) async {
        await film(t);
        await tap(t, 'camera-dark');
        expect(there('camera-darkness'), isTrue);
      },
      true,
      {CameraScreen},
    ),
    "the camera's settings are open": (
      (t) async {
        await openCamera(t);
        await tap(t, 'camera-settings');
      },
      false,
      {CameraScreen, CameraPanel},
    ),
    'the seconds before a video are kept': (
      (t) async {
        await openCamera(t);
        await tap(t, 'camera-settings');
        await tap(t, 'camera-before');
        await until(t, () => there('camera-before-on'), 'they are kept');
        await tap(t, 'camera-panel-done');
      },
      false,
      {CameraScreen},
    ),
    'sound is recorded': (
      (t) async {
        await show(t, const RecorderScreen());
        rec.recordingKey = await by(t, () => RecordingKeys.id(service.session!), 'the key is known');
        await until(t, () => find.text('REC').evaluate().isNotEmpty, 'it records');
      },
      true,
      {RecorderScreen},
    ),
  };
  for (final MapEntry(key: what, value: (open, goesOn, screens)) in doing.entries) {
    /// Asked of the camera from call [n] on, but for how the video is doing.
    List<String> askedSince(int n) => [for (final c in calls.skip(n)) if (c.method != 'videoStatus') c.method];

    testWidgets('$what: left, asleep, back after the idle time: locked, and in no frame', (t) async {
      await open(t);
      leaveApp(t);
      await t.idle();
      expect(service.isUnlocked, isTrue, reason: 'left open');
      final left = calls.length;
      final frames = await framesComingBack(t, idleTime, ofTheVault);
      expect(frames, isNotEmpty);
      expect(frames, everyElement(isEmpty), reason: 'nothing of the vault in any frame');
      expectOnlyTheCover();
      expect(service.isUnlocked, isFalse);
      await until(t, () => processEnds > 0, 'the process ends');
      await pass(t, 5);
      expect(processEnds, 1);
      expect(askedSince(left), screens.contains(CameraScreen) ? ['close'] : isEmpty, reason: 'it closes, and nothing is opened or begun');
      expect(rec.asked, isNot(contains('stop')), reason: 'the recorder has a process of its own, and goes on');
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 5));
    });

    testWidgets('$what: back just in time: it is as it was, and the idle time counts from there', (t) async {
      await open(t);
      await pass(t, idleTime.inSeconds - 5); // nearly used up
      final begun = count('startVideo');
      leaveApp(t);
      await t.idle();
      expect(await framesComingBack(t, idleTime - const Duration(milliseconds: 1), ofTheVault), everyElement(screens));
      expect((count('startVideo'), count('stopVideo'), count('close')), (begun, 0, 0));
      if (goesOn) {
        await pass(t, 3 * idleTime.inSeconds);
        expect(service.isUnlocked, isTrue, reason: 'in front it is in use');
        leaveApp(t);
        await pass(t, idleTime.inSeconds - 2);
      } else {
        // 400 ms have gone by since.
        await t.pump(idleTime - const Duration(milliseconds: 401));
      }
      expect((service.isUnlocked, processEnds), (true, 0));
      await (goesOn ? pass(t, 2) : t.pump(const Duration(milliseconds: 1)));
      expect(service.isUnlocked, isFalse);
      await until(t, () => processEnds > 0, 'the process ends');
      await end(t);
      expect(processEnds, 1);
    });

    if (!goesOn) continue;

    testWidgets('$what: on the way back, before the app is in front, that is no use of the vault', (t) async {
      await open(t);
      await pass(t, 2 * idleTime.inSeconds);
      leaveApp(t);
      await pass(t, 5);
      // On screen, but not in front: under the phone's lock screen, say.
      androidSays(t, const Duration(seconds: 5));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await pass(t, idleTime.inSeconds - 5 - 2);
      expect(service.isUnlocked, isTrue);
      expect(ofTheVault(), screens);
      await pass(t, 2);
      expect(service.isUnlocked, isFalse, reason: 'the idle time counts from when it was left');
      await until(t, () => processEnds > 0, 'the process ends');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await pass(t, 1);
      expectOnlyTheCover();
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 5));
    });

    testWidgets('$what: nor if it wakes before Android says how long the app was away', (t) async {
      await open(t);
      leaveApp(t);
      await pass(t, 2); // the phone wakes: what was due while it slept comes first
      androidSays(t, idleTime);
      expect(service.isUnlocked, isFalse, reason: 'at once');
      await pass(t, 2);
      await until(t, () => processEnds > 0, 'the process ends');
      await end(t);
      expect(processEnds, 1);
    });
  }

  testWidgets('sound that is recorded, too; the recording itself goes on', (t) async {
    await show(t, const RecorderScreen());
    final key = await by(t, () => RecordingKeys.id(service.session!), 'the key is known');
    rec.recordingKey = key;
    await until(t, () => find.text('REC').evaluate().isNotEmpty, 'it records');
    await onlyInFront(t);
    expect(rec.asked, isNot(contains('stop')));
    await end(t);
  });

  testWidgets('and at its end it is said how much of it is missing', (t) async {
    await show(t, const RecorderScreen());
    rec.recordingKey = await by(t, () => RecordingKeys.id(service.session!), 'the key is known');
    rec.recorded = Staged(await by(t, () => RecordingKeys.publicKey(service.session!), 'the key'), noise(5000, 1), {'soundMissingMs': 7450});
    await until(t, () => find.text('REC').evaluate().isNotEmpty, 'it records');
    await t.tap(find.byKey(const Key('rec-button')));
    await until(t, () => find.textContaining(Tx.savedToTheVault).evaluate().isNotEmpty, 'it is in the vault');
    expect(find.text('${Tx.savedToTheVault} ${Tx.soundMissingX('7.5')}'), findsOneWidget);
    expect(service.session!.entries.map((e) => e.item.title), contains(contains('(7.5 s of sound missing)')), reason: 'and it can be read later');
    unlock.lockVault();
    await until(t, () => !service.isUnlocked, 'the vault locked');
    await end(t);
  });

  testWidgets('what is played pauses when the app is left, and so keeps nothing open', (t) async {
    final player = Playing();
    VideoPlayerPlatform.instance = player;
    final day = DateTime(2026, 12, 26);
    final item = VaultItem(
      id: 'v', title: 'Video.mp4', category: ItemKind.video, mimeType: 'video/mp4', //
      fileSizeBytes: 1000, createdAt: day, updatedAt: day,
    );
    await show(t, Scaffold(body: MediaPlayerView(item: item, isVideo: true)), provider: (s) => Vault(vaultService: s));
    await until(t, () => there('media-fullscreen'), 'it plays');
    await onlyInFront(t);
    expect(player.pauses, greaterThanOrEqualTo(4));
    await end(t);
  });
}
