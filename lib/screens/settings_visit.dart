import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/vault_state.dart';
import '../providers/unlock_provider.dart';
import 'pin_dialogs.dart';

/// Whether a setting may be changed on the screen of [context]. The one
/// place that decides it, for every setting about getting into the vault,
/// locking it, or what happens to its data: tightening as well as loosening,
/// and the same in every vault. Asks for the PIN, once for each [visit] to
/// Settings; a screen opened without one asks every time. Looking at the
/// settings asks nothing: this is called when one is about to change, before
/// anything of it is stored or shown.
///
/// test/settings_pin_code_test.dart reads the code for settings that go
/// round it.
Future<bool> mayChangeSetting(BuildContext context, [SettingsVisit? visit]) {
  visit ??= context.read<SettingsVisit?>();
  return visit == null ? typedOwnPin(context) : visit._mayChange(context);
}

/// One visit to Settings, from opening it to leaving it. It remembers that
/// the PIN was typed (never the PIN) until the vault locks, the cover comes
/// over it, the app is left or the phone's screen goes off, or nobody has
/// touched the screen for [quiet].
class SettingsVisit with WidgetsBindingObserver {
  static const Duration quiet = Duration(minutes: 2);

  /// Replaced in tests.
  @visibleForTesting
  static DateTime Function() now = DateTime.now;

  final UnlockProvider _unlock;

  /// The last touch since the PIN was typed. Null: not typed, or forgotten.
  DateTime? _touched;

  /// Counts what makes the visit forget, so that a PIN still being checked
  /// at that moment isn't remembered after it.
  int _forgets = 0;

  SettingsVisit(this._unlock) {
    _unlock.addListener(_onUnlock);
    WidgetsBinding.instance
      ..addObserver(this)
      ..pointerRouter.addGlobalRoute(_onPointer);
  }

  void dispose() {
    _forget();
    _unlock.removeListener(_onUnlock);
    WidgetsBinding.instance
      ..removeObserver(this)
      ..pointerRouter.removeGlobalRoute(_onPointer);
  }

  void _forget() {
    _touched = null;
    _forgets++;
  }

  void _onUnlock() {
    if (_unlock.state != AccessState.open) _forget();
  }

  /// With "Lock when I leave the app" off the vault stays open then. The
  /// app can't tell the screen going off from being left, and needn't.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) _forget();
  }

  void _onPointer(PointerEvent _) {
    if (_known) _touched = now();
  }

  /// By the clock, not a timer: a timer stands still while the phone sleeps.
  bool get _known {
    final last = _touched;
    if (last == null) return false;
    final since = now().difference(last);
    if (since >= quiet || since.isNegative) _forget();
    return _touched != null;
  }

  /// Asks for the PIN whether or not it was typed before: for what asks
  /// every time (another PIN, erasing, moving out). A right one counts for
  /// the rest of the visit too.
  Future<bool> askNow(BuildContext context) async {
    final forgets = _forgets;
    if (!await typedOwnPin(context)) return false;
    if (forgets == _forgets) _touched = now();
    return true;
  }

  Future<bool> _mayChange(BuildContext context) async => _known || await askNow(context);
}
