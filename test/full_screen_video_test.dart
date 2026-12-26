// A vault video that fills the screen hides the phone's own bars. They must
// come back as they were when the app started, however it ends: what comes
// next may be the cover.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/viewers/media_player_view.dart';
import 'package:gesture_unlock/viewers/vault_media_server.dart';
import 'package:provider/provider.dart';
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'support/away.dart';
import 'support/pins.dart';

/// A player that shows nothing: a minute of 16 to 9.
class Player extends VideoPlayerPlatform {
  @override
  Future<void> init() async {}
  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async => 1;
  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => Stream.value(VideoEvent(
        eventType: VideoEventType.initialized,
        duration: const Duration(minutes: 1),
        size: const Size(1280, 720),
      ));
  @override
  Widget buildViewWithOptions(VideoViewOptions options) => const SizedBox.expand();
  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;
  @override
  Future<void> dispose(int playerId) async {}
  @override
  Future<void> play(int playerId) async {}
  @override
  Future<void> pause(int playerId) async {}
  @override
  Future<void> setLooping(int playerId, bool looping) async {}
  @override
  Future<void> setVolume(int playerId, double volume) async {}
  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}
  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}
}

class Server extends Fake implements VaultMediaServer {
  @override
  Uri get uri => Uri.parse('http://127.0.0.1/media.mp4');
  @override
  Future<void> close() async {}
}

class Vault extends VaultProvider {
  Vault({required super.vaultService});
  @override
  Future<VaultMediaServer?> openMediaStream(
    VaultItem item, {
    void Function(Object error)? onReadError,
    void Function(int bytes)? onServed,
  }) async =>
      Server();
}

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  late Directory tmp;
  late VaultService service;
  late UnlockProvider unlock;

  /// What was asked of the phone's bars, and which way round it may be held.
  late List<Object?> bars, turns;

  /// Holds back the answer to a request for the bars.
  Completer<void>? answer;
  const hidden = 'SystemUiMode.immersiveSticky';
  const back = ['SystemUiOverlay.top', 'SystemUiOverlay.bottom'];
  const landscape = ['DeviceOrientation.landscapeLeft', 'DeviceOrientation.landscapeRight'];
  final day = DateTime(2026, 12, 26);
  final item = VaultItem(
    id: 'v', title: 'Video.mp4', category: ItemKind.video, mimeType: 'video/mp4', //
    fileSizeBytes: 1000, createdAt: day, updatedAt: day,
  );

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    VideoPlayerPlatform.instance = Player();
    tmp = await Directory.systemTemp.createTemp('full_screen');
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
    bars = [];
    turns = [];
    answer = null;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method.startsWith('SystemChrome.setEnabledSystemUI')) {
        bars.add(call.arguments);
        await answer?.future;
      }
      if (call.method == 'SystemChrome.setPreferredOrientations') turns.add(call.arguments);
      return null;
    });
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    unlock.dispose();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {} // Windows may still hold the vault file for a moment
  });

  Finder key(String k) => find.byKey(Key(k));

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
        ChangeNotifierProvider<VaultProvider>(create: (_) => Vault(vaultService: service)),
      ],
      child: RootedApp(vault: service, home: const CoverHome()),
    ));
    unawaited(pushVaultScreen(Scaffold(body: MediaPlayerView(item: item, isVideo: true))));
    for (var i = 0; i < 20 && key('media-fullscreen').evaluate().isEmpty; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
    await t.pump(const Duration(milliseconds: 500));
  }

  /// Several answers of the phone, one after the other.
  Future<void> soon(WidgetTester t) async {
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 10));
    }
  }

  Future<void> fill(WidgetTester t) async {
    await t.tap(key('media-fullscreen'));
    await soon(t);
    expect(key('media-fullscreen-view'), findsOneWidget);
    expect(bars, [hidden]);
    expect(turns, [landscape]);
  }

  /// The player's own timers end with it.
  Future<void> done(WidgetTester t) async {
    if (service.isUnlocked) await lockOnScreen(t, unlock);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 5));
  }

  Future<void> asAtStart(WidgetTester t) async {
    await soon(t);
    expect(bars, [hidden, back], reason: '"edge to edge" would leave them hidden on Android 9');
    expect(turns, [landscape, isEmpty]);
  }

  testWidgets('the button brings them back', (t) async {
    await show(t);
    await fill(t);
    await t.tap(key('media-fullscreen-exit'));
    await asAtStart(t);
    expect(key('media-fullscreen-view'), findsNothing);
    await done(t);
  });

  testWidgets('and so does a lock, on screen', (t) async {
    await show(t);
    await fill(t);
    await lockOnScreen(t, unlock);
    expectOnlyTheCover();
    await asAtStart(t);
    await done(t);
  });

  testWidgets('and one in the background, before the app is back', (t) async {
    await show(t);
    await fill(t);
    addTearDown(() => t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    await lockInBackground(t, unlock);
    await asAtStart(t);
    returnToApp(t);
    await t.pump();
    expectOnlyTheCover();
    expect(bars, hasLength(2));
    await done(t);
  });

  testWidgets('and a lock that comes before the video has filled the screen', (t) async {
    await show(t);
    answer = Completer();
    await t.tap(key('media-fullscreen'));
    await soon(t);
    expect(bars, [hidden]);
    await lockOnScreen(t, unlock);
    answer!.complete();
    answer = null;
    await asAtStart(t);
    expect(key('media-fullscreen-view'), findsNothing);
    expectOnlyTheCover();
    await done(t);
  });
}
