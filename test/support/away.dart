// The app left (Home, another app) and come back to, with the cover under
// the vault's screens. A lock takes those off the navigator at once, but in
// the background no frame is drawn, so their widgets stay mounted until the
// app is back. Work that ends meanwhile must not act on what is on screen
// by then: the cover.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/navigation/cover_layer.dart';
import 'package:gesture_unlock/navigation/vault_routes.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/services/vault_service.dart';

class CoverHome extends StatelessWidget {
  const CoverHome({super.key});
  @override
  Widget build(BuildContext context) => const Scaffold(body: Text('cover'));
}

/// The app's root as main.dart has it: its navigator and messenger, cleared
/// of the vault when [vault] locks.
class RootedApp extends StatefulWidget {
  final VaultService vault;
  final Widget home;

  /// With the cover over a restore (CoverLayer).
  final bool cover;
  const RootedApp({super.key, required this.vault, required this.home, this.cover = false});
  @override
  State<RootedApp> createState() => _RootedAppState();
}

class _RootedAppState extends State<RootedApp> {
  late final StreamSubscription<void> _sub;

  @override
  void initState() {
    super.initState();
    vaultRoutes.stack.clear(); // of the screens the last test ended with
    _sub = widget.vault.onLocked.listen((_) => clearVaultFromScreen());
  }

  @override
  void dispose() {
    _sub.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
        navigatorKey: rootNavigatorKey,
        scaffoldMessengerKey: rootMessengerKey,
        navigatorObservers: [vaultRoutes],
        builder: widget.cover ? (_, child) => CoverLayer(child: child!) : null,
        home: widget.home,
      );
}

Future<void> pushVaultScreen(Widget screen) => rootNavigatorKey.currentState!.push(MaterialPageRoute<void>(
      settings: RouteSettings(name: '${vaultRoutePrefix}test'),
      builder: (_) => screen,
    ));

void leaveApp(WidgetTester t) {
  for (final s in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
    t.binding.handleAppLifecycleStateChanged(s);
  }
}

/// Leaves the app and locks, until the vault's screens are off the navigator.
Future<void> lockInBackground(WidgetTester t, UnlockProvider unlock) async {
  leaveApp(t);
  await t.pump(); // a frame asked for before that
  unlock.lockVault();
  for (var i = 0; i < 500 && vaultRoutes.stack.length > 1; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await t.pump(const Duration(milliseconds: 1));
  }
  expect(vaultRoutes.stack, hasLength(1), reason: 'locked: only the cover is left');
}

/// A panic lock with the app on screen: the vault's screens go with the next
/// frame.
Future<void> lockOnScreen(WidgetTester t, UnlockProvider unlock) async {
  unlock.triggerPanicLock();
  for (var i = 0; i < 500 && vaultRoutes.stack.length > 1; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await t.pump(const Duration(milliseconds: 1));
  }
  await t.pump(const Duration(milliseconds: 20));
  expect(vaultRoutes.stack, hasLength(1), reason: 'locked: only the cover is left');
}

void returnToApp(WidgetTester t) {
  for (final s in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
    t.binding.handleAppLifecycleStateChanged(s);
  }
}

/// The cover, not closed too, and nothing of the vault over it.
void expectOnlyTheCover() {
  expect(vaultRoutes.stack, hasLength(1), reason: 'the cover, and it was not closed too');
  expect(find.text('cover'), findsOneWidget);
  expect(find.byType(Dialog), findsNothing);
  expect(find.byType(SnackBar), findsNothing, reason: 'the cover shows no message of the vault');
}
