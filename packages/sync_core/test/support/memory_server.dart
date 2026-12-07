// A sync server in memory, for tests that need to play the server's part
// (including a hostile one) without starting python. It speaks through the
// same SyncApi methods the engine uses; it does no authentication.
import 'dart:convert';
import 'dart:typed_data';

import 'package:sync_core/src/crypto.dart' show sha256;
import 'package:sync_core/sync_core.dart';

class MemoryServer {
  final Map<String, Uint8List> pieces = {};

  /// Bytes set aside when a piece was replaced, by id, then SHA-256.
  final Map<String, Map<String, Uint8List>> asides = {};

  /// When the server took each record (by seq), as a real server reports.
  final Map<int, DateTime> times = {};

  /// Pieces that a full login may replace (the real server: ones an
  /// upload-only login stored). Null: any.
  Set<String>? replaceable;

  /// Whether piece digests are reported (servers before Stage 4a don't).
  bool reportsDigests = true;
  final List<({int seq, String device, int counter, Uint8List record})> log = [];
  int _seq = 0;

  /// Stage 4d: each device's state (`active` when not listed), as the real
  /// server keeps it: a `restricted` one that reports its queue empty is
  /// revoked; a `revoked` one is answered 410.
  final Map<String, String> deviceStates = {};

  /// Stage 4d part 2: an erase order waiting for each device (handed out by
  /// [MemoryApi.checkin] once the device is revoked), and the receipts sent.
  final Map<String, Uint8List> orders = {};
  final Map<String, Uint8List> receipts = {};

  void _refuseRevoked(String? device) {
    if (deviceStates[device] == 'revoked') throw ApiException(410, '{"detail":"device revoked"}');
  }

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
    times[_seq] = DateTime.now().toUtc();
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

  /// How many existence checks were asked (one per [check] call).
  int checks = 0;

  @override
  Future<({List<String> missing, Map<String, String>? digests})> check(List<String> ids) async {
    checks++;
    final m = await missing(ids);
    final gone = m.toSet();
    return (missing: m, digests: await stored([for (final id in ids) if (!gone.contains(id)) id]));
  }

  @override
  Future<({String sha256, bool created})> putPiece(String id, Uint8List data) async {
    server._refuseRevoked(device);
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
  Future<Map<String, String>?> stored(List<String> ids) async {
    if (!server.reportsDigests) return null;
    return {
      for (final id in ids)
        if (server.pieces.containsKey(id)) id: hex(await sha256(server.pieces[id]!)),
    };
  }

  @override
  Future<String> replacePiece(String id, Uint8List data, {required String replacing}) async {
    final had = server.pieces[id];
    if (had == null || hex(await sha256(had)) != replacing) throw ApiException(409, 'not what you think');
    if (server.replaceable != null && !server.replaceable!.contains(id)) throw ApiException(409, 'piece is final');
    (server.asides[id] ??= {})[replacing] = had;
    server.pieces[id] = Uint8List.fromList(data);
    server.replaceable?.remove(id);
    return hex(await sha256(data));
  }

  @override
  Future<List<String>> asides(String id) async => [...?server.asides[id]?.keys];

  @override
  Future<Uint8List> getPiece(String id, {int from = 0, String? aside}) async {
    if (aside != null) {
      final a = server.asides[id]?[aside];
      if (a == null) throw ApiException(404, 'no such piece');
      return Uint8List.sublistView(a, from);
    }
    final p = server.pieces[id];
    if (p == null) throw ApiException(404, 'no such piece');
    return Uint8List.sublistView(p, from);
  }

  @override
  Future<int> appendLog(int counter, Uint8List record) async {
    server._refuseRevoked(device);
    bytesSent += record.length;
    return server.append(device!, counter, record);
  }

  @override
  Future<List<({int seq, String device, int counter, Uint8List record})>> readLog({int after = 0}) async {
    logTimes.addAll(server.times);
    return [for (final r in server.log) if (r.seq > after) r];
  }

  @override
  Future<({List<({String id, int size, DateTime created})> pieces, String? next})> listPieces({
    String after = '',
    int limit = 1000,
  }) async {
    final ids = server.pieces.keys.where((id) => id.compareTo(after) > 0).toList()..sort();
    return (
      pieces: [for (final id in ids) (id: id, size: server.pieces[id]!.length, created: DateTime.utc(2000))],
      next: null,
    );
  }

  @override
  Future<int> deletePieces(List<String> ids, {recovery, int keyIndex = 0}) async {
    var n = 0;
    for (final id in ids) {
      if (server.pieces.remove(id) != null) n++;
      server.asides.remove(id);
    }
    return n;
  }

  @override
  Future<Uint8List?> checkin({required bool queueEmpty}) async {
    if (queueEmpty && server.deviceStates[device] == 'restricted') server.deviceStates[device!] = 'revoked';
    if (server.deviceStates[device] == 'revoked') {
      final o = server.orders[device];
      if (o != null) return o;
      server._refuseRevoked(device);
    }
    return null;
  }

  @override
  Future<void> sendReceipt(String orderId, Uint8List receipt) async {
    server.receipts[orderId] = Uint8List.fromList(receipt);
  }

  @override
  Future<List<ServerDevice>> devices() async {
    final ids = {device!, ...server.deviceStates.keys, for (final r in server.log) r.device};
    return [
      for (final id in ids)
        (
          id: id,
          created: DateTime.utc(2026),
          revoked: server.deviceStates[id] == 'revoked' ? DateTime.utc(2026) : null,
          state: server.deviceStates[id] ?? 'active',
          revokeBy: null,
          lastSent: null,
          order: null,
        ),
    ];
  }
}
