import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:gesture_unlock/text/texts.g.dart';
import 'package:provider/provider.dart';

import '../models/vault_item.dart';
import '../providers/vault_provider.dart';
import '../services/vault_service.dart';
import '../theme/app_fonts.dart';
import '../theme/ui.dart';
import '../vault/crypto_primitives.dart';
import '../vault/vault_container.dart';
import '../viewers/video_sound.dart';

/// "Save only the audio": the sound of [video] becomes an item of its own
/// ([VaultProvider.saveSound]), with progress, and Cancel. Its full size
/// must be on the phone. Says how it went; a lock ends it with nothing
/// saved.
Future<void> saveOnlyTheAudio(BuildContext context, VaultItem video) async {
  final messenger = ScaffoldMessenger.of(context);
  final vault = context.read<VaultService>();
  final provider = context.read<VaultProvider>();
  final saved = await showDialog<({VaultItem item, bool copied})>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _SaveSoundDialog(vault: vault, provider: provider, video: video),
  );
  if (saved == null) return;
  messenger.showSnackBar(SnackBar(
    key: const Key('sound-saved'),
    duration: Duration(seconds: saved.copied ? 4 : 8),
    content: Text(saved.copied ? Tx.soundSavedAsX(saved.item.title) : Tx.soundSavedConvertedX(saved.item.title)),
  ));
}

class _SaveSoundDialog extends StatefulWidget {
  final VaultService vault;
  final VaultProvider provider;
  final VaultItem video;
  const _SaveSoundDialog({required this.vault, required this.provider, required this.video});

  @override
  State<_SaveSoundDialog> createState() => _SaveSoundDialogState();
}

class _SaveSoundDialogState extends State<_SaveSoundDialog> {
  final _stop = Completer<void>();
  double _progress = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    _run();
  }

  @override
  void dispose() {
    // Taken off the screen (a lock does that): nothing goes on unseen.
    _cancel();
    super.dispose();
  }

  void _cancel() {
    if (!_stop.isCompleted) _stop.complete();
  }

  /// Closes the dialog, if it still is on the screen. A lock takes it off,
  /// but it stays mounted until the next frame: a pop would then close what
  /// is under it, the cover.
  void _leave([({VaultItem item, bool copied})? saved]) {
    if (mounted && (ModalRoute.of(context)?.isCurrent ?? false)) Navigator.pop(context, saved);
  }

  Future<void> _run() async {
    try {
      final saved = await widget.provider.saveSound(
        widget.video,
        stop: _stop.future,
        onProgress: (p) {
          if (mounted) setState(() => _progress = p);
        },
      );
      _leave(saved);
    } catch (e) {
      if (e is SoundStopped || !widget.vault.isUnlocked) {
        _leave();
      } else if (mounted) {
        setState(() => _error = _describe(e));
      }
    }
  }

  static String _describe(Object e) => switch (e) {
        NoSoundException() => Tx.soundNoneFound,
        SoundUnreadableException() => Tx.soundUnreadable,
        TamperedDataException() => Tx.soundVideoDamaged,
        NeedsMoreShellsException() => Tx.thisVaultNeedsMoreRoomAdd,
        PhoneFullException() => Tx.soundPhoneFull,
        // The vault file could not grow (Dart's error, or Android's).
        FileSystemException(osError: final os) when os?.errorCode == 28 => Tx.soundPhoneFull,
        PlatformException(message: final m) when m?.contains('ENOSPC') ?? false => Tx.soundPhoneFull,
        _ => Tx.soundNotSavedX(e),
      };

  @override
  Widget build(BuildContext context) => PopScope(
        // Back is Cancel (or Close), so the work never goes on unseen.
        canPop: _error != null,
        onPopInvokedWithResult: (popped, _) {
          if (!popped) _cancel();
        },
        child: AlertDialog(
          key: const Key('sound-dialog'),
          title: Text(Tx.savingTheAudio, style: AppFonts.ui(color: Ui.ink)),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(widget.video.title, style: Ui.detail(), maxLines: 2, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 14),
            if (_error == null)
              LinearProgressIndicator(key: const Key('sound-progress'), value: _progress, minHeight: 3)
            else
              Text(_error!, key: const Key('sound-error'), style: Ui.detail(color: Ui.alert)),
          ]),
          actions: [
            if (_error == null)
              TextButton(key: const Key('sound-cancel'), onPressed: _cancel, child: const Text('Cancel'))
            else
              TextButton(
                key: const Key('sound-close'),
                onPressed: () => Navigator.pop(context),
                child: const Text('Close'),
              ),
          ],
        ),
      );
}
