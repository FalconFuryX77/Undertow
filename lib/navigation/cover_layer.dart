import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../cover/gallery_home_screen.dart';
import '../providers/unlock_provider.dart';
import '../services/security_channel_service.dart';
import 'vault_routes.dart';

/// Draws the cover over the app's own screens ([child]) while a restore
/// keeps the vault open under it ([UnlockProvider.coverUp]).
///
/// It is a layer with a navigator and messages of its own, not a screen on
/// the app's navigator: whatever the restore opens, closes or says goes on
/// underneath, where nobody sees it, and can't take the cover away.
class CoverLayer extends StatelessWidget {
  final Widget child;
  const CoverLayer({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    final up = context.select<UnlockProvider, bool>((u) => u.coverUp);
    return Stack(
      fit: StackFit.expand,
      children: [
        // Under the cover: alive, but not drawn, touched, typed into or read
        // out by a screen reader.
        Offstage(offstage: up, child: ExcludeFocus(excluding: up, child: child)),
        if (up)
          NotificationListener<NavigationNotification>(
            onNotification: (_) => true, // back is CoverBack's, see there
            child: ScaffoldMessenger(
              child: HeroControllerScope.none(
                child: Navigator(
                  key: coverNavigatorKey,
                  observers: [coverRoutes],
                  onGenerateRoute: (settings) => MaterialPageRoute<void>(
                    settings: settings,
                    builder: (_) => const GalleryHomeScreen(overVault: true),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// Gives Android's "back" to the cover while it is up. It has to be above
/// the MaterialApp, which would give it to the screens underneath.
class CoverBack extends StatefulWidget {
  /// Builds the MaterialApp, with this as its `onNavigationNotification`.
  final Widget Function(NotificationListenerCallback<NavigationNotification> onNavigation) builder;
  const CoverBack({super.key, required this.builder});

  @override
  State<CoverBack> createState() => _CoverBackState();
}

class _CoverBackState extends State<CoverBack> with WidgetsBindingObserver {
  late final UnlockProvider _unlock = context.read<UnlockProvider>();
  bool _up = false;

  /// Whether the app's own screens have something to go back to.
  bool _canPop = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _unlock.addListener(_onUnlock);
  }

  @override
  void dispose() {
    _unlock.removeListener(_onUnlock);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _onUnlock() {
    if (_up == _unlock.coverUp) return;
    _up = _unlock.coverUp;
    _tell();
  }

  /// What MaterialApp does by itself, except that with the cover up every
  /// "back" comes here.
  void _tell() {
    final state = WidgetsBinding.instance.lifecycleState;
    if (state == null || state == AppLifecycleState.detached) return;
    SystemNavigator.setFrameworkHandlesBack(_up || _canPop);
  }

  bool _onNavigation(NavigationNotification n) {
    _canPop = n.canHandlePop;
    _tell();
    return true;
  }

  @override
  Future<bool> didPopRoute() async {
    if (!_up) return false;
    // At the cover's first screen "back" leaves the app, as in any other.
    // It must not close it: the restore would end with it.
    if (!(await coverNavigatorKey.currentState?.maybePop() ?? false)) await SecurityChannelService.leaveApp();
    return true;
  }

  @override
  Widget build(BuildContext context) => widget.builder(_onNavigation);
}
