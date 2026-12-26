// Sealed mode and pieces sealed the way versions before Stage 4b did
// (compression, Padmé, under K_piece): genuine for a phone that doesn't
// seal, but readable with the phone's own keys, so a sealed phone must
// never take one as what it sealed: not when backing up, not when checking
// before it gives up its copy (verifyForRelease).
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:sync_core/sync_core.dart';
import 'package:test/test.dart';

import 'support/memory_server.dart';

Uint8List bytes(int n, int seed) => Uint8List.fromList([for (var i = 0; i < n; i++) (i * 131 + seed * 7) & 0xff]);

void main() {
  late SyncKeys keys;
  late ReaderKeyPair reader;
  setUpAll(() async {
    keys = await SyncKeys.derive(Uint8List.fromList(List.generate(32, (i) => 3 * i)));
    reader = await ReaderKeyPair.generate();
  });

  /// A sealed phone with a full login (MemoryApi does no authentication).
  Future<SyncEngine> sealedPhone(MemoryServer s, {JournalStore? journal}) async {
    final api = MemoryApi(s, 'A')..useDevice('memory', 'A', await Ed25519().newKeyPair());
    final e = await SyncEngine.create(api: api, keys: keys, journal: journal ?? MemoryJournalStore(), sealTo: reader.publicKey);
    e.partSize = SyncEngine.maxPart * 4;
    return e;
  }

  /// Puts, under each of [file]'s piece names, the same content sealed as
  /// versions before Stage 4b sealed it (readable with K_piece).
  Future<List<String>> swapForLegacy(MemoryServer s, SyncEngine e, Uint8List data) async {
    final m = await e.manifestOf((await e.liveFiles()).single.manifestId);
    final plain = PieceCodec(keys);
    var at = 0;
    for (final (id, len) in m.pieces) {
      s.pieces[id] = await plain.sealV1(id, Uint8List.sublistView(data, at, at + len));
      at += len;
    }
    return [for (final p in m.pieces) p.$1];
  }

  test('verifyForRelease: a legacy (readable) piece where a sealed one should be is refused', () async {
    final s = MemoryServer();
    final data = bytes(300000, 1);
    final e = await sealedPhone(s);
    await e.backupSource(MemorySyncSource(data), fileId: 'f', meta: {'title': 'f', 'mime': 'video/mp4'});
    expect((await e.verifyForRelease('f', MemorySyncSource(data), meta: {'title': 'f', 'mime': 'video/mp4'})).ok, isTrue);

    await swapForLegacy(s, e, data);
    final check = await e.verifyForRelease('f', MemorySyncSource(data), meta: {'title': 'f', 'mime': 'video/mp4'});
    expect(check.ok, isFalse, reason: 'the phone could read what the server holds: nothing may be released on it');
    expect(check.refusal, ReleaseRefusal.digestMismatch);
  });

  test('backup: a legacy (readable) piece under a sealed name is replaced, never counted as genuine', () async {
    final s = MemoryServer();
    final data = bytes(200000, 2);
    final e = await sealedPhone(s);
    await e.backupSource(MemorySyncSource(data), fileId: 'f', meta: {'title': 'f'});
    final ids = await swapForLegacy(s, e, data);
    final again = await sealedPhone(s);
    await again.backupSource(MemorySyncSource(data), fileId: 'g', meta: {'title': 'g'});
    expect(again.legacyPieces, 0, reason: 'no legacy piece is accepted in sealed mode');
    expect(again.junkPieces.toSet(), ids.toSet());
    // What the server holds now is what the phone seals, so the reader can
    // open it and the phone can't.
    final readerCodec = PieceCodec(keys, readers: [reader]);
    final phoneCodec = PieceCodec(keys);
    for (final id in ids) {
      await readerCodec.open(id, s.pieces[id]!);
      await expectLater(phoneCodec.open(id, s.pieces[id]!), throwsA(isA<IntegrityException>()));
    }
  });
}
