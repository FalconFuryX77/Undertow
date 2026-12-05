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

  testWidgets('copying from a viewer stays in the vault; only Copy to phone leaves, as sensitive', (t) async {
    await VaultClipboard.clear();
    calls.clear();
    await t.pumpWidget(const MaterialApp(
      home: Scaffold(body: Center(child: VaultSelectionArea(child: Text('Alex')))),
    ));
    Future<void> longPress() async {
      final g = await t.startGesture(t.getCenter(find.text('Alex')), kind: PointerDeviceKind.touch);
      await t.pump(const Duration(milliseconds: 700));
      await g.up();
      await t.pumpAndSettle();
    }

    // Long-press selects the word and opens the menu.
    await longPress();
    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Share'), findsNothing);
    expect(find.textContaining('Search'), findsNothing);
    expect(find.text('Look Up'), findsNothing);

    await t.tap(find.text('Copy'));
    await t.pump();
    expect(VaultClipboard.held, 'Alex');
    expect(calls.where((m) => m.method == 'copySensitive'), isEmpty, reason: 'Copy reached the phone clipboard');
    expect(platformClips, isEmpty, reason: 'Copy reached the phone clipboard');

    await longPress();
    await t.tap(find.text(VaultClipboard.copyToPhoneLabel));
    await t.pump();
    final out = calls.singleWhere((m) => m.method == 'copySensitive');
    expect((out.arguments as Map)['text'], 'Alex');
    expect(platformClips, isEmpty, reason: 'went out as an ordinary clip, not a sensitive one');
    await VaultClipboard.clear();
  });
}
