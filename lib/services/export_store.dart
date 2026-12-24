import 'dart:async';
import 'dart:convert';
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
  static const MethodChannel _ch = MethodChannel('app.media/out');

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
  static const MethodChannel _ch = MethodChannel('app.media/out');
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

// ─── Several at once, into one folder ─────────────────────────────

/// A finished copy, read back, was not what had been written.
class ExportDiffers implements Exception {
  const ExportDiffers();
  @override
  String toString() => 'the copy is not the same as the original';
}

/// An export the user stopped.
class ExportStopped implements Exception {
  const ExportStopped();
  @override
  String toString() => 'stopped';
}

/// A folder outside the vault that several copies go into.
abstract class ExportFolder {
  /// How the vault remembers it: the beginning of its copies' locations.
  String get location;

  /// The names of what is in it now.
  Future<List<String>> names();

  /// A copy to be made in it, called [name].
  FolderCopy copy(String name);

  /// None of the vault's copies is left in it: the app lets go of it.
  Future<void> release();
}

/// One copy in an [ExportFolder]. [create] makes it, empty, so that the
/// vault can list it before a byte is written. [close] also reads it back
/// and throws [ExportDiffers] if it is not what was written.
abstract class FolderCopy implements ExportSink {
  /// Where it is and what it is called there. Null before [create].
  ({String location, String name})? get made;

  Future<void> create();

  /// Ends it now, whatever it is doing: the next [write] fails, or [close].
  void stop();

  /// Whether it is gone, after [discard].
  bool get removed;
}

/// A folder picked with Android's folder picker.
class SafExportFolder implements ExportFolder {
  static const MethodChannel _ch = MethodChannel('app.media/out');

  @override
  final String location;
  const SafExportFolder(this.location);

  /// Asks for a folder; null if the user cancelled. [initial]: where the
  /// picker opens (tests).
  static Future<ExportFolder?> pick({String? initial}) async {
    final uri = await _ch.invokeMethod<String>('pickFolder', {'initial': initial});
    return uri == null ? null : SafExportFolder(uri);
  }

  /// The folder the copy at [location] was put into, if it was one of
  /// several exported at once. (A document in a picked folder has an
  /// address of the form `…/tree/<folder>/document/<document>`.)
  static String? of(String location) =>
      RegExp(r'^(content://[^/]+/tree/[^/]+)/document/').firstMatch(location)?.group(1);

  /// After copies were taken off the list: lets go of the folder that
  /// [location] was in, unless one of the copies still listed is in it too.
  static Future<void> releaseIfEmpty(String location, Iterable<ExportRecord> left) async {
    final folder = of(location);
    if (folder == null || left.any((r) => of(r.location) == folder)) return;
    try {
      await SafExportFolder(folder).release();
    } catch (_) {} // Android keeps the permission: a name in its list, no more
  }

  @override
  Future<List<String>> names() async => await _ch.invokeListMethod<String>('names', {'folder': location}) ?? const [];

  @override
  FolderCopy copy(String name) => _SafFolderCopy(location, name);

  @override
  Future<void> release() => _ch.invokeMethod('releaseFolder', {'folder': location});
}

class _SafFolderCopy implements FolderCopy {
  static const MethodChannel _ch = MethodChannel('app.media/out');
  final String folder;
  final String name;
  int? _handle;
  bool _stopped = false;
  _SafFolderCopy(this.folder, this.name);

  @override
  ({String location, String name})? made;

  @override
  bool removed = false;

  @override
  Future<void> create() async {
    final m = (await _ch.invokeMapMethod<String, Object?>('createIn', {'folder': folder, 'name': name}))!;
    made = (location: m['uri'] as String, name: m['name'] as String);
  }

  @override
  Future<void> open() async => _handle = await _ch.invokeMethod<int>('open', {'uri': made!.location, 'tally': true});

  @override
  Future<void> write(Uint8List bytes) {
    if (_stopped) throw const ExportStopped();
    return _ch.invokeMethod('write', {'handle': _handle, 'data': bytes});
  }

  @override
  Future<void> close() async {
    if (_stopped) throw const ExportStopped();
    final h = _handle;
    _handle = null; // closed there, whatever it answers
    final bool same;
    try {
      same = await _ch.invokeMethod<bool>('closeChecked', {'handle': h, 'uri': made!.location}) ?? false;
    } on PlatformException {
      if (_stopped) throw const ExportStopped();
      rethrow;
    }
    if (!same) throw const ExportDiffers();
  }

  @override
  void stop() {
    _stopped = true;
    unawaited(_ch.invokeMethod('stopCheck').catchError((Object _) => null));
  }

  @override
  Future<void> discard() async {
    final h = _handle;
    _handle = null;
    final at = made!.location;
    removed = await _ch.invokeMethod<bool>('discard', {'handle': h, 'uri': at}) == true || !await SafExports.exists(at);
  }
}

/// What copies are called outside the vault.
class ExportNames {
  ExportNames._();

  /// A name for [title] that no file in [taken] has, and adds it to them.
  /// Phones' storage takes "A.jpg" and "a.jpg" for the same file, and
  /// [taken] holds the names in lower case.
  static String free(String title, Set<String> taken) {
    final clean = _clean(title);
    final dot = clean.lastIndexOf('.');
    final hasEnding = dot > 0 && clean.length - dot <= 12;
    final base = hasEnding ? clean.substring(0, dot) : clean;
    final ending = hasEnding ? clean.substring(dot) : '';
    for (var n = 1;; n++) {
      final name = '${_cut(base, _maxBytes - ending.length * 4 - 8)}${n == 1 ? '' : ' ($n)'}$ending';
      if (taken.add(name.toLowerCase())) return name;
    }
  }

  /// A file name can have 255 bytes.
  static const int _maxBytes = 240;

  /// Without what a file name can't hold, on the phone or on a computer.
  static String _clean(String title) {
    var s = title.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f\x7f]'), '_').trim();
    s = s.replaceAll(RegExp(r'[. ]+$'), '');
    if (s.startsWith('.')) s = '_$s'; // it would be hidden there
    return s.isEmpty ? 'file' : s;
  }

  static String _cut(String s, int bytes) {
    if (utf8.encode(s).length <= bytes) return s;
    final out = StringBuffer();
    var n = 0;
    for (final r in s.runes) {
      final c = String.fromCharCode(r);
      n += utf8.encode(c).length;
      if (n > bytes) break;
      out.write(c);
    }
    return out.toString().trimRight();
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
