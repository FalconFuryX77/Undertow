import 'texts.g.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:http/http.dart' as http;

import 'api.dart';
import 'chunker.dart';
import 'crypto.dart';
import 'keys.dart';
import 'log.dart';
import 'piece.dart';
import 'sealed.dart';
import 'source.dart';

/// One version of one file. Sealed under K_manifest and stored as a piece.
class Manifest {
  final String file;
  final String version;
  final String? parent;
  final Map<String, dynamic> meta;
  final int size;
  final String mac;
  final List<(String, int)> pieces;

  /// For very large files: the piece list is stored in separate manifest
  /// pieces (id, number of pieces in it) instead of [pieces], so no single
  /// manifest goes over the server's piece size limit.
  final List<(String, int)> parts;

  /// Sealed mode: the file's details sealed to the reader (base64 of
  /// [sealMeta]); [meta] is then `{"sealed": 1}`. See docs/SEALED_DESIGN.md §4.3.
  final String? sm;

  bool get isSealed => sm != null;

  Manifest({
    required this.file,
    required this.version,
    this.parent,
    required this.meta,
    required this.size,
    required this.mac,
    required this.pieces,
    this.parts = const [],
    this.sm,
  });

  Uint8List encode() => Uint8List.fromList(utf8.encode(jsonEncode({
        'file': file,
        'version': version,
        'parent': parent,
        'meta': meta,
        'size': size,
        'mac': mac,
        'sm': ?sm,
        if (parts.isEmpty) 'pieces': [for (final (id, len) in pieces) [id, len]],
        if (parts.isNotEmpty) 'parts': [for (final (id, n) in parts) [id, n]],
      })));

  static List<(String, int)> _pairs(Object? list) =>
      [for (final p in (list as List?) ?? const []) ((p as List)[0] as String, p[1] as int)];

  static Manifest decode(Uint8List b) {
    final j = jsonDecode(utf8.decode(b)) as Map<String, dynamic>;
    return Manifest(
      file: j['file'] as String,
      version: j['version'] as String,
      parent: j['parent'] as String?,
      meta: Map<String, dynamic>.from(j['meta'] as Map),
      size: j['size'] as int,
      mac: j['mac'] as String,
      pieces: _pairs(j['pieces']),
      parts: _pairs(j['parts']),
      sm: j['sm'] as String?,
    );
  }

  Manifest withPieces(List<(String, int)> all) =>
      Manifest(file: file, version: version, parent: parent, meta: meta, size: size, mac: mac, pieces: all, sm: sm);
}

/// A live file in the backup, as the log says.
class RestoreEntry {
  final String fileId;
  final String version;
  final String manifestId;

  /// The device that wrote the version, and when it says it did.
  final String device;
  final DateTime time;
  const RestoreEntry(this.fileId, this.version, this.manifestId, this.device, this.time);
}

/// One version of a file, as the log tells it.
class BackupVersion {
  final String fileId;
  final String version;
  final String manifestId;

  /// The device that wrote it, and when it says it did.
  final String device;
  final DateTime time;

  /// When it stopped being the file's current version (a newer one was
  /// written, or it was deleted). Null while it's current.
  DateTime? retired;

  /// Retired by a delete rather than by a newer version.
  bool deleted = false;

  /// When the server took the record that retired it (its own clock, not
  /// a phone's), if it said. Pruning goes by this.
  DateTime? retiredOnServer;

  /// Not retired, but another version of the same file, edited at the same
  /// time on another phone, is newer: kept as a conflict copy.
  bool conflict = false;

  /// The version it says it replaces, and its place in its device's chain.
  String? parent;
  int counter = 0;

  /// When the server says it took the record that wrote it.
  DateTime? serverTime;

  BackupVersion(this.fileId, this.version, this.manifestId, this.device, this.time);
}

/// A piece the server holds junk under and will not replace: the file it
/// belongs to is not backed up, and the backup can't be trusted to hold it.
class UntrustedPieceException extends IntegrityException {
  final String pieceId;
  UntrustedPieceException(this.pieceId, String why) : super(Tx.pieceXOnTheServerIs(pieceId, why));
}

/// What [SyncEngine.prune] did.
class PruneReport {
  /// Versions retired before the cut-off: their pieces could go, unless a
  /// version still kept shares them.
  final int versionsDropped;
  final int piecesDeleted;
  final int bytesFreed;
  final int piecesKept;
  const PruneReport(this.versionsDropped, this.piecesDeleted, this.bytesFreed, this.piecesKept);

  @override
  String toString() => 'PruneReport(dropped $versionsDropped versions, deleted $piecesDeleted pieces / $bytesFreed B, kept $piecesKept)';
}

/// Why [SyncEngine.verifyForRelease] would not let the phone give up its
/// copy of a file.
enum ReleaseRefusal {
  /// Not asked with this device's full login: the locked queue, or an
  /// upload-only token. Neither can see what the server holds.
  notFullLogin,

  /// This phone's journal doesn't show the file's current content as
  /// committed (never sent, only queued, to be sent again, or changed
  /// since).
  notBackedUp,

  /// The backup's current version of the file is not the one this phone
  /// committed (another phone replaced or deleted it), or it has none.
  notCurrent,

  /// The file has two current versions in the backup (edited on two
  /// phones at once).
  conflict,

  /// The backup's manifest doesn't describe exactly the content on this
  /// phone (size, MAC or piece list).
  contentMismatch,

  /// The server lacks the manifest or a piece.
  missing,

  /// The server doesn't say what it holds (one older than Stage 4a).
  noDigests,

  /// The server holds something else than this phone seals under a name.
  /// What backup does about that was done (see [SyncEngine.junkPieces]).
  digestMismatch,

  /// The piece drawn at random and downloaded did not come back as what
  /// the server said it holds, or not at all.
  spotCheckFailed,
}

/// Why [SyncEngine.commitMetaOnly] would not record a new version.
enum MetaOnlyRefusal {
  /// The version this phone committed is no longer the only current one:
  /// another phone replaced or deleted it.
  moved,

  /// The server lacks pieces of the version: it did not keep what it held.
  piecesMissing,

  /// This phone never committed the file (or not this version yet): there
  /// is nothing to build on now; a later backup may.
  notCommitted,
}

class MetaOnlyRefused implements Exception {
  final MetaOnlyRefusal reason;
  final String message;
  const MetaOnlyRefused(this.reason, this.message);
  @override
  String toString() => 'MetaOnlyRefused($reason): $message';
}

/// What a released item must keep to fetch and check its original from
/// the backup on its own (no log needed).
class ReleaseProof {
  final String manifestId;
  final String version;
  final String mac;
  final int size;
  const ReleaseProof(this.manifestId, this.version, this.mac, this.size);
}

/// The answer of [SyncEngine.verifyForRelease]: a [proof], or why not.
class ReleaseCheck {
  final ReleaseProof? proof;
  final ReleaseRefusal? refusal;

  /// The piece concerned, for the refusals about one.
  final String? pieceId;
  const ReleaseCheck.ok(ReleaseProof this.proof)
      : refusal = null,
        pieceId = null;
  const ReleaseCheck.no(ReleaseRefusal this.refusal, [this.pieceId]) : proof = null;

  bool get ok => proof != null;

  /// The refusal means the server misbehaved, not just that the file isn't
  /// (or is no longer) backed up from this phone.
  bool get serverMisbehaved => refusal == ReleaseRefusal.digestMismatch || refusal == ReleaseRefusal.spotCheckFailed;

  @override
  String toString() => ok ? 'ReleaseCheck.ok(${proof!.version})' : 'ReleaseCheck.no($refusal${pieceId == null ? '' : ', $pieceId'})';
}

/// Where the engine keeps its progress. In the app this lives inside the
/// vault; the CLI uses a JSON file. It's an optimisation: the server is the
/// source of truth for which pieces exist.
abstract class JournalStore {
  Future<Map<String, dynamic>> load();
  Future<void> save(Map<String, dynamic> journal);
}

class FileJournalStore implements JournalStore {
  final File file;
  FileJournalStore(this.file);
  @override
  Future<Map<String, dynamic>> load() async =>
      await file.exists() ? jsonDecode(await file.readAsString()) as Map<String, dynamic> : {};
  @override
  Future<void> save(Map<String, dynamic> journal) async {
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(journal), flush: true);
    await tmp.rename(file.path);
  }
}

class MemoryJournalStore implements JournalStore {
  Map<String, dynamic> data = {};
  @override
  Future<Map<String, dynamic>> load() async => jsonDecode(jsonEncode(data)) as Map<String, dynamic>;
  @override
  Future<void> save(Map<String, dynamic> journal) async => data = jsonDecode(jsonEncode(journal)) as Map<String, dynamic>;
}

/// Is this a "the connection dropped" error, as opposed to a real refusal?
bool isTransient(Object e) =>
    e is SocketException ||
    // A handshake cut off by a signal drop, but never a certificate the
    // client refused: retrying that for hours would hide an interception.
    ((e is HandshakeException || e is TlsException) &&
        e is! CertificateException &&
        !e.toString().contains('CERTIFICATE_VERIFY_FAILED')) ||
    e is TimeoutException ||
    e is http.ClientException ||
    e is HttpException ||
    (e is ApiException && (e.status >= 500 || e.status == 408 || e.status == 429));

class RetryPolicy {
  final int maxAttempts;
  final Duration initialBackoff;
  final Duration maxBackoff;
  const RetryPolicy({this.maxAttempts = 1000, this.initialBackoff = const Duration(milliseconds: 200), this.maxBackoff = const Duration(seconds: 15)});
}

class BackupReport {
  final String fileId;
  final int payloadBytes;
  final int wireBytes;
  final int piecesTotal;
  final int piecesUploaded;
  /// Dropped connections recovered from (0 on a perfect link).
  final int retries;
  final Duration elapsed;
  BackupReport(this.fileId, this.payloadBytes, this.wireBytes, this.piecesTotal, this.piecesUploaded, this.retries, this.elapsed);
  double get overhead => payloadBytes == 0 ? 1 : wireBytes / payloadBytes;
  @override
  String toString() =>
      Tx.backupXXXPiecesSent(fileId, piecesUploaded, piecesTotal, wireBytes, payloadBytes, overhead.toStringAsFixed(2), retries, retries == 1 ? 'y' : 'ies', elapsed.inMilliseconds);
}

/// Uploads files as encrypted pieces + manifest + log record, resuming from
/// whatever the server already has after every dropped connection, and
/// restores them with full verification. See docs/SYNC_DESIGN.md §4–§8.
class SyncEngine {
  final SyncApi api;
  final SyncKeys keys;
  final Chunker chunker;
  final JournalStore journal;
  final RetryPolicy retry;
  final PieceCodec codec;
  final LogSealer sealer;

  SyncEngine._(this.api, this.keys, this.chunker, this.journal, this.retry, {Uint8List? sealTo, List<ReaderKeyPair> readers = const []})
      : codec = PieceCodec(keys, sealTo: sealTo, readers: readers),
        sealer = LogSealer(keys);

  /// [sealTo]: sealed mode on the phone; content and file details are
  /// sealed to this reader public key (docs/SEALED_DESIGN.md). [readers]:
  /// the reader program's private keys, to open what was sealed.
  static Future<SyncEngine> create({
    required SyncApi api,
    required SyncKeys keys,
    required JournalStore journal,
    RetryPolicy retry = const RetryPolicy(),
    Chunker? chunker,
    Uint8List? sealTo,
    List<ReaderKeyPair> readers = const [],
  }) async =>
      SyncEngine._(
        api,
        keys,
        chunker ?? await (sealTo != null ? Chunker.keyed(keys.cdc, maxSize: sealedMaxPiece) : Chunker.keyed(keys.cdc)),
        journal,
        retry,
        sealTo: sealTo,
        readers: readers,
      );

  /// Sealed mode: what this engine uploads is sealed to a reader.
  bool get sealed => codec.sealed;

  /// The manifest of a version: in sealed mode the details go sealed to
  /// the reader and the readable part says only `{"sealed": 1}`.
  Future<Manifest> _manifest({
    required String file,
    required String version,
    String? parent,
    required Map<String, dynamic> meta,
    required int size,
    required String mac,
    required List<(String, int)> pieces,
  }) async {
    final to = codec.sealTo;
    if (to == null) {
      return Manifest(file: file, version: version, parent: parent, meta: meta, size: size, mac: mac, pieces: pieces);
    }
    final sm = base64.encode(await sealMeta(keys, to, file, version, meta));
    return Manifest(file: file, version: version, parent: parent, meta: {Tx.sealed: 1}, size: size, mac: mac, pieces: pieces, sm: sm);
  }

  /// A version's details (title, type, dates, tags): from the manifest, or
  /// opened with a reader key. [SealedException] when they are sealed and
  /// no reader key is held here (on a phone, always).
  Future<Map<String, dynamic>> metaOf(Manifest m) async {
    final sm = m.sm;
    if (sm == null) return m.meta;
    if (codec.readers.isEmpty) throw SealedException(Tx.xIsSealedToAReader(m.file));
    return openMeta(keys, codec.readers, m.file, m.version, base64.decode(sm));
  }

  String get _device => api.device!;

  // ── Adaptive part size ──
  //
  // A piece bigger than the current part size is sent in parts that the
  // server appends at its reported offset. Every dropped connection halves
  // the part size (down to 16 KiB); a run of successes doubles it (up to
  // 1 MiB). Short, slow pockets of signal still make progress, and good
  // links quickly go back to one request per piece.
  static const int minPart = 16 * 1024;
  static const int maxPart = 1024 * 1024;
  int partSize = 256 * 1024;
  int _streak = 0;

  void _onDrop() {
    partSize = max(minPart, partSize ~/ 2);
    _streak = 0;
  }

  void _onPartOk() {
    if (++_streak >= 4) {
      partSize = min(maxPart, partSize * 2);
      _streak = 0;
    }
  }

  /// Sends one sealed piece. Returns the SHA-256 the server says it now
  /// holds under [id] when it says so (a whole-piece upload), else null.
  Future<String?> _sendPiece(String id, Uint8List sealed) async {
    if (sealed.length <= partSize) {
      final r = await api.putPiece(id, sealed);
      _onPartOk();
      return r.sha256.isEmpty ? null : r.sha256;
    }
    final digest = await sha256(sealed);
    var state = await api.uploadOffset(id);
    if (state.done) return null;
    var off = state.offset;
    if (off >= sealed.length) {
      // A leftover upload of different bytes under this name (or one the
      // server never completed): resuming can't finish it. Send it whole.
      final r = await api.putPiece(id, sealed);
      return r.sha256.isEmpty ? null : r.sha256;
    }
    while (off < sealed.length) {
      final end = min(sealed.length, off + partSize);
      try {
        final r = await api.uploadPart(id, off, sealed.length, digest, Uint8List.sublistView(sealed, off, end));
        _onPartOk();
        if (r.done) return null;
        off = r.offset;
      } on ApiException catch (e) {
        if (e.status == 409 || e.status == 422) {
          // 409: our idea of the offset was stale. 422: the assembled piece
          // didn't verify and the server discarded it. Ask where to go on.
          state = await api.uploadOffset(id);
          if (state.done) return null;
          off = state.offset;
          continue;
        }
        rethrow;
      }
    }
    return null;
  }

  /// SHA-256 (hex) of every piece this engine sealed, by name. Sealing is
  /// deterministic, so this is exactly what the server should hold.
  final Map<String, String> sealedDigests = {};

  /// Pieces the server held something else under (junk, or another
  /// sealing that doesn't open), found while backing up. Each was sent
  /// again; see [_verifyStored]. The app raises an alarm when this grows.
  final List<String> junkPieces = [];

  /// Pieces found stored as versions before Stage 4b sealed them (see
  /// [_verifyStored]): genuine, kept as they are.
  int legacyPieces = 0;

  /// Makes sure the server holds, under each of [ids] it says it has, what
  /// this phone sealed: the same SHA-256 ([reseal] gives the sealed bytes),
  /// or the SHA-256 of the same content sealed the way versions before
  /// Stage 4b sealed it ([legacy]: compressed or not, Padme padding), or,
  /// failing those, bytes that open with this backup's keys and match the
  /// name (sealed by another phone, the same content). [digests]: what the
  /// server said it holds, when it was just asked ([asked]). Anything else is junk that someone with an upload login
  /// (or the server) put there first, which would make the file
  /// unrestorable while the phone believed it was backed up: it is counted
  /// in [junkPieces] and replaced. A server that won't replace it (the
  /// piece came from a full login, or the server is older than Stage 4a)
  /// throws [UntrustedPieceException], so the file is not marked backed up.
  Future<void> _verifyStored(
    List<String> ids,
    Future<Uint8List> Function(String id) reseal, {
    bool manifest = false,
    Future<List<String>> Function(String id)? legacy,
    Map<String, String>? digests,
    bool asked = false,
  }) async {
    if (ids.isEmpty || !api.canCheckPieces) return;
    if (!asked) digests = await api.stored(ids);
    for (final id in ids) {
      final held = digests?[id];
      if (held != null) {
        var mine = sealedDigests[id];
        if (mine == null) {
          await reseal(id);
          mine = sealedDigests[id];
        }
        if (held == mine) continue;
        // Sealed with this backup's keys before Stage 4b: the same content,
        // sealed the old way, byte for byte. Genuine, and no download.
        if (legacy != null && (await legacy(id)).contains(held)) {
          legacyPieces++;
          continue;
        }
      }
      // Sealed mode: a content piece is genuine only if it is exactly what
      // this phone seals. One that opens with the phone's own keys (stored
      // before sealed mode, or by a phone not sealing) is what sealed mode
      // must not rely on: the phone could read it. It is replaced below,
      // or the file is not committed.
      if (!(sealed && !manifest)) {
        try {
          await codec.open(id, await api.getPiece(id), manifest: manifest);
          continue; // genuine, sealed some other way
        } on IntegrityException {
          // Junk: below.
        } on ApiException catch (e) {
          // 404: gone since; the next round sends it.
          if (e.status == 404) continue;
          rethrow;
        }
      }
      junkPieces.add(id);
      if (held == null) throw UntrustedPieceException(id, 'the server does not say what it holds, so it cannot be replaced');
      try {
        await api.replacePiece(id, await reseal(id), replacing: held);
      } on ApiException catch (e) {
        if (e.status == 409 || e.status == 400) throw UntrustedPieceException(id, 'the server refused to replace it');
        rethrow;
      }
    }
  }

  /// For pieces sent by someone else (the app's locked queue): which of
  /// [expected] (name → SHA-256 of what was sealed) the server lacks, and
  /// which it holds something else under that doesn't open with this
  /// backup's keys (junk). Nothing is replaced here: without the content,
  /// the file has to be backed up again, and that upload replaces it.
  Future<({List<String> missing, List<String> junk})> checkStored(Map<String, String> expected) async {
    final ids = expected.keys.toList();
    final asked = await _withRetry(() => api.check(ids), () {});
    final missing = asked.missing.toSet();
    final digests = asked.digests;
    final junk = <String>[];
    for (final id in ids) {
      if (missing.contains(id) || digests?[id] == expected[id]) continue;
      try {
        // A manifest or a piece: whichever it opens as is genuine.
        final bytes = await _withRetry(() => api.getPiece(id), () {});
        if (sealed) {
          // Only a manifest can be checked by opening: a content piece the
          // phone could open is not sealed (see [_verifyStored]).
          await codec.open(id, bytes, manifest: true);
        } else {
          try {
            await codec.open(id, bytes);
          } on IntegrityException {
            await codec.open(id, bytes, manifest: true);
          }
        }
      } on IntegrityException {
        junk.add(id);
      } on ApiException catch (e) {
        if (e.status != 404) rethrow;
        missing.add(id);
      }
    }
    junkPieces.addAll(junk);
    return (missing: missing.toList(), junk: junk);
  }

  /// Fetches and opens piece [id]. If what the server serves under the name
  /// doesn't open, the bytes it set aside when the piece was replaced (see
  /// [SyncApi.replacePiece]) are tried: a piece replaced by mistake, or by a
  /// phone in the wrong hands, is still recovered.
  Future<Uint8List> _fetchOpen(String id, {bool manifest = false}) async {
    final bytes = await _withRetry(() => api.getPiece(id), () {});
    try {
      return await codec.open(id, bytes, manifest: manifest);
    } on IntegrityException {
      final asides = await _withRetry(() => api.asides(id), () {});
      for (final sha in asides) {
        try {
          return await codec.open(id, await _withRetry(() => api.getPiece(id, aside: sha), () {}), manifest: manifest);
        } on IntegrityException {
          continue;
        }
      }
      rethrow;
    }
  }

  Future<T> _withRetry<T>(Future<T> Function() op, void Function() onAttempt) async {
    var backoff = retry.initialBackoff;
    for (var attempt = 1;; attempt++) {
      onAttempt();
      try {
        return await op();
      } catch (e) {
        if (!isTransient(e) || attempt >= retry.maxAttempts) rethrow;
        _onDrop();
        await api.pause(backoff);
        backoff = backoff * 2 > retry.maxBackoff ? retry.maxBackoff : backoff * 2;
      }
    }
  }

  /// What versions before Stage 4b compressed (see [_verifyStored]).
  static bool _compressedBefore4b(String mime) =>
      mime.startsWith('text/') || mime == 'application/json' || mime == 'application/pdf' || mime.contains('xml');

  /// Backs up a file on disk. See [backupSource].
  Future<BackupReport> backupFile(File file, {required String fileId, Map<String, dynamic> meta = const {}}) =>
      backupSource(FileSyncSource(file), fileId: fileId, meta: meta);

  /// One pass over the content: finds the piece boundaries, names every
  /// piece and computes the whole-file MAC, holding at most one piece
  /// (about 1 MiB) in memory.
  Future<({List<List<dynamic>> plan, String mac, int size})> _plan(
    SyncSource src, {
    Future<void> Function(String id, Uint8List piece)? onPiece,
  }) async {
    final state = ChunkerState();
    final cuts = <ChunkRef>[];
    final plan = <List<dynamic>>[];
    final macSink = await Hmac.sha256().newMacSink(secretKey: SecretKeyData(keys.id));
    final pending = BytesBuilder(copy: false); // bytes not yet part of a finished piece
    var pendingStart = 0;
    var size = 0;

    Future<void> emit(Uint8List bytes, ChunkRef r) async {
      final piece = Uint8List.sublistView(bytes, r.offset - pendingStart, r.end - pendingStart);
      final id = await codec.idFor(piece);
      plan.add([r.offset, r.length, id]);
      if (onPiece != null) await onPiece(id, piece);
    }

    await for (final block in src.openRead()) {
      if (block.isEmpty) continue;
      macSink.add(block);
      size += block.length;
      final before = cuts.length;
      chunker.feed(state, block, cuts);
      pending.add(block);
      if (cuts.length > before) {
        final bytes = pending.takeBytes();
        for (var i = before; i < cuts.length; i++) {
          await emit(bytes, cuts[i]);
        }
        final consumed = cuts.last.end - pendingStart;
        if (consumed < bytes.length) pending.add(Uint8List.sublistView(bytes, consumed));
        pendingStart = cuts.last.end;
      }
    }
    final tail = chunker.finish(state);
    if (tail != null) await emit(pending.takeBytes(), tail);
    macSink.close();
    return (plan: plan, mac: hex((await macSink.mac()).bytes), size: size);
  }

  /// Backs up [src] under [fileId]. Safe to call again after a crash: the
  /// journal remembers the plan and the server remembers which pieces
  /// arrived. The content is read from [src] only; nothing is written to
  /// disk in the clear.
  ///
  /// If the item changed since an interrupted run planned it, the old plan
  /// is thrown away and the item planned again: sealing new content under
  /// the old piece names would store pieces that can never be restored
  /// (append-only servers keep them for good) or fail on every run.
  Future<BackupReport> backupSource(
    SyncSource src, {
    required String fileId,
    Map<String, dynamic> meta = const {},
  }) async {
    try {
      return await _backupSource(src, fileId: fileId, meta: meta, replan: false);
    } on _StalePlan {
      return _backupSource(src, fileId: fileId, meta: meta, replan: true);
    }
  }

  Future<BackupReport> _backupSource(
    SyncSource src, {
    required String fileId,
    required Map<String, dynamic> meta,
    required bool replan,
  }) async {
    final clock = Stopwatch()..start();
    final sentBefore = api.bytesSent;
    var attempts = 0;
    var uploaded = 0;
    final j = await journal.load();
    final jobs = (j['jobs'] as Map?)?.cast<String, dynamic>() ?? {};
    var job = (jobs[fileId] as Map?)?.cast<String, dynamic>();

    final committed = job != null && job['state'] == 'committed';
    final stale = job != null && !committed && (replan || jsonEncode(job['meta']) != jsonEncode(meta));
    if (job == null || committed || stale) {
      final planned = await _plan(src);
      // A version abandoned here may still have reached the server's log
      // (its reply lost), so remember it until a later version commits:
      // deleting the item must delete it too.
      final abandoned = stale
          ? <String>[...((job['abandoned'] as List?) ?? const []).cast<String>(), job['version'] as String]
          : const <String>[];
      job = {
        'version': hex(randomBytes(16)),
        // After a committed version, that one; after an abandoned plan, the
        // version it was going to replace.
        'parent': committed ? job['version'] : job?['parent'],
        if (abandoned.isNotEmpty) 'abandoned': abandoned,
        'size': planned.size,
        'mac': planned.mac,
        'meta': meta,
        'plan': planned.plan,
        'state': 'planned',
      };
      jobs[fileId] = job;
      j['jobs'] = jobs;
      await journal.save(j);
    }

    final plan = (job['plan'] as List).cast<List<dynamic>>();
    final ids = [for (final p in plan) p[2] as String];
    final compressedBefore = _compressedBefore4b((meta['mime'] as String?) ?? '');
    final byId = {for (final p in plan) p[2] as String: p};

    Future<Uint8List> readPiece(String id) async {
      final p = byId[id]!;
      final Uint8List plain;
      try {
        plain = await src.readRange(p[0] as int, p[1] as int);
      } on RangeError {
        throw _StalePlan();
      }
      if (await codec.idFor(plain) != id) throw _StalePlan();
      return plain;
    }

    Future<Uint8List> sealPiece(String id) async {
      final sealed = await codec.seal(id, await readPiece(id));
      sealedDigests[id] = hex(await sha256(sealed));
      return sealed;
    }

    Future<List<String>> legacy(String id) async {
      final plain = await readPiece(id);
      return [
        hex(await sha256(await codec.sealV1(id, plain))),
        if (compressedBefore) hex(await sha256(await codec.sealV1(id, plain, compress: true))),
      ];
    }

    // Pieces: ask what's missing, send only that. Every drop: ask again.
    // Nothing is committed until the server has them all, and holds under
    // each name what this phone sealed (see [_verifyStored]): a piece sent
    // whole comes back with the digest the server stored; a piece sent in
    // parts (or into the queue) is asked about once more. One question per
    // round tells both what is missing and what is held ([SyncApi.check]).
    final verified = <String>{};
    await _withRetry(() async {
      for (var round = 0;; round++) {
        final asked = await api.check(ids);
        final todo = asked.missing.toSet();
        final check = [for (final id in ids) if (!todo.contains(id) && !verified.contains(id)) id];
        if (check.isNotEmpty) {
          await _verifyStored(check, sealPiece, legacy: sealed ? null : legacy, digests: asked.digests, asked: true);
          verified.addAll(check);
        }
        if (todo.isEmpty) break;
        if (round >= 3) throw IntegrityException('the server is still missing ${todo.length} pieces');
        var allConfirmed = api.canCheckPieces;
        for (final p in plan) {
          final id = p[2] as String;
          if (!todo.remove(id)) continue;
          final held = await _sendPiece(id, await sealPiece(id));
          uploaded++;
          if (held == null) {
            allConfirmed = false;
            continue;
          }
          // "Already stored", but not what was sent: someone was first.
          if (held != sealedDigests[id]) await _verifyStored([id], sealPiece, legacy: sealed ? null : legacy);
          verified.add(id);
        }
        if (allConfirmed) break;
      }
    }, () => attempts++);

    // Manifest.
    final manifest = await _manifest(
      file: fileId,
      version: job['version'] as String,
      parent: job['parent'] as String?,
      meta: Map<String, dynamic>.from(job['meta'] as Map),
      size: job['size'] as int,
      mac: job['mac'] as String,
      pieces: [for (final p in plan) (p[2] as String, p[1] as int)],
    );
    final manifestId = await _putManifest(manifest, () => attempts++);

    // Log record: only now does the file count as backed up.
    await _withRetry(() => _commit(fileId, job!, manifestId), () => attempts++);

    // Three phases (pieces, manifest, log) each count one attempt when nothing fails.
    return BackupReport(fileId, job['size'] as int, api.bytesSent - sentBefore, plan.length, uploaded, attempts - 3, clock.elapsed);
  }

  /// Pieces per manifest part: about 80 bytes each in JSON, so a part stays
  /// well under the server's 2 MiB piece limit (files over ~2 GB).
  int piecesPerPart = 8000;

  Future<String> _putManifest(Manifest m, void Function() onAttempt) async {
    Future<String> put(Uint8List bytes) async {
      final id = await codec.idFor(bytes);
      Future<Uint8List> sealIt(String _) async {
        final sealed = await codec.seal(id, bytes, manifest: true);
        sealedDigests[id] = hex(await sha256(sealed));
        return sealed;
      }

      // Before Stage 4b manifests were always offered to deflate.
      Future<List<String>> legacy(String _) async =>
          [hex(await sha256(await codec.sealV1(id, bytes, compress: true, manifest: true)))];

      await _withRetry(() async {
        final asked = await api.check([id]);
        if (asked.missing.isNotEmpty) {
          final held = await _sendPiece(id, await sealIt(id));
          if (held != null && held != sealedDigests[id]) {
            await _verifyStored([id], sealIt, manifest: true, legacy: legacy);
          }
        } else {
          await _verifyStored([id], sealIt, manifest: true, legacy: legacy, digests: asked.digests, asked: true);
        }
      }, onAttempt);
      return id;
    }

    if (m.pieces.length <= piecesPerPart) return put(m.encode());
    final parts = <(String, int)>[];
    for (var i = 0; i < m.pieces.length; i += piecesPerPart) {
      final slice = m.pieces.sublist(i, min(m.pieces.length, i + piecesPerPart));
      final bytes = Uint8List.fromList(utf8.encode(jsonEncode([for (final (id, len) in slice) [id, len]])));
      parts.add((await put(bytes), slice.length));
    }
    return put(Manifest(
      file: m.file,
      version: m.version,
      parent: m.parent,
      meta: m.meta,
      size: m.size,
      mac: m.mac,
      pieces: const [],
      parts: parts,
      sm: m.sm,
    ).encode());
  }

  /// Fetches and opens a manifest, with its parts if it has them.
  Future<Manifest> manifestOf(String manifestId) async {
    final m = Manifest.decode(await _fetchOpen(manifestId, manifest: true));
    if (m.parts.isEmpty) return m;
    final all = <(String, int)>[];
    for (final (id, n) in m.parts) {
      final list = jsonDecode(utf8.decode(await _fetchOpen(id, manifest: true)));
      final slice = Manifest._pairs(list);
      if (slice.length != n) throw IntegrityException('manifest part $id has the wrong number of pieces');
      all.addAll(slice);
    }
    return m.withPieces(all);
  }

  // ── Chain positions this phone confirmed ──
  //
  // `heads` in the journal: for every device, the last position of its
  // chain this phone saw on the server (by reading the log, or by the
  // server accepting an append), with a digest of the whole chain up to
  // there. A later log that is shorter, or differs anywhere before that
  // point, is refused (see [verifyLog]).
  //
  // `hv: 2` marks a journal kept by Stage 4a code or later, where `heads`
  // only ever holds confirmed positions. Before, a record merely put in the
  // locked queue was noted too, so this phone's own position could be
  // ahead of the server for good reason; such a journal is treated as
  // before, once, the next time the queue is settled ([syncOwnChain]).

  static const int _headsVersion = 2;

  static Map<String, ChainState> _knownHeads(Map<String, dynamic> j) => {
        for (final e in ((j['heads'] as Map?) ?? const {}).entries)
          e.key as String: ChainState.fromJson(Map<String, dynamic>.from(e.value as Map)),
      };

  /// Whether this journal may hold a position of this phone's own chain
  /// that was only queued, not confirmed (see above).
  static bool _ownHeadMayBeQueued(Map<String, dynamic> j) {
    if (j['hv'] == _headsVersion) return false;
    final queued = ((j['jobs'] as Map?) ?? const {}).values.any((v) => v is Map && v['queued'] == true);
    final qdel = ((j['qdel'] as Map?) ?? const {}).isNotEmpty;
    if (!queued && !qdel) {
      j['hv'] = _headsVersion; // nothing was queued: every position is confirmed
      return false;
    }
    return true;
  }

  /// After the server accepted record [counter] of this phone's chain
  /// ([sealed]): that is a confirmed position. Its digest can be worked out
  /// only if the position before it is known; otherwise the next read of
  /// the log notes it.
  Future<void> _confirmAppend(Map<String, dynamic> j, int counter, Uint8List sealed) async {
    if (!api.confirmsAppends) return;
    final heads = ((j['heads'] as Map?) ?? {}).cast<String, dynamic>();
    final prev = heads[_device] == null ? ChainState() : ChainState.fromJson(Map<String, dynamic>.from(heads[_device] as Map));
    if (prev.counter != counter - 1 || (prev.counter > 0 && prev.digest.isEmpty)) return;
    final h = hex(await sha256(sealed));
    heads[_device] = ChainState(counter: counter, lastHash: h, digest: await chainDigest(prev.digest, h)).toJson();
    j['heads'] = heads;
  }

  Future<void> _commit(String fileId, Map<String, dynamic> job, String manifestId) async {
    final j = await journal.load();
    final chain = ChainState.fromJson(((j['chain'] as Map?) ?? {'c': 0, 'h': ''}).cast<String, dynamic>());
    final op = LogOp.put(file: fileId, version: job['version'] as String, manifestId: manifestId, parent: job['parent'] as String?);
    final (counter, sealed) = await sealer.next(_device, chain, [op]);
    try {
      await api.appendLog(counter, sealed);
    } on ApiException catch (e) {
      if (e.status != 409) rethrow;
      // Our journal is behind the server: an earlier append went through but
      // its reply was lost. Re-sync the chain from the server and check
      // whether this exact version is already committed. (A server that
      // is *behind* what it confirmed before is refused there.)
      final version = job['version'] as String;
      final already = await _resyncChain((o) => o.type == 'put' && o.file == fileId && o.version == version);
      if (!already) {
        await _commit(fileId, job, manifestId);
        return;
      }
      final k = await journal.load();
      _markCommitted(k, fileId, manifestId);
      await journal.save(k);
      return;
    }
    j['chain'] = chain.toJson();
    await _confirmAppend(j, counter, sealed);
    _markCommitted(j, fileId, manifestId);
    await journal.save(j);
  }

  /// The manifest's id stays: with it the file can be fetched again without
  /// reading the log, also if the phone gave up its copy without a
  /// connection. So does the time: the backup had all of it then.
  void _markCommitted(Map<String, dynamic> j, String fileId, String manifestId) {
    final jobs = (j['jobs'] as Map).cast<String, dynamic>();
    // The manifest on the server holds the piece list now; keeping it here
    // would bloat the journal (thousands of entries for one long video).
    (jobs[fileId] as Map)
      ..['state'] = 'committed'
      ..['manifest'] = manifestId
      ..['at'] = DateTime.now().toUtc().toIso8601String()
      ..remove('plan')
      ..remove('abandoned');
  }

  /// Takes this device's chain position from the server's log, which is
  /// verified in full first: a log that rolled back what this phone
  /// confirmed throws [RollbackException] and changes nothing. Returns
  /// whether an op matching [wanted] is already in this device's chain.
  Future<bool> _resyncChain(bool Function(LogOp) wanted) async {
    final bodies = await _verifiedLog();
    final j = await journal.load();
    final head = ((j['heads'] as Map?) ?? const {})[_device];
    j['chain'] = head == null ? {'c': 0, 'h': ''} : {'c': (head as Map)['c'], 'h': head['h']};
    await journal.save(j);
    return bodies.any((b) => b.device == _device && b.ops.any(wanted));
  }

  /// Marks a file deleted in the log (pieces stay until pruning).
  Future<void> deleteFile(String fileId, String version) => deleteVersions(fileId, [version]);

  /// Marks [versions] of a file deleted, in one log record. A deletion
  /// names the versions it ends, so it ends them whatever order the server
  /// lists records in (see [liveFiles]); when it isn't known which of
  /// several is live on the server, delete them all.
  Future<void> deleteVersions(String fileId, List<String> versions) async {
    if (versions.isEmpty) return;
    final version = versions.first;
    await _withRetry(() async {
      for (var tries = 0;; tries++) {
        final j = await journal.load();
        final chain = ChainState.fromJson(((j['chain'] as Map?) ?? {'c': 0, 'h': ''}).cast<String, dynamic>());
        final (counter, sealed) =
            await sealer.next(_device, chain, [for (final v in versions) LogOp.del(file: fileId, version: v)]);
        try {
          await api.appendLog(counter, sealed);
        } on ApiException catch (e) {
          // 409: an earlier append went through but its reply was lost.
          if (e.status != 409 || tries >= 3) rethrow;
          final done = await _resyncChain((o) => o.type == 'del' && o.file == fileId && o.version == version);
          if (done) return;
          continue;
        }
        j['chain'] = chain.toJson();
        await _confirmAppend(j, counter, sealed);
        await journal.save(j);
        return;
      }
    }, () {});
  }

  /// Stage 4d: writes this device's erase-receipt public key into the log
  /// (sealed like every record: the server can't change or swap it).
  Future<void> publishReceiptKey(Uint8List publicKey) => _publishOp(LogOp.receiptKey(hex(publicKey)));

  /// Appends one record holding [op] to this device's chain; a lost reply
  /// (409) is resolved by finding the op in the chain.
  Future<void> _publishOp(LogOp op) async {
    await _withRetry(() async {
      for (var tries = 0;; tries++) {
        final j = await journal.load();
        final chain = ChainState.fromJson(((j['chain'] as Map?) ?? {'c': 0, 'h': ''}).cast<String, dynamic>());
        final (counter, sealed) = await sealer.next(_device, chain, [op]);
        try {
          await api.appendLog(counter, sealed);
        } on ApiException catch (e) {
          if (e.status != 409 || tries >= 3) rethrow;
          final done = await _resyncChain((o) => o.type == op.type && o.version == op.version);
          if (done) return;
          continue;
        }
        j['chain'] = chain.toJson();
        await _confirmAppend(j, counter, sealed);
        await journal.save(j);
        return;
      }
    }, () {});
  }

  /// Sealed mode: the reader program publishes its key (or "off") in the
  /// log, signed with the recovery key (see [ReaderAnnouncement]).
  Future<void> publishReaderKey(ReaderAnnouncement a) => _publishOp(LogOp.readerKey(hex(a.bytes)));

  /// Every reader-key announcement in the (checked) log, as (device,
  /// bytes), unchecked: the caller verifies each with
  /// [ReaderAnnouncement.verify] against the recovery public key it holds.
  Future<List<({String device, Uint8List bytes})>> readerAnnouncements() async {
    final out = <({String device, Uint8List bytes})>[];
    for (final b in await _verifiedLog()) {
      for (final op in b.ops) {
        if (op.type != 'rd') continue;
        try {
          out.add((device: b.device, bytes: unhex(op.version)));
        } on FormatException {
          continue;
        }
      }
    }
    return out;
  }

  /// The newest announcement that verifies against [recoveryPublicKey]
  /// for [account] (by its signed date), or null. Ties go to the later
  /// one in the log.
  Future<({String device, ReaderAnnouncement announcement})?> currentReaderKey({
    required Uint8List recoveryPublicKey,
    required String account,
    DateTime? now,
  }) async {
    ({String device, ReaderAnnouncement announcement})? best;
    for (final r in await readerAnnouncements()) {
      final a = await ReaderAnnouncement.verify(r.bytes, recoveryPublicKey: recoveryPublicKey, account: account, now: now);
      if (a == null) continue;
      if (best == null || !a.issued.isBefore(best.announcement.issued)) best = (device: r.device, announcement: a);
    }
    return best;
  }

  /// Stage 4d: each device's latest erase-receipt public key, as its own
  /// (checked) log records say. A device whose latest such record is empty
  /// withdrew its key ("cannot be erased remotely" turned on): left out.
  Future<Map<String, Uint8List>> receiptKeys() async {
    final out = <String, (int, Uint8List)>{};
    for (final b in await _verifiedLog()) {
      for (final op in b.ops) {
        if (op.type != 'rk') continue;
        final had = out[b.device];
        if (had == null || b.counter > had.$1) out[b.device] = (b.counter, unhex(op.version));
      }
    }
    return {
      for (final e in out.entries)
        if (e.value.$2.isNotEmpty) e.key: e.value.$2,
    };
  }

  // ── Reading the log ──
  //
  // Which version of a file is current comes from what the records say,
  // never from the order the server lists them in (it could reorder them):
  // a version is replaced by any version that names it as its parent, and
  // ended by any deletion that names it. What is left are the file's heads.
  // One head: that is the current version. Several (two phones edited the
  // same file without seeing each other's edit, a true conflict): the one
  // with the latest time, as the writing phones' clocks said when sealing
  // it, is current, then by device and version id so every phone picks the
  // same; the others stay in the history as conflict copies and are never
  // pruned. A phone's own later version always replaces its earlier one
  // (its chain orders them). An edit made while another phone deleted the
  // same version survives the deletion (an edit is never lost silently).

  Map<String, List<BackupVersion>> _replay(
    List<LogBody> bodies, {
    DateTime? asOf,
    Set<String> excludeDevices = const {},
  }) {
    final versions = <String, Map<String, BackupVersion>>{};
    final endedBy = <String, List<LogBody>>{}; // file/version -> records that replaced or deleted it
    final deletedBy = <String, List<LogBody>>{};
    for (final b in bodies) {
      if (excludeDevices.contains(b.device)) continue;
      if (asOf != null && b.time.isAfter(asOf)) continue;
      for (final op in b.ops) {
        if (op.type == 'put') {
          final byVersion = versions.putIfAbsent(op.file, () => {});
          if (byVersion.containsKey(op.version)) continue; // a replayed op changes nothing
          byVersion[op.version] = BackupVersion(op.file, op.version, op.manifestId!, b.device, b.time)
            ..parent = op.parent
            ..counter = b.counter
            ..serverTime = b.serverTime;
          if (op.parent != null) (endedBy['${op.file}/${op.parent}'] ??= []).add(b);
        } else if (op.type == 'del') {
          (deletedBy['${op.file}/${op.version}'] ??= []).add(b);
        }
      }
    }
    final out = <String, List<BackupVersion>>{};
    for (final MapEntry(key: file, value: byVersion) in versions.entries) {
      final all = byVersion.values.toList();
      // A phone's own versions of a file: each later one replaces the
      // earlier, whatever it named as parent.
      final latestOwn = <String, BackupVersion>{};
      for (final v in all) {
        final l = latestOwn[v.device];
        if (l == null || v.counter > l.counter) latestOwn[v.device] = v;
      }
      for (final v in all) {
        final key = '$file/${v.version}';
        final replacedBy = [...?endedBy[key]];
        final own = latestOwn[v.device]!;
        if (!identical(own, v)) {
          for (final w in all) {
            if (w.device == v.device && w.counter > v.counter) {
              replacedBy.add(LogBody(device: w.device, counter: w.counter, prevHash: '', time: w.time, ops: const [])
                ..serverTime = w.serverTime);
            }
          }
        }
        final deletions = deletedBy[key] ?? const <LogBody>[];
        final ends = [...replacedBy, ...deletions];
        if (ends.isEmpty) continue;
        ends.sort((a, b) => a.time.compareTo(b.time));
        v.retired = ends.first.time;
        final times = [for (final e in ends) e.serverTime].whereType<DateTime>().toList()..sort();
        v.retiredOnServer = times.isEmpty ? null : times.first;
        v.deleted = replacedBy.isEmpty;
      }
      final heads = [for (final v in all) if (v.retired == null) v];
      heads.sort(_newer);
      for (final loser in heads.skip(1)) {
        loser.conflict = true;
      }
      all.sort((a, b) => _newer(b, a));
      out[file] = all;
    }
    return out;
  }

  /// Newest first: by the sealed time, then device, then counter, then
  /// version id. The same answer on every phone, whatever the server did.
  static int _newer(BackupVersion a, BackupVersion b) {
    var c = b.time.compareTo(a.time);
    if (c == 0) c = b.device.compareTo(a.device);
    if (c == 0) c = b.counter.compareTo(a.counter);
    if (c == 0) c = b.version.compareTo(a.version);
    return c;
  }

  /// The files that are live in the backup (see [_replay] for how the
  /// current version is chosen), every chain verified and checked against
  /// the chain positions this client confirmed before.
  ///
  /// [asOf] ignores everything written after that time (as the writing
  /// device's clock says), to undo later changes. [excludeDevices] ignores
  /// everything those devices wrote, e.g. a phone that was taken.
  Future<List<RestoreEntry>> liveFiles({DateTime? asOf, Set<String> excludeDevices = const {}}) async {
    final files = _replay(await _verifiedLog(), asOf: asOf, excludeDevices: excludeDevices);
    final out = <RestoreEntry>[];
    var conflicts = 0;
    for (final versions in files.values) {
      final current = versions.where((v) => v.retired == null).toList()..sort(_newer);
      if (current.isEmpty) continue;
      if (current.length > 1) conflicts++;
      final v = current.first;
      out.add(RestoreEntry(v.fileId, v.version, v.manifestId, v.device, v.time));
    }
    conflictedFiles = conflicts;
    return out;
  }

  /// How many records the log held, the last time it was read, that could
  /// not be read and were left out. More than none means something saved
  /// around then may be missing from what was restored or listed.
  int unreadableRecords = 0;

  /// How many files, at the last [liveFiles], had been edited on two phones
  /// at once (see [_replay]): the newer edit is current, the other is kept
  /// in the history.
  int conflictedFiles = 0;

  /// The whole log, every chain verified and checked against the chain
  /// positions this client confirmed before, which are then moved forward.
  /// Nothing is remembered from a log that fails.
  Future<List<LogBody>> _verifiedLog() async {
    final records = await _withRetry(() => api.readLog(), () {});
    final j = await journal.load();
    final heads = <String, ChainState>{};
    final unreadable = <({String device, int counter})>[];
    final bodies = await verifyLog(sealer, records,
        knownHeads: _knownHeads(j), headsOut: heads, unreadableOut: unreadable, serverTimes: api.logTimes);
    unreadableRecords = unreadable.length;
    j['heads'] = {for (final e in heads.entries) e.key: e.value.toJson()};
    _ownHeadMayBeQueued(j);
    await journal.save(j);
    return bodies;
  }

  /// After records were queued for someone else to upload (see the app's
  /// locked upload), which may or may not have reached the server: takes
  /// this device's chain as the server has it, and says which of this
  /// device's versions (`file/version`) and deletions arrived.
  ///
  /// Records that were only queued were never confirmed, so the server may
  /// be behind this phone's chain here. It must not be behind what the
  /// server itself confirmed before: that is refused like any rollback.
  Future<({Set<String> puts, Set<String> dels})> syncOwnChain() async {
    final j0 = await journal.load();
    if (_ownHeadMayBeQueued(j0)) {
      // Kept by code before Stage 4a, which also noted queued records:
      // this once, as then, this phone's own position is taken afresh.
      ((j0['heads'] as Map?) ?? {}).remove(_device);
    }
    j0['hv'] = _headsVersion;
    await journal.save(j0);
    final bodies = await _verifiedLog();
    final j = await journal.load();
    final head = ((j['heads'] as Map?) ?? const {})[_device];
    j['chain'] = head == null ? {'c': 0, 'h': ''} : {'c': (head as Map)['c'], 'h': head['h']};
    await journal.save(j);
    final puts = <String>{}, dels = <String>{};
    for (final b in bodies) {
      if (b.device != _device) continue;
      for (final op in b.ops) {
        if (op.type == 'put') {
          puts.add('${op.file}/${op.version}');
        } else if (op.type == 'del') {
          dels.add('${op.file}/${op.version}');
        }
      }
    }
    return (puts: puts, dels: dels);
  }

  // ── Releasing the phone's copy (Stage 4c) ──

  /// Which pieces [verifyForRelease] downloads, given their lengths: at
  /// least three (all, if there are fewer), more until about 1 MiB is
  /// covered, never more than eight; distinct, drawn with a secure random
  /// source. A server that lost one piece of n is caught with probability
  /// (pieces drawn) / n at each check.
  static List<int> spotCheck(List<int> lengths, {Random? random}) {
    final order = List<int>.generate(lengths.length, (i) => i)..shuffle(random ?? Random.secure());
    final out = <int>[];
    var bytes = 0;
    for (final i in order) {
      if (out.length >= 8 || (out.length >= 3 && bytes >= 1 << 20)) break;
      out.add(i);
      bytes += lengths[i];
    }
    return out;
  }

  /// Whether this engine talks to the server with this device's full
  /// login: not the locked queue, not an upload-only token.
  bool get _fullLogin => api.hasDeviceLogin && api.canCheckPieces && api.confirmsAppends;

  /// Pieces that the server said it held but did not serve as that, found
  /// by [verifyForRelease]'s spot check.
  final List<String> unservedPieces = [];

  /// Whether the phone may give up its copy of [fileId], whose content on
  /// the phone is [local] and whose metadata now is [meta] (as backup
  /// would send it): only if the backup holds exactly that, checked now.
  ///
  /// 1. Asked with this device's full login, never the queue or an
  ///    upload-only token.
  /// 2. This phone committed that content: the journal's job is
  ///    committed, not queued, not to be sent again, with this [meta], and
  ///    the file has nothing still being settled from the queue.
  /// 3. The backup's history, read now, passes the rollback check (a
  ///    [RollbackException] is thrown, as backup throws it), and has
  ///    exactly one current version of the file: the one committed.
  /// 4. Its manifest opens, and its size, MAC and piece list are those of
  ///    a fresh plan of [local].
  /// 5. The server has the manifest (its parts) and every piece, and says
  ///    for each what this phone would seal (or what versions before Stage
  ///    4b sealed). A server that doesn't say is refused. A difference is
  ///    handled as backup handles it (junk replaced and counted in
  ///    [junkPieces], or [UntrustedPieceException]), and refused.
  /// 6. Pieces drawn at random ([spotCheck]) are downloaded and must be
  ///    exactly what the server said and open to [local]'s bytes. [pick]
  ///    replaces the draw (tests): it gets the number of pieces and
  ///    returns the indexes to check.
  ///
  /// [local] is read once for the plan and the digests together; only a
  /// piece whose digest differs, and the pieces checked, are read again.
  ///
  /// None of this can prove the server will keep the file; only that it
  /// held it when asked.
  Future<ReleaseCheck> verifyForRelease(
    String fileId,
    SyncSource local, {
    required Map<String, dynamic> meta,
    List<int> Function(int n)? pick,
  }) async {
    // 1.
    if (!_fullLogin) return const ReleaseCheck.no(ReleaseRefusal.notFullLogin);
    // 2.
    final j = await journal.load();
    final job = ((j['jobs'] as Map?) ?? const {})[fileId] as Map?;
    final settling = (((j['qpieces'] as Map?) ?? const {}).containsKey(fileId)) ||
        (((j['qdel'] as Map?) ?? const {}).containsKey(fileId));
    if (job == null ||
        job['state'] != 'committed' ||
        job['queued'] == true ||
        settling ||
        jsonEncode(job['meta']) != jsonEncode(meta)) {
      return const ReleaseCheck.no(ReleaseRefusal.notBackedUp);
    }
    final version = job['version'] as String;
    // 3.
    final versions = (await history())[fileId] ?? const <BackupVersion>[];
    final heads = [for (final v in versions) if (v.retired == null) v];
    if (heads.length > 1) return const ReleaseCheck.no(ReleaseRefusal.conflict);
    if (heads.isEmpty || heads.single.version != version) return const ReleaseCheck.no(ReleaseRefusal.notCurrent);
    final manifestId = heads.single.manifestId;
    // 4.
    final Uint8List top;
    final parts = <(String, Uint8List)>[];
    final Manifest m;
    try {
      top = await _fetchOpen(manifestId, manifest: true);
      final t = Manifest.decode(top);
      final all = <(String, int)>[...t.pieces];
      for (final (id, n) in t.parts) {
        final bytes = await _fetchOpen(id, manifest: true);
        parts.add((id, bytes));
        final slice = Manifest._pairs(jsonDecode(utf8.decode(bytes)));
        if (slice.length != n) return const ReleaseCheck.no(ReleaseRefusal.contentMismatch);
        all.addAll(slice);
      }
      m = t.withPieces(all);
    } on ApiException catch (e) {
      if (e.status == 404) return ReleaseCheck.no(ReleaseRefusal.missing, manifestId);
      rethrow;
    } on IntegrityException {
      return ReleaseCheck.no(ReleaseRefusal.missing, manifestId);
    }
    // The plan and what this phone seals under each name, in one pass.
    final sealedNow = <String, String>{};
    final plan = await _plan(local, onPiece: (id, piece) async {
      if (sealedNow.containsKey(id)) return;
      final sealed = await codec.seal(id, Uint8List.fromList(piece));
      sealedNow[id] = sealedDigests[id] = hex(await sha256(sealed));
    });
    if (m.file != fileId ||
        m.version != version ||
        m.size != plan.size ||
        m.mac != plan.mac ||
        m.pieces.length != plan.plan.length) {
      return const ReleaseCheck.no(ReleaseRefusal.contentMismatch);
    }
    for (var i = 0; i < plan.plan.length; i++) {
      if (m.pieces[i].$1 != plan.plan[i][2] || m.pieces[i].$2 != plan.plan[i][1]) {
        return const ReleaseCheck.no(ReleaseRefusal.contentMismatch);
      }
    }
    // 5.
    final byId = {for (final p in plan.plan) p[2] as String: p};
    final manifests = {manifestId: top, for (final (id, b) in parts) id: b};
    final ids = [...manifests.keys, ...byId.keys];
    final asked = await _withRetry(() => api.check(ids), () {});
    if (asked.missing.isNotEmpty) return ReleaseCheck.no(ReleaseRefusal.missing, asked.missing.first);
    final held = asked.digests;
    if (held == null) return const ReleaseCheck.no(ReleaseRefusal.noDigests);
    final compressedBefore = _compressedBefore4b((meta['mime'] as String?) ?? '');
    Future<Uint8List> plainOf(String id) async {
      final mb = manifests[id];
      if (mb != null) return mb;
      final p = byId[id]!;
      final plain = await local.readRange(p[0] as int, p[1] as int);
      if (await codec.idFor(plain) != id) throw IntegrityException('the content changed while it was checked');
      return plain;
    }

    Future<Uint8List> reseal(String id) async {
      final sealed = await codec.seal(id, await plainOf(id), manifest: manifests.containsKey(id));
      sealedDigests[id] = hex(await sha256(sealed));
      return sealed;
    }

    Future<List<String>> legacy(String id) async {
      final plain = await plainOf(id);
      if (manifests.containsKey(id)) return [hex(await sha256(await codec.sealV1(id, plain, compress: true, manifest: true)))];
      return [
        hex(await sha256(await codec.sealV1(id, plain))),
        if (compressedBefore) hex(await sha256(await codec.sealV1(id, plain, compress: true))),
      ];
    }

    final wrong = <String>[];
    for (final id in ids) {
      final mine = sealedNow[id] ?? hex(await sha256(await reseal(id)));
      if (held[id] == mine) continue;
      if ((!sealed || manifests.containsKey(id)) && (await legacy(id)).contains(held[id])) continue;
      wrong.add(id);
    }
    if (wrong.isNotEmpty) {
      // What backup would do about it, so the same alarms follow.
      final pieces = [for (final id in wrong) if (!manifests.containsKey(id)) id];
      final mans = [for (final id in wrong) if (manifests.containsKey(id)) id];
      await _verifyStored(pieces, reseal, legacy: sealed ? null : legacy, digests: held, asked: true);
      await _verifyStored(mans, reseal, manifest: true, legacy: legacy, digests: held, asked: true);
      return ReleaseCheck.no(ReleaseRefusal.digestMismatch, wrong.first);
    }
    // 6.
    final pieceIds = byId.keys.toList();
    final picks = pieceIds.isEmpty
        ? [manifestId]
        : [for (final i in (pick ?? (n) => spotCheck([for (final id in pieceIds) byId[id]![1] as int]))(pieceIds.length)) pieceIds[i]];
    for (final p in picks) {
      try {
        final bytes = await _withRetry(() => api.getPiece(p), () {});
        if (hex(await sha256(bytes)) != held[p]) throw IntegrityException('not what the server said');
        // Sealed: the phone can't open it, but sealing is deterministic and
        // the digest is the one this phone seals from its own content
        // (step 5 accepted no other), so the bytes are exactly that.
        if (sealed && !manifests.containsKey(p)) continue;
        final opened = await codec.open(p, bytes, manifest: manifests.containsKey(p));
        final mine = await plainOf(p);
        if (opened.length != mine.length || hex(await sha256(opened)) != hex(await sha256(mine))) {
          throw IntegrityException('not this content');
        }
      } on IntegrityException {
        unservedPieces.add(p);
        return ReleaseCheck.no(ReleaseRefusal.spotCheckFailed, p);
      } on ApiException catch (e) {
        if (e.status != 404) rethrow;
        unservedPieces.add(p);
        return ReleaseCheck.no(ReleaseRefusal.spotCheckFailed, p);
      }
    }
    return ReleaseCheck.ok(ReleaseProof(manifestId, version, m.mac, m.size));
  }

  /// A new version of [fileId] with [meta] and the same content as the one
  /// this phone committed (a rename, a favourite, tags, of a file whose
  /// content the phone no longer holds): a manifest with the same pieces,
  /// then the log record. Online with this device's full login only, never
  /// queued, and only while that version is still the current one and its
  /// pieces are on the server (otherwise [MetaOnlyRefused], saying which).
  /// Without the full login: [StateError] (the caller's mistake). A run cut
  /// off is finished by calling again with the same [meta].
  ///
  /// Returns the proof of the version now current (its manifest is new):
  /// a released item must keep that one, since the version it held is
  /// retired and its manifest goes when the server is next pruned.
  Future<ReleaseProof> commitMetaOnly(String fileId, Map<String, dynamic> meta) async {
    if (!_fullLogin) throw StateError('a metadata-only version needs the full login, online');
    final j = await journal.load();
    final jobs = (j['jobs'] as Map?)?.cast<String, dynamic>() ?? {};
    var job = (jobs[fileId] as Map?)?.cast<String, dynamic>();
    if (job == null) throw MetaOnlyRefused(MetaOnlyRefusal.notCommitted, Tx.xWasNeverBackedUpFrom(fileId));
    final resuming = job['state'] != 'committed' && job['metaOnly'] == true && jsonEncode(job['meta']) == jsonEncode(meta);
    if (!resuming && job['state'] != 'committed') {
      throw MetaOnlyRefused(MetaOnlyRefusal.notCommitted, '$fileId is not committed');
    }
    final unchanged = !resuming && jsonEncode(job['meta']) == jsonEncode(meta);
    final base = resuming ? job['parent'] as String : job['version'] as String;
    final versions = (await history())[fileId] ?? const <BackupVersion>[];
    final heads = [for (final v in versions) if (v.retired == null) v];
    if (unchanged && heads.length == 1 && heads.single.version == base) {
      final m = await manifestOf(heads.single.manifestId);
      return ReleaseProof(heads.single.manifestId, base, m.mac, m.size); // nothing to change
    }
    if (heads.length != 1 || heads.single.version != base) {
      // Resumed after the record went in: then the head is this version.
      if (resuming && heads.length == 1 && heads.single.version == job['version']) {
        final k = await journal.load(); // reading the history moved its heads on
        _markCommitted(k, fileId, heads.single.manifestId);
        ((k['jobs'] as Map)[fileId] as Map).remove('metaOnly');
        await journal.save(k);
        final m = await manifestOf(heads.single.manifestId);
        return ReleaseProof(heads.single.manifestId, heads.single.version, m.mac, m.size);
      }
      throw MetaOnlyRefused(MetaOnlyRefusal.moved, Tx.xChangedInTheBackupSince(fileId));
    }
    final old = await manifestOf(heads.single.manifestId);
    final missing = await _withRetry(() => api.missing([for (final p in old.pieces) p.$1]), () {});
    if (missing.isNotEmpty) {
      throw MetaOnlyRefused(MetaOnlyRefusal.piecesMissing, 'the server is missing ${missing.length} pieces of $fileId');
    }
    if (!resuming) {
      job = {
        'version': hex(randomBytes(16)),
        'parent': base,
        'size': old.size,
        'mac': old.mac,
        'meta': meta,
        'state': 'planned',
        'metaOnly': true,
      };
      // Loaded again: reading the history moved its heads on.
      final k = await journal.load();
      ((k['jobs'] as Map?) ?? (k['jobs'] = <String, dynamic>{}))[fileId] = job;
      await journal.save(k);
    }
    final manifest = await _manifest(
      file: fileId,
      version: job['version'] as String,
      parent: base,
      meta: Map<String, dynamic>.from(meta),
      size: old.size,
      mac: old.mac,
      pieces: old.pieces,
    );
    final manifestId = await _putManifest(manifest, () {});
    await _withRetry(() => _commit(fileId, job!, manifestId), () {});
    final k = await journal.load();
    ((k['jobs'] as Map?)?[fileId] as Map?)?.remove('metaOnly');
    await journal.save(k);
    return ReleaseProof(manifestId, job['version'] as String, old.mac, old.size);
  }

  /// The proof a released item should hold now, given the one it holds
  /// ([held]): the same, while that version is still the only current one;
  /// the current version's, when this device made it as a new version of
  /// the same content (a rename, favourite or tags whose new proof never
  /// reached the vault: the phone stopped between [commitMetaOnly] and
  /// storing its result); null for anything else (another phone replaced,
  /// edited or deleted it, or there are two current versions), which the
  /// caller must treat as the backup no longer holding this item for it.
  Future<ReleaseProof?> currentReleaseProof(String fileId, ReleaseProof held) async {
    final heads = [
      for (final v in (await history())[fileId] ?? const <BackupVersion>[])
        if (v.retired == null) v,
    ];
    if (heads.length != 1) return null;
    final h = heads.single;
    if (h.version == held.version && h.manifestId == held.manifestId) return held;
    if (h.device != _device) return null;
    final m = await manifestOf(h.manifestId);
    if (m.mac != held.mac || m.size != held.size) return null;
    try {
      final before = await manifestOf(held.manifestId);
      if (jsonEncode([for (final p in before.pieces) [p.$1, p.$2]]) != jsonEncode([for (final p in m.pieces) [p.$1, p.$2]])) {
        return null;
      }
    } on ApiException catch (e) {
      if (e.status != 404) rethrow; // pruned already: the MAC and size decide
    }
    return ReleaseProof(h.manifestId, h.version, m.mac, m.size);
  }

  /// A released file's original, from [proof] alone: its manifest (whose
  /// name is a keyed hash of its content) and its pieces, each checked,
  /// and the whole file's MAC checked before the last bytes are handed out.
  /// Reads no log, so it works while an alarm about the log stands. Throws
  /// [IntegrityException] if the manifest is not the one [proof] describes.
  Stream<Uint8List> fetchReleased(ReleaseProof proof) async* {
    final m = await manifestOf(proof.manifestId);
    if (m.size != proof.size || m.mac != proof.mac || m.version != proof.version) {
      throw IntegrityException('the manifest is not the released version');
    }
    yield* contentOf(m);
  }

  /// Every file the log has seen, each with its versions oldest first:
  /// current, replaced by a newer one, deleted, or a conflict copy (see
  /// [BackupVersion] and [_replay]). Versions that [prune] removed are still
  /// listed (the log keeps them); their manifests are gone from the server.
  Future<Map<String, List<BackupVersion>>> history() async => _replay(await _verifiedLog());

  /// Frees server space: deletes every piece no kept version needs. A
  /// version is kept while it's current (a conflict copy counts as
  /// current), and for [retention] after it was replaced or deleted; older
  /// ones go, except for pieces they share with a kept version. Pieces the
  /// log doesn't mention at all (an upload that never finished) go too,
  /// once they're older than [retention].
  ///
  /// Every date here is the server's: when it took the record that
  /// replaced or deleted a version, and when it stored a piece. A phone's
  /// clock (which a phone in the wrong hands, or a wrong setting, could
  /// put years back) never makes anything old enough to delete. A version
  /// whose end the server didn't date is kept.
  ///
  /// Nothing younger than [retention] is ever deleted, so another phone's
  /// upload in progress keeps its pieces. The log is verified first and
  /// every kept manifest read: if anything can't be, nothing is deleted.
  ///
  /// Append-only accounts need [recovery] (the recovery key) to delete.
  Future<PruneReport> prune({
    required Duration retention,
    SimpleKeyPair? recovery,
    int keyIndex = 0,
    DateTime? now,
  }) async {
    final cutoff = (now ?? DateTime.now()).toUtc().subtract(retention);
    final keep = <String>{};
    var dropped = 0;
    for (final versions in (await history()).values) {
      for (final v in versions) {
        final ended = v.retiredOnServer;
        if (v.retired != null && ended != null && ended.isBefore(cutoff)) {
          dropped++;
          continue;
        }
        await _keepVersion(v.manifestId, keep);
      }
    }
    final doomed = <String>[];
    var bytes = 0, kept = 0;
    var after = '';
    while (true) {
      final page = await _withRetry(() => api.listPieces(after: after), () {});
      for (final p in page.pieces) {
        if (keep.contains(p.id) || !p.created.isBefore(cutoff)) {
          kept++;
        } else {
          doomed.add(p.id);
          bytes += p.size;
        }
      }
      final next = page.next;
      if (next == null) break;
      after = next;
    }
    final deleted = await _deleteIds(doomed, recovery, keyIndex);
    return PruneReport(dropped, deleted, bytes, kept);
  }

  /// Adds the manifest [manifestId], its parts and its pieces to [keep].
  Future<void> _keepVersion(String manifestId, Set<String> keep) async {
    keep.add(manifestId);
    final top = Manifest.decode(await _fetchOpen(manifestId, manifest: true));
    keep.addAll(top.parts.map((p) => p.$1));
    final m = top.parts.isEmpty ? top : await manifestOf(manifestId);
    keep.addAll(m.pieces.map((p) => p.$1));
  }

  Future<int> _deleteIds(List<String> ids, SimpleKeyPair? recovery, int keyIndex) async {
    var deleted = 0;
    for (var i = 0; i < ids.length; i += 500) {
      final batch = ids.sublist(i, min(ids.length, i + 500));
      deleted += await _withRetry(() => api.deletePieces(batch, recovery: recovery, keyIndex: keyIndex), () {});
    }
    return deleted;
  }

  /// "Remove from the backup now", for a file that is deleted in the
  /// backup: deletes its manifests and every piece of it that no version of
  /// any other file uses, at once rather than at the next [prune]. The log
  /// keeps its records (encrypted: that a file existed, its versions and
  /// their dates, not its name or content).
  ///
  /// Refused ([StateError]) while any version of the file is current,
  /// including a conflict copy. Like [prune], the log is verified and every
  /// other version's manifest still on the server is read first; if any
  /// can't be, nothing is deleted. Append-only accounts need [recovery].
  Future<({int versions, int piecesDeleted})> removeFile(
    String fileId, {
    SimpleKeyPair? recovery,
    int keyIndex = 0,
  }) async {
    final all = await history();
    final mine = all[fileId];
    if (mine == null) throw StateError(Tx.theBackupHasNeverHeldX(fileId));
    if (mine.any((v) => v.retired == null)) throw StateError(Tx.xIsStillCurrentInThe(fileId));
    final manifests = [
      for (final vs in all.values)
        for (final v in vs) v.manifestId,
    ];
    final gone = (await _withRetry(() => api.missing(manifests), () {})).toSet();
    final keep = <String>{};
    for (final MapEntry(key: file, value: vs) in all.entries) {
      if (file == fileId) continue;
      for (final v in vs) {
        if (!gone.contains(v.manifestId)) await _keepVersion(v.manifestId, keep);
      }
    }
    final doomed = <String>{};
    var versions = 0;
    for (final v in mine) {
      if (gone.contains(v.manifestId)) continue;
      versions++;
      await _keepVersion(v.manifestId, doomed);
    }
    doomed.removeAll(keep);
    final deleted = await _deleteIds(doomed.toList(), recovery, keyIndex);
    return (versions: versions, piecesDeleted: deleted);
  }

  /// A file's content, piece by piece, each verified (AEAD and name), and
  /// the whole-file MAC checked *before* the last piece is handed out, so a
  /// consumer that stops at the file's size never accepts a bad file.
  Stream<Uint8List> contentOf(Manifest m) async* {
    if (m.isSealed && codec.readers.isEmpty) throw SealedException(Tx.xIsSealedToAReader(m.file));
    final macSink = await Hmac.sha256().newMacSink(secretKey: SecretKeyData(keys.id));
    var total = 0;
    for (var i = 0; i < m.pieces.length; i++) {
      final (id, len) = m.pieces[i];
      final plain = await _fetchOpen(id);
      if (plain.length != len) throw IntegrityException('piece $id has wrong length');
      macSink.add(plain);
      total += plain.length;
      if (i == m.pieces.length - 1) {
        macSink.close();
        if (total != m.size || hex((await macSink.mac()).bytes) != m.mac) {
          throw IntegrityException('file ${m.file} failed its end-to-end check');
        }
      }
      yield plain;
    }
    if (m.pieces.isEmpty) {
      macSink.close();
      if (m.size != 0 || hex((await macSink.mac()).bytes) != m.mac) {
        throw IntegrityException('file ${m.file} failed its end-to-end check');
      }
    }
  }

  /// Restores the latest version of every live file into [out]. Verifies the
  /// log chains, every piece (AEAD + name), and every file's MAC.
  ///
  /// With [onError], a file that can't be restored (a missing piece, a
  /// failed check) is reported and skipped and the rest still come back;
  /// without it the first failure throws. Same-named files get " (2)" etc.
  /// A file that fails is never left half-written.
  Future<List<File>> restoreAll(
    Directory out, {
    void Function(String fileId, Object error)? onError,
    DateTime? asOf,
    Set<String> excludeDevices = const {},
  }) async {
    final live = await liveFiles(asOf: asOf, excludeDevices: excludeDevices);
    await out.create(recursive: true);
    final restored = <File>[];
    final used = <String>{};
    for (final op in live) {
      File? target;
      try {
        final m = await manifestOf(op.manifestId);
        final name = _uniqueName(_safeName(((await metaOf(m))['title'] as String?) ?? m.file), used, out);
        final finalFile = File('${out.path}${Platform.pathSeparator}$name');
        // Written beside its final name and renamed when verified, so a
        // failure (or a killed process) never truncates or removes a file
        // that was already there, e.g. from an earlier restore.
        final t = File('${finalFile.path}.part');
        target = t;
        final sink = await t.open(mode: FileMode.write);
        try {
          await for (final plain in contentOf(m)) {
            sink.writeFromSync(plain);
          }
        } finally {
          await sink.close();
        }
        restored.add(await t.rename(finalFile.path));
      } catch (e) {
        final t = target;
        if (t != null && await t.exists()) await t.delete();
        if (onError == null) rethrow;
        onError(op.fileId, e);
      }
    }
    return restored;
  }

  static String _uniqueName(String name, Set<String> used, Directory dir) {
    var candidate = name;
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    bool taken(String c) =>
        used.contains(c.toLowerCase()) ||
        File('${dir.path}${Platform.pathSeparator}$c').existsSync() ||
        File('${dir.path}${Platform.pathSeparator}$c.part').existsSync();
    for (var n = 2; taken(candidate); n++) {
      candidate = '$stem ($n)$ext';
    }
    used.add(candidate.toLowerCase());
    return candidate;
  }

  static String _safeName(String s) {
    final cleaned = s.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_').trim();
    return cleaned.isEmpty || cleaned == '.' || cleaned == '..' ? 'file' : cleaned;
  }
}

/// The plan in the journal no longer matches the item's content.
class _StalePlan implements Exception {}
