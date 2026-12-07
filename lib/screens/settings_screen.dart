import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../theme/app_fonts.dart';
import 'package:provider/provider.dart';
import '../providers/unlock_provider.dart';
import '../services/auth_service.dart';
import '../services/vault_mover.dart';
import '../services/vault_service.dart';
import '../sync/vault_sync.dart';
import '../vault/vault_container.dart';
import 'backup_screen.dart';
import 'hidden_recorder_screen.dart';
import 'recorder_screen.dart';
import '../theme/hidden_code.dart';
import '../theme/ui.dart';
import '../vault/crypto_primitives.dart';
import 'export_log_screen.dart';
import '../services/security_channel_service.dart';
import 'phone_screen.dart';
import 'storage_screen.dart';
import 'cover_choices_screen.dart';
import 'pin_dialogs.dart';

/// Security & Preferences Settings Screen.
///
/// Everything here acts on the vault that is currently open. A decoy vault
/// sees the same screen minus decoy management (a decoy can't host one).
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  /// Tests: what the duress PIN dialog says.
  static String get debugDuressExplanation => _SettingsScreenState.duressExplanation;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final AuthService _authService = AuthService();
  bool _autoLockOnSwitch = true;
  int _inactivityTimeout = 30;

  @override
  void initState() {
    super.initState();
    _loadSettings();
  }

  Future<void> _loadSettings() async {
    final autoLock = await _authService.getAutoLockOnSwitch();
    final timeout = await _authService.getInactivityTimeout();
    if (mounted) {
      setState(() {
        _autoLockOnSwitch = autoLock;
        _inactivityTimeout = timeout;
      });
    }
  }

  VaultSession? get _session => context.read<VaultService>().session;

  void _toast(String msg, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        backgroundColor: error
            ? Ui.alert
            : Ui.raised,
        content: Text(msg),
      ),
    );
  }

  /// A PIN that is taken can't be used, and saying so tells whoever tried
  /// it that it opens something. The message is the same as for any other
  /// refused PIN, and the refusal counts as a failed unlock attempt.
  Future<void> _refused() async {
    await context.read<UnlockProvider>().registerRefusedPin();
    _toast("That PIN can't be used. Choose a different one.", error: true);
  }

  /// Runs [action] only after the PIN of the vault that is open has been
  /// typed again. An open vault proves only that someone, or an app driving
  /// the screen, has it open; changing the PIN, the decoy or the duress
  /// PIN, or copying the whole vault out, needs the person who knows it.
  /// Any other PIN is refused like a wrong one at the lock screen, and
  /// counts towards a lockout the same way.
  Future<void> _guarded(Future<void> Function() action) async {
    final session = _session;
    if (session == null) return;
    final pin = await askCurrentPin(context);
    if (pin == null) return;
    if (!mounted) {
      CryptoPrimitives.wipe(pin);
      return;
    }
    final bool ok;
    try {
      ok = await session.isOwnPin(pin);
    } catch (_) {
      return; // the vault locked while the PIN was being checked
    } finally {
      CryptoPrimitives.wipe(pin);
    }
    if (!mounted) return;
    if (!ok) {
      await context.read<UnlockProvider>().registerRefusedPin();
      _toast('Not recognised.', error: true);
      return;
    }
    await action();
  }

  /// Asks for a new PIN twice (as bytes; wiped by the caller). Returns null
  /// if cancelled.
  Future<Uint8List?> _askNewPin(String title, String hint) => askNewPin(context, title: title, hint: hint);

  Future<void> _runPinChange({required bool decoy}) async {
    final pin = await _askNewPin(
      decoy ? 'Change decoy PIN' : 'Change PIN',
      decoy
          ? 'The PIN you can hand over if forced. It opens only the decoy vault.'
          : 'Your files are re-protected under the new PIN immediately.',
    );
    final session = _session;
    if (pin == null) return;
    try {
      if (session == null) return;
      if (decoy) {
        if (session.hasDecoy) {
          await session.changeDecoyPin(pin);
        } else {
          await session.standInDecoySetup(pin, shown: true);
        }
      } else {
        await session.changePin(pin);
        if (mounted) context.read<UnlockProvider>().dismissShortPinSuggestion();
      }
      _toast('PIN updated.');
    } on CredentialInUseException {
      await _refused();
    } catch (e) {
      _toast('Could not change PIN: $e', error: true);
    } finally {
      CryptoPrimitives.wipe(pin);
    }
  }

  Future<void> _createDecoy() async {
    final pin = await _askNewPin(
      'Set up a decoy vault',
      'If someone forces you to unlock, give them this PIN instead. It opens a separate, '
          'ordinary-looking vault; nothing on the phone shows a second one exists. '
          'Fill it with believable files after creating it.',
    );
    final session = _session;
    if (pin == null) return;
    if (session == null) {
      CryptoPrimitives.wipe(pin);
      return;
    }
    // This vault's files move up to leave the decoy the bottom of the
    // container; on a full vault that takes a while.
    final progress = ValueNotifier<double>(0);
    var shown = false;
    final timer = Timer(const Duration(milliseconds: 400), () {
      if (!mounted) return;
      shown = true;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => PopScope(
          canPop: false,
          child: AlertDialog(
            content: ValueListenableBuilder<double>(
              valueListenable: progress,
              builder: (_, v, _) => Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('Making room for the decoy…', style: AppFonts.ui(color: Ui.ink)),
                  const SizedBox(height: 16),
                  LinearProgressIndicator(key: const Key('decoy-progress'), value: v > 0 ? v : null),
                ],
              ),
            ),
          ),
        ),
      );
    });
    try {
      if (session.canManageDecoy) {
        await session.createDecoy(pin: pin, onProgress: (v) => progress.value = v);
      } else {
        await session.standInDecoySetup(pin, shown: true);
      }
      if (mounted) setState(() {});
      _toast(
        'Decoy vault created. Lock and open it with its PIN to add content.',
      );
    } on CredentialInUseException {
      await _refused();
    } catch (e) {
      _toast('Could not create decoy: $e', error: true);
    } finally {
      CryptoPrimitives.wipe(pin);
      timer.cancel();
      if (shown && mounted) Navigator.of(context).pop();
      progress.dispose();
    }
  }

  /// The duress PIN (Stage 4d): typed at the lock screen it erases
  /// everything on this phone, and nothing opens.
  Future<void> _setDuressPin() async {
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Duress PIN'),
        content: Text(
          duressExplanation,
          key: const Key('duress-explanation'),
          style: AppFonts.ui(color: Ui.ink2, fontSize: 13),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(
            key: const Key('duress-understood'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('I understand', style: TextStyle(color: Ui.alert)),
          ),
        ],
      ),
    );
    if (go != true || !mounted) return;
    final pin = await _askNewPin(
      'Set up a duress PIN',
      'Different from every other PIN on this phone. Typed at the lock screen, it erases everything on this '
          'phone; nothing opens.',
    );
    final session = _session;
    if (pin == null) return;
    try {
      if (session == null) return;
      await session.setDuressPin(pin);
      if (mounted) setState(() {});
      _toast('Duress PIN set.');
    } on CredentialInUseException {
      await _refused();
    } catch (e) {
      _toast('Could not set the duress PIN: $e', error: true);
    } finally {
      CryptoPrimitives.wipe(pin);
    }
  }

  /// "Remote erase": whether this phone can be erased by an order from
  /// another phone with the recovery code, and how it listens for one.
  Widget _remoteEraseGroup(VaultSession session) {
    final e = VaultSync.eraseSettings(session);
    final hasKey = VaultSync.recoveryPublicKeyOf(session) != null;
    Future<void> save(EraseSettings next) async {
      await VaultSync().setEraseSettings(session, next);
      if (mounted) setState(() {});
      _toast('Saved. It takes effect at the next backup.');
    }

    Future<void> pick<T>(String title, List<(T, String)> options, T current, void Function(T) chosen) async {
      final got = await showDialog<T>(
        context: context,
        builder: (ctx) => SimpleDialog(
          title: Text(title),
          children: [
            for (final (v, label) in options)
              SimpleDialogOption(
                key: Key('erase-option-$v'),
                onPressed: () => Navigator.pop(ctx, v),
                child: Text(v == current ? '$label  (now)' : label),
              ),
          ],
        ),
      );
      if (got != null) chosen(got);
    }

    String hours(int h) => h % 24 == 0 ? (h == 24 ? '1 day' : '${h ~/ 24} days') : (h == 1 ? '1 hour' : '$h hours');
    final status = !hasKey
        ? remoteEraseNoKey
        : e.notErasable
            ? remoteEraseOff
            : remoteEraseOn;
    return UiGroup(label: 'Remote erase', children: [
      UiRow(key: const Key('erase-status'), icon: Icons.phonelink_erase_outlined, title: status, chevron: false),
      UiRow(
        key: const Key('erase-off'),
        icon: Icons.block_outlined,
        title: 'This phone cannot be erased remotely',
        detail: remoteEraseOffDetail,
        chevron: false,
        trailing: Switch(
          value: e.notErasable,
          onChanged: (v) => save(e.copyWith(notErasable: v)),
        ),
      ),
      if (!e.notErasable) ...[
        UiRow(
          key: const Key('erase-checkin'),
          icon: Icons.schedule_outlined,
          title: 'Ask for an erase order every',
          value: hours(e.checkinHours),
          detail: remoteEraseCheckinDetail,
          onTap: () => pick<int>('Ask for an erase order every', [for (final h in EraseSettings.checkinChoices) (h, hours(h))],
              e.checkinHours, (h) => save(e.copyWith(checkinHours: h))),
        ),
        UiRow(
          key: const Key('erase-retry'),
          icon: Icons.replay_outlined,
          title: 'Keep trying to confirm an erase for',
          value: hours(e.retryHours),
          detail: remoteEraseRetryDetail,
          onTap: () => pick<int>('Keep trying to confirm an erase for', [for (final h in const [12, 24, 72, 168, 720, 2160]) (h, hours(h))],
              e.retryHours, (h) => save(e.copyWith(retryHours: h))),
        ),
        UiRow(
          key: const Key('erase-listen'),
          icon: Icons.hearing_outlined,
          title: 'Keep listening without the vault opened for',
          value: hours(e.listenDays * 24),
          detail: remoteEraseListenDetail,
          onTap: () => pick<int>('Keep listening without the vault opened for',
              [for (final d in const [30, 90, 180, 365]) (d, hours(d * 24))], e.listenDays, (d) => save(e.copyWith(listenDays: d))),
        ),
        UiRow(
          key: const Key('erase-notify'),
          icon: Icons.notifications_none_outlined,
          title: 'Phone notification about erase orders (not recommended)',
          detail: remoteEraseNotifyDetail,
          chevron: false,
          trailing: Switch(
            value: e.notify,
            onChanged: (v) async {
              if (v) await SecurityChannelService.askNotifications();
              await save(e.copyWith(notify: v));
            },
          ),
        ),
      ],
    ]);
  }

  static const String remoteEraseOn = 'This phone can be erased remotely, by an order made with your recovery code on '
      'another phone.';
  static const String remoteEraseOff = 'This phone cannot be erased remotely: switched off below.';
  static const String remoteEraseNoKey = 'This phone cannot be erased remotely yet: type your recovery code once (the '
      'line on the vault\'s main screen).';
  static const String remoteEraseOffDetail = 'With this on, an erase order from another phone is never carried out '
      'here, and this phone stops asking for one.';
  static const String remoteEraseCheckinDetail = 'While the vault is locked, this phone asks your backup server whether '
      'an erase was ordered, about this often, whenever it has a network. It does so even if it never sends anything '
      'else while locked (also with "Upload while locked" off): one small request each time, which anyone who can see '
      'this phone\'s network traffic can see too. Android may stretch the time when the phone is idle.';
  static const String remoteEraseRetryDetail = 'After an erase, how long this phone keeps trying to tell your other '
      'phone that it is done, if there is no network then. Meanwhile one small sealed file waits on it.';
  static const String remoteEraseNotifyDetail = 'Off: when the locked phone meets an erase order it does not carry '
      'out, this vault says so the next time it is opened, and nothing else shows. On: Android also shows a short '
      'notification under this app\'s name ("A request could not be completed.", or "Cleanup started." when an order '
      'is carried out). It never mentions the vault, but it can appear on the lock screen, and it shows that this app '
      'has something to say.';
  static const String remoteEraseListenDetail = 'After this long without the vault being opened online, the phone stops '
      'asking until the vault is next opened online.';

  /// What a duress PIN does, shown before one is set.
  static const String duressExplanation =
      'Duress PIN: erases everything on this phone; nothing opens.\n\n'
      'If this PIN is ever typed on the lock screen, everything this app keeps on this phone is erased at '
      'once: this vault, every decoy vault, recordings waiting to be filed, and the backup queue. No vault '
      'opens; the app goes back to its cover, as it does when it locks, and there is no way into a vault on '
      'this phone afterwards. There is no undo, and no warning.\n\n'
      'A decoy PIN is different: it opens a second vault.\n\n'
      'Files you exported or shared from the vault are not reached, nor is a copy of the phone made before. '
      'A backup on your server is not touched: its recovery code can restore it later.';

  /// "Erase everything on this phone" (Stage 4d): what it does, then this
  /// vault's PIN typed again (any other PIN is refused, as at the lock
  /// screen), then the erase. The app goes back to its cover.
  Future<void> _eraseEverything() async {
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Erase everything on this phone?'),
        content: Text(
          eraseExplanation,
          key: const Key('erase-explanation'),
          style: AppFonts.ui(color: Ui.ink2, fontSize: 13),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(
            key: const Key('erase-continue'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Continue', style: TextStyle(color: Ui.alert)),
          ),
        ],
      ),
    );
    if (go != true || !mounted) return;
    final unlock = context.read<UnlockProvider>();
    await _guarded(() => unlock.eraseEverything());
  }

  static const String eraseExplanation =
      'Every vault on this phone, decoy vaults included, is erased for good, with recordings waiting to be '
      'filed and the backup queue. The app then shows only its cover, with no way into a vault. To use a '
      'vault on this phone again, clear the app\'s data or reinstall it.\n\n'
      'Files you exported or shared are not reached, nor is a copy of the phone made before. A backup on '
      'your server is not touched.\n\n'
      'Type this vault\'s PIN to erase.';

  Future<void> _removeDuressPin() async {
    final session = _session;
    if (session == null) return;
    await session.removeDuressPin();
    if (mounted) setState(() {});
    _toast('Duress PIN removed.');
  }

  /// Copies this vault (and its decoy) to a file the user picks, with a
  /// one-time transfer code. See VaultMover.
  Future<void> _moveOut() async {
    final vaults = context.read<VaultService>();
    final unlock = context.read<UnlockProvider>();
    // Stage 4e: a vault spread over storage pieces can't be moved as a
    // file yet; said before anything is picked or written.
    if (vaults.session?.hasShells ?? false) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          key: const Key('move-spread-refused'),
          title: const Text('Move to another phone or app'),
          content: Text(MoveSpreadVaultException.message, style: AppFonts.ui(color: Ui.ink2, fontSize: 13)),
          actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
        ),
      );
      return;
    }
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Move to another phone or app'),
        content: Text(
          'This copies the vault file, still encrypted, to a place you choose (a memory card, a USB drive, '
          'your computer). You then get a one-time transfer code.\n\n'
          'On the other phone (or after reinstalling the app), choose "Move a vault here" when setting up, '
          'pick the file and enter the code. You set new PINs there.\n\n'
          'Anyone with both the file and the code can open what\'s in it without a PIN: keep them apart, and '
          'delete the file once the move is done. This vault stays as it is.',
          style: AppFonts.ui(color: Ui.ink2, fontSize: 13),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(key: const Key('move-out-go'), onPressed: () => Navigator.pop(ctx, true), child: const Text('Choose where')),
        ],
      ),
    );
    if (go != true || !mounted) return;
    final uri = await unlock.withoutAutoLock(() => VaultMover.pickDestination('trim-projects.bak'));
    if (uri == null || !mounted) return;
    final progress = ValueNotifier<double?>(null);
    var copying = true;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: ValueListenableBuilder<double?>(
            valueListenable: progress,
            builder: (_, v, _) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('Copying the vault…', style: AppFonts.ui(color: Ui.ink2)),
                const SizedBox(height: 14),
                LinearProgressIndicator(value: v, color: Ui.ink),
              ],
            ),
          ),
        ),
      ),
    );
    Future<void> poll() async {
      while (copying) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        try {
          final p = await VaultMover.progress();
          if (p.total > 0) progress.value = p.done / p.total;
        } catch (_) {}
      }
    }

    poll();
    Uint8List? code;
    Object? failure;
    try {
      code = await vaults.whileBusy(() => VaultMover.moveOut(vaults, uri));
    } catch (e) {
      failure = e;
      try {
        await VaultMover.deleteCopy(uri);
      } catch (_) {}
    } finally {
      copying = false;
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
    }
    if (!mounted) return;
    if (failure != null || code == null) {
      _toast('The vault could not be copied: $failure', error: true);
      return;
    }
    final text = VaultMover.formatCode(code);
    code.fillRange(0, code.length, 0);
    await unlock.holdingInactivityLock(() => showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => AlertDialog(
            title: Text('Transfer code'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Write this down. It is shown only now, and the copy can\'t be moved in without it.',
                    style: AppFonts.ui(fontSize: 13, color: Ui.ink2)),
                const SizedBox(height: 14),
                // Hidden from accessibility services: with the copy, this
                // code is the whole vault.
                HiddenCode(text, key: const Key('move-code'), style: AppFonts.firaCode(fontSize: 16, color: Ui.ink, height: 1.6)),
              ],
            ),
            actions: [
              TextButton(key: const Key('move-code-done'), onPressed: () => Navigator.pop(ctx), child: const Text('I wrote it down')),
            ],
          ),
        ));
  }

  Future<void> _removeDecoy() async {
    final ok = await confirmByHolding(
      context,
      title: 'Remove the decoy vault?',
      message: 'Everything in it is erased, along with any vault it holds. This cannot be undone.',
      action: 'Hold to remove',
    );
    final session = _session;
    if (ok != true || session == null) return;
    if (session.hasDecoy) {
      await session.removeDecoy();
    } else {
      await session.standInDecoySetup(null, shown: false);
    }
    if (mounted) setState(() {});
    _toast('Decoy vault removed.');
  }

  @override
  Widget build(BuildContext context) {
    final session = context.read<VaultService>().session;
    // Every vault shows the same decoy section, so it can't tell them apart.
    final hasDecoy = session?.showsDecoy ?? false;
    void open(Widget screen) => Navigator.push(context, MaterialPageRoute(builder: (_) => screen));
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded, size: 22),
          tooltip: 'Back',
          onPressed: () => Navigator.pop(context),
        ),
        title: const Text('Settings'),
      ),
      body: ListView(
        padding: const EdgeInsets.only(top: 8, bottom: 24),
        children: [
          UiGroup(label: 'Access', children: [
            UiRow(
              icon: Icons.pin_outlined,
              title: 'Change PIN',
              detail: 'The PIN that opens this vault',
              onTap: () => _guarded(() => _runPinChange(decoy: false)),
            ),
          ]),
          UiGroup(label: 'Decoy vault', children: [
            if (!hasDecoy)
              UiRow(
                icon: Icons.theater_comedy_outlined,
                title: 'Set up a decoy vault',
                detail: 'Decoy PIN: opens a second vault',
                onTap: () => _guarded(_createDecoy),
              )
            else if (session?.canManageDecoy == true && session!.decoyDamaged)
              UiRow(
                icon: Icons.report_problem_outlined,
                title: 'The decoy vault is damaged',
                detail: "It can't be opened. Remove it and set it up again; this vault is unaffected.",
                destructive: true,
                onTap: () => _guarded(_removeDecoy),
              )
            else ...[
              UiRow(
                icon: Icons.pin_outlined,
                title: 'Change decoy PIN',
                detail: 'Decoy PIN: opens a second vault',
                onTap: () => _guarded(() => _runPinChange(decoy: true)),
              ),
              UiRow(
                icon: Icons.delete_outline_rounded,
                title: 'Remove decoy vault',
                detail: 'Erases the decoy and everything in it',
                destructive: true,
                onTap: () => _guarded(_removeDecoy),
              ),
            ],
          ]),
          // Stage 4d: no longer tied to a decoy.
          UiGroup(label: 'Erase', children: [
            if (session?.hasDuressPin == true) ...[
              UiRow(
                key: const Key('duress-change'),
                icon: Icons.local_fire_department_outlined,
                title: 'Change duress PIN',
                detail: 'Duress PIN: erases everything on this phone; nothing opens',
                onTap: () => _guarded(_setDuressPin),
              ),
              UiRow(
                key: const Key('duress-remove'),
                icon: Icons.remove_circle_outline_rounded,
                title: 'Remove duress PIN',
                onTap: () => _guarded(_removeDuressPin),
              ),
            ] else
              UiRow(
                key: const Key('duress-set'),
                icon: Icons.local_fire_department_outlined,
                title: 'Set up a duress PIN',
                detail: 'Duress PIN: erases everything on this phone; nothing opens',
                onTap: () => _guarded(_setDuressPin),
              ),
            UiRow(
              key: const Key('erase-everything'),
              icon: Icons.delete_forever_outlined,
              title: 'Erase everything on this phone',
              detail: 'Every vault on this phone, decoys included. Needs your PIN.',
              destructive: true,
              onTap: _eraseEverything,
            ),
          ]),
          // Stage 4d: being erased remotely (this phone's own settings).
          if (session != null && session.extras['sync.config'] is Map) _remoteEraseGroup(session),
          UiGroup(label: 'Recording', children: [
            UiRow(
              icon: Icons.mic_none_rounded,
              title: 'Record audio',
              onTap: () => open(const RecorderScreen()),
            ),
            UiRow(
              icon: Icons.screen_lock_portrait_outlined,
              title: 'Hidden recorder',
              detail: 'Record with the screen off',
              onTap: () => open(const HiddenRecorderScreen()),
            ),
          ]),
          UiGroup(label: 'Backup', children: [
            UiRow(
              icon: Icons.cloud_upload_outlined,
              title: 'Backup',
              detail: 'Encrypted copies on a server you trust',
              onTap: () => open(const BackupScreen()),
            ),
            UiRow(
              icon: Icons.drive_file_move_outline,
              title: 'Move to another phone or app',
              onTap: () => _guarded(_moveOut),
            ),
          ]),
          UiGroup(label: 'Cover app', children: [
            UiRow(
              key: const Key('settings-cover'),
              icon: Icons.photo_library_outlined,
              title: 'Cover app',
              detail: 'Its name and icon, and the way in to this lock screen',
              onTap: () => open(const CoverChoicesScreen()),
            ),
          ]),
          UiGroup(label: 'This phone', children: [
            UiRow(
              key: const Key('settings-phone'),
              icon: Icons.phone_android_rounded,
              title: 'This phone',
              detail: 'Screen lock, secure hardware, apps that can read the screen',
              onTap: () => open(const PhoneScreen()),
            ),
            UiRow(
              key: const Key('settings-storage'),
              icon: Icons.inventory_2_outlined,
              title: 'Storage pieces',
              detail: (session?.lostShells.isNotEmpty ?? false) ? 'Pieces are missing: repair them' : 'No file over 4 GB: a large vault in small add-on apps',
              onTap: () => open(const StorageScreen()),
            ),
            UiRow(
              key: const Key('settings-exports'),
              icon: Icons.ios_share_rounded,
              title: 'What I exported',
              detail: 'Decrypted copies outside the vault, and deleting them',
              onTap: () => open(const ExportLogScreen()),
            ),
          ]),
          UiGroup(label: 'Locking', children: [
            UiSwitchRow(
              icon: Icons.swap_horiz_rounded,
              title: 'Lock when I leave the app',
              value: _autoLockOnSwitch,
              onChanged: (val) async {
                setState(() => _autoLockOnSwitch = val);
                await _authService.setAutoLockOnSwitch(val);
                if (context.mounted) await context.read<UnlockProvider>().reloadSettings();
              },
            ),
            UiRow(
              icon: Icons.timer_outlined,
              title: 'Lock when idle',
              chevron: false,
              trailing: DropdownButton<int>(
                key: const Key('idle-timeout'),
                value: _inactivityTimeout,
                dropdownColor: Ui.raised,
                underline: const SizedBox(),
                borderRadius: BorderRadius.circular(12),
                icon: const Icon(Icons.unfold_more_rounded, size: 16, color: Ui.ink3),
                style: Ui.data(size: 14, color: Ui.ink),
                items: const [
                  DropdownMenuItem(value: 15, child: Text('15s')),
                  DropdownMenuItem(value: 30, child: Text('30s')),
                  DropdownMenuItem(value: 60, child: Text('60s')),
                  DropdownMenuItem(value: 120, child: Text('2m')),
                ],
                onChanged: (val) async {
                  if (val == null) return;
                  setState(() => _inactivityTimeout = val);
                  await _authService.setInactivityTimeout(val);
                  if (context.mounted) await context.read<UnlockProvider>().reloadSettings();
                },
              ),
            ),
          ]),
          const UiGroup(label: "How it's protected", dividerIndent: 16, children: [
            UiRow(title: 'Files', detail: 'AES-256-GCM in 64 KB pieces; any change to them is detected', chevron: false),
            UiRow(
                title: 'Keys',
                detail: "Your PIN, stretched with Argon2id, then about a second of work in this phone's secure hardware for every try",
                chevron: false),
            UiRow(title: 'Panic', detail: 'Shake hard, or tap the power icon, to lock at once and clear the keys', chevron: false),
            UiRow(title: 'Cover', detail: 'A working gallery and camera; its way in to this lock screen is set in Cover app', chevron: false),
          ]),
        ],
      ),
    );
  }
}

/// Tests: the remote-erase status lines.
class SettingsScreenTexts {
  static const String on = _SettingsScreenState.remoteEraseOn;
  static const String off = _SettingsScreenState.remoteEraseOff;
}
