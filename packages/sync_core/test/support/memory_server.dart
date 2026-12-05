// A sync server in memory, for tests that need to play the server's part
// (including a hostile one) without starting python. It speaks through the
// same SyncApi methods the engine uses; it does no authentication.
import 'dart:convert';
import 'dart:typed_data';

import 'package:sync_core/src/crypto.dart' show sha256;
import 'package:sync_core/sync_core.dart';

class MemoryServer {
  final Map<String, Uint8List> pieces = {};
  final List<({int seq, String device, int counter, Uint8List record})> log = [];
  int _seq = 0;

  Map<String, dynamic> toJson() => {
        'pieces': {for (final e in pieces.entries) e.key: base64Encode(e.value)},
        'log': [
          for (final r in log) {'seq': r.seq, 'device': r.device, 'counter': r.counter, 'record': base64Encode(r.record)},
        ],
      };

  static MemoryServer fromJson(Map<String, dynamic> j) {
    final s = MemoryServer();
    for (final e in (j['pieces'] as Map).entries) {
      s.pieces[e.key as String] = base64Decode(e.value as String);
    }
    for (final r in (j['log'] as List).cast<Map<String, dynamic>>()) {
      s.log.add((
        seq: r['seq'] as int,
        device: r['device'] as String,
        counter: r['counter'] as int,
        record: base64Decode(r['record'] as String),
      ));
      if (r['seq'] as int > s._seq) s._seq = r['seq'] as int;
    }
    return s;
  }

  int append(String device, int counter, Uint8List record) {
    final last = log.where((r) => r.device == device).fold<int>(0, (a, r) => r.counter > a ? r.counter : a);
    if (counter != last + 1) throw ApiException(409, jsonEncode({'error': 'counter out of order', 'expected': last + 1}));
    log.add((seq: ++_seq, device: device, counter: counter, record: Uint8List.fromList(record)));
    return _seq;
  }
}

/// A [SyncApi] that talks to a [MemoryServer] as [device].
class MemoryApi extends SyncApi {
  final MemoryServer server;
  MemoryApi(this.server, String device) : super(Uri.parse('http://memory.invalid/')) {
    account = 'memory';
    this.device = device;
  }

  @override
  Future<List<String>> missing(List<String> ids) async => [for (final id in ids) if (!server.pieces.containsKey(id)) id];

  @override
  Future<({String sha256, bool created})> putPiece(String id, Uint8List data) async {
    final had = server.pieces[id];
    if (had != null) return (sha256: hex(await sha256(had)), created: false);
    server.pieces[id] = Uint8List.fromList(data);
    bytesSent += data.length;
    return (sha256: hex(await sha256(data)), created: true);
  }

  @override
  Future<({int offset, bool done})> uploadOffset(String id) async =>
      (offset: server.pieces[id]?.length ?? 0, done: server.pieces.containsKey(id));

  @override
  Future<({int offset, bool done})> uploadPart(String id, int offset, int total, Uint8List digest, Uint8List part) =>
      throw UnsupportedError('parts are not used against the memory server');

  @override
  Future<Uint8List> getPiece(String id, {int from = 0}) async {
    final p = server.pieces[id];
    if (p == null) throw ApiException(404, 'no such piece');
    return Uint8List.sublistView(p, from);
  }

  @override
  Future<int> appendLog(int counter, Uint8List record) async {
    bytesSent += record.length;
    return server.append(device!, counter, record);
  }

  @override
  Future<List<({int seq, String device, int counter, Uint8List record})>> readLog({int after = 0}) async =>
      [for (final r in server.log) if (r.seq > after) r];
}
