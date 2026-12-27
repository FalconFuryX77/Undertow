// The vault camera's screen: what a touch does before and during a video,
// Dark, the settings and that each vault keeps its own, the zoom, making
// room, recording as soon as it opens, and what it asks and when.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/camera/camera_choices.dart';
import 'package:gesture_unlock/camera/camera_quality.dart';
import 'package:gesture_unlock/camera/picture_touch.dart';
import 'package:gesture_unlock/camera/time_left.dart';
import 'package:gesture_unlock/camera/vault_camera.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/models/vault_state.dart';
import 'package:gesture_unlock/navigation/vault_routes.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/recorder/overwrite.dart';
import 'package:gesture_unlock/recorder/vault_recorder.dart';
import 'package:gesture_unlock/screens/camera_panel.dart';
import 'package:gesture_unlock/screens/camera_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/text/texts.g.dart';
import 'package:gesture_unlock/theme/ui.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';
// ignore: depend_on_referenced_packages
import 'package:vibration_platform_interface/vibration_platform_interface.dart';

import 'support/away.dart';
import 'support/pins.dart';

const _mb = 1000 * 1000;

/// The plugin itself says that a computer has none.
class Vibrator extends VibrationPlatform {
  final List<List<int>> buzzes;
  Vibrator(this.buzzes);

  @override
  Future<bool> hasVibrator() async => true;

  @override
  Future<void> vibrate({
    int duration = 500,
    List<int> pattern = const [],
    int repeat = -1,
    List<int> intensities = const [],
    int amplitude = -1,
    double sharpness = 0.5,
  }) async =>
      buzzes.add(pattern);
}

/// The vault, with as much room as the test says; photos really go in.
class Vault extends VaultProvider {
  Vault({required super.vaultService});
  int free = 1 << 40;

  /// The phone's free storage; null: not known.
  int? phone;

  /// Holds the look at the storage back until it is completed; and how often
  /// it was looked at.
  Completer<void>? looking;
  int looks = 0;

  /// Why photos can't be stored; null: they can.
  Object? storingFails;

  /// What each photo was looked at and stored with: null, it may replace
  /// nothing.
  final List<Overwriting?> roomFor = [], photosFor = [];
  @override
  Future<bool> hasRoomForPhoto(int bytes, {Overwriting? overwriting}) {
    roomFor.add(overwriting);
    return super.hasRoomForPhoto(bytes, overwriting: overwriting);
  }

  @override
  Future<({VaultRoom room, int? phoneFree})?> roomNow() async =>
      (room: VaultRoom(free: free, steps: 0, stepBytes: 1, cost: (n) => n), phoneFree: phone);
  @override
  Future<int?> phoneFree() async {
    looks++;
    await looking?.future;
    return phone;
  }

  @override
  Future<VaultItem?> importPhoto(Uint8List jpeg, {VaultSession? takenIn, Uint8List? key, Overwriting? overwriting}) async {
    photosFor.add(overwriting);
    if (storingFails case final why?) throw why;
    return super.importPhoto(jpeg, takenIn: takenIn, key: key, overwriting: overwriting);
  }

  /// Something in the vault may give way; and what was moved in for that.
  bool may = false;
  final List<(Set<String>, bool)> replacedFor = [];
  bool stuck = false;

  /// What waits for room, if a test says so.
  Set<String>? waits;
  @override
  int waitingOf(Iterable<String> ids) => waits == null ? super.waitingOf(ids) : ids.where(waits!.contains).length;

  @override
  Future<bool> mayReplace(Overwriting o, int bytes) async => may;
  @override
  Future<({int moved, bool stuck})> moveInReplacing(Overwriting o, {bool one = false}) async {
    replacedFor.add((o.ids.toSet(), one));
    return (moved: stuck ? 0 : 1, stuck: stuck);
  }

  @override
  Future<int> importRecordings({bool startedHere = false}) async => 1;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory tmp;
  late VaultService service;
  late UnlockProvider unlock;
  late Vault vault;

  /// What the phone's camera was asked, and what it offers.
  late List<MethodCall> calls;
  late Map<String, Object?> offers;
  List<int>? photoDuring;
  Object? photoFails;
  Completer<void>? starting, stopping;

  /// Hold back, until they are completed: the camera's opening, the answer to
  /// a question for a permission, whether the place is allowed, and a new key
  /// for recordings.
  Completer<void>? opening, answering, placeKnown, newKey;

  /// Holds the photo back until it is completed; and the photos that were
  /// kept outside the vault, as the phone was asked to.
  Completer<void>? photoComes;
  late List<Map<Object?, Object?>> kept;
  late int keysMade;

  /// The seconds before a video, as on the phone's side (VaultCamera.kt):
  /// whether it keeps them ([early]), how often it began to, and what it was
  /// told last. By that it goes after a video too, by itself. It does one
  /// thing at a time: what it is told meanwhile waits.
  var early = false, wanted = false, filming = false, begun = 0;
  Future<void>? busy;

  /// Holds back what it answers about them, until it is completed.
  Completer<void>? says;

  /// Android has taken the camera away. And why no video begins, or ends.
  var taken = false;
  Object? startFails, stopFails;
  Map<String, Object?> status = const {};

  /// What else is said of the video that ends next, and its files.
  Map<String, Object?> ends = const {};
  List<String> videoIds = const ['v1'];
  String? earlyOff;
  var picture = true;

  /// The permissions that are not given yet, and those that were asked for.
  late Set<int> missing;
  late List<int> asked;
  late List<List<int>> buzzes;

  /// What was asked of the phone's own bars: which are there, and how the
  /// navigation bar looks.
  late List<MethodCall> bars, looks;

  /// The phone's own short ticks.
  late int ticks;
  const microphone = 7, place = 5;

  int count(String method) => calls.where((c) => c.method == method).length;
  Map<Object?, Object?> last(String method) => calls.lastWhere((c) => c.method == method).arguments as Map;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('camera_screen');
    service = VaultService(
      crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8, minPinLength: 6),
      storageDir: () async => tmp,
    );
    unlock = UnlockProvider(
      vaultService: service,
      authService: AuthService(),
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
      afterLock: () async {},
    );
    vault = Vault(vaultService: service);
    calls = [];
    photoDuring = [4000, 3000];
    photoFails = null;
    starting = stopping = null;
    opening = answering = placeKnown = newKey = null;
    photoComes = null;
    kept = [];
    keysMade = 0;
    early = wanted = filming = taken = false;
    begun = 0;
    busy = null;
    says = null;
    startFails = stopFails = null;
    status = const {};
    videoIds = const ['v1'];
    ends = const {};
    earlyOff = null;
    picture = true;
    missing = {};
    asked = [];
    buzzes = [];
    bars = [];
    looks = [];
    ticks = 0;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method.startsWith('SystemChrome.setEnabledSystemUI')) bars.add(call);
      if (call.method == 'SystemChrome.setSystemUIOverlayStyle') looks.add(call);
      if (call.method == 'HapticFeedback.vibrate') ticks++;
      return null;
    });
    Map<String, Object?> level(int w, int h, int fps, int rate) =>
        {'width': w, 'height': h, 'fps': fps, 'bitRate': rate * 8, 'rate': rate, 'secondsLeft': 36000};
    offers = {
      'hasFlash': true, 'canSwitch': true, 'canFocus': true, 'lightLevels': 1, //
      'zoomMin': .5, 'zoomMax': 100.0, 'zoomStops': [.5, 1.0, 5.0],
      'brightnessMin': -4, 'brightnessMax': 4, 'brightnessStep': .5,
      'raw': [4000, 3000], 'tenBit': true, 'lessProcessed': true,
      'photoLevels': {'small': [1920, 1440], 'standard': [4000, 3000], 'full': [8000, 6000]},
      'videoLevels': {
        'best': level(3840, 2160, 30, 15 * _mb),
        'high': level(1920, 1080, 60, 3160000),
        'standard': level(1920, 1080, 30, _mb),
      },
    };
    void keepThem() {
      if (wanted && !early && !taken) begun++;
      early = wanted && !taken;
    }

    messenger.setMockMethodCallHandler(const MethodChannel('app.media/camera'), (call) async {
      calls.add(call);
      switch (call.method) {
        case 'open':
          final a = call.arguments as Map;
          await opening?.future;
          early = wanted = false;
          return {
            'textureId': 1, 'width': 640, 'height': 480, 'handlesRotation': true, 'front': a['front'], //
            ...offers,
          };
        case 'firstPicture':
          return picture;
        case 'photo':
          await photoComes?.future;
          if (photoFails case final why?) throw PlatformException(code: 'camera', message: '$why');
          return {'data': Uint8List.fromList(List.filled(2000, calls.length)), 'width': 640, 'height': 480, 'located': false};
        case 'videoPhoto':
          return photoDuring;
        case 'startVideo':
          await (busy = starting?.future);
          final before = early;
          early = false;
          if (startFails case final why?) throw PlatformException(code: 'camera', message: '$why');
          filming = true;
          return {
            'id': 'v1', 'audio': (call.arguments as Map)['audio'], 'photo': photoDuring, //
            if (before) 'beforeMs': 5300,
          };
        case 'early':
          await busy;
          wanted = (call.arguments as Map)['on'] == true;
          if (!filming) keepThem();
          continue status;
        status:
        case 'earlyStatus':
          final now = {'on': early && earlyOff == null, 'keepsMs': 5000, 'sound': true, 'off': earlyOff};
          await says?.future;
          return now;
        case 'videoStatus':
          return {'recording': true, 'secondsLeft': 36000, 'bytes': 0, 'rate': _mb, 'part': 1, ...status};
        case 'stopVideo':
          await (busy = stopping?.future);
          filming = false;
          if (stopFails case final why?) throw PlatformException(code: 'camera', message: '$why');
          keepThem();
          return {'id': videoIds.first, 'ids': videoIds, 'durationMs': 5000, ...ends};
        case 'flash':
          return (call.arguments as Map)['mode'];
        case 'brightness':
          return (call.arguments as Map)['steps'];
        case 'torch':
          return (call.arguments as Map)['on'];
      }
      return null;
    });
    messenger.setMockMethodCallHandler(const MethodChannel('flutter.baseflow.com/permissions/methods'), (call) async {
      if (call.method == 'checkPermissionStatus') {
        if (call.arguments == place) await placeKnown?.future;
        return missing.contains(call.arguments) ? 0 : 1;
      }
      final wanted = (call.arguments as List).cast<int>();
      asked.addAll(wanted);
      await answering?.future;
      missing.removeAll(wanted);
      return {for (final p in wanted) p: 1};
    });
    messenger.setMockMethodCallHandler(const MethodChannel('app.media/rec'), (call) async {
      if (call.method == 'keyPair') {
        keysMade++;
        await newKey?.future;
        return {'pub': Uint8List(65)..[0] = 4, 'priv': Uint8List(67)};
      }
      if (call.method == 'keepPhoto') {
        kept.add(call.arguments as Map);
        return 'p${kept.length}';
      }
      return null;
    });
    VibrationPlatform.instance = Vibrator(buzzes);
    VaultRecorder.debugAvailable = true;
  });

  tearDown(() async {
    VaultRecorder.debugAvailable = null;
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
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
  Future<void> until(WidgetTester t, bool Function() ok, [String? what]) async {
    for (var i = 0; i < 600 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 10));
    }
    expect(ok(), isTrue, reason: what);
  }

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 15; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 10));
    }
  }

  Finder key(String k) => find.byKey(Key(k));
  bool there(String k) => key(k).evaluate().isNotEmpty;
  final pictureOn = key('camera-picture');
  Offset middle(WidgetTester t) => t.getRect(pictureOn).center - const Offset(60, 0);

  Future<void> unlocked(WidgetTester t, {String pin = '12345678', bool create = true}) => t.runAsync(() async {
        if (create) await service.create(pin: pb(pin), initialChunks: 16);
        if (service.isUnlocked) await service.lock();
        await unlock.verifyPin(pb(pin));
      });

  Future<void> open(WidgetTester t) async {
    unawaited(pushVaultScreen(const CameraScreen()));
    await until(t, () => find.byType(Texture).evaluate().isNotEmpty, 'the camera opened');
    await t.pump(const Duration(milliseconds: 500));
    await settle(t);
  }

  Future<void> app(WidgetTester t) async {
    // A phone, not the test's landscape window.
    t.view.physicalSize = const Size(1080, 2340);
    t.view.devicePixelRatio = 2.75;
    addTearDown(t.view.reset);
    await t.pumpWidget(MultiProvider(
      providers: [
        Provider<VaultService>.value(value: service),
        ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
        ChangeNotifierProvider<VaultProvider>.value(value: vault),
      ],
      child: RootedApp(vault: service, home: const CoverHome()),
    ));
  }

  Future<void> show(WidgetTester t, {CameraChoices? choices}) async {
    await unlocked(t);
    if (choices != null) await t.runAsync(() => choices.save(service.session!));
    await app(t);
    looks.clear(); // MaterialApp asks for its own when it is built
    await open(t);
  }

  Future<void> record(WidgetTester t) async {
    await t.tap(key('camera-video'));
    await until(t, () => there('camera-timer'), 'it records');
  }

  /// Past the moment in which Stop is deaf.
  Future<void> stop(WidgetTester t) async {
    await t.pump(CameraButton.afterStart);
    await t.tap(key('camera-stop'));
    await until(t, () => there('camera-video'), 'it stopped');
    await settle(t);
  }

  Future<void> settings(WidgetTester t) async {
    await t.tap(key('camera-settings'));
    await settle(t);
    expect(find.byType(CameraPanel), findsOneWidget);
  }

  Future<void> choose(WidgetTester t, String k) async {
    await t.ensureVisible(key(k));
    await t.pump();
    await t.tap(key(k));
    await settle(t);
  }

  /// Not inside runAsync: what the screen still has running goes on by the
  /// test's clock, and the lock waits for it.
  Future<void> locked(WidgetTester t) async {
    var closed = false;
    unlock.lockVault();
    unawaited(service.lock().then((_) => closed = true));
    await until(t, () => closed, 'the vault locked');
  }

  /// After [locked]: not inside runAsync either, for the same reason.
  Future<void> enter(WidgetTester t, String pin) async {
    var entered = false;
    unawaited(unlock.verifyPin(pb(pin)).then((_) => entered = true));
    await until(t, () => entered, 'the vault opened');
  }

  Future<void> done(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await locked(t);
    await t.pump(const Duration(seconds: 1));
  }

  group('a tap on the picture', () {
    testWidgets('begins a video, and then takes photos and never ends it', (t) async {
      await show(t);
      await t.tapAt(middle(t));
      await until(t, () => there('camera-timer'));
      expect((count('startVideo'), count('photo')), (1, 0));
      for (var i = 1; i <= 3; i++) {
        await t.tapAt(middle(t));
        await until(t, () => count('photo') == i);
        await settle(t);
      }
      expect(count('startVideo'), 1);
      expect(count('stopVideo'), 0);
      expect(find.text(Tx.photoSavedVideoGoesOn), findsOneWidget);
      await stop(t);
      expect(count('stopVideo'), 1);
      await done(t);
    });

    testWidgets('twice in a hurry begins the video, and takes nothing with it', (t) async {
      starting = Completer();
      await show(t);
      await t.tapAt(middle(t));
      await t.pump(const Duration(milliseconds: 80));
      await t.tapAt(middle(t));
      await settle(t);
      starting!.complete();
      await until(t, () => there('camera-timer'));
      await settle(t);
      expect((count('startVideo'), count('photo'), count('stopVideo')), (1, 0, 0));
      await done(t);
    });

    testWidgets('just after Stop, while the video is still being closed, takes nothing', (t) async {
      stopping = Completer();
      await show(t);
      await record(t);
      await t.pump(CameraButton.afterStart);
      await t.tap(key('camera-stop'));
      await t.pump();
      await t.tapAt(middle(t));
      await settle(t);
      stopping!.complete();
      await until(t, () => there('camera-video'), 'it stopped');
      await settle(t);
      expect((count('startVideo'), count('photo'), count('stopVideo')), (1, 0, 1));
      await done(t);
    });

    testWidgets('takes a photo, or only focuses, if that was chosen', (t) async {
      await show(t, choices: const CameraChoices(tap: PictureTap.photo));
      await t.tapAt(middle(t));
      await until(t, () => count('photo') == 1);
      await settings(t);
      await choose(t, 'camera-tap-focus');
      await choose(t, 'camera-panel-done');
      await t.tapAt(middle(t));
      await settle(t);
      expect(last('focus')['hold'], isFalse);
      await record(t);
      await t.tapAt(middle(t));
      await settle(t);
      expect((count('photo'), count('startVideo'), count('focus')), (1, 1, 2));
      await done(t);
    });

    testWidgets('does nothing during a video if the phone takes no photos then, and no button offers it', (t) async {
      photoDuring = null;
      await show(t);
      expect(there('camera-photo'), isTrue);
      await record(t);
      expect(there('camera-photo'), isFalse);
      await t.tapAt(middle(t));
      await settle(t);
      expect((count('photo'), count('stopVideo')), (0, 0));
      await stop(t);
      expect(there('camera-photo'), isTrue);
      await done(t);
    });

    for (final during in [null, [4000, 3000]]) {
      testWidgets('Stop is exactly where Video was, ${during == null ? "also where Photo goes: a tap on its place ends nothing" : "beside Photo"}', (t) async {
        photoDuring = during;
        await show(t);
        final photo = t.getRect(key('camera-photo')), video = t.getRect(key('camera-video'));
        await record(t);
        expect(t.getRect(key('camera-stop')), video);
        await t.pump(CameraButton.afterStart);
        await t.tapAt(photo.center);
        await settle(t);
        expect((count('photo'), count('stopVideo')), (during == null ? 0 : 1, 0));
        await stop(t);
        expect((t.getRect(key('camera-photo')), t.getRect(key('camera-video'))), (photo, video));
        await done(t);
      });
    }

    testWidgets('a hold focuses there, until it is let go; two fingers zoom; neither takes anything', (t) async {
      await show(t);
      final hold = await t.startGesture(middle(t));
      await t.pump(CameraTouches.hold);
      await hold.up();
      await settle(t);
      expect(last('focus')['hold'], isTrue);
      expect(there('camera-focus'), isTrue);
      await t.tap(key('camera-held'));
      await settle(t);
      expect(last('focus'), isEmpty);
      expect(there('camera-focus'), isFalse);

      final a = await t.startGesture(middle(t)), b = await t.startGesture(middle(t) + const Offset(50, 0), pointer: 9);
      await b.moveBy(const Offset(50, 0));
      await a.up();
      await b.up();
      await settle(t);
      expect(last('zoom')['ratio'], closeTo(2, .01));
      expect((count('photo'), count('startVideo')), (0, 0));
      await done(t);
    });
  });

  testWidgets('a photo that fails during a video is said, and the video goes on', (t) async {
    await show(t);
    await record(t);
    photoFails = 'no picture came';
    await t.tap(key('camera-photo'));
    await until(t, () => find.text(Tx.photoNotTakenVideoGoesOn('no picture came')).evaluate().isNotEmpty);
    expect(there('camera-timer'), isTrue);
    expect(count('stopVideo'), 0);
    photoFails = null;
    await t.tap(key('camera-photo'));
    await until(t, () => find.text(Tx.photoSavedVideoGoesOn).evaluate().isNotEmpty);
    await done(t);
  });

  testWidgets('a photo that arrives after its vault has locked is kept, sealed to that vault', (t) async {
    photoComes = Completer();
    await show(t);
    await t.tap(key('camera-photo'));
    await until(t, () => count('photo') == 1, 'it is being taken');
    await settle(t);
    unlock.lockVault();
    await until(t, () => !service.isUnlocked, 'it locked');
    await settle(t);
    expect(kept, isEmpty);
    photoComes!.complete();
    await until(t, () => kept.isNotEmpty, 'the photo is kept');
    expect((kept.single['jpeg'] as Uint8List).length, 2000);
    expect((kept.single['key'] as Uint8List)[0], 4, reason: "the vault's recording key");
    expect(find.text('cover'), findsOneWidget, reason: 'and nothing is said about it');
    expect(find.byType(SnackBar), findsNothing);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
  });

  testWidgets('with no storage at all no photo is taken, and that is said; the next one is, once there is some', (t) async {
    offers['photo'] = [4000, 3000];
    vault
      ..phone = 0
      ..free = 0;
    await show(t);
    await t.tap(key('camera-photo'));
    await until(t, () => find.text(Tx.storageFullNoPhoto).evaluate().isNotEmpty);
    expect(count('photo'), 0, reason: 'the shutter did not go off');
    // Room in the vault, or on the phone, each does.
    vault.free = 30 * _mb;
    await t.tap(key('camera-photo'));
    await until(t, () => count('photo') == 1);
    await settle(t);
    vault
      ..free = 0
      ..phone = 30 * _mb;
    await t.tap(key('camera-photo'));
    await until(t, () => count('photo') == 2);
    await done(t);
  });

  testWidgets('nor during a video, which goes on', (t) async {
    offers['photo'] = [4000, 3000];
    await show(t);
    await record(t);
    vault
      ..phone = 0
      ..free = 0;
    await t.tap(key('camera-photo'));
    await until(t, () => find.text(Tx.storageFullNoPhotoVideoGoesOn).evaluate().isNotEmpty);
    expect((count('photo'), count('stopVideo')), (0, 0));
    expect(there('camera-timer'), isTrue);
    await done(t);
  });

  testWidgets('none is taken if the vault locks while the storage is looked at', (t) async {
    offers['photo'] = [4000, 3000];
    await show(t);
    vault
      ..phone = 30 * _mb
      ..looks = 0
      ..looking = Completer();
    await t.tap(key('camera-photo'));
    await until(t, () => vault.looks > 0, 'it is being looked at');
    unlock.lockVault();
    await until(t, () => !service.isUnlocked, 'it locked');
    await settle(t);
    vault.looking!.complete();
    await settle(t);
    expect(count('photo'), 0);
    expect(find.text('cover'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
  });

  testWidgets('a photo that is lost all the same is said to be, in plain words', (t) async {
    await show(t);
    for (final (why, said) in [
      (PlatformException(code: 'bulk', message: 'write failed: ENOSPC (No space left on device)'), Tx.photoLostStorageFull),
      (StateError('something else'), Tx.photoLost),
    ]) {
      vault.storingFails = why;
      await t.tap(key('camera-photo'));
      await until(t, () => find.text(said).evaluate().isNotEmpty);
      expect(find.textContaining('ENOSPC'), findsNothing);
      expect(find.textContaining('something else'), findsNothing);
    }
    await done(t);
  });

  testWidgets('sound that is missing from a video is said at its end, whatever became of it', (t) async {
    await show(t);
    for (final (ms, says, waits) in [(3240, true, false), (3240, true, true), (99, false, false), (0, false, true)]) {
      ends = {'soundMissingMs': ms};
      vault.waits = waits ? {'v1'} : null;
      await t.tap(key('camera-video'));
      await until(t, () => there('camera-timer'));
      await stop(t);
      await until(t, () => find.textContaining(waits ? Tx.noRoomItWaits : Tx.videoSavedToTheVault).evaluate().isNotEmpty, 'it says what became of it');
      expect(find.textContaining(Tx.soundMissingX('3.2')), says ? findsOneWidget : findsNothing, reason: '$ms ms');
      expect(find.textContaining('sound are missing'), says ? findsOneWidget : findsNothing, reason: '$ms ms');
      await t.pump(const Duration(seconds: 10));
      await settle(t);
    }
    await done(t);
  });

  testWidgets('while a video runs there are no settings', (t) async {
    await show(t);
    expect(there('camera-settings'), isTrue);
    await record(t);
    expect(there('camera-settings'), isFalse);
    await stop(t);
    expect(there('camera-settings'), isTrue);
    await done(t);
  });

  testWidgets('a long video that nobody touches is not ended by the inactivity lock, which counts again after it', (t) async {
    await show(t);
    await record(t);
    for (var i = 0; i < 4 * unlock.inactivityTimeoutSeconds; i++) {
      await t.pump(const Duration(seconds: 1));
    }
    expect(service.isUnlocked, isTrue);
    expect(count('stopVideo'), 0);
    await stop(t);
    for (var i = 0; i < unlock.inactivityTimeoutSeconds + 5; i++) {
      await t.pump(const Duration(seconds: 1));
    }
    await until(t, () => !service.isUnlocked, 'it locks as ever');
    await t.pump(const Duration(seconds: 1));
  });

  // ─── Nothing moves ───────────────────────────────────────────────

  /// Where everything is that a thumb may be on.
  Map<String, Rect> places(WidgetTester t) => {
        for (final k in ['camera-close', 'camera-zoom-slider', 'camera-light', 'camera-zoom', 'camera-dark', 'camera-photo', 'camera-stop', 'camera-video'])
          if (there(k)) k: t.getRect(key(k)),
      };

  for (final letters in [1.0, 2.0]) {
    testWidgets('nothing a thumb may be on moves for what is said, with letters $letters times as large', (t) async {
      t.platformDispatcher.textScaleFactorTestValue = letters;
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      await show(t);
      await record(t);
      final before = places(t);
      expect(before.keys, containsAll(['camera-zoom-slider', 'camera-light', 'camera-zoom', 'camera-dark', 'camera-photo', 'camera-stop']));
      final zoom = before['camera-zoom-slider']!;
      void same(String when) {
        expect(places(t), before, reason: when);
        expect(t.takeException(), isNull, reason: when);
      }

      Rect said() => t.getRect(find.ancestor(of: key('camera-status'), matching: find.byType(Container)).first);

      await t.tap(key('camera-photo'));
      await until(t, () => find.text(Tx.photoSavedVideoGoesOn).evaluate().isNotEmpty, 'the photo is said to be saved');
      same('a short message');
      final short = said();
      expect(short.right, lessThan(zoom.left));

      photoFails = 'the camera took too long to answer and was asked to begin again, which it did not do either. ' * 2;
      await t.tap(key('camera-photo'));
      await until(t, () => said().height > short.height * 2, 'a long message');
      same('a long message');
      expect(said().right, lessThan(zoom.left), reason: 'however long: beside the zoom, never over it');

      vault.videoProgress.value = .4;
      await t.pump();
      expect(there('camera-moving'), isTrue);
      same('something moves in');
      vault.videoProgress.value = null;

      // A touch on the message is not one on the picture, and an error stays
      // until something else is said.
      photoFails = null;
      await t.tap(key('camera-photo'));
      await until(t, () => find.text(Tx.photoSavedVideoGoesOn).evaluate().isNotEmpty);
      await t.pump(const Duration(seconds: 7));
      await settle(t);
      expect(there('camera-status'), isFalse);
      same('the message is gone');
      final hand = await t.startGesture(t.getRect(pictureOn).center + const Offset(-60, 40));
      await t.pump(const Duration(seconds: 1));
      await hand.up();
      await settle(t);
      expect(there('camera-held'), isTrue);
      expect(t.getRect(key('camera-held')).right, lessThan(zoom.left));
      same('the focus is held');
      await done(t);
    });
  }

  testWidgets('nor do Light and Dark when a video begins and the other lenses are out of reach', (t) async {
    offers
      ..['zoomMin'] = 1.0
      ..['zoomMax'] = 8.0
      ..['zoomStops'] = [1.0]
      ..['lenses'] = [
        {'id': '2', 'zoom': .6},
      ];
    await show(t);
    Map<String, Rect> small() => {for (final MapEntry(:key, :value) in places(t).entries) if ({'camera-light', 'camera-dark', 'camera-zoom-slider'}.contains(key)) key: value};
    final before = small();
    await record(t);
    expect(there('camera-zoom'), isFalse);
    expect(small(), before);
    // Zoomed in, there is a way back: in the same place.
    await t.drag(key('camera-zoom-slider'), const Offset(0, -60));
    await settle(t);
    expect(there('camera-zoom'), isTrue);
    expect(small(), before);
    await done(t);
  });

  testWidgets('nor on a phone with one lens, when it is zoomed', (t) async {
    offers
      ..['zoomMin'] = 1.0
      ..['zoomMax'] = 8.0
      ..['zoomStops'] = [1.0];
    await show(t);
    await record(t);
    final before = places(t);
    await t.drag(key('camera-zoom-slider'), const Offset(0, -60));
    await settle(t);
    expect(last('zoom')['ratio'], greaterThan(1.1));
    expect(places(t), before);
    await done(t);
  });

  group('Dark', () {
    // Not the navigation bar: Android has a bright panel of its own for that.
    const hidden = ['SystemUiOverlay.bottom'], back = ['SystemUiOverlay.top', 'SystemUiOverlay.bottom'];
    List<Object?> asked() => [for (final b in bars) b.arguments];

    /// What is in the navigation bar, and whether Android may lay something
    /// behind it.
    List<Object?> navigation() => [
          for (final l in looks)
            if (l.arguments case final Map<Object?, Object?> a) (a['systemNavigationBarIconBrightness'], a['systemNavigationBarContrastEnforced']),
        ];
    const dark = ('Brightness.dark', false), light = ('Brightness.light', true);

    testWidgets('hides the status bar and darkens the navigation bar; a tap or Back brings them back as they were', (t) async {
      await show(t);
      await record(t);
      expect(bars, isEmpty);
      await t.tap(key('camera-dark'));
      await t.pump();
      expect(asked(), [hidden]);
      expect(navigation(), [dark]);
      await t.pump(const Duration(seconds: 4));
      await t.tapAt(middle(t));
      await settle(t);
      expect(asked(), [hidden, back]);
      await t.tap(key('camera-dark'));
      await t.pump();
      await t.binding.handlePopRoute();
      await settle(t);
      expect(asked(), [hidden, back, hidden, back]);
      expect(navigation(), [dark, light, dark, light]);
      await done(t);
      expect(bars, hasLength(4), reason: 'nothing more to bring back');
    });

    testWidgets('and leaving the camera does', (t) async {
      await show(t);
      await t.tap(key('camera-dark'));
      await t.pump();
      rootNavigatorKey.currentState!.pop();
      await settle(t);
      await t.pump(const Duration(seconds: 1));
      expect(find.byType(CameraScreen), findsNothing);
      expect(asked(), [hidden, back]);
      expect(navigation(), [dark, light]);
      await done(t);
    });

    testWidgets('and a lock does, on screen', (t) async {
      await show(t);
      await t.tap(key('camera-dark'));
      await t.pump();
      await locked(t);
      expect(asked(), [hidden, back]);
      expect(navigation(), [dark, light]);
      await t.pump();
      expect(find.text('cover'), findsOneWidget);
      expect(bars, hasLength(2));
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 1));
    });

    testWidgets('and a lock does in the background, where the screen itself stays until the app is back', (t) async {
      await show(t);
      await t.tap(key('camera-dark'));
      await t.pump();
      addTearDown(() => t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      await lockInBackground(t, unlock);
      expect(find.byType(CameraScreen, skipOffstage: false), findsOneWidget);
      expect(asked(), [hidden, back]);
      expect(navigation(), [dark, light]);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(find.byType(CameraScreen, skipOffstage: false), findsNothing);
      expect(bars, hasLength(2));
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 1));
    });

    // The app is drawn under the status bar on every phone, and under the
    // navigation bar on newer ones.
    for (final older in [false, true]) {
      testWidgets('nothing moves for the status bar ${older ? 'on an older phone' : 'on a newer phone'}', (t) async {
        await show(t);
        const dpr = 2.75;
        final all = Size(1080, older ? 2340 - 126 : 2340);
        void barThere(bool there) {
          t.view.physicalSize = all;
          t.view.padding = FakeViewPadding(top: there ? 66 : 0, bottom: older ? 0 : 126);
          t.view.viewPadding = t.view.padding;
        }

        barThere(true);
        await t.pump();
        await record(t);
        final before = places(t), picture = t.getRect(pictureOn);
        expect(before['camera-stop']!.bottom, lessThan((2340 - 126) / dpr));
        await t.tap(key('camera-dark'));
        await t.pump();
        barThere(false);
        await t.pump();
        expect(t.getRect(key('camera-darkness')), Offset.zero & all / dpr, reason: 'all of it, also where the bars are');
        await t.tapAt(middle(t));
        await t.pump();
        expect(places(t), before, reason: 'the bar is not back yet');
        expect(t.getRect(pictureOn), picture);
        await t.pump(const Duration(milliseconds: 300));
        barThere(true);
        await t.pump();
        expect(places(t), before);
        await t.pump(const Duration(seconds: 1));
        expect(places(t), before);
        await done(t);
      });
    }

    testWidgets('is black, the video goes on, and a tap only brings the picture back', (t) async {
      await show(t);
      await record(t);
      await t.tap(key('camera-dark'));
      await t.pump();
      final black = key('camera-darkness');
      expect(t.getRect(black), Offset.zero & t.view.physicalSize / t.view.devicePixelRatio, reason: 'all of the screen');
      expect(t.widget<ColoredBox>(find.descendant(of: black, matching: find.byType(ColoredBox))).color, Colors.black);
      expect(find.text(Tx.darkRecording), findsOneWidget);
      await t.pump(const Duration(seconds: 4));
      expect(find.text(Tx.darkRecording), findsNothing, reason: 'then nothing glows');
      expect(count('stopVideo'), 0);
      // Also where the buttons are.
      await t.tapAt(t.getCenter(key('camera-stop')));
      await settle(t);
      expect(black, findsNothing);
      expect((count('photo'), count('stopVideo')), (0, 0));
      await done(t);
    });

    testWidgets('before a video, a tap begins none, and Back only ends it', (t) async {
      await show(t);
      await t.tap(key('camera-dark'));
      await t.pump();
      await t.tapAt(middle(t));
      await settle(t);
      expect(there('camera-darkness'), isFalse);
      expect(count('startVideo'), 0);
      await t.tap(key('camera-dark'));
      await t.pump();
      await t.binding.handlePopRoute();
      await settle(t);
      expect(there('camera-darkness'), isFalse);
      expect(find.byType(CameraScreen), findsOneWidget);
      await done(t);
    });
  });

  group('the settings', () {
    testWidgets('say what each video level takes, how long it can be, and how large a photo during it is', (t) async {
      vault.free = 1800 * _mb;
      await show(t);
      await settings(t);
      expect(find.text('900 MB a minute'), findsOneWidget);
      expect(find.text('190 MB a minute'), findsOneWidget);
      expect(find.text('60 MB a minute'), findsOneWidget);
      expect(t.widget<Text>(key('camera-video-best-left')).data, '2 min left');
      expect(t.widget<Text>(key('camera-video-standard-left')).data, '30 min left');
      expect(t.widget<Text>(key('camera-video-best-photo')).data, 'If you take a photo while filming: 12\u00a0MP');
      expect(there('camera-video-small'), isFalse, reason: 'this camera does not have it');
      await done(t);
    });

    testWidgets('say what a video of each level is, in plain words', (t) async {
      Map<String, Object?> level(int w, int h, int fps, {bool stereo = true, bool tenBit = false}) => {
            'width': w, 'height': h, 'fps': fps, 'stereo': stereo, 'tenBit': tenBit, //
            'bitRate': 8 * _mb, 'rate': _mb, 'secondsLeft': 36000,
          };
      offers['videoLevels'] = {
        'best': level(3840, 2160, 60, tenBit: true),
        'high': level(3840, 2160, 60),
        'standard': level(1280, 720, 30),
        'small': level(1280, 720, 30, stereo: false),
      };
      await show(t);
      await settings(t);
      // Under the level's name.
      String what(String id) =>
          t.widgetList<Text>(find.descendant(of: key('camera-video-$id'), matching: find.byType(Text))).elementAt(1).data!;
      expect({for (final id in ['best', 'high', 'standard', 'small']) id: what(id)}, {
        'best': '4K video, smoother motion, stereo sound, 10 bit colour',
        'high': '4K video, smoother motion, stereo sound',
        'standard': '720p video, stereo sound',
        'small': '720p video',
      });
      await done(t);
    });

    testWidgets('what the phone cannot do is not there', (t) async {
      offers = {'videoLevels': (offers['videoLevels'] as Map), 'photoLevels': offers['photoLevels'], 'canFocus': true};
      photoDuring = null;
      await show(t);
      expect(there('camera-light') || there('camera-zoom') || there('camera-zoom-slider'), isFalse);
      await settings(t);
      for (final k in ['camera-flash', 'camera-raw', 'camera-less', 'camera-ten', 'camera-switch', 'camera-brightness']) {
        expect(key(k), findsNothing, reason: k);
      }
      expect(t.widget<Text>(key('camera-video-best-photo')).data, 'No photos while filming');
      await done(t);
    });

    testWidgets('a level is used at once, and kept; flash and brightness stay, the light goes off', (t) async {
      await show(t);
      await t.tap(key('camera-light'));
      await settle(t);
      await settings(t);
      await choose(t, 'camera-flash');
      await choose(t, 'camera-flash');
      expect(last('flash')['mode'], 'on');
      final before = count('open');
      await choose(t, 'camera-video-best');
      expect(count('open'), before + 1);
      expect(last('open')['videoLevel'], 'best');
      expect(calls.lastIndexWhere((c) => c.method == 'flash'), greaterThan(calls.lastIndexWhere((c) => c.method == 'open')),
          reason: 'a new opening switches the flash off');
      expect(last('flash')['mode'], 'on');
      await until(t, () => CameraQuality.of(service.session!).video == 'best');
      await choose(t, 'camera-panel-done');
      expect(there('camera-panel'), isFalse);
      expect(t.widget<Icon>(find.descendant(of: key('camera-light'), matching: find.byType(Icon))).icon, Icons.flashlight_off_rounded);
      await done(t);
    });

    testWidgets('are kept in the vault, for each vault its own', (t) async {
      await unlocked(t);
      await t.runAsync(() => service.session!.createDecoy(pin: pb('73519428')));
      await app(t);
      await open(t);
      await settings(t);
      await choose(t, 'camera-tap-photo');
      await choose(t, 'camera-at-once');
      await choose(t, 'camera-buzz');
      await until(t, () {
        final c = CameraChoices.of(service.session!);
        return c.tap == PictureTap.photo && c.recordAtOnce && !c.buzz;
      }, 'they are in this vault');
      await locked(t);
      await enter(t, '73519428');
      final other = CameraChoices.of(service.session!);
      expect((other.tap, other.recordAtOnce, other.secondsBefore, other.buzz), (PictureTap.video, false, false, true));
      await locked(t);
      await enter(t, '12345678');
      expect(CameraChoices.of(service.session!).tap, PictureTap.photo);
      await done(t);
    });

    testWidgets('Back closes them, not the camera', (t) async {
      await show(t);
      await settings(t);
      await t.binding.handlePopRoute();
      await settle(t);
      expect(there('camera-panel'), isFalse);
      expect(find.byType(CameraScreen), findsOneWidget);
      await done(t);
    });
  });

  group('the zoom', () {
    String at(WidgetTester t) => t.widget<Text>(key('camera-zoom-at')).data!;

    testWidgets("the button goes from lens to lens, the slider over the phone's whole range", (t) async {
      await show(t);
      expect(at(t), '1×');
      await t.tap(key('camera-zoom'));
      await settle(t);
      expect(at(t), '5×');
      expect(there('camera-enlarged'), isFalse, reason: 'that is still the lens');
      await t.tap(key('camera-zoom'));
      await settle(t);
      expect(at(t), '0.5×');
      await t.drag(key('camera-zoom-slider'), const Offset(0, -400));
      await settle(t);
      expect(at(t), '100×');
      expect(last('zoom')['ratio'], 100);
      expect(there('camera-enlarged'), isTrue);
      await t.drag(key('camera-zoom-slider'), const Offset(0, 800));
      await settle(t);
      expect(at(t), '0.5×');
      expect((count('photo'), count('startVideo')), (0, 0));
      await done(t);
    });

    testWidgets('a lens that is a camera of its own is opened, but not during a video, which that would end', (t) async {
      offers
        ..['zoomMin'] = 1.0
        ..['zoomMax'] = 8.0
        ..['zoomStops'] = [1.0]
        ..['lenses'] = [
          {'id': '2', 'zoom': .6},
        ];
      await show(t);
      expect(there('camera-zoom'), isTrue);
      await record(t);
      expect(there('camera-zoom'), isFalse);
      await stop(t);
      offers
        ..['zoomBase'] = .6
        ..['lenses'] = [
          {'id': '0', 'zoom': 1.0},
        ];
      await t.tap(key('camera-zoom'));
      await settle(t);
      expect(last('open')['lens'], '2');
      expect(at(t), '0.6×');
      await done(t);
    });
  });

  group('recording as soon as the camera opens', () {
    const atOnce = CameraChoices(recordAtOnce: true);

    testWidgets('begins by itself, once', (t) async {
      offers
        ..['zoomMin'] = 1.0
        ..['zoomMax'] = 8.0
        ..['zoomStops'] = [1.0]
        ..['lenses'] = [
          {'id': '2', 'zoom': .6},
        ];
      await show(t, choices: atOnce);
      await until(t, () => there('camera-timer'));
      expect(calls.map((c) => c.method), containsAllInOrder(['open', 'firstPicture', 'startVideo']));
      await stop(t);
      await settings(t);
      await choose(t, 'camera-switch');
      await settle(t);
      await choose(t, 'camera-panel-done');
      expect(count('startVideo'), 1, reason: 'another camera begins none');
      // Nor one that is opened without the settings, which hold it back anyway.
      final opened = count('open');
      await t.tap(key('camera-zoom'));
      await settle(t);
      expect(count('open'), opened + 1);
      expect(count('startVideo'), 1, reason: 'nor does another lens');
      await done(t);
    });

    testWidgets('is off unless chosen', (t) async {
      await show(t);
      await t.pump(const Duration(seconds: 2));
      expect(count('startVideo'), 0);
      await done(t);
    });

    testWidgets('without the microphone it does not, says why, and asks nothing', (t) async {
      missing = {microphone};
      await show(t, choices: atOnce);
      await until(t, () => find.text(Tx.atOnceNoMicrophone).evaluate().isNotEmpty);
      expect(count('startVideo'), 0);
      expect(asked, isNot(contains(microphone)));
      await done(t);
    });

    testWidgets('nor without a picture', (t) async {
      picture = false;
      await show(t, choices: atOnce);
      await until(t, () => find.text(Tx.atOnceNoPicture).evaluate().isNotEmpty);
      expect(count('startVideo'), 0);
      await done(t);
    });
  });

  group('the seconds before the tap', () {
    const before = CameraChoices(secondsBefore: true);

    testWidgets('are not kept unless chosen; switched on, the microphone is asked for there', (t) async {
      missing = {microphone};
      await show(t);
      await t.pump(const Duration(seconds: 10));
      expect(count('early'), 0);
      expect(there('camera-before-on'), isFalse);
      await settings(t);
      await choose(t, 'camera-before');
      expect(asked, contains(microphone));
      expect(early, isTrue);
      expect(CameraChoices.of(service.session!).secondsBefore, isTrue);
      await choose(t, 'camera-panel-done');
      expect(t.widget<Text>(key('camera-before-on')).data, '5 s before');
      await settings(t);
      await choose(t, 'camera-before');
      expect(early, isFalse);
      expect(there('camera-before-on'), isFalse);
      await done(t);
    });

    testWidgets('are in the video, and it says so', (t) async {
      await show(t, choices: before);
      expect(early, isTrue);
      final pill = t.getRect(find.ancestor(of: key('camera-before-on'), matching: find.byType(DecoratedBox)).first);
      expect(there('camera-time-left'), isTrue);
      expect(pill.left - t.getRect(key('camera-close')).right, greaterThanOrEqualTo(8), reason: 'the longest line there is touches no button');
      expect(t.getRect(key('camera-settings')).left - pill.right, greaterThanOrEqualTo(8));
      await record(t);
      expect(t.widget<Text>(key('camera-timer')).data, '00:05');
      expect(find.text(Tx.recordingWithXBefore(5)), findsOneWidget);
      expect(there('camera-before-on'), isFalse);
      await stop(t);
      expect(there('camera-before-on'), isTrue, reason: 'the next ones');
      await done(t);
    });

    testWidgets('are given up by a phone that is too hot, and that is said once', (t) async {
      await show(t, choices: before);
      earlyOff = 'hot';
      await t.pump(const Duration(seconds: 4));
      await settle(t);
      expect(find.text(Tx.secondsBeforeOffHot), findsOneWidget);
      expect(there('camera-before-on'), isFalse);
      final asked = count('earlyStatus');
      await t.pump(const Duration(seconds: 20));
      expect(count('earlyStatus'), asked, reason: 'they stay off');
      await done(t);
    });

    testWidgets('are not kept while the app is not in front', (t) async {
      await show(t, choices: before);
      for (final s in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
        t.binding.handleAppLifecycleStateChanged(s);
      }
      await settle(t);
      expect(early, isFalse);
      for (final s in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
        t.binding.handleAppLifecycleStateChanged(s);
      }
      await settle(t);
      expect(early, isTrue);
      await done(t);
    });

    /// What was asked about them from call [n] on.
    List<String> askedSince(int n) => [
          for (final c in calls.skip(n))
            if (c.method.startsWith('early')) c.method == 'early' ? 'early ${(c.arguments as Map)['on']}' : c.method,
        ];

    /// How a video ends: with Stop, or by itself; and what comes of it.
    final waysToEnd = <String, ({bool stop, void Function() how})>{
      'Stop': (stop: true, how: () {}),
      'Stop, with something gone wrong': (stop: true, how: () => ends = const {'error': 'the encoder stopped'}),
      'Stop, and the camera fails': (stop: true, how: () => stopFails = 'no answer'),
      'the phone is full': (
        stop: false,
        how: () {
          status = const {'ended': 'storage almost full'};
          ends = const {'error': 'storage almost full'};
        },
      ),
      'the camera was taken away': (
        stop: false,
        how: () {
          taken = true;
          status = const {'ended': 'the camera was taken away'};
          ends = const {'error': 'the camera was taken away'};
        },
      ),
    };
    for (final MapEntry(key: what, value: (:stop, :how)) in waysToEnd.entries) {
      Future<void> pressStop(WidgetTester t) async {
        await t.pump(CameraButton.afterStart);
        stopping = Completer();
        await t.tap(key('camera-stop'));
        await t.pump();
        expect(count('stopVideo'), 1);
      }

      testWidgets('a video ends with the app left ($what): they are not kept again until it is back', (t) async {
        await show(t, choices: before);
        await record(t);
        if (stop) await pressStop(t);
        final n = calls.length, b = begun;
        leaveApp(t);
        await settle(t);
        how();
        stop ? stopping!.complete() : await t.pump(const Duration(seconds: 1));
        await settle(t);
        expect((count('stopVideo'), filming), (1, false));
        await t.pump(const Duration(seconds: 10));
        await settle(t);
        expect(askedSince(n), ['early false'], reason: 'said as the app was left, and nothing after it');
        expect((wanted, early), (false, false));
        if (!stop) expect(begun, b, reason: 'not for a moment either');
        returnToApp(t);
        await settle(t);
        expect(askedSince(n), ['early false', 'early true']);
        expect(early, !taken);
        await done(t);
      });

      testWidgets('a video ends with the app in front ($what): they are kept as before, and nobody is told to', (t) async {
        await show(t, choices: before);
        await record(t);
        if (stop) await pressStop(t);
        final n = calls.length;
        how();
        stop ? stopping!.complete() : await t.pump(const Duration(seconds: 1));
        await settle(t);
        expect((count('stopVideo'), filming), (1, false));
        expect(askedSince(n), ['earlyStatus']);
        expect(wanted, isTrue);
        expect(early, !taken && stopFails == null);
        expect(there('camera-before-on'), early);
        await done(t);
      });
    }

    testWidgets('left during a video and back before it ends: they are kept after it', (t) async {
      await show(t, choices: before);
      await record(t);
      final n = calls.length;
      leaveApp(t);
      await settle(t);
      returnToApp(t);
      await settle(t);
      expect(there('camera-before-on'), isFalse, reason: 'it records');
      expect(filming, isTrue);
      await stop(t);
      expect(askedSince(n), ['early false', 'early true', 'earlyStatus']);
      expect((early, there('camera-before-on')), (true, true));
      await done(t);
    });

    // The phone's answer that it keeps them comes only when the app has been
    // left since it was asked for.
    final lateAnswers = <String, Future<void> Function(WidgetTester t)>{
      'the camera has opened': (t) async {
        says = Completer();
        await show(t, choices: before);
      },
      'the app came back': (t) async {
        await show(t, choices: before);
        leaveApp(t);
        await settle(t);
        says = Completer();
        returnToApp(t);
      },
      'a video has ended': (t) async {
        await show(t, choices: before);
        await record(t);
        says = Completer();
        await stop(t);
      },
    };
    for (final MapEntry(key: what, value: ask) in lateAnswers.entries) {
      testWidgets('$what, and the app is left before the phone says that it keeps them: it does not', (t) async {
        await ask(t);
        await settle(t);
        expect((early, there('camera-before-on')), (true, false), reason: 'it does, and has not said so');
        final n = calls.length;
        leaveApp(t);
        await settle(t);
        says!.complete();
        says = null;
        await settle(t);
        await t.pump(const Duration(seconds: 10));
        await settle(t);
        expect(askedSince(n), ['early false']);
        expect(early, isFalse);
        returnToApp(t);
        await settle(t);
        expect((early, there('camera-before-on')), (true, true));
        await done(t);
      });
    }

    testWidgets('no video begins for want of storage, the app left meanwhile: they are not kept', (t) async {
      await show(t, choices: before);
      vault
        ..looks = 0
        ..looking = Completer();
      await t.tap(key('camera-video'));
      await until(t, () => vault.looks > 0, 'it is being looked at');
      final n = calls.length;
      leaveApp(t);
      await settle(t);
      vault
        ..phone = 0
        ..looking!.complete();
      await settle(t);
      expect(count('startVideo'), 0);
      expect(askedSince(n), ['early false']);
      expect(early, isFalse);
      returnToApp(t);
      await settle(t);
      expect(early, isTrue);
      await done(t);
    });

    testWidgets('the camera begins no video, the app left meanwhile: they are not kept', (t) async {
      await show(t, choices: before);
      starting = Completer();
      startFails = 'no answer';
      await t.tap(key('camera-video'));
      await until(t, () => count('startVideo') == 1, 'it is asked to');
      final n = calls.length;
      leaveApp(t);
      await settle(t);
      starting!.complete();
      await settle(t);
      expect(askedSince(n), ['early false']);
      expect((filming, wanted, early), (false, false, false));
      returnToApp(t);
      await settle(t);
      expect(early, isTrue);
      await done(t);
    });

    testWidgets('switched off just as a video begins: they are not kept after it', (t) async {
      await show(t, choices: before);
      await settings(t);
      await t.ensureVisible(key('camera-before'));
      await t.pump();
      await t.tap(key('camera-before')); // still being saved as the video begins
      await t.pump();
      await t.tap(key('camera-panel-done'));
      await t.pump();
      await t.pump(const Duration(milliseconds: 500));
      expect(wanted, isTrue);
      await t.tap(key('camera-video'));
      await until(t, () => there('camera-timer'), 'it records');
      await stop(t);
      expect(CameraChoices.of(service.session!).secondsBefore, isFalse);
      expect((wanted, early), (false, false));
      await done(t);
    });

    for (final anew in [false, true]) {
      testWidgets('a video pressed for before the camera was ready${anew ? ', opened anew' : ''}: they are kept after it', (t) async {
        if (anew) {
          await show(t, choices: before);
          await settings(t);
        } else {
          await unlocked(t);
          await t.runAsync(() => before.save(service.session!));
          await app(t);
        }
        opening = Completer();
        final n = count('open');
        if (anew) {
          await choose(t, 'camera-video-high');
          await choose(t, 'camera-panel-done');
        } else {
          unawaited(pushVaultScreen(const CameraScreen()));
        }
        await until(t, () => count('open') == n + 1, 'it is opening');
        await t.pump(const Duration(milliseconds: 500));
        await t.tap(key('camera-video'));
        opening!.complete();
        await until(t, () => there('camera-timer'), 'it records');
        expect(there('camera-before-on'), isFalse);
        await stop(t);
        expect((early, there('camera-before-on')), (true, true));
        await done(t);
      });
    }
  });

  // A lock takes the vault's screens off the navigator at once, but this one
  // is still there until the next frame. What it has been waiting for reaches
  // it until then, and so does the app's coming back, which is told before a
  // frame is drawn.
  group('after a lock, until the next frame takes the screen away:', () {
    const camera = 1;

    /// Leaves the app and locks; then [comes] what the screen was waiting for,
    /// and then the app is back. From the leaving on the camera is asked for
    /// [asks], and nobody for a permission.
    Future<void> lockedMeanwhile(WidgetTester t, {void Function()? comes, List<String> asks = const ['close']}) async {
      addTearDown(() => t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      final before = calls.length, questions = asked.length;
      await lockInBackground(t, unlock);
      comes?.call();
      await settle(t);
      expect(find.byType(CameraScreen, skipOffstage: false), findsOneWidget, reason: 'it is still there');
      returnToApp(t);
      await settle(t);
      expect([
        for (final c in calls.skip(before)) c.method == 'early' ? 'early ${(c.arguments as Map)['on']}' : c.method,
      ], asks);
      expect(asked.skip(questions), isEmpty, reason: 'and nobody is asked for a permission');
      expectOnlyTheCover();
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 1));
    }

    testWidgets('the camera is allowed only now: it is not opened', (t) async {
      answering = Completer();
      await unlocked(t);
      await app(t);
      unawaited(pushVaultScreen(const CameraScreen()));
      await until(t, () => asked.contains(camera), 'the permission is asked for');
      await lockedMeanwhile(t, comes: () => answering!.complete());
    });

    testWidgets('it has opened only now, and was to be opened anew after that: it is not, nor is anything else asked of it', (t) async {
      await show(t);
      await settings(t);
      opening = Completer();
      await choose(t, 'camera-video-high');
      await choose(t, 'camera-video-best');
      expect(count('open'), 2, reason: 'the last choice waits for the opening before it');
      await lockedMeanwhile(t, comes: () => opening!.complete());
    });

    testWidgets('the app is back: the seconds before a video are not kept again', (t) async {
      await show(t, choices: const CameraChoices(secondsBefore: true));
      expect(early, isTrue);
      await lockedMeanwhile(t, asks: const ['early false', 'close']);
    });

    testWidgets('but they are still switched off', (t) async {
      await show(t, choices: const CameraChoices(secondsBefore: true));
      addTearDown(() => t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await t.pump();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      unlock.lockVault(); // as leaving the app does, before "paused" (main.dart)
      expect((service.isUnlocked, early), (false, true));
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await settle(t);
      expect(find.byType(CameraScreen, skipOffstage: false), findsOneWidget, reason: 'it is still there');
      expect(early, isFalse);
      returnToApp(t);
      await settle(t);
      expect(early, isFalse);
      await done(t);
    });

    testWidgets('the seconds before were just switched on: the microphone is not asked for', (t) async {
      await show(t);
      await settings(t);
      await t.ensureVisible(key('camera-before'));
      await t.pump();
      await t.tap(key('camera-before')); // still being saved as the vault locks
      await lockedMeanwhile(t);
    });

    testWidgets('the microphone is allowed for them only now: they are not kept', (t) async {
      await show(t);
      await settings(t);
      answering = Completer();
      await choose(t, 'camera-before');
      expect(asked.last, microphone);
      await lockedMeanwhile(t, comes: () => answering!.complete());
    });

    testWidgets("the phone's storage was looked at for a video: the microphone is not asked for, and none begins", (t) async {
      await show(t);
      vault
        ..looks = 0
        ..looking = Completer();
      await t.tap(key('camera-video'));
      await until(t, () => vault.looks > 0, 'it is being looked at');
      await lockedMeanwhile(t, comes: () => vault.looking!.complete());
    });

    testWidgets('the microphone is allowed for a video only now: none begins', (t) async {
      await show(t);
      final s = service.session!;
      await t.runAsync(() => RecordingKeys.publicKey(s));
      // The vault is still closing: its key for recordings can be read.
      final lastWrite = Completer<Uint8List>();
      var writing = false;
      final day = DateTime(2026, 12, 27);
      s.importStream(
        3,
        VaultItem(id: 'x', title: 'x.pdf', category: ItemKind.document, mimeType: 'application/pdf', fileSizeBytes: 3, createdAt: day, updatedAt: day),
        (_) {
          writing = true;
          return lastWrite.future;
        },
      ).ignore();
      await until(t, () => writing, 'it is being written');
      answering = Completer();
      await t.tap(key('camera-video'));
      await until(t, () => asked.contains(microphone), 'the permission is asked for');
      await lockedMeanwhile(t, comes: () => answering!.complete());
      expect(s.isOpen, isTrue, reason: 'it was closing all the time');
      lastWrite.complete(Uint8List(3));
      await until(t, () => !s.isOpen, 'it has closed');
    });

    testWidgets('the key for a raw photo is there only now: none is taken', (t) async {
      offers['rawOn'] = true;
      await show(t);
      newKey = Completer();
      await t.tap(key('camera-photo'));
      await until(t, () => keysMade == 1, 'the key is being made');
      await lockedMeanwhile(t, comes: () => newKey!.complete());
      expect(kept, isEmpty);
    });

    for (final known in [false, true]) {
      testWidgets(known ? 'the place is allowed only now: it is not looked for' : 'whether the place is allowed is known only now: it is not asked for', (t) async {
        missing = {place};
        await show(t);
        await t.tap(key('camera-photo'));
        await until(t, () => service.session!.entries.isNotEmpty, 'the first shot');
        await settle(t);
        final held = Completer<void>();
        known ? answering = held : placeKnown = held;
        await t.pump(const Duration(seconds: 5)); // a quiet moment
        await settle(t);
        expect(asked.contains(place), known);
        await lockedMeanwhile(t, comes: held.complete);
      });
    }
  });

  group('replacing the oldest when everything is full', () {
    const full = {'secondsLeft': 40, 'tight': true, 'done': ['v1']};

    /// The camera's screen in a vault that is set to it.
    Future<void> showOn(WidgetTester t, {bool may = true, CameraChoices choices = const CameraChoices()}) async {
      vault.may = may;
      await unlocked(t);
      await t.runAsync(() async {
        await Overwrite.setReplacing(service.session!, true);
        await choices.save(service.session!);
      });
      await app(t);
      await open(t);
    }

    testWidgets('is off, takes a hold and the PIN to switch on, and the PIN to switch off', (t) async {
      await show(t);
      expect(there('camera-overwrite-on'), isFalse);
      await settings(t);
      await choose(t, 'camera-overwrite');
      expect(find.text(Tx.replaceCaution), findsOneWidget);
      expect(find.text(Tx.replaceSafe), findsOneWidget);
      expect(find.text(Tx.replaceLimits), findsOneWidget);
      expect(there('overwrite-set-up'), isTrue, reason: 'this vault has no backup');
      // A tap is not a hold.
      await t.ensureVisible(key('overwrite-hold'));
      await t.pumpAndSettle();
      await t.tap(key('overwrite-hold'));
      await settle(t);
      expect(there('overwrite-ask'), isTrue);

      Future<void> hold() async {
        final g = await t.startGesture(t.getCenter(key('overwrite-hold')));
        await t.pump(const Duration(milliseconds: 150)); // see below
        await t.pump(const Duration(milliseconds: 1200));
        await g.up();
        await until(t, () => there('confirm-pin'), 'the PIN is asked for');
      }

      await hold();
      await t.tap(find.text('Cancel'));
      await settle(t);
      expect(Overwrite.isOn(service.session!), isFalse);
      expect(there('camera-overwrite-on'), isFalse);

      await choose(t, 'camera-overwrite');
      await t.ensureVisible(key('overwrite-hold'));
      await t.pumpAndSettle();
      await hold();
      await typePin(t, '12345678');
      await t.tap(key('confirm-pin-ok'));
      await until(t, () => Overwrite.isOn(service.session!), 'it is on');
      await settle(t);
      await t.tap(key('camera-panel-done'));
      await settle(t);
      expect(there('camera-overwrite-on'), isTrue, reason: 'and the camera shows it');

      await settings(t);
      Future<void> off() async {
        await choose(t, 'camera-overwrite');
        expect(there('overwrite-ask'), isFalse, reason: 'no warning for that');
        expect(there('confirm-pin'), isTrue, reason: 'but the PIN, again');
      }

      await off();
      await t.tap(find.text('Cancel'));
      await settle(t);
      expect(Overwrite.isOn(service.session!), isTrue);
      await off();
      await typePin(t, '12345678');
      await t.tap(key('confirm-pin-ok'));
      await until(t, () => !Overwrite.isOn(service.session!), 'it is off');
      await settle(t);
      await t.tap(key('camera-panel-done'));
      await settle(t);
      expect(there('camera-overwrite-on'), isFalse);
      await done(t);
    });

    for (final on in [true, false]) {
      final which = 'switching it ${on ? 'on' : 'off'}';

      /// The switch is tapped, up to the question for the PIN, and [pin] typed.
      Future<void> change(WidgetTester t, String pin) async {
        await choose(t, 'camera-overwrite');
        if (on) {
          await t.ensureVisible(key('overwrite-hold'));
          await t.pumpAndSettle();
          final g = await t.startGesture(t.getCenter(key('overwrite-hold')));
          await t.pump(const Duration(milliseconds: 150)); // on a sheet that can be dragged, a press counts after 100 ms
          await t.pump(const Duration(milliseconds: 1200));
          await g.up();
        }
        await until(t, () => there('confirm-pin'), 'the PIN is asked for');
        await settle(t);
        await typePin(t, pin);
        buzzes.clear();
        ticks = 0;
        await t.tap(key('confirm-pin-ok'));
      }

      testWidgets("$which: a decoy's PIN, the duress PIN and the stop code are refused like any wrong PIN", (t) async {
        await (on ? show(t) : showOn(t));
        await t.runAsync(() => giveOtherPins(service.session!));
        final setOff = SetOff(service);
        await settings(t);
        final seen = <String, Object>{};
        for (final MapEntry(key: whose, value: pin) in otherPins.entries) {
          await change(t, pin);
          await until(t, () => find.text('Not recognised.').evaluate().isNotEmpty, '$whose is refused');
          await until(t, () => !there('confirm-pin'), 'the question has gone');
          await settle(t);
          seen[whose] = [textsOnScreen(), '$buzzes', ticks];
          expect(unlock.failedAttempts, seen.length, reason: '$whose counts');
          expect(Overwrite.isOn(service.session!), !on, reason: 'as it was');
          await t.pump(const Duration(seconds: 5)); // the message goes
          await settle(t);
        }
        for (final whose in seen.keys) {
          expect(seen[whose], seen.values.first, reason: whose);
        }
        expect((setOff.erased, setOff.queueAsked), (0, 0));
        expect(service.isUnlocked, isTrue);
        expect(count('close'), 0, reason: 'the camera stays open');
        await done(t);
      });

      testWidgets('$which: the fifth refused PIN, wherever the others were typed, locks the vault, and the camera closes', (t) async {
        await (on ? show(t) : showOn(t));
        for (var i = 0; i < 4; i++) {
          await t.runAsync(unlock.registerRefusedPin);
        }
        expect(service.isUnlocked, isTrue);
        await settings(t);
        final before = calls.length;
        await change(t, '11112222');
        await until(t, () => !service.isUnlocked, 'it locks');
        await settle(t);
        expectOnlyTheCover();
        expect(unlock.state, AccessState.lockout);
        expect(await t.runAsync(AuthService().getLockoutEndTime), isNotNull, reason: 'kept, for the next process');
        expect([for (final c in calls.skip(before)) c.method], ['close']);
        VaultSession? again;
        unawaited(service.unlockWithPin(pb('12345678')).then((s) => again = s));
        await until(t, () => again != null, 'the vault opens again');
        expect(Overwrite.isOn(again!), !on, reason: 'as it was');
        await done(t);
        await t.pump(const Duration(minutes: 1)); // the lockout's own timer
      });
    }

    testWidgets('a video goes on when the phone is full, and what is finished of it moves in', (t) async {
      await showOn(t);
      await record(t);
      expect(last('startVideo')['goOnWhenFull'], isTrue);
      await t.pump(const Duration(seconds: 1));
      await settle(t);
      expect(vault.replacedFor, isEmpty, reason: 'not before it is full');
      status = full;
      await t.pump(const Duration(seconds: 1));
      await until(t, () => vault.replacedFor.isNotEmpty);
      expect(vault.replacedFor.first.$1, {'v1'});
      expect(vault.replacedFor.first.$2, isTrue, reason: 'one at a time');
      expect(there('camera-replacing'), isTrue);
      expect(there('camera-time-left'), isFalse, reason: 'it no longer ends when the storage does');
      expect(there('camera-timer'), isTrue);
      expect(count('goOnNoMore'), 0);
      await stop(t);
      await done(t);
    });

    testWidgets('until nothing is left that may go: then it ends as without it', (t) async {
      await showOn(t);
      await record(t);
      vault.stuck = true;
      status = full;
      await t.pump(const Duration(seconds: 1));
      await until(t, () => count('goOnNoMore') > 0);
      expect(there('camera-replacing'), isFalse);
      await stop(t);
      await done(t);
    });

    testWidgets('is not asked for if it is off, or nothing may go', (t) async {
      vault.may = true;
      await show(t);
      await record(t);
      expect(last('startVideo')['goOnWhenFull'], isFalse);
      status = full;
      await t.pump(const Duration(seconds: 1));
      await settle(t);
      expect(vault.replacedFor, isEmpty);
      await stop(t);
      await done(t);
    });

    testWidgets('a favourite is no reason to go on', (t) async {
      await showOn(t, may: false);
      await record(t);
      expect(last('startVideo')['goOnWhenFull'], isFalse);
      await stop(t);
      await done(t);
    });

    testWidgets('a video that began by itself replaces nothing, whatever is pressed', (t) async {
      starting = Completer();
      await showOn(t, choices: const CameraChoices(recordAtOnce: true));
      await until(t, () => count('startVideo') == 1, 'it begins by itself');
      expect(last('startVideo')['goOnWhenFull'], isFalse);
      await t.tap(key('camera-photo'));
      await settle(t);
      starting!.complete();
      await until(t, () => there('camera-timer'), 'it began by itself');
      await until(t, () => vault.photosFor.length == 1, 'the photo pressed while it began');
      status = full;
      await t.pump(const Duration(seconds: 1));
      await settle(t);
      expect(vault.replacedFor, isEmpty);
      // As in a pocket.
      await t.tap(key('camera-photo'));
      await until(t, () => vault.photosFor.length == 2, 'the photo by the button');
      await settle(t);
      await t.tapAt(t.getCenter(key('camera-picture')) - const Offset(60, 0));
      await until(t, () => vault.photosFor.length == 3, 'the photo by the picture');
      await settle(t);
      expect((vault.roomFor.length, vault.photosFor.length), (3, 3));
      expect([...vault.roomFor, ...vault.photosFor], everyElement(isNull));
      await t.pump(const Duration(seconds: 1));
      await settle(t);
      expect(there('camera-timer'), isTrue);
      expect([for (final c in calls) c.method], isNot(contains('goOnWhenFull')));
      expect(vault.replacedFor, isEmpty);
      await stop(t);
      expect(vault.replacedFor, isEmpty);

      // Without such a video a photo may again.
      await t.tap(key('camera-photo'));
      await until(t, () => vault.photosFor.length == 4, 'the photo after it');
      expect(vault.photosFor.last, isNotNull);
      await settle(t);

      // The next one, begun by hand, may; but not for what is left of this one.
      videoIds = const ['v2', 'v3'];
      vault.waits = {'v1', 'v2', 'v3'};
      status = const {'secondsLeft': 40, 'tight': true, 'done': ['v2']};
      await record(t);
      expect(last('startVideo')['goOnWhenFull'], isTrue);
      await t.pump(const Duration(seconds: 1));
      await until(t, () => vault.replacedFor.isNotEmpty);
      await stop(t);
      await settle(t);
      expect(vault.replacedFor.length, greaterThan(1));
      expect({for (final (ids, _) in vault.replacedFor) ...ids}, {'v2', 'v3'});
      await done(t);
    });
  });

  testWidgets('a buzz at the start and two at the end, unless it is switched off', (t) async {
    await show(t);
    buzzes.clear(); // the unlock has its own
    await record(t);
    await settle(t);
    expect(buzzes, [
      [0, 90]
    ]);
    await stop(t);
    expect(buzzes.last, [0, 60, 120, 60]);
    await settings(t);
    await choose(t, 'camera-buzz');
    await choose(t, 'camera-panel-done');
    await record(t);
    await stop(t);
    expect(buzzes, hasLength(2));
    await done(t);
  });

  testWidgets('the place is asked for after the first shot and a quiet moment, never before', (t) async {
    missing = {place};
    await show(t);
    await t.pump(const Duration(seconds: 10));
    expect(asked, isNot(contains(place)));
    await t.tap(key('camera-photo'));
    await until(t, () => service.session!.entries.isNotEmpty);
    await settle(t);
    await t.pump(const Duration(seconds: 3));
    await t.tap(key('camera-photo')); // still at it
    await until(t, () => service.session!.entries.length == 2);
    await t.pump(const Duration(seconds: 3));
    expect(asked, isNot(contains(place)));
    await t.pump(const Duration(seconds: 2));
    await settle(t);
    expect(asked.where((p) => p == place), hasLength(1));
    expect(count('locate'), 1);
    await done(t);
  });

  testWidgets('nor during a video', (t) async {
    missing = {place};
    await show(t);
    await record(t);
    await t.tap(key('camera-photo'));
    await until(t, () => service.session!.entries.isNotEmpty);
    await settle(t); // so that the screen knows that it is in
    for (var i = 0; i < 8; i++) {
      await t.pump(const Duration(seconds: 1));
    }
    await settle(t);
    expect(asked, isNot(contains(place)));
    await done(t);
  });

  testWidgets('what waits for room is said, with the ways to make some; the largest file first', (t) async {
    await unlocked(t);
    await t.runAsync(() async {
      for (final (name, size) in [('small.jpg', 90000), ('large.jpg', 300000), ('middle.jpg', 200000)]) {
        final f = File('${tmp.path}/$name')..writeAsBytesSync(Uint8List(size));
        await vault.importFile(sourceFile: f, title: name, category: ItemKind.image, mimeType: 'image/jpeg');
      }
    });
    vault.waitingForRoom.value = const WaitingForRoom(2, 3400 * _mb);
    await app(t);
    await open(t);
    expect(t.widget<Text>(key('camera-waiting')).data, startsWith('2 recordings wait for room'));
    await t.tap(key('camera-make-room'));
    await settle(t);
    expect(there('make-room'), isTrue);
    expect(there('make-room-pieces'), isTrue);
    await t.tap(key('make-room-delete'));
    await settle(t);
    double top(String name) => t.getTopLeft(find.text(name)).dy;
    expect(top('large.jpg'), lessThan(top('middle.jpg')));
    expect(top('middle.jpg'), lessThan(top('small.jpg')));
    await t.tap(find.text('large.jpg'));
    await settle(t);
    expect(service.session!.entries, hasLength(3), reason: 'it asks first');
    final hold = await t.startGesture(t.getCenter(find.byType(UiHoldButton)));
    await t.pump(const Duration(milliseconds: 150)); // on a sheet that can be dragged, a press counts after 100 ms
    await t.pump(const Duration(milliseconds: 1300));
    await hold.up();
    await until(t, () => service.session!.entries.length == 2);
    await settle(t);
    expect(find.text('large.jpg'), findsNothing);
    await done(t);
  });

  testWidgets('not offered while a video runs', (t) async {
    await show(t);
    vault.waitingForRoom.value = const WaitingForRoom(1, 10 * _mb);
    await t.pump();
    expect(there('camera-make-room'), isTrue);
    await record(t);
    expect(there('camera-make-room') || there('camera-waiting'), isFalse);
    await done(t);
  });

  // The last one here: the typeface it loads stays for what comes after it.
  testWidgets('on a narrow phone with large letters the size of a photo during a video is there in full', (t) async {
    // The numbers beside it in their own typeface: the test's letters are so
    // wide that those alone would not fit. They leave so little room that the
    // words are broken too: only that nothing is missing is looked at here.
    await t.runAsync(() async {
      final file = await File('assets/fonts/FiraCode-Variable.ttf').readAsBytes();
      await (FontLoader('FiraCode')..addFont(Future.value(ByteData.sublistView(file)))).load();
    });
    t.view.physicalSize = const Size(320, 640);
    t.view.devicePixelRatio = 1;
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    const levels = ['best', 'high', 'standard'];
    await t.pumpWidget(MaterialApp(
      theme: Ui.theme(),
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: CameraPanel(
            camera: CameraInfo.fromMap({'textureId': 1, 'width': 640, 'height': 480, 'handlesRotation': true, 'front': false, ...offers}),
            quality: const CameraQuality(),
            choices: const CameraChoices(),
            overwriting: false,
            left: {for (final id in levels) id: const TimeLeft(Duration(minutes: 30))},
            photos: {for (final id in levels) id: (width: 4000, height: 3000)},
            flash: 'off',
            brightness: 0,
            onQuality: (_) {},
            onChoices: (_) {},
            onOverwriting: (_) {},
            onSwitch: () {},
            onFlash: (_) {},
            onBrightness: (_) {},
            onDone: () {},
          ),
        ),
      ),
    ));
    expect(t.takeException(), isNull);
    for (final id in levels) {
      final line = key('camera-video-$id-photo');
      await t.ensureVisible(line);
      await t.pump();
      expect(t.takeException(), isNull, reason: id);
      final p = t.renderObject<RenderParagraph>(find.descendant(of: line, matching: find.byType(RichText)));
      final all = p.text.toPlainText();
      expect(all, 'If you take a photo while filming: 12\u00a0MP');
      expect(p.didExceedMaxLines, isFalse, reason: '$id: cut off');
      final letters = p.getBoxesForSelection(TextSelection(baseOffset: 0, extentOffset: all.length)).map((b) => b.toRect());
      expect({for (final r in letters) r.top}.length, greaterThan(1), reason: '$id: lines');
      final at = letters.reduce((a, b) => a.expandToInclude(b)).shift(p.localToGlobal(Offset.zero));
      final tile = t.getRect(key('camera-video-$id'));
      expect(tile.expandToInclude(at), tile, reason: '$id: all of it inside its tile');
    }
  });
}
