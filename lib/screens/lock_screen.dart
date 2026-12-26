import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../models/vault_state.dart';
import '../providers/unlock_provider.dart';
import '../services/security_channel_service.dart';
import '../theme/pin_pad.dart';
import '../theme/ui.dart';
import '../vault/crypto_primitives.dart';

/// The hidden lock screen: type the PIN, press Unlock.
///
/// The same field takes either PIN. The real one opens the real vault, the
/// decoy one opens the decoy, and nothing on screen says which happened.
/// Navigation into the vault is handled by GalleryHomeScreen, which listens
/// for unlock events.
class LockScreen extends StatefulWidget {
  const LockScreen({super.key});

  @override
  State<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends State<LockScreen> with SingleTickerProviderStateMixin {
  // Typed on the app's own keypad, as bytes: no system keyboard comes up
  // on this screen, and the PIN is never a String.
  final PinBuffer _pin = PinBuffer();
  late final AnimationController _shake =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 420));
  bool _wasFailed = false;

  @override
  void initState() {
    super.initState();
    SecurityChannelService.setSecureFlag(true);
  }

  @override
  void dispose() {
    _pin.dispose();
    _shake.dispose();
    SecurityChannelService.setSecureFlag(false);
    super.dispose();
  }

  Future<void> _submit() async {
    if (_pin.isEmpty) return;
    final pin = _pin.take();
    try {
      await context.read<UnlockProvider>().verifyPin(pin);
    } finally {
      CryptoPrimitives.wipe(pin);
    }
  }

  String _formatSeconds(int s) {
    if (s < 60) return '${s}s';
    final m = s ~/ 60;
    final r = s % 60;
    return r == 0 ? '${m}m' : '${m}m ${r}s';
  }

  @override
  Widget build(BuildContext context) {
    final provider = context.watch<UnlockProvider>();
    final isLockout = provider.state == AccessState.lockout;
    final isFailed = provider.state == AccessState.failed;
    final isChecking = provider.state == AccessState.authenticating;
    if (isFailed && !_wasFailed) {
      // A wrong PIN: the field gives a short shake and the phone a light tick.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _shake.forward(from: 0);
        HapticFeedback.lightImpact();
      });
    }
    _wasFailed = isFailed;

    final status = isLockout
        ? 'Too many failed attempts. Try again in ${_formatSeconds(provider.lockoutRemaining)}'
        : isFailed
            ? 'Not recognised.'
            : isChecking
                ? 'Checking…'
                : provider.keystoreTrouble
                    ? "The phone's key store did not answer. Try again."
                    : 'Enter your PIN.';

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded, size: 22),
          tooltip: 'Back',
          onPressed: () => Navigator.pop(context),
        ),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(Ui.gutter, 24, Ui.gutter, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Icon(isLockout ? Icons.lock_clock_outlined : Icons.lock_outline_rounded,
                    size: 20, color: isFailed ? Ui.alert : Ui.ink2),
                const SizedBox(width: 8),
                Text(isLockout ? 'Temporarily locked' : 'Locked', style: Ui.label()),
              ]),
              const SizedBox(height: 14),
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 180),
                child: Text(
                  status,
                  key: ValueKey(status),
                  style: Ui.title(color: isFailed ? Ui.alert : Ui.ink),
                ),
              ),
              const SizedBox(height: 32),
              AnimatedBuilder(
                animation: _shake,
                builder: (_, child) {
                  final t = _shake.value;
                  final dx = math.sin(t * math.pi * 6) * 9 * (1 - t);
                  return Transform.translate(offset: Offset(dx, 0), child: child);
                },
                child: PinField(
                  key: const Key('lock-pin'),
                  buffer: _pin,
                  hint: Tx.pinOrPassphrase,
                  active: !isLockout && !isChecking,
                  error: isFailed,
                ),
              ),
              const SizedBox(height: 18),
              PinPad(buffer: _pin, enabled: !isLockout && !isChecking),
              const SizedBox(height: 14),
              UiPrimaryButton(
                label: Tx.unlock,
                busy: isChecking,
                onPressed: isLockout ? null : _submit,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
