import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../theme/pin_pad.dart';
import '../vault/crypto_primitives.dart';
import '../vault/pin_policy.dart';
import '../navigation/vault_routes.dart';
import '../providers/unlock_provider.dart';
import '../services/vault_service.dart';
import '../sync/vault_sync.dart';
import '../theme/app_fonts.dart';
import '../vault/vault_container.dart';
import 'move_in_screen.dart';
import 'other_phones.dart';
import '../cover/gallery_home_screen.dart';
import 'vault_home_screen.dart';
import '../theme/ui.dart';
import '../services/security_channel_service.dart';

/// First-run setup: choose the PIN that encrypts the vault, or restore a
/// backed-up vault onto this phone (server address and recovery code; the
/// files come straight into the new vault, never onto storage).
///
/// The PIN is the key. It is never stored, so there is no reset. A decoy
/// vault with its own PIN can be added later from Settings.
/// The starting sizes offered at setup, in MB.
const List<int> vaultSizes = [128, 256, 512, 1024, 2048];

/// [mb] in the container's 64 KB pieces.
int vaultChunks(int mb) => mb * 1024 * 1024 ~/ ContainerLayout.chunkSize;

class SetupScreen extends StatefulWidget {
  const SetupScreen({super.key});

  @override
  State<SetupScreen> createState() => _SetupScreenState();
}

class _SetupScreenState extends State<SetupScreen> {
  // PINs, the recovery code and transfer codes are typed here: block
  // screenshots, screen recording and the recents preview, as the lock
  // screen does.
  @override
  void initState() {
    super.initState();
    SecurityChannelService.setSecureFlag(true);
  }

  static const int _minPinLen = PinPolicy.minLength;

  // The PIN is typed on the app's own keypad, as bytes (see PinPad).
  final PinBuffer _pin = PinBuffer(max: PinPolicy.maxNewLength);
  final PinBuffer _pinConfirm = PinBuffer(max: PinPolicy.maxNewLength);

  /// Which of the two PIN boxes the keypad types into.
  bool _typingConfirm = false;

  final TextEditingController _server = TextEditingController();
  final TextEditingController _code = TextEditingController();

  String? _errorMessage;
  bool _busy = false;
  double? _progress;
  String _progressText = 'Preparing secure storage…';

  /// The vault's starting size, in MB (see [vaultSizes]).
  int _sizeMb = 256;

  /// Restoring from a backup instead of starting empty.
  bool _restore = false;
  bool _tor = false;

  /// The vault created for a restore that didn't finish (no signal): trying
  /// again carries on into it.
  VaultSession? _restoreInto;

  @override
  void dispose() {
    _pin.dispose();
    _pinConfirm.dispose();
    _server.dispose();
    _code.dispose();
    SecurityChannelService.setSecureFlag(false);
    super.dispose();
  }

  void _submit() {
    if (_busy) return;
    if (_restore) {
      try {
        VaultSync.normalizeServer(_server.text);
      } on SyncSetupException catch (e) {
        setState(() => _errorMessage = e.message);
        return;
      }
      if (VaultSync.parseRecoverySecret(_code.text) == null) {
        setState(() => _errorMessage = 'Enter the recovery code: 16 groups of 4 characters.');
        return;
      }
      if (_restoreInto != null) {
        _runRestore(_restoreInto!);
        return;
      }
    }
    if (_pin.length < _minPinLen) {
      setState(() {
        _typingConfirm = false;
        _errorMessage = 'Use $_minPinLen to ${PinPolicy.maxNewLength} characters. Letters and symbols make it much stronger.';
      });
      return;
    }
    if (!_typingConfirm) {
      // "Next": on to the confirmation box.
      setState(() {
        _typingConfirm = true;
        _errorMessage = null;
      });
      return;
    }
    if (!_pin.sameAs(_pinConfirm)) {
      _pinConfirm.clear();
      setState(() {
        _typingConfirm = true;
        _errorMessage = 'The two entries do not match.';
      });
      return;
    }
    _pinConfirm.clear();
    _createVault(_pin.take());
  }

  /// [pin] is wiped once the vault is made (or making it failed).
  Future<void> _createVault(Uint8List pin) async {
    final vault = context.read<VaultService>();
    final unlock = context.read<UnlockProvider>();
    FocusScope.of(context).unfocus();
    setState(() {
      _errorMessage = null;
      _busy = true;
      _progress = 0;
    });
    try {
      // Larger than the size every earlier version used: check the room.
      final free = _sizeMb > 256 ? await SecurityChannelService.freeBytes() : null;
      if (free != null && free < _sizeMb * 1024 * 1024 + 200 * 1024 * 1024) {
        CryptoPrimitives.wipe(pin);
        if (mounted) {
          setState(() {
            _busy = false;
            _progress = null;
            _typingConfirm = false;
            _errorMessage = 'There is not enough free space on this phone for $_sizeMb MB. Choose a smaller size.';
          });
        }
        return;
      }
      final VaultSession session;
      try {
        session = await vault.create(
          pin: pin,
          initialChunks: vaultChunks(_sizeMb),
          onProgress: (p) {
            if (mounted) setState(() => _progress = p);
          },
        );
      } finally {
        CryptoPrimitives.wipe(pin);
      }

      await unlock.onSetupComplete();
      if (!mounted) return;
      if (_restore) {
        _restoreInto = session;
        await _runRestore(session);
        return;
      }
      _open(session);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
          _errorMessage = 'Setup failed: $e';
        });
      }
    }
  }

  /// Brings the backed-up files into [session]. Can be repeated after a
  /// failure; files already restored aren't fetched again.
  Future<void> _runRestore(VaultSession session) async {
    final vault = context.read<VaultService>();
    final unlock = context.read<UnlockProvider>();
    final sync = VaultSync();
    final secret = VaultSync.parseRecoverySecret(_code.text)!;
    setState(() {
      _busy = true;
      _errorMessage = null;
      _progress = null;
      _progressText = 'Finding your backup…';
    });
    void progress(int done, int total, String title) {
      unlock.onUserActivity();
      if (!mounted) return;
      setState(() {
        _progress = total == 0 ? 1 : done / total;
        _progressText = done >= total ? 'Finishing…' : 'Restoring ${done + 1} of $total: $title';
      });
    }

    try {
      final RestoreSummary r = await vault.whileBusy(() => sync.status(session).isConnected
          ? sync.restoreMissing(session, onProgress: progress)
          : sync.recoverInto(session, server: _server.text, recoverySecret: secret, tor: _tor, onProgress: progress));
      _code.clear();
      if (!mounted) return;
      if (r.failed.isNotEmpty) {
        setState(() {
          _busy = false;
          _errorMessage = '${r.failed.length} files could not be restored. Try again, or open the vault and '
              'restore them later from Backup.';
        });
        return;
      }
      // Sealed mode: what the restore left in the backup, said, not skipped
      // silently.
      if (r.sealed > 0) {
        await unlock.holdingInactivityLock(() => tellSealedSkipped(context, r.sealed));
        if (!mounted) return;
      }
      // Stage 4d: the other phones of this backup (the one this replaces,
      // most likely), while the recovery code is still in hand.
      setState(() => _progressText = 'Looking for other phones…');
      await _otherPhones(session, sync, secret);
      _open(session);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
          _errorMessage = e is SyncSetupException ? e.message : 'The restore stopped: $e. Try again to carry on.';
        });
      }
    } finally {
      CryptoPrimitives.wipe(secret);
    }
  }

  /// Asks what happens to each other phone that is neither revoked nor
  /// being revoked: keep, revoke now, or revoke after it has sent what it
  /// holds, and does it with [secret]. Nothing is chosen beforehand;
  /// "Decide later" changes nothing. Without a connection now, it is left
  /// for Backup › Phones.
  Future<void> _otherPhones(VaultSession session, VaultSync sync, Uint8List secret) async {
    final unlock = context.read<UnlockProvider>();
    List<BackupDevice> others;
    try {
      others = [for (final d in await sync.devices(session)) if (!d.isThisPhone && d.isActive && !d.isReader) d];
    } catch (_) {
      return;
    }
    String? problem;
    while (others.isNotEmpty && mounted && session.isOpen) {
      if (problem != null) {
        final p = problem;
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            content: Text(p, style: Ui.detail()),
            actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
          ),
        );
        if (!mounted) return;
      }
      if (!mounted) return;
      final ctx = context;
      final choices = await unlock.holdingInactivityLock(() => askOtherPhones(ctx, others, afterRestore: true));
      if (choices == null || !mounted) return;
      try {
        await sync.applyChoices(session, secret, choices.choices, erase: choices.erase);
        return;
      } on SyncSetupException catch (e) {
        problem = e.message;
      } catch (e) {
        problem = 'That could not be done now ($e). Nothing was changed. You can choose again, or later in '
            'Backup › Phones.';
      }
    }
  }

  void _open(VaultSession session) {
    if (!mounted) return;
    try {
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const GalleryHomeScreen()),
        (_) => false,
      );
      rootNavigatorKey.currentState?.push(
        MaterialPageRoute(
          settings: const RouteSettings(name: '${vaultRoutePrefix}home'),
          builder: (_) => const VaultHomeScreen(),
        ),
      );
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final title = _restore ? 'Restore from a backup' : 'Set your vault PIN';
    return Scaffold(
      appBar: AppBar(),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(Ui.gutter, 8, Ui.gutter, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Icon(_restore ? Icons.cloud_download_outlined : Icons.lock_outline_rounded, size: 20, color: Ui.ink2),
                const SizedBox(width: 8),
                Text(_restore ? 'Restore' : 'New vault', style: Ui.label()),
              ]),
              const SizedBox(height: 14),
              Text(title, style: Ui.title()),
              const SizedBox(height: 10),
              Text(
                _restore
                    ? 'Enter the backup server and your recovery code, then a PIN for the vault on this phone '
                        '(it can differ from the old one).'
                    : 'This PIN encrypts your files, so there is no reset if you forget it. '
                        'Use $_minPinLen to ${PinPolicy.maxNewLength} characters. Letters and symbols ("abc" on '
                        'the keypad) make it much stronger than digits alone.',
                style: Ui.body(color: Ui.ink2, size: 15),
              ),
              const SizedBox(height: 28),
              if (_restore) ...[
                _plainField(_server, 'Server address (https://…)', 'restore-server', TextInputType.url),
                const SizedBox(height: 12),
                _plainField(_code, 'Recovery code', 'restore-code', TextInputType.visiblePassword, lines: 2),
                const SizedBox(height: 8),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: _tor,
                  onChanged: _busy ? null : (v) => setState(() => _tor = v),
                  title: Text('Connect through Tor (Orbot)', style: Ui.body(size: 15)),
                ),
                const SizedBox(height: 8),
              ],
              if (_restoreInto == null) ...[
                PinField(
                  key: const Key('setup-pin'),
                  buffer: _pin,
                  hint: '$_minPinLen to ${PinPolicy.maxNewLength} characters',
                  active: !_typingConfirm,
                  onTap: () => _typeInto(confirm: false),
                ),
                const SizedBox(height: 12),
                PinField(
                  key: const Key('setup-pin-confirm'),
                  buffer: _pinConfirm,
                  hint: 'Confirm PIN',
                  active: _typingConfirm,
                  onTap: () => _typeInto(confirm: true),
                ),
                const SizedBox(height: 14),
                PinPad(
                  key: const Key('setup-pad'),
                  buffer: _typingConfirm ? _pinConfirm : _pin,
                  enabled: !_busy,
                ),
              ],
              if (_restoreInto == null) ...[
                const SizedBox(height: 18),
                Text('Starting size', style: Ui.label()),
                const SizedBox(height: 8),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  for (final mb in vaultSizes)
                    ChoiceChip(
                      key: Key('setup-size-$mb'),
                      label: Text(mb >= 1024 ? '${mb ~/ 1024} GB' : '$mb MB'),
                      selected: _sizeMb == mb,
                      onSelected: _busy ? null : (_) => setState(() => _sizeMb = mb),
                    ),
                ]),
                const SizedBox(height: 8),
                Text(
                  'The vault takes this space at once, filled with random data, so its size does not show how much '
                  'is in it. When full it grows by 256 MB and never shrinks. A small vault grows sooner, and each '
                  'time it grows shows that more was stored.',
                  key: const Key('setup-size-note'),
                  style: Ui.detail(color: Ui.ink3),
                ),
              ],
              if (_busy) ...[
                const SizedBox(height: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(value: _progress, minHeight: 3),
                ),
                const SizedBox(height: 8),
                Text(
                  _progressText,
                  key: const Key('setup-progress'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Ui.data(),
                ),
              ],
              if (_errorMessage != null) ...[
                const SizedBox(height: 12),
                Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 1),
                    child: Icon(Icons.error_outline_rounded, color: Ui.alert, size: 18),
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: Text(_errorMessage!, style: Ui.detail(color: Ui.alert))),
                ]),
              ],
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: _busy ? null : _submit,
                  child: Text(
                    _restoreInto != null
                        ? 'Try again'
                        : (!_typingConfirm ? 'Next' : (_restore ? 'Restore vault' : 'Create vault')),
                    key: const Key('setup-submit'),
                  ),
                ),
              ),
              const SizedBox(height: 18),
              if (_restoreInto != null)
                _link(Icons.lock_open_outlined, 'Open the vault and restore later', () => _open(_restoreInto!))
              else
                _link(
                  _restore ? Icons.add_rounded : Icons.cloud_download_outlined,
                  _restore ? 'Start an empty vault instead' : 'Restore from a backup instead',
                  () => setState(() {
                    _restore = !_restore;
                    _errorMessage = null;
                  }),
                  key: const Key('setup-restore-toggle'),
                ),
              if (_restoreInto == null && !_restore)
                _link(
                  Icons.drive_file_move_outline,
                  'Move a vault here from another phone or app',
                  () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const MoveInScreen())),
                  key: const Key('setup-move-in'),
                ),
              const SizedBox(height: 18),
              Text(
                'Later, in Settings. Decoy PIN: opens a second vault. Duress PIN: erases everything on this phone; '
                'nothing opens.',
                key: const Key('setup-pins-note'),
                style: Ui.detail(color: Ui.ink3),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// A secondary way through setup: plain text, not another button.
  Widget _link(IconData icon, String label, VoidCallback onTap, {Key? key}) => InkWell(
        key: key,
        borderRadius: BorderRadius.circular(8),
        onTap: _busy ? null : onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(children: [
            Icon(icon, size: 19, color: Ui.ink2),
            const SizedBox(width: 12),
            Expanded(child: Text(label, style: Ui.body(size: 15))),
            const Icon(Icons.chevron_right_rounded, size: 20, color: Ui.ink3),
          ]),
        ),
      );

  Widget _plainField(TextEditingController c, String hint, String key, TextInputType type, {int lines = 1}) {
    return TextField(
      key: Key(key),
      controller: c,
      enabled: !_busy,
      keyboardType: type,
      autocorrect: false,
      enableSuggestions: false,
      enableIMEPersonalizedLearning: false,
      minLines: lines,
      maxLines: lines,
      style: AppFonts.firaCode(fontSize: 14, color: Ui.ink),
      decoration: InputDecoration(
        hintText: hint,
      ),
    );
  }

  /// Makes the keypad type into the PIN box or the confirmation box (and
  /// puts away the system keyboard, if a restore field had it up).
  void _typeInto({required bool confirm}) {
    FocusScope.of(context).unfocus();
    setState(() => _typingConfirm = confirm);
  }
}
