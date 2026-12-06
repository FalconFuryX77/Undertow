import 'dart:convert';
import 'dart:typed_data';

import '../models/vault_item.dart';

/// A contiguous run of container chunks: [start, start + length).
class Extent {
  final int start;
  final int length;
  const Extent(this.start, this.length);

  int get end => start + length;

  List<int> toJson() => [start, length];
  static Extent fromJson(dynamic j) =>
      Extent((j as List)[0] as int, j[1] as int);

  Iterable<int> get chunks sync* {
    for (var i = start; i < end; i++) {
      yield i;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is Extent && other.start == start && other.length == length;
  @override
  int get hashCode => Object.hash(start, length);
}

/// Merges an ascending list of chunk numbers into extents.
List<Extent> extentsFromChunks(List<int> sortedChunks) {
  if (sortedChunks.isEmpty) return const [];
  final out = <Extent>[];
  var start = sortedChunks.first;
  var prev = start;
  for (final c in sortedChunks.skip(1)) {
    if (c == prev + 1) {
      prev = c;
      continue;
    }
    out.add(Extent(start, prev - start + 1));
    start = c;
    prev = c;
  }
  out.add(Extent(start, prev - start + 1));
  return out;
}

/// What a released item keeps (see [IndexEntry.released]): which version
/// of it the backup holds, enough to fetch and check it by itself, and the
/// small copy kept on the phone in its place.
class ReleasedRecord {
  /// The backup's manifest for this version. Its name is a keyed hash of
  /// its content, so the server can't hand back another one under it.
  final String manifestId;

  /// The backup's version id of the item when it was released.
  final String version;

  /// HMAC-SHA256 of the whole original under the backup's identity key
  /// (hex), as in the manifest: what a fetched copy must match.
  final String mac;

  /// The original's length in bytes (also the entry's byteLength).
  final int size;

  /// The kept copy's own file key; null if nothing was kept. Its chunks
  /// are the entry's [IndexEntry.extents].
  final Uint8List? previewKey;
  final int previewLength;
  final String? previewMime;

  const ReleasedRecord({
    required this.manifestId,
    required this.version,
    required this.mac,
    required this.size,
    this.previewKey,
    this.previewLength = 0,
    this.previewMime,
  });

  /// The same record with the kept copy described.
  ReleasedRecord withPreview(Uint8List? key, int length, String? mime) => ReleasedRecord(
        manifestId: manifestId,
        version: version,
        mac: mac,
        size: size,
        previewKey: key,
        previewLength: length,
        previewMime: mime,
      );

  Map<String, dynamic> toJson() => {
        'm': manifestId,
        'v': version,
        'mac': mac,
        's': size,
        if (previewKey != null) 'pk': base64Encode(previewKey!),
        'pb': previewLength,
        if (previewMime != null) 'pt': previewMime,
      };

  static ReleasedRecord fromJson(Map<String, dynamic> j) => ReleasedRecord(
        manifestId: j['m'] as String,
        version: j['v'] as String,
        mac: j['mac'] as String,
        size: j['s'] as int,
        previewKey: j['pk'] == null ? null : base64Decode(j['pk'] as String),
        previewLength: (j['pb'] as int?) ?? 0,
        previewMime: j['pt'] as String?,
      );
}

/// One stored item: its metadata plus where its ciphertext lives.
class IndexEntry {
  VaultItem item;

  /// Per-file random key. Null for notes, which live inline in the index,
  /// and for released items, whose original is only in the backup.
  final Uint8List? fileKey;

  /// Where the content is: the original's chunks, or for a released item
  /// the kept copy's (so every version of the allocator, which counts
  /// these, keeps them safe).
  final List<Extent> extents;

  /// The original's length, also for a released item.
  final int byteLength;

  /// Set when the original was released from the phone (stored as `rl`).
  final ReleasedRecord? released;

  IndexEntry({
    required this.item,
    this.fileKey,
    this.extents = const [],
    this.byteLength = 0,
    this.released,
  });

  /// The same entry with its chunks elsewhere (the content is unchanged).
  IndexEntry movedTo(List<Extent> to) =>
      IndexEntry(item: item, fileKey: fileKey, extents: to, byteLength: byteLength, released: released);

  int get chunkCount => extents.fold(0, (a, e) => a + e.length);

  /// A note (or a key/secret): its text lives in [item] and it never had
  /// file data. Only [VaultSession.upsertItem] makes such entries, always
  /// with no key, no chunks and a length of 0.
  bool get isNote => fileKey == null && extents.isEmpty && byteLength == 0 && released == null;

  /// An item with file content. Normally it has its key; one that has none
  /// ([missingFileData]) must never be read as empty: backing it up that
  /// way would put an empty file on the server as its newest version.
  bool get isFile => !isNote;

  /// The original was released: only the backup holds it (see [released]).
  bool get isReleased => released != null;

  /// A file entry whose original can't be read here: released, or its key
  /// is gone (a damaged index).
  bool get missingFileData => isFile && fileKey == null;

  Map<String, dynamic> toJson() => {
    'i': item.toMap(),
    if (fileKey != null) 'k': base64Encode(fileKey!),
    'x': extents.map((e) => e.toJson()).toList(),
    'b': byteLength,
    if (released != null) 'rl': released!.toJson(),
  };

  static IndexEntry fromJson(Map<String, dynamic> j) => IndexEntry(
    item: VaultItem.fromMap(Map<String, dynamic>.from(j['i'] as Map)),
    fileKey: j['k'] == null ? null : base64Decode(j['k'] as String),
    extents: (j['x'] as List).map(Extent.fromJson).toList(),
    byteLength: j['b'] as int,
    released: j['rl'] == null ? null : ReleasedRecord.fromJson(Map<String, dynamic>.from(j['rl'] as Map)),
  );
}

/// A vault that this vault can unlock and manage (the real vault holds its
/// decoy's key so it never overwrites the decoy's data).
class LinkedVault {
  final int record;
  final Uint8List vaultKey;
  LinkedVault(this.record, this.vaultKey);

  Map<String, dynamic> toJson() => {'r': record, 'k': base64Encode(vaultKey)};
  static LinkedVault fromJson(Map<String, dynamic> j) =>
      LinkedVault(j['r'] as int, base64Decode(j['k'] as String));
}

/// The encrypted catalogue of one vault. Stored inside the container in
/// chunks only this vault's key can read.
///
/// Format 2 (since v3.0) has no notion of "real" or "decoy": every vault
/// stores the same fields and follows the same rules, and a vault that
/// hosts a decoy behaves differently only because it has one ([topDown]).
class VaultIndex {
  /// 2 now; 1 for indexes written before v3.0 (migrated when loaded).
  int version;

  /// Format 1 only: whether this was the real vault. Used once, to migrate.
  final bool? legacyRealVault;

  /// Whether this vault hosts a decoy. It then fills the container from the
  /// top down, leaving the bottom to its decoy; a vault without one fills
  /// from the bottom up, whether it was set up alone or as a decoy.
  bool get topDown => links.isNotEmpty;

  /// This vault allocates only below this chunk, or in space it grew itself
  /// ([grownFrom]): anything above may belong to a vault it can't see. Kept
  /// below that vault's data by the vault above, whenever it's open.
  int ceiling;

  /// If this vault had to grow the container, everything from here up is
  /// space it created and may use freely.
  int? grownFrom;

  /// Records (of the container's four) this vault may give a decoy of its
  /// own: the first holds the decoy, the rest go down to it. A vault set up
  /// alone gets all the free ones; a decoy, what's left. (How many a vault
  /// has says how deep it is in a chain of decoys; see THREAT_MODEL §6.)
  List<int> spares;

  final List<IndexEntry> entries;
  final List<LinkedVault> links;

  /// Small settings that belong to this vault and must stay encrypted with
  /// it, such as its sync account and upload journal. JSON values only.
  final Map<String, dynamic> extras;

  VaultIndex({
    required this.ceiling,
    this.grownFrom,
    List<int>? spares,
    List<IndexEntry>? entries,
    List<LinkedVault>? links,
    Map<String, dynamic>? extras,
    this.version = 2,
    this.legacyRealVault,
  }) : spares = spares ?? [],
       entries = entries ?? [],
       links = links ?? [],
       extras = extras ?? {};

  Uint8List encode() => Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'v': 2,
        'c': ceiling,
        if (grownFrom != null) 'g': grownFrom,
        's': spares,
        'e': entries.map((e) => e.toJson()).toList(),
        'l': links.map((l) => l.toJson()).toList(),
        if (extras.isNotEmpty) 'x': extras,
      }),
    ),
  );

  static VaultIndex decode(Uint8List bytes) {
    final j = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    final version = (j['v'] as int?) ?? 1;
    return VaultIndex(
      version: version,
      legacyRealVault: version == 1 ? j['t'] as bool? : null,
      ceiling: j['c'] as int,
      grownFrom: j['g'] as int?,
      spares: ((j['s'] as List?) ?? const []).cast<int>().toList(),
      entries: (j['e'] as List)
          .map((e) => IndexEntry.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList(),
      links: (j['l'] as List)
          .map((e) => LinkedVault.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList(),
      extras: j['x'] == null ? null : Map<String, dynamic>.from(j['x'] as Map),
    );
  }
}
