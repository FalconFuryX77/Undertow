// While a restore from the backup runs, nothing locks the vault: that would
// cut it off. What would lock it (the app left, nobody touching it) puts the
// cover over it instead, and only the PIN takes that away again. A panic
// lock ends the restore, wherever it comes. Here with the app's real root
// (main.dart), its real cover and its real lock screen.
@Timeout(Duration(minutes: 1))
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/cover/cover_settings.dart';
import 'package:gesture_unlock/cover/cover_settings_screen.dart';
import 'package:gesture_unlock/cover/gallery_home_screen.dart';
import 'package:gesture_unlock/main.dart' show SecretVaultApp;
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/models/vault_state.dart';
import 'package:gesture_unlock/navigation/vault_routes.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/screens/backup_history_screen.dart';
import 'package:gesture_unlock/screens/backup_screen.dart';
import 'package:gesture_unlock/screens/lock_screen.dart';
import 'package:gesture_unlock/screens/settings_screen.dart';
import 'package:gesture_unlock/screens/vault_home_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/keep_running.dart';
import 'package:gesture_unlock/services/security_channel_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/theme/pin_pad.dart';
import 'package:gesture_unlock/theme/ui.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/eraser.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:sensors_plus/sensors_plus.dart';

import 'support/away.dart';
import 'support/pins.dart';
import 'support/real_server.dart';

const realPin = '48291357', decoyPin = '11122233', duressPin = '99900011';

/// Checks a PIN only once [hold] is completed.
class _HeldBinding extends FixedDeviceBinding {
  Completer<void>? hold;
  int waiting = 0;
  @override
  Future<Uint8List> chain(Uint8List input, int rounds) async {
    final h = hold;
    if (h != null) {
      waiting++;
      await h.future;
    }
    return super.chain(input, rounds);
  }
}

/// Android, asked to keep the app running.
class _Android extends KeepRunning {
  /// What it answers. Until then the app has only asked.
  final answer = Completer<bool>();
  bool running = false;
  void Function()? takeBack;

  /// Run when the app no longer needs it.
  void Function()? onStop;

  @override
  Future<bool> start(void Function() onEnded) {
    running = true;
    takeBack = onEnded;
    return answer.future;
  }

  @override
  Future<void> stop() async {
    if (running) onStop?.call();
    running = false;
  }
}

void main() {
  late Directory tmp;
  late _HeldBinding keystore;
  late VaultService vault;
  late UnlockProvider unlock;
  late StreamController<AccelerometerEvent> motion;
  late int processEnds;
  late _Android android;

  /// Wrong PINs counted by the time the process ended.
  int? countedAtEnd;
  final closed = <String>[];
  final defaultErase = PhoneEraser.erase;
  RealServer? server;

  setUpAll(() async {
    HttpOverrides.global = null;
    server = await RealServer.start();
  });
  tearDownAll(() async => server?.stop());

  setUp(() async {
    HttpOverrides.global = null;
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('cover_over_restore');
    vault = VaultService(
      crypto: VaultCrypto(binding: keystore = _HeldBinding(), pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
    )..onWrongPin = (_) async {};
    motion = StreamController.broadcast();
    processEnds = SecurityChannelService.pinsAsked = 0;
    unlock = UnlockProvider(
      vaultService: vault,
      authService: AuthService(),
      shakeDetector: ShakeDetector(accelStream: motion.stream),
      keepRunning: android = _Android(),
      afterLock: () async {
        processEnds++;
        countedAtEnd = unlock.failedAttempts;
      },
    );
  });

  tearDown(() async {
    PhoneEraser.erase = defaultErase;
    try {
      await tmp.delete(recursive: true);
    } catch (_) {} // Windows may still hold the vault file for a moment
  });

  /// The process ends (here: is told to) for the [n]th time, and no more.
  Future<void> processHasEnded(int n) async {
    for (var i = 0; i < 200 && processEnds < n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(processEnds, n);
  }

  void shake() => motion.add(AccelerometerEvent(60, 0, 0));

  // ─── The rules, without screens ────────────────────────────

  group('rules:', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    late Completer<void> hold;
    late Future<void> restore;

    /// An open vault with a decoy and a duress PIN, and a restore into it.
    setUp(() async {
      final s = await vault.create(pin: pb(realPin), initialChunks: 48);
      await s.createDecoy(pin: pb(decoyPin));
      await s.setDuressPin(pb(duressPin));
      await unlock.onSetupComplete();
      hold = Completer<void>();
      restore = unlock.whileRestoring(() => hold.future);
    });
    tearDown(() async {
      if (!hold.isCompleted) hold.complete();
      await restore;
      await vault.lock();
      unlock.dispose();
    });

    void expectCovered() {
      expect(vault.isUnlocked, isTrue, reason: 'the restore goes on');
      expect(unlock.isCovered, isTrue);
      expect(unlock.coverUp, isTrue);
      expect(unlock.state, isNot(AccessState.open));
      expect(processEnds, 0);
    }

    test('left, and back: the cover, until the PIN', () async {
      unlock.onAppPaused();
      expectCovered();
      unlock.onAppResumed();
      expectCovered();
      expect(await unlock.verifyPin(pb(realPin)), isTrue);
      expect(unlock.state, AccessState.open);
      expect(unlock.isCovered, isFalse);
      expect(unlock.coverUp, isFalse);
      hold.complete();
      await restore;
      expect(vault.isUnlocked, isTrue, reason: 'the app is there, and the PIN was given');
    });

    test('a wrong PIN counts, up to the lockout, which the right one does not end', () async {
      unlock.onAppPaused();
      unlock.onAppResumed();
      for (var i = 1; i <= UnlockProvider.maxFailedAttempts; i++) {
        final checked = unlock.verifyPin(pb('00000000'));
        for (var j = 0; j < 200 && unlock.failedAttempts < i; j++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(unlock.failedAttempts, i);
        expect(await checked, isFalse);
        expectCovered();
      }
      expect(unlock.state, AccessState.lockout);
      expect(await unlock.verifyPin(pb(realPin)), isFalse);
      expectCovered();
    });

    test('it ends with the app away: the vault locks and the process ends', () async {
      unlock.onAppPaused();
      hold.complete();
      await restore;
      expect(vault.isUnlocked, isFalse);
      await processHasEnded(1);
    });

    test('it ends under the cover, on screen: the vault locks at once, the process ends once the app is left', () async {
      unlock.onAppPaused();
      unlock.onAppResumed();
      hold.complete();
      await restore;
      expect(vault.isUnlocked, isFalse);
      expect(unlock.isCovered, isFalse);
      expect(unlock.coverUp, isTrue, reason: 'nobody sees the cover change');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(processEnds, 0);
      unlock.onAppPaused();
      await processHasEnded(1);
    });

    test('it ends under the cover, on screen: the PIN opens the vault as ever', () async {
      unlock.onAppPaused();
      unlock.onAppResumed();
      hold.complete();
      await restore;
      expect(await unlock.verifyPin(pb(realPin)), isTrue);
      expect(vault.isUnlocked, isTrue);
      expect(unlock.coverUp, isFalse);
      unlock.onAppPaused();
      await processHasEnded(1); // once: for the vault that was open now
    });

    test('it ends while the PIN is checked: the PIN opens the locked vault', () async {
      unlock.onAppPaused();
      unlock.onAppResumed();
      keystore.hold = Completer<void>();
      final checked = unlock.verifyPin(pb(realPin));
      while (keystore.waiting == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      hold.complete();
      await restore;
      expect(vault.isUnlocked, isFalse);
      keystore.hold!.complete();
      expect(await checked, isTrue);
      expect(vault.isUnlocked, isTrue);
      expect(unlock.state, AccessState.open);
    });

    /// The app is left while [pin] is being checked.
    Future<bool> leftWhileChecked(String pin) async {
      keystore.hold = Completer<void>();
      final checked = unlock.verifyPin(pb(pin));
      while (keystore.waiting == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      unlock.onAppPaused();
      keystore.hold!.complete();
      return checked;
    }

    test('left while the PIN is checked: the cover stays', () async {
      unlock.onAppPaused();
      unlock.onAppResumed();
      expect(await leftWhileChecked(realPin), isFalse);
      expectCovered();
      expect(unlock.state, AccessState.locked);
    });

    test('a wrong PIN counts even if the app is left, and the restore over, before it is found wrong', () async {
      unlock.onAppPaused();
      unlock.onAppResumed();
      hold.complete();
      await restore;
      expect(processEnds, 0);
      expect(await leftWhileChecked('00000000'), isFalse);
      await processHasEnded(1);
      expect(countedAtEnd, 1);
    });

    test('nobody touches it: the cover, and the restore goes on', () async {
      await AuthService().setInactivityTimeout(1);
      await unlock.reloadSettings();
      unlock.onUserActivity();
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      expectCovered();
    });

    test('other long work holds the inactivity lock off, as before', () async {
      hold.complete();
      await restore;
      hold = Completer<void>();
      restore = vault.whileBusy(() => hold.future);
      await AuthService().setInactivityTimeout(1);
      await unlock.reloadSettings();
      unlock.onUserActivity();
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      expect(unlock.state, AccessState.open);
    });

    for (final away in [true, false]) {
      test('a hard shake under the cover, the app ${away ? 'away' : 'on screen'}: the vault locks, the process ends', () async {
        unlock.onAppPaused();
        if (!away) unlock.onAppResumed();
        shake();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(vault.isUnlocked, isFalse);
        expect(unlock.isCovered, isFalse);
        await processHasEnded(1);
      });
    }

    test('a hard shake while the PIN is checked: nothing opens', () async {
      unlock.onAppPaused();
      unlock.onAppResumed();
      keystore.hold = Completer<void>();
      final checked = unlock.verifyPin(pb(realPin));
      while (keystore.waiting == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      shake();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      keystore.hold!.complete();
      expect(await checked, isFalse);
      expect(vault.isUnlocked, isFalse);
      expect(unlock.state, AccessState.locked);
    });

    test('the decoy PIN: the vault closes and the process ends; nothing opens in this one', () async {
      unlock.onAppPaused();
      unlock.onAppResumed();
      var unlocks = 0;
      final sub = unlock.onVaultUnlocked.listen((_) => unlocks++);
      expect(await unlock.verifyPin(pb(decoyPin)), isFalse);
      expect(vault.isUnlocked, isFalse);
      expect(processEnds, 1);
      expect(SecurityChannelService.pinsAsked, 1, reason: 'the next one asks for it again');
      expect(unlocks, 0);
      expect(unlock.state, AccessState.locked);
      expect(unlock.failedAttempts, 0, reason: 'it is no wrong PIN');
      await sub.cancel();
      // The next process.
      expect(await vault.unlockWithPin(pb(decoyPin)), isNotNull);
    });

    for (final when in ['before', 'while']) {
      test('the decoy PIN, the restore over ${when == 'before' ? 'before it is typed' : 'while it is checked'}: '
          'not in the process that held the other vault either', () async {
        unlock.onAppPaused();
        unlock.onAppResumed();
        Future<bool>? checked;
        if (when == 'while') {
          keystore.hold = Completer<void>();
          checked = unlock.verifyPin(pb(decoyPin));
          while (keystore.waiting == 0) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
        }
        hold.complete();
        await restore;
        expect(vault.isUnlocked, isFalse);
        expect(processEnds, 0);
        keystore.hold?.complete();
        expect(await (checked ?? unlock.verifyPin(pb(decoyPin))), isFalse);
        expect(vault.isUnlocked, isFalse);
        expect(processEnds, 1);
        expect(SecurityChannelService.pinsAsked, 1);
      });
    }

    test('only a PIN of another vault leads back to the PIN screen: a shake while it is checked does not', () async {
      unlock.onAppPaused();
      unlock.onAppResumed();
      keystore.hold = Completer<void>();
      final checked = unlock.verifyPin(pb(decoyPin));
      while (keystore.waiting == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      shake();
      await processHasEnded(1);
      keystore.hold!.complete();
      expect(await checked, isFalse);
      expect(vault.isUnlocked, isFalse);
      await processHasEnded(1);
      expect(SecurityChannelService.pinsAsked, 0);
    });

    test('the duress PIN: the vault closes, everything is erased', () async {
      bool? openAtErase;
      PhoneEraser.erase = () async => openAtErase = vault.isUnlocked;
      unlock.onAppPaused();
      unlock.onAppResumed();
      expect(await unlock.verifyPin(pb(duressPin)), isFalse);
      expect(openAtErase, isFalse);
      expect(unlock.isErased, isTrue);
      expect(unlock.isCovered, isFalse);
      await processHasEnded(1);
    });

    test('a vault that is not to lock when the app is left is not covered then either', () async {
      await AuthService().setAutoLockOnSwitch(false);
      await unlock.reloadSettings();
      unlock.onAppPaused();
      expect(unlock.isCovered, isFalse);
      expect(vault.isUnlocked, isTrue);
    });

    // ─── Kept running by Android, or not ───────────────────────
    //
    // An app that was left is frozen after about a minute, and then no lock
    // and no shake can reach the keys in its memory. So it is either kept
    // running, or the vault is locked before that.

    Future<void> androidSays(bool yes) async {
      android.answer.complete(yes);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    void expectLocked() {
      expect(vault.isUnlocked, isFalse);
      expect(unlock.isCovered, isFalse);
    }

    test('the app is kept running while a restore runs, and no longer', () async {
      expect(android.running, isTrue);
      await androidSays(true);
      unlock.onAppPaused();
      expectCovered();
      unlock.onAppResumed();
      expect(await unlock.verifyPin(pb(realPin)), isTrue);
      expect(android.running, isTrue);
      hold.complete();
      await restore;
      expect(vault.isUnlocked, isTrue);
      expect(android.running, isFalse);
    });

    for (final how in ['its end', 'a hard shake']) {
      test('$how, with the app away: it is kept running until the vault has closed and the process ends', () async {
        await androidSays(true);
        int? ends;
        android.onStop = () => ends = processEnds;
        unlock.onAppPaused();
        if (how == 'its end') {
          hold.complete();
        } else {
          shake();
        }
        await processHasEnded(1);
        expectLocked();
        expect(ends, 1, reason: 'the screen may be off: let go of before, the phone could sleep over an open vault');
      });
    }

    test('it ends under the cover, on screen: no longer kept running, though the process stays', () async {
      unlock.onAppPaused();
      unlock.onAppResumed();
      hold.complete();
      await restore;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(processEnds, 0);
      expect(android.running, isFalse);
    });

    test('Android refuses: leaving the app locks the vault, as without a restore', () async {
      await androidSays(false);
      expect(vault.isUnlocked, isTrue, reason: 'on screen it goes on');
      unlock.onAppPaused();
      expectLocked();
      await processHasEnded(1);
    });

    test('Android refuses, the app left before it says so: the vault locks then', () async {
      unlock.onAppPaused();
      expectCovered();
      await androidSays(false);
      expectLocked();
      await processHasEnded(1);
    });

    test('Android refuses: the cover that came because nobody touched the app locks once it is left', () async {
      // Even in a vault that is not to lock when the app is left.
      await AuthService().setAutoLockOnSwitch(false);
      await AuthService().setInactivityTimeout(1);
      await unlock.reloadSettings();
      await androidSays(false);
      unlock.onUserActivity();
      await Future<void>.delayed(const Duration(milliseconds: 1300));
      expectCovered();
      unlock.onAppPaused();
      expectLocked();
      await processHasEnded(1);
    });

    test('Android no longer keeps it running, the app away: the vault locks at once', () async {
      await androidSays(true);
      unlock.onAppPaused();
      expectCovered();
      android.takeBack!();
      expectLocked();
      await processHasEnded(1);
      expect(android.running, isFalse, reason: 'which says that the vault is seen to');
    });

    test('Android no longer keeps it running, the app on screen: the restore goes on until it is left', () async {
      await androidSays(true);
      android.takeBack!();
      expect(android.running, isFalse, reason: 'or the process would be ended');
      expect(vault.isUnlocked, isTrue);
      unlock.onAppPaused();
      expectLocked();
      await processHasEnded(1);
    });
  });

  // ─── On the app's own screens ──────────────────────────────

  Future<void> settle(WidgetTester t, [int rounds = 20]) async {
    for (var i = 0; i < rounds; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> until(WidgetTester t, bool Function() done, String what) async {
    final watch = Stopwatch()..start();
    while (!done() && watch.elapsed < const Duration(seconds: 15)) {
      await settle(t, 1);
    }
    expect(done(), isTrue, reason: what);
  }

  bool pieces(HttpRequest r) => r.method == 'GET' && r.uri.path.startsWith('/v1/pieces/');

  /// The app with an open vault whose two files are only in its backup by
  /// now, and [screen] of it over its home. The server hands out no file
  /// until [hold] is completed.
  Future<HeldServerFront> show(WidgetTester t, Widget screen, Completer<void> hold) async {
    t.view.physicalSize = const Size(1080, 9000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (c) async {
      if (c.method == 'SystemNavigator.pop') closed.add(c.method);
      return null;
    });
    closed.clear();
    vaultRoutes.stack.clear();
    coverRoutes.stack.clear();
    late HeldServerFront front;
    await t.runAsync(() async {
      await CoverSettings.instance.load(); // as main() does before the app is drawn
      front = await HeldServerFront.start(server!.url);
      final s = await vault.create(pin: pb(realPin), initialChunks: 24);
      await unlock.onSetupComplete();
      for (final id in ['a', 'b']) {
        await s.importBytes(Uint8List(200000)..fillRange(0, 200000, id.codeUnitAt(0)), VaultItem(
          id: id,
          title: '$id.pdf',
          category: ItemKind.document,
          mimeType: 'application/pdf',
          fileSizeBytes: 200000,
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
        ));
      }
      final sync = VaultSync(outbox: MemoryOutbox());
      await sync.connect(s, server: front.url.toString(), recoverySecret: VaultSync.newRecoverySecret());
      await sync.backupAll(s);
      await s.delete('a');
      await s.delete('b');
      await vault.lock();
      for (var i = 0; i < 50 && !unlock.stateKnown; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await t.pumpWidget(SecretVaultApp(isSetupComplete: true, vaultService: vault, unlock: unlock));
    await settle(t, 5);
    unawaited(unlock.verifyPin(pb(realPin)));
    await until(t, () => find.byType(VaultHomeScreen).evaluate().isNotEmpty, 'the vault opens');
    front
      ..holds = pieces
      ..hold = hold;
    unawaited(pushVaultScreen(screen));
    await settle(t, 10);
    return front;
  }

  /// "Restore files from the backup", up to a file being asked for that
  /// does not come: the first, or the one after [first].
  Future<HeldServerFront> restoring(WidgetTester t, Completer<void> hold, {int first = 0}) async {
    final front = await show(t, const BackupScreen(), hold);
    front.holds = (r) => pieces(r) && (vault.session?.entries.length ?? 0) >= first;
    await t.tap(find.byKey(const Key('restore-missing')));
    await settle(t, 20);
    await t.tap(find.byKey(const Key('restore-latest')));
    await until(t, () => front.waiting > 0, 'the file is asked for');
    return front;
  }

  Future<void> over(WidgetTester t, HeldServerFront front, Completer<void> hold) async {
    if (!hold.isCompleted) hold.complete();
    var gone = false;
    unawaited(vault.lock().then((_) => gone = true));
    await until(t, () => gone, 'the vault closes');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 1));
    await t.runAsync(front.stop);
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null);
  }

  /// The cover is all there is to see, touch or hear.
  void expectTheCover({bool restoring = true}) {
    expect(find.byType(GalleryHomeScreen).hitTestable(), findsOneWidget);
    expect(find.byType(BackupScreen), findsNothing);
    expect(find.byType(VaultHomeScreen), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    expect(find.byType(Dialog), findsNothing);
    if (restoring) {
      expect(vault.isUnlocked, isTrue, reason: 'the restore goes on');
      expect(find.byType(BackupScreen, skipOffstage: false), findsOneWidget);
    }
  }

  /// In by the cover's own way: three taps on its title.
  Future<void> toTheLockScreen(WidgetTester t) async {
    for (var i = 0; i < 3; i++) {
      await t.tap(find.byKey(const Key('cover-title')).hitTestable());
      await t.pump(const Duration(milliseconds: 50));
    }
    await settle(t, 20);
    expect(find.byType(LockScreen), findsOneWidget);
  }

  Future<void> enter(WidgetTester t, String pin) async {
    await typePin(t, pin);
    await t.tap(find.text('Unlock').hitTestable().last);
    await t.pump();
  }

  /// A wrong PIN typed on the lock screen, the [n]th refused in all.
  Future<void> enterWrong(WidgetTester t, int n) async {
    await enter(t, '00000000');
    await until(t, () => unlock.failedAttempts == n && unlock.state != AccessState.authenticating, 'refused: $n');
    await t.pump(const Duration(seconds: 3));
  }

  testWidgets('left and back: the cover; wrong PIN, right PIN, and the restore is still there', (t) async {
    if (server == null) return markTestSkipped('python sync server not available');
    final hold = Completer<void>();
    final front = await restoring(t, hold);
    expect(SecurityChannelService.isSecure, isTrue);
    leaveApp(t);
    expect(unlock.isCovered, isTrue, reason: 'at once, not at the next frame');
    await settle(t, 5);
    returnToApp(t);
    await t.pump();
    expectTheCover();
    await t.pump(const Duration(seconds: 1));
    expect(SecurityChannelService.isSecure, isFalse, reason: 'a gallery can be photographed');
    await toTheLockScreen(t);
    await enter(t, '00000000');
    await until(t, () => find.text('Not recognised.').evaluate().isNotEmpty, 'refused');
    expect(find.byType(BackupScreen), findsNothing);
    expect(unlock.failedAttempts, 1);
    await t.pump(const Duration(seconds: 3));
    await enter(t, realPin);
    await until(t, () => find.byType(BackupScreen).hitTestable().evaluate().isNotEmpty, 'the PIN takes the cover away');
    expect(SecurityChannelService.isSecure, isTrue);
    expect(find.byType(LockScreen, skipOffstage: false), findsNothing);
    expect(find.byType(GalleryHomeScreen), findsNothing);
    expect(vault.isBusy, isTrue, reason: 'still restoring');
    hold.complete();
    await until(t, () => !vault.isBusy, 'it ends');
    await settle(t, 10);
    expect(find.textContaining('Restored'), findsOneWidget);
    expect(vault.session!.entries, hasLength(2));
    await over(t, front, hold);
  });

  testWidgets('it ends under the cover, on screen: nothing moves there; the PIN opens the vault', (t) async {
    if (server == null) return markTestSkipped('python sync server not available');
    final hold = Completer<void>();
    final front = await restoring(t, hold);
    leaveApp(t);
    returnToApp(t);
    await settle(t, 5);
    // Whoever has the phone is in the cover's settings by now.
    await t.tap(find.byKey(const Key('cover-menu')).hitTestable());
    await settle(t, 20);
    await t.tap(find.byKey(const Key('cover-settings')));
    await settle(t, 20);
    hold.complete();
    await until(t, () => !vault.isUnlocked, 'it ends, and the vault locks');
    await settle(t, 20);
    expect(processEnds, 0);
    expect(find.byType(CoverSettingsScreen).hitTestable(), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    await t.binding.handlePopRoute();
    await settle(t, 20);
    expectTheCover(restoring: false);
    await toTheLockScreen(t);
    await enter(t, realPin);
    await until(t, () => find.byType(VaultHomeScreen).hitTestable().evaluate().isNotEmpty, 'the vault opens');
    expect(find.byType(VaultHomeScreen, skipOffstage: false), findsOneWidget);
    expect(vault.session!.entries, hasLength(2));
    await over(t, front, hold);
  });

  testWidgets('what opens or is said under the cover is not seen on it', (t) async {
    if (server == null) return markTestSkipped('python sync server not available');
    final hold = Completer<void>();
    final front = await restoring(t, hold);
    leaveApp(t);
    returnToApp(t);
    await settle(t, 5);
    final below = t.element(find.byType(BackupScreen, skipOffstage: false));
    sayInVault(below, const SnackBar(content: Text('said')));
    unawaited(showVaultDialog<void>(context: below, builder: (_) => const AlertDialog(content: Text('asked'))));
    await settle(t, 20);
    expectTheCover();
    expect(find.text('said'), findsNothing);
    expect(find.text('asked'), findsNothing);
    expect(find.text('asked', skipOffstage: false), findsOneWidget, reason: 'it waits there for the PIN');
    popVaultRoute(t.element(find.text('asked', skipOffstage: false)));
    await settle(t, 20);
    expectTheCover();
    await over(t, front, hold);
  });

  testWidgets('back, on the cover: through its own screens, then out of the app, never closing it', (t) async {
    if (server == null) return markTestSkipped('python sync server not available');
    final hold = Completer<void>();
    final front = await restoring(t, hold);
    leaveApp(t);
    returnToApp(t);
    await settle(t, 5);
    await toTheLockScreen(t);
    await t.binding.handlePopRoute();
    await settle(t, 5);
    await t.pump(const Duration(seconds: 1));
    await t.pump();
    expect(find.byType(LockScreen, skipOffstage: false), findsNothing);
    expectTheCover();
    await t.binding.handlePopRoute();
    await settle(t, 5);
    expectTheCover();
    expect(closed, isEmpty, reason: 'the restore would end with the app');
    await over(t, front, hold);
  });

  testWidgets('a lock screen left open under Home is gone on return', (t) async {
    if (server == null) return markTestSkipped('python sync server not available');
    final hold = Completer<void>();
    final front = await restoring(t, hold);
    leaveApp(t);
    returnToApp(t);
    await settle(t, 5);
    await toTheLockScreen(t);
    leaveApp(t);
    returnToApp(t);
    await settle(t, 5);
    expect(find.byType(LockScreen, skipOffstage: false), findsNothing);
    expectTheCover();
    await over(t, front, hold);
  });

  testWidgets('covered a second time: the cover is whole again', (t) async {
    if (server == null) return markTestSkipped('python sync server not available');
    final hold = Completer<void>();
    final front = await restoring(t, hold);
    leaveApp(t);
    returnToApp(t);
    await settle(t, 5);
    await toTheLockScreen(t);
    await enter(t, realPin);
    await until(t, () => find.byType(BackupScreen).hitTestable().evaluate().isNotEmpty, 'the PIN takes the cover away');
    for (var i = 0; i < 2; i++) {
      leaveApp(t);
      returnToApp(t);
      await settle(t, 5);
      expectTheCover();
    }
    await over(t, front, hold);
  });

  testWidgets('nobody touches it while files keep coming: the cover all the same', (t) async {
    if (server == null) return markTestSkipped('python sync server not available');
    final hold = Completer<void>();
    final front = await restoring(t, hold);
    await t.pump(const Duration(seconds: 20));
    expect(unlock.isCovered, isFalse);
    // The first file comes, the second does not: progress is no touch.
    front.holds = (r) => pieces(r) && vault.session!.entries.isNotEmpty;
    front.waiting = 0;
    hold.complete();
    final second = front.hold = Completer<void>();
    await until(t, () => front.waiting > 0, 'the second file is asked for');
    expect(vault.session!.entries, hasLength(1));
    await t.pump(const Duration(seconds: 10));
    await t.pump();
    expect(unlock.isCovered, isTrue);
    expectTheCover();
    await over(t, front, second);
  });

  testWidgets('a hard shake on the cover: it stops within a second whatever the line does; what came back stays', (t) async {
    if (server == null) return markTestSkipped('python sync server not available');
    final hold = Completer<void>();
    final front = await restoring(t, hold, first: 1);
    expect(vault.session!.entries, hasLength(1));
    leaveApp(t);
    returnToApp(t);
    await settle(t, 5);
    final watch = Stopwatch()..start();
    shake();
    await until(t, () => processEnds == 1, 'the process ends');
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
    expect(vault.isUnlocked, isFalse);
    await settle(t, 5);
    expectTheCover(restoring: false);
    // Later: the vault is whole, and the restore goes on from there.
    List<String>? there, then;
    hold.complete();
    unawaited(() async {
      final s = (await vault.unlockWithPin(pb(realPin)))!;
      there = [for (final e in s.entries) e.item.title];
      await VaultSync(outbox: MemoryOutbox()).restoreMissing(s);
      then = [for (final e in s.entries) e.item.title];
    }());
    await until(t, () => then != null, 'the rest comes back');
    expect(there, hasLength(1));
    expect(then, unorderedEquals(['a.pdf', 'b.pdf']));
    await over(t, front, hold);
  });

  testWidgets('wrong PINs on the cover and in the vault count together: the fifth locks it, the restore ends', (t) async {
    if (server == null) return markTestSkipped('python sync server not available');
    final hold = Completer<void>();
    final front = await restoring(t, hold, first: 1);
    leaveApp(t);
    returnToApp(t);
    await settle(t, 5);
    await toTheLockScreen(t);
    await enterWrong(t, 1);
    await enterWrong(t, 2);
    await enter(t, realPin);
    await until(t, () => find.byType(BackupScreen).hitTestable().evaluate().isNotEmpty, 'the PIN takes the cover away');
    expect(unlock.failedAttempts, 2, reason: 'the right PIN does not reset the count');
    // On the backup screen itself nothing can be tapped while it restores.
    unawaited(pushVaultScreen(const SettingsScreen()));
    await settle(t, 20);
    final setting = find.widgetWithText(UiSwitchRow, 'Lock when I leave the app');
    final list = find.descendant(of: find.byType(SettingsScreen), matching: find.byType(Scrollable));
    await t.scrollUntilVisible(setting, 500, scrollable: list);
    Future<void> wrongInside() async {
      await t.tap(setting);
      await settle(t, 20);
      await answerPin(t, '00000000');
    }

    for (final n in [3, 4]) {
      await wrongInside();
      await until(t, () => unlock.failedAttempts == n, 'refused: $n');
      await settle(t, 20);
      expect(find.byType(SettingsScreen).hitTestable(), findsOneWidget);
      expect(unlock.state, AccessState.open);
      expect(unlock.isCovered, isFalse);
      expect(vault.isUnlocked, isTrue);
      expect(vault.isBusy, isTrue, reason: 'still restoring');
      expect(processEnds, 0);
    }
    await wrongInside();
    await until(t, () => unlock.state == AccessState.lockout, 'the lockout begins');
    expect(vault.isUnlocked, isFalse, reason: 'a lock, not a cover');
    expect(unlock.isCovered, isFalse);
    await until(t, () => processEnds > 0, 'the process ends');
    await until(t, () => !vault.isBusy, 'the restore is over');
    await settle(t, 20);
    expect(processEnds, 1);
    expect(android.running, isFalse);
    expect(unlock.state, AccessState.lockout);
    expectTheCover(restoring: false);
    expect(find.byType(SettingsScreen, skipOffstage: false), findsNothing);
    // Later: the vault is whole, and the restore goes on from there.
    List<String>? there, then;
    hold.complete();
    unawaited(() async {
      final s = (await vault.unlockWithPin(pb(realPin)))!;
      there = [for (final e in s.entries) e.item.title];
      await VaultSync(outbox: MemoryOutbox()).restoreMissing(s);
      then = [for (final e in s.entries) e.item.title];
    }());
    await until(t, () => then != null, 'the rest comes back');
    expect(there, hasLength(1));
    expect(then, unorderedEquals(['a.pdf', 'b.pdf']));
    await over(t, front, hold);
  });

  testWidgets('five wrong PINs on the cover: the lockout, and the restore goes on under it to its end', (t) async {
    if (server == null) return markTestSkipped('python sync server not available');
    final hold = Completer<void>();
    final front = await restoring(t, hold, first: 1);
    leaveApp(t);
    returnToApp(t);
    await settle(t, 5);
    await toTheLockScreen(t);
    void expectLockout() {
      expect(unlock.state, AccessState.lockout);
      expect(find.text('Temporarily locked').hitTestable(), findsOneWidget);
      expect(processEnds, 0);
    }

    void expectStillRestoring() {
      expect(vault.isUnlocked, isTrue, reason: 'the restore goes on');
      expect(unlock.isCovered, isTrue);
      expect(vault.isBusy, isTrue);
    }

    for (var n = 1; n <= UnlockProvider.maxFailedAttempts; n++) {
      await enterWrong(t, n);
    }
    expectLockout();
    expectStillRestoring();
    // The keypad and the button are dead now.
    await enter(t, realPin);
    expect(t.widget<PinField>(find.byKey(const Key('lock-pin'))).buffer.isEmpty, isTrue);
    await settle(t, 20);
    expectLockout();
    expectStillRestoring();
    hold.complete();
    await until(t, () => !vault.isUnlocked, 'it ends, and the vault locks');
    await settle(t, 20);
    expect(vault.isBusy, isFalse);
    expectLockout();
    await t.pump(const Duration(seconds: AuthService.baseLockoutSeconds));
    await settle(t, 5);
    expect(unlock.state, AccessState.locked);
    await enter(t, realPin);
    await until(t, () => find.byType(VaultHomeScreen).hitTestable().evaluate().isNotEmpty, 'the vault opens');
    expect([for (final e in vault.session!.entries) e.item.title], unorderedEquals(['a.pdf', 'b.pdf']));
    expect(processEnds, 0);
    await over(t, front, hold);
  });

  testWidgets('one version from the history: no way back until it is there, so nothing else is under the cover', (t) async {
    if (server == null) return markTestSkipped('python sync server not available');
    final hold = Completer<void>();
    final front = await show(t, const BackupHistoryScreen(), Completer<void>()..complete());
    await until(t, () => find.byKey(const Key('history-a')).evaluate().isNotEmpty && !vault.isBusy, 'the history is read');
    front.hold = hold;
    await t.tap(find.byKey(const Key('history-a')));
    await settle(t, 20);
    await t.tap(find.byKey(const Key('restore-version-a-0')));
    await until(t, () => front.waiting > 0, 'the file is asked for');
    await t.binding.handlePopRoute();
    await settle(t, 5);
    await t.pump(const Duration(seconds: 1)); // the time a screen takes to close
    await t.pump();
    expect(find.byType(BackupHistoryScreen), findsOneWidget);
    leaveApp(t);
    returnToApp(t);
    await settle(t, 5);
    expect(find.byType(GalleryHomeScreen).hitTestable(), findsOneWidget);
    expect(find.byType(BackupHistoryScreen), findsNothing);
    hold.complete();
    await until(t, () => !vault.isUnlocked, 'it ends, and the vault locks');
    await over(t, front, hold);
  });
}
