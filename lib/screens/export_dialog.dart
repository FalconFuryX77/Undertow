import 'package:gesture_unlock/text/texts.g.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/vault_item.dart';
import '../navigation/vault_routes.dart';
import '../providers/unlock_provider.dart';
import '../providers/vault_provider.dart';
import '../services/export_store.dart';
import '../services/vault_service.dart';
import '../vault/vault_container.dart';
import '../theme/app_fonts.dart';
import '../theme/ui.dart';
import 'fetch_dialog.dart';
import 'pin_dialogs.dart';

/// Picks where an export goes (Android's "save as"); null if cancelled.
/// Replaced in device tests, which can't drive the system picker.
Future<String?> Function(String name, String mime) pickExportDestination = SafExports.pick;

/// Makes the writer for a picked destination. Replaced in device tests.
ExportSink Function(String location) exportSinkFor = SafExportSink.new;

/// Export writes a decrypted copy outside the vault, which is the one thing
/// the vault otherwise never does, so it asks first, and the user picks
/// where it goes. The vault lists the copy (Settings, What I exported) so
/// it can be deleted from there later.
Future<void> exportWithConfirmation(BuildContext context, VaultItem item) async {
  // An export is of the full size: an item whose full size is only in the
  // backup is fetched first.
  if (context.read<VaultProvider>().isReleased(item)) {
    final fetch = await showVaultDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('fetch-first'),
        content: Text(Tx.exportNeedsTheFullSizeWhich,
            style: AppFonts.ui(color: Ui.ink2, fontSize: 13, height: 1.4)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(key: const Key('fetch-first-ok'), onPressed: () => Navigator.pop(ctx, true), child: const Text('Fetch')),
        ],
      ),
    );
    if (fetch != true || !context.mounted) return;
    if (!await fetchFullSize(context, item) || !context.mounted) return;
  }
  final ok = await showVaultDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text('Export a decrypted copy?'),
      content: Text(
        Tx.anUnencryptedCopyOfXWill(item.title),
        style: AppFonts.ui(color: Ui.ink2, fontSize: 13, height: 1.4),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: Text('Cancel', style: AppFonts.ui(color: Ui.ink2)),
        ),
        TextButton(
          key: const Key('export-confirm'),
          onPressed: () => Navigator.pop(ctx, true),
          child: Text('Export', style: AppFonts.ui(color: Ui.ink2, fontWeight: FontWeight.w500)),
        ),
      ],
    ),
  );
  if (ok != true || !context.mounted) return;
  final leave = await mayExport(context);
  if (leave == null || !context.mounted) return;
  final provider = context.read<VaultProvider>();
  // How it went is for this vault's eyes: after a lock, the cover is on the
  // screen, or by then another vault.
  final vaults = context.read<VaultService>();
  final session = vaults.session;
  final say = sayWhileOpen(context, () => vaults.isStillOpen(session));

  // The picker is another app's screen: the vault mustn't lock for that.
  final location = await context.read<UnlockProvider>().withoutAutoLock(
        () => pickExportDestination(item.title, item.mimeType.isEmpty ? 'application/octet-stream' : item.mimeType),
      );
  if (location == null) return;
  try {
    if (await provider.exportFile(item, exportSinkFor(location), leave, location: location)) {
      say(const SnackBar(
        key: Key('export-done'),
        content: Text('Exported. Settings, What I exported, lists it.'),
      ));
    }
  } catch (e) {
    say(SnackBar(
      content: Text('Export failed: $e'),
    ));
  }
}

/// Deleting from the vault shreds the file: it has to be held, the same way
/// from everywhere, so a mis-tap under pressure can't destroy material.
///
/// [releasedOnly]: its full size is only in the backup (the phone has a
/// small copy), which the warning says, with what that means.
Future<bool> confirmShred(BuildContext context, String title, {bool releasedOnly = false}) => confirmByHolding(
      context,
      title: Tx.shredX(title),
      message: releasedOnly
          ? Tx.itsFullSizeIsOnlyIn
          : 'Its key is destroyed and its data overwritten. It cannot be recovered from this phone.',
      action: Tx.holdToShred,
    );
