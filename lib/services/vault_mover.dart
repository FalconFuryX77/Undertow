import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

import '../vault/vault_container.dart';
import 'vault_service.dart';

/// Moving a vault (with its decoy) to another phone, or to a reinstalled or
/// renamed app, without a backup server: the encrypted vault file is copied
/// to a place the user picks, with a one-time transfer code; the other
/// install copies it in, opens it with the code and sets its own PINs.
/// See [VaultSession.exportForTransfer].
class VaultMover {
  static const MethodChannel _ch = MethodChannel('app.media/copy');

  /// Where to write the copy (Android's "save as"); null if cancelled.
  static Future<String?> pickDestination(String name) => _ch.invokeMethod<String>('create', {'name': name});

  /// The copy to move in (Android's "open"); null if cancelled.
  static Future<String?> pickSource() => _ch.invokeMethod<String>('open');

  static Future<({int done, int total})> progress() async {
    final m = (await _ch.invokeMapMethod<String, Object?>('progress'))!;
    return (done: (m['done'] as num).toInt(), total: (m['total'] as num).toInt());
  }

  /// Copies the open vault's container to [uri], with its transfer slot.
  /// Returns the transfer code. A lock stops the copy at once (Android
  /// deletes what was written) instead of waiting for it to finish.
  static Future<Uint8List> moveOut(VaultService vaults, String uri) async {
    final session = vaults.session ?? (throw StateError(Tx.vaultIsLocked));
    final path = (await vaults.containerFile()).path;
    return session.exportForTransfer(
      (offset, slot) => _ch.invokeMethod('copyOut', {'path': path, 'uri': uri, 'patchOffset': offset, 'patch': slot}),
      abort: () => unawaited(_ch.invokeMethod<void>('cancel').catchError((Object _) {})),
    );
  }

  /// Stage 4e: moves a vault spread over storage pieces out in parts, one
  /// to each of [uris] (picked beforehand, one per part, in order). Parts
  /// written before a failure are deleted. Returns the transfer code.
  static Future<Uint8List> moveOutParts(VaultService vaults, List<String> uris, {void Function(double)? onProgress}) {
    final session = vaults.session ?? (throw StateError(Tx.vaultIsLocked));
    return session.exportPartsForTransfer((k, n) async {
      if (n != uris.length) throw StateError('${uris.length} places for $n parts');
      return _UriSink(uris[k], (await _ch.invokeMethod<int>('openOut', {'uri': uris[k]}))!);
    }, onProgress: onProgress);
  }

  /// Stage 4e: copies a further part of a move in, next to where the
  /// container goes (taken in and deleted by completePartsTransfer).
  static Future<File> copyPartIn(VaultService vaults, String uri) async {
    final dest = File('${(await vaults.containerFile()).path}.part');
    await _ch.invokeMethod('copyIn', {'uri': uri, 'path': dest.path});
    return dest;
  }

  /// Removes the copy (after a failed move).
  static Future<void> deleteCopy(String uri) => _ch.invokeMethod('delete', {'uri': uri});

  /// Copies a moved vault file in, next to where the container goes.
  static Future<File> copyIn(VaultService vaults, String uri) async {
    final dest = File('${(await vaults.containerFile()).path}.move');
    await _ch.invokeMethod('copyIn', {'uri': uri, 'path': dest.path});
    return dest;
  }

  /// 16 bytes as 8 groups of 4 hex characters.
  static String formatCode(Uint8List code) {
    final h = code.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return [for (var i = 0; i < h.length; i += 4) h.substring(i, i + 4)].join(' ');
  }

  static Uint8List? parseCode(String text) {
    final h = text.replaceAll(RegExp(r'[\s-]'), '').toLowerCase();
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(h)) return null;
    return Uint8List.fromList([for (var i = 0; i < 32; i += 2) int.parse(h.substring(i, i + 2), radix: 16)]);
  }
}

/// One part of a move, written to a picked document (FileMover.kt).
class _UriSink implements MovePartSink {
  final String uri;
  final int handle;
  _UriSink(this.uri, this.handle);

  @override
  Future<void> write(Uint8List bytes) => VaultMover._ch.invokeMethod('writeOut', {'handle': handle, 'data': bytes});

  @override
  Future<void> close() => VaultMover._ch.invokeMethod('closeOut', {'handle': handle});

  @override
  Future<void> discard() => VaultMover._ch.invokeMethod('discardOut', {'handle': handle, 'uri': uri});
}
