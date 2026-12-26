// The telling texts (tool/texts.py): kept XOR-ed in texts.g.dart and
// decoded at use. The app gets back exactly what texts.txt says, and the
// generated file holds none of it as plain text.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/text/texts.g.dart';

Map<String, String> readTexts(String path) {
  final out = <String, String>{};
  for (final line in File(path).readAsLinesSync()) {
    if (line.trim().isEmpty || line.startsWith('#')) continue;
    final i = line.indexOf(': ');
    out[line.substring(0, i)] = line.substring(i + 2).replaceAll(r'\n', '\n').replaceAll(r'\\', r'\');
  }
  return out;
}

Map<String, String> decodeGenerated(String path) {
  final s = File(path).readAsStringSync();
  List<int> ints(String name) => RegExp('$name = Uint8List.fromList\\(const \\[([\\d,]*)\\]')
      .firstMatch(s)!
      .group(1)!
      .split(',')
      .where((x) => x.isNotEmpty)
      .map(int.parse)
      .toList();
  final k = ints('_k'), b = ints('_b');
  final out = <String, String>{};
  for (final m in RegExp(r'static String (?:get )?(\w+)(?:\([^)]*\))? => (?:_f\()?_t\((\d+), (\d+)\)').allMatches(s)) {
    final at = int.parse(m.group(2)!), n = int.parse(m.group(3)!);
    out[m.group(1)!] = utf8.decode([for (var i = at; i < at + n; i++) b[i] ^ k[i % k.length]]);
  }
  return out;
}

void main() {
  for (final (txt, gen) in [
    ('lib/text/texts.txt', 'lib/text/texts.g.dart'),
    ('packages/sync_core/lib/src/texts.txt', 'packages/sync_core/lib/src/texts.g.dart'),
  ]) {
    test('$gen decodes to exactly $txt', () {
      final want = readTexts(txt);
      expect(want, isNotEmpty);
      expect(decodeGenerated(gen), want);
    });

    // (Its getter names do say what they hold; release builds are
    // obfuscated, so names don't reach the app file: tool/apk_words_test.sh.)
    test('$gen holds none of its texts as plain text', () {
      final literals = RegExp(r"'[^'\n]*'").allMatches(File(gen).readAsStringSync()).map((m) => m[0]!.toLowerCase());
      expect(literals, isNotEmpty);
      for (final l in literals) {
        for (final w in ['vault', 'decoy', 'duress', 'recovery', 'erase', 'backup', 'sealed', 'undertow']) {
          expect(l.contains(w), isFalse, reason: '$w in $l');
        }
      }
    });
  }

  test('the app reads them back: a plain one and one with values', () {
    expect(Tx.decoyVault, 'Decoy vault');
    final withValues = readTexts('lib/text/texts.txt').entries.firstWhere((e) => e.key == 'eraseOptionX');
    expect(withValues.value, 'erase-option-{0}');
    expect(Tx.eraseOptionX(3), 'erase-option-3');
  });
}
