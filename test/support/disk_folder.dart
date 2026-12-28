// A folder on the computer's disk in place of the one Android's picker would
// give (ExportFolder), for exports of several items. It keeps the promises
// the phone's side makes: a copy is made empty, never over another file, and
// its end reads it back.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:gesture_unlock/services/export_store.dart';

class DiskFolder implements ExportFolder {
  final Directory dir;
  DiskFolder(this.dir);

  /// Called before each piece is written, with how much is there already.
  FutureOr<void> Function(DiskCopy copy, int written)? onWrite;

  /// Called once a copy is written and before it is read back.
  FutureOr<void> Function(DiskCopy copy)? onCheck;

  /// Copies can't be deleted.
  bool stuck = false;

  int releases = 0;
  final made = <DiskCopy>[];

  @override
  String get location => dir.path;
  @override
  Future<List<String>> names() async => [for (final f in dir.listSync()) f.uri.pathSegments.last];
  @override
  FolderCopy copy(String name) => DiskCopy(this, name);
  @override
  Future<void> release() async => releases++;

  /// What is in it: names and contents.
  Map<String, Uint8List> get files =>
      {for (final f in dir.listSync().cast<File>()) f.uri.pathSegments.last: f.readAsBytesSync()};
}

class DiskCopy implements FolderCopy {
  final DiskFolder folder;
  final String name;
  DiskCopy(this.folder, this.name);

  late final file = File('${folder.dir.path}/$name');
  final _stop = Completer<void>();
  final _given = BytesBuilder();
  RandomAccessFile? _out;

  /// Completes once the export was told to end.
  Future<void> get stopped => _stop.future;

  @override
  ({String location, String name})? made;
  @override
  bool removed = false;

  @override
  Future<void> create() async {
    file.createSync(exclusive: true);
    made = (location: '${folder.location}/$name', name: name);
    folder.made.add(this);
  }

  @override
  Future<void> open() async => _out = file.openSync(mode: FileMode.writeOnly);

  @override
  Future<void> write(Uint8List bytes) async {
    await folder.onWrite?.call(this, _given.length);
    if (_stop.isCompleted) throw const ExportStopped();
    _given.add(Uint8List.fromList(bytes)); // the vault wipes them
    _out!.writeFromSync(bytes);
  }

  @override
  Future<void> close() async {
    _out!.closeSync();
    _out = null;
    await folder.onCheck?.call(this);
    if (_stop.isCompleted) throw const ExportStopped();
    if (!listEquals(file.readAsBytesSync(), _given.takeBytes())) throw const ExportDiffers();
  }

  @override
  void stop() {
    if (!_stop.isCompleted) _stop.complete();
  }

  @override
  Future<void> discard() async {
    _out?.closeSync();
    _out = null;
    if (folder.stuck) return;
    file.deleteSync();
    removed = true;
  }
}
