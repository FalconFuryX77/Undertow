import 'package:gesture_unlock/text/texts.g.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../navigation/vault_routes.dart';
import '../providers/vault_provider.dart';
import '../recorder/overwrite.dart';
import '../services/vault_service.dart';
import '../theme/ui.dart';
import '../util/format.dart';
import 'backup_screen.dart';
import 'fetch_dialog.dart';
import 'make_room.dart';

/// Before the open vault is set to replacing its oldest recordings when
/// everything is full: what that means, held to confirm. The PIN comes after
/// it (mayChangeSetting).
Future<bool> askToOverwrite(BuildContext context) async {
  final session = context.read<VaultService>().session;
  if (session == null) return false;
  final yes = await showVaultSheet<bool>(
    context: context,
    isScrollControlled: true,
    builder: (_) => _AskSheet(hasBackup: session.extras.keys.any((k) => k == 'sync.config')),
  );
  return yes == true;
}

class _AskSheet extends StatelessWidget {
  final bool hasBackup;
  const _AskSheet({required this.hasBackup});

  @override
  Widget build(BuildContext context) => _Sheet(
        key: const Key('overwrite-ask'),
        title: Tx.replaceAsk,
        children: [
          Row(children: [
            const Icon(Icons.warning_amber_rounded, size: 28, color: Ui.alert),
            const SizedBox(width: 12),
            Expanded(child: Text(Tx.replaceCaution, style: Ui.body(color: Ui.alert))),
          ]),
          for (final t in [Tx.replaceWhat, Tx.replaceBackup, Tx.replaceSafe, Tx.replaceNotWhile, Tx.replaceLimits])
            Padding(padding: const EdgeInsets.only(top: 12), child: Text(t, style: Ui.body(size: 15))),
          if (!hasBackup) ...[
            const SizedBox(height: 16),
            Text(Tx.replaceNoBackup, style: Ui.body(size: 15, color: Ui.signal)),
            const SizedBox(height: 8),
            OutlinedButton(
              key: const Key('overwrite-set-up'),
              onPressed: () => pushVaultRoute(context, MaterialPageRoute<void>(builder: (_) => const BackupScreen())),
              child: Text(Tx.replaceSetUpBackup),
            ),
          ],
          const SizedBox(height: 20),
          UiHoldButton(key: const Key('overwrite-hold'), label: Tx.holdToTurnOn, onConfirmed: () => popVaultRoute(context, true)),
        ],
      );
}

/// In the vault, until it has been looked at: what gave way.
class ReplacedLine extends StatelessWidget {
  const ReplacedLine({super.key});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: context.read<VaultProvider>().replaced,
        builder: (context, list, _) => list.isEmpty
            ? const SizedBox.shrink()
            : Padding(
                padding: const EdgeInsets.fromLTRB(Ui.gutter, 0, 8, 12),
                child: Row(children: [
                  const Icon(Icons.autorenew_rounded, size: 16, color: Ui.signal),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(list.length == 1 ? Tx.oneOlderReplaced : Tx.xOlderReplaced(list.length),
                        key: const Key('home-replaced'), style: Ui.detail()),
                  ),
                  TextButton(
                    key: const Key('home-replaced-show'),
                    onPressed: () => showVaultSheet<void>(context: context, isScrollControlled: true, builder: (_) => _ReplacedSheet(list)),
                    child: Text(Tx.replacedShow),
                  ),
                ]),
              ),
      );
}

class _ReplacedSheet extends StatelessWidget {
  final List<Replaced> list;
  const _ReplacedSheet(this.list);

  static String _became(Replaced r) => switch (r.kept) {
        Kept.gone => Tx.replacedGone,
        final k => whereItIs(There(r.on ?? r.recorded, asked: k == Kept.inBackup)),
      };

  @override
  Widget build(BuildContext context) => _Sheet(
        key: const Key('replaced-list'),
        title: list.length == 1 ? Tx.oneOlderReplaced : Tx.xOlderReplaced(list.length),
        children: [
          for (final r in list)
            _Line(title: r.title, detail: '${formatDay(r.recorded)} · ${formatBytes(r.bytes)} · ${_became(r)}', gone: r.kept == Kept.gone),
          const SizedBox(height: 16),
          OutlinedButton(
            key: const Key('replaced-seen'),
            onPressed: () async {
              await context.read<VaultProvider>().replacedSeen(list);
              if (context.mounted) popVaultRoute(context);
            },
            child: Text(Tx.replacedSeen),
          ),
        ],
      );
}

/// Before what came in while the vault was locked replaces anything: which
/// would go. Nothing does unless its owner holds the button.
Future<void> showReplaceForWaiting(BuildContext context, List<WouldGo> wouldGo) async {
  final another = await showVaultSheet<bool>(context: context, isScrollControlled: true, builder: (_) => _ReplaceSheet(wouldGo));
  if (another == true && context.mounted) await showMakeRoom(context);
}

class _ReplaceSheet extends StatelessWidget {
  final List<WouldGo> wouldGo;
  const _ReplaceSheet(this.wouldGo);

  @override
  Widget build(BuildContext context) => _Sheet(
        key: const Key('replace-waiting'),
        title: Tx.replaceForWaiting,
        children: [
          Text(Tx.replaceForWaitingWhat, style: Ui.body(size: 15)),
          const SizedBox(height: 8),
          for (final (item: i, :inBackup) in wouldGo)
            _Line(
              title: i.title,
              detail: '${formatDay(i.createdAt)} · ${formatBytes(i.fileSizeBytes)} · ${inBackup ? Tx.replaceStays : Tx.replacedGone}',
              gone: !inBackup,
            ),
          const SizedBox(height: 16),
          UiHoldButton(
            key: const Key('replace-hold'),
            label: Tx.replaceNow,
            onConfirmed: () {
              context.read<VaultProvider>().replaceForWaiting(wouldGo).catchError((Object e) => debugPrint('not replaced: $e'));
              popVaultRoute(context, false);
            },
          ),
          const SizedBox(height: 8),
          TextButton(key: const Key('replace-another'), onPressed: () => popVaultRoute(context, true), child: Text(Tx.makeRoomAnotherWay)),
        ],
      );
}

class _Line extends StatelessWidget {
  final String title, detail;
  final bool gone;
  const _Line({required this.title, required this.detail, this.gone = false});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: Ui.body(size: 15)),
          Text(detail, style: Ui.detail(color: gone ? Ui.alert : Ui.ink2)),
        ]),
      );
}

class _Sheet extends StatelessWidget {
  final String title;
  final List<Widget> children;
  const _Sheet({super.key, required this.title, required this.children});

  @override
  Widget build(BuildContext context) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .85),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(Ui.gutter, 0, Ui.gutter, 16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(title, style: Ui.heading()),
              const SizedBox(height: 12),
              ...children,
            ]),
          ),
        ),
      );
}
