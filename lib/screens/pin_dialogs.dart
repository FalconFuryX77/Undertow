import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../navigation/vault_routes.dart';
import '../providers/unlock_provider.dart';
import '../services/export_pin.dart';
import '../services/vault_service.dart';
import '../theme/app_fonts.dart';
import '../theme/pin_pad.dart';
import '../theme/ui.dart';
import '../vault/crypto_primitives.dart';
import '../vault/pin_policy.dart';

/// Asks for the open vault's PIN, on the app's keypad. Returns the PIN as
/// bytes (the caller wipes them), or null if cancelled.
Future<Uint8List?> askCurrentPin(BuildContext context) =>
    showVaultDialog<Uint8List>(context: context, builder: (_) => const _CurrentPinDialog());

/// Asks for a new PIN twice, on the app's keypad. Returns it as bytes (the
/// caller wipes them), or null if cancelled. With [allowRemove], a "Remove"
/// button returns an empty list.
Future<Uint8List?> askNewPin(
  BuildContext context, {
  required String title,
  required String hint,
  int minLength = PinPolicy.minLength,
  bool allowRemove = false,
}) =>
    showVaultDialog<Uint8List>(
      context: context,
      builder: (_) => _NewPinDialog(title: title, hint: hint, minLength: minLength, allowRemove: allowRemove),
    );

/// Asks for the PIN of the vault that is open; whether it was typed. An open
/// vault proves only that someone, or an app driving the screen, has it
/// open; changing the PIN, the decoy or the duress PIN and copying the whole
/// vault out need the person who knows it, and exporting files too if the
/// vault is set to that ([mayExport]). Any other PIN is refused like a wrong
/// one at the lock screen, and counts towards a lockout the same way.
Future<bool> typedOwnPin(BuildContext context) async {
  final session = context.read<VaultService>().session;
  if (session == null) return false;
  final pin = await askCurrentPin(context);
  if (pin == null) return false;
  if (!context.mounted) {
    CryptoPrimitives.wipe(pin);
    return false;
  }
  final bool ok;
  try {
    ok = await session.isOwnPin(pin);
  } catch (_) {
    return false; // the vault locked while the PIN was being checked
  } finally {
    CryptoPrimitives.wipe(pin);
  }
  if (!context.mounted) return false;
  if (!ok) {
    await context.read<UnlockProvider>().registerRefusedPin();
    if (context.mounted) {
      sayInVault(context, const SnackBar(backgroundColor: Ui.alert, content: Text('Not recognised.')));
    }
  }
  return ok;
}

/// Leave to export files out of the open vault, once the user has said yes
/// to an export and before the place is picked: asks for the PIN if the
/// vault is set to ([ExportPin]). Null if there is none; then nothing may be
/// picked, written or listed.
Future<ExportLeave?> mayExport(BuildContext context) async {
  final session = context.read<VaultService>().session;
  if (session == null) return null;
  final leave = await ExportPin.leave(session, () => typedOwnPin(context));
  return context.mounted ? leave : null;
}

class _CurrentPinDialog extends StatefulWidget {
  const _CurrentPinDialog();

  @override
  State<_CurrentPinDialog> createState() => _CurrentPinDialogState();
}

class _CurrentPinDialogState extends State<_CurrentPinDialog> {
  final _pin = PinBuffer();

  @override
  void dispose() {
    _pin.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('Your PIN', style: AppFonts.ui(color: Ui.ink, fontWeight: FontWeight.w500)),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(Tx.typeThisVaultSPinTo, style: AppFonts.ui(fontSize: 13, color: Ui.ink2)),
            const SizedBox(height: 16),
            PinField(key: const Key('confirm-pin'), buffer: _pin, hint: 'PIN'),
            const SizedBox(height: 12),
            SizedBox(width: 300, child: PinPad(buffer: _pin)),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        TextButton(
          key: const Key('confirm-pin-ok'),
          onPressed: () {
            if (_pin.isEmpty) return;
            popVaultRoute(context, _pin.take());
          },
          child: const Text('Continue'),
        ),
      ],
    );
  }
}

class _NewPinDialog extends StatefulWidget {
  final String title;
  final String hint;
  final int minLength;
  final bool allowRemove;
  const _NewPinDialog({required this.title, required this.hint, required this.minLength, required this.allowRemove});

  @override
  State<_NewPinDialog> createState() => _NewPinDialogState();
}

class _NewPinDialogState extends State<_NewPinDialog> {
  final _a = PinBuffer(max: PinPolicy.maxNewLength);
  final _b = PinBuffer(max: PinPolicy.maxNewLength);
  bool _confirming = false;
  String? _error;

  @override
  void dispose() {
    _a.dispose();
    _b.dispose();
    super.dispose();
  }

  void _submit() {
    if (_a.length < widget.minLength) {
      setState(() {
        _confirming = false;
        _error = 'Use ${widget.minLength} to ${PinPolicy.maxNewLength} characters.';
      });
    } else if (!_confirming) {
      setState(() {
        _confirming = true;
        _error = null;
      });
    } else if (!_a.sameAs(_b)) {
      _b.clear();
      setState(() => _error = 'PINs do not match.');
    } else {
      _b.clear();
      popVaultRoute(context, _a.take());
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title, style: AppFonts.ui(color: Ui.ink, fontWeight: FontWeight.w500)),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(widget.hint, style: AppFonts.ui(fontSize: 13, color: Ui.ink2)),
            const SizedBox(height: 16),
            PinField(
              key: const Key('new-pin-1'),
              buffer: _a,
              hint: 'New PIN',
              active: !_confirming,
              onTap: () => setState(() => _confirming = false),
            ),
            const SizedBox(height: 10),
            PinField(
              key: const Key('new-pin-2'),
              buffer: _b,
              hint: 'Confirm',
              active: _confirming,
              onTap: () => setState(() => _confirming = true),
            ),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(_error!, key: const Key('new-pin-error'), style: AppFonts.ui(fontSize: 12, color: Ui.alert)),
            ],
            const SizedBox(height: 12),
            SizedBox(width: 300, child: PinPad(buffer: _confirming ? _b : _a)),
          ],
        ),
      ),
      actions: [
        if (widget.allowRemove)
          TextButton(onPressed: () => Navigator.pop(context, Uint8List(0)), child: const Text('Remove')),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text('Cancel', style: AppFonts.ui(color: Ui.ink2)),
        ),
        TextButton(
          key: const Key('new-pin-ok'),
          onPressed: _submit,
          child: Text(_confirming ? 'Save' : 'Next', style: AppFonts.ui(color: Ui.ink, fontWeight: FontWeight.w500)),
        ),
      ],
    );
  }
}
