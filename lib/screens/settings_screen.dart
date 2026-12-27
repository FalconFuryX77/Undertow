import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../theme/app_fonts.dart';
import 'package:provider/provider.dart';
import '../navigation/vault_routes.dart';
import '../providers/unlock_provider.dart';
import '../services/auth_service.dart';
import '../services/export_pin.dart';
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
import 'settings_visit.dart';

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
  late final SettingsVisit _visit;
  bool _autoLockOnSwitch = true;
  int _inactivityTimeout = 30;

  @override
  void initState() {
    super.initState();
    _visit = SettingsVisit(context.read<UnlockProvider>());
    _loadSettings();
  }

  @override
  void dispose() {
    _visit.dispose();
    super.dispose();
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
    sayInVault(
      context,
      SnackBar(
        backgroundColor: error
            ? Ui.alert
            : Ui.raised,
        content: Text(msg),
      ),
    );
  }

  /// Runs [change], which changes a setting, if it may (see
  /// [mayChangeSetting]).
  Future<void> _change(Future<void> Function() change) async {
    if (await mayChangeSetting(context, _visit) && mounted) await change();
  }

  /// A PIN that is taken can't be used, and saying so tells whoever tried
  /// it that it opens something. The message is the same as for any other
  /// refused PIN, and the refusal counts as a failed unlock attempt.
  Future<void> _refused() async {
    await context.read<UnlockProvider>().registerRefusedPin();
    _toast("That PIN can't be used. Choose a different one.", error: true);
  }

  /// Runs [action] only after the PIN of the vault that is open has been
  /// typed again (see [typedOwnPin]).
  Future<void> _guarded(Future<void> Function() action) async {
    if (await _visit.askNow(context) && mounted) await action();
  }

  Widget _exportPinRow(VaultSession session) {
    return UiSwitchRow(
      switchKey: const Key('settings-export-pin'),
      icon: Icons.ios_share_rounded,
      title: Tx.askForThePinWhenExporting,
      detail: Tx.askForThePinWhenExportingDetail,
      value: ExportPin.asks(session),
      onChanged: (on) => _change(() async {
        try {
          await ExportPin.setAsks(session, on);
        } catch (e) {
          _toast('$e', error: true);
        }
        if (mounted) setState(() {});
      }),
    );
  }

  /// Asks for a new PIN twice (as bytes; wiped by the caller). Returns null
  /// if cancelled.
  Future<Uint8List?> _askNewPin(String title, String hint) => askNewPin(context, title: title, hint: hint);

  Future<void> _runPinChange({required bool decoy}) async {
    final pin = await _askNewPin(
      decoy ? Tx.changeDecoyPin : 'Change PIN',
      decoy
          ? Tx.thePinYouCanHandOver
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
      Tx.setUpADecoyVault,
      Tx.ifSomeoneForcesYouToUnlock,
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
      showVaultDialog<void>(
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
                  Text(Tx.makingRoomForTheDecoy, style: AppFonts.ui(color: Ui.ink)),
                  const SizedBox(height: 16),
                  LinearProgressIndicator(key: Key(Tx.decoyProgress), value: v > 0 ? v : null),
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
        Tx.decoyVaultCreatedLockAndOpen,
      );
    } on CredentialInUseException {
      await _refused();
    } catch (e) {
      _toast(Tx.couldNotCreateDecoyX(e), error: true);
    } finally {
      CryptoPrimitives.wipe(pin);
      timer.cancel();
      if (shown && mounted) popVaultRoute(context);
      progress.dispose();
    }
  }

  /// The duress PIN (Stage 4d): typed at the lock screen it erases
  /// everything on this phone, and nothing opens.
  Future<void> _setDuressPin() async {
    final go = await showVaultDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(Tx.duressPin),
        content: Text(
          duressExplanation,
          key: Key(Tx.duressExplanation),
          style: AppFonts.ui(color: Ui.ink2, fontSize: 13),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(
            key: Key(Tx.duressUnderstood),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('I understand', style: TextStyle(color: Ui.alert)),
          ),
        ],
      ),
    );
    if (go != true || !mounted) return;
    final pin = await _askNewPin(
      Tx.setUpADuressPin,
      Tx.differentFromEveryOtherPinOn,
    );
    final session = _session;
    if (pin == null) return;
    try {
      if (session == null) return;
      await session.setDuressPin(pin);
      if (mounted) setState(() {});
      _toast(Tx.duressPinSet);
    } on CredentialInUseException {
      await _refused();
    } catch (e) {
      _toast(Tx.couldNotSetTheDuressPin(e), error: true);
    } finally {
      CryptoPrimitives.wipe(pin);
    }
  }

  /// "Remote erase": whether this phone can be erased by an order from
  /// another phone with the recovery code, and how it listens for one.
  Widget _remoteEraseGroup(VaultSession session) {
    final e = VaultSync.eraseSettings(session);
    final hasKey = VaultSync.recoveryPublicKeyOf(session) != null;
    Future<void> save(EraseSettings next) => _change(() async {
          if (next.notify && !e.notify) await SecurityChannelService.askNotifications();
          await VaultSync().setEraseSettings(session, next);
          if (mounted) setState(() {});
          _toast(Tx.savedItTakesEffectAtThe);
        });

    Future<void> pick<T>(String title, List<(T, String)> options, T current, void Function(T) chosen) async {
      final got = await showVaultDialog<T>(
        context: context,
        builder: (ctx) => SimpleDialog(
          title: Text(title),
          children: [
            for (final (v, label) in options)
              SimpleDialogOption(
                key: Key(Tx.eraseOptionX(v)),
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
    return UiGroup(label: Tx.remoteErase, children: [
      UiRow(key: Key(Tx.eraseStatus), icon: Icons.mobile_off_outlined, title: status, chevron: false),
      UiRow(
        key: Key(Tx.eraseOff),
        icon: Icons.block_outlined,
        title: Tx.thisPhoneCannotBeErasedRemotely,
        detail: remoteEraseOffDetail,
        chevron: false,
        trailing: Switch(
          value: e.notErasable,
          onChanged: (v) => save(e.copyWith(notErasable: v)),
        ),
      ),
      if (!e.notErasable) ...[
        UiRow(
          key: Key(Tx.eraseCheckin),
          icon: Icons.schedule_outlined,
          title: Tx.askForAnEraseOrderEvery,
          value: hours(e.checkinHours),
          detail: remoteEraseCheckinDetail,
          onTap: () => pick<int>(Tx.askForAnEraseOrderEvery, [for (final h in EraseSettings.checkinChoices) (h, hours(h))],
              e.checkinHours, (h) => save(e.copyWith(checkinHours: h))),
        ),
        UiRow(
          key: Key(Tx.eraseRetry),
          icon: Icons.replay_outlined,
          title: Tx.keepTryingToConfirmAnErase,
          value: hours(e.retryHours),
          detail: remoteEraseRetryDetail,
          onTap: () => pick<int>(Tx.keepTryingToConfirmAnErase, [for (final h in EraseSettings.retryChoices) (h, hours(h))],
              e.retryHours, (h) => save(e.copyWith(retryHours: h))),
        ),
        UiRow(
          key: Key(Tx.eraseListen),
          icon: Icons.hearing_outlined,
          title: Tx.keepListeningWithoutTheVaultOpened,
          value: hours(e.listenDays * 24),
          detail: remoteEraseListenDetail,
          onTap: () => pick<int>(Tx.keepListeningWithoutTheVaultOpened,
              [for (final d in const [30, 90, 180, 365]) (d, hours(d * 24))], e.listenDays, (d) => save(e.copyWith(listenDays: d))),
        ),
        UiRow(
          key: Key(Tx.eraseNotify),
          icon: Icons.notifications_none_outlined,
          title: Tx.phoneNotificationAboutEraseOrdersNot,
          detail: remoteEraseNotifyDetail,
          chevron: false,
          trailing: Switch(
            value: e.notify,
            onChanged: (v) => save(e.copyWith(notify: v)),
          ),
        ),
      ],
    ]);
  }

  static final String remoteEraseOn = Tx.thisPhoneCanBeErasedRemotely;
  static final String remoteEraseOff = Tx.thisPhoneCannotBeErasedRemotely2;
  static final String remoteEraseNoKey = Tx.thisPhoneCannotBeErasedRemotely3;
  static final String remoteEraseOffDetail = Tx.withThisOnAnEraseOrder;
  static final String remoteEraseCheckinDetail = Tx.whileTheVaultIsLockedThis;
  static final String remoteEraseRetryDetail = Tx.afterAnEraseHowLongThis;
  static final String remoteEraseNotifyDetail = Tx.offWhenTheLockedPhoneMeets;
  static final String remoteEraseListenDetail = Tx.afterThisLongWithoutTheVault;

  /// What a duress PIN does, shown before one is set.
  static final String duressExplanation =
      Tx.duressPinErasesEverythingOnThis;

  /// "Erase everything on this phone" (Stage 4d): what it does, then this
  /// vault's PIN typed again (any other PIN is refused, as at the lock
  /// screen), then the erase. The app goes back to its cover.
  Future<void> _eraseEverything() async {
    final go = await showVaultDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(Tx.eraseEverythingOnThisPhone),
        content: Text(
          eraseExplanation,
          key: Key(Tx.eraseExplanation),
          style: AppFonts.ui(color: Ui.ink2, fontSize: 13),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(
            key: Key(Tx.eraseContinue),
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

  static final String eraseExplanation =
      Tx.everyVaultOnThisPhoneDecoy;

  Future<void> _removeDuressPin() async {
    final session = _session;
    if (session == null) return;
    await session.removeDuressPin();
    if (mounted) setState(() {});
    _toast(Tx.duressPinRemoved);
  }

  /// Copies this vault (and its decoy) to a file the user picks, with a
  /// one-time transfer code. See VaultMover.
  Future<void> _moveOut() async {
    final vaults = context.read<VaultService>();
    final unlock = context.read<UnlockProvider>();
    // Stage 4e: a vault spread over storage pieces moves as several files,
    // none over 3 GB.
    final partCount = vaults.session?.movePartCount ?? 1;
    final go = await showVaultDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Move to another phone or app'),
        content: Text(
          partCount == 1
              ? Tx.thisCopiesTheVaultFileStill
              : '${Tx.thisCopiesTheVaultFileStill}\n\n'
                  'It is too large for one file: it goes as $partCount files, none over 3 GB. Choose a place for each, '
                  'one after the other. Keep them together: the other phone needs all of them.',
          style: AppFonts.ui(color: Ui.ink2, fontSize: 13),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(key: const Key('move-out-go'), onPressed: () => Navigator.pop(ctx, true), child: const Text('Choose where')),
        ],
      ),
    );
    if (go != true || !mounted) return;
    final uris = <String>[];
    for (var k = 0; k < partCount; k++) {
      final name = partCount == 1 ? 'trim-projects.bak' : 'trim-projects-${k + 1}-of-$partCount.bak';
      final picked = await unlock.withoutAutoLock(() => VaultMover.pickDestination(name));
      if (picked == null || !mounted) {
        // The picker made each document already: none is left behind.
        for (final u in uris) {
          try {
            await VaultMover.deleteCopy(u);
          } catch (_) {}
        }
        return;
      }
      uris.add(picked);
    }
    final uri = uris.first;
    final progress = ValueNotifier<double?>(null);
    var copying = true;
    showVaultDialog<void>(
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
                Text(Tx.copyingTheVault, style: AppFonts.ui(color: Ui.ink2)),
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
      code = await vaults.whileBusy(() => partCount == 1
          ? VaultMover.moveOut(vaults, uri)
          : VaultMover.moveOutParts(vaults, uris, onProgress: (v) => progress.value = v));
    } catch (e) {
      failure = e;
      for (final u in uris) {
        try {
          await VaultMover.deleteCopy(u);
        } catch (_) {}
      }
    } finally {
      copying = false;
      if (mounted) popVaultRoute(context);
    }
    if (!mounted) return;
    if (failure != null || code == null) {
      _toast(Tx.theVaultCouldNotBeCopied(failure), error: true);
      return;
    }
    final text = VaultMover.formatCode(code);
    code.fillRange(0, code.length, 0);
    await unlock.holdingInactivityLock(() => showVaultDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => AlertDialog(
            title: Text(Tx.transferCode),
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
      title: Tx.removeTheDecoyVault,
      message: Tx.everythingInItIsErasedAlong,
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
    _toast(Tx.decoyVaultRemoved);
  }

  @override
  Widget build(BuildContext context) {
    final session = context.read<VaultService>().session;
    // Every vault shows the same decoy section, so it can't tell them apart.
    final hasDecoy = session?.showsDecoy ?? false;
    // The screens it opens belong to the same visit.
    void open(Widget screen) => pushVaultRoute(context,
        MaterialPageRoute(builder: (_) => Provider<SettingsVisit>.value(value: _visit, child: screen)));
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
              detail: Tx.thePinThatOpensThisVault,
              onTap: () => _guarded(() => _runPinChange(decoy: false)),
            ),
            if (session != null) _exportPinRow(session),
          ]),
          UiGroup(label: Tx.decoyVault, children: [
            if (!hasDecoy)
              UiRow(
                icon: Icons.theater_comedy_outlined,
                title: Tx.setUpADecoyVault,
                detail: Tx.decoyPinOpensASecondVault,
                onTap: () => _guarded(_createDecoy),
              )
            else if (session?.canManageDecoy == true && session!.decoyDamaged)
              UiRow(
                icon: Icons.report_problem_outlined,
                title: Tx.theDecoyVaultIsDamaged,
                detail: Tx.itCanTBeOpenedRemove,
                destructive: true,
                onTap: () => _guarded(_removeDecoy),
              )
            else ...[
              UiRow(
                icon: Icons.pin_outlined,
                title: Tx.changeDecoyPin,
                detail: Tx.decoyPinOpensASecondVault,
                onTap: () => _guarded(() => _runPinChange(decoy: true)),
              ),
              UiRow(
                icon: Icons.delete_outline_rounded,
                title: Tx.removeDecoyVault,
                detail: Tx.erasesTheDecoyAndEverythingIn,
                destructive: true,
                onTap: () => _guarded(_removeDecoy),
              ),
            ],
          ]),
          // Stage 4d: no longer tied to a decoy.
          UiGroup(label: Tx.erase, children: [
            if (session?.hasDuressPin == true) ...[
              UiRow(
                key: Key(Tx.duressChange),
                icon: Icons.local_fire_department_outlined,
                title: Tx.changeDuressPin,
                detail: Tx.duressPinErasesEverythingOnThis2,
                onTap: () => _guarded(_setDuressPin),
              ),
              UiRow(
                key: Key(Tx.duressRemove),
                icon: Icons.remove_circle_outline_rounded,
                title: Tx.removeDuressPin,
                onTap: () => _guarded(_removeDuressPin),
              ),
            ] else
              UiRow(
                key: Key(Tx.duressSet),
                icon: Icons.local_fire_department_outlined,
                title: Tx.setUpADuressPin,
                detail: Tx.duressPinErasesEverythingOnThis2,
                onTap: () => _guarded(_setDuressPin),
              ),
            UiRow(
              key: Key(Tx.eraseEverything),
              icon: Icons.delete_forever_outlined,
              title: Tx.eraseEverythingOnThisPhone2,
              detail: Tx.everyVaultOnThisPhoneDecoys,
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
              title: Tx.hiddenRecorder,
              detail: 'Record with the screen off',
              onTap: () => open(const HiddenRecorderScreen()),
            ),
          ]),
          UiGroup(label: Tx.backup, children: [
            UiRow(
              icon: Icons.cloud_upload_outlined,
              title: Tx.backup,
              detail: Tx.encryptedCopiesOnAServerYou,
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
              detail: Tx.itsNameAndIconAndThe,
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
              detail: (session?.lostShells.isNotEmpty ?? false) ? 'Pieces are missing: repair them' : Tx.noFileOverGbALarge,
              onTap: () => open(const StorageScreen()),
            ),
            UiRow(
              key: const Key('settings-exports'),
              icon: Icons.ios_share_rounded,
              title: 'What I exported',
              detail: Tx.decryptedCopiesOutsideTheVaultAnd,
              onTap: () => open(const ExportLogScreen()),
            ),
          ]),
          UiGroup(label: 'Locking', children: [
            UiSwitchRow(
              icon: Icons.swap_horiz_rounded,
              title: 'Lock when I leave the app',
              value: _autoLockOnSwitch,
              onChanged: (val) => _change(() async {
                setState(() => _autoLockOnSwitch = val);
                await _authService.setAutoLockOnSwitch(val);
                if (context.mounted) await context.read<UnlockProvider>().reloadSettings();
              }),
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
                onChanged: (val) => _change(() async {
                  if (val == null) return;
                  setState(() => _inactivityTimeout = val);
                  await _authService.setInactivityTimeout(val);
                  if (context.mounted) await context.read<UnlockProvider>().reloadSettings();
                }),
              ),
            ),
          ]),
          UiGroup(label: "How it's protected", dividerIndent: 16, children: [
            UiRow(title: 'Files', detail: 'AES-256-GCM in 64 KB pieces; any change to them is detected', chevron: false),
            UiRow(
                title: 'Keys',
                detail: Tx.yourPinStretchedWithArgonId,
                chevron: false),
            UiRow(title: Tx.panic, detail: 'Shake hard, or tap the power icon, to lock at once and clear the keys', chevron: false),
            UiRow(title: 'Cover', detail: Tx.aWorkingGalleryAndCameraIts, chevron: false),
          ]),
        ],
      ),
    );
  }
}

/// Tests: the remote-erase status lines.
class SettingsScreenTexts {
  static final String on = _SettingsScreenState.remoteEraseOn;
  static final String off = _SettingsScreenState.remoteEraseOff;
}
