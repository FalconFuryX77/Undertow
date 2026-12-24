import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../services/export_store.dart';
import '../services/vault_service.dart';
import '../theme/ui.dart';
import '../util/format.dart';
import '../vault/vault_container.dart';

/// "What I exported": every decrypted copy this vault wrote outside itself,
/// with a way to delete each one (or all), and the exports earlier versions
/// left in the app's hidden folder.
class ExportLogScreen extends StatefulWidget {
  /// Replaced in tests.
  final Future<bool> Function(String location) exists;
  final Future<DeleteOutcome> Function(String location) delete;
  final Future<List<File>> Function() legacy;

  const ExportLogScreen({
    super.key,
    this.exists = SafExports.exists,
    this.delete = SafExports.delete,
    this.legacy = LegacyExports.list,
  });

  @override
  State<ExportLogScreen> createState() => _ExportLogScreenState();
}

class _ExportLogScreenState extends State<ExportLogScreen> {
  /// Whether each listed copy could be reached when the screen opened.
  final Map<String, bool> _reachable = {};
  List<File> _old = const [];
  String? _note;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    final s = context.read<VaultService>().session;
    if (s == null) return;
    for (final r in ExportLog.records(s)) {
      bool ok;
      try {
        ok = await widget.exists(r.location);
      } catch (_) {
        ok = false;
      }
      if (!mounted) return;
      setState(() => _reachable[r.id] = ok);
    }
    final old = await widget.legacy();
    if (mounted) setState(() => _old = old);
  }

  Future<void> _deleteOne(ExportRecord r) async {
    final s = context.read<VaultService>().session;
    if (s == null) return;
    setState(() => _busy = true);
    try {
      final outcome = await widget.delete(r.location);
      if (outcome == DeleteOutcome.failed) {
        setState(() => _note = '"${r.title}" could not be deleted. It is still listed; try again.');
        return;
      }
      await _takeOff(s, r);
      setState(() => _note = outcome == DeleteOutcome.deleted
          ? '"${r.title}" deleted.'
          : '"${r.title}" can no longer be reached from here: it was moved, renamed or deleted outside the app. '
              'If it still exists somewhere, delete it yourself. It is off the list now.');
    } catch (e) {
      setState(() => _note = '"${r.title}" could not be deleted: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Off the list; the last one of a folder takes the app's lasting
  /// permission for that folder with it.
  Future<void> _takeOff(VaultSession s, ExportRecord r) async {
    await ExportLog.remove(s, r.id);
    await SafExportFolder.releaseIfEmpty(r.location, ExportLog.records(s));
  }

  Future<void> _deleteAll() async {
    final s = context.read<VaultService>().session;
    if (s == null) return;
    setState(() => _busy = true);
    var deleted = 0, gone = 0, failed = 0;
    try {
      for (final r in ExportLog.records(s)) {
        DeleteOutcome outcome;
        try {
          outcome = await widget.delete(r.location);
        } catch (_) {
          outcome = DeleteOutcome.failed;
        }
        if (outcome == DeleteOutcome.failed) {
          failed++;
          continue;
        }
        await _takeOff(s, r);
        if (outcome == DeleteOutcome.deleted) {
          deleted++;
        } else {
          gone++;
        }
      }
      setState(() => _note = [
            '$deleted deleted.',
            if (gone > 0) '$gone could no longer be reached (moved, renamed or deleted outside the app); delete them '
                'yourself if they still exist.',
            if (failed > 0) '$failed could not be deleted and are still listed.',
          ].join(' '));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteOld(List<File> files) async {
    setState(() => _busy = true);
    var n = 0;
    for (final f in files) {
      try {
        await f.delete();
        n++;
      } catch (_) {}
    }
    final old = await widget.legacy();
    if (mounted) {
      setState(() {
        _old = old;
        _busy = false;
        _note = '$n earlier ${n == 1 ? 'export' : 'exports'} deleted.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = context.read<VaultService>().session;
    final records = s == null ? const <ExportRecord>[] : ExportLog.records(s);
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded, size: 22),
          tooltip: 'Back',
          onPressed: () => Navigator.pop(context),
        ),
        title: const Text('What I exported'),
      ),
      body: ListView(
        padding: const EdgeInsets.only(top: 8, bottom: 24),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(Ui.gutter, 0, Ui.gutter, 14),
            child: Text(
              Tx.eachExportIsAnUnencryptedCopy,
              style: Ui.detail(color: Ui.ink3),
            ),
          ),
          if (_note != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(Ui.gutter, 0, Ui.gutter, 14),
              child: Text(_note!, key: const Key('exports-note'), style: Ui.detail(color: Ui.ink)),
            ),
          UiGroup(label: Tx.exportedFromThisVault, children: [
            if (records.isEmpty)
              const UiRow(key: Key('exports-empty'), title: 'Nothing exported', chevron: false),
            for (final r in records)
              UiRow(
                key: Key('export-${r.id}'),
                title: r.title,
                detail: '${formatBytes(r.size)} · ${_date(r.at)}'
                    '${_reachable[r.id] == false ? ' · can no longer be reached from here' : ''}',
                chevron: false,
                trailing: IconButton(
                  key: Key('export-delete-${r.id}'),
                  tooltip: 'Delete the exported copy',
                  icon: const Icon(Icons.delete_outline_rounded, size: 20, color: Ui.ink2),
                  onPressed: _busy ? null : () => _deleteOne(r),
                ),
              ),
            if (records.length > 1)
              UiRow(
                key: const Key('exports-delete-all'),
                icon: Icons.delete_sweep_outlined,
                title: 'Delete every exported copy',
                destructive: true,
                onTap: _busy ? null : _deleteAll,
              ),
          ]),
          if (_old.isNotEmpty)
            UiGroup(label: 'Earlier exports in the app\'s own folder', children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Text(
                  Tx.versionsBeforeSavedExportsInA,
                  style: Ui.detail(),
                ),
              ),
              for (final f in _old)
                UiRow(
                  title: f.uri.pathSegments.last,
                  detail: formatBytes(_size(f)),
                  chevron: false,
                  trailing: IconButton(
                    tooltip: 'Delete',
                    icon: const Icon(Icons.delete_outline_rounded, size: 20, color: Ui.ink2),
                    onPressed: _busy ? null : () => _deleteOld([f]),
                  ),
                ),
              UiRow(
                key: const Key('old-exports-delete-all'),
                icon: Icons.delete_sweep_outlined,
                title: 'Delete all of them',
                destructive: true,
                onTap: _busy ? null : () => _deleteOld(_old),
              ),
            ]),
        ],
      ),
    );
  }

  static int _size(File f) {
    try {
      return f.lengthSync();
    } catch (_) {
      return 0;
    }
  }

  static String _date(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')} '
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
}
