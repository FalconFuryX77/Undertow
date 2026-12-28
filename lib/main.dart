import 'package:flutter/material.dart';
import 'dart:async';
import 'cover/cover_layer.dart';
import 'navigation/vault_routes.dart';
import 'theme/ui.dart';
import 'package:provider/provider.dart';
import 'providers/unlock_provider.dart';
import 'providers/vault_provider.dart';
import 'models/vault_state.dart';
import 'services/vault_clipboard.dart';
import 'sync/auto_backup.dart';
import 'sync/vault_sync.dart';
import 'services/vault_service.dart';
import 'cover/cover_settings.dart';
import 'cover/gallery_home_screen.dart';
import 'screens/lock_screen.dart';
import 'screens/setup_screen.dart';
import 'services/picked_copies.dart';
import 'services/security_channel_service.dart';


void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // cryptography_flutter registers itself, routing AES-GCM to native code.
  // A readable copy of an imported file may be left from a run that was
  // killed mid-import.
  unawaited(sweepPickedCopies());
  final vaultService = VaultService();
  // A container (set up, or erased: Stage 4d) opens on the cover; none,
  // on setup. See InstallState.
  final installState = await vaultService.state();
  final isSetup = installState != InstallState.none;
  // The cover's look and its way in, before anything is drawn: the default
  // way in must not work for a moment on a phone where it is turned off.
  // An erased phone (Stage 4d) holds nothing in the sealed settings store,
  // and reading it would make a new one: nothing is read there.
  await CoverSettings.instance.load(persist: installState != InstallState.cleared);

  runApp(SecretVaultApp(isSetupComplete: isSetup, vaultService: vaultService));

  // A PIN that opens another vault than the one a restore was running into
  // ended the last process: it is asked for once more.
  if (installState == InstallState.setUp && await SecurityChannelService.startsAtPin()) {
    unawaited(rootNavigatorKey.currentState?.push(PageRouteBuilder<void>(
      settings: RouteSettings(name: '${vaultRoutePrefix}lock'),
      transitionDuration: Duration.zero,
      pageBuilder: (_, _, _) => const LockScreen(),
    )));
  }
}

class SecretVaultApp extends StatelessWidget {
  final bool isSetupComplete;
  final VaultService vaultService;

  /// Tests: its own, instead of a new one.
  final UnlockProvider? unlock;

  const SecretVaultApp({
    super.key,
    required this.isSetupComplete,
    required this.vaultService,
    this.unlock,
  });

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: [
        Provider<VaultService>.value(value: vaultService),
        Provider<AutoBackup>(create: (_) => AutoBackup(vaults: vaultService), dispose: (_, a) => a.dispose(), lazy: false),
        ChangeNotifierProvider(
          create: (_) => unlock ?? UnlockProvider(vaultService: vaultService),
        ),
        ChangeNotifierProvider(
          create: (_) => VaultProvider(vaultService: vaultService, backupOfItems: VaultSync()),
        ),
      ],
      child: Builder(
        builder: (context) {
          return CoverBack(
            builder: (onNavigation) => ListenableBuilder(
            listenable: CoverSettings.instance,
            builder: (context, _) => MaterialApp(
            onNavigationNotification: onNavigation,
            navigatorKey: rootNavigatorKey,
            scaffoldMessengerKey: rootMessengerKey,
            navigatorObservers: [vaultRoutes],
            // The name in the recent-apps list: the launcher's (skin's).
            title: CoverSettings.instance.skin.label,
            debugShowCheckedModeBanner: false,
            theme: Ui.theme(),
            builder: (ctx, child) {
              return AppLifecycleScope(
                child: Listener(
                  behavior: HitTestBehavior.translucent,
                  onPointerDown: (_) {
                    ctx.read<UnlockProvider>().onUserActivity();
                  },
                  child: CoverLayer(child: child ?? const SizedBox()),
                ),
              );
            },
            home: isSetupComplete
                ? const GalleryHomeScreen()
                : const SetupScreen(),
            ),
            ),
          );
        },
      ),
    );
  }
}


class AppLifecycleScope extends StatefulWidget {
  final Widget child;
  const AppLifecycleScope({super.key, required this.child});

  @override
  State<AppLifecycleScope> createState() => _AppLifecycleScopeState();
}

class _AppLifecycleScopeState extends State<AppLifecycleScope>
    with WidgetsBindingObserver {
  StreamSubscription<void>? _lockSub;
  AppLifecycleState? _last;
  late final UnlockProvider _unlock = context.read<UnlockProvider>();
  bool _covered = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // On any lock (timeout, app switch, panic, lock button): drop every vault
    // screen and dialog at once, and any decoded images, before the next
    // frame can be drawn. Viewers dispose with their routes, which stops
    // playback and clears what they decrypted.
    _lockSub = context.read<VaultService>().onLocked.listen((_) {
      clearVaultFromScreen();
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      unawaited(VaultClipboard.clear());
    });
    _unlock.addListener(_onUnlock);
    SecurityChannelService.listenForReturn(_unlock.onAppReturning);
  }

  /// The cover came over a restore: what was copied in the vault goes, as at
  /// a lock. The vault's screens stay, under the cover (CoverLayer).
  void _onUnlock() {
    if (_unlock.isCovered && !_covered) unawaited(VaultClipboard.clear());
    _covered = _unlock.isCovered;
  }

  @override
  void dispose() {
    SecurityChannelService.listenForReturn(null);
    _unlock.removeListener(_onUnlock);
    _lockSub?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final unlock = _unlock;
    // `hidden` also comes on the way back from `paused`. That is not leaving:
    // a vault still open then (a system picker, a restore) stays open. One
    // left too long has locked by now (UnlockProvider.onAppReturning).
    final comingBack = state == AppLifecycleState.hidden && _last == AppLifecycleState.paused;
    _last = state;
    if (comingBack) return;
    // Only lock when the app is really backgrounded. `inactive` also fires
    // for system dialogs and the notification shade, and locking there
    // would cut off whatever the user is doing. FLAG_SECURE keeps the
    // vault out of the recent-apps thumbnail in the meantime.
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      unlock.onAppPaused();
      // A lock screen left open would greet whoever wakes the phone with
      // "enter your PIN" inside the cover app. The cover app's own screens
      // stay, as a real app's would, and so does a restore under the cover.
      if (unlock.state != AccessState.open && !unlock.isCovered) vaultRoutes.removeVaultScreens();
      coverRoutes.removeVaultScreens();
    } else if (state == AppLifecycleState.resumed) {
      unlock.onAppResumed();
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
