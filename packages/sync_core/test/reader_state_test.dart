// The reader's key file (docs/SEALED_DESIGN.md §4.6).
import 'dart:io';
import 'dart:typed_data';

import 'package:sync_core/src/reader_state.dart';
import 'package:sync_core/sync_core.dart';
import 'package:test/test.dart';

bool contains(List<int> hay, List<int> needle) {
  outer:
  for (var i = 0; i + needle.length <= hay.length; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (hay[i + j] != needle[j]) continue outer;
    }
    return true;
  }
  return false;
}

void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('reader_state'));
  tearDown(() async => tmp.delete(recursive: true));

  Future<(File, ReaderState)> make({int memory = 1024, int iterations = 1}) async {
    final f = File('${tmp.path}/r.key');
    final s = ReaderState(await ReaderKeyPair.generate());
    await ReaderStateFile.create(f, 'correct horse', s, memoryKiB: memory, iterations: iterations);
    return (f, s);
  }

  test('opens with its passphrase; a wrong one is refused', () async {
    final (f, s) = await make();
    final (_, back) = await ReaderStateFile.open(f, 'correct horse');
    expect(back.key.publicKey, s.key.publicKey);
    expect(back.key.privateKey, s.key.privateKey);
    await expectLater(ReaderStateFile.open(f, 'wrong horse'), throwsA(isA<IntegrityException>()));
  });

  test('the private key is nowhere in the file, as bytes or as hex', () async {
    final (f, s) = await make();
    final b = await f.readAsBytes();
    expect(contains(b, s.key.privateKey), isFalse);
    expect(contains(b, hex(s.key.privateKey).codeUnits), isFalse);
  });

  test('one changed byte anywhere is refused', () async {
    final (f, _) = await make();
    final b = await f.readAsBytes();
    for (final at in [0, 1, 16, 17, 24, 25, 40, b.length - 1]) {
      final t = File('${tmp.path}/t.key')..writeAsBytesSync(Uint8List.fromList(b)..[at] ^= 1);
      await expectLater(ReaderStateFile.open(t, 'correct horse'), throwsA(anyOf(isA<IntegrityException>(), isA<FormatException>())),
          reason: 'byte $at');
    }
  });

  test('an existing file is never overwritten by create', () async {
    final (f, _) = await make();
    final before = await f.readAsBytes();
    await expectLater(ReaderStateFile.create(f, 'x', ReaderState(await ReaderKeyPair.generate())), throwsA(isA<StateError>()));
    expect(await f.readAsBytes(), before);
  });

  test('the reader code written on paper gives the same key', () async {
    final k = await ReaderKeyPair.generate();
    final code = formatCode(k.privateKey);
    expect(code, matches(RegExp(r'^([0-9a-f]{4} ){15}[0-9a-f]{4}$')));
    final back = await ReaderKeyPair.fromPrivate(parseCode(code)!);
    expect(back.publicKey, k.publicKey);
    expect(parseCode('not a code'), isNull);
  });

  test('the journal is kept inside the encrypted file', () async {
    final (f, _) = await make();
    final (file, s) = await ReaderStateFile.open(f, 'correct horse');
    final j = ReaderJournalStore(file, s);
    await j.save({'heads': {'devA': {'c': 3, 'h': 'abc'}}});
    final (_, again) = await ReaderStateFile.open(f, 'correct horse');
    expect(again.journal['heads'], {'devA': {'c': 3, 'h': 'abc'}});
    expect(contains(await f.readAsBytes(), 'devA'.codeUnits), isFalse);
  });

  test('default cost (64 MiB, 3 passes) works', () async {
    final (f, s) = await make(memory: ReaderState.defaultMemoryKiB, iterations: ReaderState.defaultIterations);
    final (_, back) = await ReaderStateFile.open(f, 'correct horse');
    expect(back.key.publicKey, s.key.publicKey);
  });
}
