// Read-only vault text (the text and Word viewers): selecting and copying
// must go through the vault's clipboard, and the menu must offer nothing
// that hands the text to another app.

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/services/vault_clipboard.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <MethodCall>[];
  final platformClips = <MethodCall>[];

  setUp(() {
    calls.clear();
    platformClips.clear();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('com.example.secretvault/security'), (call) async {
      calls.add(call);
      return true;
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') platformClips.add(call);
      return null;
    });
  });

  testWidgets('copying from a viewer uses the sensitive clipboard and offers no Share', (t) async {
    await t.pumpWidget(const MaterialApp(
      home: Scaffold(body: Center(child: VaultSelectionArea(child: Text('Alex')))),
    ));
    // Long-press selects the word and opens the menu.
    final g = await t.startGesture(t.getCenter(find.text('Alex')), kind: PointerDeviceKind.touch);
    await t.pump(const Duration(milliseconds: 700));
    await g.up();
    await t.pumpAndSettle();

    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Share'), findsNothing);
    expect(find.textContaining('Search'), findsNothing);
    expect(find.text('Look Up'), findsNothing);

    await t.tap(find.text('Copy'));
    await t.pump();
    final copy = calls.singleWhere((m) => m.method == 'copySensitive');
    expect((copy.arguments as Map)['text'], 'Alex');
    expect(platformClips, isEmpty, reason: 'the text also went to the ordinary clipboard');
    await VaultClipboard.clear();
  });
}
