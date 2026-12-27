import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../config/features.dart';

/// What the system says about this phone, for the "This phone" panel.
class PhoneFacts {
  final bool screenLock;

  /// Where the vault's hardware key lives: strongbox, tee, software,
  /// secure (secure hardware of unknown kind), unknown, or none (not made).
  final String keyLevel;

  /// Android 15 or later: the key works only while the phone is unlocked.
  final bool unlockedOnly;
  final List<String> accessibility;
  final String? keyboard;

  /// Whether the keyboard came with the phone (null: can't tell).
  final bool? keyboardIsSystem;
  final String release;
  final int sdk;
  final String patch;

  const PhoneFacts({
    required this.screenLock,
    required this.keyLevel,
    required this.unlockedOnly,
    required this.accessibility,
    required this.keyboard,
    required this.keyboardIsSystem,
    required this.release,
    required this.sdk,
    required this.patch,
  });

  factory PhoneFacts.fromMap(Map<String, Object?> m) {
    final kb = (m['keyboard'] as Map?)?.cast<String, Object?>() ?? const {};
    return PhoneFacts(
      screenLock: m['screenLock'] == true,
      keyLevel: (m['keyLevel'] as String?) ?? 'unknown',
      unlockedOnly: m[Tx.unlockedonly] == true,
      accessibility: [for (final a in (m['accessibility'] as List? ?? const [])) '$a'],
      keyboard: kb['name'] as String?,
      keyboardIsSystem: kb['system'] as bool?,
      release: (m['release'] as String?) ?? '',
      sdk: (m['sdk'] as num?)?.toInt() ?? 0,
      patch: (m['patch'] as String?) ?? '',
    );
  }
}

/// Controls Android's FLAG_SECURE (no screenshots, blank in recent apps).
///
/// Protection is driven by *state*, not by which widgets happen to be alive:
///
/// * it is on whenever a vault is unlocked ([setVaultOpen], called by
///   VaultService on unlock/lock), so no vault screen can switch it off by
///   closing (e.g. leaving the file viewer while the vault list is showing);
/// * screens that show vault UI while the vault is still *locked* (the lock
///   screen) additionally hold it with `setSecureFlag(true/false)`.
///
/// The cover app itself never sets it, so it behaves like a normal app.
class SecurityChannelService {
  static const MethodChannel _channel = MethodChannel('app.media/window');

  static int _holders = 0;
  static bool _vaultOpen = false;
  static bool? _applied;

  @visibleForTesting
  static int get holders => _holders;

  /// Whether the window is currently protected.
  static bool get isSecure => _vaultOpen || _holders > 0;

  /// Called by VaultService whenever a session opens or closes.
  ///
  /// On close, the window stays protected until a frame has been drawn
  /// without the vault: the app may be in the background (no frames), and
  /// the next frame shown on wake, or the recent-apps snapshot, must not
  /// be an unprotected picture of the vault.
  static Future<void> setVaultOpen(bool open) async {
    _vaultOpen = open;
    if (open) {
      await _apply();
      return;
    }
    try {
      final binding = WidgetsBinding.instance;
      // After the first frame, wait a little longer: a screen that was
      // already closing when the app went to the background finishes its
      // exit animation (up to ~300 ms) over the cover app on wake.
      binding.addPostFrameCallback((_) {
        Future<void>.delayed(const Duration(milliseconds: 700), () {
          if (!_vaultOpen) _apply();
        });
      });
      binding.scheduleFrame();
    } catch (_) {
      await _apply(); // no Flutter binding (plain unit tests)
    }
  }

  /// `true` acquires a hold, `false` releases one (lock screen).
  static Future<void> setSecureFlag(bool hold) async {
    _holders = hold ? _holders + 1 : (_holders > 0 ? _holders - 1 : 0);
    await _apply();
  }

  /// Drops every screen hold (the cover screen is showing again). Does not
  /// affect protection for an unlocked vault.
  static Future<void> clearAll() async {
    _holders = 0;
    await _apply();
  }

  /// Milliseconds since boot and the boot count, which, unlike the wall
  /// clock, can't be changed from Settings. Null where unavailable.
  static Future<({int elapsed, int boot})?> monotonicClock() async {
    if (!Platform.isAndroid) return null;
    try {
      final m = await _channel.invokeMapMethod<String, Object?>('clock');
      if (m == null) return null;
      return (elapsed: (m['elapsed'] as num).toInt(), boot: (m['boot'] as num).toInt());
    } catch (_) {
      return null;
    }
  }

  /// Whether [settingsOnDisk] asks Android; null: if this is Android.
  @visibleForTesting
  static bool? debugAndroid;

  /// Everything written to the app's sealed settings so far is on disk once
  /// this completes. Android puts a write there up to 100 ms after it said
  /// that it was done, and a process that ends before that takes it along.
  /// Never fails, and waits two seconds at most: without an answer by then
  /// it is as if nobody had asked.
  static Future<void> settingsOnDisk() async {
    if (!(debugAndroid ?? Platform.isAndroid)) return;
    try {
      await _channel.invokeMethod<void>('settingsOnDisk').timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  /// [returning]: Android brings the app back to the screen, this long after
  /// it was left, by a clock that runs on while the phone sleeps (Dart's
  /// timers don't). Said before the app hears that it is coming back, and so
  /// before a frame. Null: nobody listens any more.
  static void listenForReturn(void Function(Duration away)? returning) {
    _channel.setMethodCallHandler(returning == null
        ? null
        : (call) async {
            if (call.method == 'away') returning(Duration(milliseconds: call.arguments as int));
          });
  }

  /// Ends the app's main process, once a vault has been locked.
  ///
  /// Locking wipes the keys Dart holds as bytes, but not every copy can be
  /// reached from Dart: text (a typed PIN, a note, settings decoded from the
  /// vault's index) can't be overwritten, and freed memory keeps what it
  /// held until it is reused. Ending the process takes all of it.
  ///
  /// Waits (briefly) for a frame without the vault to be drawn first, so
  /// the cover is what was last on screen. On screen, Android shows the
  /// launch screen for a moment and the app starts again at the cover; off
  /// screen it simply starts afresh when next opened. The hidden recorder
  /// runs in a process of its own and keeps going.
  static Future<void> endProcessAfterLock() async {
    if (!Platform.isAndroid || !Features.endProcessOnLock) return;
    try {
      // No frames are drawn while the app is in the background: don't wait.
      await WidgetsBinding.instance.endOfFrame.timeout(const Duration(milliseconds: 300));
    } catch (_) {}
    try {
      await _channel.invokeMethod('endProcess');
    } catch (e) {
      debugPrint('SecurityChannelService error: $e');
    }
  }

  /// Right before [endProcessAfterLock]: if the app is on screen, it comes
  /// back at the PIN screen instead of the cover.
  static Future<void> askPinAfterEnd() {
    pinsAsked++;
    return _tell('comeBackAt');
  }

  @visibleForTesting
  static int pinsAsked = 0;

  /// Whether this process is the one [askPinAfterEnd] asked for. True once.
  static Future<bool> startsAtPin() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('cameBackAt') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Leaves the app as Home does, without closing it.
  static Future<void> leaveApp() => _tell('leave');

  static Future<void> _tell(String method) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod(method);
    } catch (e) {
      debugPrint('SecurityChannelService error: $e');
    }
  }

  /// Asks Android (13 and later) to allow this app's notifications: for
  /// the opt-in notice about erase orders. Nothing to ask elsewhere.
  static Future<void> askNotifications() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('askNotifications');
    } catch (_) {}
  }

  /// What the "This phone" panel shows, read from the system now (see
  /// PhoneInfo.kt). Null where unavailable (not Android).
  static Future<PhoneFacts?> phoneInfo() async {
    if (!Platform.isAndroid) return null;
    final m = await _channel.invokeMapMethod<String, Object?>('phoneInfo');
    return m == null ? null : PhoneFacts.fromMap(m);
  }

  /// Keeps the screen on while a video plays. Audio doesn't: when the
  /// screen goes off the app is backgrounded, the vault locks and playback
  /// stops, which is the point.
  /// Free space on the phone's internal storage, in bytes; null if unknown.
  /// Android counts in what it would delete of other apps' caches.
  static Future<int?> freeBytes() async {
    try {
      final m = await _channel.invokeMapMethod<String, Object?>('storageStats');
      return (m?['free'] as num?)?.toInt();
    } catch (_) {
      return null;
    }
  }

  /// What this app can write there right now, in bytes; null if unknown.
  static Future<int?> usableBytes() async {
    try {
      final m = await _channel.invokeMapMethod<String, Object?>('storageStats');
      return (m?['usable'] as num?)?.toInt();
    } catch (_) {
      return null;
    }
  }

  static Future<void> setKeepScreenOn(bool on) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('setKeepScreenOn', {'on': on});
    } catch (e) {
      debugPrint('SecurityChannelService error: $e');
    }
  }

  static Future<void> _apply() async {
    final enable = isSecure;
    if (_applied == enable) return;
    _applied = enable;
    if (!Platform.isAndroid) return;
    if (!Features.secureWindow) return;
    try {
      await _channel.invokeMethod('setSecureFlag', {'enable': enable});
    } catch (e) {
      debugPrint('SecurityChannelService error: $e');
    }
  }
}
