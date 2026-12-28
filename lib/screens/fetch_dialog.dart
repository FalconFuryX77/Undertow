import 'dart:async';

import 'package:gesture_unlock/text/texts.g.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/vault_item.dart';
import '../navigation/vault_routes.dart';
import '../providers/vault_provider.dart';
import '../recorder/overwrite.dart';
import '../services/vault_service.dart';
import '../sync/vault_sync.dart';
import '../theme/app_fonts.dart';
import '../theme/ui.dart';
import '../util/format.dart';
import '../vault/vault_container.dart';

/// Brings a released item's full size back from the backup into the vault
/// (VaultSync.fetchBack). Replaced in tests.
Future<void> Function(
  VaultSession session,
  String id, {
  void Function(double)? onProgress,
  Future<void>? stop,
}) fetchOriginal = VaultSync().fetchBack;

/// What the fetch action says: plainly, or, after the server failed to
/// hand a file over, that it did.
String fetchPrompt(VaultSession s) => VaultSync.alarms(s).any((a) => a.kind == 'unserved')
    ? Tx.theBackupServerDidNotHand
    : Tx.fullSizeIsInTheBackup;

String fetchActionLabel(VaultSession s) =>
    VaultSync.alarms(s).any((a) => a.kind == 'unserved') ? 'Try again' : 'Fetch full size';

/// Of an item that gave way when everything was full: what is known of it in
/// the backup, and when. Never the words of "Free up space" (see [There]).
String whereItIs(There t) => t.failed != null
    ? Tx.thereFailed(formatDay(t.failed!))
    : t.asked
        ? Tx.thereAsked(formatDay(t.on))
        : Tx.thereSeen(formatDay(t.on));

/// Of an item with nothing on the phone to show or play.
String fetchFirst(VaultItem item) =>
    item.mimeType.startsWith('video/') || item.mimeType.startsWith('audio/') ? Tx.thereFetchToPlay : Tx.thereFetchToOpen;

/// Fetches [item]'s full size with progress, cancellable. True once the
/// vault holds it again. Failures are shown in the dialog with a retry;
/// a lock ends it with nothing changed.
Future<bool> fetchFullSize(BuildContext context, VaultItem item) async {
  final vault = context.read<VaultService>();
  final provider = context.read<VaultProvider>();
  final ok = await showVaultDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _FetchDialog(vault: vault, item: item),
  );
  provider.refresh();
  return ok == true;
}

class _FetchDialog extends StatefulWidget {
  final VaultService vault;
  final VaultItem item;
  const _FetchDialog({required this.vault, required this.item});

  @override
  State<_FetchDialog> createState() => _FetchDialogState();
}

class _FetchDialogState extends State<_FetchDialog> {
  double? _progress;
  String? _error;
  Completer<void> _stop = Completer<void>();
  bool _running = false;

  @override
  void initState() {
    super.initState();
    _run();
  }

  void _leave(bool ok) {
    if (mounted) popVaultRoute(context, ok);
  }

  Future<void> _run() async {
    final s = widget.vault.session;
    if (s == null) {
      await Future<void>.value(); // from initState, the route can't be asked yet
      _leave(false);
      return;
    }
    setState(() {
      _running = true;
      _error = null;
      _progress = 0;
      _stop = Completer<void>();
    });
    try {
      // A long fetch must not be cut short by the inactivity lock; a real
      // lock still stops it (nothing changes in the vault then).
      await widget.vault.whileBusy(() => fetchOriginal(
            s,
            widget.item.id,
            onProgress: (p) {
              if (mounted) setState(() => _progress = p);
            },
            stop: _stop.future,
          ));
      _leave(true);
    } on FetchCancelled {
      _leave(false);
    } catch (e) {
      if (!mounted) return;
      if (!(widget.vault.session?.isOpen ?? false)) {
        _leave(false);
        return;
      }
      setState(() {
        _running = false;
        _error = e is SyncSetupException ? e.message : 'The full size could not be brought back ($e).';
      });
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        key: const Key('fetch-dialog'),
        title: Text('Fetching the full size', style: AppFonts.ui(color: Ui.ink)),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(widget.item.title, style: Ui.detail(), maxLines: 2, overflow: TextOverflow.ellipsis),
          const SizedBox(height: 14),
          if (_error == null)
            LinearProgressIndicator(key: const Key('fetch-progress'), value: _progress, minHeight: 3)
          else
            Text(_error!, key: const Key('fetch-error'), style: Ui.detail(color: Ui.alert)),
        ]),
        actions: [
          if (_running)
            TextButton(
              key: const Key('fetch-cancel'),
              onPressed: () {
                if (!_stop.isCompleted) _stop.complete();
              },
              child: const Text('Cancel'),
            )
          else ...[
            TextButton(
              key: const Key('fetch-close'),
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Close'),
            ),
            TextButton(key: const Key('fetch-retry'), onPressed: _run, child: const Text('Try again')),
          ],
        ],
      );
}
