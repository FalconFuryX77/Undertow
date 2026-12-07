import 'texts.g.dart';
import 'dart:convert';
import 'dart:typed_data';

import 'dart:math';

import 'crypto.dart';
import 'keys.dart';
import 'piece.dart' show padme;

/// One operation in the change log. See docs/SYNC_DESIGN.md §6.
class LogOp {
  final String type; // put | del
  final String file;
  final String version;
  final String? manifestId;
  final String? parent;

  const LogOp.put({required this.file, required this.version, required String this.manifestId, this.parent})
      : type = 'put';
  const LogOp.del({required this.file, required this.version})
      : type = 'del',
        manifestId = null,
        parent = null;
  /// Stage 4d: this device's erase-receipt public key (hex Ed25519), which
  /// the phone that may one day order it erased checks a receipt with.
  /// Engines before Stage 4d skip it: it is neither a put nor a deletion,
  /// and its file name can't be a real file's.
  const LogOp.receiptKey(String publicKeyHex)
      : type = 'rk',
        file = receiptKeyFile,
        version = publicKeyHex,
        manifestId = null,
        parent = null;
  static const String receiptKeyFile = '~receipt-key';

  /// Sealed mode: a reader-key announcement (hex [ReaderAnnouncement]
  /// bytes), published by the reader program. Engines that predate it skip
  /// it, as they skip [receiptKey]: it is neither a put nor a deletion.
  LogOp.readerKey(String announcementHex)
      : type = 'rd',
        file = readerKeyFile,
        version = announcementHex,
        manifestId = null,
        parent = null;
  static final String readerKeyFile = Tx.readerKey;

  const LogOp._(this.type, this.file, this.version, this.manifestId, this.parent);

  Map<String, dynamic> toJson() => {
        't': type,
        'f': file,
        'v': version,
        if (manifestId != null) 'm': manifestId,
        if (parent != null) 'p': parent,
      };

  static LogOp fromJson(Map<String, dynamic> j) =>
      LogOp._(j['t'] as String, j['f'] as String, j['v'] as String, j['m'] as String?, j['p'] as String?);
}

class LogBody {
  final String device;
  final int counter;

  /// SHA-256 (hex) of this device's previous *sealed* record, or empty for
  /// the first one. Links each device's records into a chain.
  final String prevHash;
  final DateTime time;
  final List<LogOp> ops;

  /// Where the server listed this record, and when the server says it
  /// took it. Not part of the sealed record: set by [verifyLog] from what
  /// the server sent alongside. Used for paging and for pruning, never for
  /// deciding which change replaces which.
  int seq = 0;
  DateTime? serverTime;

  LogBody({required this.device, required this.counter, required this.prevHash, required this.time, required this.ops});

  /// Padded: 0x01 ‖ u32 length ‖ JSON ‖ zeros, to a Padmé size of at least
  /// [minPadded] bytes, so a record's size says little about what it holds
  /// (one new file, an edit, a batch of deletions). Records written before
  /// padding are bare JSON, and still read.
  static const int minPadded = 1024;

  Uint8List encode() {
    final json = utf8.encode(jsonEncode({
      'd': device,
      'c': counter,
      'h': prevHash,
      'ts': time.toUtc().toIso8601String(),
      'ops': ops.map((o) => o.toJson()).toList(),
    }));
    final out = Uint8List(max(minPadded, padme(5 + json.length)));
    out[0] = 1;
    ByteData.sublistView(out).setUint32(1, json.length);
    out.setRange(5, 5 + json.length, json);
    return out;
  }

  static LogBody decode(Uint8List b) {
    var json = b;
    if (b.isNotEmpty && b[0] == 1) {
      if (b.length < 5) throw IntegrityException('log record too short');
      final len = ByteData.sublistView(b).getUint32(1);
      if (5 + len > b.length) throw IntegrityException('log record length out of range');
      json = Uint8List.sublistView(b, 5, 5 + len);
    }
    final j = jsonDecode(utf8.decode(json)) as Map<String, dynamic>;
    return LogBody(
      device: j['d'] as String,
      counter: j['c'] as int,
      prevHash: j['h'] as String,
      time: DateTime.parse(j['ts'] as String),
      ops: (j['ops'] as List).map((o) => LogOp.fromJson(Map<String, dynamic>.from(o as Map))).toList(),
    );
  }
}

List<int> _aad(String device, int counter) => utf8.encode('log:$device:$counter');

/// A device's position in its own chain. Persist it; it's needed to append.
///
/// [digest] commits to the whole chain up to [counter] (every record's
/// hash, in order; see [chainDigest]), so a position remembered from an
/// earlier read pins every record before it too, not only the last one.
/// Positions saved before Stage 4a have none (empty) and pin only the last
/// record, as they did then.
class ChainState {
  int counter;
  String lastHash;
  String digest;
  ChainState({this.counter = 0, this.lastHash = '', this.digest = ''});

  Map<String, dynamic> toJson() => {'c': counter, 'h': lastHash, if (digest.isNotEmpty) 'd': digest};
  static ChainState fromJson(Map<String, dynamic> j) =>
      ChainState(counter: j['c'] as int, lastHash: j['h'] as String, digest: (j['d'] as String?) ?? '');
}

/// The running digest of a chain after one more record whose sealed bytes
/// hash to [recordHash]: SHA-256 of the previous digest and that hash.
Future<String> chainDigest(String previous, String recordHash) async =>
    hex(await sha256(utf8.encode('chain:$previous:$recordHash')));

/// The server showed a history that is shorter than, or different from,
/// one this client already confirmed: records it had accepted are gone or
/// were changed. Nothing is accepted from such a log.
class RollbackException extends IntegrityException {
  RollbackException(super.message);
}

class LogSealer {
  final SyncKeys keys;
  LogSealer(this.keys);

  /// Seals the next record of [device]'s chain and advances [state].
  Future<(int counter, Uint8List sealed)> next(String device, ChainState state, List<LogOp> ops) async {
    final body = LogBody(
      device: device,
      counter: state.counter + 1,
      prevHash: state.lastHash,
      time: DateTime.now(),
      ops: ops,
    );
    final sealed = await seal(keys.log, body.encode(), _aad(device, body.counter));
    state
      ..counter = body.counter
      ..lastHash = hex(await sha256(sealed));
    return (body.counter, sealed);
  }

  Future<LogBody> open(String device, int counter, Uint8List sealed) async {
    final body = LogBody.decode(await openSealed(keys.log, sealed, _aad(device, counter)));
    if (body.device != device || body.counter != counter) {
      throw IntegrityException('log record header mismatch');
    }
    return body;
  }

  /// [open], or null for a record that can't be read: one this account's
  /// keys never sealed (anyone holding an upload login, or the server, can
  /// put one in the log), or one that doesn't say what it claims to be.
  Future<LogBody?> tryOpen(String device, int counter, Uint8List sealed) async {
    try {
      return await open(device, counter, sealed);
    } on IntegrityException {
      return null;
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }
}

/// Verifies every device chain in a log read from the server: counters must
/// be 1, 2, 3… with no gaps, and each record must name the hash of the
/// previous one. A server that drops or reorders records is caught.
///
/// A record that can't be read is not fatal: it is left out, counted in
/// [unreadableOut], and holds its place in its chain. One junk record must
/// not make everything else unrestorable. The record after it is taken
/// without the hash check (whatever it was chained to is not there to
/// compare), so what an unreadable record replaced is lost, and the caller
/// should say so.
///
/// [knownHeads] are chain positions this client confirmed before (its
/// journal). Each must still be in the log, with the same record at that
/// position and, where the position carries a digest, the same records
/// before it; otherwise the server dropped (rolled back) or rewrote records
/// it had already accepted, and a [RollbackException] is thrown. That
/// includes swapping an earlier record for junk, which the rule above
/// would otherwise let through. [headsOut] receives every chain's latest
/// position, with its digest, to remember for next time.
///
/// [serverTimes] (by `seq`) are copied onto the bodies as
/// [LogBody.serverTime].
Future<List<LogBody>> verifyLog(
  LogSealer sealer,
  List<({int seq, String device, int counter, Uint8List record})> records, {
  Map<String, ChainState>? knownHeads,
  Map<String, ChainState>? headsOut,
  List<({String device, int counter})>? unreadableOut,
  Map<int, DateTime>? serverTimes,
}) async {
  final last = <String, (int, String, String)>{};
  final afterUnreadable = <String>{};
  final out = <LogBody>[];
  for (final r in records) {
    final (prevCounter, prevHash, prevDigest) = last[r.device] ?? (0, '', '');
    if (r.counter != prevCounter + 1) {
      throw IntegrityException('device ${r.device}: expected record ${prevCounter + 1}, got ${r.counter}');
    }
    final h = hex(await sha256(r.record));
    final digest = await chainDigest(prevDigest, h);
    final known = knownHeads?[r.device];
    if (known != null && known.counter == r.counter) {
      if (known.lastHash != h || (known.digest.isNotEmpty && known.digest != digest)) {
        throw RollbackException(
            'device ${r.device}: the records up to ${r.counter} differ from the ones this phone confirmed before');
      }
    }
    final body = await sealer.tryOpen(r.device, r.counter, r.record);
    last[r.device] = (r.counter, h, digest);
    if (body == null) {
      unreadableOut?.add((device: r.device, counter: r.counter));
      afterUnreadable.add(r.device);
      continue;
    }
    if (!afterUnreadable.remove(r.device) && body.prevHash != prevHash) {
      throw IntegrityException('device ${r.device}: chain broken at record ${body.counter}');
    }
    body
      ..seq = r.seq
      ..serverTime = serverTimes?[r.seq];
    out.add(body);
  }
  knownHeads?.forEach((device, known) {
    final seen = last[device]?.$1 ?? 0;
    if (seen < known.counter) {
      throw RollbackException(
          'device $device: the server no longer has records ${seen + 1}..${known.counter} it accepted before');
    }
  });
  if (headsOut != null) {
    last.forEach((device, v) => headsOut[device] = ChainState(counter: v.$1, lastHash: v.$2, digest: v.$3));
  }
  return out;
}

Future<Uint8List> openSealed(List<int> key, Uint8List sealed, List<int> aad) => open(key, sealed, aad);
