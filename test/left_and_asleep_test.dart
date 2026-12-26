// How long an open vault may stay open while the app is away, when it does
// not lock as the app is left: "Lock when I leave the app" is off, or a
// screen of the system that the app itself opened (a file picker, a
// permission prompt) was left with Home. Awake, a timer locks it. Asleep, no
// timer runs, and the first thing on the way back does: Android says how long
// the app was away (MainActivity.onStart), before anything is drawn.
//
// The test is Android here: it sends that message, then the states of the
// app. "Asleep" is an hour (or a limit) reported with no time gone by for the
// timers. Here with the app's real root (main.dart) and its real screens.
// That Android really says it first: tool/away_test.sh, on an emulator.
@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/cover/cover_settings.dart';
import 'package:gesture_unlock/cover/gallery_home_screen.dart';
import 'package:gesture_unlock/main.dart' show SecretVaultApp;
import 'package:gesture_unlock/models/vault_state.dart';
import 'package:gesture_unlock/navigation/vault_routes.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/screens/note_editor_screen.dart';
import 'package:gesture_unlock/screens/settings_screen.dart';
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
const hour = Duration(hours: 1), threeMinutes = Duration(minutes: 3), moment = Duration(milliseconds: 1);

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

/// Android, asked to keep the app running while a restore runs.
class _Keeps extends KeepRunning {
  final bool Function() answer;
  _Keeps(this.answer);
  @override
  Future<bool> start(void Function() onEnded) async => answer();
}

/// Android's file picker: open until [answer] is completed.
class _Picker extends FilePicker {
  final answer = Completer<FilePickerResult?>();
  bool asked = false;
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    dynamic Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) {
    asked = true;
    return answer.future;
  }

  @override
  Future<bool?> clearTemporaryFiles() async => true;
}

void main() {
  late Directory tmp;
  late _HeldBinding keystore;
  late VaultService vault;
  late UnlockProvider unlock;
  late int processEnds;
  late bool keeps;

  /// The phone's clock, for the ten minutes a recovery code is held open.
  late DateTime clock;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('left_and_asleep');
    vault = VaultService(
      crypto: VaultCrypto(binding: keystore = _HeldBinding(), pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
    )..onWrongPin = (_) async {};
    processEnds = 0;
    keeps = true;
    clock = DateTime(2026);
    UnlockProvider.now = () => clock;
    unlock = UnlockProvider(
      vaultService: vault,
      authService: AuthService(),
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
      afterLock: () async => processEnds++,
      keepRunning: _Keeps(() => keeps),
    );
  });

  tearDown(() async {
    UnlockProvider.now = DateTime.now;
    try {
      await tmp.delete(recursive: true);
    } catch (_) {} // Windows may still hold the vault file for a moment
  });

  Future<void> settle(WidgetTester t, [int rounds = 10]) async {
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

  // ─── Android ───────────────────────────────────────────────

  /// The app comes to the screen, [away] after it was left. The first thing
  /// it hears of it.
  void androidSays(WidgetTester t, Duration away) => unawaited(t.binding.defaultBinaryMessenger.handlePlatformMessage(
        'app.media/window',
        const StandardMethodCodec().encodeMethodCall(MethodCall('away', away.inMilliseconds)),
        (_) {},
      ));

  /// A frame that nobody in the app asked for: Android has given the app its
  /// surface back, and the engine wants a picture for it, whatever state the
  /// app is in.
  void engineFrame(WidgetTester t) {
    t.binding.handleBeginFrame(null);
    t.binding.handleDrawFrame();
  }

  /// What of the vault is there: its screens, and any dialog or message.
  /// [drawn]: only what is not under the cover.
  Set<Type> ofTheVault({bool drawn = false}) => {
        for (final type in [VaultHomeScreen, SettingsScreen, NoteEditorScreen, AlertDialog, SnackBar])
          if (find.byType(type, skipOffstage: drawn).evaluate().isNotEmpty) type,
      };

  /// Back in the app, [away] after it was left. Returns what of the vault
  /// was in each frame, from the message on.
  Future<List<Set<Type>>> comeBack(WidgetTester t, Duration away, {bool drawn = false, void Function()? answers}) async {
    final frames = <Set<Type>>[];
    var watching = true;
    void look(Duration _) {
      if (!watching) return;
      frames.add(ofTheVault(drawn: drawn));
      t.binding.addPostFrameCallback(look);
    }

    t.binding.addPostFrameCallback(look);
    androidSays(t, away);
    // A picker's answer comes next, before a frame: what the message took
    // off the screen is still mounted then.
    answers?.call();
    await t.idle();
    engineFrame(t);
    await t.pump();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await t.pump();
    final before = frames.length;
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    expect(frames.length, before + 1, reason: 'a frame before the app is resumed');
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 20));
    }
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump();
    watching = false;
    return frames;
  }

  // ─── The app ───────────────────────────────────────────────

  /// The app at its cover, with a vault, and these settings.
  Future<void> start(WidgetTester t, {required bool lockWhenLeft, int idle = 30}) async {
    t.view.physicalSize = const Size(1080, 9000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    vaultRoutes.stack.clear();
    coverRoutes.stack.clear();
    await t.runAsync(() async {
      await CoverSettings.instance.load(); // as main() does before the app is drawn
      await AuthService().setAutoLockOnSwitch(lockWhenLeft);
      await AuthService().setInactivityTimeout(idle);
      await vault.create(pin: pb(pin), initialChunks: 24);
      await vault.lock();
      await unlock.onSetupComplete();
      await unlock.reloadSettings();
    });
    await t.pumpWidget(SecretVaultApp(isSetupComplete: true, vaultService: vault, unlock: unlock));
    await settle(t, 5);
  }

  Future<void> open(WidgetTester t, {required bool lockWhenLeft, int idle = 30}) async {
    await start(t, lockWhenLeft: lockWhenLeft, idle: idle);
    unawaited(unlock.verifyPin(pb(pin)));
    await until(t, () => find.byType(VaultHomeScreen).evaluate().isNotEmpty, 'the vault opens');
    await settle(t);
    await t.pump(const Duration(seconds: 1)); // the screen's transition ends
    await t.pump();
    unlock.onUserActivity();
  }

  /// A screen of the system that the app opened itself, until completed.
  Completer<void> systemScreen() {
    final answer = Completer<void>();
    unawaited(unlock.withoutAutoLock(() => answer.future));
    return answer;
  }

  void leave(WidgetTester t) {
    leaveApp(t);
    expect(vault.isUnlocked, isTrue, reason: 'left open');
  }

  Future<void> over(WidgetTester t) async {
    var gone = false;
    unawaited(vault.lock().then((_) => gone = true));
    await until(t, () => gone, 'the vault closes');
    if (t.binding.lifecycleState != AppLifecycleState.resumed) returnToApp(t);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 1));
  }

  void expectOpen() {
    expect(unlock.state, AccessState.open);
    expect(vault.isUnlocked, isTrue);
    expect(unlock.isCovered, isFalse);
    expect(processEnds, 0);
  }

  Future<void> expectLocked(WidgetTester t) async {
    expect(vault.isUnlocked, isFalse);
    expect(unlock.state, AccessState.locked);
    await until(t, () => processEnds > 0, 'the process ends');
    expect(processEnds, 1);
  }

  /// The cover, and nothing else in any frame.
  Future<void> expectBackAtTheCover(WidgetTester t, List<Set<Type>> frames) async {
    expect(frames, isNotEmpty);
    expect(frames, everyElement(isEmpty), reason: 'nothing of the vault in any frame');
    expect(find.byType(GalleryHomeScreen).hitTestable(), findsOneWidget);
    expect(vaultRoutes.stack, hasLength(1), reason: 'the cover, and no question for the PIN');
    await expectLocked(t);
  }

  /// Open and on the screen, with [idle] to go from now.
  Future<void> expectOpenFor(WidgetTester t, Duration idle) async {
    expectOpen();
    expect(find.byType(VaultHomeScreen).hitTestable(), findsOneWidget);
    expect(vault.session!.entries, isEmpty);
    // comeBack() has let 400 ms go by.
    await t.pump(idle - const Duration(milliseconds: 401));
    expectOpen();
    await t.pump(moment);
    await expectLocked(t);
  }

  // ─── Each limit ────────────────────────────────────────────

  const off = '"Lock when I leave the app" off', on = '"Lock when I leave the app" on';
  for (final (what, lockWhenLeft, idle, picker, limit) in [
    ('$off: the idle time', false, 30, false, const Duration(seconds: 30)),
    ('$on, left from a picker: three minutes', true, 30, true, threeMinutes),
    ('$off, left from a picker: three minutes, longer than the idle time', false, 30, true, threeMinutes),
    // Longer than the app offers (15 s to 2 minutes).
    ('$off, left from a picker: an idle time longer than three minutes', false, 300, true, const Duration(minutes: 5)),
  ]) {
    group('$what:', () {
      testWidgets('asleep, back just before it: open, and the idle time starts from zero', (t) async {
        await open(t, lockWhenLeft: lockWhenLeft, idle: idle);
        await t.pump(Duration(seconds: idle - 5)); // nearly used up
        final answer = picker ? systemScreen() : null;
        leave(t);
        final frames = await comeBack(t, limit - moment, answers: answer?.complete);
        expect(frames, everyElement({VaultHomeScreen}));
        await expectOpenFor(t, Duration(seconds: idle));
        await over(t);
      });

      testWidgets('asleep, back after it: locked before the first frame', (t) async {
        await open(t, lockWhenLeft: lockWhenLeft, idle: idle);
        final answer = picker ? systemScreen() : null;
        leave(t);
        await expectBackAtTheCover(t, await comeBack(t, limit, answers: answer?.complete));
        await over(t);
      });

      testWidgets('awake: the vault locks then, with the app still away, and not before', (t) async {
        await open(t, lockWhenLeft: lockWhenLeft, idle: idle);
        if (picker) systemScreen();
        leave(t);
        await t.pump(limit - moment);
        expectOpen();
        await t.pump(moment);
        await expectLocked(t);
        await over(t);
      });
    });
  }

  for (final picker in [false, true]) {
    testWidgets('$off and no idle time, left ${picker ? 'from a picker' : 'plainly'}: no limit', (t) async {
      await open(t, lockWhenLeft: false, idle: 0);
      final answer = picker ? systemScreen() : null;
      leave(t);
      await t.pump(hour); // awake
      expectOpen();
      final frames = await comeBack(t, hour, answers: answer?.complete); // asleep
      expect(frames, everyElement({VaultHomeScreen}));
      await t.pump(hour);
      expectOpen();
      await over(t);
    });
  }

  testWidgets('$on, left plainly: locked as it is left, as ever', (t) async {
    await open(t, lockWhenLeft: true);
    leaveApp(t);
    await expectLocked(t);
    await expectBackAtTheCover(t, await comeBack(t, moment));
    await over(t);
  });

  testWidgets('the notification shade or a dialog over the app is not leaving it', (t) async {
    await open(t, lockWhenLeft: false);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump(const Duration(seconds: 20));
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pump(const Duration(milliseconds: 400));
    await expectOpenFor(t, const Duration(seconds: 30));
    await over(t);
  });

  // ─── What is on screen ─────────────────────────────────────

  testWidgets('back after an hour: also a screen of the vault, a dialog and a message are in no frame', (t) async {
    await open(t, lockWhenLeft: false);
    unawaited(pushVaultScreen(const SettingsScreen()));
    await settle(t, 20);
    final on = t.element(find.byType(SettingsScreen));
    unawaited(showVaultDialog<void>(context: on, builder: (_) => const AlertDialog(content: Text('asked'))));
    sayInVault(on, const SnackBar(content: Text('said')));
    await settle(t, 20);
    expect(ofTheVault(), {VaultHomeScreen, SettingsScreen, AlertDialog, SnackBar});
    leave(t);
    await expectBackAtTheCover(t, await comeBack(t, hour));
    await over(t);
  });

  testWidgets('the screens go with the message itself, not some steps later', (t) async {
    await open(t, lockWhenLeft: false);
    leave(t);
    expect(vaultRoutes.stack, hasLength(2));
    androidSays(t, hour);
    // Nothing has been waited for: Android may go straight on to "resumed".
    expect(vaultRoutes.stack, hasLength(1));
    expect(vault.isUnlocked, isFalse);
    returnToApp(t);
    await t.pump();
    expect(ofTheVault(), isEmpty);
    await expectLocked(t);
    await over(t);
  });

  testWidgets('what was being written is saved before it locks', (t) async {
    await open(t, lockWhenLeft: false);
    unawaited(pushVaultScreen(const NoteEditorScreen()));
    await settle(t, 20);
    await t.enterText(find.byType(TextField).first, 'Meeting');
    await t.enterText(find.byType(TextField).last, 'at the old harbour');
    await t.pump();
    expect(vault.session!.entries, isEmpty, reason: 'not saved yet');
    leave(t);
    await expectBackAtTheCover(t, await comeBack(t, hour));
    String? kept;
    unawaited(vault.unlockWithPin(pb(pin)).then((s) => kept = s!.entries.single.item.content));
    await until(t, () => kept != null, 'the PIN opens it again');
    expect(kept, 'at the old harbour');
    await over(t);
  });

  for (final late in [true, false]) {
    testWidgets('a file picked, the app back ${late ? 'too late: nothing of it is used or shown' : 'in time: it is imported'}', (t) async {
      final picker = FilePicker.platform = _Picker();
      final picked = File('${tmp.path}/scan.pdf')..writeAsBytesSync(Uint8List(5000));
      await open(t, lockWhenLeft: true);
      await t.tap(find.text('Add'));
      await settle(t, 20);
      await t.tap(find.text('Document'));
      await until(t, () => picker.asked, 'the picker is asked for');
      await settle(t, 20); // the sheet has closed
      leave(t);
      final frames = await comeBack(t, late ? threeMinutes : threeMinutes - moment, answers: () {
        picker.answer.complete(FilePickerResult([PlatformFile(path: picked.path, name: 'scan.pdf', size: 5000)]));
      });
      if (late) {
        await expectBackAtTheCover(t, frames);
        await settle(t, 20);
        expect(ofTheVault(), isEmpty);
      } else {
        await until(t, () => vault.session!.entries.isNotEmpty, 'it is imported');
        await settle(t, 20);
        expect(find.byType(SnackBar), findsOneWidget);
        expectOpen();
        unlock.lockVault();
        await expectLocked(t);
      }
      await until(t, () => !picked.existsSync(), 'the readable copy is gone');
      List<String>? there;
      unawaited(vault.unlockWithPin(pb(pin)).then((s) => there = [for (final e in s!.entries) e.item.title]));
      await until(t, () => there != null, 'the PIN opens it again');
      expect(there, late ? isEmpty : ['scan.pdf']);
      await over(t);
    });
  }

  // ─── What holds the idle time off ──────────────────────────

  for (final picker in [false, true]) {
    testWidgets('$off, an import runs, left ${picker ? 'from a picker' : 'plainly'}: '
        'open after an hour, then the idle time from zero', (t) async {
      await open(t, lockWhenLeft: false);
      final import = Completer<void>();
      unawaited(vault.whileBusy(() => import.future));
      final answer = picker ? systemScreen() : null;
      leave(t);
      expect(await comeBack(t, hour, answers: answer?.complete), everyElement({VaultHomeScreen}));
      import.complete();
      await expectOpenFor(t, const Duration(seconds: 30));
      await over(t);
    });
  }

  testWidgets('$off, a recovery code is being copied: open within its ten minutes, then the idle time from zero', (t) async {
    await open(t, lockWhenLeft: false);
    unawaited(unlock.holdingInactivityLock(() => Completer<void>().future));
    leave(t);
    const away = Duration(minutes: 9, seconds: 59);
    clock = clock.add(away);
    expect(await comeBack(t, away), everyElement({VaultHomeScreen}));
    clock = clock.add(const Duration(seconds: 30));
    await expectOpenFor(t, const Duration(seconds: 30));
    await over(t);
  });

  testWidgets('$off, a recovery code is being copied: after its ten minutes it locks', (t) async {
    await open(t, lockWhenLeft: false);
    unawaited(unlock.holdingInactivityLock(() => Completer<void>().future));
    leave(t);
    const away = Duration(minutes: 10);
    clock = clock.add(away);
    await expectBackAtTheCover(t, await comeBack(t, away));
    await over(t);
  });

  for (final import in [true, false]) {
    final what = import ? 'an import runs' : 'a recovery code is being copied';
    /// Until completed; the code's ten minutes are over then.
    Completer<void> holdOff() {
      final done = Completer<void>();
      unawaited(import ? vault.whileBusy(() => done.future) : unlock.holdingInactivityLock(() => done.future));
      return done;
    }

    testWidgets('$off, left from a picker while $what: awake, it locks within the idle time after that', (t) async {
      await open(t, lockWhenLeft: false);
      systemScreen();
      final done = holdOff();
      leave(t);
      await t.pump(const Duration(minutes: 5));
      expectOpen();
      import ? done.complete() : clock = clock.add(const Duration(minutes: 10));
      await t.pump(const Duration(seconds: 30));
      await expectLocked(t);
      await over(t);
    });

    testWidgets('$on, left from a picker while $what: three minutes, asleep', (t) async {
      await open(t, lockWhenLeft: true);
      final answer = systemScreen();
      holdOff();
      leave(t);
      await expectBackAtTheCover(t, await comeBack(t, threeMinutes, answers: answer.complete));
      await over(t);
    });

    testWidgets('$on, left from a picker while $what: three minutes, awake', (t) async {
      await open(t, lockWhenLeft: true);
      systemScreen();
      holdOff();
      leave(t);
      await t.pump(threeMinutes - moment);
      expectOpen();
      await t.pump(moment);
      await expectLocked(t);
      await over(t);
    });
  }

  // ─── A restore ─────────────────────────────────────────────

  for (final covered in [false, true]) {
    testWidgets('$off, a restore runs, ${covered ? 'under its cover: nothing changes' : 'not covered: it is, and goes on'}', (t) async {
      await open(t, lockWhenLeft: false);
      final hold = Completer<void>();
      var ended = false;
      unawaited(unlock.whileRestoring(() => hold.future).then((_) => ended = true));
      if (covered) await t.pump(const Duration(seconds: 30)); // nobody touches it
      await t.pump();
      expect(unlock.isCovered, covered);
      leave(t);
      expect(unlock.isCovered, covered);
      final frames = await comeBack(t, hour, drawn: true);
      expect(frames, everyElement(isEmpty), reason: 'the cover in every frame');
      expect(find.byType(GalleryHomeScreen).hitTestable(), findsOneWidget);
      expect(unlock.isCovered, isTrue);
      expect(vault.isUnlocked, isTrue, reason: 'the restore goes on');
      expect(find.byType(VaultHomeScreen, skipOffstage: false), findsOneWidget, reason: 'under the cover');
      expect(ended, isFalse);
      expect(processEnds, 0);
      hold.complete();
      await until(t, () => ended && !vault.isUnlocked, 'it ends, and the vault locks');
      await over(t);
    });
  }

  testWidgets('$off, a restore that Android does not keep running: locked, as the timer would', (t) async {
    keeps = false;
    await open(t, lockWhenLeft: false);
    unawaited(unlock.whileRestoring(() => Completer<void>().future));
    await t.pump();
    leave(t);
    await expectBackAtTheCover(t, await comeBack(t, hour));
    await over(t);
  });

  // ─── Leaving and coming back in unusual ways ───────────────

  testWidgets('stopped again before the app was back: the time goes on, and the limit is the one it was left with', (t) async {
    await open(t, lockWhenLeft: true);
    final answer = systemScreen();
    leave(t);
    androidSays(t, const Duration(minutes: 1));
    answer.complete(); // the picker is no longer open
    await t.pump();
    expectOpen();
    await expectBackAtTheCover(t, await comeBack(t, threeMinutes));
    await over(t);
  });

  testWidgets('$off, left while the PIN is checked: the vault it opens has the limit too', (t) async {
    await start(t, lockWhenLeft: false);
    keystore.hold = Completer<void>();
    unawaited(unlock.verifyPin(pb(pin)));
    await until(t, () => keystore.waiting > 0, 'the PIN is being checked');
    leaveApp(t);
    expect(vault.isUnlocked, isFalse);
    keystore.hold!.complete();
    await until(t, () => unlock.state == AccessState.open, 'the vault opens with the app away');
    expectOpen();
    await expectBackAtTheCover(t, await comeBack(t, hour));
    await over(t);
  });

  testWidgets('locked meanwhile, or never opened: nothing to lock, and the process stays', (t) async {
    await start(t, lockWhenLeft: false);
    leaveApp(t);
    expect(await comeBack(t, hour), everyElement(isEmpty));
    expect(find.byType(GalleryHomeScreen).hitTestable(), findsOneWidget);
    await settle(t);
    expect(processEnds, 0);
    await over(t);
  });

  // ─── Android's side, as written ────────────────────────────

  test('MainActivity says it before Flutter can, and forgets the time only once the app is in front', () {
    final code = File('android/app/src/main/kotlin/com/videotrimmer/local/MainActivity.kt')
        .readAsStringSync()
        .replaceAll('\r\n', '\n')
        .replaceAll(RegExp(r'^\s*//.*\n|/\*[\s\S]*?\*/', multiLine: true), '');
    String body(String name) => RegExp('override fun $name\\(\\) \\{\n([\\s\\S]*?)\n    \\}\n').firstMatch(code)![1]!;
    final says = body('onStart').indexOf('security?.invokeMethod("away", android.os.SystemClock.elapsedRealtime() - it)');
    expect(says, isNonNegative);
    expect(says, lessThan(body('onStart').indexOf('super.onStart()')), reason: 'Flutter speaks after that');
    expect(body('onStop'), contains('if (leftAt == null) leftAt = android.os.SystemClock.elapsedRealtime()'));
    expect(body('onResume'), contains('leftAt = null'));
    expect(code, contains('SECURITY_CHANNEL = "app.media/window"'));
    expect(code, contains('security = MethodChannel(messenger, SECURITY_CHANNEL)'));
    // Nowhere else, so neither logged nor kept: declared, asked and noted in
    // onStop, said in onStart, cleared in onResume.
    expect('leftAt'.allMatches(code), hasLength(5));
  });
}
