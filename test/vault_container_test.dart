import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/pin_policy.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'support/pins.dart';

VaultItem _meta(String id, String title) => VaultItem(
  id: id,
  title: title,
  category: ItemKind.document,
  mimeType: 'application/octet-stream',
  fileSizeBytes: 0,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
);

void main() {
  late Directory tmp;
  late File containerFile;
  late VaultCrypto crypto;

  Future<File> sourceFile(String name, int size, {int seed = 1}) async {
    final r = Random(seed);
    final f = File('${tmp.path}/$name');
    await f.writeAsBytes(List.generate(size, (_) => r.nextInt(256)));
    return f;
  }

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('vault_test');
    containerFile = File('${tmp.path}/c.bin');
    crypto = VaultCrypto(minPinLength: 1, 
      binding: FixedDeviceBinding(),
      pinParams: KdfParams.testing,
      growChunks: 8,
    );
  });

  tearDown(() async {
    await tmp.delete(recursive: true);
  });

  Future<VaultSession> createVault({String pin = '482913', int chunks = 16}) =>
      VaultContainer.create(
        containerFile,
        crypto,
        pin: pb(pin),
        initialChunks: chunks,
      );

  group('PIN protects the data', () {
    test("asking for the PIN again: only this vault's own PIN is yes, and nothing is destroyed", () async {
      final s = await createVault(chunks: 64);
      await s.upsertItem(_meta('n1', 'real note').copyWith(content: 'x'));
      await s.createDecoy(pin: pb('111222'));
      await s.setDuressPin(pb('duress-9'));

      expect(await s.isOwnPin(pb('482913')), isTrue);
      expect(await s.isOwnPin(pb('000000')), isFalse, reason: 'a wrong PIN');
      expect(await s.isOwnPin(pb('111222')), isFalse, reason: "the decoy's PIN is not this vault's");
      expect(await s.isOwnPin(pb('duress-9')), isFalse, reason: 'the duress PIN');
      // The duress PIN typed into a confirmation must not have fired.
      expect(s.entries.map((e) => e.item.title), contains('real note'));
      await s.close();
      final c = VaultContainer(containerFile, crypto);
      final again = await c.unlockWithPin(pb('482913'));
      expect(again, isNotNull, reason: 'the real vault must still exist');
      expect(again!.entries.map((e) => e.item.title), contains('real note'));
      await again.close();

      // Inside the decoy, the real PIN is just a wrong PIN.
      final d = (await c.unlockWithPin(pb('111222')))!;
      expect(await d.isOwnPin(pb('111222')), isTrue);
      expect(await d.isOwnPin(pb('482913')), isFalse);
      await d.close();
    });

    test('right PIN unlocks, wrong PIN does not', () async {
      final s = await createVault();
      await s.upsertItem(_meta('n1', 'hello').copyWith(content: 'secret note'));
      await s.close();

      final c = VaultContainer(containerFile, crypto);
      expect(await c.unlockWithPin(pb('000000')), isNull);
      final s2 = await c.unlockWithPin(pb('482913'));
      expect(s2, isNotNull);
      expect(s2!.entries.single.item.content, 'secret note');
      await s2.close();
    });

    test('the container holds no plaintext and no fixed markers', () async {
      final s = await createVault();
      await s.upsertItem(
        _meta('n1', 'TOPSECRETTITLE').copyWith(content: 'TOPSECRETBODY'),
      );
      await s.close();
      final raw = String.fromCharCodes(await containerFile.readAsBytes());
      expect(raw.contains('TOPSECRET'), isFalse);
      // A plaintext index would start like this. (A 3-byte probe such as
      // '"v"' turns up by chance in a megabyte of random filler ~6% of runs.)
      expect(raw.contains('{"v":'), isFalse);
    });

    test('a different device cannot unlock even with the right PIN', () async {
      final s = await createVault();
      await s.close();
      final otherDevice = VaultCrypto(minPinLength: 1, 
        binding: FixedDeviceBinding(Uint8List.fromList(List.filled(32, 9))),
        pinParams: KdfParams.testing,
      );
      expect(
        await VaultContainer(
          containerFile,
          otherDevice,
        ).unlockWithPin(pb('482913')),
        isNull,
      );
    });

    test('a PIN typed as bytes gives exactly the key the text path gave (existing vaults keep opening)', () async {
      // What v3.4 and earlier computed from the PIN as a String: "p:" + text,
      // UTF-8, through Argon2id, one hardware HMAC, HKDF.
      final salt = Uint8List.fromList(List.generate(32, (i) => i));
      final binding = FixedDeviceBinding();
      Future<Uint8List> oldKek(String pin) async {
        final stretched = await CryptoPrimitives.argon2id(utf8.encode('p:$pin'), salt, KdfParams.testing);
        return CryptoPrimitives.hkdf(await binding.bind(stretched), salt: salt, info: 'sv/pin-kek');
      }

      for (final pin in ['482913', 'correct horse battery', r'P@ss w0rd!~`|\\']) {
        final keys = await crypto.derive(pb(pin), salt, null);
        expect(keys.legacy, await oldKek(pin), reason: pin);
        expect(keys.current, isNull, reason: 'no hardware cost given');
        keys.wipe();
      }
    });

    test('changing the PIN retires the old one', () async {
      final s = await createVault();
      await s.changePin(pb('99887766'));
      await s.close();
      final c = VaultContainer(containerFile, crypto);
      expect(await c.unlockWithPin(pb('482913')), isNull);
      final s2 = await c.unlockWithPin(pb('99887766'));
      expect(s2, isNotNull);
      await s2!.close();
    });
  });

  group('files: streaming, integrity, deletion', () {
    test('a lock while an item is read: the read says "locked", never that the item was tampered with', () async {
      final data = await (await sourceFile('a', 150000)).readAsBytes();
      var s = await createVault(chunks: 64);
      await s.importBytes(data, _meta('a', 'a'));
      var cutOff = 0;
      // The lock comes at every moment of the read, from its start to after its end.
      for (var moment = 0; moment < 60; moment++) {
        final read = s.readAll(s.entries.single).then<Object>((b) => b, onError: (Object e) => e);
        for (var i = 0; i < moment; i++) {
          await null;
        }
        await s.close();
        final got = await read;
        if (got is Uint8List) {
          expect(got, data);
        } else {
          expect(got, isA<StateError>(), reason: 'locked at moment $moment: $got');
          cutOff++;
        }
        s = (await VaultContainer(containerFile, crypto).unlockWithPin(pb('482913')))!;
        expect(await s.readAll(s.entries.single), data, reason: 'nothing happened to the item');
      }
      expect(cutOff, greaterThan(0), reason: 'the lock did come in the middle of a read');
      await s.close();
    });

    test('multi-chunk file round-trips byte for byte', () async {
      final s = await createVault();
      final src = await sourceFile('big.bin', 3 * 65508 + 1234);
      final entry = await s.importFile(src, _meta('f1', 'big.bin'));
      expect(entry.chunkCount, 4);
      expect(await s.readAll(entry), await src.readAsBytes());

      final out = File('${tmp.path}/out.bin');
      await s.exportTo(entry, FileExportSink(out));
      expect(await out.readAsBytes(), await src.readAsBytes());
      await s.close();
    });

    test('empty file and exact-chunk-boundary file round-trip', () async {
      final s = await createVault();
      final empty = await sourceFile('e', 0);
      final exact = await sourceFile('x', 65508 * 2);
      final e1 = await s.importFile(empty, _meta('e', 'e'));
      final e2 = await s.importFile(exact, _meta('x', 'x'));
      expect(await s.readAll(e1), isEmpty);
      expect(await s.readAll(e2), await exact.readAsBytes());
      await s.close();
    });

    test('a flipped bit is detected, not silently returned', () async {
      final s = await createVault();
      final entry = await s.importFile(
        await sourceFile('a', 5000),
        _meta('a', 'a'),
      );
      final chunk = entry.extents.first.start;
      await s.close();

      final raf = await containerFile.open(mode: FileMode.append);
      await raf.setPosition(chunk * ContainerLayout.chunkSize + 100);
      final b = (await raf.read(1))[0];
      await raf.setPosition(chunk * ContainerLayout.chunkSize + 100);
      await raf.writeByte(b ^ 0x01);
      await raf.close();

      final s2 = (await VaultContainer(
        containerFile,
        crypto,
      ).unlockWithPin(pb('482913')))!;
      await expectLater(
        s2.readAll(s2.entryById('a')!),
        throwsA(isA<TamperedDataException>()),
      );
      await s2.close();
    });

    test('swapping chunks between files is detected', () async {
      final s = await createVault();
      final a = await s.importFile(
        await sourceFile('a', 1000, seed: 1),
        _meta('a', 'a'),
      );
      final b = await s.importFile(
        await sourceFile('b', 1000, seed: 2),
        _meta('b', 'b'),
      );
      await s.close();
      final bytes = await containerFile.readAsBytes();
      final ca = a.extents.first.start * ContainerLayout.chunkSize;
      final cb = b.extents.first.start * ContainerLayout.chunkSize;
      final chunkA = bytes.sublist(ca, ca + ContainerLayout.chunkSize);
      bytes.setRange(
        ca,
        ca + ContainerLayout.chunkSize,
        bytes.sublist(cb, cb + ContainerLayout.chunkSize),
      );
      bytes.setRange(cb, cb + ContainerLayout.chunkSize, chunkA);
      await containerFile.writeAsBytes(bytes);

      final s2 = (await VaultContainer(
        containerFile,
        crypto,
      ).unlockWithPin(pb('482913')))!;
      await expectLater(
        s2.readAll(s2.entryById('a')!),
        throwsA(isA<TamperedDataException>()),
      );
      await s2.close();
    });

    test('deleting shreds the ciphertext and the file key', () async {
      final s = await createVault();
      final entry = await s.importFile(
        await sourceFile('a', 5000),
        _meta('a', 'a'),
      );
      final chunk = entry.extents.first.start;
      final off = chunk * ContainerLayout.chunkSize;
      final before = (await containerFile.readAsBytes()).sublist(off, off + 64);
      await s.delete('a');
      final after = (await containerFile.readAsBytes()).sublist(off, off + 64);
      expect(after, isNot(equals(before)));
      expect(s.entryById('a'), isNull);
      await s.close();
    });

    test('the vault still opens after deleting the most recent file', () async {
      // Deleting frees the file's chunks before the index is rewritten, so
      // the new index can land in them. Shredding must not then wipe it.
      for (final size in [5000, 65508 * 3 + 7]) {
        final s = await createVault();
        await s.importFile(await sourceFile('keep', 70000, seed: 2), _meta('keep', 'keep'));
        await s.importFile(await sourceFile('gone', size, seed: 3), _meta('gone', 'gone'));
        await s.delete('gone');
        await s.upsertItem(s.entryById('keep')!.item.copyWith(title: 'renamed after delete'));
        await s.close();
        final s2 = (await VaultContainer(containerFile, crypto).unlockWithPin(pb('482913')))!;
        expect(s2.entries.map((e) => e.item.id), ['keep']);
        expect(await s2.readAll(s2.entryById('keep')!), await File('${tmp.path}/keep').readAsBytes());
        await s2.close();
        await containerFile.delete();
      }
    });

    test("replacing a file's content keeps the item and survives a reopen", () async {
      final s = await createVault();
      final original = Uint8List.fromList(List.generate(200000, (i) => i % 251));
      await s.importBytes(original, _meta('t', 'notes.txt'));
      await s.importFile(await sourceFile('other', 9000), _meta('other', 'other'));
      final oldExtents = s.entryById('t')!.extents.expand((e) => e.chunks).toList();
      final position = s.entries.indexWhere((e) => e.item.id == 't');
      final edited = Uint8List.fromList('edited text, much shorter'.codeUnits);
      final renamed = s.entryById('t')!.item.copyWith(title: 'notes v2.txt');
      final fresh = await s.replaceContent('t', edited, renamed);
      expect(fresh.byteLength, edited.length);
      expect(fresh.item.fileSizeBytes, edited.length);
      expect(s.entries.indexWhere((e) => e.item.id == 't'), position, reason: 'keeps its place in the list');
      expect(await s.readAll(s.entryById('t')!), edited);
      // The old ciphertext is gone from the chunks the new copy didn't reuse.
      final newChunks = fresh.extents.expand((e) => e.chunks).toSet();
      expect(oldExtents.where(newChunks.contains), isEmpty, reason: 'written to fresh chunks');
      await s.close();
      final s2 = (await VaultContainer(containerFile, crypto).unlockWithPin(pb('482913')))!;
      expect(await s2.readAll(s2.entryById('t')!), edited);
      expect(s2.entryById('t')!.item.title, 'notes v2.txt');
      expect(await s2.readAll(s2.entryById('other')!), await File('${tmp.path}/other').readAsBytes());
      await s2.close();
    });

    test('importBytes stores data without a source file', () async {
      final s = await createVault();
      final data = Uint8List.fromList(List.generate(65508 * 2 + 3, (i) => (i * 7) % 256));
      final e = await s.importBytes(data, _meta('m', 'memo.m4a'));
      expect(e.byteLength, data.length);
      expect(await s.readRange(e, 65500, 20), data.sublist(65500, 65520));
      await s.close();
      final s2 = (await VaultContainer(containerFile, crypto).unlockWithPin(pb('482913')))!;
      expect(await s2.readAll(s2.entryById('m')!), data);
      await s2.close();
    });

    test('container grows in random-filled steps when full', () async {
      final s = await createVault(chunks: 4);
      final size0 = await containerFile.length();
      await s.importFile(await sourceFile('a', 65508 * 6), _meta('a', 'a'));
      final size1 = await containerFile.length();
      expect(size1, greaterThan(size0));
      expect(size1 % ContainerLayout.chunkSize, 0);
      await s.close();
      final s2 = (await VaultContainer(
        containerFile,
        crypto,
      ).unlockWithPin(pb('482913')))!;
      expect((await s2.readAll(s2.entryById('a')!)).length, 65508 * 6);
      await s2.close();
    });

    test('index survives many commits and reopen', () async {
      final s = await createVault();
      for (var i = 0; i < 30; i++) {
        await s.upsertItem(
          _meta('n$i', 'note $i').copyWith(content: 'body $i'),
        );
      }
      await s.close();
      final s2 = (await VaultContainer(
        containerFile,
        crypto,
      ).unlockWithPin(pb('482913')))!;
      expect(s2.entries.length, 30);
      await s2.close();
    });

    test('importStream stores a stream of uneven pieces byte for byte', () async {
      final s = await createVault(chunks: 64);
      final r = Random(7);
      final data = Uint8List.fromList(List.generate(ContainerLayout.chunkPayload * 3 + 1234, (_) => r.nextInt(256)));
      var at = 0;
      Future<Uint8List> read(int max) async {
        // Hand out awkward sizes, never more than asked.
        final n = min(max, min(data.length - at, 1 + r.nextInt(100000)));
        final out = Uint8List.sublistView(data, at, at + n);
        at += n;
        return out;
      }

      final e = await s.importStream(data.length, _meta('v', 'video.mp4'), read);
      expect(await s.readAll(e), data);
      // A stream that ends early is refused and leaves the vault as it was.
      var given = 0;
      Future<Uint8List> short(int max) async {
        if (given > 1000) return Uint8List(0);
        given += 1000;
        return Uint8List(1000);
      }

      await expectLater(s.importStream(200000, _meta('w', 'short.mp4'), short), throwsStateError);
      expect(s.entries.map((e) => e.item.id), ['v']);
      await s.close();
    });

    test('putExtras saves several settings together, and null removes one', () async {
      final s = await createVault();
      await s.putExtra('a', 1);
      await s.putExtras({'a': null, 'b': {'x': 2}, 'c': [3]});
      await s.close();
      final s2 = (await VaultContainer(containerFile, crypto).unlockWithPin(pb('482913')))!;
      expect(s2.extras.containsKey('a'), isFalse);
      expect(s2.extras['b'], {'x': 2});
      expect(s2.extras['c'], [3]);
      await s2.close();
    });
  });

  group('review fixes', () {
    Future<VaultSession> reopen(String pin) async =>
        (await VaultContainer(containerFile, crypto).unlockWithPin(pb(pin)))!;

    test('setup builds the container under a temporary name and leaves none behind', () async {
      final s = await createVault();
      expect(await File('${containerFile.path}.tmp').exists(), isFalse);
      await s.importBytes(Uint8List.fromList([1, 2, 3]), _meta('x', 'x'));
      await s.close();
      final r = (await VaultContainer(containerFile, crypto).unlockWithPin(pb('482913')))!;
      expect(await r.readAll(r.entryById('x')!), [1, 2, 3]);
      await r.close();
    });

    test("the decoy keeps its space after the real vault writes", () async {
      // Before: the decoy's own new index chunk counted as a real-vault chunk,
      // so its ceiling dropped to just above its index and its next import
      // had to grow the file.
      final s = await createVault(chunks: 64);
      await s.importFile(await sourceFile('r1', 65508 * 4), _meta('r1', 'r1'));
      await s.createDecoy(pin: pb('111222'));
      await s.importFile(await sourceFile('r2', 65508 * 4, seed: 2), _meta('r2', 'r2'));
      await s.importFile(await sourceFile('r3', 65508 * 2, seed: 3), _meta('r3', 'r3'));
      await s.close();
      final size = await containerFile.length();
      final d = await reopen('111222');
      await d.importFile(await sourceFile('d1', 65508 * 10, seed: 4), _meta('d1', 'd1'));
      await d.close();
      expect(await containerFile.length(), size, reason: 'room below the ceiling, no growth');
      final r = await reopen('482913');
      expect(await r.readAll(r.entryById('r2')!), await File('${tmp.path}/r2').readAsBytes());
      await r.close();
    });

    test('a lock arriving mid-save never loses the edit (with a decoy)', () async {
      for (var round = 0; round < 6; round++) {
        final s = await createVault(chunks: 32);
        await s.createDecoy(pin: pb('111222'));
        await s.importBytes(Uint8List.fromList(List.filled(90000, 1)), _meta('t', 't.txt'));
        final edited = Uint8List.fromList(List.filled(70000 + round, 2));
        final item = s.entryById('t')!.item;
        // Lock while the save is in flight; delay the lock a little more
        // each round to land at different points.
        final save = s.replaceContent('t', edited, item);
        await Future<void>.delayed(Duration(milliseconds: round * 3));
        final closing = s.close();
        Object? err;
        try {
          await save;
        } catch (e) {
          err = e;
        }
        await closing;
        final r = await reopen('482913');
        final got = await r.readAll(r.entryById('t')!);
        // A save already queued when the lock comes always lands (it's how
        // unsaved edits are written on lock).
        expect(err, isNull, reason: 'round $round');
        expect(got, edited, reason: 'round $round');
        await r.close();
        await containerFile.delete();
      }
    });

    test('a file that changes size during import is refused, the vault intact', () async {
      final s = await createVault(chunks: 80);
      final src = await sourceFile('grows', 65508 * 40);
      var shrunk = false;
      await expectLater(
        s.importFile(src, _meta('g', 'g'), onProgress: (_) {
          if (!shrunk) {
            shrunk = true;
            final raf = src.openSync(mode: FileMode.append);
            raf.truncateSync(65508 * 20 + 7);
            raf.closeSync();
          }
        }),
        throwsA(isA<StateError>()),
      );
      expect(s.entryById('g'), isNull);
      await s.close();
      final r = await reopen('482913');
      expect(r.entries, isEmpty);
      await r.close();
    });

    test('locking during a long import stops it and leaves the vault openable', () async {
      final s = await createVault(chunks: 80);
      final src = await sourceFile('big', 65508 * 60);
      // Lock as soon as the first batch is written: deterministic, unlike
      // a timer, so a busy machine can't let the import finish first.
      final started = Completer<void>();
      final import = s.importFile(src, _meta('big', 'big'), onProgress: (_) {
        if (!started.isCompleted) started.complete();
      });
      await started.future;
      final closing = s.close();
      await expectLater(import, throwsA(anything));
      await closing;
      final r = await reopen('482913');
      expect(r.entryById('big'), isNull);
      await r.close();
    });

    test('the container grows in whole steps, whatever the import size', () async {
      final s = await createVault(chunks: 4);
      final size0 = await containerFile.length();
      await s.importFile(await sourceFile('a', 65508 * 21), _meta('a', 'a'));
      final grown = (await containerFile.length() - size0) ~/ ContainerLayout.chunkSize;
      expect(grown % crypto.growChunks, 0, reason: 'grew by $grown chunks');
      await s.close();
    });
  });

  group('decoy vault', () {
    test('decoy PIN opens a vault that cannot see the real one', () async {
      final s = await createVault();
      await s.importFile(
        await sourceFile('real', 70000),
        _meta('real', 'real-file'),
      );
      await s.createDecoy(pin: pb('111222'));
      expect(s.hasDecoy, isTrue);
      await s.close();

      final c = VaultContainer(containerFile, crypto);
      final d = (await c.unlockWithPin(pb('111222')))!;
      expect(d.entries, isEmpty);
      expect(d.hasDecoy, isFalse);
      await d.close();
    });

    test("the deepest vault's stand-in decoy reveals nothing and opens nothing", () async {
      // Four records, four vaults: the fourth has none to give a decoy, so
      // it shows the stand-in.
      final pins = ['482913', 'pin-a-1', 'pin-b-2', 'pin-c-3'];
      final s = await createVault(chunks: 24);
      await s.createDecoy(pin: pb(pins[1]));
      await s.close();
      for (var i = 1; i < 3; i++) {
        final v = (await VaultContainer(containerFile, crypto).unlockWithPin(pb(pins[i])))!;
        await v.createDecoy(pin: pb(pins[i + 1]));
        await v.close();
      }
      final d = (await VaultContainer(containerFile, crypto).unlockWithPin(pb(pins[3])))!;
      expect(d.canManageDecoy, isFalse);
      expect(d.showsDecoy, isFalse, reason: 'looks like a lone vault');
      // The real PIN is accepted like any free PIN: no "already in use".
      await d.standInDecoySetup(pb('482913'), shown: true);
      expect(d.showsDecoy, isTrue);
      // Its own PIN is refused, as a lone vault refuses its own.
      await expectLater(d.standInDecoySetup(pb(pins[3]), shown: true), throwsA(isA<CredentialInUseException>()));
      await d.standInDecoySetup(pb('765432'), shown: true);
      // A duress PIN too (Stage 4d: any vault may set one, with or without
      // a decoy; it erases the phone).
      await d.setDuressPin(pb('duress-x'));
      expect(d.hasDuressPin, isTrue);
      await d.close();
      final c = VaultContainer(containerFile, crypto);
      expect(await c.unlockWithPin(pb('765432')), isNull, reason: 'the stand-in PIN opens nothing');
      await expectLater(c.unlockWithPin(pb('duress-x')), throwsA(isA<DuressPinEntered>()));
      final d2 = (await c.unlockWithPin(pb(pins[3])))!;
      expect(d2.hasDuressPin, isTrue);
      await d2.standInDecoySetup(pb(''), shown: false);
      expect(d2.showsDecoy, isFalse);
      expect(d2.hasDuressPin, isTrue, reason: 'no longer tied to the decoy');
      await d2.close();
      final r = (await c.unlockWithPin(pb('482913')))!;
      expect(r.hasDecoy, isTrue, reason: 'the real vault is untouched');
      await r.close();
    });

    test('decoy cannot reuse the real PIN', () async {
      final s = await createVault();
      await expectLater(
        s.createDecoy(pin: pb('482913')),
        throwsA(isA<CredentialInUseException>()),
      );
      await s.close();
    });

    test('decoy writing on its own never corrupts the real vault', () async {
      final s = await createVault(chunks: 12);
      final realSrc = await sourceFile('real', 65508 * 3, seed: 5);
      await s.importFile(realSrc, _meta('real', 'real'));
      await s.createDecoy(pin: pb('111222'));
      await s.close();

      // Fill the decoy past its ceiling so it has to grow the container.
      final d = (await VaultContainer(
        containerFile,
        crypto,
      ).unlockWithPin(pb('111222')))!;
      for (var i = 0; i < 4; i++) {
        await d.importFile(
          await sourceFile('d$i', 65508 * 3, seed: 10 + i),
          _meta('d$i', 'd$i'),
        );
      }
      await d.close();

      final r = (await VaultContainer(
        containerFile,
        crypto,
      ).unlockWithPin(pb('482913')))!;
      expect(
        await r.readAll(r.entryById('real')!),
        await realSrc.readAsBytes(),
      );
      // And the real vault, which knows the decoy, doesn't clobber it either.
      await r.importFile(
        await sourceFile('real2', 65508 * 5, seed: 20),
        _meta('real2', 'real2'),
      );
      await r.close();

      final d2 = (await VaultContainer(
        containerFile,
        crypto,
      ).unlockWithPin(pb('111222')))!;
      for (var i = 0; i < 4; i++) {
        expect((await d2.readAll(d2.entryById('d$i')!)).length, 65508 * 3);
      }
      await d2.close();
    });

    test('removing the decoy retires its PIN', () async {
      final s = await createVault();
      await s.createDecoy(pin: pb('111222'));
      await s.removeDecoy();
      await s.close();
      expect(
        await VaultContainer(containerFile, crypto).unlockWithPin(pb('111222')),
        isNull,
      );
    });

    for (final damage in ['superblocks', 'index']) {
      test('a damaged decoy ($damage) never locks the real vault out, nor gets overwritten', () async {
        final s = await createVault(chunks: 32);
        await s.importBytes(Uint8List(5000), _meta('r1', 'real'));
        await s.createDecoy(pin: pb('111222'));
        await s.close();
        final d = (await VaultContainer(containerFile, crypto).unlockWithPin(pb('111222')))!;
        await d.importBytes(Uint8List.fromList(List.generate(200000, (i) => i % 251)), _meta('d1', 'decoy file'));
        final decoyRecord = d.debugChunks.keys.single;
        final decoyIndex = d.debugChunks[decoyRecord]!.index;
        await d.close();

        // Damage the decoy.
        final raf = await containerFile.open(mode: FileMode.append);
        final junk = Uint8List.fromList(List.generate(ContainerLayout.superSlotLen, (i) => (i * 7) & 0xff));
        if (damage == 'superblocks') {
          for (final off in ContainerLayout.superOffsets) {
            await raf.setPosition(ContainerLayout.recordOffset(decoyRecord) + off);
            await raf.writeFrom(junk);
          }
        } else {
          for (final c in decoyIndex) {
            await raf.setPosition(ContainerLayout.chunkOffset(c) + 100);
            await raf.writeFrom(junk.sublist(0, 64));
          }
        }
        await raf.close();
        final before = await containerFile.readAsBytes();

        final s2 = (await VaultContainer(containerFile, crypto).unlockWithPin(pb('482913')))!;
        expect(s2.hasDecoy, isTrue);
        expect(s2.decoyDamaged, isTrue);
        expect((await s2.readAll(s2.entryById('r1')!)).length, 5000);
        // Plenty of writes: they must stay in the real vault's own chunks or
        // in new space, whatever the decoy owned.
        for (var i = 0; i < 6; i++) {
          await s2.importBytes(Uint8List(150000), _meta('w$i', 'more $i'));
        }
        await s2.delete('w0');
        final area = s2.debugSafeArea;
        expect(area.safe, isNotNull);
        final after = await containerFile.readAsBytes();
        for (var c = 1; c < area.safeFrom; c++) {
          if (area.safe!.contains(c)) continue;
          final o = ContainerLayout.chunkOffset(c);
          expect(after.sublist(o, o + ContainerLayout.chunkSize), before.sublist(o, o + ContainerLayout.chunkSize),
              reason: 'chunk $c may be the decoy\'s and must be untouched');
        }
        await expectLater(s2.changeDecoyPin(pb('333444')), throwsA(isA<VaultCorruptedException>()));
        // It can be removed and set up again.
        await s2.removeDecoy();
        expect(s2.hasDecoy, isFalse);
        await s2.createDecoy(pin: pb('555666'));
        await s2.close();
        expect(await VaultContainer(containerFile, crypto).unlockWithPin(pb('111222')), isNull);
        final d2 = (await VaultContainer(containerFile, crypto).unlockWithPin(pb('555666')))!;
        expect(d2.entries, isEmpty);
        await d2.close();
        final s3 = (await VaultContainer(containerFile, crypto).unlockWithPin(pb('482913')))!;
        expect(s3.decoyDamaged, isFalse);
        expect(s3.entries, hasLength(6));
        await s3.close();
      });
    }

    test('moving to another phone: the copy opens there with the transfer code and new PINs, decoy included', () async {
      final s = await createVault(chunks: 32);
      final photo = Uint8List.fromList(List.generate(150000, (i) => i % 253));
      await s.importBytes(photo, _meta('p1', 'photo.jpg'));
      await s.createDecoy(pin: pb('111222'));
      await s.close();
      final d = (await VaultContainer(containerFile, crypto).unlockWithPin(pb('111222')))!;
      await d.importBytes(Uint8List.fromList([1, 2, 3]), _meta('d1', 'decoy.txt'));
      await d.close();

      final original = await containerFile.readAsBytes();
      final copy = File('${tmp.path}/moved.bin');
      final s2 = (await VaultContainer(containerFile, crypto).unlockWithPin(pb('482913')))!;
      final code = await s2.exportForTransfer((offset, slot) async {
        final bytes = await containerFile.readAsBytes();
        bytes.setRange(offset, offset + slot.length, slot);
        await copy.writeAsBytes(bytes, flush: true);
      });
      await s2.close();
      expect(code, hasLength(16));
      expect(await containerFile.readAsBytes(), original, reason: 'the container itself is untouched');

      // The other phone: a different hardware key.
      final other = VaultCrypto(minPinLength: 1, 
        binding: FixedDeviceBinding(Uint8List.fromList(List.filled(32, 7))),
        pinParams: KdfParams.testing,
        growChunks: 8,
      );
      expect(await VaultContainer(copy, other).unlockWithPin(pb('482913')), isNull,
          reason: 'PINs are bound to the old phone');
      await expectLater(VaultContainer.transferVaultCount(copy, Uint8List(16)), throwsFormatException);
      expect(await VaultContainer.transferVaultCount(copy, code), 2);
      final dest = File('${tmp.path}/other/thumbnails.cache');
      await expectLater(
        VaultContainer.completeTransfer(copy, dest, other, code, [pb('same'), pb('same')]),
        throwsA(isA<CredentialInUseException>()),
      );
      await VaultContainer.completeTransfer(copy, dest, other, code, [pb('new-real-pin'), pb('new-decoy-pin')]);
      expect(await copy.exists(), isFalse);

      final real = (await VaultContainer(dest, other).unlockWithPin(pb('new-real-pin')))!;
      expect(await real.readAll(real.entryById('p1')!), photo);
      expect(real.hasDecoy, isTrue);
      await real.close();
      final decoy = (await VaultContainer(dest, other).unlockWithPin(pb('new-decoy-pin')))!;
      expect(decoy.entries.single.item.id, 'd1');
      await decoy.close();
      // The transfer slot is gone: the code no longer opens anything.
      await expectLater(VaultContainer.transferVaultCount(dest, code), throwsFormatException);
    });

    test('with or without a decoy, the file has the same shape', () async {
      final s = await createVault();
      final sizeNoDecoy = await containerFile.length();
      await s.createDecoy(pin: pb('111222'));
      expect(await containerFile.length(), sizeNoDecoy);
      await s.close();
    });
  });

  group('format 2', () {
    Future<VaultSession?> tryOpen(String pin) => VaultContainer(containerFile, crypto).unlockWithPin(pb(pin));
    Future<VaultSession> open(String pin) async => (await tryOpen(pin))!;
    Uint8List pattern(int n, int mult) => Uint8List.fromList(List.generate(n, (k) => (k * mult) & 0xff));

    test('a format 1 container opens, migrates, and keeps both vaults intact', () async {
      // Made by the format 1 code (see test/fixtures/container/README.md).
      await File('test/fixtures/container/v1.bin').copy(containerFile.path);
      const real = {'r0': (70000, 3), 'r1': (70001, 4), 'r2': (70002, 5), 'r3': (200000, 11)};
      Future<void> checkReal(VaultSession s) async {
        for (final MapEntry(key: id, value: (n, m)) in real.entries) {
          expect(await s.readAll(s.entryById(id)!), pattern(n, m), reason: id);
        }
      }

      final r = await open('real-pin-v1');
      await checkReal(r);
      expect(r.extras['rec.key'], {'pub': 'AAAA', 'priv': 'BBBB'});
      expect(r.hasDecoy, isTrue);
      expect(r.decoyDamaged, isFalse);
      // Enough writes to grow the file: none may land in the decoy's chunks.
      for (var i = 0; i < 4; i++) {
        await r.importBytes(pattern(300000, 13 + i), _meta('n$i', 'n$i.bin'));
      }
      await r.close();

      final d = await open('decoy-pin-v1');
      expect(await d.readAll(d.entryById('d0')!), pattern(100000, 7));
      // A format 1 decoy had no records to give: it shows the stand-in.
      expect(d.canManageDecoy, isFalse);
      for (var i = 0; i < 3; i++) {
        await d.importBytes(pattern(250000, 17 + i), _meta('e$i', 'e$i.bin'));
      }
      await d.close();

      final r2 = await open('real-pin-v1');
      await checkReal(r2);
      for (var i = 0; i < 4; i++) {
        expect(await r2.readAll(r2.entryById('n$i')!), pattern(300000, 13 + i));
      }
      // The migrated vault can replace its decoy with one that can nest.
      await r2.removeDecoy();
      expect(r2.canManageDecoy, isTrue);
      await r2.createDecoy(pin: pb('new-decoy'));
      await r2.close();
      expect(await tryOpen('decoy-pin-v1'), isNull);
      final d2 = await open('new-decoy');
      expect(d2.canManageDecoy, isTrue);
      await d2.close();
      final r3 = await open('real-pin-v1');
      await checkReal(r3);
      await r3.close();
    });

    test('any vault can host a decoy: a chain of four, each writing on its own, none overwrites another', () async {
      final pins = ['482913', 'pin-a-1', 'pin-b-2', 'pin-c-3'];
      final s = await createVault(chunks: 24);
      await s.importBytes(pattern(150000, 3), _meta('f0', 'f0'));
      await s.createDecoy(pin: pb(pins[1]));
      await s.close();
      for (var i = 1; i < 4; i++) {
        final v = await open(pins[i]);
        expect(v.entries, isEmpty);
        expect(v.hasDecoy, isFalse);
        await v.importBytes(pattern(150000, 3 + i), _meta('f$i', 'f$i'));
        if (i < 3) {
          expect(v.canManageDecoy, isTrue);
          await v.createDecoy(pin: pb(pins[i + 1]));
        } else {
          expect(v.canManageDecoy, isFalse, reason: 'four records, four vaults');
        }
        await v.close();
      }
      // Each opened alone writes enough to grow the file: deepest first,
      // then top first.
      for (var round = 0; round < 2; round++) {
        for (var k = 0; k < 4; k++) {
          final i = round == 0 ? 3 - k : k;
          final v = await open(pins[i]);
          await v.importBytes(pattern(200000, 30 + i * 2 + round), _meta('g$round', 'g$round'));
          await v.close();
        }
      }
      for (var i = 0; i < 4; i++) {
        final v = await open(pins[i]);
        expect(v.entries, hasLength(3));
        expect(await v.readAll(v.entryById('f$i')!), pattern(150000, 3 + i), reason: 'vault $i');
        for (var round = 0; round < 2; round++) {
          expect(await v.readAll(v.entryById('g$round')!), pattern(200000, 30 + i * 2 + round), reason: 'vault $i');
        }
        await v.close();
      }
      final r = await open(pins[0]);
      final chunks = r.debugChunks;
      expect(chunks, hasLength(4));
      final seen = <int>{};
      for (final v in chunks.values) {
        for (final c in v.all) {
          expect(seen.add(c), isTrue, reason: 'chunk $c belongs to two vaults');
        }
      }
      // Removing the decoy removes everything inside it.
      await r.removeDecoy();
      expect(r.hasDecoy, isFalse);
      expect(r.canManageDecoy, isTrue);
      await r.close();
      for (var i = 1; i < 4; i++) {
        expect(await tryOpen(pins[i]), isNull, reason: 'vault $i');
      }
      final r2 = await open(pins[0]);
      expect(r2.entries, hasLength(3));
      await r2.createDecoy(pin: pb('again-1'));
      await r2.close();
      await (await open('again-1')).close();
    });

    test("hosting a decoy moves the host's files up and leaves the bottom to the decoy", () async {
      final s = await createVault(chunks: 40);
      final files = {for (var i = 0; i < 5; i++) 'f$i': pattern(65508 * 2 + i, 5 + i)};
      for (final e in files.entries) {
        await s.importBytes(e.value, _meta(e.key, e.key));
      }
      expect(s.debugChunks.values.single.all.reduce(min), lessThan(5), reason: 'a lone vault fills from the bottom');
      final progress = <double>[];
      await s.createDecoy(pin: pb('111222'), onProgress: progress.add);
      expect(progress.last, 1.0);
      final host = s.debugChunks.values.first.all;
      expect(host.reduce(min), greaterThan(20), reason: 'now at the top');
      for (final e in files.entries) {
        expect(await s.readAll(s.entryById(e.key)!), e.value);
      }
      await s.close();

      final len = await containerFile.length();
      final d = await open('111222');
      await d.importBytes(pattern(65508 * 10, 9), _meta('d', 'd'));
      expect(await containerFile.length(), len, reason: 'the decoy had room below');
      await d.close();
      final s2 = await open('482913');
      for (final e in files.entries) {
        expect(await s2.readAll(s2.entryById(e.key)!), e.value);
      }
      await s2.close();
      final d2 = await open('111222');
      expect(await d2.readAll(d2.entryById('d')!), pattern(65508 * 10, 9));
      await d2.close();
    });

    test('the duress PIN opens nothing and changes nothing in the container; the caller erases (Stage 4d)', () async {
      final s = await createVault(chunks: 32);
      await s.importBytes(pattern(200000, 3), _meta('secret', 'secret'));
      await s.createDecoy(pin: pb('111222'));
      expect(s.hasDuressPin, isFalse);
      // It can't be a PIN that opens something, and nothing can take it.
      await expectLater(s.setDuressPin(pb('482913')), throwsA(isA<CredentialInUseException>()));
      await expectLater(s.setDuressPin(pb('111222')), throwsA(isA<CredentialInUseException>()));
      await s.setDuressPin(pb('999000'));
      await s.setDuressPin(pb('999000'));
      expect(s.hasDuressPin, isTrue);
      expect(s.duressNoticeDue, isFalse, reason: 'set by this version: nothing to explain');
      await expectLater(s.changeDecoyPin(pb('999000')), throwsA(isA<CredentialInUseException>()));
      await expectLater(s.changePin(pb('999000')), throwsA(isA<CredentialInUseException>()));
      await s.close();
      final before = await containerFile.readAsBytes();

      await expectLater(tryOpen('999000'), throwsA(isA<DuressPinEntered>()));
      await expectLater(tryOpen('999000'), throwsA(isA<DuressPinEntered>()), reason: 'every time');
      expect(await containerFile.readAsBytes(), before, reason: 'the container is the eraser\'s to destroy');
      final again = await open('482913');
      expect(await again.readAll(again.entryById('secret')!), pattern(200000, 3));
      await again.close();
      await (await open('111222')).close();
    });

    test('every guess costs the same hardware work: real, decoy, duress, wrong', () async {
      final s = await createVault(chunks: 32);
      await s.createDecoy(pin: pb('111222'));
      await s.setDuressPin(pb('999000'));
      await s.close();
      final b = crypto.binding as FixedDeviceBinding;
      Future<List<int>> cost(Future<void> Function() guess) async {
        b.rounds.clear();
        VaultSession.debugDuressScans = 0;
        await guess();
        // The duress slots too, every time (AES-GCM attempts, not hardware).
        expect(VaultSession.debugDuressScans, 1);
        return List.of(b.rounds);
      }

      final real = await cost(() async => (await open('482913')).close());
      final decoy = await cost(() async => (await open('111222')).close());
      final duress = await cost(() async {
        try {
          await tryOpen('999000');
        } on DuressPinEntered {
          // expected
        }
      });
      final wrong = await cost(() async => expect(await tryOpen('000000'), isNull));
      expect(real, isNotEmpty);
      expect(decoy, real);
      expect(duress, real);
      expect(wrong, real);
    });

    test('the duress PIN needs no decoy, stays when the decoy goes, and can be removed', () async {
      final s = await createVault();
      await s.setDuressPin(pb('999000'));
      expect(s.hasDuressPin, isTrue);
      await s.removeDuressPin();
      expect(s.hasDuressPin, isFalse);
      await s.close();
      expect(await tryOpen('999000'), isNull, reason: 'removed: it is a wrong PIN now');
      final s2 = await open('482913');
      await s2.createDecoy(pin: pb('111222'));
      await s2.setDuressPin(pb('999000'));
      await s2.removeDecoy();
      expect(s2.hasDuressPin, isTrue);
      await s2.close();
      await expectLater(tryOpen('999000'), throwsA(isA<DuressPinEntered>()));
    });

    test('a duress PIN set inside a decoy erases the phone too', () async {
      final s = await createVault(chunks: 32);
      await s.createDecoy(pin: pb('111222'));
      await s.close();
      final d = await open('111222');
      await d.setDuressPin(pb('duress-d'));
      await d.close();
      await expectLater(tryOpen('duress-d'), throwsA(isA<DuressPinEntered>()));
    });

    test('a duress slot holds no vault key (Stage 4d); one set before held this vault\'s', () async {
      final s = await createVault(chunks: 32);
      await s.setDuressPin(pb('999000'));
      await s.close();
      expect(await VaultContainer(containerFile, crypto).debugDuressIsVaultKey(pb('482913'), pb('999000')), isFalse);
    });

    test('moving a vault keeps a long PIN carried over (new PINs are at most 10, Stage 4d)', () async {
      final s = await createVault(chunks: 16);
      await s.importBytes(pattern(50000, 3), _meta('top', 'top'));
      final copy = File('${tmp.path}/moved.bin');
      final code = await s.exportForTransfer((offset, slot) async {
        final bytes = await containerFile.readAsBytes();
        bytes.setRange(offset, offset + slot.length, slot);
        await copy.writeAsBytes(bytes, flush: true);
      });
      await s.close();
      final other = VaultCrypto(
        minPinLength: 1,
        binding: FixedDeviceBinding(Uint8List.fromList(List.filled(32, 7))),
        pinParams: KdfParams.testing,
        growChunks: 8,
      );
      final dest = File('${tmp.path}/other/c.bin');
      await VaultContainer.completeTransfer(copy, dest, other, code, [pb('a long passphrase')]);
      final r = (await VaultContainer(dest, other).unlockWithPin(pb('a long passphrase')))!;
      expect(await r.readAll(r.entryById('top')!), pattern(50000, 3));
      await expectLater(r.changePin(pb('another long one')), throwsA(isA<PinTooLongException>()), reason: 'a new one is not');
      await r.close();
    });

    test('moving a chain of decoys moves them all; a duress PIN, bound to the old phone, stays behind', () async {
      final s = await createVault(chunks: 32);
      await s.importBytes(pattern(100000, 3), _meta('top', 'top'));
      await s.createDecoy(pin: pb('pin-a-1'));
      await s.setDuressPin(pb('duress-0'));
      await s.close();
      final a = await open('pin-a-1');
      await a.createDecoy(pin: pb('pin-b-2'));
      await a.close();

      final copy = File('${tmp.path}/moved.bin');
      final s2 = await open('482913');
      final code = await s2.exportForTransfer((offset, slot) async {
        final bytes = await containerFile.readAsBytes();
        bytes.setRange(offset, offset + slot.length, slot);
        await copy.writeAsBytes(bytes, flush: true);
      });
      await s2.close();
      final other = VaultCrypto(minPinLength: 1, 
        binding: FixedDeviceBinding(Uint8List.fromList(List.filled(32, 7))),
        pinParams: KdfParams.testing,
        growChunks: 8,
      );
      expect(await VaultContainer.transferVaultCount(copy, code), 3);
      final dest = File('${tmp.path}/other/c.bin');
      await VaultContainer.completeTransfer(copy, dest, other, code, [pb('n0'), pb('n1'), pb('n2')]);
      final c = VaultContainer(dest, other);
      final r = (await c.unlockWithPin(pb('n0')))!;
      expect(await r.readAll(r.entryById('top')!), pattern(100000, 3));
      expect(r.hasDuressPin, isFalse);
      await r.close();
      expect(await c.unlockWithPin(pb('duress-0')), isNull);
      for (final p in ['n1', 'n2']) {
        await (await c.unlockWithPin(pb(p)))!.close();
      }
    });
  });
}
