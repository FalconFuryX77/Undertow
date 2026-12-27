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
import 'package:flutter/foundation.dart';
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
import 'package:gesture_unlock/screens/lock_screen.dart';
import 'package:gesture_unlock/screens/note_editor_screen.dart';
import 'package:gesture_unlock/screens/settings_screen.dart';
import 'package:gesture_unlock/screens/vault_home_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/keep_running.dart';
import 'package:gesture_unlock/services/security_channel_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/eraser.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';

import 'support/away.dart';
import 'support/pins.dart';

const pin = '48291357', decoyPin = '11122233', duressPin = '99900011', stopCode = '55566677';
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

/// Notes a PIN that opens a vault only once [hold] is completed: the last
/// thing waited for before the vault is open. The first is whether there is a
/// lockout, said once [first] is.
class _HeldAuth extends AuthService {
  Completer<void>? first, hold;
  bool waiting = false;

  /// A wrong PIN is counted, or a lockout kept, only once this is completed.
  Completer<void>? count, lockout;
  bool writing = false;
  @override
  Future<int> recordFailure() async {
    writing = count != null;
    await count?.future;
    return super.recordFailure();
  }

  @override
  Future<int> beginLockout() async {
    writing = lockout != null;
    await lockout?.future;
    return super.beginLockout();
  }

  @override
  Future<DateTime?> getLockoutEndTime() async {
    await first?.future;
    return super.getLockoutEndTime();
  }

  @override
  Future<void> recordSuccess() async {
    waiting = hold != null;
    await hold?.future;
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
  late _HeldAuth auth;
  late VaultService vault;
  late UnlockProvider unlock;
  late int processEnds;
  late bool keeps;

  /// The phone's clock, for the ten minutes a recovery code is held open.
  late DateTime clock;

  /// Every state the lock was in.
  final states = <AccessState>[];

  /// Every vibration asked for.
  final felt = <String>[];
  final defaultErase = PhoneEraser.erase;

  Future<void> newPhone() async {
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
      authService: auth = _HeldAuth(),
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
      afterLock: () async => processEnds++,
      keepRunning: _Keeps(() => keeps),
      vibrate: (pattern) => felt.add('$pattern'),
    );
    states.clear();
    felt.clear();
    unlock.addListener(() => states.add(unlock.state));
  }

  setUp(newPhone);

  tearDown(() async {
    UnlockProvider.now = DateTime.now;
    PhoneEraser.erase = defaultErase;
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
        for (final type in [VaultHomeScreen, SettingsScreen, NoteEditorScreen, LockScreen, AlertDialog, SnackBar])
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

  // ─── Left while a PIN is checked, and back before the end ──
  //
  // On the lock screen itself. Nothing opens, and the PIN has to be typed
  // again. What it does besides opening it does; but whatever PIN it was,
  // nobody who looks on can tell it from another.

  const wrongPin = '00000000';
  late Uint8List stopTag;
  late int realRecord;

  /// [start], with a decoy, a duress PIN and a stop code, and [failed] wrong
  /// PINs so far.
  Future<void> startWithAll(WidgetTester t, {required bool lockWhenLeft, int failed = 0}) async {
    // The lock screen's own tick at a wrong PIN.
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (c) async {
      if (c.method == 'HapticFeedback.vibrate') felt.add('${c.arguments}');
      return null;
    });
    addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await start(t, lockWhenLeft: lockWhenLeft);
    await t.runAsync(() async {
      final s = (await vault.unlockWithPin(pb(pin)))!;
      realRecord = s.recordIndex;
      await s.createDecoy(pin: pb(decoyPin));
      await s.setDuressPin(pb(duressPin));
      stopTag = await s.stopTag(pb(stopCode));
      await vault.lock();
      await AuthService().setFailedAttempts(failed);
    });
    await settle(t, 5);
  }

  /// In by the cover's own way, and [typed].
  Future<void> enter(WidgetTester t, String typed) async {
    for (var i = 0; i < 3; i++) {
      await t.tap(find.byKey(const Key('cover-title')).hitTestable());
      await t.pump(const Duration(milliseconds: 50));
    }
    await settle(t, 20);
    await typePin(t, typed);
    await t.tap(find.text('Unlock').hitTestable().last);
  }

  /// [typed] at the lock screen; while it is checked ([atOnce]: before the
  /// vault has been tried with it) the app is left, and is back, [away] after
  /// that, before it has been checked. Then [meanwhile]. Returns what of the
  /// vault was in each frame from the way back on.
  Future<List<Set<Type>>> leftWhileChecked(WidgetTester t, String typed,
      {required Duration away, bool atOnce = false, void Function()? answers, Future<void> Function()? meanwhile}) async {
    final held = Completer<void>();
    atOnce ? auth.first = held : keystore.hold = held;
    await enter(t, typed);
    if (!atOnce) await until(t, () => keystore.waiting > 0, 'the PIN is being checked');
    states.clear();
    felt.clear();
    leaveApp(t);
    final frames = await comeBack(t, away, answers: answers);
    await meanwhile?.call();
    expect(unlock.state, AccessState.authenticating);
    held.complete();
    // Until it is checked, and four seconds more: a refusal shows for two.
    for (var i = 0, after = 0; i < 700 && after < 20; i++) {
      if (unlock.state != AccessState.authenticating || auth.writing) after++;
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(Duration(milliseconds: after > 0 ? 200 : 20));
      frames.add(ofTheVault());
    }
    return frames;
  }

  /// Nothing opens, nothing is seen or felt, and the process ends.
  Future<void> expectCutShort(WidgetTester t, List<Set<Type>> frames, {int counted = 0}) async {
    await expectBackAtTheCover(t, frames);
    expect(states.toSet().difference({AccessState.authenticating, AccessState.locked}), isEmpty);
    expect(felt, isEmpty);
    expect(unlock.failedAttempts, counted);
    expect(unlock.keystoreTrouble, isFalse);
  }

  /// And the PIN, typed again, opens its vault.
  Future<void> expectDropped(WidgetTester t, List<Set<Type>> frames, String typed) async {
    await expectCutShort(t, frames);
    processEnds = 0;
    await enter(t, typed);
    await until(t, () => find.byType(VaultHomeScreen).hitTestable().evaluate().isNotEmpty, 'typed again, it opens');
    expectOpen();
    expect(vault.session!.recordIndex == realRecord, typed == pin);
  }

  const idle = Duration(seconds: 30);
  const ways = [('$on, left and back', true, moment), ('$off, back after the idle time', false, idle)];

  for (final (how, lockWhenLeft, away) in ways) {
    testWidgets('$how during the check: whatever the PIN is, the same is seen and felt', (t) async {
      final all = <String, Object>{};
      for (final typed in [pin, decoyPin, wrongPin, stopCode, duressPin]) {
        if (all.isNotEmpty) {
          await t.runAsync(() async {
            await tmp.delete(recursive: true);
            await newPhone();
          });
        }
        var erased = 0;
        PhoneEraser.erase = () async => erased++;
        await startWithAll(t, lockWhenLeft: lockWhenLeft);
        // Whoever has the phone is in the cover's settings as the check ends.
        final seen = <Set<Type>>[];
        var watching = true;
        void look(Duration _) {
          if (!watching) return;
          final now = {
            ...ofTheVault(drawn: true),
            for (final type in [GalleryHomeScreen, CoverSettingsScreen])
              if (find.byType(type).evaluate().isNotEmpty) type,
          };
          if (seen.isEmpty || !setEquals(seen.last, now)) seen.add(now);
          t.binding.addPostFrameCallback(look);
        }

        await leftWhileChecked(t, typed, away: away, meanwhile: () async {
          t.binding.addPostFrameCallback(look);
          await t.tap(find.byKey(const Key('cover-menu')).hitTestable());
          await settle(t, 20);
          await t.tap(find.byKey(const Key('cover-settings')));
          await settle(t, 5);
          await t.pump(const Duration(seconds: 1)); // the screen's transition ends
          await t.pump();
          expect(seen.last, {CoverSettingsScreen});
        });
        await until(t, () => processEnds > 0, 'the process ends: $typed');
        await settle(t);
        watching = false;
        all[typed] = [
          seen,
          [...felt],
          [...states],
          processEnds,
          vault.isUnlocked,
          unlock.state,
        ];
        expect(erased, typed == duressPin ? 1 : 0);
        expect(unlock.failedAttempts, typed == wrongPin || typed == stopCode ? 1 : 0);
        await over(t);
      }
      expect(all, {for (final typed in all.keys) typed: all[pin]});
      final [seen as List<Set<Type>>, felt_, states_ as List<AccessState>, ends, ...] = all[pin]! as List<Object>;
      expect(seen.last, {GalleryHomeScreen});
      expect(felt_, isEmpty);
      expect(states_.toSet().difference({AccessState.authenticating, AccessState.locked}), isEmpty);
      expect(ends, 1);
    });
  }

  for (final (whose, typed) in [('the real PIN', pin), ("a decoy's PIN", decoyPin)]) {
    for (final (how, lockWhenLeft, away) in ways) {
      testWidgets('$how while $whose is checked: nothing opens, and it has to be typed again', (t) async {
        await startWithAll(t, lockWhenLeft: lockWhenLeft);
        await expectDropped(t, await leftWhileChecked(t, typed, away: away), typed);
        await over(t);
      });
    }

    testWidgets('$off, back just before the idle time while $whose is checked: it opens', (t) async {
      await startWithAll(t, lockWhenLeft: false);
      final frames = await leftWhileChecked(t, typed, away: idle - moment);
      expect(frames.first, isEmpty);
      expectOpen();
      expect(find.byType(VaultHomeScreen).hitTestable(), findsOneWidget);
      expect(vault.session!.recordIndex == realRecord, typed == pin);
      await over(t);
    });
  }

  testWidgets('$off, back just before the idle time while a wrong PIN is checked: refused as ever', (t) async {
    await startWithAll(t, lockWhenLeft: false);
    await leftWhileChecked(t, wrongPin, away: idle - moment);
    expect(felt, ['[0, 80, 50, 80, 50, 80]'], reason: 'the lock screen went as the app was left, and its tick with it');
    expect(states, containsAllInOrder([AccessState.failed, AccessState.locked]));
    expect(unlock.failedAttempts, 1);
    expect(processEnds, 0);
    await over(t);
  });

  testWidgets('$off, back after the idle time while a PIN is checked: also with work of the last vault not ended yet', (t) async {
    await startWithAll(t, lockWhenLeft: false);
    final work = Completer<void>();
    unawaited(vault.whileBusy(() => work.future));
    await expectDropped(t, await leftWhileChecked(t, pin, away: hour), pin);
    work.complete();
    await over(t);
  });

  for (final (how, lockWhenLeft, away) in [('$on, left and back', true, moment), ('$off, away for an hour', false, hour)]) {
    for (final atOnce in [true, false]) {
      final when = atOnce ? 'as the check begins' : 'during the check';

      testWidgets('$how $when: the duress PIN erases everything', (t) async {
        var erased = 0;
        PhoneEraser.erase = () async => erased++;
        await startWithAll(t, lockWhenLeft: lockWhenLeft);
        await expectCutShort(t, await leftWhileChecked(t, duressPin, away: away, atOnce: atOnce));
        expect(erased, 1);
        expect(unlock.isErased, isTrue);
        await over(t);
      });

      testWidgets('$how $when: the stop code stops the upload, and counts as the wrong PIN it looks like', (t) async {
        final tags = <Uint8List>[];
        vault.onWrongPin = (tag) async => tags.add(Uint8List.fromList(tag));
        await startWithAll(t, lockWhenLeft: lockWhenLeft);
        await expectCutShort(t, await leftWhileChecked(t, stopCode, away: away, atOnce: atOnce), counted: 1);
        expect(tags.where((tag) => listEquals(tag, stopTag)), hasLength(1));
        await over(t);
      });

      testWidgets('$how $when: a wrong PIN counts', (t) async {
        await startWithAll(t, lockWhenLeft: lockWhenLeft);
        await expectCutShort(t, await leftWhileChecked(t, wrongPin, away: away, atOnce: atOnce), counted: 1);
        await over(t);
      });
    }
  }

  for (final fifth in [false, true]) {
    testWidgets('$on, left and back while a wrong PIN is checked${fifth ? ', the fifth: the lockout is kept' : ': it is counted'} '
        'before the process ends', (t) async {
      await startWithAll(t, lockWhenLeft: true, failed: fifth ? 4 : 0);
      final written = Completer<void>();
      fifth ? auth.lockout = written : auth.count = written;
      final frames = await leftWhileChecked(t, wrongPin, away: moment);
      expect(auth.writing, isTrue);
      expect(processEnds, 0);
      written.complete();
      await until(t, () => processEnds > 0, 'the process ends');
      int? kept;
      DateTime? lockout;
      unawaited(() async {
        lockout = await AuthService().getLockoutEndTime();
        kept = await AuthService().getFailedAttempts();
      }());
      await until(t, () => kept != null, 'read again');
      await t.pump(const Duration(seconds: 4));
      expect(kept, fifth ? 0 : 1, reason: fifth ? 'from the start again after the lockout' : null);
      expect(lockout, fifth ? isNotNull : isNull);
      expect(unlock.state, fifth ? AccessState.lockout : AccessState.locked);
      expect(states, isNot(contains(AccessState.failed)));
      expect(states.where((s) => s == AccessState.lockout), fifth ? isNotEmpty : isEmpty);
      expect(felt, isEmpty);
      expect(processEnds, 1);
      expect(frames, everyElement(isEmpty));
      await over(t);
    });
  }

  // The app opens none of these from its lock screen. The rule all the same.
  for (final late in [false, true]) {
    testWidgets('$on, left from a system screen while the PIN is checked, back ${late ? 'after' : 'just before'} three minutes: '
        '${late ? 'nothing opens' : 'it opens'}', (t) async {
      await startWithAll(t, lockWhenLeft: true);
      final answer = systemScreen();
      final frames = await leftWhileChecked(t, pin, away: late ? threeMinutes : threeMinutes - moment, answers: answer.complete);
      if (late) {
        await expectDropped(t, frames, pin);
      } else {
        expectOpen();
        expect(find.byType(VaultHomeScreen).hitTestable(), findsOneWidget);
      }
      await over(t);
    });
  }

  testWidgets('$on, a system screen answered, and the PIN checked, with the app still away: nothing opens', (t) async {
    await startWithAll(t, lockWhenLeft: true);
    final answer = systemScreen();
    keystore.hold = Completer<void>();
    await enter(t, pin);
    await until(t, () => keystore.waiting > 0, 'the PIN is being checked');
    states.clear();
    leaveApp(t);
    answer.complete();
    keystore.hold!.complete();
    await until(t, () => unlock.state != AccessState.authenticating, 'it is checked');
    expect(states, isNot(contains(AccessState.open)));
    await expectDropped(t, await comeBack(t, moment), pin);
    await over(t);
  });

  for (final (how, lockWhenLeft, away) in [('$on, left', true, moment), ('$off, away for an hour', false, hour)]) {
    testWidgets('$how in the last moment before the vault is open: it does not open', (t) async {
      await startWithAll(t, lockWhenLeft: lockWhenLeft);
      auth.hold = Completer<void>();
      await enter(t, pin);
      await until(t, () => auth.waiting, 'the PIN has been found right');
      expect(vault.isUnlocked, isTrue);
      states.clear();
      felt.clear();
      leaveApp(t);
      final frames = await comeBack(t, away);
      auth.hold!.complete();
      auth.hold = null;
      await settle(t, 20);
      frames.add(ofTheVault());
      await expectDropped(t, frames, pin);
      await over(t);
    });
  }

  testWidgets('$on, left in the last moment before a vault just set up is open: locked, and not shown as open', (t) async {
    await startWithAll(t, lockWhenLeft: true);
    var ready = false;
    unawaited(vault.unlockWithPin(pb(pin)).then((_) {
      auth.hold = Completer<void>();
      unawaited(unlock.onSetupComplete());
      ready = true;
    }));
    await until(t, () => ready, 'it is set up');
    states.clear();
    leaveApp(t);
    auth.hold!.complete();
    await settle(t);
    expect(states, everyElement(AccessState.locked));
    await expectLocked(t);
    await over(t);
  });

  // ─── Not left: a lock ends the process while a PIN is checked ──

  const allPins = [
    ('the real PIN', pin, 0),
    ("a decoy's PIN", decoyPin, 0),
    ('a wrong PIN', wrongPin, 0),
    ('the fifth wrong PIN', wrongPin, 4),
    ('the stop code', stopCode, 0),
    ('the duress PIN', duressPin, 0),
  ];

  /// [startWithAll], and the vault open.
  Future<VaultSession> openWithAll(WidgetTester t, int failed) async {
    await startWithAll(t, lockWhenLeft: true, failed: failed);
    unawaited(unlock.verifyPin(pb(pin)));
    await until(t, () => find.byType(VaultHomeScreen).evaluate().isNotEmpty, 'the vault opens');
    await settle(t, 20);
    return vault.session!;
  }

  /// Locks the vault while something is still being written to it, and slowly:
  /// it has closed only once that is completed.
  Future<Completer<Uint8List>> lockSlowly(WidgetTester t, VaultSession session) async {
    final slow = Completer<Uint8List>();
    final item = VaultItem(
      id: 'f',
      title: 'scan.pdf',
      category: ItemKind.document,
      mimeType: 'application/pdf',
      fileSizeBytes: 3,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );
    var writing = false;
    session.importStream(3, item, (_) {
      writing = true;
      return slow.future;
    }).ignore();
    await until(t, () => writing, 'it is being written');
    unlock.lockVault();
    await settle(t);
    return slow;
  }

  /// In by the cover's own way, and [typed], which the keystore holds.
  Future<Completer<void>> enterHeld(WidgetTester t, String typed) async {
    final held = keystore.hold = Completer<void>();
    keystore.waiting = 0;
    await enter(t, typed);
    await until(t, () => keystore.waiting > 0, 'the PIN is being checked');
    await t.pump(const Duration(seconds: 1)); // the screen's transition ends
    await t.pump();
    states.clear();
    felt.clear();
    return held;
  }

  testWidgets('a hard shake on the cover over a restore while a PIN is checked: whatever it is, the same is seen and felt', (t) async {
    final all = <String, Object>{};
    for (final (whose, typed, failed) in allPins) {
      if (all.isNotEmpty) {
        await t.runAsync(() async {
          await tmp.delete(recursive: true);
          await newPhone();
        });
      }
      var erased = 0;
      PhoneEraser.erase = () async => erased++;
      await openWithAll(t, failed);
      unawaited(unlock.whileRestoring(() => Completer<void>().future));
      leaveApp(t);
      returnToApp(t);
      await settle(t);
      final held = await enterHeld(t, typed);
      final seen = <String>[];
      var watching = true;
      void look(Duration _) {
        if (!watching) return;
        final now = [
          ...ofTheVault(drawn: true),
          if (find.byType(GalleryHomeScreen).evaluate().isNotEmpty) GalleryHomeScreen,
          for (final text in t.widgetList<Text>(find.byType(Text)))
            if (['Checking…', 'Enter your PIN.', 'Not recognised.', 'Temporarily locked'].contains(text.data)) text.data,
        ].join(', ');
        if (seen.isEmpty || seen.last != now) seen.add(now);
        t.binding.addPostFrameCallback(look);
      }

      t.binding.addPostFrameCallback(look);
      unlock.triggerPanicLock();
      await settle(t);
      expect(vault.isUnlocked, isFalse, reason: 'at once');
      expect(processEnds, 0, reason: '$whose is still being checked');
      held.complete();
      await until(t, () => processEnds > 0, 'the process ends: $whose');
      await settle(t);
      watching = false;
      all[whose] = [seen, [...felt], processEnds, vault.isUnlocked];
      expect(erased, typed == duressPin ? 1 : 0);
      expect(unlock.failedAttempts, failed == 0 && (typed == wrongPin || typed == stopCode) ? 1 : 0);
      expect(unlock.state, failed == 0 ? AccessState.locked : AccessState.lockout);
      expect(states, isNot(anyElement(anyOf(AccessState.open, AccessState.failed, AccessState.quickLocked))));
      await over(t);
    }
    for (final whose in all.keys) {
      expect(all[whose], [
        ['LockScreen, Checking…', 'GalleryHomeScreen'],
        isEmpty,
        1,
        false,
      ], reason: whose);
    }
  });

  testWidgets("a decoy's PIN on that cover, and no shake: the lock screen stays until the process ends, and comes back", (t) async {
    await openWithAll(t, 0);
    unawaited(unlock.whileRestoring(() => Completer<void>().future));
    leaveApp(t);
    returnToApp(t);
    await settle(t);
    final asked = SecurityChannelService.pinsAsked;
    final held = await enterHeld(t, decoyPin);
    final since = t.binding.clock.now();
    held.complete();
    await until(t, () => processEnds > 0, 'the process ends');
    expect(t.binding.clock.now().difference(since), lessThan(const Duration(seconds: 9)),
        reason: 'what this check does itself does not wait for this check');
    await settle(t);
    expect(processEnds, 1);
    expect(SecurityChannelService.pinsAsked, asked + 1);
    expect(ofTheVault(drawn: true), {LockScreen});
    expect(vault.isUnlocked, isFalse);
    await over(t);
  });

  for (final (whose, typed, failed) in allPins) {
    testWidgets('$whose typed while the last vault is still closing, which it has before the check is over: '
        'it does its work, nothing opens, and only then the process ends', (t) async {
      var erased = 0;
      PhoneEraser.erase = () async => erased++;
      final tags = <Uint8List>[];
      vault.onWrongPin = (tag) async => tags.add(Uint8List.fromList(tag));
      final session = await openWithAll(t, failed);
      final slow = await lockSlowly(t, session);
      final held = await enterHeld(t, typed);
      expect(session.isOpen, isTrue, reason: 'it is still closing');
      slow.complete(Uint8List(3));
      await until(t, () => !session.isOpen, 'it has closed');
      await settle(t);
      expect(processEnds, 0, reason: 'the PIN is still being checked');
      held.complete();
      await until(t, () => processEnds > 0, 'the process ends');
      expect(erased, typed == duressPin ? 1 : 0);
      expect(tags.where((tag) => listEquals(tag, stopTag)), hasLength(typed == stopCode ? 1 : 0));
      expect(unlock.failedAttempts, failed == 0 && (typed == wrongPin || typed == stopCode) ? 1 : 0);
      DateTime? lockout;
      await t.runAsync(() async => lockout = await AuthService().getLockoutEndTime());
      expect(lockout, failed == 0 ? isNull : isNotNull);
      await settle(t, 20);
      expect(processEnds, 1);
      expect(vault.isUnlocked, isFalse);
      expect(states.toSet().difference({AccessState.authenticating, AccessState.locked, AccessState.lockout}), isEmpty);
      expect(felt, isEmpty);
      expect(find.byType(GalleryHomeScreen).hitTestable(), findsOneWidget);
      expect(ofTheVault(), isEmpty);
      if (typed == pin || typed == decoyPin) {
        // Here the process lives on, and the PIN opens its vault again.
        keystore.hold = null;
        processEnds = 0;
        await enter(t, typed);
        await until(t, () => find.byType(VaultHomeScreen).hitTestable().evaluate().isNotEmpty, 'typed again, it opens');
        expectOpen();
      }
      await over(t);
    });
  }

  testWidgets('a PIN typed while the last vault is still closing, and checked by then: nothing opens, and the process ends once it has closed', (t) async {
    final session = await openWithAll(t, 0);
    final slow = await lockSlowly(t, session);
    states.clear();
    felt.clear();
    await enter(t, pin);
    await until(t, () => states.contains(AccessState.locked), 'it is checked');
    await settle(t, 20);
    expect(states.toSet(), {AccessState.authenticating, AccessState.locked});
    expect(felt, isEmpty);
    expect(vault.isUnlocked, isFalse);
    expect(session.isOpen, isTrue, reason: 'it is still closing');
    expect(processEnds, 0);
    slow.complete(Uint8List(3));
    await expectLocked(t);
    expect(session.isOpen, isFalse);
    await over(t);
  });

  testWidgets('the real PIN typed while the last vault is still closing, and that closes at once: at no time is a vault open again', (t) async {
    final session = await openWithAll(t, 0);
    final slow = await lockSlowly(t, session);
    states.clear();
    felt.clear();
    var unlocks = 0;
    addTearDown(vault.onUnlocked.listen((_) => unlocks++).cancel);
    await enter(t, pin);
    slow.complete(Uint8List(3));
    await until(t, () => processEnds > 0, 'the process ends');
    await settle(t, 20);
    expect(unlocks, 0);
    expect(states, isNot(contains(AccessState.open)));
    expect(felt, isEmpty);
    expect(processEnds, 1);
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
