import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:gesture_unlock/text/texts.g.dart';
import 'package:provider/provider.dart';

import '../models/vault_item.dart';
import '../navigation/vault_routes.dart';
import '../providers/unlock_provider.dart';
import '../providers/vault_provider.dart';
import '../services/export_pin.dart';
import '../services/export_store.dart';
import '../services/security_channel_service.dart';
import '../services/vault_service.dart';
import '../theme/app_fonts.dart';
import '../theme/ui.dart';
import '../util/format.dart';
import '../vault/crypto_primitives.dart';
import '../vault/vault_container.dart';
import 'fetch_dialog.dart';
import 'pin_dialogs.dart';

/// Asks for the folder several exports go into (Android's folder picker);
/// null if cancelled. Replaced in tests.
Future<ExportFolder?> Function() pickExportFolder = SafExportFolder.pick;

/// Exports [items] into one folder: says what that means, asks for this
/// vault's PIN if it is set to ([mayExport]), then for the folder, and
/// writes each copy as it is stored, with progress and Cancel
/// ([VaultProvider.exportFiles]). True once it got as far as writing.
///
/// Notes are not files and are left out. Items whose full size is only in
/// the backup are fetched first or left out, as the user says.
Future<bool> exportSeveral(BuildContext context, List<VaultItem> items) async {
  final provider = context.read<VaultProvider>();
  final vaults = context.read<VaultService>();
  final session = vaults.session;
  if (session == null) return false;
  final files = [for (final i in items) if (i.content == null) i];
  final released = {for (final i in files) if (provider.isReleased(i)) i.id};

  final fetch = await showVaultDialog<bool>(
    context: context,
    builder: (_) => _Confirm(files: files, released: released, notes: items.length - files.length),
  );
  if (fetch == null || !context.mounted) return false;
  final leave = await mayExport(context);
  if (leave == null || !context.mounted) return false;

  // Asked now: a locked vault can't say what it has in a folder.
  final listed = [for (final r in ExportLog.records(session)) r.location];
  // The picker is another app's screen: the vault mustn't lock for that.
  final folder = await context.read<UnlockProvider>().withoutAutoLock(pickExportFolder);
  if (folder == null) return false;

  /// Locked before anything was written: the app needn't keep the folder,
  /// unless copies from before are in it.
  bool ended() {
    if (context.mounted && vaults.isStillOpen(session)) return false;
    if (!listed.any((l) => l.startsWith('${folder.location}/'))) {
      unawaited(folder.release().catchError((Object _) {}));
    }
    return true;
  }

  if (ended()) return false;

  final go = <VaultItem>[], missing = <VaultItem>[];
  for (final i in files) {
    if (!released.contains(i.id)) {
      go.add(i);
    } else if (fetch && context.mounted && await fetchFullSize(context, i)) {
      go.add(i);
    } else if (fetch) {
      missing.add(i);
    }
  }
  if (ended() || !context.mounted) return false;
  await showVaultDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _ExportDialog(vaults: vaults, provider: provider, items: go, missing: missing, folder: folder, leave: leave),
  );
  return true;
}

String _count(int n) => '$n ${n == 1 ? 'item' : 'items'}';

/// Says what an export is. Answers whether to fetch what is only in the
/// backup, null if cancelled.
class _Confirm extends StatefulWidget {
  final List<VaultItem> files;
  final Set<String> released;
  final int notes;
  const _Confirm({required this.files, required this.released, required this.notes});

  @override
  State<_Confirm> createState() => _ConfirmState();
}

class _ConfirmState extends State<_Confirm> {
  bool _fetch = false;

  @override
  Widget build(BuildContext context) {
    final go = [for (final i in widget.files) if (_fetch || !widget.released.contains(i.id)) i];
    final bytes = go.fold<int>(0, (n, i) => n + i.fileSizeBytes);
    final text = AppFonts.ui(color: Ui.ink2, fontSize: 13, height: 1.4);
    return AlertDialog(
      key: const Key('export-several'),
      title: Text(Tx.exportSeveralTitle),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(
            go.isEmpty ? Tx.exportSeveralNone : Tx.exportSeveralWhatXX(_count(go.length), formatBytes(bytes)),
            key: const Key('export-several-what'),
            style: text,
          ),
          if (widget.notes > 0) ...[
            const SizedBox(height: 12),
            Text(Tx.exportSeveralNotesX(widget.notes), key: const Key('export-several-notes'), style: text),
          ],
          if (widget.released.isNotEmpty) ...[
            const SizedBox(height: 4),
            SwitchListTile(
              key: const Key('export-several-fetch'),
              contentPadding: EdgeInsets.zero,
              title: Text(Tx.exportSeveralFetchX(widget.released.length), style: Ui.body(size: 14)),
              subtitle: Text(Tx.exportSeveralFetchDetail, style: text),
              value: _fetch,
              onChanged: (v) => setState(() => _fetch = v),
            ),
          ],
        ]),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text('Cancel', style: AppFonts.ui(color: Ui.ink2)),
        ),
        TextButton(
          key: const Key('export-several-go'),
          onPressed: go.isEmpty ? null : () => popVaultRoute(context, _fetch),
          child: const Text('Continue'),
        ),
      ],
    );
  }
}

/// The export going on, then how it went, until it is closed. A lock takes
/// the dialog away, and with it whatever it would have said.
class _ExportDialog extends StatefulWidget {
  final VaultService vaults;
  final VaultProvider provider;
  final List<VaultItem> items;

  /// Wanted, but their full size could not be fetched.
  final List<VaultItem> missing;
  final ExportFolder folder;
  final ExportLeave leave;
  const _ExportDialog({
    required this.vaults,
    required this.provider,
    required this.items,
    required this.missing,
    required this.folder,
    required this.leave,
  });

  @override
  State<_ExportDialog> createState() => _ExportDialogState();
}

class _ExportDialogState extends State<_ExportDialog> {
  final _stop = Completer<void>();
  ExportProgress? _at;
  List<ExportResult>? _results;
  Object? _error;

  bool get _done => _results != null || _error != null;

  @override
  void initState() {
    super.initState();
    // The screen going off would lock the vault, and end the export.
    unawaited(SecurityChannelService.setKeepScreenOn(true));
    _run();
  }

  @override
  void dispose() {
    _cancel(); // taken off the screen: nothing goes on unseen
    unawaited(SecurityChannelService.setKeepScreenOn(false));
    super.dispose();
  }

  void _cancel() {
    if (!_stop.isCompleted) _stop.complete();
  }

  Future<void> _run() async {
    final session = widget.vaults.session;
    List<ExportResult>? results;
    Object? error;
    try {
      results = await widget.provider.exportFiles(
        widget.items,
        widget.folder,
        widget.leave,
        stop: _stop.future,
        onProgress: (p) {
          if (mounted) setState(() => _at = p);
        },
      );
    } catch (e) {
      error = e;
    }
    if (!mounted || !widget.vaults.isStillOpen(session)) return;
    setState(() {
      _results = results;
      _error = error;
    });
    unawaited(SecurityChannelService.setKeepScreenOn(false));
  }

  static String _why(ExportResult r) {
    final why = switch (r.error) {
      ExportDiffers() => Tx.exportWhyDiffers,
      ExportStopped() => Tx.exportWhyStopped,
      NoFileDataException() => Tx.exportWhyNotHere,
      TamperedDataException() => Tx.exportWhyDamaged,
      PlatformException(message: final m) when m?.contains('ENOSPC') ?? false => Tx.exportWhyNoRoom,
      PlatformException(message: final m?) => m,
      final e => '$e',
    };
    return r.left ? '$why ${Tx.exportWhyLeft}' : why;
  }

  List<Widget> _report() {
    final small = AppFonts.ui(color: Ui.ink2, fontSize: 13, height: 1.4);
    if (_error != null) {
      return [Text(Tx.exportSeveralNotX('$_error'), key: const Key('export-several-error'), style: small.copyWith(color: Ui.alert))];
    }
    final ok = _results!.where((r) => r.ok).length;
    final bad = [for (final r in _results!) if (!r.ok) (r.item.title, _why(r))];
    bad.addAll([for (final i in widget.missing) (i.title, Tx.exportWhyNotFetched)]);
    final wanted = widget.items.length + widget.missing.length;
    return [
      Text(
        ok == wanted
            ? Tx.exportSeveralAllX(_count(ok))
            : ok == 0
                ? Tx.exportSeveralZero
                : Tx.exportSeveralSomeXX(ok, wanted),
        key: const Key('export-several-report'),
        style: small,
      ),
      for (final (title, why) in bad) ...[
        const SizedBox(height: 10),
        Text(title, style: Ui.body(size: 14), maxLines: 1, overflow: TextOverflow.ellipsis),
        Text(why, style: small.copyWith(color: Ui.alert)),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) {
    final at = _at;
    return PopScope(
      // Back is Cancel, so the work never goes on unseen.
      canPop: _done,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _cancel();
      },
      child: AlertDialog(
        key: const Key('export-several-dialog'),
        title: Text(_done ? Tx.exportSeveralDone : Tx.exportSeveralAtXX(at?.number ?? 1, at?.of ?? widget.items.length)),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: _done
                ? _report()
                : [
                    Text(at?.item.title ?? '', style: Ui.detail(), maxLines: 1, overflow: TextOverflow.ellipsis),
                    const SizedBox(height: 14),
                    LinearProgressIndicator(key: const Key('export-several-progress'), value: at?.done, minHeight: 3),
                    const SizedBox(height: 10),
                    Text(at?.checking ?? false ? Tx.exportSeveralChecking : ' ', style: Ui.detail(color: Ui.ink3)),
                  ],
          ),
        ),
        actions: [
          if (_done)
            TextButton(
              key: const Key('export-several-close'),
              onPressed: () => Navigator.pop(context),
              child: const Text('Close'),
            )
          else
            TextButton(key: const Key('export-several-cancel'), onPressed: _cancel, child: const Text('Cancel')),
        ],
      ),
    );
  }
}
