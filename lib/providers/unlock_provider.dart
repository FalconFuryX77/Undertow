import 'dart:async';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:vibration/vibration.dart';
import '../models/vault_state.dart';
import '../navigation/vault_routes.dart' show clearVaultFromScreen;
import '../services/auth_service.dart';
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

  /// Run after every lock of an open vault, once it has closed: ends the
  /// app's main process (see [SecurityChannelService.endProcessAfterLock]).
  /// Replaced in tests.
  final Future<void> Function() _afterLock;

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
  }) : _vault = vaultService,
       _afterLock = afterLock ?? SecurityChannelService.endProcessAfterLock,
       _shake = shakeDetector ?? ShakeDetector(),
       _authService = authService ?? AuthService() {
    _lockedSub = _vault.onLocked.listen((_) {
      _stopShakeWatch();
      if (state == AccessState.open) {
        state = AccessState.locked;
        notifyListeners();
      }
    });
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

  bool get _shouldLockInBackground => _autoLockOnSwitch && _suppressAutoLock == 0 && !_restoring;

  Timer? _suppressedPauseTimer;

  void onAppPaused() {
    _backgrounded = true;
    if (_shouldLockInBackground) {
      lockVault();
    } else if (_autoLockOnSwitch && _suppressAutoLock > 0 && state == AccessState.open) {
      // A system screen (file picker, permission prompt) is up. If the user
      // leaves it with Home instead of coming back, the vault must not stay
      // open in the background indefinitely.
      _suppressedPauseTimer?.cancel();
      _suppressedPauseTimer = Timer(const Duration(minutes: 3), () {
        if (_backgrounded && state == AccessState.open) lockVault();
      });
    }
  }

  /// Runs [op] (e.g. the system file picker, which backgrounds the app)
  /// without the vault auto-locking because of it.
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

  /// Runs [op], a restore from the backup into the open vault, to its end
  /// even if the app is left, which would otherwise lock the vault and cut
  /// it off. If the app is still away then, the vault is locked at once. A
  /// panic lock stops it.
  Future<T> whileRestoring<T>(Future<T> Function() op) async {
    final into = _restoringInto = _vault.session;
    try {
      return await _vault.whileBusy(op);
    } finally {
      if (identical(_restoringInto, into)) _restoringInto = null;
      lockIfLeft();
    }
  }

  void onAppResumed() {
    // The app never prompts on resume: an unprompted dialog would give away
    // that this is not a regular app.
    _backgrounded = false;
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
    notifyListeners();
    // A lockout may have started while a vault was open (refused PIN
    // changes count too); honour it before checking anything.
    DateTime? lockoutEnd;
    try {
      lockoutEnd = await _authService.getLockoutEndTime();
    } catch (_) {
      // Unreadable lockout state: fall through to a normal check rather
      // than leaving the screen stuck "authenticating".
    }
    if (lockoutEnd != null) {
      CryptoPrimitives.wipe(pin);
      _startLockoutCountdown(max(1, lockoutEnd.difference(DateTime.now()).inSeconds));
      return false;
    }

    final short = pin.length < PinPolicy.minLength;
    try {
      final VaultSession? session;
      try {
        session = await _vault.unlockWithPin(pin);
      } finally {
        CryptoPrimitives.wipe(pin);
      }
      if (session != null) {
        if (_backgrounded && _shouldLockInBackground) {
          // The app was sent to the background while the PIN was being
          // checked. Don't leave a vault open behind the user's back.
          await _vault.lock();
          state = AccessState.locked;
          notifyListeners();
          unawaited(_endAfterLock(Future.value()));
          return false;
        }
        shortPinSuggested = short;
        await _onSuccessfulUnlock();
        return true;
      }
    } on PhoneErasedException {
      // The duress PIN (Stage 4d): everything was erased. No failed attempt
      // is counted (nothing is written for the lock screen any more), no
      // vibration: the app goes back to its cover the way it does at every
      // lock, and its process ends.
      _onErased();
      return false;
    } on KeystoreUnavailableException {
      // Not a wrong PIN: the phone's keystore failed. Counting it would let
      // a flaky keystore lock the owner out of a vault it can't even test.
      keystoreTrouble = true;
      state = AccessState.locked;
      notifyListeners();
      return false;
    } catch (_) {
      // Anything else (a damaged or missing vault file) counts as a failed
      // attempt, as before.
    }
    try {
      await _onFailedAttempt();
    } finally {
      if (state == AccessState.authenticating) {
        state = AccessState.locked;
        notifyListeners();
      }
    }
    return false;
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
    _vaultState = InstallState.cleared;
    state = AccessState.locked;
    _lockoutTimer?.cancel();
    clearVaultFromScreen();
    notifyListeners();
    unawaited(_endAfterLock(Future.value()));
  }

  // ─── Unlock Success / Failure ────────────────────────────

  Future<void> _onSuccessfulUnlock({bool announce = true}) async {
    await _authService.recordSuccess();
    state = AccessState.open;
    _vibrateSuccess();
    _resetInactivityTimer();
    _startShakeWatch();
    notifyListeners();
    if (announce && !_unlockEventController.isClosed) {
      _unlockEventController.add(null);
    }
  }

  /// A PIN change refused because the PIN is taken (or unusable) tells
  /// whoever tried it something, so it costs the same as a wrong PIN at the
  /// lock screen. The current screen is left alone; a lockout it starts
  /// applies to the next unlock.
  Future<void> registerRefusedPin() async {
    _failedAttempts = await _authService.recordFailure();
    if (_failedAttempts >= maxFailedAttempts) {
      await _authService.beginLockout();
      _failedAttempts = 0;
      await _authService.setFailedAttempts(0);
    }
  }

  Future<void> _onFailedAttempt() async {
    _failedAttempts = await _authService.recordFailure();
    _vibrateError();

    if (_failedAttempts >= maxFailedAttempts) {
      final seconds = await _authService.beginLockout();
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
  }

  // ─── Locking ─────────────────────────────────────────────

  /// Instant lock (hard shake, or the panic button): keys wiped from memory.
  /// Does nothing unless a vault is open.
  void triggerPanicLock() {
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

  void _resetLockState() {
    shortPinSuggested = false;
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
    if (wasOpen) unawaited(_endAfterLock(locking));
  }

  Future<void> _endAfterLock(Future<void> locking) async {
    try {
      await locking;
    } catch (_) {}
    try {
      await _afterLock();
    } catch (_) {}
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

  DateTime? _inactivityHold;

  /// Holds off the inactivity lock (not the app-switch lock) while [op]
  /// runs, for at most 10 minutes: for screens the user reads or copies
  /// from without touching it, like the recovery code.
  Future<T> holdingInactivityLock<T>(Future<T> Function() op) async {
    _inactivityHold = DateTime.now();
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

  void _resetInactivityTimer() {
    _inactivityTimer?.cancel();
    if (_inactivityTimeoutSeconds <= 0) return;

    _inactivityTimer = Timer(Duration(seconds: _inactivityTimeoutSeconds), () {
      if (state != AccessState.open) return;
      final held = _inactivityHold != null &&
          DateTime.now().difference(_inactivityHold!) < const Duration(minutes: 10);
      if (_vault.isBusy || _suppressAutoLock > 0 || held) {
        // Don't cut off an import, an export, the user picking files, or
        // the user copying a recovery code onto paper.
        _resetInactivityTimer();
      } else {
        lockVault();
      }
    });
  }

  // ─── Setup Callback ──────────────────────────────────────

  /// For the end of work that goes on when the app is left (a vault being
  /// made, moved in or restored): locks, as leaving the app would have done,
  /// if the app is still away. A screen of the system that the app opened
  /// itself ([withoutAutoLock]) does not count, and a restore ends first
  /// ([whileRestoring]).
  void lockIfLeft() {
    if (_backgrounded && _shouldLockInBackground && _vault.isUnlocked) lockVault();
  }

  /// Called when setup has created the vault. The new vault is left
  /// unlocked; the setup screen navigates into it itself. If the app has
  /// been left meanwhile, the vault is locked ([lockIfLeft]).
  Future<void> onSetupComplete() async {
    _vaultState = InstallState.setUp;
    _stateKnown = true;
    lockIfLeft();
    if (_vault.isUnlocked) {
      await _onSuccessfulUnlock(announce: false);
    } else {
      notifyListeners();
    }
  }

  // ─── Haptics ─────────────────────────────────────────────

  void _vibrateSuccess() async {
    try {
      if (await Vibration.hasVibrator()) {
        Vibration.vibrate(pattern: [0, 60, 40, 80]);
      }
    } catch (_) {}
  }

  void _vibrateError() async {
    try {
      if (await Vibration.hasVibrator()) {
        Vibration.vibrate(pattern: [0, 80, 50, 80, 50, 80]);
      }
    } catch (_) {}
  }

  void _vibratePanic() async {
    try {
      if (await Vibration.hasVibrator()) {
        Vibration.vibrate(pattern: [0, 150, 80, 200]);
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
    _unlockEventController.close();
    super.dispose();
  }
}
