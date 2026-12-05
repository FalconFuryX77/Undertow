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
import '../cover/trimmer_home_screen.dart';
import 'vault_home_screen.dart';
import '../theme/ui.dart';
import '../services/security_channel_service.dart';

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
      setState(() => _error = 'Enter the transfer code: 8 groups of 4 characters.');
      return;
    }
    try {
      final n = await VaultContainer.transferVaultCount(copy, code);
      setState(() {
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
      setState(() => _error = "That transfer code doesn't open this file.");
    } catch (e) {
      setState(() => _error = "This file isn't a moved vault, or it's damaged.");
    }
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
          setState(() => _error = 'Each vault needs its own PIN.');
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
      await VaultContainer.completeTransfer(copy, await vaults.containerFile(), vaults.crypto, code, pins);
      _vaults = -1; // done: the copy is now the container
      final session = await vaults.unlockWithPin(pins.first);
      _code.clear();
      await unlock.onSetupComplete();
      if (!mounted || session == null) return;
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const TrimmerHomeScreen()),
        (_) => false,
      );
      rootNavigatorKey.currentState?.push(
        MaterialPageRoute(
          settings: const RouteSettings(name: '${vaultRoutePrefix}home'),
          builder: (_) => const VaultHomeScreen(),
        ),
      );
    } on CredentialInUseException {
      setState(() {
        _busy = false;
        _error = 'Each vault needs its own PIN.';
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = 'The vault could not be moved in: $e';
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
      2 => 'Enter the transfer code',
      _ => n == 1 ? 'Set a PIN' : 'Set a PIN for each vault',
    };
    final detail = switch (step) {
      1 => 'The file made with "Move to another phone or app" on the other phone or app.',
      2 => 'The code that was shown once, when the file was made.',
      _ => n == 1
          ? 'For the vault on this phone. It can be the old one, if it has at least ${PinPolicy.minLength} digits.'
          : 'This file holds $n vaults: the one it was moved from, and its decoy. They can keep their old PINs '
              'if those have at least ${PinPolicy.minLength} digits.',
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
              Text('Move a vault here  ·  $step of 3', style: Ui.data()),
              const SizedBox(height: 14),
              Text(title, style: Ui.title()),
              const SizedBox(height: 10),
              Text(detail, style: Ui.body(color: Ui.ink2, size: 15)),
              const SizedBox(height: 28),
              if (_copy == null)
                _button('Choose the file', 'move-in-pick', _pick)
              else if (_vaults == null) ...[
                _field(_code, 'xxxx xxxx xxxx xxxx …', key: 'move-in-code', lines: 2),
                _button('Continue', 'move-in-code-ok', _checkCode),
              ] else ...[
                for (var i = 0; i < n; i++)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: PinField(
                      key: Key('move-in-pin-$i'),
                      buffer: _pins[i],
                      hint: i == 0 ? 'PIN for the vault' : (i == 1 ? 'PIN for its decoy' : 'PIN for decoy $i'),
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
