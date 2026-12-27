import 'package:gesture_unlock/text/texts.g.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../navigation/vault_routes.dart';
import '../providers/vault_provider.dart';
import '../services/vault_service.dart';
import '../theme/ui.dart';
import '../util/format.dart';
import '../vault/shells/android_shells.dart';
import '../vault/shells/piece_sizes.dart';
import '../vault/shells/shell_apps.dart';
import '../vault/vault_container.dart';
import 'settings_visit.dart';

/// Storage pieces (Stage 4e, docs/SHELLS_DESIGN.md): a large vault is
/// spread over small add-on apps, none over 4 GB, any two of which can go
/// missing without losing anything.
/// The piece-size choices as Android's Settings counts (1 GB = 10⁹ bytes).
String sizeLabel(int? bytes) {
  if (bytes == null) return 'Auto';
  if (bytes >= 1000000000) return '${bytes ~/ 1000000000} GB';
  if (bytes >= 1000000) return '${bytes ~/ 1000000} MB';
  return '${bytes ~/ 1000} KB';
}

class StorageScreen extends StatefulWidget {
  /// Android's installer; a stand-in in tests.
  final ShellInstaller installer;
  const StorageScreen({super.key, this.installer = const AndroidShellInstaller()});

  @override
  State<StorageScreen> createState() => _StorageScreenState();
}

class _StorageScreenState extends State<StorageScreen> {
  bool _busy = false;
  double? _progress;
  int _size = 0;
  int _needed = 0;

  VaultSession? get _s => context.read<VaultService>().session;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    final s = _s;
    if (s == null) return;
    final size = await s.capacityBytes;
    final needed = await s.shellsNeededToGrow();
    if (mounted) {
      setState(() {
        _size = size;
        _needed = needed;
      });
    }
  }

  void _say(String msg) {
    if (mounted) sayInVault(context, SnackBar(content: Text(msg)), replace: true);
  }

  /// Android must first allow this app to install apps (once).
  Future<bool> _mayInstall() async {
    if (await widget.installer.canInstall()) return true;
    _say('Allow this app to install apps, then come back and tap again.');
    await widget.installer.allowInstalls();
    return false;
  }

  /// Installs [shells] one by one (Android asks for each); returns those installed.
  Future<List<int>> _install(List<int> shells) async {
    final done = <int>[];
    for (final shell in shells) {
      final r = await widget.installer.install(shell);
      if (r != 'installed') {
        _say(r == 'cancelled' ? 'Not installed.' : "Couldn't install: $r");
        break;
      }
      done.add(shell);
    }
    return done;
  }

  Future<void> _run(Future<void> Function() op) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await op();
    } catch (e) {
      _say("That didn't work: $e");
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _progress = null;
        });
      }
      await _refresh();
    }
  }

  Future<void> _add() => _run(() async {
        if (!await mayChangeSetting(context) || !mounted) return;
        final s = _s;
        final provider = context.read<VaultProvider?>();
        if (s == null || !await _mayInstall()) return;
        final want = s.hasShells ? (_needed > 0 ? _needed : 1) : 3;
        final installed = (await s.installedShells()).toSet();
        var free = await s.freeShells();
        final toInstall = <int>[];
        for (var i = 0; i < ShellApps.suffixes.length && free.length + toInstall.length < want; i++) {
          if (!installed.contains(i)) toInstall.add(i);
        }
        free = [...free, ...await _install(toInstall)];
        if (free.length < want) return;
        await s.attachShells(free.take(want).toList());
        provider?.roomMade();
        _say('Storage added.');
      });

  Future<void> _restore() => _run(() async {
        final s = _s;
        if (s == null) return;
        final installed = (await s.installedShells()).toSet();
        final missing = [for (final x in s.lostShells) if (!installed.contains(x)) x];
        if (missing.isNotEmpty) {
          if (!await _mayInstall()) return;
          await _install(missing);
        }
        final still = await s.rebuildShells(onProgress: (p) {
          if (mounted) setState(() => _progress = p);
        });
        _say(still.isEmpty ? 'Everything is whole again.' : '${still.length} still missing.');
      });

  @override
  Widget build(BuildContext context) {
    final s = _s;
    final pieces = s?.storagePieces ?? const <PieceInfo>[];
    final lost = s?.lostShells ?? const <int>[];
    final fill = s?.pieceFillSetting;
    // Only sizes that leave room for the header under this build's cap.
    final cap = s?.pieceCap ?? PieceSizes.production.cap;
    final choices = [
      for (final c in [...PieceSizes.choices, if (kDebugMode) 6 * 1024 * 1024])
        if (c == null || c ~/ PieceSizes.chunk * PieceSizes.chunk <= cap - PieceSizes.chunk) c,
    ];
    String name(PieceInfo p) => p.shell < 0 ? 'This app' : ShellApps.labels[p.shell];
    String role(PieceInfo p) => switch (p.role) { 'main' || 'data' => Tx.holdsPartOfTheVault, _ => 'holds the spare copy that repairs missing pieces' };
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(icon: const Icon(Icons.arrow_back_rounded, size: 22), tooltip: 'Back', onPressed: () => Navigator.pop(context)),
        title: const Text('Storage pieces'),
      ),
      body: ListView(
        padding: const EdgeInsets.only(top: 8, bottom: 24),
        children: [
          UiGroup(label: 'Why', dividerIndent: 16, children: [
            UiRow(
              title: 'No file over 4 GB',
              detail: Tx.aLargeVaultIsSpreadOver,
              chevron: false,
            ),
            UiRow(title: Tx.thisVault, value: formatBytes(_size), chevron: false),
            if (!(s?.hasShells ?? false) && _size >= 2000000000)
              const UiRow(title: 'Over 2 GB', detail: 'Add storage pieces now, before this app runs out of room.', chevron: false),
          ]),
          if (pieces.isNotEmpty)
            UiGroup(label: 'Pieces', children: [
              for (final p in pieces)
                UiRow(
                  key: Key('piece-${p.role}-${p.shell}'),
                  icon: p.lost ? Icons.report_problem_outlined : Icons.inventory_2_outlined,
                  title: name(p),
                  detail: p.lost ? 'Missing' : role(p),
                  value: formatBytes(p.bytes),
                  destructive: p.lost,
                  chevron: false,
                ),
            ]),
          UiGroup(children: [
            if (lost.isNotEmpty)
              UiRow(
                key: const Key('storage-repair'),
                icon: Icons.build_outlined,
                title: 'Repair missing pieces',
                detail: '${lost.length} missing. Installs them again (one tap each) and rebuilds them.',
                onTap: _busy ? null : _restore,
              ),
            UiRow(
              key: const Key('storage-add'),
              icon: Icons.add_box_outlined,
              title: 'Add storage pieces',
              detail: (s?.hasShells ?? false)
                  ? (_needed > 0 ? 'Needs $_needed more to grow' : 'One more piece, for room ahead')
                  : 'Three pieces: one for data, two for repairs',
              onTap: _busy ? null : _add,
            ),
            if (_progress != null) Padding(padding: const EdgeInsets.all(16), child: LinearProgressIndicator(value: _progress)),
          ]),
          UiGroup(label: 'Advanced', children: [
            UiRow(
              icon: Icons.straighten_rounded,
              title: 'Size of each new piece',
              detail: 'Auto: 3 GB. Smaller pieces mean more of them.',
              chevron: false,
              trailing: DropdownButton<int?>(
                key: const Key('storage-piece-size'),
                value: choices.contains(fill) ? fill : null,
                underline: const SizedBox(),
                items: [
                  for (final c in choices)
                    DropdownMenuItem(value: c, child: Text(sizeLabel(c))),
                ],
                onChanged: _busy || s == null
                    ? null
                    : (v) async {
                        if (!await mayChangeSetting(context)) return;
                        await s.setPieceFill(v);
                        await _refresh();
                      },
              ),
            ),
          ]),
        ],
      ),
    );
  }
}
