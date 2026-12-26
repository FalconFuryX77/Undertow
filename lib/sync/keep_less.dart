import '../models/vault_item.dart';
import '../vault/vault_index.dart';

/// "Keep on this phone": which full-size originals stay on the phone once
/// the backup is shown to hold them (see VaultSync's release pass).
enum KeepMode {
  /// Nothing is ever released (the default).
  everything,

  /// Items added within [KeepSettings.recentDays] stay full size; older
  /// ones may be released. With a size cap, recent ones too, oldest
  /// first, while the originals on the phone are over the cap.
  recent,

  /// Every item that may be released is.
  previewsOnly,

  /// Sealed mode only (docs/SEALED_DESIGN.md §2): every item that may be
  /// released is, and nothing readable of it stays: no copy, no title.
  nothing,
}

/// This vault's "Keep on this phone" setting, kept inside the vault
/// (extras `sync.keep`).
class KeepSettings {
  static const String key = 'sync.keep';

  /// When each item was last fetched back (extras `sync.keep.fetched`,
  /// id → ISO time): such an item stays full size for [fetchedDays].
  static const String fetchedKey = 'sync.keep.fetched';

  /// Items the phone could make no preview of, at that version (id →
  /// updatedAt, ISO), so the next pass doesn't try again.
  static const String noPreviewKey = 'sync.keep.noPreview';

  /// Released items another phone changed or deleted in the backup that
  /// were already reported (ids), so each is reported once.
  static const String reportedKey = 'sync.keep.reported';

  static const int recentDays = 30;
  static const int fetchedDays = 7;
  static const int minBytes = 1 << 20;

  final KeepMode mode;

  /// For [KeepMode.recent]: the most the originals on the phone may take
  /// before recent items are released too (null: no cap).
  final int? capBytes;

  /// In sealed mode "everything" is not offered (it would keep everything
  /// readable on the phone): it counts as [KeepMode.nothing].
  KeepSettings forSealed() =>
      mode == KeepMode.everything ? KeepSettings(mode: KeepMode.nothing, capBytes: capBytes, hold: hold) : this;

  /// Set when any backup alarm is raised; releasing stays off until the
  /// user chooses a setting again. Survives a lock (it is in the vault).
  final bool hold;

  const KeepSettings({this.mode = KeepMode.everything, this.capBytes, this.hold = false});

  static KeepSettings fromJson(Object? j) {
    if (j is! Map) return const KeepSettings();
    return KeepSettings(
      mode: KeepMode.values.firstWhere((m) => m.name == j['mode'], orElse: () => KeepMode.everything),
      capBytes: (j['cap'] as num?)?.toInt(),
      hold: j['hold'] == true,
    );
  }

  Map<String, dynamic> toJson() => {
        'mode': mode.name,
        if (capBytes != null) 'cap': capBytes,
        if (hold) 'hold': true,
      };

  /// Photos, videos and recordings: the kinds a preview can be made of.
  /// (Recordings are stored as documents; they go by their type here.)
  static bool isMedia(VaultItem item) {
    final m = item.mimeType.toLowerCase();
    return m.startsWith('image/') || m.startsWith('video/') || m.startsWith('audio/');
  }

  /// Whether [e] may ever be released: a photo, video or recording of at
  /// least [minBytes] whose original is on the phone, not a favourite, not
  /// fetched back within [fetchedDays], not one the phone could make no
  /// preview of. Never a note or a document.
  ///
  /// [sealed]: sealed mode. Then any file may be released, of any kind and
  /// size (documents too), with or without a preview; still never a note
  /// (its text lives in the index) or a favourite.
  static bool eligible(
    IndexEntry e, {
    required DateTime now,
    Map<String, dynamic> fetched = const {},
    Map<String, dynamic> noPreview = const {},
    int atLeast = minBytes,
    bool sealed = false,
  }) {
    if (e.fileKey == null || e.isReleased || !e.isFile) return false;
    if (sealed) return !e.item.isFavorite;
    if (!isMedia(e.item) || e.item.isFavorite || e.byteLength < atLeast) return false;
    final f = DateTime.tryParse(fetched[e.item.id] as String? ?? '');
    if (f != null && now.difference(f) < const Duration(days: fetchedDays)) return false;
    if (noPreview[e.item.id] == e.item.updatedAt.toIso8601String()) return false;
    return true;
  }

  /// Which of [entries] to release under this setting, oldest first.
  /// [isCandidate] says whether an entry may be released at all.
  List<IndexEntry> choose(List<IndexEntry> entries, bool Function(IndexEntry) isCandidate, {required DateTime now}) {
    if (mode == KeepMode.everything) return const [];
    final candidates = entries.where(isCandidate).toList()..sort((a, b) => a.item.createdAt.compareTo(b.item.createdAt));
    if (mode == KeepMode.previewsOnly || mode == KeepMode.nothing) return candidates;
    final cutoff = now.subtract(const Duration(days: recentDays));
    final out = [for (final e in candidates) if (e.item.createdAt.isBefore(cutoff)) e];
    final cap = capBytes;
    if (cap == null) return out;
    // Originals on the phone, less what is about to go.
    var onPhone = 0;
    for (final e in entries) {
      if (e.fileKey != null && e.isFile) onPhone += e.byteLength;
    }
    for (final e in out) {
      onPhone -= e.byteLength;
    }
    for (final e in candidates) {
      if (onPhone <= cap) break;
      if (out.contains(e)) continue;
      out.add(e);
      onPhone -= e.byteLength;
    }
    return out;
  }
}
