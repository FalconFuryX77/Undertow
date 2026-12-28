// A lock must leave nothing of the vault on the cover screen: not its
// screens, and not a message one of them was showing.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/navigation/vault_routes.dart';

void main() {
  testWidgets('a vault message does not stay on the cover after a lock', (t) async {
    await t.pumpWidget(MaterialApp(
      navigatorKey: rootNavigatorKey,
      scaffoldMessengerKey: rootMessengerKey,
      navigatorObservers: [vaultRoutes],
      home: const Scaffold(body: Text('cover')),
    ));
    rootNavigatorKey.currentState!.push(MaterialPageRoute<void>(
      settings: RouteSettings(name: '${vaultRoutePrefix}home'),
      builder: (ctx) => Scaffold(
        body: TextButton(
          onPressed: () => ScaffoldMessenger.of(ctx).showSnackBar(
            const SnackBar(content: Text('Encrypted "source-list.pdf".'), duration: Duration(seconds: 6)),
          ),
          child: const Text('import'),
        ),
      ),
    ));
    await t.pumpAndSettle();
    await t.tap(find.text('import'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 20));
    await t.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('source-list.pdf'), findsOneWidget);

    clearVaultFromScreen();
    await t.pump(); // the very next frame: it does not slide out either

    expect(find.text('cover'), findsOneWidget);
    expect(find.text('import'), findsNothing);
    expect(find.textContaining('source-list.pdf'), findsNothing,
        reason: 'the message named a vault file and was still on the cover');
    await t.pump(const Duration(seconds: 7));
  });
}
