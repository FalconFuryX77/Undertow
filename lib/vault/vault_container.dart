import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show Hmac, SecretKeyData, Sha256;

import '../models/vault_item.dart';
import 'bulk_crypto.dart';
import 'crypto_primitives.dart';
import 'phone_full.dart';
import 'pin_policy.dart';
import 'platform_keys.dart';
import 'shells/piece_io.dart';
import 'shells/piece_sizes.dart';
import 'shells/piece_store.dart';
import 'shells/piece_table.dart';
import 'vault_index.dart';
import 'vault_room.dart';

export 'phone_full.dart' show PhoneFullException, phoneIsFull;
export 'pin_policy.dart' show PinTooShortException;
export 'shells/piece_store.dart' show NeedsMoreShellsException, ShellsMissingException, PieceInfo, MoveSpreadVaultException;
export 'vault_room.dart' show VaultRoom;

/// On-disk layout of the vault container.
///
/// The whole vault — every vault, real and decoy — lives in ONE fixed-format
/// file made of 64 KiB chunks. Every byte of it is either AES-GCM ciphertext
/// or random filler, and there are no plaintext markers, so:
///   * the file size says nothing about how much is stored (space is
///     pre-allocated and grows only in large random-filled steps);
///   * there is no way to tell how many of the 4 key-slot records are in use,
///     so a decoy vault cannot be shown to have a hidden sibling.
///
/// Chunk 0 is the header: a 32-byte KDF salt, then [recordCount] records of
/// [recordSize] bytes. Each record holds:
///   * a PIN slot      – vault key sealed under the PIN-derived key
///   * superblocks A/B – where the vault's encrypted index lives (two copies
///                       with a generation counter, so a crash mid-write
///                       never loses the index)
/// Unused records, slots and chunks are random bytes.
class ContainerLayout {
  ContainerLayout._();

  static const int chunkSize = 64 * 1024;
  static const int sealOverhead =
      CryptoPrimitives.nonceLen + CryptoPrimitives.tagLen;
  static const int chunkPayload = chunkSize - sealOverhead;

  static const int saltLen = 32;
  static const int recordCount = 4;
  static const int recordsOffset = 64;
  static const int recordSize = 8192;

  static const int pinSlotOffset = 0;
  static const int pinSlotLen = CryptoPrimitives.keyLen + sealOverhead; // 60

  // Bytes 64–219 of each record held a gesture/biometric slot in an earlier
  // format. Bytes 64–123 now hold the duress slot; the rest stay filler.

  /// The duress slot: this vault's own key sealed under the duress PIN's
  /// key. Random bytes unless a duress PIN is set.
  static const int duressSlotOffset = 64;
  static const int duressSlotLen = pinSlotLen;

  /// Where a PIN slot is written first, before it replaces the one at
  /// [pinSlotOffset], so a crash during either write leaves one whole slot.
  /// Random bytes otherwise (it is overwritten once the real slot is in).
  static const int pendingPinSlotOffset = 128;

  /// The hardware-cost slot, in header chunk 0 after the records:
  /// `seal(K_hw, [1, rounds u32 BE, 0…], aad="sv/hw-slot")` with K_hw from one
  /// hardware HMAC (see VaultSession). Random in a container last written
  /// before v3.4. Says nothing about how many vaults there are.
  static const int hwSlotOffset = 0x8040;
  static const int hwSlotPlain = 64;
  static const int hwSlotLen = hwSlotPlain + sealOverhead; // 92

  static const int superPlainLen = 2048;
  static const int superSlotLen = superPlainLen + sealOverhead; // 2076
  static const List<int> superOffsets = [256, 256 + superSlotLen];

  static int recordOffset(int r) => recordsOffset + r * recordSize;
  static int chunkOffset(int c) => c * chunkSize;

  /// Where a copy made to move the container to another install carries its
  /// transfer slot: inside header chunk 0's random tail, so the copy looks
  /// like any container. Never written in the container itself.
  static const int transferSlotOffset = 0x9000;
  static const int transferSlotPlain = 2048;
  static const int transferSlotLen = transferSlotPlain + sealOverhead;

  /// Default pre-allocation: 256 MiB, and grow in 256 MiB steps.
  static const int defaultInitialChunks = 4096;
  static const int defaultGrowChunks = 4096;
}

/// The duress PIN was typed at the lock screen (Stage 4d): nothing opens,
/// and the caller erases everything on the phone (see VaultService).
class DuressPinEntered implements Exception {
  const DuressPinEntered();
  @override
  String toString() => Tx.duresspinentered;
}

class CredentialInUseException implements Exception {
  @override
  String toString() => Tx.thatPinIsAlreadyUsedBy;
}

class NoFreeRecordException implements Exception {}

class VaultCorruptedException implements Exception {
  final String message;
  VaultCorruptedException(this.message);
  @override
  String toString() => Tx.vaultcorruptedexceptionX(message);
}

/// An item was read as a file but has no file data here: a note, or a file
/// entry whose key is missing ([IndexEntry.missingFileData]). Thrown
/// instead of returning nothing, so its content is never taken as empty
/// (and backed up, or exported, as an empty file).
class NoFileDataException implements Exception {
  final String itemId;
  NoFileDataException(this.itemId);
  @override
  String toString() => 'NoFileDataException: item $itemId has no file data on this phone';
}

/// [VaultSession.release] was refused: the session must not give anything
/// up (see there).
class ReleaseRefusedException implements Exception {
  final String reason;
  ReleaseRefusedException(this.reason);
  @override
  String toString() => 'ReleaseRefusedException: $reason';
}

/// The small copy a released item keeps (see [VaultSession.release]):
/// [length] bytes from [read], which is asked for at most the number of
/// bytes given and returns at least one, in order.
class KeptCopy {
  final int length;
  final String mime;
  final Future<Uint8List> Function(int max) read;
  const KeptCopy(this.length, this.mime, this.read);

  /// A copy already in memory.
  factory KeptCopy.bytes(Uint8List data, String mime) {
    var at = 0;
    return KeptCopy(data.length, mime, (n) async {
      final end = min(data.length, at + n);
      final out = Uint8List.sublistView(data, at, end);
      at = end;
      return out;
    });
  }
}

/// Dependencies shared by the container and its sessions.
class VaultCrypto {
  final DeviceBinding binding;
  final KdfParams pinParams;

  /// The container grows by whole steps of so many chunks, so that its size
  /// says nothing about the import behind it.
  final int growChunks;

  /// Where the phone, or the storage pieces, have too little for that: by
  /// half steps, quarter steps, and so on, down to this. A file isn't
  /// refused while there is room for it.
  int get leastGrowChunks => max(1, growChunks ~/ 16);

  /// Batched chunk sealing/opening and random fill (native on Android).
  final BulkCrypto bulk;

  /// The shortest PIN the container accepts for a new PIN (the vault's, a
  /// decoy's, the duress PIN, PINs set when moving a vault in). The app
  /// uses [PinPolicy.minLength]; tests that use shorter PINs lower it
  /// explicitly.
  final int minPinLength;

  /// The longest new PIN the container accepts ([PinPolicy.maxNewLength]
  /// in the app; tests raise it to make vaults with the longer PINs earlier
  /// versions allowed, which keep working).
  final int maxPinLength;

  /// Tests only: write PIN slots the way v3.3 and v3.4 did (one hardware
  /// HMAC, no hardware-cost slot), and read them only that way, to build
  /// containers like the ones those versions left on phones.
  final bool legacyWrites;

  /// Storage shells (Stage 4e, docs/SHELLS_DESIGN.md): where they come
  /// from (null: none on this platform), and how large pieces may be.
  final ShellHost? shells;
  final PieceSizes pieceSizes;

  /// The phone's free storage, in bytes (null: not known). The container
  /// doesn't grow without enough of it.
  final Future<int?> Function()? phoneFree;

  VaultCrypto({
    required this.binding,
    BulkCrypto? bulk,
    this.pinParams = KdfParams.pin,
    this.growChunks = ContainerLayout.defaultGrowChunks,
    this.minPinLength = PinPolicy.minLength,
    this.maxPinLength = PinPolicy.maxNewLength,
    this.legacyWrites = false,
    this.shells,
    this.phoneFree,
    PieceSizes? pieceSizes,
  })  : bulk = bulk ?? defaultBulkCrypto(),
        pieceSizes = pieceSizes ?? PieceSizes.production;

  /// The keys a PIN can open slots with. [pin] is read, not kept or wiped
  /// (the caller wipes it). [rounds] is the container's hardware cost, or
  /// null if it has none yet (a container last written before v3.4).
  ///
  /// The PIN goes into Argon2id as `"p:" ‖ PIN` (UTF-8), as it always has,
  /// so existing PINs give the same keys. Before v3.4 the app normalised
  /// the PIN text (Unicode NFC) first; PINs now come from the app's own
  /// keypad, which types only ASCII, which NFC never changes.
  Future<PinKeys> derive(Uint8List pin, Uint8List salt, int? rounds) async {
    final secret = Uint8List(2 + pin.length)
      ..[0] = 0x70 // 'p'
      ..[1] = 0x3a // ':'
      ..setRange(2, 2 + pin.length, pin);
    // argon2id wipes [secret].
    final stretched = await CryptoPrimitives.argon2id(secret, salt, pinParams);
    final keys = PinKeys._(this, stretched, Uint8List.fromList(salt));
    try {
      final bound = await binding.bind(stretched);
      keys.legacy = await CryptoPrimitives.hkdf(bound, salt: salt, info: 'sv/pin-kek');
      CryptoPrimitives.wipe(bound);
      if (rounds != null && !legacyWrites) await keys._withRounds(rounds);
      return keys;
    } catch (_) {
      keys.wipe();
      rethrow;
    }
  }

  /// [keepLong]: a PIN carried over (moving a vault in), which may be as
  /// long as it was (see [PinPolicy.maxNewLength]).
  void checkNewPin(Uint8List pin, {bool keepLong = false}) {
    if (pin.length < minPinLength) throw PinTooShortException(minPinLength);
    if (!keepLong && pin.length > maxPinLength) throw PinTooLongException(maxPinLength);
  }
}

/// What one PIN derives: the slot keys it can open, and (until [wipe]) the
/// Argon2id output, so the current key can still be made once the
/// container has a hardware cost.
class PinKeys {
  final VaultCrypto _crypto;
  final Uint8List _stretched;
  final Uint8List _salt;

  /// `HKDF(HMAC_db0(Argon2id(PIN)))`: PIN slots written before v3.4.
  late final Uint8List legacy;

  /// `HKDF(chain_db1(Argon2id(PIN), rounds))`: PIN slots written since.
  Uint8List? current;

  PinKeys._(this._crypto, this._stretched, this._salt);

  Future<Uint8List> _withRounds(int rounds) async {
    final c = current;
    if (c != null) return c;
    final chained = await _crypto.binding.chain(_stretched, rounds);
    try {
      return current = await CryptoPrimitives.hkdf(chained, salt: _salt, info: 'sv/pin-kek/2');
    } finally {
      CryptoPrimitives.wipe(chained);
    }
  }

  /// Every key to try, the current one first.
  List<Uint8List> get all => [?current, legacy];

  void wipe() {
    CryptoPrimitives.wipe(_stretched);
    CryptoPrimitives.wipe(_salt);
    try {
      CryptoPrimitives.wipe(legacy);
    } catch (_) {} // never set: derive failed
    CryptoPrimitives.wipe(current);
  }
}

/// A PIN slot that opened: which record, the vault key, and whether it
/// needs writing again (it was under the pre-v3.4 key, or found only in
/// the record's pending position after an interrupted write).
typedef _PinHit = ({int record, Uint8List vk, bool rewrite});

/// Every record but [record], in random order.
List<int> _otherRecords(int record) => [
      for (var r = 0; r < ContainerLayout.recordCount; r++)
        if (r != record) r,
    ]..shuffle(Random.secure());

List<int> _aadPin(int r) => [1, r];
List<int> _aadDuress(int r) => [2, r];
List<int> _aadSuper(int r, int slot) => [3, r, slot];
List<int> _aadIndex(int gen, int seq, bool last) {
  final b = ByteData(14)
    ..setUint8(0, 4)
    ..setUint64(1, gen)
    ..setUint32(9, seq)
    ..setUint8(13, last ? 1 : 0);
  return b.buffer.asUint8List();
}

List<int> _aadFile(String id, int seq, bool last) {
  final b = ByteData(5)
    ..setUint32(0, seq)
    ..setUint8(4, last ? 1 : 0);
  return [5, ...utf8.encode(id), 0, ...b.buffer.asUint8List()];
}

/// The kept copy of a released item: its own type byte, so a chunk of it
/// can never pass as a chunk of the original (or of any file), and the
/// reverse, whatever the keys.
List<int> _aadPreview(String id, int seq, bool last) => [6, ..._aadFile(id, seq, last).skip(1)];

/// One stored content being read: an item's original, or its kept copy.
typedef _Content = ({String id, Uint8List key, int length, int n, bool preview});

/// Where [VaultSession.exportTo] writes a decrypted copy: a file, or a
/// document the user picked (Android's storage access framework).
abstract class ExportSink {
  Future<void> open();
  Future<void> write(Uint8List bytes);

  /// The copy is complete.
  Future<void> close();

  /// The copy failed or was stopped: remove whatever was written.
  Future<void> discard();
}

class FileExportSink implements ExportSink {
  final File file;
  RandomAccessFile? _out;
  FileExportSink(this.file);

  @override
  Future<void> open() async => _out = await file.open(mode: FileMode.write);

  // Synchronous writes for the same reason as the container IO: one cheap
  // call per chunk instead of an event-loop round trip per chunk.
  @override
  Future<void> write(Uint8List bytes) async => _out!.writeFromSync(bytes);

  @override
  Future<void> close() async {
    final o = _out;
    _out = null;
    if (o == null) return;
    await o.flush();
    await o.close();
  }

  @override
  Future<void> discard() async {
    final o = _out;
    _out = null;
    try {
      await o?.close();
    } catch (_) {}
    if (await file.exists()) await file.delete();
  }
}

/// Entry point: create a container, or unlock one with a PIN.
class VaultContainer {
  final File file;
  final VaultCrypto crypto;

  VaultContainer(this.file, this.crypto);

  Future<bool> exists() => file.exists();

  // ─── Moving to another install ──────────────────────────────────

  static const String _transferInfo = 'sv/transfer';

  static Future<Uint8List> _transferKey(Uint8List code, Uint8List salt) =>
      CryptoPrimitives.hkdf(code, salt: salt, info: _transferInfo);

  /// Reads the vaults (record, key) from the transfer slot of a copy made
  /// by [VaultSession.exportForTransfer]. Throws if [code] doesn't fit.
  static Future<List<(int, Uint8List)>> _readTransfer(RandomAccessFile raf, Uint8List code) async =>
      (await _readTransferAll(raf, code)).$1;

  /// The transfer slot: the vaults, and (Stage 4e) the parts of a copy made
  /// in parts, if it was.
  static Future<(List<(int, Uint8List)>, MoveParts?)> _readTransferAll(RandomAccessFile raf, Uint8List code) async {
    final salt = _readAt(raf, 0, ContainerLayout.saltLen);
    final key = await _transferKey(code, salt);
    try {
      final sealed = _readAt(raf, ContainerLayout.transferSlotOffset, ContainerLayout.transferSlotLen);
      final plain = await CryptoPrimitives.tryOpen(key, sealed, utf8.encode(_transferInfo));
      if (plain == null) throw FormatException(Tx.thatTransferCodeDoesNotOpen);
      final len = (plain[0] << 8) | plain[1];
      final j = jsonDecode(utf8.decode(plain.sublist(2, 2 + len))) as Map<String, dynamic>;
      CryptoPrimitives.wipe(plain);
      final parts = j['p'];
      return (
        [
          for (final v in (j[Tx.vaults] as List).cast<Map<String, dynamic>>())
            (v['r'] as int, Uint8List.fromList(base64Decode(v['k'] as String))),
        ],
        parts is Map ? MoveParts.fromJson(parts.cast<String, dynamic>()) : null,
      );
    } finally {
      CryptoPrimitives.wipe(key);
    }
  }

  /// How many vaults a moved copy holds (the first is the one it was moved
  /// from, the rest its decoy), or throws if [code] doesn't fit.
  static Future<int> transferVaultCount(File copy, Uint8List code) async {
    final raf = await copy.open();
    try {
      final vaults = await _readTransfer(raf, code);
      for (final (_, vk) in vaults) {
        CryptoPrimitives.wipe(vk);
      }
      return vaults.length;
    } finally {
      await raf.close();
    }
  }

  /// What a moved copy holds: how many vaults, and (Stage 4e) its parts if
  /// it came in parts (null: one file, as always). Throws if [code] doesn't
  /// fit. Reads only the copy's first part.
  static Future<({int vaults, MoveParts? parts})> transferInfo(File copy, Uint8List code) async {
    final raf = await copy.open();
    try {
      final (vaults, parts) = await _readTransferAll(raf, code);
      for (final (_, vk) in vaults) {
        CryptoPrimitives.wipe(vk);
      }
      return (vaults: vaults.length, parts: parts);
    } finally {
      await raf.close();
    }
  }

  /// How many storage shells this phone needs to take in [parts]: two for
  /// parity and enough data shells of this phone's fill for what follows
  /// the first part. 0 for a copy whose data all fits in the first part.
  static int shellsNeededFor(MoveParts parts, VaultCrypto crypto) {
    final rest = parts.length - parts.mainEnd;
    if (rest <= 0 && parts.count == 1) return 0;
    final fill = crypto.pieceSizes.fill;
    return 2 + max(1, (rest + fill - 1) ~/ fill);
  }

  /// Stage 4e: finishes moving a copy that came in parts (a vault spread
  /// over storage shells on the other phone). [copy] is the first part,
  /// already copied in. Before anything is written: the PINs are checked,
  /// and this phone must have the storage shells [shellsNeededFor] says
  /// (else [NeedsMoreShellsException], nothing changed). Then the copy gets
  /// a piece table of this phone's, each further part is fetched with
  /// [fetchPart] (a local file, deleted here once taken in), checked
  /// against its length and hash in the transfer slot and written through
  /// the piece layer, and the move is finished as for one file. Until the
  /// copy becomes [destination] at the very end, this phone has no vault:
  /// a failure or a kill leaves it as it was (the shells taken may hold
  /// random-looking bytes, and are emptied when taken again).
  static Future<void> completePartsTransfer(
    File copy,
    File destination,
    VaultCrypto crypto,
    Uint8List code,
    List<Uint8List> pins,
    Future<File> Function(int index, int count) fetchPart, {
    void Function(double progress)? onProgress,
  }) async {
    final info = await transferInfo(copy, code);
    final parts = info.parts ?? (throw ArgumentError('not a copy in parts'));
    _checkPins(crypto, pins, info.vaults);
    final host = crypto.shells ?? (throw StateError('no storage pieces on this phone'));
    final needed = shellsNeededFor(parts, crypto);
    final installed = await host.installed();
    if (installed.length < needed) throw NeedsMoreShellsException(needed - installed.length);
    final (_, firstEnd) = parts.rangeOf(0);
    if (firstEnd > crypto.pieceSizes.cap) throw StateError('the first part is larger than this phone allows');
    if (await copy.length() != firstEnd) throw const FormatException('the first part is incomplete');
    final session = await VaultContainer(copy, crypto)._openSession(pieces: false);
    try {
      // The sending install's piece table goes first: random bytes, as in
      // a container that never had one.
      await session._fillRandom(PieceTable.slotOffsets[0], PieceTable.slotOffsets[1] + PieceTable.slotLen - PieceTable.slotOffsets[0]);
      await session._raf.flush();
      if (needed > 0) {
        final key = session._mapKey ?? (throw StateError('the hardware key is not available'));
        session._raf = await PieceStore.create(
          session._raf,
          key,
          host,
          crypto.pieceSizes,
          mainCapacity: parts.mainEnd - PieceStore.header,
          p: installed[0],
          q: installed[1],
          data: installed.sublist(2, needed),
        );
      }
      final total = parts.length;
      for (var k = 1; k < parts.count; k++) {
        final f = await fetchPart(k, parts.count);
        try {
          final (from, to) = parts.rangeOf(k);
          if (await f.length() != to - from) throw FormatException('part ${k + 1} has the wrong length');
          final raf = await f.open();
          final sink = Sha256().newHashSink();
          try {
            for (var at = from; at < to; at += _moveBlock) {
              final n = min(_moveBlock, to - at);
              final bytes = _readAt(raf, at - from, n);
              sink.add(bytes);
              session._writeAt(at, bytes);
              onProgress?.call(at / total);
            }
          } finally {
            await raf.close();
          }
          sink.close();
          if (_hex((await sink.hash()).bytes) != parts.hashes[k - 1]) {
            throw FormatException('part ${k + 1} is not the part made with this copy');
          }
          await session._raf.flush();
        } finally {
          try {
            await f.delete();
          } catch (_) {}
        }
      }
      await _finishTransfer(session, code, pins);
    } finally {
      await session.close();
    }
    await destination.parent.create(recursive: true);
    await copy.rename(destination.path);
  }

  static const int _moveBlock = 1024 * 1024;

  static String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  static void _checkPins(VaultCrypto crypto, List<Uint8List> pins, int vaults) {
    if (pins.length != vaults) throw ArgumentError(Tx.onePinPerVault);
    for (final pin in pins) {
      crypto.checkNewPin(pin, keepLong: true);
    }
    for (var i = 0; i < pins.length; i++) {
      for (var j = i + 1; j < pins.length; j++) {
        if (samePin(pins[i], pins[j])) throw CredentialInUseException();
      }
    }
  }

  /// Finishes moving a copy onto this install: each vault's PIN slot is
  /// written again under [pins] (in the order [transferVaultCount] counts
  /// them) and this phone's hardware binding, the transfer slot is erased,
  /// and the copy becomes [destination]. The contents are untouched.
  static Future<void> completeTransfer(
    File copy,
    File destination,
    VaultCrypto crypto,
    Uint8List code,
    List<Uint8List> pins,
  ) async {
    final session = await VaultContainer(copy, crypto)._openSession(pieces: false);
    try {
      // A copy in parts needs completePartsTransfer.
      if ((await _readTransferAll(session._raf, code)).$2 != null) throw ArgumentError('a copy in parts');
      await _finishTransfer(session, code, pins);
    } finally {
      await session.close();
    }
    await destination.parent.create(recursive: true);
    await copy.rename(destination.path);
  }

  /// The common end of both moves: the vaults' keys checked, new PIN
  /// slots, the transfer slot erased, the duress PINs cleared.
  static Future<void> _finishTransfer(VaultSession session, Uint8List code, List<Uint8List> pins) async {
    final crypto = session._crypto;
    {
      final vaults = await _readTransfer(session._raf, code);
      _checkPins(crypto, pins, vaults.length);
      for (var i = 0; i < vaults.length; i++) {
        final (record, vk) = vaults[i];
        // The keys must really open their vaults before anything is written.
        await session._loadVault(record, vk, depth: 0);
      }
      // The first vault listed is the one that was moved (the rest are its
      // decoys): it opens at the end.
      final (rootRecord, rootKey) = (vaults.first.$1, Uint8List.fromList(vaults.first.$2));
      // The copy's hardware-cost slot was written on the old phone and can't
      // be read here: this phone measures its own before any PIN is set.
      for (var i = 0; i < vaults.length; i++) {
        final (record, vk) = vaults[i];
        final keys = await session._derive(pins[i]);
        try {
          await session._writePinSlot(record, await session._writeKey(keys), vk);
        } finally {
          keys.wipe();
          CryptoPrimitives.wipe(vk);
        }
      }
      await session._fillRandom(ContainerLayout.transferSlotOffset, ContainerLayout.transferSlotLen);
      await session._raf.flush();
      // A duress PIN was bound to the old phone like the PINs: it can't work
      // here, so it goes (and can be set again).
      {
        await session._loadRoot(rootRecord, rootKey);
        await session._locked(() async {
          for (final v in session._live.selfAndDescendants.toList()) {
            if (v.index.extras[VaultSession.duressKey] != true) continue;
            await session._clearDuressSlot(v);
            if (identical(v, session._root)) {
              await session._commit(v);
            } else {
              await session._writeIndex(v);
            }
          }
        });
      }
    }
  }

  /// Creates a fresh container with a single (real) vault protected by [pin].
  /// Every byte is random until something is written.
  static Future<VaultSession> create(
    File file,
    VaultCrypto crypto, {
    required Uint8List pin,
    int initialChunks = ContainerLayout.defaultInitialChunks,
    void Function(double progress)? onProgress,
  }) async {
    if (initialChunks < 2) {
      throw ArgumentError('container needs at least 2 chunks');
    }
    crypto.checkNewPin(pin);
    await file.parent.create(recursive: true);
    // Built under a temporary name and moved into place only when complete:
    // the app treats an existing container as "set up", and one cut off
    // half-way (before its PIN slot or first index) could never be opened.
    final tmp = File('${file.path}.tmp');
    final raf = await tmp.open(mode: FileMode.write);
    try {
      await crypto.bulk.fillRandom(
        raf,
        tmp,
        0,
        initialChunks * ContainerLayout.chunkSize,
        onProgress: onProgress,
      );
      await raf.flush();
    } finally {
      await raf.close();
    }

    final record = Random.secure().nextInt(ContainerLayout.recordCount);
    final vk = CryptoPrimitives.randomBytes(CryptoPrimitives.keyLen);
    final building = await VaultContainer(tmp, crypto)._openSession();
    try {
      // Measures this phone's hardware and writes the hardware-cost slot
      // first, then the PIN slot under the key that depends on it.
      final keys = await building._derive(pin);
      try {
        await building._writePinSlot(record, await building._writeKey(keys), vk);
      } finally {
        keys.wipe();
      }
      // Set up alone: every other record is its own to give to decoys.
      final root = await _OpenVault.fresh(
        record,
        Uint8List.fromList(vk),
        VaultIndex(ceiling: initialChunks, spares: _otherRecords(record)),
      );
      building._root = root;
      await building._writeIndex(root);
    } catch (_) {
      await building.close();
      try {
        await tmp.delete();
      } catch (_) {}
      CryptoPrimitives.wipe(vk);
      rethrow;
    }
    await building.close();
    await tmp.rename(file.path);

    // Reopen the finished file with the keys we already have (no second
    // PIN derivation).
    final session = await VaultContainer(file, crypto)._openSession();
    try {
      await session._loadRoot(record, vk);
      return session;
    } catch (_) {
      await session.close();
      rethrow;
    }
  }

  /// Tries the PIN against every record. Returns null if it matches none.
  ///
  /// [onNoMatch] then gets the PIN's stop tag ([VaultSession.stopTag]), so
  /// the caller can check it against the locked-upload stop code without
  /// another key derivation.
  ///
  /// Every guess costs the same: one Argon2id, the container's full chain
  /// of hardware HMACs (once it has a hardware cost) and one single
  /// hardware HMAC, then every PIN slot and every duress slot of every
  /// record tried with both keys, whatever opened (Stage 4d: before, a PIN
  /// that opened a vault skipped the duress slots).
  ///
  /// A duress PIN (Stage 4d) opens nothing: [DuressPinEntered] is thrown,
  /// and the caller erases everything on the phone. Before, it destroyed
  /// the vault that set it and opened that vault's decoy.
  ///
  /// A PIN slot written before v3.4 (one hardware HMAC) is written again
  /// under the current key once it has opened: the container gets its
  /// hardware cost first (measured now), then the slot is replaced, each
  /// step flushed before the next, so a crash at any point leaves a slot
  /// that opens. [pin] is not wiped here (the caller does).
  Future<VaultSession?> unlockWithPin(Uint8List pin, {Future<void> Function(Uint8List stopTag)? onNoMatch}) async {
    final session = await _openSession();
    try {
      final keys = await session._derive(pin);
      try {
        final hit = await session._lookUp(keys, onNoMatch);
        if (hit == null) {
          await session.close();
          return null;
        }
        if (hit.rewrite && !crypto.legacyWrites && session._hwUnknown == null) {
          try {
            await session._writePinSlot(hit.record, await session._writeKey(keys), hit.vk);
            session.pinSlotRewritten = true;
          } on Exception {
            // The upgrade couldn't be done now (the keystore refused, the
            // disk is full): every step so far left a slot that opens, so
            // the vault opens as it is and the upgrade is tried again at
            // the next unlock.
          }
        }
        keys.wipe();
        await session._loadRoot(hit.record, hit.vk);
        return session;
      } finally {
        keys.wipe();
      }
    } catch (_) {
      await session.close();
      rethrow;
    }
  }

  /// The record of the vault that [pin] opens; null if it opens none. For
  /// the cover over a vault that a restore keeps open: nothing is opened or
  /// written, no vault key is kept, and the open session is not asked (it
  /// may be in the middle of a write that waits for the server). Otherwise
  /// like [unlockWithPin]: a guess costs the same, a duress PIN throws
  /// [DuressPinEntered], and [onNoMatch] gets the stop tag.
  Future<int?> recordOf(Uint8List pin, {Future<void> Function(Uint8List stopTag)? onNoMatch}) async {
    final reader = await _openSession(pieces: false);
    try {
      final keys = await reader._derive(pin);
      try {
        final hit = await reader._lookUp(keys, onNoMatch);
        if (hit == null) return null;
        CryptoPrimitives.wipe(hit.vk);
        return hit.record;
      } finally {
        keys.wipe();
      }
    } finally {
      await reader.close();
    }
  }

  /// Tests only: whether the duress slot [duressPin] opens holds the key of
  /// the vault [pin] opens (it did before Stage 4d; it holds random bytes
  /// since).
  Future<bool> debugDuressIsVaultKey(Uint8List pin, Uint8List duressPin) async {
    final session = await _openSession();
    try {
      final a = await session._derive(pin);
      final hit = await session._findPinRecord(a);
      a.wipe();
      final b = await session._derive(duressPin);
      final d = await session._findDuressSlot(b);
      b.wipe();
      if (hit == null || d == null) throw StateError('no such PIN');
      return samePin(hit.vk, d.$2);
    } finally {
      await session.close();
    }
  }

  /// [pieces]: false for a copy being moved in. Its piece table, if any,
  /// is the sending install's and must never be used here (on the same
  /// phone, as for a renamed app, it would even open).
  Future<VaultSession> _openSession({bool pieces = true}) async {
    final raf = await file.open(mode: FileMode.append);
    final salt = _readAt(raf, 0, ContainerLayout.saltLen);
    final session = VaultSession._(this, raf, salt);
    try {
      if (!crypto.legacyWrites) {
        try {
          session._rounds = await session._readHwSlot();
          if (pieces) await session._openPieces();
        } on KeystoreUnavailableException catch (e) {
          // Unknown, not absent: the slot may be there and unreadable just
          // now. Only the pre-3.4 key is tried, nothing is upgraded, and no
          // hardware-cost slot is written (it could replace a real one).
          session._hwUnknown = e;
        }
      }
    } catch (_) {
      await session.close();
      rethrow;
    }
    return session;
  }
}

class _OpenVault {
  final int record;
  final Uint8List vk;
  final Uint8List superKey;
  final Uint8List indexKey;
  int gen = 0;
  int slot = 1; // slot holding the current superblock; first write goes to 0
  List<Extent> indexExtents = const [];
  VaultIndex index;
  final List<_OpenVault> children = [];

  /// Links to vaults that couldn't be loaded (damaged index or superblocks).
  /// Their chunks are unknown, so while there are any, this vault writes
  /// only into [safe] chunks or space beyond [safeFrom].
  final List<LinkedVault> damaged = [];

  /// Chunks this vault owned at load or allocated since; null when every
  /// linked vault loaded (no restriction).
  Set<int>? safe;
  int safeFrom = 0;

  /// Loaded from a format 1 index: rewritten in format 2 at the next commit.
  bool migrated = false;

  _OpenVault._(this.record, this.vk, this.superKey, this.indexKey, this.index);

  static Future<_OpenVault> fresh(
    int record,
    Uint8List vk,
    VaultIndex index,
  ) async {
    final salt = utf8.encode(Tx.svVault);
    return _OpenVault._(
      record,
      vk,
      await CryptoPrimitives.hkdf(vk, salt: salt, info: 'superblock'),
      await CryptoPrimitives.hkdf(vk, salt: salt, info: 'index'),
      index,
    );
  }

  Iterable<_OpenVault> get selfAndDescendants sync* {
    yield this;
    for (final c in children) {
      yield* c.selfAndDescendants;
    }
  }

  Iterable<int> get usedChunks sync* {
    for (final e in indexExtents) {
      yield* e.chunks;
    }
    for (final entry in index.entries) {
      for (final e in entry.extents) {
        yield* e.chunks;
      }
    }
  }

  void wipe() {
    CryptoPrimitives.wipe(vk);
    CryptoPrimitives.wipe(superKey);
    CryptoPrimitives.wipe(indexKey);
    for (final l in index.links) {
      CryptoPrimitives.wipe(l.vaultKey);
    }
    for (final e in index.entries) {
      CryptoPrimitives.wipe(e.fileKey);
      CryptoPrimitives.wipe(e.released?.previewKey);
    }
    for (final c in children) {
      c.wipe();
    }
  }
}

/// An unlocked vault. Holds the keys in memory until [close] is called.
class VaultSession {
  final VaultContainer _container;
  RandomAccessFile _raf;
  final Uint8List _salt;
  _OpenVault? _root;
  bool _closed = false;

  /// A lock has been requested: work already queued still runs (a save on
  /// lock must land), but a long import stops at its next batch.
  bool _closing = false;
  Future<void> _tail = Future.value();
  final Set<int> _reserved = {};

  /// Long operations that run between queue steps rather than inside one
  /// (an export): [close] waits for them to stop and clean up.
  final Set<Future<void>> _running = {};

  /// Called by [close] at once, to stop what a queue step waits for: a long
  /// native copy (moving the vault out), or a server ([onClosing]).
  final Set<void Function()> _onAbort = {};

  /// Has [abort] called as soon as the vault starts closing (at once if it
  /// already has). For a write whose content comes from somewhere that may
  /// keep it waiting, such as a server: [close] waits for that write, and
  /// the keys stay in memory until it returns. [abort] must make the
  /// waiting read fail. Returns what takes it back.
  void Function() onClosing(void Function() abort) {
    if (_closing || _closed) {
      abort();
      return () {};
    }
    void call() => abort(); // its own entry, even for the same [abort]
    _onAbort.add(call);
    return () => _onAbort.remove(call);
  }

  VaultSession._(this._container, this._raf, this._salt);

  /// The container's hardware cost (rounds of the hardware HMAC chain per
  /// PIN guess), from its hardware-cost slot; null until it has one.
  int? _rounds;

  /// Set when the hardware-cost slot couldn't be read because the keystore
  /// failed: whether the container has a hardware cost is then unknown
  /// (three states: known rounds, known absent, unknown).
  KeystoreUnavailableException? _hwUnknown;

  /// Tests: the keystore failed when this session tried the hardware key.
  bool get debugHardwareUnknown => _hwUnknown != null;

  /// Tests: the hardware cost read from (or written to) this container.
  int? get debugHardwareRounds => _rounds;

  /// The PIN slot that opened this session was written again at unlock
  /// (it was under the pre-v3.4 key). In memory only.
  bool pinSlotRewritten = false;

  /// Tests: simulates a crash at the named step of a PIN slot write
  /// ('hw-slot', 'pending', 'main'): throws right after that step.
  static String? debugCrashAfter;

  static void _maybeCrash(String step) {
    if (debugCrashAfter == step) throw StateError('simulated crash after $step');
  }

  static const String _hwInfo = 'sv/hw-slot';

  /// One hardware HMAC: the key of the hardware-cost slot.
  Future<Uint8List> _hwSlotKey() async {
    final input = Uint8List.fromList([..._salt, ...utf8.encode(_hwInfo)]);
    final mac = await _crypto.binding.chain(input, 1);
    try {
      return await CryptoPrimitives.hkdf(mac, salt: _salt, info: _hwInfo);
    } finally {
      CryptoPrimitives.wipe(mac);
    }
  }

  /// The piece table's key (Stage 4e, SHELLS_DESIGN §3): from the same
  /// hardware operation as the hardware-cost slot's key.
  Uint8List? _mapKey;

  /// The hardware cost stored in this container, or null if it has none
  /// (written before v3.4, or a copy moved from another phone, whose
  /// hardware key this phone doesn't have).
  Future<int?> _readHwSlot() async {
    final input = Uint8List.fromList([..._salt, ...utf8.encode(_hwInfo)]);
    final mac = await _crypto.binding.chain(input, 1);
    final Uint8List key;
    try {
      key = await CryptoPrimitives.hkdf(mac, salt: _salt, info: _hwInfo);
      _mapKey = await CryptoPrimitives.hkdf(mac, salt: _salt, info: PieceTable.info);
    } finally {
      CryptoPrimitives.wipe(mac);
    }
    try {
      final sealed = _readAt(_raf, ContainerLayout.hwSlotOffset, ContainerLayout.hwSlotLen);
      final plain = await CryptoPrimitives.tryOpen(key, sealed, utf8.encode(_hwInfo));
      if (plain == null || plain[0] != 1) return null;
      final rounds = ByteData.sublistView(plain, 1, 5).getUint32(0);
      // Never written outside these bounds: anything else is not ours.
      if (rounds < 1 || rounds > HardwareCost.maxRounds) return null;
      return rounds;
    } finally {
      CryptoPrimitives.wipe(key);
    }
  }

  /// Gives the container a hardware cost if it has none: measures one
  /// round on this phone, and writes the slot (flushed) before any PIN slot
  /// can depend on it. Never changes an existing one: PIN slots already
  /// written under it would stop opening.
  Future<int> _ensureHwSlot() async {
    final have = _rounds;
    if (have != null) return have;
    // Never write a slot when it is unknown whether one is there.
    final unknown = _hwUnknown;
    if (unknown != null) throw unknown;
    final rounds = HardwareCost.roundsFor(await _crypto.binding.measureRound());
    final plain = Uint8List(ContainerLayout.hwSlotPlain);
    plain[0] = 1;
    ByteData.sublistView(plain, 1, 5).setUint32(0, rounds);
    final key = await _hwSlotKey();
    try {
      _writeAt(ContainerLayout.hwSlotOffset, await CryptoPrimitives.seal(key, plain, utf8.encode(_hwInfo)));
      await _raf.flush();
    } finally {
      CryptoPrimitives.wipe(key);
    }
    _rounds = rounds;
    _maybeCrash('hw-slot');
    return rounds;
  }

  Future<PinKeys> _derive(Uint8List pin) => _crypto.derive(pin, _salt, _rounds);

  // ─── Storage shells (Stage 4e, docs/SHELLS_DESIGN.md) ───────────

  /// Before the PIN: if the container has a piece table, its pieces are
  /// opened and stand in for the file. Throws [ShellsMissingException] if
  /// more than two shells are missing.
  Future<void> _openPieces() async {
    final key = _mapKey;
    if (key == null) return;
    final table = PieceTable.read(_raf, key);
    if (table == null) return;
    final host = _crypto.shells ?? (throw StateError(Tx.thisContainerIsSpreadOverStorage));
    _raf = (await PieceStore.open(_raf, table, key, host))!;
  }

  PieceStore? get _store {
    final r = _raf;
    return r is PieceStore ? r : null;
  }

  /// The vault is spread over storage shells.
  bool get hasShells => _store != null;

  /// Every piece (the main one first), for the vault's settings; empty
  /// without shells.
  List<PieceInfo> get storagePieces => _store?.pieces ?? const [];

  /// Shells that are missing now (at most two, or the vault would not have
  /// opened).
  List<int> get lostShells => _store?.lostShells ?? const [];

  /// The piece size for new data shells (the advanced setting), in bytes;
  /// null: automatic.
  int? get pieceFillSetting => _r.index.extras[pieceFillKey] as int?;
  static final String pieceFillKey = Tx.shellsFill;

  /// The hard limit for every piece in this build (4 GB; small in tests).
  int get pieceCap => _crypto.pieceSizes.cap;

  Future<void> setPieceFill(int? bytes) => _locked(() async {
        if (bytes != null) _crypto.pieceSizes.withFill(bytes); // checks it fits the cap
        _r.index.extras[pieceFillKey] = bytes;
        await _commit(_r);
      });

  /// Every shell installed and usable now, used or not.
  Future<List<int>> installedShells() async => await _crypto.shells?.installed() ?? const [];

  /// Installed shells this container doesn't use yet.
  Future<List<int>> freeShells() async {
    final host = _crypto.shells;
    if (host == null) return const [];
    final used = _store?.table.shells ?? const <int>[];
    return [for (final s in await host.installed()) if (!used.contains(s)) s];
  }

  /// How many more shells the vault needs for its next growth step (0 if
  /// it has room): 3 for the first (parity P and Q, and one data shell).
  Future<int> shellsNeededToGrow() async {
    final len = await _raf.length();
    final step = _crypto.growChunks * ContainerLayout.chunkSize;
    final store = _store;
    if (store == null) {
      return len + step > PieceStore.header + _crypto.pieceSizes.fill ? 3 : 0;
    }
    return store.roomLeft >= step ? 0 : max(1, (step - store.roomLeft + _dataFill - 1) ~/ _dataFill);
  }

  int get _dataFill => _crypto.pieceSizes.withFill(pieceFillSetting ?? _crypto.pieceSizes.fill).fill;

  /// Takes [shells] (installed, unused) into the container: the first time,
  /// the first two become parity P and Q and the rest data shells; later,
  /// all become data shells. One table write each time (SHELLS_DESIGN §5).
  Future<void> attachShells(List<int> shells) => _locked(() async {
        final host = _crypto.shells ?? (throw StateError(Tx.noStorageShellsHere));
        final store = _store;
        if (store != null) {
          await store.addDataShells(shells, _dataFill);
          return;
        }
        if (shells.length < 2) throw ArgumentError(Tx.theFirstShellsNeedTwoFor);
        final key = _mapKey ?? (throw StateError('the hardware key is not available'));
        final len = await _raf.length();
        final mainCapacity = max(_crypto.pieceSizes.fill, len - PieceStore.header);
        _raf = await PieceStore.create(
          _raf,
          key,
          host,
          _crypto.pieceSizes,
          mainCapacity: mainCapacity,
          p: shells[0],
          q: shells[1],
          data: shells.sublist(2),
          dataCapacity: _dataFill,
        );
      });

  /// Rebuilds missing shells into their shell installed again, or into
  /// another free one. Returns the shells still missing.
  Future<List<int>> rebuildShells({void Function(double)? onProgress}) => _locked(() async {
        final store = _store;
        if (store == null) return const <int>[];
        return store.rebuild(await freeShells(), onProgress: onProgress);
      });

  /// The key a new PIN slot for [keys] is written under: the current one
  /// (after giving the container a hardware cost, if it had none).
  Future<Uint8List> _writeKey(PinKeys keys) async {
    if (_crypto.legacyWrites) return keys.legacy;
    return keys._withRounds(await _ensureHwSlot());
  }

  /// A duress PIN this vault set before v3.4 is still under the older,
  /// faster key (it can't be rewritten without being typed): the vault
  /// suggests setting it again.
  bool get duressPinNeedsRenewal => hasDuressPin && _r.index.extras[duressV2Key] != true;
  static final String duressV2Key = Tx.duress;

  /// Runs [op] as one of the [_running] operations.
  Future<T> _tracked<T>(Future<T> Function() op) {
    final f = op();
    late final Future<void> done;
    done = f.then<void>((_) {}, onError: (Object _) {}).whenComplete(() => _running.remove(done));
    _running.add(done);
    return f;
  }

  /// Thrown when a lock stops a long operation (an import, an export, a
  /// copy out). Nothing it started is left behind.
  static StateError lockedDuring(String what) => StateError(Tx.vaultLockedDuringX(what));

  VaultCrypto get _crypto => _container.crypto;
  _OpenVault get _r {
    final r = _root;
    if (r == null || _closed) throw StateError(Tx.vaultIsLocked);
    return r;
  }

  /// The open vault for code running *inside* an operation. A lock that
  /// arrives mid-operation waits for it ([close] awaits the queue), so the
  /// operation must not fail half-way just because a lock was requested:
  /// that turned a finished save into a rollback that shredded the new copy.
  _OpenVault get _live {
    final r = _root;
    if (r == null) throw StateError(Tx.vaultIsLocked);
    return r;
  }

  /// Chunks picked for the root vault during the current operation, not yet
  /// in its index. Unlike [_reserved] this excludes chunks picked for the
  /// decoy, so the decoy's ceiling isn't pulled down to its own index.
  final Set<int> _rootReserved = {};

  bool get isOpen => !_closed && _root != null;

  /// Whether it is being locked, or is locked already.
  bool get isClosing => _closing || _closed;

  /// Called with the new commit number after each commit of this vault
  /// (the rollback guard records it).
  void Function(int generation)? onCommitted;

  /// Set at unlock when the container is older than the last commit this
  /// phone recorded for this vault (see RollbackGuard), until the warning
  /// about it has been read (VaultService.rollbackSeen).
  bool rolledBack = false;

  /// This vault's commit number. Internal: not for display.
  int get generation => _r.gen;

  /// Tests: how many times the duress slots were tried (every guess tries
  /// them, whatever opened).
  static int debugDuressScans = 0;

  /// Which of the four records this vault is. Internal: not for display.
  int get recordIndex => _r.record;

  /// A key for the rollback guard's slot, derived from this vault's key.
  Future<Uint8List> rollbackKey() =>
      CryptoPrimitives.hkdf(_r.vk, salt: utf8.encode(Tx.svVault), info: 'rollback');

  List<IndexEntry> get entries => List.unmodifiable(_r.index.entries);

  bool get hasDecoy => _r.children.isNotEmpty || _r.damaged.isNotEmpty;

  /// The decoy exists but couldn't be read (its index is damaged). The real
  /// vault works normally; the decoy can only be removed and set up again.
  bool get decoyDamaged => _r.damaged.isNotEmpty;

  /// Whether this vault can host a decoy: it has records to give one (a
  /// vault set up alone always has; a decoy has, unless it's three deep).
  bool get canManageDecoy => _r.index.spares.isNotEmpty || hasDecoy;

  /// Whether a duress PIN is set (Stage 4d: typed at the lock screen it
  /// erases everything on the phone, and opens nothing).
  bool get hasDuressPin => _r.index.extras[duressKey] == true;
  static final String duressKey = Tx.duress2;

  /// Set when the duress PIN was set by Stage 4d or later: its slot holds
  /// no vault key. A duress PIN set earlier holds this vault's key (it
  /// opened the vault to destroy it) until it is set again.
  static final String duressEraseKey = Tx.duressErase;

  /// A duress PIN set before Stage 4d, whose new meaning the vault has not
  /// yet said (once, inside the vault; [duressNoticeSeen]).
  bool get duressNoticeDue =>
      hasDuressPin && _r.index.extras[duressEraseKey] != true && _r.index.extras[duressNoticeKey] != true;
  static final String duressNoticeKey = Tx.duressNotice;

  /// The notice of the duress PIN's new meaning was read.
  Future<void> duressNoticeSeen() => _locked(() async {
        _r.index.extras[duressNoticeKey] = true;
        await _commit(_r);
      });

  Future<int> get capacityBytes async => await _raf.length();

  /// How large a file this vault can still take, in bytes, if the phone
  /// has the storage for it.
  Future<int> roomLeft() async => (await room()).total;

  /// What this vault can still take: what is free in its own space, and
  /// what the container may still grow by with the pieces it has.
  Future<VaultRoom> room() => _locked(() async {
        final root = _r;
        final len = await _raf.length();
        final total = len ~/ ContainerLayout.chunkSize;
        final allowed = _allowedChunks(root, total);
        var free = 0;
        for (var c = 1; c < total; c++) {
          if (allowed(c)) free++;
        }
        final step = _crypto.leastGrowChunks * ContainerLayout.chunkSize;
        // An index is written anew, beside the old one, with every change.
        for (final v in root.selfAndDescendants) {
          free -= v.indexExtents.fold(2, (n, e) => n + e.length);
        }
        final store = _store;
        return VaultRoom(
          free: free * ContainerLayout.chunkPayload,
          steps: _growthLeft(len) ~/ step,
          stepBytes: _crypto.leastGrowChunks * ContainerLayout.chunkPayload,
          cost: (n) => store?.costOfGrowing(len, n * step) ?? n * step,
        );
      });

  int get usedBytes {
    var chunks = 0;
    for (final v in _r.selfAndDescendants) {
      chunks += v.usedChunks.length;
    }
    return chunks * ContainerLayout.chunkSize;
  }

  /// Serialises all container access; RandomAccessFile is not re-entrant.
  Future<T> _locked<T>(Future<T> Function() op) {
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        completer.complete(await op());
      } catch (e, st) {
        completer.completeError(e, st);
      } finally {
        _reserved.clear();
        _rootReserved.clear();
      }
    });
    return completer.future;
  }

  // ─── Items ──────────────────────────────────────────────────────

  /// Streams [source] into the vault in encrypted chunks, so files of any
  /// size can be imported without loading them into memory.
  Future<IndexEntry> importFile(
    File source,
    VaultItem meta, {
    void Function(double)? onProgress,
  }) {
    return _locked(() async {
      final length = await source.length();
      final src = await source.open();
      try {
        final (chunks, fileKey) = await _writeChunks(
          meta.id,
          length,
          (_) => _readUpTo(src, ContainerLayout.chunkPayload),
          onProgress,
          abortOnLock: true,
        );
        return _addEntry(meta, chunks, fileKey, length);
      } finally {
        await src.close();
      }
    });
  }

  /// Streams [length] bytes produced by [read] into the vault (a video
  /// decrypted and packed on the fly). [read] is asked for at most the
  /// number of bytes given and returns at least one, in order. Nothing is
  /// written outside the container; a lock stops it like [importFile].
  /// [extras]: what [putExtras] would keep about the new item, in the same
  /// commit: the vault never holds the one without the other.
  Future<IndexEntry> importStream(
    int length,
    VaultItem meta,
    Future<Uint8List> Function(int max) read, {
    void Function(double)? onProgress,
    Map<String, Object?> Function(IndexEntry entry)? extras,
  }) {
    return _locked(() async {
      final (chunks, fileKey) =
          await _writeChunks(meta.id, length, _streamed(length, read), onProgress, abortOnLock: true);
      return _addEntry(meta, chunks, fileKey, length, extras: extras);
    });
  }

  /// Turns [read] (asked for at most the number of bytes given, returning
  /// at least one, in order) into the chunk-by-chunk source [_writeChunks]
  /// takes. A stream longer than [length] is refused; a shorter one makes
  /// [_writeChunks] refuse it.
  static Future<Uint8List> Function(int seq) _streamed(int length, Future<Uint8List> Function(int max) read) {
    final buf = BytesBuilder(copy: false);
    var produced = 0;
    return (int seq) async {
      final want = min(ContainerLayout.chunkPayload, length - seq * ContainerLayout.chunkPayload);
      while (buf.length < want) {
        final got = await read(max(want - buf.length, 1 << 20));
        if (got.isEmpty) break; // short: _writeChunks refuses it
        produced += got.length;
        if (produced > length) throw StateError('the stream is longer than announced');
        buf.add(got);
      }
      final all = buf.takeBytes();
      if (all.length > want) buf.add(Uint8List.sublistView(all, want));
      return all.length > want ? Uint8List.sublistView(all, 0, want) : all;
    };
  }

  /// Stores [data], which is already in memory (a recording, an edited
  /// text file), as a new item. Nothing is written outside the container.
  Future<IndexEntry> importBytes(Uint8List data, VaultItem meta) {
    return _locked(() async {
      final (chunks, fileKey) = await _writeChunks(meta.id, data.length, _slicer(data), null);
      return _addEntry(meta, chunks, fileKey, data.length);
    });
  }

  /// Replaces the content of file item [id] with [data] and its metadata
  /// with [item]. The new copy is written and committed before the old
  /// chunks are shredded, so a crash leaves either the old or the new file.
  Future<IndexEntry> replaceContent(String id, Uint8List data, VaultItem item) {
    if (item.id != id) throw ArgumentError('item id must stay the same');
    return _locked(() async {
      final root = _r;
      final idx = root.index.entries.indexWhere((e) => e.item.id == id);
      if (idx < 0) throw StateError('no item $id');
      final old = root.index.entries[idx];
      if (old.fileKey == null) throw StateError('item $id has no file data');
      final (chunks, fileKey) = await _writeChunks(id, data.length, _slicer(data), null);
      final fresh = IndexEntry(
        item: item.copyWith(fileSizeBytes: data.length),
        fileKey: fileKey,
        extents: extentsFromChunks(chunks),
        byteLength: data.length,
      );
      root.index.entries[idx] = fresh;
      _holdUntilShredded(old.extents);
      try {
        await _commit(root);
      } catch (_) {
        root.index.entries[idx] = old;
        await _shred(fresh.extents);
        rethrow;
      }
      await _shredAfterCommit(old.extents);
      CryptoPrimitives.wipe(old.fileKey);
      return fresh;
    });
  }

  // ─── Releasing an original (its copy is in the backup) ──────────

  /// Replaces item [id]'s original with [preview], a small copy kept in its
  /// place (none if null), once the caller has made sure the backup holds
  /// the original ([rl] says which version, and how to check it). The
  /// item's metadata and length stay as they were.
  ///
  /// In order, so that a crash at any point leaves the item either whole
  /// or released with its kept copy readable, never neither: the kept copy
  /// is written under a new key (chunks bound to the item and to being a
  /// kept copy) and flushed; then the index is committed, with the
  /// original's key gone; only then are the original's chunks overwritten.
  ///
  /// Refused ([ReleaseRefusedException]) in a session whose vault file was
  /// found rolled back ([rolledBack]): nothing on the phone should be given
  /// up then. (Until Stage 4d also in a session opened by a duress PIN; a
  /// duress PIN now opens nothing.)
  ///
  /// It doesn't take the caller's word that [rl] describes this content:
  /// first, inside the same lock as the release, the original is read and
  /// its length and HMAC under [macKey] (the backup's identity key) must
  /// be [rl]'s. Otherwise ([ReleaseRefusedException]) nothing is written.
  /// (The item may have been edited between the backup's check and this
  /// call, even to the same length; releasing it then would lose the edit
  /// for good.) This reads and decrypts the whole original once more.
  ///
  /// [extras]: settings entries to set in the same commit.
  Future<IndexEntry> release(String id, ReleasedRecord rl,
      {required Uint8List macKey, KeptCopy? preview, Map<String, Object?> Function()? extras}) {
    return _locked(() async {
      if (rolledBack) throw ReleaseRefusedException(Tx.theVaultFileWasFoundRolled);
      final root = _r;
      final idx = root.index.entries.indexWhere((e) => e.item.id == id);
      if (idx < 0) throw StateError('no item $id');
      final old = root.index.entries[idx];
      final oldKey = old.fileKey;
      if (oldKey == null) throw NoFileDataException(id); // a note, released already, or damaged
      if (rl.size != old.byteLength) throw ArgumentError('the record is for ${rl.size} bytes, the item has ${old.byteLength}');
      if (rl.previewKey != null) throw ArgumentError('the kept copy is described here, not by the caller');
      final mac = await _macOfOriginal(old, oldKey, macKey);
      if (!_sameBytes(mac, _unhex(rl.mac))) {
        throw ReleaseRefusedException(Tx.theItemIsNotTheContent);
      }
      _maybeCrash('release-checked');
      var chunks = const <int>[];
      Uint8List? key;
      if (preview != null) {
        (chunks, key) = await _writeChunks(id, preview.length, _streamed(preview.length, preview.read), null,
            abortOnLock: true, preview: true);
      }
      _maybeCrash('release-preview');
      final fresh = IndexEntry(
        item: old.item,
        extents: extentsFromChunks(chunks),
        byteLength: old.byteLength,
        released: rl.withPreview(key, preview?.length ?? 0, preview?.mime),
      );
      final undoExtras = _setExtras(root, extras?.call() ?? const {});
      root.index.entries[idx] = fresh;
      _holdUntilShredded(old.extents);
      try {
        await _commit(root);
      } catch (_) {
        root.index.entries[idx] = old;
        undoExtras();
        await _shredAfterCommit(fresh.extents);
        CryptoPrimitives.wipe(key);
        rethrow;
      }
      _maybeCrash('release-commit');
      await _shredAfterCommit(old.extents);
      CryptoPrimitives.wipe(oldKey);
      _maybeCrash(Tx.releaseShred);
      return fresh;
    });
  }

  /// Brings released item [id]'s original back from [read] (at most the
  /// number of bytes given per call, at least one, in order): [length]
  /// bytes whose HMAC-SHA256 under [macKey] (the backup's identity key)
  /// must be the one its record holds. Checked before anything changes;
  /// a copy that doesn't match is overwritten and refused
  /// ([TamperedDataException]). Then one commit makes the item whole
  /// again, and only after it is the kept copy overwritten. A crash at any
  /// point leaves the item released with its kept copy, or whole.
  ///
  /// Allowed in any session: it gives nothing up.
  Future<IndexEntry> rematerialize(
    String id, {
    required int length,
    required Future<Uint8List> Function(int max) read,
    required Uint8List macKey,
    void Function(double)? onProgress,
  }) {
    return _locked(() async {
      final root = _r;
      final idx = root.index.entries.indexWhere((e) => e.item.id == id);
      if (idx < 0) throw StateError('no item $id');
      final old = root.index.entries[idx];
      final rl = old.released;
      if (rl == null) throw StateError('item $id is not released');
      if (length != rl.size) throw TamperedDataException('the fetched copy is $length bytes, the original ${rl.size}');
      final sink = await Hmac.sha256().newMacSink(secretKey: SecretKeyData(macKey));
      final source = _streamed(length, read);
      final (chunks, key) = await _writeChunks(id, length, (seq) async {
        final plain = await source(seq);
        sink.add(plain);
        return plain;
      }, onProgress, abortOnLock: true);
      sink.close();
      final mac = (await sink.mac()).bytes;
      if (!_sameBytes(Uint8List.fromList(mac), _unhex(rl.mac))) {
        await _shredAfterCommit(extentsFromChunks(chunks));
        CryptoPrimitives.wipe(key);
        throw TamperedDataException('the fetched copy of $id does not match the original');
      }
      _maybeCrash('remat-write');
      final fresh = IndexEntry(
        item: old.item,
        fileKey: key,
        extents: extentsFromChunks(chunks),
        byteLength: length,
      );
      root.index.entries[idx] = fresh;
      _holdUntilShredded(old.extents);
      try {
        await _commit(root);
      } catch (_) {
        root.index.entries[idx] = old;
        await _shredAfterCommit(fresh.extents);
        CryptoPrimitives.wipe(key);
        rethrow;
      }
      _maybeCrash('remat-commit');
      await _shredAfterCommit(old.extents);
      CryptoPrimitives.wipe(rl.previewKey);
      _maybeCrash(Tx.rematShred);
      return fresh;
    });
  }

  /// HMAC-SHA256 under [macKey] of [e]'s original, read here. Must run
  /// inside [_locked] (it reads the file directly, so the content can't
  /// change while it is read).
  Future<Uint8List> _macOfOriginal(IndexEntry e, Uint8List key, Uint8List macKey) async {
    final sink = await Hmac.sha256().newMacSink(secretKey: SecretKeyData(macKey));
    final chunks = e.extents.expand((x) => x.chunks).toList();
    final n = chunks.length;
    for (var start = 0; start < n; start += _batch) {
      final end = min(n, start + _batch);
      final sealed = <Uint8List>[];
      final aads = <List<int>>[];
      for (var seq = start; seq < end; seq++) {
        final last = seq == n - 1;
        final plainLen = last ? e.byteLength - seq * ContainerLayout.chunkPayload : ContainerLayout.chunkPayload;
        if (plainLen < 0 || plainLen > ContainerLayout.chunkPayload) throw TamperedDataException('index length mismatch');
        sealed.add(_readAt(_raf, ContainerLayout.chunkOffset(chunks[seq]), plainLen + ContainerLayout.sealOverhead));
        aads.add(_aadFile(e.item.id, seq, last));
      }
      for (final part in await _crypto.bulk.openChunks(key, sealed, aads)) {
        sink.add(part);
        CryptoPrimitives.wipe(part);
      }
    }
    sink.close();
    return Uint8List.fromList((await sink.mac()).bytes);
  }

  /// Points released item [id] at another version of the same original in
  /// the backup ([manifestId], [version]): after a rename, favourite or
  /// tags made a new version with the same pieces, the one it held is
  /// retired, and its manifest goes when the server is pruned. The MAC and
  /// size must be the ones it holds; the kept copy is untouched. One commit.
  Future<IndexEntry> replaceReleaseProof(
    String id, {
    required String manifestId,
    required String version,
    required String mac,
    required int size,
  }) {
    return _locked(() async {
      final root = _r;
      final idx = root.index.entries.indexWhere((e) => e.item.id == id);
      if (idx < 0) throw StateError('no item $id');
      final old = root.index.entries[idx];
      final rl = old.released;
      if (rl == null) throw StateError('item $id is not released');
      if (rl.mac != mac || rl.size != size) throw ArgumentError('another original: not the same MAC and size');
      final fresh = IndexEntry(
        item: old.item,
        extents: old.extents,
        byteLength: old.byteLength,
        released: ReleasedRecord(
          manifestId: manifestId,
          version: version,
          mac: mac,
          size: size,
          previewKey: rl.previewKey,
          previewLength: rl.previewLength,
          previewMime: rl.previewMime,
        ),
      );
      root.index.entries[idx] = fresh;
      try {
        await _commit(root);
      } catch (_) {
        root.index.entries[idx] = old;
        rethrow;
      }
      return fresh;
    });
  }

  static Uint8List _unhex(String h) {
    if (h.length.isOdd) return Uint8List(0);
    final out = Uint8List(h.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      final b = int.tryParse(h.substring(2 * i, 2 * i + 2), radix: 16);
      if (b == null) return Uint8List(0);
      out[i] = b;
    }
    return out;
  }

  static Uint8List Function(int) _slicer(Uint8List data) => (seq) {
        final start = seq * ContainerLayout.chunkPayload;
        final end = min(data.length, start + ContainerLayout.chunkPayload);
        return Uint8List.sublistView(data, min(start, end), end);
      };

  /// Allocates chunks for a [length]-byte file and writes it encrypted under
  /// a fresh key. [next] returns the plaintext of chunk `seq`, in order.
  /// Must run inside [_locked]; the caller commits (or shreds on failure).
  Future<(List<int>, Uint8List)> _writeChunks(
    String id,
    int length,
    FutureOr<Uint8List> Function(int seq) next,
    void Function(double)? onProgress, {
    bool abortOnLock = false,
    bool preview = false,
  }) async {
    final root = _live;
    final n = max(1, (length / ContainerLayout.chunkPayload).ceil());
    final chunks = await _allocate(root, n);
    final fileKey = CryptoPrimitives.randomBytes(CryptoPrimitives.keyLen);
    try {
      await _fillChunks(chunks, fileKey, id, length, next, onProgress, abortOnLock: abortOnLock, preview: preview);
    } catch (_) {
      // Nothing was committed, and what was written can't be read again.
      CryptoPrimitives.wipe(fileKey);
      rethrow;
    }
    return (chunks, fileKey);
  }

  Future<void> _fillChunks(
    List<int> chunks,
    Uint8List fileKey,
    String id,
    int length,
    FutureOr<Uint8List> Function(int seq) next,
    void Function(double)? onProgress, {
    required bool abortOnLock,
    required bool preview,
  }) async {
    final n = chunks.length;
    for (var start = 0; start < n; start += _batch) {
      // A lock during a long import stops it here rather than keeping every
      // key in memory for minutes; nothing was committed, and the key goes.
      // (Saves and recordings, which are small, are allowed to finish.)
      if (abortOnLock && _closing) throw StateError(Tx.vaultLockedDuringImport);
      final end = min(n, start + _batch);
      final plains = <Uint8List>[];
      final aads = <List<int>>[];
      for (var seq = start; seq < end; seq++) {
        final plain = await next(seq);
        // Every chunk but the last is full, and the total is [length]. A
        // source that shrank or grew mid-import would otherwise be stored as
        // an entry that can never be read back.
        final expected = seq == n - 1 ? length - seq * ContainerLayout.chunkPayload : ContainerLayout.chunkPayload;
        if (plain.length != expected) throw StateError('the file changed while it was being imported');
        plains.add(plain);
        aads.add(preview ? _aadPreview(id, seq, seq == n - 1) : _aadFile(id, seq, seq == n - 1));
      }
      final fulls = await _crypto.bulk.sealChunks(
        fileKey,
        plains,
        aads,
        ContainerLayout.chunkSize,
      );
      for (var k = 0; k < fulls.length; k++) {
        _writeAt(ContainerLayout.chunkOffset(chunks[start + k]), fulls[k]);
      }
      onProgress?.call(end / n);
    }
    await _raf.flush();
  }

  Future<IndexEntry> _addEntry(VaultItem meta, List<int> chunks, Uint8List fileKey, int length,
      {Map<String, Object?> Function(IndexEntry entry)? extras}) async {
    final root = _live;
    final entry = IndexEntry(
      item: meta.copyWith(fileSizeBytes: length),
      fileKey: fileKey,
      extents: extentsFromChunks(chunks),
      byteLength: length,
    );
    root.index.entries.insert(0, entry);
    final undoExtras = _setExtras(root, extras?.call(entry) ?? const {});
    try {
      await _commit(root);
    } catch (_) {
      root.index.entries.remove(entry);
      undoExtras();
      rethrow;
    }
    return entry;
  }

  /// Decrypts a stored file chunk by chunk. Throws [TamperedDataException]
  /// if any chunk was altered, swapped, reordered or truncated, and
  /// [NoFileDataException] for an entry with no file data here (a note, a
  /// released item, or a file whose key is missing): never an empty
  /// stream in its place.
  ///
  /// Where the chunks are is looked up again at each batch (see
  /// [_chunksNow]), so a move of the file inside the container (setting up
  /// a decoy moves files) between two batches doesn't break the read.
  ///
  /// With [abortOnLock], a lock stops it before the next batch (an export
  /// stops at once rather than holding the lock up until it is done).
  Stream<Uint8List> read(IndexEntry entry, {bool abortOnLock = false}) async* {
    yield* _readStream(_originalOf(entry), abortOnLock: abortOnLock);
  }

  /// The copy a released item keeps in place of its original (see
  /// [release]), chunk by chunk, verified like [read]. Throws
  /// [NoFileDataException] if [entry] is not released or kept no copy.
  Stream<Uint8List> readPreview(IndexEntry entry) async* {
    yield* _readStream(_previewOf(entry));
  }

  /// [readRange] for the kept copy of a released item.
  Future<Uint8List> readPreviewRange(IndexEntry entry, int offset, int length) async =>
      _readRangeOf(_previewOf(entry), offset, length);

  _Content _originalOf(IndexEntry e) {
    final key = e.fileKey;
    if (key == null) throw NoFileDataException(e.item.id);
    return (id: e.item.id, key: key, length: e.byteLength, n: e.chunkCount, preview: false);
  }

  _Content _previewOf(IndexEntry e) {
    final key = e.released?.previewKey;
    if (key == null) throw NoFileDataException(e.item.id);
    return (id: e.item.id, key: key, length: e.released!.previewLength, n: e.chunkCount, preview: true);
  }

  Stream<Uint8List> _readStream(_Content c, {bool abortOnLock = false}) async* {
    for (var start = 0; start < c.n; start += _batch) {
      if (abortOnLock && (_closing || _closed)) throw lockedDuring('export');
      final end = min(c.n, start + _batch);
      for (final part in await _openChunks(c, start, end)) {
        yield part;
      }
    }
  }

  /// The container chunks content [c] is in now, in order: looked up by its
  /// item's id in the open vault's index, inside [_locked]. A reader holds
  /// an [IndexEntry] for as long as it reads (a video for minutes), and the
  /// file may have moved since it was handed out; its old chunks are
  /// overwritten once the move is committed. The content must still be the
  /// same (same key, same length); if the item was edited, deleted,
  /// released or fetched back meanwhile, the read fails instead.
  List<int> _chunksNow(_Content c) {
    for (final e in _live.index.entries) {
      if (e.item.id != c.id) continue;
      final k = c.preview ? e.released?.previewKey : e.fileKey;
      final len = c.preview ? e.released?.previewLength : e.byteLength;
      if (k == null || len != c.length || !_sameBytes(k, c.key)) break;
      final chunks = e.extents.expand((x) => x.chunks).toList();
      if (chunks.length != c.n) break;
      return chunks;
    }
    throw StateError('item ${c.id} was changed or removed while it was being read');
  }

  static bool _sameBytes(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      d |= a[i] ^ b[i];
    }
    return d == 0;
  }

  /// Decrypts chunks [start, end) of content [c], verified.
  Future<List<Uint8List>> _openChunks(_Content c, int start, int end) async {
    final aads = <List<int>>[];
    final sealed = await _locked(() async {
      final chunks = _chunksNow(c);
      final out = <Uint8List>[];
      for (var seq = start; seq < end; seq++) {
        final last = seq == c.n - 1;
        final plainLen = last ? c.length - seq * ContainerLayout.chunkPayload : ContainerLayout.chunkPayload;
        if (plainLen < 0 || plainLen > ContainerLayout.chunkPayload) {
          throw TamperedDataException('index length mismatch');
        }
        out.add(
          _readAt(
            _raf,
            ContainerLayout.chunkOffset(chunks[seq]),
            plainLen + ContainerLayout.sealOverhead,
          ),
        );
        aads.add(c.preview ? _aadPreview(c.id, seq, last) : _aadFile(c.id, seq, last));
      }
      return out;
    });
    try {
      return await _crypto.bulk.openChunks(c.key, sealed, aads);
    } on TamperedDataException {
      // A lock doesn't wait for a read, and wipes the key under it: that
      // says nothing about the item.
      if (_closing) throw StateError(Tx.vaultIsLocked);
      rethrow;
    }
  }

  /// Decrypts [length] bytes of [entry] starting at [offset], touching only
  /// the chunks that hold them. Used to back a file up piece by piece
  /// without ever writing it out in the clear.
  Future<Uint8List> readRange(IndexEntry entry, int offset, int length) async =>
      _readRangeOf(_originalOf(entry), offset, length);

  Future<Uint8List> _readRangeOf(_Content c, int offset, int length) async {
    if (offset < 0 || length < 0 || offset + length > c.length) {
      throw RangeError('range $offset+$length is outside ${c.length} bytes');
    }
    if (length == 0) return Uint8List(0);
    const payload = ContainerLayout.chunkPayload;
    final first = offset ~/ payload;
    final last = (offset + length - 1) ~/ payload;
    final out = Uint8List(length);
    var written = 0;
    for (var start = first; start <= last; start += _batch) {
      final end = min(last + 1, start + _batch);
      final parts = await _openChunks(c, start, end);
      for (var i = 0; i < parts.length; i++) {
        final chunkStart = (start + i) * payload;
        final from = max(offset, chunkStart) - chunkStart;
        final to = min(offset + length, chunkStart + parts[i].length) - chunkStart;
        out.setRange(written, written + (to - from), parts[i], from);
        written += to - from;
      }
    }
    if (written != length) throw TamperedDataException('short read');
    return out;
  }

  // ─── Per-vault settings ─────────────────────────────────────────

  /// A copy of this vault's encrypted settings (see [VaultIndex.extras]).
  Map<String, dynamic> get extras =>
      jsonDecode(jsonEncode(_r.index.extras)) as Map<String, dynamic>;

  /// Sets one settings entry (or removes it with null) and saves the index.
  Future<void> putExtra(String key, Object? value) => putExtras({key: value});

  /// Sets several settings entries (null removes one) in a single commit:
  /// either all of them are saved or none.
  Future<void> putExtras(Map<String, Object?> values) => changeExtras(() => values);

  /// The same for entries that are changed, not replaced: [change] is called
  /// once every save before this one is done, and nothing comes between it
  /// and its own.
  Future<void> changeExtras(Map<String, Object?> Function() change) {
    return _locked(() async {
      final root = _r;
      final undo = _setExtras(root, change());
      try {
        await _commit(root);
      } catch (_) {
        undo();
        rethrow;
      }
    });
  }

  /// Sets [values] in [root]'s index, for the next commit. Returns what puts
  /// back the ones before, should that fail.
  static void Function() _setExtras(_OpenVault root, Map<String, Object?> values) {
    final extras = root.index.extras;
    // Copied first: if one can't be saved, none is set.
    final copies = {for (final MapEntry(:key, :value) in values.entries) key: jsonDecode(jsonEncode(value))};
    final before = <String, (bool, Object?)>{for (final k in values.keys) k: (extras.containsKey(k), extras[k])};
    copies.forEach((key, value) {
      if (value == null) {
        extras.remove(key);
      } else {
        extras[key] = value;
      }
    });
    return () => before.forEach((key, was) {
          if (was.$1) {
            extras[key] = was.$2;
          } else {
            extras.remove(key);
          }
        });
  }

  Future<Uint8List> readAll(IndexEntry entry) async {
    final out = BytesBuilder(copy: false);
    await for (final part in read(entry)) {
      out.add(part);
    }
    return out.takeBytes();
  }

  /// Writes a decrypted copy of [entry] to [destination]. A lock stops it
  /// at its next batch; then, and on any other failure, the half-written
  /// copy is deleted before the lock completes (the app's process ends
  /// right after a lock, so clean-up can't be left for later).
  ///
  /// [before] runs first and [onFailed] after a failed copy was discarded,
  /// both inside the export, so a lock waits for them too (the app records
  /// each export in the vault before writing it, and drops the record if
  /// the copy was deleted).
  Future<void> exportTo(
    IndexEntry entry,
    ExportSink destination, {
    Future<void> Function()? before,
    Future<void> Function()? onFailed,
  }) =>
      _tracked(() async {
        if (_closing || _closed) throw lockedDuring('export');
        // Refused before anything is listed or written: no empty copy.
        if (entry.fileKey == null) throw NoFileDataException(entry.item.id);
        if (before != null) await before();
        var whole = false;
        try {
          await destination.open();
          await for (final part in read(entry, abortOnLock: true)) {
            await destination.write(part);
            CryptoPrimitives.wipe(part);
          }
          await destination.close();
          whole = true;
        } finally {
          if (!whole) {
            try {
              await destination.discard();
            } catch (_) {}
            if (onFailed != null) {
              try {
                await onFailed();
              } catch (_) {}
            }
          }
        }
      });

  IndexEntry? entryById(String id) {
    for (final e in _r.index.entries) {
      if (e.item.id == id) return e;
    }
    return null;
  }

  /// Inserts or replaces item metadata (notes, renames, favourites).
  /// [extras]: as for [importStream].
  Future<void> upsertItem(VaultItem item, {Map<String, Object?> Function(IndexEntry entry)? extras}) {
    return _locked(() async {
      final root = _r;
      final idx = root.index.entries.indexWhere((e) => e.item.id == item.id);
      VaultItem? previous;
      if (idx >= 0) {
        previous = root.index.entries[idx].item;
        root.index.entries[idx].item = item;
      } else {
        root.index.entries.insert(0, IndexEntry(item: item));
      }
      final undoExtras = _setExtras(root, extras?.call(root.index.entries[idx >= 0 ? idx : 0]) ?? const {});
      try {
        await _commit(root);
      } catch (_) {
        undoExtras();
        if (previous != null) {
          root.index.entries[idx].item = previous;
        } else {
          root.index.entries.removeWhere((e) => e.item.id == item.id);
        }
        rethrow;
      }
    });
  }

  /// Removes an item and overwrites its chunks with random data.
  Future<void> delete(String id) {
    return _locked(() async {
      final root = _r;
      final idx = root.index.entries.indexWhere((e) => e.item.id == id);
      if (idx < 0) return;
      final entry = root.index.entries.removeAt(idx);
      _holdUntilShredded(entry.extents);
      await _commit(root);
      await _shredAfterCommit(entry.extents);
      CryptoPrimitives.wipe(entry.fileKey);
      CryptoPrimitives.wipe(entry.released?.previewKey);
    });
  }

  /// Removes those of several items that are there and, if it is given,
  /// [still] what they were chosen for; as [delete] does. Sets [extras], of
  /// what goes (in the order of [ids]), in the same commit: either all of it
  /// is saved or nothing.
  Future<void> deleteAll(Set<String> ids,
      {bool Function(IndexEntry e)? still, Map<String, Object?> Function(List<IndexEntry> gone)? extras}) {
    return _locked(() async {
      final root = _r;
      final entries = root.index.entries;
      final before = List.of(entries);
      final byId = {for (final e in before) e.item.id: e};
      final gone = [for (final id in ids) ?byId[id]].where((e) => still?.call(e) ?? true).toList();
      final undoExtras = _setExtras(root, extras?.call(gone) ?? const {});
      entries.removeWhere(gone.contains);
      for (final e in gone) {
        _holdUntilShredded(e.extents);
      }
      try {
        await _commit(root);
      } catch (_) {
        entries
          ..clear()
          ..addAll(before);
        undoExtras();
        rethrow;
      }
      for (final e in gone) {
        await _shredAfterCommit(e.extents);
        CryptoPrimitives.wipe(e.fileKey);
        CryptoPrimitives.wipe(e.released?.previewKey);
      }
    });
  }

  // ─── Credentials ────────────────────────────────────────────────

  Future<void> changePin(Uint8List newPin) => _locked(() => _setPin(_r, newPin));

  /// Whether [pin] is the PIN of the vault that is open in this session.
  /// For asking again before something sensitive (changing the PIN, moving
  /// the vault out, decoy and duress settings): an unlocked vault alone
  /// proves only that someone, or some app driving the screen, has it open.
  ///
  /// It only compares. A duress PIN typed here destroys nothing, and a PIN
  /// that opens another vault (a decoy's, or from inside a decoy the real
  /// one) is simply "no", exactly like a wrong PIN.
  Future<bool> isOwnPin(Uint8List pin) => _locked(() async {
        final keys = await _derive(pin);
        try {
          final hit = await _findPinRecord(keys);
          if (hit == null) return false;
          CryptoPrimitives.wipe(hit.vk);
          return hit.record == _r.record;
        } finally {
          keys.wipe();
        }
      });

  // ─── Decoy vault ────────────────────────────────────────────────

  /// Creates a decoy vault, opened with [pin], in a record this vault has
  /// to give (see [VaultIndex.spares]); the decoy gets the rest, so it can
  /// host one of its own. Any vault can host a decoy, a decoy too. The host
  /// keeps the decoy's key so it never overwrites the decoy's data; the
  /// decoy knows nothing about its host.
  ///
  /// The host's files move to the top of its space first, leaving the
  /// bottom to the decoy ([onProgress] follows that move).
  Future<void> createDecoy({required Uint8List pin, void Function(double)? onProgress}) {
    return _locked(() async {
      final root = _r;
      if (root.children.isNotEmpty || root.damaged.isNotEmpty) throw StateError(Tx.decoyAlreadyExists);
      if (root.index.spares.isEmpty) throw NoFreeRecordException();
      _crypto.checkNewPin(pin);
      final keys = await _derive(pin);
      try {
        if (await _pinInUse(keys)) throw CredentialInUseException();
        final kek = await _writeKey(keys);
        final record = root.index.spares.first;
        final vk = CryptoPrimitives.randomBytes(CryptoPrimitives.keyLen);
        final moved = await _moveToTop(root, onProgress);
        final decoy = await _OpenVault.fresh(
          record,
          vk,
          VaultIndex(
            ceiling: _childCeiling(root, await _lowestChunkOf(root)),
            spares: root.index.spares.sublist(1),
          ),
        );
        // Order matters for crash safety: the decoy's index, then the real
        // vault's link to it (so the real vault protects the decoy's space
        // from then on), and only then the PIN slot that makes it openable.
        // An openable decoy the real vault didn't know about could later
        // overwrite real data.
        await _writeIndex(decoy);
        root.children.add(decoy);
        final link = LinkedVault(record, Uint8List.fromList(vk));
        root.index.links.add(link);
        try {
          await _commit(root);
        } catch (_) {
          root.children.remove(decoy);
          root.index.links.remove(link);
          moved.undo();
          rethrow;
        }
        // The old copies of the moved files are free now: overwrite them.
        await _shredAfterCommit(extentsFromChunks(moved.from));
        await _writePinSlot(record, kek, vk);
      } finally {
        keys.wipe();
      }
    });
  }

  /// What a decoy does when its user "sets up a decoy" (or changes or
  /// removes one) in Settings. A decoy must look like a lone real vault,
  /// which offers that, but a decoy can't safely create a vault of its own:
  /// it can't see which records and chunks the real vault uses. So it does
  /// the same work (one key derivation, so it takes as long) and records the
  /// "decoy" in its own settings, without creating anything. The PIN it was
  /// given opens nothing. It refuses only what a lone vault would refuse:
  /// its own PIN. Never reveals whether [pin] opens another vault.
  Future<void> standInDecoySetup(Uint8List? pin, {required bool shown}) {
    return _locked(() async {
      final root = _r;
      if (hasDecoy) throw StateError(Tx.thisVaultHasARealDecoy);
      if (shown) {
        if (pin == null) throw ArgumentError('a PIN is needed');
        _crypto.checkNewPin(pin);
        final keys = await _derive(pin);
        try {
          final hit = await _findPinRecord(keys);
          if (hit != null) CryptoPrimitives.wipe(hit.vk);
          if (hit != null && hit.record == root.record) throw CredentialInUseException();
          // The same hardware work a real decoy's PIN slot costs.
          await _writeKey(keys);
        } finally {
          keys.wipe();
        }
      }
      root.index.extras[standInDecoyKey] = shown;
      if (!shown) root.index.extras.remove(standInDecoyKey);
      await _commit(root);
    });
  }

  static final String standInDecoyKey = Tx.decoyShown;

  /// Whether this vault shows a decoy in Settings: a real one it hosts, or
  /// the stand-in of a vault with no record left to give one.
  bool get showsDecoy => hasDecoy || _r.index.extras[standInDecoyKey] == true;

  Future<void> changeDecoyPin(Uint8List pin) =>
      _locked(() => _setPin(_decoy, pin));

  /// Deletes the decoy vault and shreds everything it stored.
  /// Removes this vault's decoy, with any decoy inside it.
  Future<void> removeDecoy() {
    return _locked(() async {
      final root = _r;
      if (root.children.isEmpty && root.damaged.isNotEmpty) return _removeDamagedDecoy(root);
      final decoy = _decoy;
      final chunks =
          decoy.selfAndDescendants.expand((v) => v.usedChunks).toList()..sort();
      // First make every PIN below this vault stop working, so a crash at
      // any later point can't leave an openable vault this one no longer
      // protects. Superblocks stay until the unlink is committed (this vault
      // still needs them to load the decoy until then).
      await _disableSpareRecords(root);
      root.children.remove(decoy);
      root.index.links.removeWhere((l) => l.record == decoy.record);
      _holdUntilShredded(extentsFromChunks(chunks));
      await _commit(root);
      await _wipeSpareRecords(root);
      await _shredAfterCommit(extentsFromChunks(chunks));
      decoy.wipe();
    });
  }

  /// Every record this vault gave away (to its decoy and the decoy's own):
  /// the PIN and duress slots, so none of them opens any more.
  Future<void> _disableSpareRecords(_OpenVault v) async {
    for (final r in v.index.spares) {
      await _fillRandom(ContainerLayout.recordOffset(r) + ContainerLayout.pinSlotOffset, ContainerLayout.pinSlotLen);
      await _fillRandom(ContainerLayout.recordOffset(r) + ContainerLayout.pendingPinSlotOffset, ContainerLayout.pinSlotLen);
      await _fillRandom(ContainerLayout.recordOffset(r) + ContainerLayout.duressSlotOffset, ContainerLayout.duressSlotLen);
    }
    await _raf.flush();
  }

  /// ... and then the whole records, once nothing needs their superblocks.
  Future<void> _wipeSpareRecords(_OpenVault v) async {
    for (final r in v.index.spares) {
      try {
        await _fillRandom(ContainerLayout.recordOffset(r), ContainerLayout.recordSize);
      } catch (_) {}
    }
  }

  // ─── Stop code (locked upload) ──────────────────────────────────

  /// The tag the upload queue keeps to recognise [code] on the lock screen:
  /// a MAC under the code's PIN key, so checking it there costs nothing
  /// extra and the queue never holds anything the code can be guessed from
  /// off the phone. [code] must open nothing (no PIN or duress PIN).
  Future<Uint8List> stopTag(Uint8List code) {
    return _locked(() async {
      final keys = await _derive(code);
      try {
        if (await _pinInUse(keys)) throw CredentialInUseException();
        // Awaited here: the key is wiped as soon as this block is left.
        return await stopTagFor(await _writeKey(keys));
      } finally {
        keys.wipe();
      }
    });
  }

  static Future<Uint8List> stopTagFor(Uint8List kek) => CryptoPrimitives.hmacSha256(kek, utf8.encode(Tx.undertowStop));

  // ─── Duress PIN ─────────────────────────────────────────────────

  /// Sets (or replaces) the duress PIN (Stage 4d). Typed at the lock screen
  /// it opens nothing: everything on the phone is erased (every vault in
  /// the container, decoys included; see VaultService.eraseEverything).
  /// Any vault may set one; no decoy is needed.
  ///
  /// The slot holds 32 random bytes sealed under the duress PIN's key: only
  /// whether it opens matters. (Before Stage 4d it held this vault's key,
  /// and needed a decoy to open in its place.) The PIN must open nothing
  /// else, as any new PIN.
  Future<void> setDuressPin(Uint8List pin) {
    return _locked(() async {
      final root = _r;
      _crypto.checkNewPin(pin);
      final keys = await _derive(pin);
      try {
        if (await _pinInUse(keys, ownDuress: root.record)) throw CredentialInUseException();
        final kek = await _writeKey(keys);
        // Tests' legacy writes make the slot an earlier version made.
        final marker = _crypto.legacyWrites
            ? Uint8List.fromList(root.vk)
            : CryptoPrimitives.randomBytes(CryptoPrimitives.keyLen);
        final sealed = await CryptoPrimitives.seal(kek, marker, _aadDuress(root.record));
        CryptoPrimitives.wipe(marker);
        _writeAt(ContainerLayout.recordOffset(root.record) + ContainerLayout.duressSlotOffset, sealed);
        await _raf.flush();
      } finally {
        keys.wipe();
      }
      root.index.extras[duressKey] = true;
      root.index.extras.remove(duressNoticeKey);
      if (_crypto.legacyWrites) {
        root.index.extras.remove(duressV2Key);
        root.index.extras.remove(duressEraseKey);
      } else {
        root.index.extras[duressV2Key] = true;
        root.index.extras[duressEraseKey] = true;
      }
      await _commit(root);
    });
  }

  Future<void> removeDuressPin() {
    return _locked(() async {
      await _clearDuressSlot(_r);
      await _commit(_r);
    });
  }

  Future<void> _clearDuressSlot(_OpenVault v) async {
    await _fillRandom(ContainerLayout.recordOffset(v.record) + ContainerLayout.duressSlotOffset, ContainerLayout.duressSlotLen);
    await _raf.flush();
    v.index.extras.remove(duressKey);
    v.index.extras.remove(duressV2Key);
    v.index.extras.remove(duressEraseKey);
    v.index.extras.remove(duressNoticeKey);
  }

  /// The record whose duress slot opens with one of [keys], and what the
  /// slot held (a vault key if set before Stage 4d; random bytes since).
  /// Tries every record with every key, like [_findPinRecord].
  Future<(int, Uint8List)?> _findDuressSlot(PinKeys keys) async {
    debugDuressScans++;
    (int, Uint8List)? hit;
    for (var r = 0; r < ContainerLayout.recordCount; r++) {
      final raw = _readAt(
        _raf,
        ContainerLayout.recordOffset(r) + ContainerLayout.duressSlotOffset,
        ContainerLayout.duressSlotLen,
      );
      for (final kek in keys.all) {
        final vk = await CryptoPrimitives.tryOpen(kek, raw, _aadDuress(r));
        if (vk == null) continue;
        if (hit == null) {
          hit = (r, vk);
        } else {
          CryptoPrimitives.wipe(vk);
        }
      }
    }
    return hit;
  }

  /// Whether [kek] opens a PIN slot, or a duress slot other than
  /// [ownDuress]'s (a new PIN must open nothing else).
  Future<bool> _pinInUse(PinKeys keys, {int? ownDuress}) async {
    final hit = await _findPinRecord(keys);
    if (hit != null) {
      CryptoPrimitives.wipe(hit.vk);
      return true;
    }
    final d = await _findDuressSlot(keys);
    if (d != null) {
      CryptoPrimitives.wipe(d.$2);
      if (d.$1 != ownDuress) return true;
    }
    return false;
  }

  /// Moves [v]'s files to the highest chunks of its space (free ones, or
  /// its own already there), so the decoy it's about to host gets the
  /// bottom. Writes only free chunks, and keeps the old copies reserved:
  /// until [v]'s next commit its index on disk still points at them, so a
  /// crash loses nothing. [undo] restores the in-memory index if that
  /// commit fails.
  Future<({List<int> from, void Function() undo})> _moveToTop(_OpenVault v, void Function(double)? onProgress) async {
    final own = <int>[
      for (final e in v.index.entries)
        for (final x in e.extents) ...x.chunks,
    ];
    if (own.isEmpty) return (from: const <int>[], undo: () {});
    final ownSet = own.toSet();
    while (true) {
      final total = await _raf.length() ~/ ContainerLayout.chunkSize;
      final busy = <int>{0, ..._reserved};
      for (final w in v.selfAndDescendants.skip(1)) {
        busy.addAll(w.usedChunks);
      }
      for (final x in v.indexExtents) {
        busy.addAll(x.chunks);
      }
      final ceiling = v.index.ceiling;
      final g = v.index.grownFrom;
      final safe = v.safe;
      bool mayUse(int c) =>
          !busy.contains(c) &&
          (c < ceiling || (g != null && c >= g)) &&
          (safe == null || c >= v.safeFrom || safe.contains(c));
      final desired = <int>[];
      for (var c = total - 1; c >= 1 && desired.length < own.length; c--) {
        if (mayUse(c)) desired.add(c);
      }
      if (desired.length < own.length) {
        await _grow(total, own.length - desired.length);
        v.index.grownFrom ??= total;
        continue;
      }
      final desiredSet = desired.toSet();
      final targets = desired.where((c) => !ownSet.contains(c)).toList()..sort();
      final movers = own.where((c) => !desiredSet.contains(c)).toList()..sort();
      final map = <int, int>{
        for (var i = 0; i < movers.length; i++) movers[i]: targets[i],
      };
      for (var i = 0; i < movers.length; i++) {
        final bytes = _readAt(_raf, ContainerLayout.chunkOffset(movers[i]), ContainerLayout.chunkSize);
        _writeAt(ContainerLayout.chunkOffset(map[movers[i]]!), bytes);
        if (i % 64 == 63) {
          await _raf.flush();
          onProgress?.call(i / movers.length);
        }
      }
      await _raf.flush();
      onProgress?.call(1);
      _reserved.addAll(targets);
      _rootReserved.addAll(targets);
      _holdUntilShredded(extentsFromChunks(movers));
      final before = List.of(v.index.entries);
      for (var k = 0; k < v.index.entries.length; k++) {
        final e = v.index.entries[k];
        if (e.extents.isEmpty) continue;
        final chunks = [for (final x in e.extents) ...x.chunks].map((c) => map[c] ?? c).toList();
        // Everything else stays: a released item keeps its record.
        v.index.entries[k] = e.movedTo(extentsFromChunks(chunks));
      }
      return (
        from: movers,
        undo: () => v.index.entries
          ..clear()
          ..addAll(before),
      );
    }
  }

  /// A decoy whose index can't be read: its PIN stops working and the link
  /// goes. Its chunks can't be told apart, so they aren't shredded; they're
  /// encrypted under a key that's forgotten, and get reused over time.
  Future<void> _removeDamagedDecoy(_OpenVault root) async {
    final link = root.damaged.first;
    // Any decoy inside it can't be seen either: all the records this vault
    // gave away go.
    if (!root.index.spares.contains(link.record)) root.index.spares.add(link.record);
    await _disableSpareRecords(root);
    root.index.links.removeWhere((l) => l.record == link.record);
    root.damaged.remove(link);
    await _commit(root);
    await _wipeSpareRecords(root);
    CryptoPrimitives.wipe(link.vaultKey);
  }

  _OpenVault get _decoy {
    final root = _live;
    if (root.children.isEmpty) {
      if (root.damaged.isNotEmpty) throw VaultCorruptedException(Tx.theDecoyIsDamagedRemoveIt);
      throw StateError(Tx.noDecoy);
    }
    return root.children.first;
  }

  /// Writes a copy of the whole container for moving it to another phone or
  /// app: [writeCopy] copies the container file, putting [slot] at
  /// [slotOffset] in the copy. The slot holds this vault's key and its
  /// decoy's, sealed under the returned transfer code; another install can't
  /// use the PIN slots (they're bound to this phone's hardware), so it opens
  /// them with the code instead and sets PINs of its own. Nothing in this
  /// container changes, and no other write happens during the copy.
  ///
  /// Anyone with the copy and the code can open these vaults without a PIN:
  /// the code is shown once and never stored.
  ///
  /// [abort] is called if the vault is locked during the copy; it should
  /// make [writeCopy] stop and fail at once (the copy is then of no use: its
  /// code is never returned).
  Future<Uint8List> exportForTransfer(
    Future<void> Function(int slotOffset, Uint8List slot) writeCopy, {
    void Function()? abort,
  }) {
    return _locked(() async {
      // Queued before a lock, but not started: don't start.
      if (_closing) throw lockedDuring('copy out');
      // Not built for a vault spread over shells (SHELLS_DESIGN §9): the
      // copy would hold only the main piece.
      if (hasShells) throw const MoveSpreadVaultException();
      final root = _r;
      final code = CryptoPrimitives.randomBytes(16);
      final vaults = [
        {'r': root.record, 'k': base64Encode(root.vk)},
        for (final c in root.selfAndDescendants.skip(1)) {'r': c.record, 'k': base64Encode(c.vk)},
      ];
      final json = utf8.encode(jsonEncode({'v': 1, Tx.vaults: vaults}));
      final plain = Uint8List(ContainerLayout.transferSlotPlain);
      plain[0] = json.length >> 8;
      plain[1] = json.length & 0xff;
      plain.setRange(2, 2 + json.length, json);
      final key = await VaultContainer._transferKey(code, _salt);
      final sealed = await CryptoPrimitives.seal(key, plain, utf8.encode(VaultContainer._transferInfo));
      CryptoPrimitives.wipe(key);
      CryptoPrimitives.wipe(plain);
      await _raf.flush();
      if (abort != null) _onAbort.add(abort);
      try {
        await writeCopy(ContainerLayout.transferSlotOffset, sealed);
      } catch (_) {
        CryptoPrimitives.wipe(code);
        rethrow;
      } finally {
        if (abort != null) _onAbort.remove(abort);
      }
      if (_closing) {
        // The copy finished, but the vault locked meanwhile: the code is
        // not handed out.
        CryptoPrimitives.wipe(code);
        throw lockedDuring('copy out');
      }
      return code;
    });
  }

  /// Stage 4e: how many files moving this vault makes (1 without shells).
  int get movePartCount {
    final store = _store;
    if (store == null) return 1;
    return MoveParts.plan(store.lengthSync(), store.mainEnd, _crypto.pieceSizes.fill, const []).count;
  }

  /// Stage 4e: the move of a vault spread over storage shells, in parts,
  /// none larger than the fill (3 GB). The vault is read through the piece
  /// layer, so missing shells are rebuilt on the fly. Part 1 is the main
  /// piece, with the transfer slot; the others follow in order. [open]
  /// gives a sink for each part (index from 0); the others are written
  /// first, so the slot can hold each one's length and hash. A failure, or
  /// a lock meanwhile, discards every part written; the code is returned
  /// only once all are closed. Nothing in this vault changes.
  Future<Uint8List> exportPartsForTransfer(
    Future<MovePartSink> Function(int index, int count) open, {
    void Function(double progress)? onProgress,
  }) {
    return _locked(() async {
      if (_closing) throw lockedDuring('copy out');
      final store = _store ?? (throw StateError('not spread over storage pieces'));
      final length = store.lengthSync();
      final empty = MoveParts.plan(length, store.mainEnd, _crypto.pieceSizes.fill, const []);
      final (_, firstEnd) = empty.rangeOf(0);
      if (firstEnd > _crypto.pieceSizes.cap) throw StateError('the main piece is larger than a part may be');
      final count = empty.count;
      final sinks = <MovePartSink>[];
      final hashes = <String>[];
      Uint8List? code;
      try {
        for (var k = 1; k < count; k++) {
          final sink = await open(k, count);
          sinks.add(sink);
          final (from, to) = empty.rangeOf(k);
          final h = Sha256().newHashSink();
          for (var at = from; at < to; at += VaultContainer._moveBlock) {
            if (_closing) throw lockedDuring('copy out');
            final bytes = _readAt(_raf, at, min(VaultContainer._moveBlock, to - at));
            h.add(bytes);
            await sink.write(bytes);
            onProgress?.call(at / length);
          }
          await sink.close();
          h.close();
          hashes.add(VaultContainer._hex((await h.hash()).bytes));
        }
        final parts = MoveParts.plan(length, store.mainEnd, _crypto.pieceSizes.fill, hashes);
        code = CryptoPrimitives.randomBytes(16);
        final slot = await _transferSlot(code, parts);
        final sink = await open(0, count);
        sinks.add(sink);
        for (var at = 0; at < firstEnd; at += VaultContainer._moveBlock) {
          if (_closing) throw lockedDuring('copy out');
          final bytes = _readAt(_raf, at, min(VaultContainer._moveBlock, firstEnd - at));
          // The slot goes into the copy only, where it falls in this block.
          const so = ContainerLayout.transferSlotOffset;
          for (var i = max(at, so); i < min(at + bytes.length, so + slot.length); i++) {
            bytes[i - at] = slot[i - so];
          }
          await sink.write(bytes);
          onProgress?.call(at / length);
        }
        await sink.close();
        CryptoPrimitives.wipe(slot);
        if (_closing) throw lockedDuring('copy out');
        return code;
      } catch (_) {
        if (code != null) CryptoPrimitives.wipe(code);
        for (final s in sinks) {
          try {
            await s.discard();
          } catch (_) {}
        }
        rethrow;
      }
    });
  }

  /// The sealed transfer slot for [code]: this vault and every vault below
  /// it, and the parts of a copy in parts.
  Future<Uint8List> _transferSlot(Uint8List code, MoveParts? parts) async {
    final root = _r;
    final vaults = [
      {'r': root.record, 'k': base64Encode(root.vk)},
      for (final c in root.selfAndDescendants.skip(1)) {'r': c.record, 'k': base64Encode(c.vk)},
    ];
    final json = utf8.encode(jsonEncode({'v': 1, Tx.vaults: vaults, 'p': ?parts?.toJson()}));
    if (json.length > ContainerLayout.transferSlotPlain - 2) throw StateError('transfer slot too large');
    final plain = Uint8List(ContainerLayout.transferSlotPlain);
    plain[0] = json.length >> 8;
    plain[1] = json.length & 0xff;
    plain.setRange(2, 2 + json.length, json);
    final key = await VaultContainer._transferKey(code, _salt);
    try {
      return await CryptoPrimitives.seal(key, plain, utf8.encode(VaultContainer._transferInfo));
    } finally {
      CryptoPrimitives.wipe(key);
      CryptoPrimitives.wipe(plain);
    }
  }

  /// Tests: each loaded vault's record, index chunks and all chunks.
  Map<int, ({List<int> index, List<int> all})> get debugChunks => {
        for (final v in _r.selfAndDescendants)
          v.record: (index: v.indexExtents.expand((e) => e.chunks).toList(), all: v.usedChunks.toList()),
      };

  /// Tests only: puts [entry] into the open vault's index as it is (in
  /// place of the item with its id, if there is one) and commits, without
  /// writing or shredding any file data. For building entries the app
  /// itself never makes, such as a file entry whose key is missing.
  Future<void> debugPutEntry(IndexEntry entry) => _locked(() async {
        final root = _r;
        final i = root.index.entries.indexWhere((e) => e.item.id == entry.item.id);
        if (i < 0) {
          root.index.entries.insert(0, entry);
        } else {
          root.index.entries[i] = entry;
        }
        await _commit(root);
      });

  /// Tests: the vault's allocation restriction while a decoy is damaged.
  ({Set<int>? safe, int safeFrom}) get debugSafeArea => (safe: _r.safe, safeFrom: _r.safeFrom);

  /// Tests: the process ends now (Stage 4e kill tests): the files are
  /// closed without another write, and the session is unusable.
  void debugDropFiles() {
    _closed = true;
    final r = _raf;
    if (r is PieceStore) {
      r.debugDrop();
    } else {
      r.closeSync();
    }
  }

  /// Locks the vault: wipes keys from memory and closes the file.
  Future<void> close() async {
    if (_closing || _closed) return;
    _closing = true;
    // A long native copy (moving the vault out) is told to stop now.
    for (final abort in List.of(_onAbort)) {
      try {
        abort();
      } catch (_) {}
    }
    // Everything queued so far finishes first (saves included); a long
    // import stops at its next batch. The vault service already handed out
    // its last reference to this session, so nothing new arrives except
    // reads from a viewer that is closing, and those are refused once
    // [_closed] is set below.
    try {
      await _tail;
    } catch (_) {}
    // Exports stop at their next batch and delete what they had written.
    await Future.wait(List.of(_running));
    try {
      await _tail;
    } catch (_) {}
    _closed = true;
    _root?.wipe();
    _root = null;
    CryptoPrimitives.wipe(_salt);
    CryptoPrimitives.wipe(_mapKey);
    await _raf.close();
  }

  // ─── Internals: records ─────────────────────────────────────────

  /// The record whose PIN slot opens with one of [keys]. Always tries every
  /// record, both slot positions and every key, so timing doesn't reveal
  /// which records are in use or which key matched.
  Future<_PinHit?> _findPinRecord(PinKeys keys) async {
    _PinHit? hit;
    for (var r = 0; r < ContainerLayout.recordCount; r++) {
      for (final at in const [ContainerLayout.pinSlotOffset, ContainerLayout.pendingPinSlotOffset]) {
        final slot = _readAt(_raf, ContainerLayout.recordOffset(r) + at, ContainerLayout.pinSlotLen);
        for (final kek in keys.all) {
          final vk = await CryptoPrimitives.tryOpen(kek, slot, _aadPin(r));
          if (vk == null) continue;
          if (hit == null) {
            final current = keys.current != null && identical(kek, keys.current);
            hit = (record: r, vk: vk, rewrite: !current || at != ContainerLayout.pinSlotOffset);
          } else {
            CryptoPrimitives.wipe(vk);
          }
        }
      }
    }
    return hit;
  }

  /// One guess at the lock screen: [_findPinRecord], and what a PIN that
  /// opens nothing means instead (see [VaultContainer.unlockWithPin]).
  Future<_PinHit?> _lookUp(PinKeys keys, Future<void> Function(Uint8List stopTag)? onNoMatch) async {
    final hit = await _findPinRecord(keys);
    // Always looked for, so that every guess costs the same.
    final duress = await _findDuressSlot(keys);
    if (duress != null) CryptoPrimitives.wipe(duress.$2);
    if (hit != null) return hit;
    if (duress != null) throw const DuressPinEntered();
    if (onNoMatch != null) {
      // A stop code set before or after the upgrade: either tag.
      for (final kek in keys.all) {
        try {
          await onNoMatch(await VaultSession.stopTagFor(kek));
        } catch (_) {}
      }
    }
    // Only the pre-3.4 key could be tried: whether this PIN opens a slot
    // under the current key can't be known. An error, not "no".
    final unknown = _hwUnknown;
    if (unknown != null) throw unknown;
    return null;
  }

  /// Writes [record]'s PIN slot without a moment where neither the old nor
  /// the new slot is whole on disk: first into the record's pending
  /// position (flushed), then over the slot itself (flushed), then the
  /// pending position goes back to random bytes. Unlocking tries both
  /// positions.
  Future<void> _writePinSlot(int record, Uint8List kek, Uint8List vk) async {
    final sealed = await CryptoPrimitives.seal(kek, vk, _aadPin(record));
    final base = ContainerLayout.recordOffset(record);
    _writeAt(base + ContainerLayout.pendingPinSlotOffset, sealed);
    await _raf.flush();
    _maybeCrash('pending');
    _writeAt(base + ContainerLayout.pinSlotOffset, sealed);
    await _raf.flush();
    _maybeCrash('main');
    await _fillRandom(base + ContainerLayout.pendingPinSlotOffset, ContainerLayout.pinSlotLen);
    await _raf.flush();
  }

  Future<void> _setPin(_OpenVault v, Uint8List pin) async {
    _crypto.checkNewPin(pin);
    final keys = await _derive(pin);
    try {
      final hit = await _findPinRecord(keys);
      if (hit != null) CryptoPrimitives.wipe(hit.vk);
      if (hit != null && hit.record != v.record) throw CredentialInUseException();
      final duress = await _findDuressSlot(keys);
      if (duress != null) {
        CryptoPrimitives.wipe(duress.$2);
        throw CredentialInUseException();
      }
      await _writePinSlot(v.record, await _writeKey(keys), v.vk);
    } finally {
      keys.wipe();
    }
  }

  // ─── Internals: index load / commit ─────────────────────────────

  Future<void> _loadRoot(int record, Uint8List vk) async {
    final root = await _loadVault(record, vk, depth: 0);
    _root = root;
    // Keep the decoys' ceilings in step (e.g. after this vault freed space,
    // or a decoy grew the container on its own), and rewrite indexes still
    // in format 1.
    await _locked(() async {
      if (_takeOverGrownSpace(root) || root.migrated) {
        await _commit(root);
      } else {
        await _syncDescendants(root);
      }
    });
  }

  Future<_OpenVault> _loadVault(
    int record,
    Uint8List vk, {
    required int depth,
  }) async {
    if (depth > ContainerLayout.recordCount) {
      throw VaultCorruptedException('link cycle');
    }
    final v = await _OpenVault.fresh(
      record,
      vk,
      VaultIndex(ceiling: 0),
    );
    int? bestGen;
    Map<String, dynamic>? best;
    var bestSlot = 0;
    for (var s = 0; s < 2; s++) {
      final raw = _readAt(
        _raf,
        ContainerLayout.recordOffset(record) + ContainerLayout.superOffsets[s],
        ContainerLayout.superSlotLen,
      );
      final plain = await CryptoPrimitives.tryOpen(
        v.superKey,
        raw,
        _aadSuper(record, s),
      );
      if (plain == null) continue;
      final len = (plain[0] << 8) | plain[1];
      final sb =
          jsonDecode(utf8.decode(plain.sublist(2, 2 + len)))
              as Map<String, dynamic>;
      final gen = sb['g'] as int;
      if (bestGen == null || gen > bestGen) {
        bestGen = gen;
        best = sb;
        bestSlot = s;
      }
    }
    if (best == null) throw VaultCorruptedException('no valid superblock');
    v.gen = bestGen!;
    v.slot = bestSlot;
    v.indexExtents = (best['e'] as List).map(Extent.fromJson).toList();
    final byteLen = best['l'] as int;

    final chunks = v.indexExtents.expand((e) => e.chunks).toList();
    final out = BytesBuilder(copy: false);
    final sealed = <Uint8List>[];
    final aads = <List<int>>[];
    for (var seq = 0; seq < chunks.length; seq++) {
      final last = seq == chunks.length - 1;
      final plainLen = last
          ? byteLen - seq * ContainerLayout.chunkPayload
          : ContainerLayout.chunkPayload;
      if (plainLen < 0 || plainLen > ContainerLayout.chunkPayload) {
        throw VaultCorruptedException('index length mismatch');
      }
      sealed.add(
        _readAt(
          _raf,
          ContainerLayout.chunkOffset(chunks[seq]),
          plainLen + ContainerLayout.sealOverhead,
        ),
      );
      aads.add(_aadIndex(v.gen, seq, last));
    }
    for (final part in await _crypto.bulk.openChunks(
      v.indexKey,
      sealed,
      aads,
    )) {
      out.add(part);
    }
    v.index = VaultIndex.decode(out.takeBytes());
    if (v.index.version == 1) {
      // Format 1 marked the real vault ("t"). It was set up alone and used
      // the whole file: it keeps all of it, and every other record is its
      // own to give. A format 1 decoy keeps its ceiling and has none.
      if (v.index.legacyRealVault == true) {
        v.index.ceiling = await _raf.length() ~/ ContainerLayout.chunkSize;
        v.index.grownFrom = null;
        v.index.spares = _otherRecords(record);
      }
      v.index.version = 2;
      v.migrated = true;
    }
    for (final link in v.index.links) {
      try {
        v.children.add(
          await _loadVault(
            link.record,
            Uint8List.fromList(link.vaultKey),
            depth: depth + 1,
          ),
        );
      } catch (_) {
        // A damaged decoy must not lock its owner out of its own data.
        v.damaged.add(link);
      }
    }
    if (v.damaged.isNotEmpty) {
      v.safe = v.usedChunks.toSet();
      v.safeFrom = await _raf.length() ~/ ContainerLayout.chunkSize;
    }
    return v;
  }

  /// Persists [v]'s index, then (for the real vault) keeps its decoy's
  /// allocation ceiling below every chunk the real vault uses.
  ///
  /// Once the root superblock is written the change is committed: anything
  /// after that (moving the decoy's ceiling up, shredding the old index) is
  /// best effort and never throws, so callers only ever roll back changes
  /// that didn't reach the disk.
  Future<void> _commit(_OpenVault v) async {
    await _writeIndex(v);
    if (identical(v, _root)) {
      try {
        onCommitted?.call(v.gen);
      } catch (_) {}
    }
    v.migrated = false;
    if (identical(v, _root)) {
      try {
        await _syncDescendants(v);
      } catch (_) {
        // Lowering a ceiling happens before any data is written (in
        // _allocate); here they only go up, so leaving them is safe.
      }
    }
  }

  /// The ceiling for [v]'s decoy: below [v]'s lowest chunk [low], and inside
  /// [v]'s own space, which may have a gap belonging to vaults above [v].
  int _childCeiling(_OpenVault v, int low) {
    final g = v.index.grownFrom;
    if (g != null && g <= v.index.ceiling) return low; // no gap
    return min(low, v.index.ceiling);
  }

  /// Down the chain of decoys below [root]: each one's ceiling becomes the
  /// lowest chunk of any vault above it (inside their space), and the space
  /// it grew on its own is no longer its alone.
  Future<void> _syncDescendants(_OpenVault root) async {
    var limit = _childCeiling(root, await _lowestChunkOf(root));
    var parent = root;
    while (parent.children.isNotEmpty) {
      final child = parent.children.first;
      if (child.index.ceiling != limit || child.index.grownFrom != null || child.migrated) {
        child.index.ceiling = limit;
        child.index.grownFrom = null;
        await _writeIndex(child);
        child.migrated = false;
      }
      limit = min(limit, await _lowestChunkOf(child));
      parent = child;
    }
  }

  /// A decoy below [root] grew the file on its own: from there to the end
  /// there are only its chunks (known here) and free ones, since any vault
  /// above it that used some would have taken that space back first (see
  /// [_allocate]). So [root] may use that space too. True if [root]'s index
  /// changed.
  bool _takeOverGrownSpace(_OpenVault root) {
    int? grown;
    for (final v in root.selfAndDescendants.skip(1)) {
      final g = v.index.grownFrom;
      if (g != null && (grown == null || g < grown)) grown = g;
    }
    final mine = root.index.grownFrom;
    if (grown == null || (mine != null && mine <= grown)) return false;
    root.index.grownFrom = grown;
    return true;
  }

  /// The lowest chunk [v] uses (or the container end if it uses none),
  /// counting chunks picked for it in this operation but not chunks picked
  /// for its decoy or freed ones waiting to be shredded.
  Future<int> _lowestChunkOf(_OpenVault v) async {
    var low = await _raf.length() ~/ ContainerLayout.chunkSize;
    for (final c in v.usedChunks) {
      if (c < low) low = c;
    }
    if (identical(v, _root)) {
      for (final c in _rootReserved) {
        if (c < low) low = c;
      }
    }
    return low;
  }

  /// Copy-on-write index update: new index chunks first, then the
  /// superblock in the *other* slot, then shred the old index chunks.
  Future<void> _writeIndex(_OpenVault v) async {
    final plain = v.index.encode();
    final n = max(1, (plain.length / ContainerLayout.chunkPayload).ceil());
    final chunks = await _allocate(v, n);
    final gen = v.gen + 1;
    final plains = <Uint8List>[];
    final aads = <List<int>>[];
    for (var seq = 0; seq < n; seq++) {
      final start = seq * ContainerLayout.chunkPayload;
      final end = min(plain.length, start + ContainerLayout.chunkPayload);
      plains.add(Uint8List.sublistView(plain, start, end));
      aads.add(_aadIndex(gen, seq, seq == n - 1));
    }
    final fulls = await _crypto.bulk.sealChunks(
      v.indexKey,
      plains,
      aads,
      ContainerLayout.chunkSize,
    );
    for (var seq = 0; seq < n; seq++) {
      _writeAt(ContainerLayout.chunkOffset(chunks[seq]), fulls[seq]);
    }
    await _raf.flush();

    final extents = extentsFromChunks(chunks);
    final sbJson = utf8.encode(
      jsonEncode({
        'g': gen,
        'l': plain.length,
        'e': extents.map((e) => e.toJson()).toList(),
      }),
    );
    if (sbJson.length > ContainerLayout.superPlainLen - 2) {
      throw VaultCorruptedException('index too fragmented');
    }
    final sbPlain = Uint8List(ContainerLayout.superPlainLen);
    sbPlain[0] = sbJson.length >> 8;
    sbPlain[1] = sbJson.length & 0xff;
    sbPlain.setRange(2, 2 + sbJson.length, sbJson);
    final slot = 1 - v.slot;
    final sealed = await CryptoPrimitives.seal(
      v.superKey,
      sbPlain,
      _aadSuper(v.record, slot),
    );
    _writeAt(
      ContainerLayout.recordOffset(v.record) +
          ContainerLayout.superOffsets[slot],
      sealed,
    );
    await _raf.flush();

    // Committed. From here on nothing may throw.
    final old = v.indexExtents;
    v.indexExtents = extents;
    v.gen = gen;
    v.slot = slot;
    CryptoPrimitives.wipe(plain);
    try {
      await _shred(old);
    } catch (_) {
      // The old index stays unreadable without its superblock; its chunks
      // are free and get overwritten by later use.
    }
  }

  // ─── Internals: allocation ──────────────────────────────────────

  /// Which of the container's [total] chunks are free for [root] to use.
  bool Function(int) _allowedChunks(_OpenVault root, int total) {
    final used = Uint8List(total);
    used[0] = 1;
    for (final v in root.selfAndDescendants) {
      for (final c in v.usedChunks) {
        if (c < total) used[c] = 1;
      }
    }
    for (final c in _reserved) {
      if (c < total) used[c] = 1;
    }
    final safe = root.safe;
    return (c) {
      if (used[c] == 1) return false;
      // A linked vault that couldn't be read may own any chunk this vault
      // didn't own already: only those, or fresh space, are safe.
      if (safe != null && c < root.safeFrom && !safe.contains(c)) return false;
      final ceiling = root.index.ceiling;
      final grown = root.index.grownFrom;
      return c < ceiling || (grown != null && c >= grown);
    };
  }

  /// Picks [n] free chunks for [target], growing the container if needed.
  /// Returned in ascending order; data is written in that order.
  Future<List<int>> _allocate(_OpenVault target, int n) async {
    final root = _live;
    // Every vault keeps to its own space: below its ceiling, or in space it
    // grew itself. Any vault may be another's decoy without knowing it.
    while (true) {
      final total = await _raf.length() ~/ ContainerLayout.chunkSize;
      final allowed = _allowedChunks(root, total);
      final safe = root.safe;

      final picked = <int>[];
      if (target.index.topDown) {
        for (var c = total - 1; c >= 1 && picked.length < n; c--) {
          if (allowed(c)) picked.add(c);
        }
      } else {
        for (var c = 1; c < total && picked.length < n; c++) {
          if (allowed(c)) picked.add(c);
        }
      }

      if (picked.length == n) {
        picked.sort();
        safe?.addAll(picked);
        _reserved.addAll(picked);
        if (identical(target, root)) _rootReserved.addAll(picked);
        // About to write inside the space of a decoy below [target]: lower
        // its ceiling *first*, so a crash can never leave the decoy free to
        // overwrite these chunks.
        for (final child in target.selfAndDescendants.skip(1).toList()) {
          final low = picked.first;
          final grown = child.index.grownFrom;
          if (low < child.index.ceiling ||
              (grown != null && picked.last >= grown)) {
            final oldCeiling = child.index.ceiling;
            child.index.ceiling = min(oldCeiling, low);
            child.index.grownFrom = null;
            try {
              await _writeIndex(child);
            } catch (_) {
              // Not lowered on disk, so not in memory either: otherwise a
              // retry would write real data below the decoy's stored
              // ceiling with nothing on disk protecting it.
              child.index.ceiling = oldCeiling;
              child.index.grownFrom = grown;
              rethrow;
            }
          }
        }
        return picked;
      }

      await _grow(total, n - picked.length);
      // The new space is this vault's own (see VaultIndex.grownFrom).
      root.index.grownFrom ??= total;
    }
  }

  /// What the container may still grow by, in bytes, with the pieces it has.
  int _growthLeft(int length) => max(0, _store?.roomLeft ?? PieceStore.header + _crypto.pieceSizes.fill - length);

  /// Grows the container, of [total] chunks now, by [needed] chunks at
  /// least: by whole steps ([VaultCrypto.growChunks]), or where there isn't
  /// that much, by the largest part of a step there is room for. Looked at
  /// beforehand: a step half written would fill the phone and be of no use.
  Future<void> _grow(int total, int needed) async {
    final length = total * ContainerLayout.chunkSize;
    final free = await _crypto.phoneFree?.call();
    final left = _growthLeft(length), least = _crypto.leastGrowChunks;
    var step = _crypto.growChunks;
    while (true) {
      final bytes = max(1, (needed + step - 1) ~/ step) * step * ContainerLayout.chunkSize;
      final phoneHasIt = free == null || (_store?.costOfGrowing(length, bytes) ?? bytes) + VaultRoom.spareBytes <= free;
      // Too large for the pieces, even so: refused there, with how many more
      // it takes.
      if ((phoneHasIt && bytes <= left) || (step <= least && bytes > left)) {
        await _fillRandom(length, bytes);
        await _raf.flush();
        return;
      }
      if (step <= least) throw const PhoneFullException();
      step = max(least, step ~/ 2);
    }
  }

  // ─── Internals: raw IO ──────────────────────────────────────────

  /// Chunks sealed or opened per native call (16 × 64 KiB = 1 MiB).
  static const int _batch = 16;

  // Container IO is synchronous on purpose. Each call is a sub-millisecond
  // positioned read/write, and every caller already holds [_locked]. Async
  // file calls cost an event-loop round trip each (measured at 15–30 ms on
  // an emulator), which made 64 KiB-at-a-time IO crawl.
  void _writeAt(int offset, List<int> bytes) {
    _raf.setPositionSync(offset);
    _raf.writeFromSync(bytes);
  }

  Future<void> _fillRandom(int offset, int length) async {
    final store = _store;
    if (store != null) {
      return store.fillRandom(
        offset,
        length,
        (o, n) => _crypto.bulk.fillRandom(store.main, _container.file, o, n),
        CryptoPrimitives.randomFill,
      );
    }
    // No piece is ever larger than the cap (Stage 4e): the main file stops
    // at its fill, and grows on only into shells.
    if (offset + length > PieceStore.header + _crypto.pieceSizes.fill && offset + length > await _raf.length()) {
      throw const NeedsMoreShellsException(3);
    }
    return _crypto.bulk.fillRandom(_raf, _container.file, offset, length);
  }

  /// Keeps chunks that were just freed (and are about to be shredded) out
  /// of allocation for the rest of this operation. Without this the index
  /// written on commit could land in them and then be shredded with them,
  /// leaving a vault that no longer opens.
  void _holdUntilShredded(List<Extent> extents) {
    for (final e in extents) {
      _reserved.addAll(e.chunks);
    }
  }

  /// [_shred] for chunks freed by a change that is already committed: a
  /// failure here mustn't make a finished change look failed.
  Future<void> _shredAfterCommit(List<Extent> extents) async {
    try {
      await _shred(extents);
    } catch (_) {}
  }

  /// Overwrites chunks with random data so freed space looks like any other
  /// free space and old ciphertext (and old index copies holding file keys)
  /// is gone. Flash wear-levelling means this is best effort at the physical
  /// level; the file keys are discarded either way.
  Future<void> _shred(List<Extent> extents) async {
    for (final e in extents) {
      await _fillRandom(
        ContainerLayout.chunkOffset(e.start),
        e.length * ContainerLayout.chunkSize,
      );
    }
    if (extents.isNotEmpty) await _raf.flush();
  }
}

Uint8List _readAt(RandomAccessFile raf, int offset, int length) {
  raf.setPositionSync(offset);
  final data = raf.readSync(length);
  if (data.length != length) throw VaultCorruptedException('short read');
  return data;
}

/// Reads up to [max] bytes, looping over short reads; fewer only at EOF.
Uint8List _readUpTo(RandomAccessFile raf, int max) {
  final buf = Uint8List(max);
  var got = 0;
  while (got < max) {
    final n = raf.readIntoSync(buf, got, max);
    if (n == 0) break;
    got += n;
  }
  return got == max ? buf : Uint8List.sublistView(buf, 0, got);
}

/// Stage 4e: a vault moved in parts. Part 0 is the main piece's range
/// ([0, mainEnd), or less if the container is shorter); then parts of
/// [partSize] bytes up to [length]. [hashes]: SHA-256 (hex) of parts 1 on,
/// sealed in the transfer slot with the vaults' keys.
class MoveParts {
  final int length;
  final int mainEnd;
  final int partSize;
  final List<String> hashes;
  const MoveParts(this.length, this.mainEnd, this.partSize, this.hashes);

  static MoveParts plan(int length, int mainEnd, int partSize, List<String> hashes) =>
      MoveParts(length, mainEnd, partSize, hashes);

  int get count => 1 + (length <= mainEnd ? 0 : (length - mainEnd + partSize - 1) ~/ partSize);

  (int, int) rangeOf(int k) => k == 0
      ? (0, min(length, mainEnd))
      : (mainEnd + (k - 1) * partSize, min(length, mainEnd + k * partSize));

  Map<String, Object> toJson() => {'L': length, 'm': mainEnd, 's': partSize, 'h': hashes};

  static MoveParts fromJson(Map<String, dynamic> j) =>
      MoveParts(j['L'] as int, j['m'] as int, j['s'] as int, (j['h'] as List).cast<String>());
}

/// Where one part of a move goes (a picked document on the phone; a file in tests).
abstract class MovePartSink {
  Future<void> write(Uint8List bytes);

  /// Flushed and synced.
  Future<void> close();

  /// Closed and deleted (a move that failed).
  Future<void> discard();
}
