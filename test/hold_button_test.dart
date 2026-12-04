// The hold-to-confirm bar guards every action that destroys data (shred a
// file, remove a decoy, close a backup account). A slip must never fire it.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/theme/ui.dart';

void main() {
  Future<int Function()> pumpButton(WidgetTester t) async {
    var fired = 0;
    await t.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(child: UiHoldButton(label: 'Shred', onConfirmed: () => fired++)),
      ),
    ));
    return () => fired;
  }

  Future<void> press(WidgetTester t, Duration held) async {
    final g = await t.startGesture(t.getCenter(find.byType(UiHoldButton)));
    await t.pump();
    await t.pump(held);
    await g.up();
    await t.pumpAndSettle();
  }

  testWidgets('a tap or a short press does nothing', (t) async {
    final fired = await pumpButton(t);
    await press(t, const Duration(milliseconds: 60));
    await press(t, const Duration(milliseconds: 400));
    await press(t, const Duration(milliseconds: 900));
    expect(fired(), 0);
  });

  testWidgets('holding to the end confirms, once', (t) async {
    final fired = await pumpButton(t);
    await press(t, const Duration(milliseconds: 1300));
    expect(fired(), 1);
    await press(t, const Duration(milliseconds: 1300));
    expect(fired(), 1, reason: 'a second hold must not confirm again');
  });

  testWidgets('with the phone\'s animations switched off, a tap still does nothing', (t) async {
    t.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final fired = await pumpButton(t);
    await press(t, const Duration(milliseconds: 150));
    await press(t, const Duration(milliseconds: 900));
    expect(fired(), 0);
    await press(t, const Duration(milliseconds: 1300));
    expect(fired(), 1);
  });
}
