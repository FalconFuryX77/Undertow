import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../vault/vault_container.dart';

/// One decrypted copy the user exported: kept in the vault's own settings
/// (inside the vault, encrypted), so the vault can list it and delete it.
class ExportRecord {
  final String id;

  /// Where it was written: a `content://` document the user picked.
  final String location;
  final String title;
  final DateTime at;
  final int size;

  /// The vault item it is a copy of (recorded since Stage 6; null before).
  final String? item;

  const ExportRecord(
      {required this.id, required this.location, required this.title, required this.at, required this.size, this.item});

  Map<String, Object?> toJson() =>
      {'i': id, 'u': location, 't': title, 'a': at.millisecondsSinceEpoch, 's': size, 'it': ?item};

  ExportRecord withTitle(String t) => ExportRecord(id: id, location: location, title: t, at: at, size: size, item: item);

  static ExportRecord? fromJson(Object? j) {
    if (j is! Map) return null;
    final id = j['i'], u = j['u'], t = j['t'], a = j['a'], s = j['s'];
    if (id is! String || u is! String || t is! String || a is! int || s is! int) return null;
    final it = j['it'];
    return ExportRecord(
        id: id, location: u, title: t, at: DateTime.fromMillisecondsSinceEpoch(a), size: s, item: it is String ? it : null);
  }
}

/// The open vault's list of exported copies.
class ExportLog {
  ExportLog._();

  static const String key = 'exports';

  static List<ExportRecord> records(VaultSession s) => [
        for (final j in (s.extras[key] as List? ?? const [])) ?ExportRecord.fromJson(j),
      ];

  static Future<void> add(VaultSession s, ExportRecord r) =>
      s.putExtra(key, [for (final e in records(s)) e.toJson(), r.toJson()]);

  /// Sealed mode: the copies listed of an item sealed away no longer name
  /// it ([title] instead). Records made before Stage 6 don't say which
  /// item they copied: those with [oldTitle] and [size] are taken as its.
  /// The record stays (it is how the copy outside the vault is found and
  /// deleted); its location is kept as it is.
  static Future<void> retitle(VaultSession s, {required String item, required String oldTitle, required int size, required String title}) {
    var changed = false;
    final out = [
      for (final e in records(s))
        if (e.item == item || (e.item == null && e.title == oldTitle && e.size == size)) ...[
          () {
            changed = true;
            return e.withTitle(title).toJson();
          }(),
        ] else
          e.toJson(),
    ];
    return changed ? s.putExtra(key, out) : Future.value();
  }

  static Future<void> remove(VaultSession s, String id) {
    final left = [for (final e in records(s)) if (e.id != id) e.toJson()];
    return s.putExtra(key, left.isEmpty ? null : left);
  }
}

/// What happened when the app tried to delete an exported copy.
enum DeleteOutcome {
  deleted,

  /// Not there any more, or out of the app's reach (moved, renamed, deleted
  /// by the user, or its storage removed).
  gone,
  failed,
}

/// Writing exported copies where the user chooses (Android's "save as"),
/// and deleting them again. See ExportWriter.kt.
class SafExports {
  SafExports._();
  static const MethodChannel _ch = MethodChannel('app.vault/export');

  /// Asks where to put a copy named [name]; null if the user cancelled.
  static Future<String?> pick(String name, String mime) => _ch.invokeMethod<String>('pick', {'name': name, 'mime': mime});

  static Future<DeleteOutcome> delete(String location) async {
    final r = await _ch.invokeMethod<String>('delete', {'uri': location});
    return switch (r) {
      'deleted' => DeleteOutcome.deleted,
      'gone' => DeleteOutcome.gone,
      _ => DeleteOutcome.failed,
    };
  }

  /// Whether the copy can still be reached from here.
  static Future<bool> exists(String location) async => await _ch.invokeMethod<bool>('exists', {'uri': location}) ?? false;
}

/// An export into a document the user picked.
class SafExportSink implements ExportSink {
  static const MethodChannel _ch = MethodChannel('app.vault/export');
  final String location;
  int? _handle;
  SafExportSink(this.location);

  @override
  Future<void> open() async => _handle = await _ch.invokeMethod<int>('open', {'uri': location});

  @override
  Future<void> write(Uint8List bytes) => _ch.invokeMethod('write', {'handle': _handle, 'data': bytes});

  @override
  Future<void> close() async {
    final h = _handle;
    _handle = null;
    if (h != null) await _ch.invokeMethod('close', {'handle': h});
  }

  @override
  Future<void> discard() async {
    final h = _handle;
    _handle = null;
    await _ch.invokeMethod('discard', {'handle': h, 'uri': location});
  }
}

/// Exports made before v3.4 went into a folder of the app's own on the
/// phone's shared storage (Android/data/…/files/downloads), which the Files
/// app doesn't show, and nothing ever removed them. Lists and deletes them.
class LegacyExports {
  LegacyExports._();

  static Future<Directory?> folder() async {
    if (!Platform.isAndroid) return null;
    try {
      return await getDownloadsDirectory();
    } catch (_) {
      return null;
    }
  }

  static Future<List<File>> list({Future<Directory?> Function() dir = folder}) async {
    final d = await dir();
    if (d == null || !await d.exists()) return const [];
    return [for (final e in d.listSync()) if (e is File) e]..sort((a, b) => a.path.compareTo(b.path));
  }
}
