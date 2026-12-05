// The vault's clipboard: Copy and Cut stay inside the app, Paste takes from
// there, and the phone's clipboard is touched only by the two menu items
// that name it.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/services/vault_clipboard.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <MethodCall>[];
  final platformSets = <MethodCall>[];
  String? phoneClip;

  setUp(() async {
    await VaultClipboard.clear();
    calls.clear();
    platformSets.clear();
    phoneClip = null;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('com.example.secretvault/security'), (call) async {
      calls.add(call);
      return true;
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      switch (call.method) {
        case 'Clipboard.setData':
          platformSets.add(call);
          return null;
        case 'Clipboard.getData':
          return phoneClip == null ? null : {'text': phoneClip};
        case 'Clipboard.hasStrings':
          return {'value': phoneClip != null};
      }
      return null;
    });
  });

  Future<(TextEditingController, EditableTextState)> field(WidgetTester t, String text) async {
    final c = TextEditingController(text: text);
    await t.pumpWidget(MaterialApp(
      home: Scaffold(body: TextField(controller: c, contextMenuBuilder: vaultContextMenu)),
    ));
    await t.tap(find.byType(TextField));
    await t.pump();
    return (c, t.state<EditableTextState>(find.byType(EditableText)));
  }

  Future<void> menu(WidgetTester t, EditableTextState state) async {
    state.hideToolbar();
    await t.pump();
    // The menu asks the phone whether its clipboard has text.
    await t.runAsync(() => state.clipboardStatus.update());
    state.showToolbar();
    await t.pumpAndSettle();
  }

  bool touchedPhone() => platformSets.isNotEmpty || calls.any((m) => m.method == 'copySensitive');

  testWidgets('Copy and Cut stay in the vault; nothing that leaves is offered unasked', (t) async {
    final (c, state) = await field(t, 'the source is Alex');
    c.selection = const TextSelection(baseOffset: 14, extentOffset: 18);
    await menu(t, state);
    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Share'), findsNothing);
    expect(find.textContaining('Search'), findsNothing);
    expect(find.text('Look Up'), findsNothing);

    await t.tap(find.text('Copy'));
    await t.pump();
    expect(VaultClipboard.held, 'Alex');
    expect(touchedPhone(), isFalse, reason: 'Copy put vault text on the phone clipboard');

    c.selection = const TextSelection(baseOffset: 0, extentOffset: 4);
    await menu(t, state);
    await t.tap(find.text('Cut'));
    await t.pump();
    expect(c.text, 'source is Alex');
    expect(VaultClipboard.held, 'the ');
    expect(touchedPhone(), isFalse, reason: 'Cut put vault text on the phone clipboard');
  });

  testWidgets('Paste takes from the vault clipboard, even when the phone clipboard is empty', (t) async {
    final (c, state) = await field(t, 'met  at noon');
    VaultClipboard.copy('Alex');
    c.selection = const TextSelection.collapsed(offset: 4);
    await menu(t, state);
    expect(find.text(VaultClipboard.pasteFromPhoneLabel), findsNothing);
    await t.tap(find.text('Paste'));
    await t.pump();
    expect(c.text, 'met Alex at noon');
    expect(c.selection, const TextSelection.collapsed(offset: 8));
    expect(VaultClipboard.held, 'Alex', reason: 'pasting must not empty the vault clipboard');
  });

  testWidgets('text from outside comes in, and the phone clipboard is left as it was', (t) async {
    phoneClip = 'from outside';
    final (c, state) = await field(t, '');
    await menu(t, state);
    // Nothing in the vault clipboard: one ordinary Paste.
    expect(find.text(VaultClipboard.pasteFromPhoneLabel), findsNothing);
    await t.tap(find.text('Paste'));
    await t.pumpAndSettle();
    expect(c.text, 'from outside');
    expect(phoneClip, 'from outside');
    expect(platformSets, isEmpty, reason: 'pasting rewrote the phone clipboard');
    expect(calls.where((m) => m.method == 'clearSensitive'), isEmpty, reason: 'pasting cleared the phone clipboard');
  });

  testWidgets('with both clipboards full, both are offered and each pastes its own', (t) async {
    phoneClip = 'OUT';
    VaultClipboard.copy('IN');
    final (c, state) = await field(t, '');
    await menu(t, state);
    expect(find.text('Paste'), findsOneWidget);
    expect(find.text(VaultClipboard.pasteFromPhoneLabel), findsOneWidget);
    await t.tap(find.text('Paste'));
    await t.pump();
    expect(c.text, 'IN');

    await menu(t, state);
    await t.tap(find.text(VaultClipboard.pasteFromPhoneLabel));
    await t.pumpAndSettle();
    expect(c.text, 'INOUT');
  });

  testWidgets('Copy to phone is the only way out: sensitive, gone after a minute', (t) async {
    final (c, state) = await field(t, 'the source is Alex');
    c.selection = const TextSelection(baseOffset: 14, extentOffset: 18);
    await menu(t, state);
    await t.tap(find.text(VaultClipboard.copyToPhoneLabel));
    await t.pump();
    final out = calls.singleWhere((m) => m.method == 'copySensitive');
    expect((out.arguments as Map)['text'], 'Alex');
    expect(platformSets, isEmpty, reason: 'went out as an ordinary clip, not a sensitive one');
    expect(VaultClipboard.held, isNull, reason: 'Copy to phone is not Copy');

    calls.clear();
    await t.pump(VaultClipboard.clearAfter + const Duration(seconds: 1));
    expect(calls.map((m) => m.method), contains('clearSensitive'));
  });

  testWidgets('a lock empties the vault clipboard and takes back what was sent out', (t) async {
    VaultClipboard.copy('secret');
    await VaultClipboard.copyToPhone('sent out');
    calls.clear();
    await VaultClipboard.clear();
    expect(VaultClipboard.held, isNull);
    expect(calls.map((m) => m.method), ['clearSensitive']);
    // The minute timer was cancelled with it.
    calls.clear();
    await t.pump(VaultClipboard.clearAfter + const Duration(seconds: 1));
    expect(calls, isEmpty);
  });

  testWidgets('a read-only vault field never offers Paste', (t) async {
    VaultClipboard.copy('IN');
    final c = TextEditingController(text: 'fixed text');
    await t.pumpWidget(MaterialApp(
      home: Scaffold(body: TextField(controller: c, readOnly: true, contextMenuBuilder: vaultContextMenu)),
    ));
    await t.tap(find.byType(TextField));
    await t.pump();
    c.selection = const TextSelection(baseOffset: 0, extentOffset: 5);
    final state = t.state<EditableTextState>(find.byType(EditableText));
    state.showToolbar();
    await t.pumpAndSettle();
    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Paste'), findsNothing);
  });
}
