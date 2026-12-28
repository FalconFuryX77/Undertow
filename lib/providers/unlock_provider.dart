import 'dart:async';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:vibration/vibration.dart';
import '../models/vault_state.dart';
import '../navigation/vault_routes.dart' show clearVaultFromScreen, coverRoutes;
import '../services/auth_service.dart';
import '../services/keep_running.dart';
import '../services/security_channel_service.dart';
import '../services/shake_detector.dart';
import '../services/vault_service.dart';
import '../vault/crypto_primitives.dart';
import '../vault/pin_policy.dart';
import '../vault/platform_keys.dart' show KeystoreUnavailableException;
import '../vault/vault_container.dart';

/// Drives unlocking and locking: PIN entry, lockout after failed attempts,
/// auto-lock, and the hard-shake lock.
///
/// The PIN is never compared against a stored value. It derives the key that
/// opens a vault, so the only way to check a PIN is to try to decrypt with
/// it. The real PIN opens the real vault; the decoy PIN opens the decoy.
class UnlockProvider extends ChangeNotifier {
  final ShakeDetector _shake;
  final AuthService _authService;
  final VaultService _vault;
  final KeepRunning _keep;

  /// Run after every lock of an open vault, once it has closed: ends the
  /// app's main process (see [SecurityChannelService.endProcessAfterLock]).
  /// Replaced in tests.
  final Future<void> Function() _afterLock;

  /// The phone vibrates. Replaced in tests.
  final void Function(List<int> pattern) _vibrate;

  AccessState state = AccessState.locked;

  InstallState _vaultState = InstallState.none;

  /// A container is there (set up, or erased: see [InstallState]).
  bool get isSetupComplete => _vaultState != InstallState.none;

  /// Everything on the phone was erased (Stage 4d): the app is only the
  /// cover. Its hidden entrance does nothing, and setup is not offered.
  bool get isErased => _vaultState == InstallState.cleared;

  /// Whether [isSetupComplete] and [isErased] have been read yet (just
  /// after start they haven't: the hidden entrance waits for them).
  bool get stateKnown => _stateKnown;
  bool _stateKnown = false;

  /// A vault was unlocked from the lock screen. Which one is never said:
  /// every vault looks and behaves the same.
  final _unlockEventController = StreamController<void>.broadcast();
  Stream<void> get onVaultUnlocked => _unlockEventController.stream;

  StreamSubscription? _shakeSub;
  StreamSubscription? _lockedSub;
  bool _disposed = false;

  // Lockout State
  static const int maxFailedAttempts = 5;
  int _failedAttempts = 0;
  int get failedAttempts => _failedAttempts;
  int _lockoutRemaining = 0;
  int get lockoutRemaining => _lockoutRemaining;
  Timer? _lockoutTimer;

  // Inactivity & Auto-Lock State
  bool _autoLockOnSwitch = true;
  bool get autoLockOnSwitch => _autoLockOnSwitch;
  int _inactivityTimeoutSeconds = 30;
  int get inactivityTimeoutSeconds => _inactivityTimeoutSeconds;
  Timer? _inactivityTimer;

  UnlockProvider({
    required VaultService vaultService,
    ShakeDetector? shakeDetector,
    AuthService? authService,
    Future<void> Function()? afterLock,
    KeepRunning? keepRunning,
    void Function(List<int> pattern)? vibrate,
  }) : _vault = vaultService,
       _keep = keepRunning ?? KeepRunning(),
       _afterLock = afterLock ?? SecurityChannelService.endProcessAfterLock,
       _vibrate = vibrate ?? _vibratePhone,
       _shake = shakeDetector ?? ShakeDetector(),
       _authService = authService ?? AuthService() {
    _lockedSub = _vault.onLocked.listen((_) {
      _stopShakeWatch();
      _covered = false;
      if (state == AccessState.open) {
        state = AccessState.locked;
        notifyListeners();
      }
    });
    _vault.onErasing = _eraseBegins;
    _init();
  }

  Future<void> _init() async {
    _vaultState = await _vault.state();
    _stateKnown = true;
    // Erased (Stage 4d): there is no PIN screen, so no lock settings or
    // counters to read, and the phone must hold nothing in the sealed
    // settings store, which a first read would create (its key file).
    if (isErased) {
      notifyListeners();
      return;
    }
    await reloadSettings();

    _failedAttempts = await _authService.getFailedAttempts();
    final lockoutEnd = await _authService.getLockoutEndTime();
    if (lockoutEnd != null) {
      final remaining = lockoutEnd.difference(DateTime.now()).inSeconds;
      if (remaining > 0) {
        _startLockoutCountdown(remaining);
      }
    }
    notifyListeners();
  }

  Future<void> reloadSettings() async {
    _autoLockOnSwitch = await _authService.getAutoLockOnSwitch();
    _inactivityTimeoutSeconds = await _authService.getInactivityTimeout();
    notifyListeners();
  }

  int _suppressAutoLock = 0;
  bool _backgrounded = false;

  bool get _shouldLockInBackground => _autoLockOnSwitch && _suppressAutoLock == 0;

  // ─── Left open ───────────────────────────────────────────
  //
  // A vault that stays open when the app is left has a limit all the same
  // (unless the user turned both locks off). While the phone is awake a
  // timer keeps it. But Dart's timers stand still while the phone sleeps or
  // Android has frozen the app, so on the way back Android says how long the
  // app was away, before anything is drawn (MainActivity.onStart).

  /// For a system screen the app opened itself (file picker, permission
  /// prompt), which the user may leave with Home instead of coming back.
  static const Duration _systemScreenLimit = Duration(minutes: 3);

  /// How long an open vault may stay open with the app away; null: no limit,
  /// or it locks as the app is left. Noted then: a picker's answer comes
  /// before the app is back. Noted also with no vault open: a PIN still
  /// being checked can open one.
  Duration? _awayLimit;

  Duration? _limitWhenLeft() {
    if (_shouldLockInBackground) return null;
    if (_autoLockOnSwitch) return _systemScreenLimit;
    if (_inactivityTimeoutSeconds <= 0) return null;
    final idle = Duration(seconds: _inactivityTimeoutSeconds);
    return _suppressAutoLock > 0 && idle < _systemScreenLimit ? _systemScreenLimit : idle;
  }

  Timer? _suppressedPauseTimer;

  /// The app was left since the PIN being checked was typed, in a way that
  /// would have locked an open vault.
  bool _leftMeanwhile = false;

  /// The check of a PIN was cut short: nothing opens, also if the app is back
  /// by then ([_endCheck]). By a lock that ends the process, or because the
  /// app was left. The last part: it was away already as the check began, or
  /// left for a system screen that has been answered since.
  bool get _cutShort => _ending || _leftMeanwhile || (_backgrounded && _shouldLockInBackground);

  void onAppPaused() {
    _backgrounded = true;
    if (_shouldLockInBackground) _leftMeanwhile = true;
    if (_endWhenLeft) _endNowLeft();
    final limit = _awayLimit = _limitWhenLeft();
    if (_shouldLockInBackground || _covered) {
      _lockOrCover();
    } else if (limit != null && _suppressAutoLock > 0 && state == AccessState.open) {
      // Without a system screen the inactivity timer runs on.
      _lockIfStillAwayAfter(limit);
    }
  }

  void _lockIfStillAwayAfter(Duration time) {
    _suppressedPauseTimer?.cancel();
    _suppressedPauseTimer = Timer(time, () {
      if (!_backgrounded || state != AccessState.open) return;
      if (_awayLimitHeldOff) {
        _lockIfStillAwayAfter(Duration(seconds: _inactivityTimeoutSeconds));
      } else {
        _lockOrCover();
      }
    });
  }

  /// With "Lock when I leave the app" off the limit is the inactivity lock's,
  /// and waits for what that waits for.
  bool get _awayLimitHeldOff => !_autoLockOnSwitch && _inactivityHeldOff;

  /// The app comes back to the screen [away] after it was left, by a clock
  /// that runs on while the phone sleeps. Nothing has been drawn yet, and
  /// [onAppResumed] may never follow: under the phone's lock screen, say,
  /// Android can stop the app again, and the time goes on counting.
  void onAppReturning(Duration away) {
    final limit = _awayLimit;
    if (limit == null || away < limit) return;
    // Nothing holds the limit off for a PIN still being checked.
    _leftMeanwhile = true;
    if (state != AccessState.open || _awayLimitHeldOff) return;
    _lockOrCover();
    // At once: onLocked comes some steps later.
    if (!_covered) clearVaultFromScreen();
  }

  /// Runs [op] (e.g. the system file picker, which backgrounds the app)
  /// without the vault auto-locking because of it, unless the user stays
  /// away longer than [_systemScreenLimit].
  Future<T> withoutAutoLock<T>(Future<T> Function() op) async {
    _suppressAutoLock++;
    try {
      return await op();
    } finally {
      _suppressAutoLock--;
    }
  }

  /// The vault a restore from the backup is running into.
  VaultSession? _restoringInto;

  bool get _restoring => _vault.isStillOpen(_restoringInto);

  /// While a restore runs: Android lets the app go on when it is left
  /// ([KeepRunning]). True until it says otherwise.
  bool _keptRunning = false;

  /// Runs [op], a restore from the backup into the open vault, to its end.
  /// What would lock the vault meanwhile and cut it off (the app is left,
  /// nobody touches it) puts the cover over it instead. If the cover is
  /// still over it at the end, the vault locks at once. A panic lock stops
  /// it, and so does leaving the app where Android would not let it go on.
  Future<T> whileRestoring<T>(Future<T> Function() op) async {
    final into = _restoringInto = _vault.session;
    _keptRunning = true;
    unawaited(_keep.start(_notKeptRunning).then((kept) {
      if (!kept) _notKeptRunning();
    }));
    try {
      return await _vault.whileBusy(op);
    } finally {
      if (identical(_restoringInto, into)) _restoringInto = null;
      if (_covered && _vault.isStillOpen(into)) {
        _lockUnderCover();
      } else {
        lockIfLeft();
      }
      // Locked, that is done once the vault has closed (_endAfterLock).
      if (_vault.isStillOpen(into)) unawaited(_keep.stop());
    }
  }

  /// Android refused, or its time limit is reached, or the user has
  /// restricted the app. Away from the screen it would soon be frozen, with
  /// the vault's keys in memory and no shake able to reach it: so the vault
  /// under the cover locks now, or else as soon as the app is left. What is
  /// back stays, and the restore can be started again.
  void _notKeptRunning() {
    _keptRunning = false;
    if (_covered && _backgrounded) {
      lockVault();
    } else {
      unawaited(_keep.stop());
    }
  }

  // ─── The cover over a restore ────────────────────────────
  //
  // Locking would cut a restore off, so while one runs the cover is put
  // over the open vault instead. To whoever holds the phone it is a locked
  // vault: the same cover, the same way in, the same PIN screen. But the
  // vault's keys stay in memory until the restore ends (THREAT_MODEL.md).

  /// The cover is over an open vault that a restore is running into.
  /// [state] is then what the lock screen shows, as for a locked vault.
  bool get isCovered => _covered;
  bool _covered = false;

  /// Whether the cover is drawn over the app's own screens (CoverLayer).
  /// From [isCovered] on until a PIN opens a vault: also when the vault
  /// under it has locked meanwhile, or whoever is looking at the cover
  /// would see it jump.
  bool get coverUp => _coverUp;
  bool _coverUp = false;

  void _lockOrCover() => _restoring && (_keptRunning || !_backgrounded) ? _cover() : lockVault();

  void _cover() {
    if (_covered) return;
    _covered = _coverUp = true;
    _inactivityTimer?.cancel();
    _suppressedPauseTimer?.cancel();
    if (_shakeSub == null) _startShakeWatch();
    state = AccessState.locked;
    unawaited(SecurityChannelService.setVaultOpen(false));
    notifyListeners();
  }

  Future<void> _uncover() async {
    await _authService.recordSuccess();
    if (!_covered) return;
    await SecurityChannelService.setVaultOpen(true);
    if (!_covered) return;
    if (_cutShort) return SecurityChannelService.setVaultOpen(false); // left just now
    _covered = _coverUp = false;
    state = AccessState.open;
    _vibrateSuccess();
    _resetInactivityTimer();
    notifyListeners();
  }

  /// The vault under the cover locked while the app was on screen: the
  /// process ends when the app is left. Ending it at once would start the
  /// app again before the eyes of whoever is looking at the cover.
  bool _endWhenLeft = false;

  /// The restore has ended: nothing keeps the vault open any more.
  void _lockUnderCover() {
    if (_backgrounded) return lockVault();
    _resetLockState(endProcess: false);
    _endWhenLeft = true;
    notifyListeners();
  }

  void _endNowLeft() {
    // Not while a PIN is being checked: the right one may still open the
    // vault. The way out of the check sees to it otherwise.
    if (state == AccessState.authenticating) return;
    _endWhenLeft = false;
    unawaited(_endAfterLock(_vault.lock()));
  }

  void onAppResumed() {
    // The app never prompts on resume: an unprompted dialog would give away
    // that this is not a regular app.
    _backgrounded = false;
    _awayLimit = null;
    _suppressedPauseTimer?.cancel();
    if (state == AccessState.open) _resetInactivityTimer();
  }

  // ─── Shake-to-lock ───────────────────────────────────────
  //
  // The motion sensor is read only while a vault is open. The cover app
  // never touches it, and a shake while locked does nothing at all (no
  // vibration, no state change) so it can't give the app away.

  void _startShakeWatch() {
    _stopShakeWatch();
    _shake.start();
    _shakeSub = _shake.onShake.listen((_) => triggerPanicLock());
  }

  void _stopShakeWatch() {
    _shakeSub?.cancel();
    _shakeSub = null;
    _shake.stop();
  }

  // ─── PIN ─────────────────────────────────────────────────

  /// The vault now open was opened with a PIN shorter than
  /// [PinPolicy.minLength]: the vault suggests a longer one (one line it
  /// can dismiss). In memory only; cleared by the next lock.
  bool shortPinSuggested = false;

  /// The last check failed because the phone's keystore did not answer (not
  /// a wrong PIN, not counted). The lock screen says so.
  bool keystoreTrouble = false;

  void dismissShortPinSuggestion() {
    shortPinSuggested = false;
    notifyListeners();
  }

  /// Checks [pin] (bytes from the app's keypad), and wipes it as soon as the
  /// vault has been tried with it.
  Future<bool> verifyPin(Uint8List pin) async {
    if (state == AccessState.lockout || state == AccessState.authenticating) {
      CryptoPrimitives.wipe(pin);
      return false;
    }
    // Busy before the first await, so a burst of submissions can't get
    // several guesses in flight at once.
    keystoreTrouble = false;
    state = AccessState.authenticating;
    _check = Completer<void>();
    _leftMeanwhile = false;
    // An earlier lock's end may still be to come (its vault is slow to
    // close): then this check is cut short from the start.
    _ending = _endDue;
    notifyListeners();
    // A lockout may have started since this was read last (PINs refused
    // inside the vault count too); honour it before checking anything.
    DateTime? lockoutEnd;
    try {
      lockoutEnd = await _authService.getLockoutEndTime();
    } catch (_) {
      // Unreadable lockout state: fall through to a normal check rather
      // than leaving the screen stuck "authenticating".
    }
    if (lockoutEnd != null) {
      CryptoPrimitives.wipe(pin);
      _pinDone();
      _startLockoutCountdown(max(1, lockoutEnd.difference(DateTime.now()).inSeconds));
      return false;
    }

    final short = pin.length < PinPolicy.minLength;
    VaultSession? session;
    try {
      try {
        // Only looked up, too, where nothing may open ([_ending]).
        final opens = _covered || _endWhenLeft || _ending ? await _vault.whatOpens(pin) : null;
        // The restore may have ended, and its vault locked: then that
        // vault's PIN is tried as at any lock screen.
        if (opens != null &&
            opens != PinOpens.none &&
            (_cutShort || !(_endWhenLeft && opens == PinOpens.same))) {
          return await _endCheck(() => _openUnderCover(opens));
        }
        session = opens == PinOpens.none ? null : await _vault.unlockWithPin(pin);
      } finally {
        CryptoPrimitives.wipe(pin);
      }
      if (session != null) {
        await _authService.recordSuccess();
        return await _endCheck(() async {
          shortPinSuggested = short;
          _onSuccessfulUnlock();
          return true;
        });
      }
    } on PhoneErasedException {
      // The duress PIN (Stage 4d): everything was erased. No failed attempt
      // is counted (nothing is written for the lock screen any more), no
      // vibration: the app goes back to its cover the way it does at every
      // lock, and its process ends.
      _onErased();
      return _endCheck(() async => false);
    } on KeystoreUnavailableException {
      // Not a wrong PIN: the phone's keystore failed. Counting it would let
      // a flaky keystore lock the owner out of a vault it can't even test.
      keystoreTrouble = true;
      return _endCheck(() async {
        state = AccessState.locked;
        notifyListeners();
        return false;
      });
    } catch (_) {
      // Anything else (a damaged or missing vault file) counts as a failed
      // attempt, as before. A vault that this PIN has opened does not stay
      // open behind the lock screen. (One under the cover it has not opened.)
      if (session != null) await _vault.lock().catchError((Object _) {});
    }
    try {
      _failedAttempts = await _authService.recordFailure();
    } catch (_) {
      await _endCheck(_notOpened);
      rethrow;
    }
    return _endCheck(_onFailedAttempt, wrong: true);
  }

  /// The one way out of a check, once the PIN has done what it does in any
  /// case ([_check]): a duress PIN has erased, a [wrong] one is counted.
  /// [show] is the rest: what is seen and felt of it. Cut short, every PIN
  /// ends alike instead, with nothing of the kind, or whoever looks on could
  /// tell a right one from a wrong one.
  Future<bool> _endCheck(Future<bool> Function() show, {bool wrong = false}) async {
    final lockoutDue = wrong && _failedAttempts >= maxFailedAttempts;
    // Said before anything here ends the process: that waits for it.
    if (!lockoutDue) _pinDone();
    // Nothing is waited for between this and an open vault.
    if (!_cutShort) return show();
    int? lockout;
    try {
      if (lockoutDue) {
        // Kept before the process ends, as in [registerRefusedPin].
        lockout = await _authService.beginLockout();
        _failedAttempts = 0;
        await _authService.setFailedAttempts(0);
      }
    } finally {
      _pinDone();
      if (lockout != null) {
        _startLockoutCountdown(lockout);
      } else if (state == AccessState.authenticating) {
        state = AccessState.locked;
        notifyListeners();
      }
      // The cover over a restore stays, and the restore goes on. Otherwise
      // what the PIN has opened closes, and the process ends: under the cover
      // only once the app is left ([_endWhenLeft]), or by the lock that cut
      // the check short.
      if (!_covered) {
        final ends = _ending || _backgrounded || !_endWhenLeft;
        if (ends) {
          _endWhenLeft = false;
          // As a vault that locks does, and an erase: the lock screen goes
          // too, whatever was typed on it.
          coverRoutes.removeVaultScreens();
          clearVaultFromScreen();
        }
        // Until that is asked for, nothing opens again ([_endDue]).
        if (!_ending) await _endAfterLock(_vault.lock(), endProcess: ends);
      }
    }
    return false;
  }

  /// A PIN that opens a vault, typed on the cover over a restore, or over
  /// one that has ended there.
  Future<bool> _openUnderCover(PinOpens opens) async {
    if (opens == PinOpens.other) {
      // A decoy's, say. Two vaults are never in one process: this one closes
      // now, and the restore into it ends. The process does too, with what
      // Dart could not wipe, and the new one asks for the PIN again.
      if (_covered) {
        await _resetLockState(askPin: true);
      } else if (_endWhenLeft) {
        _endWhenLeft = false;
        await _endAfterLock(_vault.lock(), askPin: true);
      }
      return _notOpened();
    }
    if (_covered) {
      await _uncover();
      if (state == AccessState.open) return true;
    }
    // Otherwise a panic lock came, or the app was left just now: nothing
    // opens.
    return _endCheck(_notOpened);
  }

  // ─── Erasing (Stage 4d) ──────────────────────────────────

  /// "Erase everything on this phone", from inside the vault (after its PIN
  /// was typed again): the vault closes, everything is erased, and the app
  /// goes back to its cover as at a lock.
  Future<void> eraseEverything() async {
    _inactivityTimer?.cancel();
    _suppressedPauseTimer?.cancel();
    _stopShakeWatch();
    try {
      await _vault.eraseEverything();
    } catch (_) {
      // See VaultService.unlockWithPin: the eraser's flag finishes it at
      // the next start.
    }
    _onErased();
  }

  void _onErased() {
    shortPinSuggested = false;
    _covered = false;
    coverRoutes.removeVaultScreens();
    _vaultState = InstallState.cleared;
    state = AccessState.locked;
    _lockoutTimer?.cancel();
    clearVaultFromScreen();
    notifyListeners();
    // Unless a lock does that already, and only waits for this.
    if (!_ending) unawaited(_endAfterLock(Future.value()));
  }

  // ─── Unlock Success / Failure ────────────────────────────

  void _onSuccessfulUnlock({bool announce = true}) {
    state = AccessState.open;
    _coverUp = _endWhenLeft = false;
    _vibrateSuccess();
    _resetInactivityTimer();
    _startShakeWatch();
    notifyListeners();
    if (announce && !_unlockEventController.isClosed) {
      _unlockEventController.add(null);
    }
  }

  /// A PIN typed inside the open vault was refused: it is not this vault's,
  /// or, as a new one, it is taken (or unusable). Either tells whoever tried
  /// it something, so it costs the same as a wrong PIN at the lock screen and
  /// counts together with those. The [maxFailedAttempts]th locks the vault,
  /// as any lock does (what is running in it is cut off, a restore too), and
  /// the lockout runs. The one place for it: whatever asks for a PIN inside
  /// the vault comes here when it refuses one.
  Future<void> registerRefusedPin() async {
    _failedAttempts = await _authService.recordFailure();
    if (_failedAttempts < maxFailedAttempts) return;
    int? seconds;
    try {
      // Kept before the lock, which ends the process.
      seconds = await _authService.beginLockout();
      _failedAttempts = 0;
      await _authService.setFailedAttempts(0);
    } finally {
      lockVault();
      if (seconds != null) _startLockoutCountdown(seconds);
    }
  }

  /// A wrong PIN, counted by now.
  Future<bool> _onFailedAttempt() async {
    try {
      _vibrateError();

      if (_failedAttempts >= maxFailedAttempts) {
        final int seconds;
        try {
          seconds = await _authService.beginLockout();
        } finally {
          _pinDone();
        }
        _startLockoutCountdown(seconds);
      } else {
        state = AccessState.failed;
        notifyListeners();
        await Future.delayed(const Duration(milliseconds: 2000));
        if (state == AccessState.failed) {
          state = AccessState.locked;
          notifyListeners();
        }
      }
    } finally {
      await _notOpened();
    }
    return false;
  }

  Future<bool> _notOpened() async {
    // The next PIN was typed while this one was still shown as refused: the
    // rest is for that check, which is not over.
    if (_check != null) return false;
    if (state == AccessState.authenticating) {
      state = AccessState.locked;
      notifyListeners();
    }
    if (_endWhenLeft && _backgrounded) _endNowLeft();
    return false;
  }

  // ─── Locking ─────────────────────────────────────────────

  /// Instant lock (hard shake, or the panic button): keys wiped from memory.
  /// Does nothing unless a vault is open. With the cover over it, nothing
  /// shows and the phone doesn't vibrate.
  void triggerPanicLock() {
    if (_covered) return lockVault();
    if (state != AccessState.open) return;
    _resetLockState();
    state = AccessState.quickLocked;
    _vibratePanic();
    notifyListeners();

    Future.delayed(const Duration(milliseconds: 600), () {
      if (state == AccessState.quickLocked) {
        state = AccessState.locked;
        notifyListeners();
      }
    });
  }

  void lockVault() {
    _resetLockState();
    if (state == AccessState.open || state == AccessState.quickLocked) {
      state = AccessState.locked;
    }
    notifyListeners();
  }

  final List<VoidCallback> _beforeLock = [];

  /// Editors register here to save unsaved text when the vault locks. A
  /// callback that starts a vault write synchronously gets it in before the
  /// session closes (close waits for queued writes).
  void addBeforeLock(VoidCallback cb) => _beforeLock.add(cb);
  void removeBeforeLock(VoidCallback cb) => _beforeLock.remove(cb);

  /// Completes once the vault has closed and the end of the process was
  /// asked for ([endProcess]).
  Future<void> _resetLockState({bool endProcess = true, bool askPin = false}) async {
    shortPinSuggested = false;
    _covered = false;
    _inactivityTimer?.cancel();
    _suppressedPauseTimer?.cancel();
    _stopShakeWatch();
    final wasOpen = _vault.isUnlocked;
    if (wasOpen) {
      for (final cb in List.of(_beforeLock)) {
        try {
          cb();
        } catch (_) {}
      }
    }
    final locking = _vault.lock();
    // A vault was open: once it has closed (saves landed, long copies
    // stopped and cleaned up), the process ends, taking with it whatever of
    // the vault Dart could not wipe. Locking with no vault open (the cover
    // going to the background) leaves the process alone.
    if (wasOpen) return _endAfterLock(locking, endProcess: endProcess, askPin: askPin);
  }

  /// A lock ends the process, or has asked for that since the PIN being
  /// checked was typed. Not to be asked for twice.
  bool _ending = false;

  /// That end is still to come: the vault is closing, or a PIN is still being
  /// checked. Then a PIN typed only now opens nothing either.
  bool _endDue = false;

  /// The PIN being checked, until it has done its work whatever else goes on:
  /// a duress PIN has erased, the stop code has stopped the upload, a wrong
  /// PIN is counted and its lockout kept. The process does not end before.
  Completer<void>? _check;
  Timer? _checkLimit;

  /// The longest that is waited for, so that a check stuck in the keystore
  /// can't keep the process alive. A check is Argon2id (64 MiB, 3 passes) and
  /// then hardware rounds chosen for about a second, but at least 8
  /// ([HardwareCost]): several seconds where a round is slow. Measured only
  /// on an emulator so far (0.75 to 1.2 s for the rounds), so this is several
  /// times what a slow phone should need. The keys are wiped by then; what is
  /// left is what Dart could not wipe.
  static const Duration _checkWait = Duration(seconds: 10);

  /// An erase is not cut off by what the check before it took: as long again
  /// from here. (Its flag is written first; the next start finishes it.)
  void _eraseBegins() {
    if (_check == null) return;
    _checkLimit?.cancel();
    _checkLimit = Timer(_checkWait, _pinDone);
  }

  /// The process need not wait for the PIN being checked (any longer).
  void _pinDone() {
    _checkLimit?.cancel();
    _checkLimit = null;
    _check?.complete();
    _check = null;
  }

  /// [askPin]: the app comes back at the PIN screen, not at the cover. Said
  /// right before the end it belongs to, so that no other lock leads there.
  Future<void> _endAfterLock(Future<void> locking, {bool endProcess = true, bool askPin = false}) async {
    if (endProcess) _ending = _endDue = true;
    try {
      await locking;
    } catch (_) {}
    final check = _check;
    if (endProcess && check != null) {
      // Where Android has let go of the app by itself, it ends the process
      // within three seconds unless it hears that the vault is seen to.
      if (!_keptRunning) unawaited(_keep.stop());
      _checkLimit ??= Timer(_checkWait, _pinDone);
      await check.future;
    }
    if (askPin) await SecurityChannelService.askPinAfterEnd();
    try {
      if (endProcess) await _afterLock();
    } catch (_) {}
    if (endProcess) _endDue = false;
    // Only now: from here on Android may stop the app at any moment.
    await _keep.stop();
  }

  // ─── Lockout Handling ────────────────────────────────────

  void _startLockoutCountdown(int seconds) {
    state = AccessState.lockout;
    _lockoutRemaining = seconds;
    notifyListeners();

    _lockoutTimer?.cancel();
    _lockoutTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
      _lockoutRemaining--;
      if (_lockoutRemaining <= 0) {
        timer.cancel();
        _lockoutTimer = null;
        _failedAttempts = 0;
        await _authService.clearLockout();
        state = AccessState.locked;
        notifyListeners();
      } else {
        notifyListeners();
      }
    });
  }

  // ─── Inactivity Auto-Lock ────────────────────────────────

  /// Replaced in tests.
  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  DateTime? _inactivityHold;

  /// Holds off the inactivity lock (not the app-switch lock) while [op]
  /// runs, for at most 10 minutes: for screens the user reads or copies
  /// from without touching it, like the recovery code.
  Future<T> holdingInactivityLock<T>(Future<T> Function() op) async {
    _inactivityHold = now();
    try {
      return await op();
    } finally {
      _inactivityHold = null;
      if (state == AccessState.open) _resetInactivityTimer();
    }
  }

  void onUserActivity() {
    if (state == AccessState.open) {
      _resetInactivityTimer();
    }
  }

  /// Something of the vault goes on by itself: a video is being filmed,
  /// sound recorded. That is use of the vault only while the app is in front.
  /// Once it is left, or the screen is off, the idle time counts as ever.
  void onOngoingUse() {
    if (!_backgrounded) onUserActivity();
  }

  /// Don't cut off an import, an export, or the user copying a recovery code
  /// onto paper. A restore goes on under the cover.
  bool get _inactivityHeldOff {
    final hold = _inactivityHold;
    return (_vault.isBusy && !_restoring) || (hold != null && now().difference(hold) < const Duration(minutes: 10));
  }

  void _resetInactivityTimer() {
    _inactivityTimer?.cancel();
    if (_inactivityTimeoutSeconds <= 0) return;

    _inactivityTimer = Timer(Duration(seconds: _inactivityTimeoutSeconds), () {
      if (state != AccessState.open) return;
      if (_inactivityHeldOff || _suppressAutoLock > 0) {
        // Nor the user picking files; left there, [_awayLimit] applies.
        _resetInactivityTimer();
      } else {
        _lockOrCover();
      }
    });
  }

  // ─── Setup Callback ──────────────────────────────────────

  /// For the end of work that goes on when the app is left (a vault being
  /// made, moved in or restored): locks, as leaving the app would have done,
  /// if the app is still away. A screen of the system that the app opened
  /// itself ([withoutAutoLock]) does not count.
  void lockIfLeft() {
    if (_backgrounded && _shouldLockInBackground && _vault.isUnlocked) _lockOrCover();
  }

  /// Called when setup has created the vault. The new vault is left
  /// unlocked; the setup screen navigates into it itself. If the app has
  /// been left meanwhile, the vault is locked ([lockIfLeft]), or covered if
  /// a restore into it has begun.
  Future<void> onSetupComplete() async {
    _vaultState = InstallState.setUp;
    _stateKnown = true;
    lockIfLeft();
    await _authService.recordSuccess();
    if (_vault.isUnlocked && !_covered) {
      _onSuccessfulUnlock(announce: false);
    } else {
      notifyListeners();
    }
  }

  // ─── Haptics ─────────────────────────────────────────────

  void _vibrateSuccess() => _vibrate(const [0, 60, 40, 80]);
  void _vibrateError() => _vibrate(const [0, 80, 50, 80, 50, 80]);
  void _vibratePanic() => _vibrate(const [0, 150, 80, 200]);

  static void _vibratePhone(List<int> pattern) async {
    try {
      if (await Vibration.hasVibrator()) {
        Vibration.vibrate(pattern: pattern);
      }
    } catch (_) {}
  }

  @override
  void notifyListeners() {
    // Timers and lock events can land after dispose (e.g. app teardown).
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _lockedSub?.cancel();
    _stopShakeWatch();
    _shake.dispose();
    _lockoutTimer?.cancel();
    _inactivityTimer?.cancel();
    _suppressedPauseTimer?.cancel();
    _checkLimit?.cancel();
    _unlockEventController.close();
    super.dispose();
  }
}
