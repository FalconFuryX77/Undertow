import 'package:gesture_unlock/text/texts.g.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../navigation/vault_routes.dart';
import '../providers/vault_provider.dart';
import '../theme/ui.dart';
import '../util/format.dart';
import 'export_dialog.dart';
import 'storage_screen.dart';

/// "2 recordings wait for room (3.4 GB)", or null: none does.
String? waitingLine(WaitingForRoom w) => switch (w.count) {
      0 => null,
      1 => Tx.oneRecordingWaits(formatBytes(w.bytes)),
      final n => Tx.xRecordingsWait(n, formatBytes(w.bytes)),
    };

/// In the vault, while something waits.
class WaitingLine extends StatelessWidget {
  const WaitingLine({super.key});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: context.read<VaultProvider>().waitingForRoom,
        builder: (context, waiting, _) => switch (waitingLine(waiting)) {
          null => const SizedBox.shrink(),
          final line => Padding(
              padding: const EdgeInsets.fromLTRB(Ui.gutter, 0, 8, 12),
              child: Row(children: [
                const Icon(Icons.hourglass_empty_rounded, size: 16, color: Ui.ink3),
                const SizedBox(width: 8),
                Expanded(child: Text(line, key: const Key('home-waiting'), style: Ui.detail())),
                TextButton(key: const Key('home-make-room'), onPressed: () => showMakeRoom(context), child: Text(Tx.makeRoom)),
              ]),
            ),
        },
      );
}

/// The two ways to make room, the same in every vault: it says nothing of
/// what else may take space.
Future<void> showMakeRoom(BuildContext context) =>
    showVaultSheet<void>(context: context, isScrollControlled: true, builder: (_) => const MakeRoomSheet());

class MakeRoomSheet extends StatefulWidget {
  const MakeRoomSheet({super.key});

  @override
  State<MakeRoomSheet> createState() => _MakeRoomSheetState();
}

class _MakeRoomSheetState extends State<MakeRoomSheet> {
  bool _deleting = false;

  Future<void> _delete(VaultProvider vault, ({int bytes, bool released, String title, String id}) f) async {
    if (!await confirmShred(context, f.title, releasedOnly: f.released) || !mounted) return;
    final item = vault.allItems.where((i) => i.id == f.id).firstOrNull;
    if (item != null) await vault.deleteItem(item);
  }

  @override
  Widget build(BuildContext context) {
    final vault = context.watch<VaultProvider>();
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .75),
        child: ValueListenableBuilder(
          valueListenable: vault.waitingForRoom,
          builder: (context, waiting, _) => Column(
            key: const Key('make-room'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(Ui.gutter, 0, Ui.gutter, 12),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(Tx.makeRoom, style: Ui.heading()),
                  const SizedBox(height: 6),
                  if (waitingLine(waiting) case final line?) Text(line, key: const Key('make-room-waiting'), style: Ui.body(size: 15)),
                  Text(waiting.forPhone ? Tx.makeRoomPhone : Tx.makeRoomWhy, style: Ui.detail()),
                ]),
              ),
              UiRow(
                key: const Key('make-room-delete'),
                icon: Icons.delete_outline_rounded,
                title: Tx.deleteSomething,
                detail: Tx.deleteSomethingDetail,
                chevron: !_deleting,
                onTap: () => setState(() => _deleting = !_deleting),
              ),
              if (_deleting) Flexible(child: _files(vault)),
              UiRow(
                key: const Key('make-room-pieces'),
                icon: Icons.inventory_2_outlined,
                title: Tx.addStoragePieces,
                detail: Tx.addStoragePiecesDetail,
                onTap: () => pushVaultRoute(context, MaterialPageRoute<void>(builder: (_) => const StorageScreen())),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  Widget _files(VaultProvider vault) {
    final files = vault.largestFirst();
    if (files.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: Ui.gutter, vertical: 8),
        child: Text(Tx.nothingToDelete, style: Ui.detail()),
      );
    }
    return ListView.builder(
      shrinkWrap: true,
      itemCount: files.length,
      itemBuilder: (context, i) {
        final f = files[i];
        return UiRow(
          key: Key('make-room-${f.id}'),
          title: f.title,
          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
            Text(formatBytes(f.bytes), style: Ui.data(size: 13)),
            const SizedBox(width: 10),
            const Icon(Icons.delete_outline_rounded, size: 20, color: Ui.alert),
          ]),
          chevron: false,
          onTap: () => _delete(vault, f),
        );
      },
    );
  }
}
