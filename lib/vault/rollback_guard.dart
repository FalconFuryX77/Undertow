import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'crypto_primitives.dart';
import 'platform_keys.dart';

/// Notices when the container file has been replaced by an older copy of
/// itself (a "rollback"): someone restoring a copy they took earlier, to
/// undo a deletion, a PIN change or a removed decoy, or to watch what
/// changed.
///
/// Each vault records its latest commit number in a small state file next
/// to the container. On unlock, a vault whose commit number is lower than
/// the recorded one was rolled back. (Until its warning has been read, the
/// recorded number is kept ahead of it: see VaultService.)
///
/// The state file says nothing on its own: it is sealed under a key derived
/// through this phone's hardware keystore (so a copy of it taken off the
/// phone can't be read), it is rewritten whole with a fresh nonce each time,
/// and it always holds four slots, one per container record, unused ones
/// random. Each slot is readable only with its vault's key: its commit
/// number is masked with that key, so even opened with the phone's key the
/// file doesn't show which slots are in use, or how many.
///
/// It can't tell anything apart that happened on another phone or after the
/// app was reinstalled (the state file is gone), and someone who controls
/// the running phone can roll both files back together.
class RollbackGuard {
  final File file;
  final DeviceBinding binding;
  RollbackGuard(this.file, this.binding);

  static const int slots = 4;
  static const int slotLen = 32; // u64 generation + 24-byte tag
  static final List<int> _aad = utf8.encode('sv/rollback-state');

  Future<Uint8List> _key() => binding.bind(Uint8List.fromList(utf8.encode('sv/rollback-state-key')));

  Future<List<Uint8List>> _read(Uint8List key) async {
    Uint8List? plain;
    try {
      if (await file.exists()) plain = await CryptoPrimitives.tryOpen(key, await file.readAsBytes(), _aad);
    } catch (_) {
      plain = null;
    }
    if (plain == null || plain.length != slots * slotLen) {
      return [for (var i = 0; i < slots; i++) CryptoPrimitives.randomBytes(slotLen)];
    }
    return [for (var i = 0; i < slots; i++) Uint8List.fromList(plain.sublist(i * slotLen, (i + 1) * slotLen))];
  }

  Future<void> _write(Uint8List key, List<Uint8List> s) async {
    final plain = Uint8List(slots * slotLen);
    for (var i = 0; i < slots; i++) {
      plain.setRange(i * slotLen, (i + 1) * slotLen, s[i]);
    }
    final sealed = await CryptoPrimitives.seal(key, plain, _aad);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsBytes(sealed, flush: true);
    await tmp.rename(file.path);
  }

  /// Format 1 kept each slot's commit number in the clear inside the sealed
  /// file. The file's key needs no PIN, so anyone able to use the phone's
  /// keystore could open it and count the slots holding small numbers: the
  /// number of vaults. Still read, and replaced at the vault's next commit.
  static Future<Uint8List> _tagV1(Uint8List vaultKey, int gen) async {
    final g = ByteData(8)..setUint64(0, gen);
    final mac = await CryptoPrimitives.hmacSha256(vaultKey, [...utf8.encode('rb'), ...g.buffer.asUint8List()]);
    return Uint8List.sublistView(mac, 0, slotLen - 8);
  }

  /// Format 2: the commit number is hidden under a mask only the vault's key
  /// gives, so a used slot is as random-looking as an unused one.
  static Future<Uint8List> _mask(Uint8List vaultKey) async =>
      Uint8List.sublistView(await CryptoPrimitives.hmacSha256(vaultKey, utf8.encode('rb2/mask')), 0, 8);

  static Future<Uint8List> _tag(Uint8List vaultKey, int gen) async {
    final g = ByteData(8)..setUint64(0, gen);
    final mac = await CryptoPrimitives.hmacSha256(vaultKey, [...utf8.encode('rb2/tag'), ...g.buffer.asUint8List()]);
    return Uint8List.sublistView(mac, 0, slotLen - 8);
  }

  static bool _same(Uint8List tag, Uint8List slot) {
    var d = 0;
    for (var i = 0; i < tag.length; i++) {
      d |= tag[i] ^ slot[8 + i];
    }
    return d == 0;
  }

  /// The commit number last recorded for the vault in [record] with
  /// [vaultKey] (its rollback key), or null if there's none.
  Future<int?> recorded(int record, Uint8List vaultKey) async {
    final key = await _key();
    try {
      final slot = (await _read(key))[record];
      final mask = await _mask(vaultKey);
      final hidden = Uint8List(8);
      for (var i = 0; i < 8; i++) {
        hidden[i] = slot[i] ^ mask[i];
      }
      final gen = ByteData.sublistView(hidden).getUint64(0);
      if (_same(await _tag(vaultKey, gen), slot)) return gen;
      final plain = ByteData.sublistView(slot, 0, 8).getUint64(0);
      if (_same(await _tagV1(vaultKey, plain), slot)) return plain;
      return null;
    } finally {
      CryptoPrimitives.wipe(key);
    }
  }

  /// Records [gen] as the vault's latest commit number.
  Future<void> record(int record, Uint8List vaultKey, int gen) async {
    final key = await _key();
    try {
      final s = await _read(key);
      final slot = Uint8List(slotLen);
      ByteData.sublistView(slot, 0, 8).setUint64(0, gen);
      final mask = await _mask(vaultKey);
      for (var i = 0; i < 8; i++) {
        slot[i] ^= mask[i];
      }
      slot.setRange(8, slotLen, await _tag(vaultKey, gen));
      s[record] = slot;
      await _write(key, s);
    } finally {
      CryptoPrimitives.wipe(key);
    }
  }

  /// Format 1's slot for [gen] (tests of the upgrade path only).
  static Future<Uint8List> debugSlotV1(Uint8List vaultKey, int gen) async {
    final slot = Uint8List(slotLen);
    ByteData.sublistView(slot, 0, 8).setUint64(0, gen);
    slot.setRange(8, slotLen, await _tagV1(vaultKey, gen));
    return slot;
  }

  /// The four slots as stored, opened with the phone's key alone: what
  /// someone with the phone but no PIN can see (tests).
  Future<List<Uint8List>> debugSlots() async {
    final key = await _key();
    try {
      return await _read(key);
    } finally {
      CryptoPrimitives.wipe(key);
    }
  }

  /// Overwrites one slot as it is (tests of the upgrade path only).
  Future<void> debugPutSlot(int record, Uint8List slot) async {
    final key = await _key();
    try {
      final s = await _read(key);
      s[record] = slot;
      await _write(key, s);
    } finally {
      CryptoPrimitives.wipe(key);
    }
  }
}
