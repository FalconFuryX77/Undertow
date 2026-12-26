// The vault camera's line about the time left, before and during a video,
// a video that ended by itself, and what is said when parts of it wait.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/recorder/vault_recorder.dart';
import 'package:gesture_unlock/screens/camera_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/theme/ui.dart';
import 'package:provider/provider.dart';

import 'support/away.dart';
import 'support/pins.dart';

/// The vault, with as much room as the test says.
class Vault extends VaultProvider {
  Vault({required super.vaultService});
  int free = 0;
  int? phone;
  int moved = 1;
  Set<String> waits = {};

  @override
  Future<({VaultRoom room, int? phoneFree})?> roomNow() async =>
      (room: VaultRoom(free: free, steps: 0, stepBytes: 1, cost: (n) => n), phoneFree: phone);
  @override
  Future<int?> phoneFree() async => phone;
  @override
  Future<int> importRecordings({bool startedHere = false}) async => moved;
  @override
  int waitingOf(Iterable<String> ids) => ids.where(waits.contains).length;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const rate = 1000000;
  late Directory tmp;
  late VaultService service;
  late UnlockProvider unlock;
  late Vault vault;
  late Map<String, Object?> status;
  late Map<String, Object?> result;
  var stops = 0, starts = 0;
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('time_left');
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
    stops = starts = 0;
    status = {'recording': true, 'secondsLeft': 1860, 'bytes': 0, 'rate': rate, 'part': 1};
    result = {'id': 'v1', 'ids': ['v1'], 'durationMs': 5000};
    messenger.setMockMethodCallHandler(const MethodChannel('app.media/camera'), (call) async {
      switch (call.method) {
        case 'open':
          return {
            'textureId': 1, 'width': 640, 'height': 480, 'handlesRotation': true, 'video': (call.arguments as Map)['video'], //
            'videoLevels': {
              'standard': {
                'width': 1920, 'height': 1080, 'fps': 30, 'bitRate': 7904000, 'rate': rate, 'secondsLeft': 1860, //
              },
            },
          };
        case 'startVideo':
          starts++;
          return {'id': 'v1', 'audio': true, 'photo': [1920, 1080]};
        case 'videoStatus':
          return status;
        case 'stopVideo':
          stops++;
          return result;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(const MethodChannel('flutter.baseflow.com/permissions/methods'),
        (call) async => call.method == 'requestPermissions' ? {for (final p in call.arguments as List) p: 1} : 1);
    messenger.setMockMethodCallHandler(const MethodChannel('app.media/rec'),
        (call) async => call.method == 'keyPair' ? {'pub': Uint8List(65), 'priv': Uint8List(67)} : null);
    VaultRecorder.debugAvailable = true;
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
  Future<void> until(WidgetTester t, bool Function() ok) async {
    for (var i = 0; i < 600 && !ok(); i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await t.pump(const Duration(milliseconds: 10));
    }
    expect(ok(), isTrue);
  }

  bool there(String text) => find.text(text).evaluate().isNotEmpty;
  // At the top, always; and below it in full, once it is worth saying.
  final line = find.byKey(const Key('camera-time-left')), more = find.byKey(const Key('camera-room'));
  final video = find.byKey(const Key('camera-video')), stop = find.byKey(const Key('camera-stop'));
  String short(WidgetTester t) => t.widget<Text>(line).data!;
  String? said(WidgetTester t) => more.evaluate().isEmpty ? null : t.widget<Text>(more).data;
  Color? colour(WidgetTester t) {
    final c = t.widget<Text>(line).style!.color;
    if (more.evaluate().isNotEmpty) expect(t.widget<Text>(more).style!.color, c);
    return c;
  }

  Future<void> show(WidgetTester t) async {
    await t.runAsync(() async {
      await service.create(pin: pb('12345678'), initialChunks: 16);
      await service.lock();
      await unlock.verifyPin(pb('12345678'));
    });
    await t.pumpWidget(MultiProvider(
      providers: [
        Provider<VaultService>.value(value: service),
        ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
        ChangeNotifierProvider<VaultProvider>.value(value: vault),
      ],
      child: RootedApp(vault: service, home: const CoverHome()),
    ));
    unawaited(pushVaultScreen(const CameraScreen()));
    await until(t, () => find.byType(Texture).evaluate().isNotEmpty);
    await until(t, () => line.evaluate().isNotEmpty);
    await t.pump(const Duration(seconds: 1));
  }

  Future<void> record(WidgetTester t) async {
    await t.tap(video);
    await until(t, () => find.byKey(const Key('camera-timer')).evaluate().isNotEmpty);
  }

  Future<void> done(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    var closed = false;
    unlock.lockVault();
    unawaited(service.lock().then((_) => closed = true));
    await until(t, () => closed);
    await t.pump(const Duration(seconds: 1));
  }

  testWidgets('before and during a video: what the vault can take, as an estimate', (t) async {
    vault.free = 800 * rate;
    await show(t);
    expect((short(t), said(t)), ('about 13 min left', null));
    expect(colour(t), Ui.ink);

    await record(t);
    status['bytes'] = 20 * rate;
    await t.pump(const Duration(seconds: 1));
    await until(t, () => line.evaluate().isNotEmpty && short(t) == '13 min left');
    expect(said(t), isNull);
    // Early enough to act on it, and once more at the end.
    status['bytes'] = 510 * rate;
    await t.pump(const Duration(seconds: 1));
    await until(t, () => said(t) == 'Storage almost full · about 4 min left');
    expect(short(t), '4 min left');
    expect(colour(t), Ui.signal);
    status['bytes'] = 750 * rate;
    await t.pump(const Duration(seconds: 1));
    await until(t, () => said(t) == 'Storage almost full · about 50 s left');
    expect(colour(t), Ui.alert);
    // Full: it goes on, and says so.
    status['bytes'] = 810 * rate;
    await t.pump(const Duration(seconds: 1));
    await until(t, () => said(t) == 'waits for room · about 31 min left');
    expect(stops, 0);
    await done(t);
  });

  testWidgets("or what the phone's storage lasts for, said in the same words", (t) async {
    vault.free = 1 << 40;
    await show(t);
    expect((short(t), said(t)), ('about 31 min left', null));
    await done(t);
  });

  testWidgets('with the phone too full for a video, it warns before, and begins none', (t) async {
    vault
      ..free = 1 << 40
      ..phone = 300 * 1024 * 1024 + 2 * 400 * rate;
    await show(t);
    expect(said(t), 'Storage almost full · room for about 6 min');
    vault.phone = 300 * 1024 * 1024 + 2 * 9 * rate;
    await t.tap(video);
    await until(t, () => said(t) == "The phone's storage is too full for a video.");
    expect(starts, 0);
    vault.phone = 300 * 1024 * 1024 + 2 * 11 * rate;
    await record(t);
    expect(starts, 1);
    await done(t);
  });

  testWidgets('a full vault is said before the video', (t) async {
    await show(t);
    expect(said(t), 'No room in the vault. What you record is kept, encrypted, and moves in when there is room.');
    await done(t);
  });

  testWidgets('a video the full phone ended is moved in without a press, and says why it ended', (t) async {
    vault.free = 1 << 40;
    await show(t);
    await record(t);
    result['error'] = status['ended'] = 'storage almost full';
    await t.pump(const Duration(seconds: 1));
    await until(t, () => there("The phone's storage is full. The video ended here and is kept."));
    expect(stops, 1);
    expect(find.byKey(const Key('camera-timer')), findsNothing);
    await done(t);
  });

  testWidgets('afterwards: how many of its own parts are in, and how many wait', (t) async {
    vault.free = 1 << 40;
    await show(t);
    Future<void> say(int parts, Set<String> waits, String text, {int moved = 1}) async {
      result['ids'] = [for (var i = 1; i <= parts; i++) 'v$i'];
      vault
        ..waits = waits
        ..moved = moved;
      await record(t);
      await t.pump(const Duration(milliseconds: 600)); // Stop is deaf at first
      await t.tap(stop);
      await until(t, () => there(text));
      await until(t, () => find.byKey(const Key('camera-timer')).evaluate().isEmpty);
      await t.pump(const Duration(milliseconds: 200));
    }

    const until_ = 'encrypted, until it has more room: add storage pieces in Settings, or delete something.';
    await say(1, {}, 'Video saved to the vault.');
    await say(3, {}, 'Video saved to the vault, in 3 parts.');
    await say(3, {'v2', 'v3'}, '1 of 3 parts is in the vault. 2 wait, $until_');
    await say(3, {'v2'}, '2 of 3 parts are in the vault. 1 waits, $until_');
    await say(1, {'v1'}, 'The vault has no room for it. It is kept, encrypted, and moves in when there is room: '
        'add storage pieces in Settings, or delete something.', moved: 0);
    // An older one that waits is not this one's business.
    await say(1, {'older'}, 'Video saved to the vault.');
    await done(t);
  });
}
