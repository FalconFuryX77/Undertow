import 'texts.g.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpClient, SecurityContext;
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'crypto.dart';
import 'net.dart';

/// HTTP failure with the server's status code.
class ApiException implements Exception {
  final int status;
  final String body;
  ApiException(this.status, this.body);
  @override
  String toString() => 'ApiException($status): $body';
}

/// The client was closed ([SyncApi.close]) while something waited for the
/// server, or before it was asked. Not a dropped connection: nothing tries
/// again.
class ApiClosedException implements Exception {
  const ApiClosedException();
}

/// Signed-message format shared with the server (server/app/security.py).
Future<Uint8List> _signedMessage(String op, String account, String nonce, List<int> body) async {
  final digest = hex(await sha256(body));
  return Uint8List.fromList(utf8.encode('sv-sync-v1|$op|$account|$nonce|$digest'));
}

/// Thin client for the sync server API (docs/SYNC_DESIGN.md §7).
///
/// It does no retrying itself: callers decide what a dropped connection
/// means (usually "wait for the next pocket of signal").
/// A device of the account, as [SyncApi.devices] lists it.
typedef ServerDevice = ({
  String id,
  DateTime created,
  DateTime? revoked,
  String? state,
  DateTime? revokeBy,
  DateTime? lastSent,
  ServerOrder? order,
});

/// The latest erase order for a device, as the server lists it (Stage 4d).
/// Only the [receipt] says anything the server can't make up, and only once
/// checked against the old phone's key from the backup log.
class ServerOrder {
  final String id;
  final String mode;
  final DateTime? ordered, validUntil, delivered, cancelled, receiptDay;
  final Uint8List? receipt;
  const ServerOrder(this.id, this.mode, {this.ordered, this.validUntil, this.delivered, this.cancelled, this.receipt, this.receiptDay});

  static ServerOrder? fromJson(Object? j) {
    if (j is! Map) return null;
    DateTime? day(Object? v) => v == null ? null : DateTime.parse(v as String);
    final r = j['receipt'] as String?;
    return ServerOrder(
      j['id'] as String,
      j['mode'] as String,
      ordered: day(j['ordered']),
      validUntil: day(j['valid_until']),
      delivered: day(j['delivered']),
      cancelled: day(j['cancelled']),
      receipt: r == null ? null : base64Decode(r),
      receiptDay: day(j['receipt_day']),
    );
  }
}

class SyncApi {
  final Uri base;
  final http.Client _http;
  final Duration timeout;

  String? _token;
  DateTime _tokenExpiry = DateTime.fromMillisecondsSinceEpoch(0);

  /// Bytes put on the wire for request bodies (for measurements).
  int bytesSent = 0;
  int requests = 0;

  /// The server writes UTC times without a zone; read them as UTC.
  static DateTime parseServerTime(String s) =>
      DateTime.parse(RegExp(r'(Z|[+-]\d\d:?\d\d)$').hasMatch(s) ? s : '${s}Z');

  SyncApi(this.base, {http.Client? client, this.timeout = const Duration(seconds: 30)})
      : _http = client ?? http.Client();

  /// A client for [address], holding the server to its pins if it has any
  /// (see [ServerAddress], [pinnedHttpClient]), through an HTTP proxy
  /// (Orbot) if [proxyHost] is given.
  factory SyncApi.forAddress(
    ServerAddress address, {
    String? proxyHost,
    int? proxyPort,
    Duration timeout = const Duration(seconds: 30),
    SecurityContext? context,
  }) {
    final HttpClient client;
    if (address.pinned) {
      client = pinnedHttpClient(pins: address.pins, proxyHost: proxyHost, proxyPort: proxyPort, context: context);
    } else {
      client = HttpClient(context: context);
      if (proxyHost != null) client.findProxy = (_) => 'PROXY $proxyHost:$proxyPort';
    }
    return SyncApi(address.uri, client: IOClient(client), timeout: timeout);
  }

  Uri _u(String path, [Map<String, String>? q]) => base.resolve(path).replace(queryParameters: q);

  /// The client name sent with every request, the same from the app and
  /// from the phone's background uploader (Outbox.kt). The defaults would
  /// name the Dart runtime here and the phone's model there, which tells a
  /// server which phone this is and whether its vault is open.
  static const userAgent = 'okhttp/4.12.0';

  Future<http.Response> _send(http.BaseRequest req) => _untilClosed(() async {
        req.headers['User-Agent'] = userAgent;
        requests++;
        if (req is http.Request) bytesSent += req.bodyBytes.length;
        final streamed = await _http.send(req).timeout(timeout);
        return http.Response.fromStream(streamed).timeout(timeout);
      });

  bool _closed = false;

  /// What waits for the server now, or for the next try: how to end it.
  final Set<void Function()> _waiting = {};

  /// Runs [op], but waits for it no longer than until [close].
  Future<T> _untilClosed<T>(Future<T> Function() op) {
    if (_closed) return Future.error(const ApiClosedException());
    final done = Completer<T>();
    void cut() {
      if (!done.isCompleted) done.completeError(const ApiClosedException());
    }

    _waiting.add(cut);
    op().then((v) {
      if (!done.isCompleted) done.complete(v);
    }, onError: (Object e, StackTrace st) {
      if (!done.isCompleted) done.completeError(e, st);
    }).whenComplete(() => _waiting.remove(cut));
    return done.future;
  }

  /// Waits [time] before the next try; [close] ends that wait too.
  Future<void> pause(Duration time) {
    late final Timer timer;
    final over = Completer<void>();
    timer = Timer(time, over.complete);
    return _untilClosed(() => over.future).whenComplete(timer.cancel);
  }

  Future<Map<String, dynamic>> _json(String method, String path, {Object? body, Map<String, String>? headers, List<int>? raw, int expect = 200}) async {
    final req = http.Request(method, _u(path));
    req.headers.addAll(headers ?? {});
    if (raw != null) {
      req.bodyBytes = raw;
      req.headers.putIfAbsent('Content-Type', () => 'application/json');
    } else if (body != null) {
      req.bodyBytes = utf8.encode(jsonEncode(body));
      req.headers['Content-Type'] = 'application/json';
    }
    final r = await _send(req);
    if (r.statusCode != expect && !(expect == 200 && r.statusCode == 201)) throw ApiException(r.statusCode, r.body);
    return r.body.isEmpty ? {} : jsonDecode(r.body) as Map<String, dynamic>;
  }

  // ── account bootstrap & recovery-key operations ──

  Future<String> createAccount({required List<Uint8List> recoveryKeys, required List<Uint8List> escrow, String? invite}) async {
    final r = await _json('POST', '/v1/accounts', body: {
      Tx.recoveryKeys: recoveryKeys.map(base64Encode).toList(),
      'escrow': escrow.map(base64Encode).toList(),
      if (invite != null) 'invite_code': invite,
    }, expect: 201);
    return r['account_id'] as String;
  }

  Future<String> challenge(String account) async =>
      (await _json('POST', '/v1/challenges', body: {'account_id': account}))['nonce'] as String;

  Future<Map<String, String>> recoveryHeader(String account, SimpleKeyPair key, String op, List<int> body, {int keyIndex = 0}) async {
    final nonce = await challenge(account);
    final sig = await Ed25519().sign(await _signedMessage(op, account, nonce, body), keyPair: key);
    return {Tx.xRecoveryAuth: '$keyIndex.$nonce.${base64Encode(sig.bytes)}'};
  }

  Future<String> addDevice(String account, SimpleKeyPair recovery, Uint8List devicePublicKey, {int keyIndex = 0}) async {
    final raw = utf8.encode(jsonEncode({'public_key': base64Encode(devicePublicKey)}));
    final hdr = await recoveryHeader(account, recovery, 'add-device', raw, keyIndex: keyIndex);
    final r = await _json('POST', '/v1/accounts/$account/devices', raw: raw, headers: hdr, expect: 201);
    return r['device_id'] as String;
  }

  /// Accounts on this server that list [recovery]'s public key. Signed with
  /// the key over a single-use challenge from the server, so only its holder
  /// can ask, and a lookup seen once can't be sent again. A server older
  /// than Stage 4b has no such challenge: then over the current time, as
  /// before (that server takes a repeat within five minutes).
  Future<List<String>> lookupAccounts(SimpleKeyPair recovery) async {
    final pub = base64Encode((await recovery.extractPublicKey()).bytes);
    String? nonce;
    try {
      nonce = (await _json('POST', Tx.vRecoveryChallenge, body: const {}))['nonce'] as String;
    } on ApiException catch (e) {
      if (e.status != 404 && e.status != 405) rethrow;
    }
    if (nonce != null) {
      final sig = await Ed25519().sign(await _signedMessage('lookup:$pub', '-', nonce, const []), keyPair: recovery);
      final r = await _json('POST', Tx.vRecoveryLookup,
          body: {'public_key': pub, 'nonce': nonce, 'signature': base64Encode(sig.bytes)});
      return (r['accounts'] as List).cast<String>();
    }
    final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final sig = await Ed25519().sign(await _signedMessage('lookup:$pub', '-', '$ts', const []), keyPair: recovery);
    final r = await _json('POST', Tx.vRecoveryLookup,
        body: {'public_key': pub, 'ts': ts, 'signature': base64Encode(sig.bytes)});
    return (r['accounts'] as List).cast<String>();
  }

  Future<void> revokeDevice(String account, SimpleKeyPair recovery, String deviceId, {int keyIndex = 0}) async {
    final hdr = await recoveryHeader(account, recovery, 'revoke-device:$deviceId', const [], keyIndex: keyIndex);
    await _json('DELETE', '/v1/accounts/$account/devices/$deviceId', headers: hdr, expect: 204);
  }

  /// Stage 4d, "revoke after it has sent what it holds" (recovery key
  /// only): from now on [deviceId] gets no full login; its upload-only
  /// logins keep working until the last of them expires ([revokeBy]), or
  /// until its queue reports empty. Then it is revoked. A device that had
  /// no upload login is revoked at once ([state] `revoked`). A server
  /// without it answers 404 (see [ApiException.status]).
  Future<({String state, DateTime? revokeBy})> restrictDevice(String account, SimpleKeyPair recovery, String deviceId,
      {int keyIndex = 0}) async {
    final hdr = await recoveryHeader(account, recovery, 'restrict-device:$deviceId', const [], keyIndex: keyIndex);
    final r = await _json('POST', '/v1/accounts/$account/devices/$deviceId/restrict', headers: hdr);
    final by = r['revoke_by'] as String?;
    return (state: r['state'] as String, revokeBy: by == null ? null : DateTime.parse(by));
  }

  /// Deletes the account and everything in it (recovery key only).
  Future<void> deleteAccount(String account, SimpleKeyPair recovery, {int keyIndex = 0}) async {
    final hdr = await recoveryHeader(account, recovery, 'delete-account', const [], keyIndex: keyIndex);
    await _json('DELETE', '/v1/accounts/$account', headers: hdr, expect: 204);
  }

  Future<List<Uint8List>> escrowWithRecovery(String account, SimpleKeyPair recovery, {int keyIndex = 0}) async {
    final hdr = await recoveryHeader(account, recovery, 'get-escrow', const [], keyIndex: keyIndex);
    final r = await _json('GET', '/v1/accounts/$account/escrow', headers: hdr);
    return (r['slots'] as List).map((s) => base64Decode(s as String)).toList();
  }

  // ── device session ──

  String? account;
  String? device;
  SimpleKeyPair? _deviceKey;

  /// Sends with an upload-only token, as the phone does while its vault is
  /// locked: only pieces and log records can go.
  void useUploadToken(String account, String token) {
    this.account = account;
    device = null;
    _deviceKey = null;
    _token = token;
    _tokenExpiry = DateTime.now().add(const Duration(days: 365));
  }

  /// Whether requests go with this device's own (full) login, as opposed
  /// to an upload-only token ([useUploadToken]) or none.
  bool get hasDeviceLogin => _deviceKey != null && device != null;

  void useDevice(String account, String device, SimpleKeyPair key) {
    this.account = account;
    this.device = device;
    _deviceKey = key;
    _token = null;
  }

  Future<Map<String, String>> _auth() async {
    if (_token == null || DateTime.now().isAfter(_tokenExpiry)) {
      final nonce = await challenge(account!);
      final sig = await Ed25519().sign(await _signedMessage('login:$device', account!, nonce, const []), keyPair: _deviceKey!);
      final r = await _json('POST', '/v1/auth/token', body: {
        'account_id': account,
        'device_id': device,
        'nonce': nonce,
        'signature': base64Encode(sig.bytes),
      });
      _token = r['token'] as String;
      // Refresh a minute early.
      _tokenExpiry = DateTime.now().add(Duration(seconds: (r['expires_in'] as int) - 60));
    }
    return {'Authorization': 'Bearer $_token'};
  }

  /// A long-lived token that can only upload pieces and log records, for a
  /// phone to keep while its vault is locked. Needs this device's login.
  Future<({String token, DateTime expires})> uploadToken() async {
    final r = await _json('POST', '/v1/auth/upload-token', headers: await _auth());
    return (
      token: r['token'] as String,
      expires: DateTime.now().add(Duration(seconds: (r['expires_in'] as int) - 60)),
    );
  }

  /// Every upload-only token of this device stops working.
  Future<void> revokeUploadTokens() async {
    await _json('DELETE', '/v1/auth/upload-token', headers: await _auth(), expect: 204);
  }

  /// The account's devices (device token).
  ///
  /// [state] (Stage 4d): `active`, `restricted` (being revoked once it has
  /// sent what it holds, by [revokeBy] at the latest) or `revoked`; null
  /// from a server older than Stage 4d, which knows no restricted state.
  /// [lastSent]: the day it last added something to the backup's log.
  Future<List<ServerDevice>> devices() async {
    final req = http.Request('GET', _u('/v1/accounts/$account/devices'))..headers.addAll(await _auth());
    final r = await _send(req);
    if (r.statusCode != 200) throw ApiException(r.statusCode, r.body);
    DateTime? day(Object? v) => v == null ? null : DateTime.parse(v as String);
    return [
      for (final d in (jsonDecode(r.body) as List).cast<Map<String, dynamic>>())
        (
          id: d['device_id'] as String,
          created: DateTime.parse(d['created_at'] as String),
          revoked: day(d['revoked_at']),
          state: d['state'] as String?,
          revokeBy: day(d['revoke_by']),
          lastSent: day(d['last_sent']),
          order: ServerOrder.fromJson(d['order']),
        ),
    ];
  }

  /// What the locked phone's queue reports (Stage 4d), with whichever login
  /// this holds: [queueEmpty], it has nothing left to send. A server
  /// answers 410 if this device is revoked (also when this report is what
  /// revoked it), 404 if it is older than Stage 4d.
  ///
  /// Stage 4d part 2: the answer carries an erase order for this device
  /// once it is revoked with one ([EraseOrder] bytes; null if there is
  /// none). The phone checks the order itself before doing anything. The
  /// request is always the same size ("empty" or "waits"), and so is the
  /// answer.
  Future<Uint8List?> checkin({required bool queueEmpty}) async {
    final r = await _json('POST', '/v1/checkin', raw: utf8.encode(jsonEncode({'queue': queueEmpty ? 'empty' : 'waits'})),
        headers: await _auth());
    final o = r['order'] as String?;
    return o == null || o.isEmpty ? null : base64Decode(o);
  }

  /// Stage 4d: a login that can only check in and send a receipt, kept by
  /// the locked phone to listen for an erase order for [days] (at most what
  /// the server allows). Needs this device's full login.
  Future<({String token, DateTime expires})> orderToken({int days = 90}) async {
    final r = await _json('POST', '/v1/auth/order-token', body: {'days': days}, headers: await _auth());
    return (
      token: r['token'] as String,
      expires: DateTime.now().add(Duration(seconds: (r['expires_in'] as int) - 60)),
    );
  }

  /// Every order-only login of this device stops working.
  Future<void> revokeOrderTokens() async {
    await _json('DELETE', '/v1/auth/order-token', headers: await _auth(), expect: 204);
  }

  /// Stage 4d: revokes [deviceId] as [order] says (now, or once it has
  /// sent what it holds) and, if it says so, erases it once revoked. The
  /// request is signed with the [recovery] key, and so is the order.
  /// Returns the server's row for the device.
  Future<Map<String, dynamic>> sendOrder(String account, SimpleKeyPair recovery, String deviceId, Uint8List order,
      {int keyIndex = 0}) async {
    final raw = utf8.encode(jsonEncode({'order': base64Encode(order)}));
    final hdr = await recoveryHeader(account, recovery, 'order-device:$deviceId', raw, keyIndex: keyIndex);
    return _json('POST', '/v1/accounts/$account/devices/$deviceId/order', raw: raw, headers: hdr);
  }

  /// Cancels the erase order waiting for [deviceId], if not yet handed out.
  Future<Map<String, dynamic>> cancelOrder(String account, SimpleKeyPair recovery, String deviceId, {int keyIndex = 0}) async {
    final hdr = await recoveryHeader(account, recovery, 'cancel-order:$deviceId', const [], keyIndex: keyIndex);
    return _json('DELETE', '/v1/accounts/$account/devices/$deviceId/order', headers: hdr);
  }

  /// The erased phone's receipt for [orderId] (with whichever login this holds).
  Future<void> sendReceipt(String orderId, Uint8List receipt) async {
    await _json('POST', '/v1/orders/$orderId/receipt', body: {'receipt': base64Encode(receipt)}, headers: await _auth(), expect: 204);
  }

  /// One page of the account's pieces, in id order (device token). The
  /// server's clock dates them.
  Future<({List<({String id, int size, DateTime created})> pieces, String? next})> listPieces({
    String after = '',
    int limit = 1000,
  }) async {
    final req = http.Request('GET', _u('/v1/pieces', {'after': after, 'limit': '$limit'}))..headers.addAll(await _auth());
    final r = await _send(req);
    if (r.statusCode != 200) throw ApiException(r.statusCode, r.body);
    final j = jsonDecode(r.body) as Map<String, dynamic>;
    return (
      pieces: [
        for (final p in (j['pieces'] as List).cast<Map<String, dynamic>>())
          (id: p['id'] as String, size: p['size'] as int, created: parseServerTime(p['created_at'] as String)),
      ],
      next: j['next'] as String?,
    );
  }

  /// Deletes pieces. On an append-only account the server also wants the
  /// recovery key's signature ([recovery]); sent anyway, it's ignored.
  Future<int> deletePieces(List<String> ids, {SimpleKeyPair? recovery, int keyIndex = 0}) async {
    final raw = utf8.encode(jsonEncode({'ids': ids}));
    final headers = await _auth();
    if (recovery != null) {
      headers.addAll(await recoveryHeader(account!, recovery, 'delete-pieces', raw, keyIndex: keyIndex));
    }
    final r = await _json('POST', '/v1/pieces/delete', raw: raw, headers: headers);
    return r['deleted'] as int;
  }

  /// Whether a log record this client appends is on the server once
  /// [appendLog] returns. False for an API that only queues it for later
  /// (the app's locked upload), whose records are not confirmed yet.
  bool get confirmsAppends => true;

  /// Whether what this API reports as stored can be checked ([stored],
  /// [getPiece]). False for one that only queues for later.
  bool get canCheckPieces => true;

  /// The SHA-256 (hex) of what the server holds under each of [ids] that it
  /// has, or null if this server doesn't say (one older than Stage 4a).
  Future<Map<String, String>?> stored(List<String> ids) async => (await check(ids)).digests;

  /// In one request per 500 ids: which of [ids] the server lacks, and the
  /// SHA-256 (hex) of what it holds under the others (null if it doesn't
  /// say: a server older than Stage 4a, or an upload-only login). One
  /// question instead of two, so there are fewer requests to time.
  Future<({List<String> missing, Map<String, String>? digests})> check(List<String> ids) async {
    final missing = <String>[];
    Map<String, String>? digests = {};
    for (var i = 0; i < ids.length; i += 500) {
      final batch = ids.sublist(i, ids.length < i + 500 ? ids.length : i + 500);
      final r = await _json('POST', '/v1/pieces/missing', body: {'ids': batch}, headers: await _auth());
      missing.addAll((r['missing'] as List).cast<String>());
      final d = r['digests'];
      if (d is! Map) {
        digests = null;
      } else {
        d.forEach((k, v) => digests?[k as String] = v as String);
      }
    }
    return (missing: missing, digests: digests);
  }

  /// Replaces what the server holds under [id] (whose SHA-256 is
  /// [replacing]) with [data]. The server allows it only for a piece an
  /// upload-only login put there, keeps the old bytes set aside rather than
  /// deleting them, and answers 409 otherwise. Returns the stored SHA-256.
  Future<String> replacePiece(String id, Uint8List data, {required String replacing}) async {
    final req = http.Request('PUT', _u('/v1/pieces/$id'))
      ..headers.addAll(await _auth())
      ..headers['Content-Digest'] = 'sha-256=:${base64Encode(await sha256(data))}:'
      ..headers['Replace-Digest'] = 'sha-256=:${base64Encode(unhex(replacing))}:'
      ..headers['Content-Type'] = 'application/octet-stream'
      ..bodyBytes = data;
    final r = await _send(req);
    if (r.statusCode != 200 && r.statusCode != 201) throw ApiException(r.statusCode, r.body);
    return (jsonDecode(r.body) as Map<String, dynamic>)['sha256'] as String;
  }

  /// SHA-256s of bytes the server set aside under [id] when a piece was
  /// replaced (see [replacePiece]); empty if none, or the server doesn't
  /// keep any.
  Future<List<String>> asides(String id) async {
    final req = http.Request('GET', _u('/v1/pieces/$id/asides'))..headers.addAll(await _auth());
    final r = await _send(req);
    if (r.statusCode == 404) return const [];
    if (r.statusCode != 200) throw ApiException(r.statusCode, r.body);
    return ((jsonDecode(r.body) as Map<String, dynamic>)['asides'] as List).cast<String>();
  }

  Future<List<String>> missing(List<String> ids) async => (await check(ids)).missing;

  /// Uploads one piece. Returns the SHA-256 the server stored (hex) and
  /// whether this upload created it.
  Future<({String sha256, bool created})> putPiece(String id, Uint8List data) async {
    final req = http.Request('PUT', _u('/v1/pieces/$id'))
      ..headers.addAll(await _auth())
      ..headers['Content-Digest'] = 'sha-256=:${base64Encode(await sha256(data))}:'
      ..headers['Content-Type'] = 'application/octet-stream'
      ..bodyBytes = data;
    final r = await _send(req);
    if (r.statusCode != 200 && r.statusCode != 201) throw ApiException(r.statusCode, r.body);
    final j = jsonDecode(r.body) as Map<String, dynamic>;
    // An upload-only login isn't told what is stored (Stage 4b): no digest.
    return (sha256: (j['sha256'] as String?) ?? '', created: j['created'] as bool);
  }

  /// Bytes of [id] the server already holds from an interrupted upload.
  Future<({int offset, bool done})> uploadOffset(String id) async {
    final r = await _json('GET', '/v1/uploads/$id', headers: await _auth());
    return (offset: r['offset'] as int, done: r['done'] as bool);
  }

  /// Appends [part] at [offset] of a piece of [total] bytes whose whole
  /// SHA-256 is [digest]. Throws [ApiException] 409 (with the server's offset
  /// in the body) if the offset is wrong, 422 if the assembled piece is bad.
  Future<({int offset, bool done})> uploadPart(String id, int offset, int total, Uint8List digest, Uint8List part) async {
    final req = http.Request('PATCH', _u('/v1/uploads/$id'))
      ..headers.addAll(await _auth())
      ..headers['Upload-Offset'] = '$offset'
      ..headers['Upload-Length'] = '$total'
      ..headers['Piece-Digest'] = 'sha-256=:${base64Encode(digest)}:'
      ..headers['Content-Type'] = 'application/octet-stream'
      ..bodyBytes = part;
    final r = await _send(req);
    if (r.statusCode != 200 && r.statusCode != 201) throw ApiException(r.statusCode, r.body);
    final j = jsonDecode(r.body) as Map<String, dynamic>;
    return (offset: j['offset'] as int, done: j['done'] as bool);
  }

  /// [aside]: the bytes set aside under [id] with that SHA-256 (see [asides]).
  Future<Uint8List> getPiece(String id, {int from = 0, String? aside}) async {
    final req = http.Request('GET', _u('/v1/pieces/$id', aside == null ? null : {'aside': aside}))
      ..headers.addAll(await _auth());
    if (from > 0) req.headers['Range'] = 'bytes=$from-';
    final r = await _send(req);
    if (r.statusCode != 200 && r.statusCode != 206) throw ApiException(r.statusCode, r.body);
    return r.bodyBytes;
  }

  /// Appends a sealed record. Throws [ApiException] 409 if [counter] isn't
  /// this device's next one.
  Future<int> appendLog(int counter, Uint8List record) async {
    final r = await _json('POST', '/v1/log',
        body: {'counter': counter, 'record': base64Encode(record)}, headers: await _auth(), expect: 201);
    return r['seq'] as int;
  }

  /// When the server says it took each log record (by `seq`), from the
  /// last [readLog]. The server's clock, not a phone's: pruning goes by it.
  final Map<int, DateTime> logTimes = {};

  Future<List<({int seq, String device, int counter, Uint8List record})>> readLog({int after = 0}) async {
    final out = <({int seq, String device, int counter, Uint8List record})>[];
    var cursor = after;
    while (true) {
      final req = http.Request('GET', _u('/v1/log', {'after': '$cursor', 'limit': '500'}))..headers.addAll(await _auth());
      final r = await _send(req);
      if (r.statusCode != 200) throw ApiException(r.statusCode, r.body);
      final recs = (jsonDecode(r.body) as Map<String, dynamic>)['records'] as List;
      for (final x in recs.cast<Map<String, dynamic>>()) {
        final at = x['created_at'];
        if (at is String) logTimes[x['seq'] as int] = parseServerTime(at);
        out.add((
          seq: x['seq'] as int,
          device: x['device_id'] as String,
          counter: x['counter'] as int,
          record: base64Decode(x['record'] as String),
        ));
      }
      if (recs.length < 500) return out;
      cursor = out.last.seq;
    }
  }

  /// Ends everything this client does, at once: an open request is dropped,
  /// whatever the server or the line does, and so is the wait for a next
  /// try. All of it, and anything asked from now on, throws
  /// [ApiClosedException].
  void close() {
    _closed = true;
    for (final cut in _waiting.toList()) {
      cut();
    }
    _waiting.clear();
    _http.close();
  }
}
