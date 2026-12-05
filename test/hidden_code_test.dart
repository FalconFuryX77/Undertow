// The recovery and transfer codes are for the eye only: no accessibility
// service may be handed their text, and nothing is spoken in their place.

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/theme/hidden_code.dart';

List<String> spoken(WidgetTester t) {
  final out = <String>[];
  void walk(SemanticsNode n) {
    final d = n.getSemanticsData();
    for (final s in [d.label, d.value, d.hint, d.tooltip]) {
      if (s.isNotEmpty) out.add(s);
    }
    n.visitChildren((c) {
      walk(c);
      return true;
    });
  }

  walk(t.binding.renderViews.first.owner!.semanticsOwner!.rootSemanticsNode!);
  return out;
}

void main() {
  testWidgets('a hidden code is drawn but not given to accessibility services', (t) async {
    final handle = t.ensureSemantics();
    const code = 'alpha bravo charlie delta';
    await t.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: Column(children: [Text('Write this down'), HiddenCode(code, style: TextStyle(fontSize: 14))]),
      ),
    ));
    expect(find.text(code), findsOneWidget, reason: 'the code must still be on screen');
    final said = spoken(t);
    expect(said, contains('Write this down'), reason: 'the check itself must see ordinary text');
    expect(said.where((s) => s.contains('alpha') || s.toLowerCase().contains('code')), isEmpty);
    handle.dispose();
  });
}
