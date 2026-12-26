import 'package:flutter/material.dart';

import '../cover/gallery_home_screen.dart';
import '../screens/vault_home_screen.dart';
import 'vault_routes.dart';

/// Opens the vault's own screen over what is on [nav], after an unlock,
/// setup, a restore or a move in. Not if it has locked meanwhile ([open]).
void openVaultHome(NavigatorState nav, {required bool open}) {
  if (!open) return;
  nav.push(
    MaterialPageRoute<void>(
      settings: RouteSettings(name: '${vaultRoutePrefix}home'),
      builder: (_) => const VaultHomeScreen(),
    ),
  );
}

/// Setup, a restore or a move in has ended: the cover takes the place of
/// everything on [nav], with the vault over it if it is still open.
void openAfterSetup(NavigatorState nav, {required bool open}) {
  nav.pushAndRemoveUntil(_CoverAtOnce(), (_) => false);
  openVaultHome(nav, open: open);
}

/// The same after a lock that has already taken away the screen that waited
/// for the end: setup was left under it, and makes place for the cover too.
void coverAfterSetup() {
  final nav = rootNavigatorKey.currentState;
  if (nav != null) openAfterSetup(nav, open: false);
}

/// The cover, there without a transition. While it slid in, what it takes the
/// place of would still be on screen under it, also after a lock.
class _CoverAtOnce extends MaterialPageRoute<void> {
  _CoverAtOnce() : super(builder: (_) => const GalleryHomeScreen());

  @override
  Duration get transitionDuration => Duration.zero;
}
