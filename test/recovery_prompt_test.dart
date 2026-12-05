// The backup's recovery-code prompt (revoking, starting over, freeing
// space, removing a file from the server). Before Stage 4a its text
// controller was disposed as soon as the dialog returned, while the closing
// animation still drew the field, and Flutter threw; seen on the emulator
// when app_flow_test first typed a code into it.
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/screens/backup_screen.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';

void main() {
  testWidgets('a typed code comes back, and closing the dialog throws nothing', (t) async {
    Future<Uint8List?>? result;
    await t.pumpWidget(MaterialApp(
      home: Builder(
        builder: (ctx) => TextButton(
          onPressed: () => result = showRecoveryInputDialog(ctx, 'Needed to remove a file.'),
          child: const Text('ask'),
        ),
      ),
    ));
    await t.tap(find.text('ask'));
    await t.pumpAndSettle();
    expect(find.text('Needed to remove a file.'), findsOneWidget);

    // Not a code: refused, with a reason, and the dialog stays.
    await t.enterText(find.byKey(const Key('recovery-input')), 'not a code');
    await t.tap(find.byKey(const Key('recovery-ok')));
    await t.pump();
    expect(find.textContaining('That is not a recovery code'), findsOneWidget);

    final secret = Uint8List.fromList(List.generate(32, (i) => i * 7 % 256));
    await t.enterText(find.byKey(const Key('recovery-input')), VaultSync.formatRecoverySecret(secret));
    await t.tap(find.byKey(const Key('recovery-ok')));
    // Every frame of the closing animation, then nothing left over.
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 16));
    }
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.byKey(const Key('recovery-input')), findsNothing);
    expect(await result, secret);
  });

  testWidgets('cancelling gives nothing back', (t) async {
    Future<Uint8List?>? result;
    await t.pumpWidget(MaterialApp(
      home: Builder(
        builder: (ctx) => TextButton(
          onPressed: () => result = showRecoveryInputDialog(ctx, 'why'),
          child: const Text('ask'),
        ),
      ),
    ));
    await t.tap(find.text('ask'));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('recovery-input')), 'abcd');
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(await result, isNull);
  });

  testWidgets('a long explanation on a short screen (the keyboard up) still fits: it scrolls', (t) async {
    t.view.physicalSize = const Size(720, 440);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    await t.pumpWidget(MaterialApp(
      home: Builder(
        builder: (ctx) => TextButton(
          onPressed: () => showRecoveryInputDialog(ctx, 'Starting over moves this vault to a new account. ' * 12),
          child: const Text('ask'),
        ),
      ),
    ));
    await t.tap(find.text('ask'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(find.byKey(const Key('recovery-input')), findsOneWidget);
  });
}
