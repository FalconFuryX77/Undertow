import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../navigation/vault_routes.dart';
import '../providers/unlock_provider.dart';
import '../services/vault_mover.dart';
import '../services/vault_service.dart';
import '../theme/app_fonts.dart';
import '../theme/pin_pad.dart';
import '../vault/crypto_primitives.dart';
import '../vault/pin_policy.dart';
import '../vault/vault_container.dart';
import '../cover/gallery_home_screen.dart';
import 'vault_home_screen.dart';
import '../theme/ui.dart';
import '../services/security_channel_service.dart';
import '../vault/shells/android_shells.dart';

/// First run on a new phone (or after reinstalling or renaming the app):
/// brings in a vault moved out with "Move to another phone or app". Pick the
/// file, enter the transfer code, set a PIN for each vault in it.
class MoveInScreen extends StatefulWidget {
  const MoveInScreen({super.key});

  @override
  State<MoveInScreen> createState() => _MoveInScreenState();
}

class _MoveInScreenState extends State<MoveInScreen> {
  // PINs, the recovery code and transfer codes are typed here: block
  // screenshots, screen recording and the recents preview, as the lock
  // screen does.
  @override
  void initState() {
    super.initState();
    SecurityChannelService.setSecureFlag(true);
  }

  final TextEditingController _code = TextEditingController();
  // One PIN per vault in the file, typed on the app's keypad as bytes.
  final List<PinBuffer> _pins = [];
  int _typing = 0;
  File? _copy;
  int? _vaults;

  /// Stage 4e: the copy came in parts (a vault spread over storage pieces).
  MoveParts? _parts;

  /// Storage pieces this phone still lacks for it.
  int _missing = 0;
  bool _busy = false;
  double? _progress;
  String? _error;

  @override
  void dispose() {
    _code.dispose();
    for (final b in _pins) {
      b.dispose();
    }
    final copy = _copy;
    // Left without finishing: don't leave the copy behind.
    if (copy != null && _vaults != -1) copy.delete().catchError((Object _) => copy);
    SecurityChannelService.setSecureFlag(false);
    super.dispose();
  }

  Future<void> _pick() async {
    final vaults = context.read<VaultService>();
    final unlock = context.read<UnlockProvider>();
    final uri = await unlock.withoutAutoLock(VaultMover.pickSource);
    if (uri == null || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
      _progress = null;
    });
    var copying = true;
    unawaited(() async {
      while (copying) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        try {
          final p = await VaultMover.progress();
          if (mounted && p.total > 0) setState(() => _progress = p.done / p.total);
        } catch (_) {}
      }
    }());
    try {
      final copy = await VaultMover.copyIn(vaults, uri);
      if (mounted) setState(() => _copy = copy);
    } catch (e) {
      if (mounted) setState(() => _error = 'That file could not be read: $e');
    } finally {
      copying = false;
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _checkCode() async {
    final code = VaultMover.parseCode(_code.text);
    final copy = _copy;
    if (code == null || copy == null) {
      setState(() => _error = Tx.enterTheTransferCodeGroupsOf);
      return;
    }
    try {
      final vaultsService = context.read<VaultService>();
      final info = await VaultContainer.transferInfo(copy, code);
      final n = info.vaults;
      final parts = info.parts;
      if (parts != null) {
        // Told before anything is written: how many storage pieces it
        // needs here, and whether they are there.
        final crypto = vaultsService.crypto;
        final needed = VaultContainer.shellsNeededFor(parts, crypto);
        final have = (await crypto.shells?.installed())?.length ?? 0;
        if (!mounted) return;
        if (have < needed) {
          setState(() {
            _missing = needed - have;
            _error = 'This needs $needed storage pieces on this phone, and $have are there. '
                'Add the other $_missing (one tap each), then continue.';
          });
          return;
        }
      }
      setState(() {
        _parts = parts;
        _missing = 0;
        _vaults = n;
        _error = null;
        for (final b in _pins) {
          b.dispose();
        }
        _typing = 0;
        _pins
          ..clear()
          ..addAll([for (var i = 0; i < n; i++) PinBuffer()]);
      });
    } on FormatException {
      setState(() => _error = Tx.thatTransferCodeDoesnTOpen);
    } catch (e) {
      setState(() => _error = Tx.thisFileIsnTAMoved);
    }
  }

  /// Installs the storage pieces the copy needs, one tap each in Android's
  /// own dialog, then checks the code again.
  Future<void> _addPieces() async {
    final vaults = context.read<VaultService>();
    final unlock = context.read<UnlockProvider>();
    const installer = AndroidShellInstaller();
    if (!await installer.canInstall()) {
      setState(() => _error = 'Allow this app to install apps, then come back and tap again.');
      await installer.allowInstalls();
      return;
    }
    final host = vaults.crypto.shells;
    if (host == null) return;
    setState(() => _busy = true);
    try {
      final have = (await host.installed()).toSet();
      var left = _missing;
      for (var i = 0; i < host.count && left > 0; i++) {
        if (have.contains(i)) continue;
        final r = await unlock.withoutAutoLock(() => installer.install(i));
        if (r != 'installed') break;
        left--;
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (mounted) await _checkCode();
  }

  /// Asks for part [k] (from 0) of [n] and copies it in.
  Future<File> _fetchPart(int k, int n) async {
    final vaults = context.read<VaultService>();
    final unlock = context.read<UnlockProvider>();
    final go = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text('File ${k + 1} of $n'),
        content: Text('Choose the file named trim-projects-${k + 1}-of-$n.bak (the name may differ if it was renamed).'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Stop')),
          TextButton(key: const Key('move-in-part-pick'), onPressed: () => Navigator.pop(ctx, true), child: const Text('Choose')),
        ],
      ),
    );
    if (go != true) throw StateError('stopped');
    final uri = await unlock.withoutAutoLock(VaultMover.pickSource);
    if (uri == null) throw StateError('stopped');
    return VaultMover.copyPartIn(vaults, uri);
  }

  Future<void> _finish() async {
    final vaults = context.read<VaultService>();
    final unlock = context.read<UnlockProvider>();
    final code = VaultMover.parseCode(_code.text);
    final copy = _copy;
    if (code == null || copy == null) return;
    if (_pins.any((p) => p.length < PinPolicy.minLength)) {
      setState(() => _error = 'Use at least ${PinPolicy.minLength} digits for each PIN.');
      return;
    }
    for (var i = 0; i < _pins.length; i++) {
      for (var j = i + 1; j < _pins.length; j++) {
        if (_pins[i].sameAs(_pins[j])) {
          setState(() => _error = Tx.eachVaultNeedsItsOwnPin);
          return;
        }
      }
    }
    final pins = [for (final b in _pins) b.take()];
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final parts = _parts;
      if (parts == null) {
        await VaultContainer.completeTransfer(copy, await vaults.containerFile(), vaults.crypto, code, pins);
      } else {
        await VaultContainer.completePartsTransfer(copy, await vaults.containerFile(), vaults.crypto, code, pins, _fetchPart,
            onProgress: (v) {
          if (mounted) setState(() => _progress = v);
        });
      }
      _vaults = -1; // done: the copy is now the container
      final session = await vaults.unlockWithPin(pins.first);
      _code.clear();
      await unlock.onSetupComplete();
      if (!mounted || session == null) return;
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const GalleryHomeScreen()),
        (_) => false,
      );
      rootNavigatorKey.currentState?.push(
        MaterialPageRoute(
          settings: RouteSettings(name: '${vaultRoutePrefix}home'),
          builder: (_) => const VaultHomeScreen(),
        ),
      );
    } on CredentialInUseException {
      setState(() {
        _busy = false;
        _error = Tx.eachVaultNeedsItsOwnPin;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = Tx.theVaultCouldNotBeMoved(e);
        });
      }
    } finally {
      for (final p in pins) {
        CryptoPrimitives.wipe(p);
      }
    }
  }

  Widget _field(TextEditingController c, String hint, {String? key, bool obscure = false, int lines = 1}) => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: TextField(
          key: key == null ? null : Key(key),
          controller: c,
          enabled: !_busy,
          obscureText: obscure,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          minLines: lines,
          maxLines: lines,
          keyboardType: obscure ? TextInputType.visiblePassword : TextInputType.text,
          style: AppFonts.firaCode(fontSize: 15, color: Ui.ink),
          decoration: InputDecoration(
            hintText: hint,
            hintStyle: Ui.body(color: Ui.ink3, size: 15),
          ),
        ),
      );

  Widget _button(String label, String key, VoidCallback? onPressed) => SizedBox(
        width: double.infinity,
        child: ElevatedButton(
          key: Key(key),
          onPressed: _busy ? null : onPressed,
          child: Text(label),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final n = _vaults ?? 0;
    final step = _copy == null ? 1 : (_vaults == null ? 2 : 3);
    final title = switch (step) {
      1 => 'Choose the moved file',
      2 => Tx.enterTheTransferCode,
      _ => n == 1 ? 'Set a PIN' : Tx.setAPinForEachVault,
    };
    final detail = switch (step) {
      1 => 'The file made with "Move to another phone or app" on the other phone or app.',
      2 => 'The code that was shown once, when the file was made.',
      _ => n == 1
          ? Tx.forTheVaultOnThisPhone(PinPolicy.minLength)
          : Tx.thisFileHoldsXVaultsThe(n, PinPolicy.minLength),
    };
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded, size: 22),
          tooltip: 'Back',
          onPressed: _busy ? null : () => Navigator.pop(context),
        ),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(Ui.gutter, 8, Ui.gutter, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(Tx.moveAVaultHereXOf(step), style: Ui.data()),
              const SizedBox(height: 14),
              Text(title, style: Ui.title()),
              const SizedBox(height: 10),
              Text(detail, style: Ui.body(color: Ui.ink2, size: 15)),
              const SizedBox(height: 28),
              if (_copy == null)
                _button('Choose the file', 'move-in-pick', _pick)
              else if (_vaults == null) ...[
                _field(_code, 'xxxx xxxx xxxx xxxx …', key: 'move-in-code', lines: 2),
                if (_missing > 0) ...[
                  _button('Add $_missing storage pieces', 'move-in-add-pieces', _addPieces),
                  const SizedBox(height: 10),
                ],
                _button('Continue', 'move-in-code-ok', _checkCode),
              ] else ...[
                for (var i = 0; i < n; i++)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: PinField(
                      key: Key('move-in-pin-$i'),
                      buffer: _pins[i],
                      hint: i == 0 ? Tx.pinForTheVault : (i == 1 ? Tx.pinForItsDecoy : Tx.pinForDecoyX(i)),
                      active: _typing == i,
                      onTap: () {
                        FocusScope.of(context).unfocus();
                        setState(() => _typing = i);
                      },
                    ),
                  ),
                PinPad(buffer: _pins[_typing.clamp(0, n - 1)], enabled: !_busy),
                const SizedBox(height: 14),
                _button('Move in', 'move-in-finish', _finish),
              ],
              if (_busy) ...[
                const SizedBox(height: 16),
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(value: _progress, minHeight: 3),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 14),
                Text(_error!, key: const Key('move-in-error'), style: Ui.detail(color: Ui.alert)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
