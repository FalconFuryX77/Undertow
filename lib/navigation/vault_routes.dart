import 'package:gesture_unlock/text/texts.g.dart';
import 'package:flutter/material.dart';

/// The app's root navigator.
final GlobalKey<NavigatorState> rootNavigatorKey = GlobalKey<NavigatorState>();

/// The app's one messenger: snack bars shown from vault screens live here,
/// above every route, so removing the routes does not remove them.
final GlobalKey<ScaffoldMessengerState> rootMessengerKey = GlobalKey<ScaffoldMessengerState>();

/// Route names that mark the vault's own screens (lock screen, setup, the
/// vault itself). Everything the vault pushes sits above one of these.
final String vaultRoutePrefix = Tx.vault;

/// Tracks the root navigator's routes, so locking can remove every vault
/// screen at once, without a transition.
class VaultRouteObserver extends NavigatorObserver {
  final List<Route<dynamic>> stack = [];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => stack.add(route);
  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => stack.remove(route);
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
  /// each route out, and that animation would show the vault.
  void removeAllAboveFirst() => _removeFrom(1);

  /// Removes the first vault screen and everything above it, leaving the
  /// cover app's own screens alone.
  void removeVaultScreens() {
    final i = stack.indexWhere((r) => (r.settings.name ?? '').startsWith(vaultRoutePrefix));
    if (i >= 0) _removeFrom(i);
  }

  void _removeFrom(int index) {
    final nav = rootNavigatorKey.currentState;
    if (nav == null || index >= stack.length) return;
    for (final r in stack.sublist(index).reversed) {
      if (r.navigator != null) nav.removeRoute(r);
    }
  }
}

final VaultRouteObserver vaultRoutes = VaultRouteObserver();

extension StillOnScreen on State {
  /// Whether this screen or dialog is still on the navigator. To be asked,
  /// instead of only [mounted], before anything is closed or said after a
  /// wait: a lock takes every vault screen off at once, but in the
  /// background no frame is drawn, so they stay mounted until the app is
  /// back. A pop would then close the cover, and a message would be shown
  /// on it. (Not from initState: the route can't be asked yet.)
  bool get stillOnScreen => mounted && (ModalRoute.of(context)?.isActive ?? false);
}

/// What a lock removes from the screen at once: every vault screen and
/// dialog, and any message a vault screen left showing ("Encrypted
/// report.pdf…", "Duress PIN set."), which would otherwise stay on the
/// cover app for seconds after the vault is gone.
void clearVaultFromScreen() {
  vaultRoutes.removeAllAboveFirst();
  rootMessengerKey.currentState?.clearSnackBars();
}
