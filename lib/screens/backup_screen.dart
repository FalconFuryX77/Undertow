import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../providers/unlock_provider.dart';
import '../util/format.dart';
import '../navigation/vault_routes.dart';
import '../services/vault_service.dart';
import '../sync/auto_backup.dart';
import '../sync/keep_less.dart';
import '../sync/outbox.dart';
import '../sync/sealed_mode.dart';
import '../sync/vault_sync.dart';
import '../theme/app_fonts.dart';
import '../vault/crypto_primitives.dart';
import '../vault/vault_container.dart';
import 'backup_history_screen.dart';
import 'fetch_dialog.dart';
import 'other_phones.dart';
import 'pin_dialogs.dart';
import 'settings_visit.dart';
import '../theme/hidden_code.dart';
import '../theme/ui.dart';

/// Backup for the vault that is currently open: connect it to a server,
/// then back it up. Files are encrypted on the phone; the server never
/// receives a key, a file name or anything readable.
class BackupScreen extends StatefulWidget {
  const BackupScreen({super.key});

  @override
  State<BackupScreen> createState() => _BackupScreenState();
}

class _BackupScreenState extends State<BackupScreen> {
  final VaultSync _sync = VaultSync();
  final TextEditingController _server = TextEditingController();
  final TextEditingController _invite = TextEditingController();

  bool _busy = false;
  bool _tor = false;
  String? _error;
  String? _progress;
  double? _progressValue;
  BackupSummary? _lastRun;

  /// Room inside the vault for new items after the last run (the vault
  /// file keeps its size; released originals' space is reused).
  int? _freeInVault;

  @override
  void dispose() {
    _server.dispose();
    _invite.dispose();
    _scroll.dispose();
    CryptoPrimitives.wipe(_confirmedSecret);
    _confirmedSecret = null;
    super.dispose();
  }

  /// A code the user has confirmed but whose account couldn't be created
  /// yet (no signal). Kept in memory only, so trying again doesn't need a
  /// new code; gone when this screen closes or the vault locks.
  Uint8List? _confirmedSecret;

  Future<void> _connect() async {
    final session = context.read<VaultService>().session;
    if (session == null || _busy) return;
    FocusScope.of(context).unfocus();
    setState(() => _error = null);
    try {
      VaultSync.normalizeServer(_server.text);
    } on SyncSetupException catch (e) {
      setState(() => _error = e.message);
      return;
    }
    // The code comes first: shown, written down and confirmed before the
    // account exists. Nothing is created if the user backs out, and the
    // code is never stored on the phone.
    final vault = context.read<VaultService>();
    if (_tor) {
      final problem = await VaultSync.findTor();
      if (problem != null) {
        if (mounted) setState(() => _error = problem);
        return;
      }
    }
    if (!mounted || !await mayChangeSetting(context) || !mounted) return;
    var secret = _confirmedSecret;
    if (secret == null) {
      final fresh = VaultSync.newRecoverySecret();
      if (!await _confirmRecoverySecret(VaultSync.formatRecoverySecret(fresh)) || !mounted) {
        CryptoPrimitives.wipe(fresh); // backed out: never used
        return;
      }
      secret = fresh;
      _confirmedSecret = fresh;
    }
    setState(() => _busy = true);
    try {
      // Busy: the inactivity lock waits for the account to be created.
      await vault.whileBusy(
            () => _sync.connect(session, server: _server.text, invite: _invite.text, recoverySecret: secret!, tor: _tor),
          );
      // The account exists: the code is on paper, not needed in memory.
      CryptoPrimitives.wipe(secret);
      _confirmedSecret = null;
      if (mounted) setState(() => _busy = false);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '$e';
        });
      }
    }
  }

  /// Shows the code and asks for two of its groups back. True once confirmed.
  Future<bool> _confirmRecoverySecret(String code, {String? intro}) async {
    // Copying 64 characters onto paper takes longer than the inactivity
    // timeout, and writing produces no touches: hold that lock meanwhile.
    final ok = await context.read<UnlockProvider>().holdingInactivityLock(
          () => showVaultDialog<bool>(
            context: context,
            barrierDismissible: false,
            builder: (_) => _RecoveryCodeDialog(code: code, intro: intro),
          ),
        );
    return ok == true;
  }

  Future<void> _backupNow() async {
    final vault = context.read<VaultService>();
    final unlock = context.read<UnlockProvider>();
    final session = vault.session;
    if (session == null || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _progress = 'Starting…';
      _progressValue = null;
    });
    try {
      // Keep the vault from auto-locking while files are going up.
      final summary = await vault.whileBusy(
        () => _sync.backupAll(
          session,
          onProgress: (done, total, title) {
            unlock.onUserActivity();
            if (!mounted) return;
            setState(() {
              _progressValue = total == 0 ? 1 : done / total;
              _progress = done >= total
                  ? 'Finishing…'
                  : 'Backing up ${done + 1} of $total: $title';
            });
          },
        ),
      );
      final free = session.isOpen ? await session.capacityBytes - session.usedBytes : null;
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
          _lastRun = summary;
          _freeInVault = free;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
          _error = e is SyncSetupException
              ? e.message
              : Tx.theBackupStoppedBeforeItFinished(e);
        });
      }
    }
  }

  Future<void> _disconnect() async {
    final session = context.read<VaultService>().session;
    if (session == null) return;
    final released = VaultSync.releasedCount(session);
    if (released > 0) {
      setState(() => _error = ReleasedItemsException(released, 'disconnecting').message);
      return;
    }
    final ok = await showVaultDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          Tx.disconnectBackup,
          style: AppFonts.ui(color: Ui.ink),
        ),
        content: Text(
          Tx.thisPhoneForgetsTheBackupAccount,
          style: AppFonts.ui(color: Ui.ink2, fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text(
              'Disconnect',
              style: TextStyle(color: Ui.alert),
            ),
          ),
        ],
      ),
    );
    if (ok != true || !mounted || !await mayChangeSetting(context)) return;
    await _sync.disconnect(session);
    if (mounted) {
      setState(() {
        _lastRun = null;
        _error = null;
      });
    }
  }

  /// Runs [change], which changes a setting, if it may (see
  /// [mayChangeSetting]), and shows what is set then.
  Future<void> _change(Future<void> Function() change) async {
    if (!await mayChangeSetting(context) || !mounted) return;
    await change();
    if (mounted) setState(() {});
  }

  /// Runs a long backup operation with the progress bar, keeping the vault
  /// from auto-locking meanwhile. [restore]: it goes on under the cover if
  /// the app is left or not touched.
  Future<T?> _withProgress<T>(String start, Future<T> Function(void Function(int, int, String)) op,
      {bool restore = false}) async {
    final vault = context.read<VaultService>();
    final unlock = context.read<UnlockProvider>();
    setState(() {
      _busy = true;
      _error = null;
      _progress = start;
      _progressValue = null;
    });
    try {
      return await (restore ? unlock.whileRestoring<T> : vault.whileBusy<T>)(() => op((done, total, title) {
            if (!restore) unlock.onUserActivity();
            if (!mounted) return;
            setState(() {
              _progressValue = total == 0 ? 1 : done / total;
              _progress = done >= total ? 'Finishing…' : '${done + 1} of $total: $title';
            });
          }));
    } catch (e) {
      if (mounted) setState(() => _error = e is SyncSetupException ? e.message : 'It stopped before it finished. ($e)');
      return null;
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
        });
      }
    }
  }

  /// Asks for the recovery code (for revoking, starting over). Never kept.
  Future<Uint8List?> _askRecoveryCode(String why) => askBackupRecoveryCode(context, why);

  Future<void> _restoreMissing() async {
    final session = context.read<VaultService>().session;
    if (session == null || _busy) return;
    final choice = await showVaultDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        backgroundColor: Ui.surface,
        title: Text(Tx.restoreFromTheBackup),
        children: [
          SimpleDialogOption(
            key: const Key('restore-latest'),
            onPressed: () => Navigator.pop(ctx, 'latest'),
            child: Text(Tx.filesThatAreMissingHereAs,
                style: AppFonts.ui(color: Ui.ink2)),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, 'asof'),
            child: Text(Tx.asTheBackupWasOnA,
                style: AppFonts.ui(color: Ui.ink2)),
          ),
          SimpleDialogOption(
            key: const Key('restore-ignore-revoked'),
            onPressed: () => Navigator.pop(ctx, 'revoked'),
            child: Text('…ignoring everything revoked phones did (for a phone that was taken)',
                style: AppFonts.ui(color: Ui.ink2)),
          ),
        ],
      ),
    );
    if (choice == null || !mounted) return;
    DateTime? asOf;
    if (choice == 'asof') {
      final day = await showVaultDatePicker(
        context: context,
        firstDate: DateTime(2024),
        lastDate: DateTime.now(),
        initialDate: DateTime.now(),
      );
      if (day == null || !mounted) return;
      asOf = DateTime(day.year, day.month, day.day, 23, 59, 59);
    }
    final r = await _withProgress(
      Tx.readingTheBackup,
      (p) => _sync.restoreMissing(session, asOf: asOf, ignoreRevoked: choice == 'revoked', onProgress: p),
      restore: true,
    );
    if (r != null && mounted) {
      final what = r.restored == 0
          ? 'Nothing to restore: every backed-up file is already here.'
          : 'Restored ${r.restored} ${r.restored == 1 ? 'file' : 'files'}'
              '${r.failed.isEmpty ? '' : '; ${r.failed.length} could not be restored'}.';
      setState(() => _note = '$what${_unreadableNote(r.unreadable)}${_conflictNote(r.conflicts)}${_sealedNote(r.sealed)}');
    }
  }

  /// Removes from the server what only old versions needed, after asking
  /// how long to keep them and for the recovery code.
  Future<void> _freeUpSpace() async {
    final session = context.read<VaultService>().session;
    if (session == null || _busy) return;
    var days = VaultSync.retentionDays(session);
    final go = await showVaultDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text('Free up server space'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Removes versions of files that were replaced or deleted longer ago than this. '
                'Current files are never touched. Removed versions are gone for good.',
                style: AppFonts.ui(fontSize: 13, color: Ui.ink2),
              ),
              const SizedBox(height: 12),
              DropdownButton<int>(
                key: const Key('retention-days'),
                value: days,
                dropdownColor: Ui.surface,
                items: [
                  for (final d in const [7, 30, 90, 365])
                    DropdownMenuItem(
                      value: d,
                      child: Text(d == 365 ? 'Keep for a year' : 'Keep for $d days',
                          style: AppFonts.ui(color: Ui.ink)),
                    ),
                ],
                onChanged: (v) => setLocal(() => days = v ?? days),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            TextButton(
              key: const Key('free-space-go'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Continue'),
            ),
          ],
        ),
      ),
    );
    if (go != true || !mounted || !await mayChangeSetting(context)) return;
    await _sync.setRetentionDays(session, days);
    final secret = await _askRecoveryCode(
      Tx.removingAnythingFromTheBackupNeeds,
    );
    if (secret == null || !mounted) return;
    final r = await _withProgress('Freeing up space…', (_) => _sync.freeUpSpace(session, secret));
    if (r != null && mounted) {
      setState(() => _note = r.piecesDeleted == 0
          ? 'Nothing to remove: no version is older than that.'
          : 'Freed ${formatBytes(r.bytesFreed)} from ${r.versionsDropped} old '
              '${r.versionsDropped == 1 ? 'version' : 'versions'}.');
    }
  }

  List<BackupDevice>? _devices;

  Future<void> _loadDevices() async {
    final session = context.read<VaultService>().session;
    if (session == null || _busy) return;
    final list = await _withProgress('Asking the server…', (_) => _sync.devices(session));
    if (list != null && mounted) setState(() => _devices = list);
  }

  /// Stage 4d: keep, revoke now, or revoke after it has sent what it
  /// holds, for one other phone; a phone already being revoked can only be
  /// revoked now. Needs the PIN and the recovery code, asked after the
  /// choice.
  Future<void> _choose(BackupDevice d) async {
    final session = context.read<VaultService>().session;
    if (session == null || _busy) return;
    final PhoneDecision? decision = d.restricted
        ? PhoneDecision({d.id: PhoneChoice.revokeNow})
        : await context.read<UnlockProvider>().holdingInactivityLock(() => askOtherPhones(context, [d]));
    if (decision == null || !mounted) return;
    final choices = decision.choices;
    final choice = choices[d.id];
    if (choice == null || choice == PhoneChoice.keep) return;
    if (!await mayChangeSetting(context) || !mounted) return;
    final secret = await _askRecoveryCode(choice == PhoneChoice.revokeNow
        ? Tx.revokingNeedsTheRecoveryCodeThe
        : Tx.thisNeedsTheRecoveryCodeFrom);
    if (secret == null || !mounted) return;
    final ok = await _withProgress(choice == PhoneChoice.revokeNow ? 'Revoking…' : 'Asking the server…', (_) async {
      try {
        await _sync.applyChoices(session, secret, choices, erase: decision.erase);
      } finally {
        CryptoPrimitives.wipe(secret);
      }
      return true;
    });
    if (ok == true) await _loadDevices();
  }

  Future<void> _startOver() async {
    final session = context.read<VaultService>().session;
    if (session == null || _busy) return;
    final released = VaultSync.releasedCount(session);
    if (released > 0) {
      setState(() => _error = ReleasedItemsException(released, 'starting over').message);
      return;
    }
    if (!await mayChangeSetting(context) || !mounted) return;
    final pending = _sync.startOverPending(session);
    // Stage 4d: an erase order not yet received by its phone outlives the
    // old account, but its confirmation can't be shown after it.
    var devices = _devices;
    if (devices == null) {
      try {
        devices = await _sync.devices(session);
      } catch (_) {
        devices = const [];
      }
      if (!mounted) return;
    }
    final note = startOverOrderNote(devices);
    final secret = await _askRecoveryCode((pending
            ? Tx.finishStartingOverTheRestOf
            : Tx.ifAPhoneWithAccessTo) +
        (note == null ? '' : ' $note'));
    if (secret == null || !mounted) return;
    Uint8List? fresh;
    String? invite;
    if (_sync.startOverNeedsNewCode(session) && !VaultSync.hasInvite(session)) {
      // Connected before v3.4, when the invite code wasn't kept.
      invite = await _askInvite();
      if (invite == null || !mounted) {
        CryptoPrimitives.wipe(secret);
        return;
      }
    }
    // Each question is asked when the checks reach it, before anything
    // changes; then the run goes again with the answer.
    RevokedFiles? revokedFiles;
    var withoutOldHistory = false;
    try {
      while (mounted) {
        final r = await _withProgress<Object>('Starting over…', (p) async {
          try {
            return await _sync.startOver(session, secret,
                newSecret: fresh,
                invite: invite,
                revokedFiles: revokedFiles,
                withoutOldHistory: withoutOldHistory,
                onProgress: p);
          } on StartOverLeavesFiles catch (e) {
            return e;
          } on StartOverOldHistoryUnchecked catch (e) {
            return e;
          } on StartOverNeedsNewCode catch (e) {
            return e;
          }
        });
        if (!mounted) return;
        if (r is StartOverLeavesFiles) {
          revokedFiles = await _askLeftBehind(r.count);
          if (revokedFiles == null) break;
          continue;
        }
        if (r is StartOverOldHistoryUnchecked) {
          if (!await _askWithoutOldHistory()) break;
          withoutOldHistory = true;
          continue;
        }
        if (r is StartOverNeedsNewCode) {
          final code = VaultSync.newRecoverySecret();
          final ok = await _confirmRecoverySecret(
            VaultSync.formatRecoverySecret(code),
            intro: Tx.thisIsTheNewRecoveryCode,
          );
          if (!ok || !mounted) {
            CryptoPrimitives.wipe(code);
            break;
          }
          fresh = code;
          continue;
        }
        if (r is StartOverSummary) {
          setState(() {
            _lastRun = r.backup;
            _devices = null;
            _note = Tx.movedToANewBackupAccount(r.broughtBack == 0 ? '' : Tx.xXThatWereOnlyIn(r.broughtBack, r.broughtBack == 1 ? 'file' : 'files'), r.leftBehind == 0 ? '' : Tx.asYouChoseXXThat(r.leftBehind, r.leftBehind == 1 ? 'file' : 'files'), r.oldHistoryChecked ? '' : Tx.theOldBackupSHistoryDid2);
          });
        }
        break;
      }
    } finally {
      CryptoPrimitives.wipe(secret);
      if (fresh != null) CryptoPrimitives.wipe(fresh);
      if (mounted) setState(() {}); // "Finish starting over", if it stopped part-way
    }
  }

  Future<RevokedFiles?> _askLeftBehind(int count) => showLeftBehindDialog(context, count);
  Future<bool> _askWithoutOldHistory() => showWithoutOldHistoryDialog(context);

  String? _note;

  /// The server's invite code, for the new account of "start over"; empty
  /// if the server needs none. Null if cancelled.
  Future<String?> _askInvite() => showVaultDialog<String>(context: context, builder: (_) => const _InviteDialog());

  // Results, notes and errors are shown at the top of the list, but the
  // controls that produce them (restore, free up space, phones) are further
  // down. When one changes, the list goes back up so it is actually seen.
  final _scroll = ScrollController();
  int _feedbackShown = Object.hash(null, null, null);

  void _revealFeedback() {
    final now = Object.hash(_note, _error, _lastRun);
    if (now == _feedbackShown) return;
    _feedbackShown = now;
    if (_note == null && _error == null && _lastRun == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients && _scroll.offset > 0) _scroll.jumpTo(0);
    });
  }

  Widget _torSwitch(bool value, ValueChanged<bool> onChanged) => UiSwitchRow(
        switchKey: Key(Tx.backupTor),
        icon: Icons.vpn_lock_outlined,
        title: 'Connect through Tor',
        detail: Tx.throughOrbotTheServerAndThe,
        value: value,
        onChanged: _busy ? null : onChanged,
      );

  bool get _startOverPending {
    final s = context.read<VaultService>().session;
    return s != null && _sync.startOverPending(s);
  }

  Widget _autoCard(VaultSession session) {
    final auto = context.read<AutoBackup>();
    final on = AutoBackup.isEnabled(session);
    return ValueListenableBuilder<AutoBackupState>(
      valueListenable: auto.state,
      builder: (context, st, _) {
        String line;
        if (!on) {
          line = Tx.offBackUpWithTheButton;
        } else if (st.running) {
          line = st.total == 0 ? 'Backing up…' : 'Backing up ${st.done + 1} of ${st.total}…';
        } else if (st.waitingForNetwork) {
          line = 'Waiting for a connection.';
        } else if (st.lastError != null) {
          line = '${st.lastError} Trying again${st.nextAttempt == null ? ' soon' : ' at ${TimeOfDay.fromDateTime(st.nextAttempt!).format(context)}'}.';
        } else {
          line = 'When something changes, and as soon as there is a connection.';
        }
        return UiSwitchRow(
          switchKey: Key(Tx.autoBackup),
          detailKey: Key(Tx.autoBackupState),
          icon: Icons.autorenew_rounded,
          title: Tx.backUpAutomatically,
          detail: line,
          value: on,
          onChanged: _busy
              ? null
              : (v) => _change(() => auto.setEnabled(session, v)),
        );
      },
    );
  }

  /// The phones that can reach this backup, or the row that loads them.
  List<Widget> _deviceRows() {
    final list = _devices;
    if (list == null) {
      return [
        UiRow(
          key: const Key('devices-load'),
          icon: Icons.devices_outlined,
          title: 'Phones with access',
          onTap: _busy ? null : _loadDevices,
        ),
      ];
    }
    return [
      for (final d in list)
        UiRow(
          key: Key('device-${d.id}'),
          icon: d.revoked != null
              ? Icons.block_rounded
              : (d.isReader
                  ? Icons.computer_outlined
                  : (d.isThisPhone ? Icons.smartphone_outlined : Icons.phone_android_outlined)),
          title: d.isThisPhone ? 'This phone' : (d.isReader ? Tx.readerComputer : 'Another phone'),
          detail: d.isReader ? Tx.opensTheSealedBackupAddedX(dayText(d.added)) : phoneDetail(d),
          chevron: false,
          // The choices for a phone (revoke, erase) are not offered for
          // the reader: it is revoked or joined again from the computer.
          trailing: d.isThisPhone || d.revoked != null || d.isReader
              ? null
              : TextButton(
                  key: Key('revoke-${d.id}'),
                  onPressed: _busy ? null : () => _choose(d),
                  child: Text(d.restricted ? 'Revoke now' : 'Revoke…', style: const TextStyle(color: Ui.alert)),
                ),
        ),
    ];
  }

  String _ago(DateTime t) {
    final d = DateTime.now().difference(t);
    if (d.inMinutes < 1) return 'just now';
    if (d.inHours < 1) return '${d.inMinutes} min ago';
    if (d.inDays < 1) return '${d.inHours} h ago';
    return '${d.inDays} d ago';
  }

  @override
  Widget build(BuildContext context) {
    final session = context.watch<VaultService>().session;
    final status = session == null ? const SyncStatus() : _sync.status(session);
    _revealFeedback();

    // No leaving while the account is being created.
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_rounded, size: 22),
            tooltip: 'Back',
            onPressed: _busy ? null : () => Navigator.pop(context),
          ),
          title: Text(Tx.backup),
        ),
        body: SafeArea(
          child: ListView(
            controller: _scroll,
            padding: const EdgeInsets.only(top: 8, bottom: 24),
            children: [
              if (!status.isConnected) ..._buildConnectForm() else ..._buildConnected(status),
            ],
          ),
        ),
      ),
    );
  }

  /// Progress, the last result, a note or an error, right under the button.
  List<Widget> _feedback() => [
        if (_progress != null) ...[
          const SizedBox(height: 16),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(value: _progressValue, minHeight: 3),
          ),
          const SizedBox(height: 8),
          Text(_progress!, maxLines: 2, overflow: TextOverflow.ellipsis, style: Ui.data()),
        ],
        if (_lastRun != null) ...[
          const SizedBox(height: 14),
          _resultCard(_lastRun!),
        ],
        if (_note != null) ...[
          const SizedBox(height: 12),
          _okCard(_note!, key: Key(Tx.backupNote)),
        ],
        if (_error != null) ...[
          const SizedBox(height: 14),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Padding(
              padding: EdgeInsets.only(top: 1),
              child: Icon(Icons.error_outline_rounded, color: Ui.alert, size: 18),
            ),
            const SizedBox(width: 8),
            Expanded(child: Text(_error!, style: Ui.detail(color: Ui.alert))),
          ]),
        ],
      ];

  List<Widget> _buildConnectForm() => [
        Padding(
          padding: const EdgeInsets.fromLTRB(Ui.gutter, 8, Ui.gutter, 0),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(Tx.backUpToAServerYou, style: Ui.title()),
            const SizedBox(height: 10),
            Text(
              Tx.filesAreEncryptedOnThisPhone,
              style: Ui.body(color: Ui.ink2, size: 15),
            ),
            const SizedBox(height: 28),
            _field(_server, 'Server address', Tx.httpsBackupExampleOrg, TextInputType.url),
            const SizedBox(height: 6),
            Text(
              'If you were given an address with #pin= at the end, paste all of it: '
              'then this phone talks only to that server.',
              style: Ui.detail(color: Ui.ink3),
            ),
            const SizedBox(height: 12),
            _field(_invite, 'Invite code (if the server needs one)', '', TextInputType.text),
            const SizedBox(height: 8),
          ]),
        ),
        UiGroup(margin: const EdgeInsets.fromLTRB(Ui.gutter, 8, Ui.gutter, 16), children: [
          _torSwitch(_tor, (v) => setState(() => _tor = v)),
        ]),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Ui.gutter),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            _primaryButton('Connect', _busy ? null : _connect),
            ..._feedback(),
            const SizedBox(height: 16),
            Text(
              'Use a server run by someone you trust, such as your newsroom or organisation.',
              style: Ui.detail(color: Ui.ink3),
            ),
          ]),
        ),
      ];

  List<Widget> _buildConnected(SyncStatus status) {
    final s = context.read<VaultService>().session;
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(Ui.gutter, 4, Ui.gutter, 20),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(VaultSync.displayAddress(status.server ?? ''),
              style: Ui.data(), maxLines: 1, overflow: TextOverflow.ellipsis),
          if (s != null) ...[
            const SizedBox(height: 4),
            Text(
              VaultSync.isPinned(s)
                  ? 'Pinned: only this server can answer.'
                  : 'Not pinned: any valid certificate for this address is accepted.',
              key: Key(Tx.backupPinState),
              style: Ui.detail(color: VaultSync.isPinned(s) ? Ui.ink3 : Ui.alert),
            ),
          ],
          const SizedBox(height: 8),
          Text(
            status.lastBackup == null
                ? Tx.notBackedUpYet
                : Tx.lastBackupXXX(_ago(status.lastBackup!), status.lastItemCount, status.lastItemCount == 1 ? 'item' : 'items'),
            style: Ui.heading(),
          ),
          const SizedBox(height: 18),
          _primaryButton(Tx.backUpNow, _busy ? null : _backupNow),
          ..._feedback(),
          if (s != null && VaultSync.alarms(s).isNotEmpty) ...[
            const SizedBox(height: 14),
            // Every alarm not yet read, each with its own button: a newer
            // one of another kind never hides an older one.
            Column(
              key: Key(Tx.backupAlarm),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (i, a) in VaultSync.alarms(s).indexed) ...[
                  if (i > 0) const SizedBox(height: 10),
                  _alarmCard(s, a),
                ],
              ],
            ),
          ],
        ]),
      ),
      if (s != null)
        UiGroup(label: 'Automatic', children: [
          _autoCard(s),
          UiSwitchRow(
            switchKey: const Key('previews-first'),
            icon: Icons.photo_size_select_small_outlined,
            title: 'Small previews first',
            detail: 'New photos, videos and recordings go up small first, then in full.',
            value: VaultSync.previewsFirst(s),
            onChanged: _busy ? null : (v) => _change(() => _sync.setPreviewsFirst(s, v)),
          ),
          UiSwitchRow(
            switchKey: const Key('originals-wifi'),
            icon: Icons.wifi_rounded,
            title: 'Full size only on Wi-Fi',
            detail: 'Large originals wait for Wi-Fi.',
            value: VaultSync.originalsOnWifiOnly(s),
            onChanged: _busy ? null : (v) => _change(() => _sync.setOriginalsOnWifiOnly(s, v)),
          ),
          _lockedCard(s),
          _torSwitch(VaultSync.usesTor(s), (v) async {
            if (v) {
              final problem = await VaultSync.findTor();
              if (problem != null) {
                if (mounted) setState(() => _error = problem);
                return;
              }
            }
            await _change(() async {
              await _sync.setTor(s, v);
              _error = null;
            });
          }),
        ]),
      if (s != null) UiGroup(label: 'On this phone', children: _keepRows(s)),
      if (s != null && (SealedSettings.isOn(s) || SealedSettings.offer(s) != null))
        UiGroup(label: Tx.sealed, children: _sealedRows(s)),
      UiGroup(label: 'Restore', children: [
        UiRow(
          key: const Key('restore-missing'),
          icon: Icons.download_for_offline_outlined,
          title: Tx.restoreFilesFromTheBackup,
          detailKey: const Key('restore-warning'),
          detail: s == null || VaultSync.unreadableAtRestore(s) == 0
              ? null
              : _unreadableNote(VaultSync.unreadableAtRestore(s)).trim(),
          onTap: _busy ? null : _restoreMissing,
        ),
        UiRow(
          key: const Key('history-open'),
          icon: Icons.history_rounded,
          title: 'Version history',
          onTap: _busy
              ? null
              : () => pushVaultRoute(context, MaterialPageRoute(builder: (_) => const BackupHistoryScreen())),
        ),
        UiRow(
          key: const Key('free-space'),
          icon: Icons.cleaning_services_outlined,
          title: 'Free up server space',
          onTap: _busy ? null : _freeUpSpace,
        ),
      ]),
      UiGroup(label: 'Phones', children: _deviceRows()),
      UiGroup(label: 'If a phone is taken', children: [
        UiRow(
          key: const Key('start-over'),
          icon: Icons.gpp_maybe_outlined,
          title: _startOverPending ? 'Finish starting over' : 'Start over on a new account',
          detail: Tx.newKeysTheOldAccountIs,
          onTap: _busy ? null : _startOver,
        ),
        UiRow(
          icon: Icons.link_off_rounded,
          title: 'Disconnect',
          detail: 'This phone forgets the account. Nothing on the server is deleted.',
          onTap: _busy ? null : _disconnect,
        ),
      ]),
    ];
  }

  /// Sealed mode: the reader key this vault seals to, or one offered from
  /// the backup log, waiting for the owner to compare its fingerprint.
  List<Widget> _sealedRows(VaultSession s) {
    final offer = SealedSettings.offer(s);
    final fp = SealedSettings.fingerprint(s);
    return [
      if (fp != null)
        UiRow(
          key: Key(Tx.sealedOn),
          icon: Icons.lock_outline_rounded,
          title: Tx.sealedToReaderX(fp),
          detail: SealedSettings.needsStartOver(s)
              ? Tx.notFinishedWhatThisVaultBacked
              : Tx.newBackupsAreSealedThisPhone,
          chevron: false,
        ),
      if (offer != null)
        Padding(
          key: Key(Tx.sealedOffer),
          padding: const EdgeInsets.fromLTRB(Ui.gutter, 10, Ui.gutter, 12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(
              offer['on'] == true
                  ? Tx.aReaderKeyWasPublishedFor(offer['fp'])
                  : Tx.theReaderAskedWithYourRecovery,
              style: Ui.detail(),
            ),
            const SizedBox(height: 8),
            Row(children: [
              TextButton(
                key: Key(Tx.sealedAccept),
                onPressed: _busy ? null : () => _change(() => _sync.acceptReaderKey(s)),
                child: Text(offer['on'] == true ? 'Seal to this key' : 'Stop sealing'),
              ),
              TextButton(
                key: Key(Tx.sealedDecline),
                onPressed: _busy ? null : () => _change(() => _sync.declineReaderKey(s)),
                child: const Text('Not now'),
              ),
            ]),
          ]),
        ),
    ];
  }

  static String _keepName(KeepSettings k) => switch (k.mode) {
        KeepMode.everything => 'Everything',
        KeepMode.recent => k.capBytes == null
            ? 'Recent (added in the last ${KeepSettings.recentDays} days)'
            : 'Recent, at most ${formatBytes(k.capBytes!)} of originals',
        KeepMode.previewsOnly => 'Previews only',
        KeepMode.nothing => Tx.nothingSealed,
      };

  List<Widget> _keepRows(VaultSession s) {
    final k = VaultSync.keepSettings(s);
    final released = VaultSync.fetchableCount(s);
    final sealedItems = VaultSync.sealedCount(s);
    return [
      UiRow(
        key: const Key('keep-setting'),
        icon: Icons.phone_android_outlined,
        title: 'Keep on this phone',
        detail: _keepName(k),
        onTap: _busy ? null : () => _chooseKeep(s),
      ),
      if (k.hold)
        Padding(
          key: const Key('keep-hold'),
          padding: const EdgeInsets.fromLTRB(Ui.gutter, 6, Ui.gutter, 10),
          child: Text(
            Tx.keepingLessIsOffAnAlarm,
            style: Ui.detail(color: Ui.alert),
          ),
        ),
      if (sealedItems > 0)
        UiRow(
          key: Key(Tx.sealedCount),
          icon: Icons.lock_outline_rounded,
          title: Tx.xXSealed(sealedItems, sealedItems == 1 ? 'item' : 'items'),
          detail: Tx.onlyTheReaderOnYourComputer(sealedItems == 1 ? 'it' : 'them'),
          chevron: false,
        ),
      if (released > 0)
        UiRow(
          key: const Key('fetch-all'),
          icon: Icons.cloud_download_outlined,
          title: 'Fetch everything back',
          detail: Tx.xXFullSizeOnlyIn(released, released == 1 ? 'item has its' : 'items have their'),
          onTap: _busy ? null : _fetchAll,
        ),
    ];
  }

  /// What keeping less means, shown before it is turned on.
  static final String keepWarning =
      Tx.theFullSizeOfEachPhoto;

  /// What keeping less means in sealed mode.
  static final String sealedKeepWarning =
      Tx.onceTheBackupIsShownTo;

  Future<void> _chooseKeep(VaultSession s) async {
    final now = VaultSync.keepSettings(s);
    final sealed = SealedSettings.isOn(s);
    final cap = TextEditingController(text: now.capBytes == null ? '' : '${now.capBytes! >> 20}');
    final mode = await showVaultDialog<KeepMode>(
      context: context,
      builder: (ctx) => SimpleDialog(
        key: const Key('keep-choose'),
        title: const Text('Keep on this phone'),
        children: [
          for (final (m, title, detail) in [
            if (!sealed) (KeepMode.everything, 'Everything', 'Every full size stays on this phone.'),
            (KeepMode.recent, 'Recent', 'Items added in the last ${KeepSettings.recentDays} days stay full size.'),
            (KeepMode.previewsOnly, 'Previews only', 'Smaller copies of photos, videos and recordings.'),
            if (sealed) (KeepMode.nothing, 'Nothing', Tx.noCopyNoTitleOnlyThe),
          ])
            SimpleDialogOption(
              key: Key('keep-${m.name}'),
              onPressed: () => Navigator.pop(ctx, m),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(title, style: Ui.body()),
                Text(detail, style: Ui.detail()),
              ]),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
            child: TextField(
              key: const Key('keep-cap'),
              controller: cap,
              enableIMEPersonalizedLearning: false,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'Recent: most MB of originals (optional)',
              ),
            ),
          ),
        ],
      ),
    );
    if (mode == null || !mounted) return;
    final mb = int.tryParse(cap.text.trim());
    final capBytes = mode == KeepMode.recent && mb != null && mb > 0 ? mb << 20 : null;
    if (mode != KeepMode.everything) {
      final ok = await showVaultDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          key: const Key('keep-warning'),
          title: const Text('Keep less on this phone?'),
          content: SingleChildScrollView(
            child: Text(sealed ? sealedKeepWarning : keepWarning, style: AppFonts.ui(color: Ui.ink2, fontSize: 13, height: 1.4)),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            TextButton(key: const Key('keep-confirm'), onPressed: () => Navigator.pop(ctx, true), child: const Text('Keep less')),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    await _change(() => _sync.setKeep(s, mode, capBytes: capBytes));
  }

  Future<void> _fetchAll() async {
    final vault = context.read<VaultService>();
    final session = vault.session;
    if (session == null || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _progress = 'Fetching…';
      _progressValue = null;
    });
    try {
      final ids = [for (final e in session.entries) if (e.isReleased) e.item.id];
      for (var i = 0; i < ids.length; i++) {
        if (mounted) setState(() => _progress = 'Fetching ${i + 1} of ${ids.length}…');
        await vault.whileBusy(() => fetchOriginal(session, ids[i]));
      }
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
          _note = 'Everything is full size on this phone again.';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
          _error = e is SyncSetupException ? e.message : 'Not everything could be brought back ($e).';
        });
      }
    }
  }

  /// See [RestoreSummary.conflicts].
  static String _conflictNote(int n) => n == 0
      ? ''
      : ' $n ${n == 1 ? 'file was' : 'files were'} changed on two phones at the same time: the later change '
          'is the current one, the other is kept in Version history.';

  /// See [RestoreSummary.sealed].
  static String _sealedNote(int n) => n == 0
      ? ''
      : Tx.xSealedXInTheBackup(n, n == 1 ? 'file is' : 'files are', n == 1 ? 'it' : 'them');

  /// See [RestoreSummary.unreadable].
  static String _unreadableNote(int n) => n == 0
      ? ''
      : Tx.xXInTheBackupS(n, n == 1 ? 'record' : 'records', n == 1 ? 'was' : 'were');

  Widget _resultCard(BackupSummary s) {
    if (s.queueFull) {
      return _okCard(Tx.noConnectionAndTheUploadQueue(s.queued == 0 ? 'nothing more was queued' : '${s.queued} ${s.queued == 1 ? 'item was' : 'items were'} queued'));
    }
    if (s.queued > 0 && s.uploaded == 0) {
      return _okCard(Tx.noConnectionXXQueuedAnd(s.queued, s.queued == 1 ? 'item is' : 'items are'));
    }
    final parts = <String>[
      '${s.uploaded} sent',
      if (s.previews > 0) '${s.previews} ${s.previews == 1 ? 'preview' : 'previews'} sent first',
      if (s.unchanged > 0) '${s.unchanged} already up to date',
      if (s.removed > 0) '${s.removed} removed',
      if (s.waitingForWifi > 0) '${s.waitingForWifi} full-size ${s.waitingForWifi == 1 ? 'original waits' : 'originals wait'} for Wi-Fi',
      if (s.released > 0)
        Tx.xFullSizeXNowOnly(s.released, s.released == 1 ? 'original is' : 'originals are', formatBytes(s.releasedBytes)),
      if (s.fetchedBack > 0) '${s.fetchedBack} brought back to this phone in full',
      if (s.noData > 0)
        '${s.noData} ${s.noData == 1 ? 'item was' : 'items were'} not sent: '
            '${s.noData == 1 ? 'its content is' : 'their content is'} missing on this phone',
    ];
    final free = _freeInVault;
    return _okCard(
      Tx.backupFinishedXXSentIn(parts.join(', '), formatBytes(s.wireBytes), s.elapsed.inSeconds, s.released > 0 && free != null ? Tx.theVaultNowHasXFree(formatBytes(free)) : ''),
      key: Key(Tx.backupResult),
    );
  }

  /// What the checks found wrong with the server, until the user says
  /// they have seen it. Anyone may read it; putting it away takes the PIN,
  /// as a setting does, so that nobody else hides it from the owner.
  Widget _alarmCard(VaultSession s, BackupAlarm a) => Container(
        key: Key(Tx.backupAlarmX(a.kind)),
        padding: const EdgeInsets.fromLTRB(12, 12, 8, 4),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: Ui.alert.withValues(alpha: 0.6)),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Padding(
              padding: EdgeInsets.only(top: 1),
              child: Icon(Icons.report_gmailerrorred_rounded, color: Ui.alert, size: 18),
            ),
            const SizedBox(width: 8),
            Expanded(child: Text(a.message, style: Ui.detail(color: Ui.ink))),
          ]),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              key: Key(Tx.backupAlarmDismiss),
              onPressed: _busy
                  ? null
                  : () => _change(() async {
                        await _sync.dismissAlarm(s, a.kind);
                        if (mounted) setState(() {});
                      }),
              child: const Text('I have read this'),
            ),
          ),
        ]),
      );

  Widget _okCard(String text, {Key? key}) => Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Padding(
          padding: EdgeInsets.only(top: 1),
          child: Icon(Icons.check_rounded, color: Ui.ink2, size: 18),
        ),
        const SizedBox(width: 8),
        Expanded(child: Text(text, key: key, style: Ui.detail(color: Ui.ink))),
      ]);

  /// Locked upload: the switch, what the queue holds, and the stop code.
  Widget _lockedCard(VaultSession s) {
    return FutureBuilder<OutboxStatus?>(
      future: _sync.claimQueue(s).then((_) => _sync.queueStatus(s)),
      builder: (context, snap) {
        final on = VaultSync.lockedUpload(s);
        final q = snap.data;
        final String line;
        if (!on) {
          line = Tx.offBackupRunsOnlyWhileThe;
        } else if (q == null) {
          // No queue of this vault's on the phone: never set up, or cleared
          // (another vault was opened, the stop code, "Clear cache").
          line = Tx.onButNotSetUpOn;
        } else if (q.count > 0) {
          line = 'On: ${formatBytes(q.bytes)} waiting for a signal.';
        } else {
          line = Tx.onWithNoSignalNewThings;
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            UiSwitchRow(
              switchKey: const Key('locked-upload'),
              detailKey: const Key('locked-upload-state'),
              icon: Icons.lock_clock_outlined,
              title: 'Keep uploading while locked',
              detail: line,
              value: on,
              onChanged: _busy ? null : (v) => _change(() => _sync.setLockedUpload(s, v)),
            ),
            if (on) ...[
              const Divider(height: 0.6, thickness: 0.6, indent: 52),
              UiRow(
                key: const Key('stop-code'),
                icon: Icons.front_hand_outlined,
                title: VaultSync.hasStopCode(s) ? Tx.changeTheStopCode : Tx.setAStopCode,
                onTap: _busy ? null : () => _setStopCode(s),
              ),
            ],
          ],
        );
      },
    );
  }

  /// The stop code: typed on the lock screen, it looks like a wrong PIN
  /// and wipes the queue and its login.
  Future<void> _setStopCode(VaultSession s) async {
    if (!await mayChangeSetting(context) || !mounted) return;
    final had = VaultSync.hasStopCode(s);
    // Typed on the lock screen's keypad, so set on the same keypad.
    final result = await askNewPin(
      context,
      title: Tx.stopCode,
      hint: Tx.ifYouTypeThisCodeOn,
      minLength: 6,
      allowRemove: had,
    );
    if (result == null) return;
    if (!mounted) {
      CryptoPrimitives.wipe(result);
      return;
    }
    try {
      final inForce = await _sync.setStopCode(s, result.isEmpty ? null : result).whenComplete(() => CryptoPrimitives.wipe(result));
      if (mounted) {
        setState(() => _note = result.isEmpty
            ? Tx.stopCodeRemoved
            : inForce
                ? Tx.stopCodeSet
                : Tx.stopCodeSavedItWorksOnce);
      }
    } on CredentialInUseException {
      // Saying why would tell whoever tried that the code opens something.
      if (!mounted) return;
      await context.read<UnlockProvider>().registerRefusedPin();
      if (mounted) setState(() => _error = "That code can't be used. Choose a different one.");
    }
  }

  Widget _field(
    TextEditingController c,
    String label,
    String hint,
    TextInputType type,
  ) => TextField(
    enableIMEPersonalizedLearning:
        false, // keep vault text out of keyboard learning
    controller: c,
    enabled: !_busy,
    keyboardType: type,
    autocorrect: false,
    enableSuggestions: false,
    inputFormatters: [FilteringTextInputFormatter.deny(RegExp(r'\s'))],
    style: Ui.body(size: 15),
    decoration: InputDecoration(
      labelText: label,
      hintText: hint,
    ),
  );

  Widget _primaryButton(String label, VoidCallback? onPressed) => SizedBox(
        width: double.infinity,
        child: ElevatedButton(onPressed: onPressed, child: Text(label)),
      );
}

/// For "start over": the old backup holds [count] files that revoked phones
/// saved and this vault doesn't have. Null: cancel. The safe choice has the
/// focus.
Future<RevokedFiles?> showLeftBehindDialog(BuildContext context, int count) => showVaultDialog<RevokedFiles>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(Tx.filesOnlyTheOldBackupHas),
        content: Text(
          Tx.theOldBackupHoldsXX(count, count == 1 ? 'file' : 'files', count == 1 ? 'is' : 'are', count == 1 ? 'a phone' : 'phones'),
          style: Ui.detail(color: Ui.ink2),
        ),
        actions: [
          TextButton(
            key: const Key('left-behind-cancel'),
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          TextButton(
            key: const Key('left-behind-leave'),
            onPressed: () => Navigator.pop(ctx, RevokedFiles.leave),
            child: const Text('Leave them', style: TextStyle(color: Ui.alert)),
          ),
          TextButton(
            key: const Key('left-behind-bring'),
            autofocus: true,
            onPressed: () => Navigator.pop(ctx, RevokedFiles.bringBack),
            child: const Text('Bring them back too'),
          ),
        ],
      ),
    );

/// The old backup's history fails its checks. True: go on without it.
Future<bool> showWithoutOldHistoryDialog(BuildContext context) async =>
    await showVaultDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(Tx.theOldBackupCanTBe),
        content: Text(
          Tx.theOldBackupSHistoryDid,
          style: Ui.detail(color: Ui.ink2),
        ),
        actions: [
          TextButton(
            key: const Key('old-history-cancel'),
            autofocus: true,
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            key: const Key('old-history-go-on'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Go on without it', style: TextStyle(color: Ui.alert)),
          ),
        ],
      ),
    ) ==
    true;

/// Asks for the backup's recovery code, for something that needs it
/// (revoking, starting over, removing from the server). Never kept.
Future<Uint8List?> askBackupRecoveryCode(BuildContext context, String why) =>
    context.read<UnlockProvider>().holdingInactivityLock(() => showRecoveryInputDialog(context, why));

/// The prompt itself: the code typed, parsed, or null if cancelled.
Future<Uint8List?> showRecoveryInputDialog(BuildContext context, String why) =>
    showVaultDialog<Uint8List>(context: context, builder: (_) => _RecoveryInputDialog(why: why));

/// The recovery-code prompt. Owns its text controller, so the controller
/// lives as long as the dialog, closing animation included. (Disposed by
/// the caller as soon as the dialog returned, as before, it was still used
/// by the closing animation's frames, and Flutter threw.)
class _RecoveryInputDialog extends StatefulWidget {
  final String why;
  const _RecoveryInputDialog({required this.why});

  @override
  State<_RecoveryInputDialog> createState() => _RecoveryInputDialogState();
}

class _RecoveryInputDialogState extends State<_RecoveryInputDialog> {
  final _c = TextEditingController();
  String? _problem;

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        // Scrolls: with the keyboard up, a long explanation doesn't fit.
        scrollable: true,
        title: Text(Tx.recoveryCode),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.why, style: AppFonts.ui(fontSize: 13, color: Ui.ink2)),
            const SizedBox(height: 12),
            TextField(
              key: Key(Tx.recoveryInput),
              controller: _c,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              maxLines: 3,
              minLines: 2,
              style: AppFonts.firaCode(fontSize: 13, color: Ui.ink),
              decoration: InputDecoration(
                hintText: 'xxxx xxxx xxxx …',
                hintStyle: AppFonts.firaCode(fontSize: 13, color: Ui.ink3),
                errorText: _problem,
                filled: true,
                fillColor: Ui.canvas,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          TextButton(
            key: Key(Tx.recoveryOk),
            onPressed: () {
              final secret = VaultSync.parseRecoverySecret(_c.text);
              if (secret == null) {
                setState(() => _problem = Tx.thatIsNotARecoveryCode);
                return;
              }
              popVaultRoute(context, secret);
            },
            child: const Text('Continue'),
          ),
        ],
      );
}

/// Shows the recovery code, then hides it and asks for two of its groups,
/// chosen at random, so confirming proves the code was written down.
/// Owns its text controllers, so they live exactly as long as the dialog
/// (including its closing animation).
class _RecoveryCodeDialog extends StatefulWidget {
  final String code;
  final String? intro;
  const _RecoveryCodeDialog({required this.code, this.intro});

  @override
  State<_RecoveryCodeDialog> createState() => _RecoveryCodeDialogState();
}

class _RecoveryCodeDialogState extends State<_RecoveryCodeDialog> {
  late final List<String> _groups = widget.code.split(' ');
  late final List<int> _asked = () {
    final r = Random.secure();
    final a = r.nextInt(_groups.length);
    var b = r.nextInt(_groups.length - 1);
    if (b >= a) b++;
    return a < b ? [a, b] : [b, a];
  }();
  final List<TextEditingController> _typed = [TextEditingController(), TextEditingController()];
  bool _checking = false;

  @override
  void dispose() {
    for (final c in _typed) {
      c.dispose();
    }
    super.dispose();
  }

  bool get _matches => [
        for (var i = 0; i < 2; i++) _typed[i].text.trim().toLowerCase() == _groups[_asked[i]],
      ].every((ok) => ok);

  ButtonStyle get _primary => ElevatedButton.styleFrom(
        backgroundColor: Ui.signal,
        foregroundColor: Ui.canvas,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      );

  Widget _field(int i) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: TextField(
          key: Key(Tx.recoveryGroupX(i)),
          controller: _typed[i],
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          onChanged: (_) => setState(() {}),
          style: AppFonts.firaCode(color: Ui.ink),
          decoration: InputDecoration(
            labelText: 'Group ${_asked[i] + 1} of ${_groups.length}',
            labelStyle: AppFonts.ui(color: Ui.ink2),
            filled: true,
            fillColor: Ui.canvas,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final showCode = !_checking;
    return AlertDialog(
      title: Text(
        showCode ? 'Write this down first' : 'Check what you wrote',
        style: AppFonts.ui(color: Ui.ink, fontWeight: FontWeight.w500),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: showCode
              ? [
                  Text(
                    widget.intro ??
                        Tx.thisRecoveryCodeIsTheOnly,
                    style: AppFonts.ui(fontSize: 13, color: Ui.ink2),
                  ),
                  const SizedBox(height: 16),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: Ui.canvas,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Ui.signal.withValues(alpha: 0.4)),
                    ),
                    // Not selectable: the clipboard (and keyboard clipboard
                    // history) is the last place this code should end up.
                    // Not readable by accessibility services either: any
                    // app granted that permission could read it off the
                    // screen, and this code can delete the backup.
                    child: HiddenCode(
                      widget.code,
                      key: Key(Tx.recoveryCode2),
                      style: AppFonts.firaCode(fontSize: 15, color: Ui.ink, height: 1.7),
                    ),
                  ),
                ]
              : [
                  Text(
                    'Type these two groups from your paper copy. The groups are counted from 1, left to right.',
                    style: AppFonts.ui(fontSize: 13, color: Ui.ink2),
                  ),
                  const SizedBox(height: 14),
                  _field(0),
                  _field(1),
                ],
        ),
      ),
      actions: showCode
          ? [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text('Cancel', style: AppFonts.ui(color: Ui.ink2)),
              ),
              ElevatedButton(
                key: Key(Tx.recoveryWritten),
                style: _primary,
                onPressed: () => setState(() => _checking = true),
                child: Text('I wrote it down', style: AppFonts.ui(fontWeight: FontWeight.w500)),
              ),
            ]
          : [
              TextButton(
                onPressed: () => setState(() => _checking = false),
                child: Text('Show the code again', style: AppFonts.ui(color: Ui.ink2)),
              ),
              ElevatedButton(
                key: Key(Tx.recoveryConfirm),
                style: _primary,
                onPressed: _matches ? () => Navigator.pop(context, true) : null,
                child: Text('Confirm', style: AppFonts.ui(fontWeight: FontWeight.w500)),
              ),
            ],
    );
  }
}

/// Asks for the server's invite code (for "start over"). Owns its text
/// controller, so it lives through the closing animation.
class _InviteDialog extends StatefulWidget {
  const _InviteDialog();

  @override
  State<_InviteDialog> createState() => _InviteDialogState();
}

class _InviteDialogState extends State<_InviteDialog> {
  final _c = TextEditingController();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        scrollable: true,
        title: const Text('Invite code'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('The new account is made on the same server. If it needs an invite code, type it here; '
              'otherwise leave this empty.', style: AppFonts.ui(fontSize: 13, color: Ui.ink2)),
          const SizedBox(height: 12),
          TextField(
            key: const Key('start-over-invite'),
            controller: _c,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          TextButton(
            key: const Key('start-over-invite-ok'),
            onPressed: () => Navigator.pop(context, _c.text.trim()),
            child: const Text('Continue'),
          ),
        ],
      );
}

/// Stage 4d: said before "Start over" when an erase order has not reached
/// its phone yet.
String? startOverOrderNote(List<BackupDevice> devices) {
  if (devices.any((d) => d.eraseStatus == OrderStatus.ordered)) {
    return Tx.anEraseOrderForAnotherPhone;
  }
  if (devices.any((d) => d.eraseStatus == OrderStatus.delivered)) {
    return Tx.anotherPhoneReceivedAnEraseOrder;
  }
  return null;
}
