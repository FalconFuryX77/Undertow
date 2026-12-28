// A lock while something of the vault is closing. What was closed has left
// the navigator's list, but is still on screen until its animation ends, and
// until then the navigator lets go of nothing under it. After a lock no
// frame may have anything of the vault in it, so a lock ends that too
// (VaultRouteObserver). And setup, which makes place for the cover when it
// has ended, is gone at once (open_vault.dart). Here with the app's real root
// (main.dart), its real cover and its real screens, frame by frame.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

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
import 'package:gesture_unlock/navigation/open_vault.dart';
import 'package:gesture_unlock/navigation/vault_routes.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/screens/lock_screen.dart';
import 'package:gesture_unlock/screens/settings_screen.dart';
import 'package:gesture_unlock/screens/setup_screen.dart';
import 'package:gesture_unlock/screens/vault_home_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/keep_running.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';

import 'support/away.dart';
import 'support/pins.dart';

const pin = '48291357';
const frame = Duration(milliseconds: 16);

/// Android keeps the app running while a restore runs.
class _Keeps extends KeepRunning {
  @override
  Future<bool> start(void Function() onEnded) async => true;
}

/// Makes small vaults, whatever size setup asks for.
class _SmallVaults extends VaultService {
  _SmallVaults({super.crypto, super.storageDir});
  @override
  Future<VaultSession> create({
    required Uint8List pin,
    int initialChunks = 0,
    void Function(double progress)? onProgress,
  }) =>
      super.create(pin: pin, initialChunks: 24, onProgress: onProgress);
}

NavigatorState get nav => rootNavigatorKey.currentState!;
BuildContext home(WidgetTester t) => t.element(find.byType(VaultHomeScreen));

/// Everything there is in the app's tree, drawn or not: each text and icon,
/// and how many screens, sheets, dialogs and menus (each has a barrier).
Set<String> everything() => {
      for (final e in find.byType(RichText, skipOffstage: false).evaluate()) (e.widget as RichText).text.toPlainText(),
      '${find.byType(ModalBarrier, skipOffstage: false).evaluate().length} routes',
    };

/// Something of the vault: how it gets on screen, and what then closes it
/// (or opens something).
typedef Act = Future<void> Function(WidgetTester t);

void main() {
  late Directory tmp;
  late VaultService vault;
  late UnlockProvider unlock;

  /// What the last dialog or date picker answered, once it has.
  late List<Object?> answers;

  /// [everything], with the app at its cover. After setup not known before
  /// it is there.
  Set<String>? cover;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('lock_while_closing');
    vault = _SmallVaults(
      crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
    )..onWrongPin = (_) async {};
    unlock = UnlockProvider(
      vaultService: vault,
      authService: AuthService(),
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
      afterLock: () async {},
      keepRunning: _Keeps(),
    );
    answers = [];
    cover = null;
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {} // Windows may still hold the vault file for a moment
  });

  // ─── The app ───────────────────────────────────────────────

  Future<void> realTime(WidgetTester t, [int ms = 5]) =>
      t.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));

  /// Until [done], with no frame drawn once it is.
  Future<void> until(WidgetTester t, bool Function() done, String what) async {
    final watch = Stopwatch()..start();
    while (!done() && watch.elapsed < const Duration(seconds: 15)) {
      await realTime(t);
      if (!done()) await t.pump(const Duration(milliseconds: 5));
    }
    expect(done(), isTrue, reason: what);
  }

  /// Until every animation has ended.
  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await realTime(t);
      await t.pump(Duration(milliseconds: i < 3 ? 20 : 500));
    }
  }

  /// The app at its cover, with a vault, or at its first start ([setUp]
  /// false): the setup screen.
  Future<void> start(WidgetTester t, {bool lockWhenLeft = true, bool setUp = true}) async {
    t.view.physicalSize = const Size(1080, 9000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    vaultRoutes.stack.clear();
    coverRoutes.stack.clear();
    await t.runAsync(() async {
      await CoverSettings.instance.load(); // as main() does before the app is drawn
      await AuthService().setAutoLockOnSwitch(lockWhenLeft);
      await AuthService().setInactivityTimeout(30);
      if (!setUp) return;
      final s = await vault.create(pin: pb(pin));
      await s.importBytes(
        Uint8List(500),
        VaultItem(
          id: 'i',
          title: 'source-list.pdf',
          category: ItemKind.document,
          mimeType: 'application/pdf',
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
          fileSizeBytes: 0,
        ),
      );
      await vault.lock();
      await unlock.onSetupComplete();
      await unlock.reloadSettings();
    });
    await t.pumpWidget(SecretVaultApp(isSetupComplete: setUp, vaultService: vault, unlock: unlock));
    await settle(t);
    expect(everything(), contains('1 routes'));
    if (setUp) cover = everything();
  }

  bool vaultOpens() => vaultRoutes.stack.last.settings.name == '${vaultRoutePrefix}home';

  /// The way in, as a finger finds it: so the cover can be used.
  Future<void> openLockScreen(WidgetTester t) async {
    for (var i = 0; i < 3; i++) {
      await t.tap(find.byKey(const Key('cover-title')));
    }
    await settle(t);
    expect(find.byType(LockScreen).hitTestable(), findsOneWidget, reason: 'the title opens the lock screen');
  }

  /// The PIN opens the vault. Its screen has just been put on the navigator,
  /// and no frame has been drawn since.
  Future<void> givePin(WidgetTester t) async {
    unawaited(unlock.verifyPin(pb(pin)));
    await until(t, vaultOpens, 'the vault opens');
  }

  Future<void> open(WidgetTester t) async {
    await openLockScreen(t);
    await givePin(t);
    await settle(t);
    expect(find.byType(VaultHomeScreen).hitTestable(), findsOneWidget);
    unlock.onUserActivity();
  }

  Future<void> over(WidgetTester t) async {
    if (t.binding.lifecycleState != AppLifecycleState.resumed) returnToApp(t);
    var gone = false;
    unawaited(vault.lock().then((_) => gone = true));
    await until(t, () => gone, 'the vault closes');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 2));
    expect(vaultRoutes.closing, isEmpty);
    expect(coverRoutes.closing, isEmpty);
  }

  // ─── A lock, and the frames after it ───────────────────────

  /// The frames being looked at.
  List<Set<String>>? watched;

  /// [everything] in each frame from now on, once locked, until [after].
  List<Set<String>> watch(WidgetTester t) {
    final frames = watched = <Set<String>>[];
    void look(Duration _) {
      if (!identical(frames, watched)) return;
      if (unlock.state != AccessState.open) frames.add(everything());
      t.binding.addPostFrameCallback(look);
    }

    t.binding.addPostFrameCallback(look);
    return frames;
  }

  /// A second later, well after every animation: how many of [frames] had
  /// something of the vault in them. And the cover has to be as it was.
  Future<int> after(WidgetTester t, List<Set<String>> frames) async {
    for (var i = 0; i < 60; i++) {
      if (i < 5) await realTime(t);
      await t.pump(frame);
    }
    watched = null;
    expect(frames, isNotEmpty);
    expect(t.takeException(), isNull);
    expect(vault.isUnlocked, isFalse);
    expect(everything(), cover ??= everything());
    expect(find.byType(GalleryHomeScreen).hitTestable(), findsOneWidget);
    expect(vaultRoutes.stack, hasLength(1));
    expect(vaultRoutes.closing, isEmpty);
    return frames.where((f) => f.difference(cover!).isNotEmpty).length;
  }

  // Not the route's `animation`: before its first frame that says "completed"
  // of a screen that is opening (HeroController lays it out offstage).
  // ignore: invalid_use_of_protected_member
  AnimationController transition(TransitionRoute<dynamic> r) => r.controller!;

  Iterable<TransitionRoute<dynamic>> moving(Iterable<Route<dynamic>> routes) =>
      routes.whereType<TransitionRoute<dynamic>>().where((r) => transition(r).isAnimating);

  /// Opens the vault, does [before] and [act], and locks at every moment
  /// that matters. The vault is in no frame after any of them.
  Future<void> lockAtEveryMoment(WidgetTester t, Act before, Act act, {Object? answer}) async {
    await start(t);
    final seen = <String, int>{};

    /// Opens the vault and does it all but the lock. Returns what moves.
    Future<List<TransitionRoute<dynamic>>> begin() async {
      await openLockScreen(t);
      if (before != _noVaultYet) {
        await givePin(t);
        await settle(t);
        await before(t);
        await settle(t);
      }
      answers.clear();
      final there = {...vaultRoutes.stack};
      await act(t);
      final all = moving({...there, ...vaultRoutes.stack}).toList();
      expect(all, isNotEmpty, reason: 'something closes or opens');
      return all;
    }

    // Left alone: how many frames it takes.
    var last = 0;
    final all = await begin();
    await t.pump();
    while (moving(all).isNotEmpty) {
      await t.pump(frame);
      last++;
    }
    expect(last, greaterThan(3));
    await settle(t);
    unlock.lockVault();
    await after(t, watch(t));

    Future<void> round(String when, Future<void> Function(List<TransitionRoute<dynamic>> all, VoidCallback lock) go) async {
      final all = await begin();
      final frames = watch(t);
      await go(all, () {
        // As the vault's own lock button does (VaultHomeScreen._lockAndExit).
        unlock.lockVault();
        vaultRoutes.removeAllAboveFirst();
      });
      expect(unlock.state, isNot(AccessState.open), reason: when);
      seen[when] = await after(t, frames);
      if (answer != null) expect(answers, [answer], reason: 'the closed one has answered, once');
    }

    await round('before a frame', (_, _) async => unlock.triggerPanicLock());
    for (final n in {0, 1, 100 ~/ 16, 200 ~/ 16, 400 ~/ 16, last - 1, last}) {
      await round(n == last ? 'after the last frame' : 'after ${n * 16} ms', (_, _) async {
        await t.pump();
        for (var i = 0; i < n; i++) {
          await t.pump(frame);
        }
        unlock.triggerPanicLock();
      });
    }
    // In the frame in which it ends: before Flutter lets go of it, and after.
    for (final before in [true, false]) {
      await round('in the last frame, ${before ? 'before' : 'after'} it is let go', (all, lock) async {
        var locked = false;
        void lockOnce() {
          if (locked || moving(all).isNotEmpty) return;
          locked = true;
          lock();
        }

        for (final r in all) {
          before ? transition(r).addListener(lockOnce) : transition(r).addStatusListener((_) => lockOnce());
        }
        await t.pump();
        for (var i = 0; i < last; i++) {
          await t.pump(frame);
        }
      });
    }
    expect(seen, {for (final when in seen.keys) when: 0}, reason: 'frames after the lock with something of the vault in them');
    await over(t);
  }

  // ─── What closes, or opens ─────────────────────────────────

  Future<void> addSheet(WidgetTester t) => t.tap(find.text('Add'));
  Future<void> dialog(WidgetTester t) async => unawaited(showVaultDialog<int>(
        context: home(t),
        builder: (_) => const AlertDialog(content: Text('asked')),
      ).then(answers.add));
  Future<void> settings(WidgetTester t) async => unawaited(
      pushVaultRoute<int>(home(t), MaterialPageRoute(builder: (_) => const SettingsScreen())).then(answers.add));
  Future<void> pop(WidgetTester t) async => nav.pop();

  for (final (what, before, act) in <(String, Act, Act)>[
    ('a sheet closes', addSheet, pop),
    ('a menu closes', (t) => t.tap(find.byTooltip('More')), pop),
    ('a date picker closes', (t) async {
      unawaited(showVaultDatePicker(
        context: home(t),
        firstDate: DateTime(2024),
        lastDate: DateTime(2027),
        initialDate: DateTime(2026),
      ));
    }, pop),
    ('the vault itself closes', (t) async {}, pop),
    ('a sheet closes over a screen that closes', (t) async {
      await settings(t);
      await settle(t);
      unawaited(showVaultSheet<void>(
        context: t.element(find.byType(SettingsScreen)),
        builder: (_) => const Text('sheet'),
      ));
    }, (t) async {
      nav.pop();
      nav.pop();
    }),
    ('a sheet closes under the screen it opens', addSheet, (t) => t.tap(find.text('Note'))),
    // The round button of the cover turns into the vault's meanwhile, in a
    // flight over both.
    ('the lock screen closes under the vault it opens', _noVaultYet, givePin),
    ('a screen opens', (t) async {}, settings),
    ('a sheet opens', (t) async {}, addSheet),
  ]) {
    testWidgets('$what: the vault is in no frame after a lock', (t) => lockAtEveryMoment(t, before, act));
  }

  testWidgets('a dialog closes: the vault is in no frame after a lock, and it has answered',
      (t) => lockAtEveryMoment(t, dialog, (t) async => nav.pop(7), answer: 7));

  testWidgets('a screen closes: the vault is in no frame after a lock, and it has answered',
      (t) => lockAtEveryMoment(t, settings, (t) async => nav.pop(7), answer: 7));

  testWidgets('a screen closes by the back gesture: the vault is in no frame after a lock, and the cover takes taps', (t) async {
    Future<void> android(String method, [double? progress]) => t.binding.defaultBinaryMessenger.handlePlatformMessage(
          'flutter/backgesture',
          const StandardMethodCodec().encodeMethodCall(MethodCall(method, progress == null ? null : {
            'touchOffset': [5.0, 300.0],
            'progress': progress,
            'swipeEdge': 0,
          })),
          (_) {},
        );
    await lockAtEveryMoment(t, settings, (t) async {
      await android('startBackGesture', 0);
      await android('updateBackGestureProgress', 0.4);
      expect(nav.userGestureInProgress, isTrue);
      await android('commitBackGesture');
    });
  });

  // ─── Every lock ────────────────────────────────────────────

  for (final (what, ahead, lock) in <(String, Act?, Future<void> Function())>[
    ('a panic lock', null, () async => unlock.triggerPanicLock()),
    ('the lock button', null, () async => unlock.lockVault()),
    // It comes 100 ms after the screen was closed.
    ('the idle time', (t) => t.pump(const Duration(milliseconds: 29900)), () async {}),
    ('the fifth refused PIN', (t) async {
      for (var i = 1; i < UnlockProvider.maxFailedAttempts; i++) {
        await t.runAsync(unlock.registerRefusedPin);
      }
      expect(unlock.state, AccessState.open);
    }, () async => unawaited(unlock.registerRefusedPin())),
  ]) {
    testWidgets('$what: the vault is in no frame after it', (t) async {
      await start(t);
      await open(t);
      await settings(t);
      await settle(t);
      unlock.onUserActivity();
      await ahead?.call(t);
      expect(unlock.state, AccessState.open);
      nav.pop();
      await t.pump();
      await t.pump(const Duration(milliseconds: 99));
      expect(vault.isUnlocked, isTrue);
      final frames = watch(t);
      await lock();
      await t.pump(const Duration(milliseconds: 1));
      expect(await after(t, frames), 0);
      await openLockScreen(t);
      await over(t);
    });
  }

  // ─── Setup has ended ───────────────────────────────────────

  /// Setup, as a finger does it: the PIN twice. The cover and the vault have
  /// just been put on the navigator, and no frame has been drawn since.
  Future<void> setUpVault(WidgetTester t) async {
    await start(t, setUp: false);
    for (var i = 0; i < 2; i++) {
      await typePin(t, pin);
      await t.tap(find.byKey(const Key('setup-submit')));
      await t.pump();
    }
    await until(t, vaultOpens, 'setup ends');
  }

  /// The setup screen still there, with its vault made and open.
  Future<void> vaultMade(WidgetTester t) async {
    await start(t, setUp: false);
    await t.runAsync(() async {
      await vault.create(pin: pb(pin));
      await unlock.onSetupComplete();
    });
    await t.pump();
    expect(unlock.state, AccessState.open);
    expect(find.byType(SetupScreen), findsOneWidget);
  }

  for (final ms in [null, 0, 100, 200, 400]) {
    for (final left in [false, true]) {
      testWidgets(
          'setup has ended, and ${ms == null ? 'before a frame' : 'after $ms ms'} '
          '${left ? 'the app is left, and back' : 'a lock comes'}: neither setup nor the vault is in a frame', (t) async {
        await setUpVault(t);
        if (ms != null) {
          await t.pump();
          await t.pump(Duration(milliseconds: ms));
        }
        final frames = watch(t);
        if (left) {
          leaveApp(t);
          await realTime(t);
          expect(frames, isEmpty);
          returnToApp(t);
          await t.pump();
        } else {
          unlock.triggerPanicLock();
        }
        expect(await after(t, frames), 0);
        await open(t);
        await over(t);
      });
    }
  }

  testWidgets('a lock in the same step as the end of setup: neither setup nor the vault is in a frame', (t) async {
    await vaultMade(t);
    final frames = watch(t);
    openAfterSetup(nav, open: true);
    unlock.lockVault();
    vaultRoutes.removeAllAboveFirst();
    await t.pump();
    expect(await after(t, frames), 0);
    await open(t);
    await over(t);
  });

  for (final away in [false, true]) {
    testWidgets('locked before a move in has ended${away ? ', the app away' : ''}: once it has, setup is in no frame', (t) async {
      await vaultMade(t);
      if (away) leaveApp(t);
      unlock.lockVault();
      await realTime(t);
      expect(vaultRoutes.stack, hasLength(1), reason: 'setup, the first screen');
      final frames = watch(t);
      coverAfterSetup();
      if (away) {
        await realTime(t);
        expect(frames, isEmpty);
        returnToApp(t);
      }
      await t.pump();
      expect(await after(t, frames), 0);
      await open(t);
      await over(t);
    });
  }

  for (final setUp in [false, true]) {
    testWidgets('the cover ${setUp ? 'at any start' : 'after setup'}: what opens over it moves', (t) async {
      if (setUp) {
        await start(t);
      } else {
        await setUpVault(t);
        await settle(t);
        unlock.lockVault();
        await after(t, watch(t));
      }
      final route = vaultRoutes.stack.single as MaterialPageRoute<dynamic>;
      expect((route.isFirst, route.isCurrent, route.popGestureEnabled, route.opaque, route.maintainState),
          (true, true, false, true, true));
      // The lock screen slides in over it, and it moves with it.
      for (var i = 0; i < 3; i++) {
        await t.tap(find.byKey(const Key('cover-title')));
      }
      await t.pump();
      await t.pump(const Duration(milliseconds: 100));
      expect(transition(vaultRoutes.stack.last as TransitionRoute).value, closeTo(100 / 450, 0.01));
      expect(route.secondaryAnimation!.value, closeTo(100 / 450, 0.01));
      await settle(t);
      // So does the vault, and the round button flies there from the cover's:
      // on its way it is in neither screen.
      await givePin(t);
      await t.pump();
      await t.pump(const Duration(milliseconds: 100));
      expect(route.secondaryAnimation!.value, inExclusiveRange(0, 1));
      bool flies(Element e) => e.findAncestorWidgetOfExactType<Scaffold>() == null;
      expect(find.text('Add').evaluate().where(flies), hasLength(1));
      await settle(t);
      expect(find.text('Add').evaluate().where(flies), isEmpty);
      await over(t);
    });
  }

  // ─── The app is left ───────────────────────────────────────

  // Away no frame is drawn, and nothing that closes gets on.
  for (final away in const [Duration(milliseconds: 50), Duration(hours: 1)]) {
    for (final lockWhenLeft in [true, false]) {
      testWidgets(
          'left while a screen closes, ${lockWhenLeft ? 'which locks it' : 'and locked then'}, '
          'and back ${away.inHours > 0 ? 'after an hour' : 'at once'}: the vault is in no frame', (t) async {
        await start(t, lockWhenLeft: lockWhenLeft);
        await open(t);
        await settings(t);
        await settle(t);
        nav.pop();
        await t.pump();
        await t.pump(const Duration(milliseconds: 100));
        final frames = watch(t);
        leaveApp(t);
        expect(vault.isUnlocked, !lockWhenLeft);
        if (!lockWhenLeft) unlock.triggerPanicLock();
        await realTime(t, 50);
        expect(vaultRoutes.stack, hasLength(1));
        expect(frames, isEmpty);
        // Time goes by, without a frame.
        await t.binding.delayed(away);
        returnToApp(t);
        await t.pump();
        expect(await after(t, frames), 0);
        await open(t);
        await over(t);
      });
    }
  }

  testWidgets('left while the lock screen closes: it is not there on the way back', (t) async {
    await start(t);
    await openLockScreen(t);
    await t.tap(find.byTooltip('Back'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    expect(find.byType(LockScreen), findsOneWidget);
    expect(vaultRoutes.stack, hasLength(1), reason: 'nothing of the vault is open any more');
    final frames = watch(t);
    leaveApp(t);
    await realTime(t);
    returnToApp(t);
    await t.pump();
    expect(await after(t, frames), 0);
    await open(t);
    await over(t);
  });

  testWidgets("left with a screen of the cover's own open: it stays", (t) async {
    await start(t);
    unawaited(nav.push(MaterialPageRoute<void>(builder: (_) => const CoverSettingsScreen())));
    await settle(t);
    leaveApp(t);
    returnToApp(t);
    await settle(t);
    expect(find.byType(CoverSettingsScreen).hitTestable(), findsOneWidget);
    expect(vaultRoutes.stack, hasLength(2));
    nav.pop();
    await settle(t);
    await over(t);
  });

  testWidgets('left while the lock screen closes on the cover over a restore: it is not there on the way back', (t) async {
    await start(t);
    await open(t);
    final hold = Completer<void>();
    unawaited(unlock.whileRestoring(() => hold.future));
    leaveApp(t);
    returnToApp(t);
    await settle(t);
    expect(unlock.isCovered, isTrue);
    await openLockScreen(t);
    await t.tap(find.byTooltip('Back'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
    expect(find.byType(LockScreen), findsOneWidget);
    expect(coverRoutes.closing, hasLength(1));
    leaveApp(t);
    returnToApp(t);
    await t.pump();
    expect(find.byType(LockScreen), findsNothing);
    expect(coverRoutes.closing, isEmpty);

    // And the cover goes, with its navigator, while something closes on it.
    await openLockScreen(t);
    coverNavigatorKey.currentState!.pop();
    await t.pump();
    unawaited(unlock.verifyPin(pb(pin)));
    await until(t, () => !unlock.coverUp, 'the PIN takes the cover away');
    await t.pump();
    expect(coverRoutes.closing, isEmpty, reason: 'of a navigator that is gone');
    leaveApp(t); // the cover comes again, over the same restore
    returnToApp(t);
    await settle(t);
    await openLockScreen(t);
    expect(coverRoutes.stack, hasLength(2));
    hold.complete();
    await until(t, () => !vault.isUnlocked, 'the restore ends, and the vault locks');
    expect(t.takeException(), isNull);
    await over(t);
  });
}

/// Instead of a "before": the vault is opened by what follows.
Future<void> _noVaultYet(WidgetTester t) async {}
