import 'dart:typed_data';

import 'package:sync_core/sync_core.dart';

import '../vault/vault_container.dart';

/// Sealed mode (docs/SEALED_DESIGN.md): this vault's backup is sealed to a
/// reader key held on a computer, so the phone can put material in but
/// can't read it back. The settings below live inside the vault.
class SealedSettings {
  /// `{"pub": hex, "fp": fingerprint, "since": ISO time, "startOver": true?}`:
  /// sealed to this reader key. `startOver` while the vault's account still
  /// holds what was backed up before (readable with this phone's keys):
  /// nothing is released until "Start over" moved it to a new account.
  static const String configKey = 'sync.sealed';

  /// A reader-key announcement found in the backup log, checked against
  /// the recovery public key, waiting for the owner: `{"on", "pub", "fp",
  /// "issued", "device"}`.
  static const String offerKey = 'sync.sealed.offer';

  /// The `issued` time of an offer the owner declined: not offered again.
  static const String declinedKey = 'sync.sealed.declined';

  /// Items released while sealed (ids): nothing readable of them is left
  /// on the phone, and nothing can bring them back here.
  static const String itemsKey = 'sync.sealed.items';

  /// What a sealed item is called on the phone once released.
  static const String placeholderTitle = 'Sealed item';

  static Map<String, dynamic>? config(VaultSession s) {
    final c = s.extras[configKey];
    return c is Map ? Map<String, dynamic>.from(c) : null;
  }

  static bool isOn(VaultSession s) => config(s) != null;

  /// The reader public key this vault seals to, or null.
  static Uint8List? readerKey(VaultSession s) {
    final pub = config(s)?['pub'];
    return pub is String ? unhex(pub) : null;
  }

  static String? fingerprint(VaultSession s) => config(s)?['fp'] as String?;

  /// Sealed, but the account still holds what was backed up before.
  static bool needsStartOver(VaultSession s) => config(s)?['startOver'] == true;

  static Map<String, dynamic>? offer(VaultSession s) {
    final o = s.extras[offerKey];
    return o is Map ? Map<String, dynamic>.from(o) : null;
  }

  static Set<String> sealedItems(VaultSession s) => {...((s.extras[itemsKey] as List?) ?? const []).cast<String>()};

  /// Whether [id] was released while sealed.
  static bool isSealedItem(VaultSession s, String id) => sealedItems(s).contains(id);
}
