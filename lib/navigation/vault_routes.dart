import 'package:gesture_unlock/text/texts.g.dart';
import 'package:flutter/material.dart';

/// The app's root navigator.
final GlobalKey<NavigatorState> rootNavigatorKey = GlobalKey<NavigatorState>();

/// The navigator of the cover over a restore (CoverLayer).
final GlobalKey<NavigatorState> coverNavigatorKey = GlobalKey<NavigatorState>();

/// The app's one messenger: snack bars shown from vault screens live here,
/// above every route, so removing the routes does not remove them.
final GlobalKey<ScaffoldMessengerState> rootMessengerKey = GlobalKey<ScaffoldMessengerState>();

/// Route names that mark the vault's own screens (lock screen, setup, the
/// vault itself). Everything the vault pushes sits above one of these.
final String vaultRoutePrefix = Tx.vault;

/// Tracks a navigator's routes, so locking can remove every vault screen at
/// once, without a transition.
class VaultRouteObserver extends NavigatorObserver {
  final List<Route<dynamic>> stack = [];

  /// Popped, so no longer in [stack], but on screen until their closing
  /// animation ends. Until then the navigator also keeps every route it was
  /// told to remove from under them.
  final List<TransitionRoute<dynamic>> closing = [];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    // The first of a new navigator (the cover's comes and goes): nothing is
    // told of the last one's end.
    if (previousRoute == null) stack.clear();
    stack.add(route);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    stack.remove(route);
    if (route is! TransitionRoute) return;
    closing.add(route);
    // Disposed of: closed, or its navigator is gone.
    route.completed.whenComplete(() => closing.remove(route));
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) => stack.remove(route);
  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final i = oldRoute == null ? -1 : stack.indexOf(oldRoute);
    if (i >= 0 && newRoute != null) {
      stack[i] = newRoute;
    } else if (newRoute != null) {
      stack.add(newRoute);
    }
  }

  /// Removes everything above the first route (the cover app), without a
  /// transition, so the very next frame is the cover app: popUntil animates
  /// each route out, and that animation would show the vault. One that is
  /// running already (something was just closed) ends here too.
  void removeAllAboveFirst() => _removeFrom(1);

  /// Removes the first vault screen and everything above it, leaving the
  /// cover app's own open screens alone. What is closing goes in any case:
  /// it may be the lock screen, with nothing of the vault open any more. Of
  /// a screen of the cover's own that only cuts the animation short.
  void removeVaultScreens() {
    final i = stack.indexWhere((r) => (r.settings.name ?? '').startsWith(vaultRoutePrefix));
    _removeFrom(i < 0 ? stack.length : i);
  }

  void _removeFrom(int index) {
    final open = stack.skip(index).toList();
    // First, every animation still running goes to 0. There Flutter lets go
    // of a popped route by itself, and only once. (After finalizeRoute the
    // animation would run on, and end the route a second time.) An opening
    // one goes there for what moves with it: the round button, on its way
    // from the cover to the vault, would otherwise stay on the cover.
    for (final r in [...closing, ...open.whereType<TransitionRoute<dynamic>>()]) {
      // ignore: invalid_use_of_protected_member
      final transition = r.controller;
      if (transition != null && transition.isAnimating) transition.value = 0;
    }
    for (final r in open.reversed) {
      r.navigator?.removeRoute(r);
    }
  }
}

final VaultRouteObserver vaultRoutes = VaultRouteObserver();

/// The routes of [coverNavigatorKey]: the cover's own screens, and the lock
/// screen over them.
final VaultRouteObserver coverRoutes = VaultRouteObserver();

// ─── Opening, closing and saying something in the vault ─────────────────
//
// The vault's screens do it only through these (test/vault_guard_test.dart
// reads the code for it). They all ask first whether the screen it is done
// for is still there. A lock takes every vault screen off the navigator at
// once, but work it was waiting for (a server, a picker, a long copy) may
// end later, and what it opened, closed or said then would be on the cover,
// or on another vault opened since. In the background no frame is drawn, so
// until the app is back such a screen even stays mounted.
//
// Refused, a question is answered as if it had been cancelled: null.

/// Whether the screen or dialog of [context] is still on the navigator. (Not
/// from initState: the route can't be asked yet.)
bool _isThere(BuildContext context) => context.mounted && (ModalRoute.of(context)?.isActive ?? false);

/// [showDialog], for the vault.
Future<T?> showVaultDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
}) =>
    _isThere(context)
        ? showDialog<T>(context: context, barrierDismissible: barrierDismissible, builder: builder)
        : Future.value();

/// [showModalBottomSheet], for the vault.
Future<T?> showVaultSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool isScrollControlled = false,
}) =>
    _isThere(context)
        ? showModalBottomSheet<T>(context: context, isScrollControlled: isScrollControlled, builder: builder)
        : Future.value();

/// [showDatePicker], for the vault.
Future<DateTime?> showVaultDatePicker({
  required BuildContext context,
  required DateTime firstDate,
  required DateTime lastDate,
  required DateTime initialDate,
}) =>
    _isThere(context)
        ? showDatePicker(context: context, firstDate: firstDate, lastDate: lastDate, initialDate: initialDate)
        : Future.value();

/// [Navigator.push], for the vault.
Future<T?> pushVaultRoute<T>(BuildContext context, Route<T> route) =>
    _isThere(context) ? Navigator.push<T>(context, route) : Future.value();

/// [Navigator.pop], for the vault. Where it is a button's whole answer
/// (`onPressed: () => Navigator.pop(ctx)`) the plain one does: what was
/// tapped is there.
void popVaultRoute<T>(BuildContext context, [T? result]) {
  if (_isThere(context)) Navigator.pop<T>(context, result);
}

/// Shows [message] at the bottom of the vault's screen; with [replace], in
/// place of the one still showing.
void sayInVault(BuildContext context, SnackBar message, {bool replace = false}) {
  if (!_isThere(context)) return;
  final messenger = ScaffoldMessenger.of(context);
  if (replace) messenger.hideCurrentSnackBar();
  messenger.showSnackBar(message);
}

/// For work that goes on when its screen is closed (an export): what shows
/// its messages for as long as [isOpen], asked of the session it began in.
void Function(SnackBar message) sayWhileOpen(BuildContext context, bool Function() isOpen) {
  final messenger = ScaffoldMessenger.of(context);
  return (message) {
    if (isOpen()) messenger.showSnackBar(message);
  };
}

/// What a lock removes from the screen at once: every vault screen and
/// dialog, and any message a vault screen left showing ("Encrypted
/// report.pdf…", "Duress PIN set."), which would otherwise stay on the
/// cover app for seconds after the vault is gone.
void clearVaultFromScreen() {
  vaultRoutes.removeAllAboveFirst();
  rootMessengerKey.currentState
    ?..clearSnackBars()
    ..removeCurrentSnackBar(); // or the last one slides out over the cover
}
