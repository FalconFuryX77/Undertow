// Window protections that only Android can show. Driven by
// tool/hardening_test.sh, which reads the "[hard]" lines this prints and
// inspects the app's window from outside (dumpsys) while the test waits.
//
// Must run with the real window flags: --dart-define=SECURE_WINDOW=true.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/config/features.dart';
import 'package:gesture_unlock/main.dart' as app;
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:integration_test/integration_test.dart';

import 'support/pins.dart';

const hold = Duration(seconds: int.fromEnvironment('HARD_HOLD', defaultValue: 10));

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  Future<void> waitFor(WidgetTester t, Finder f) async {
    final end = DateTime.now().add(const Duration(seconds: 90));
    while (DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await t.pump();
      if (f.evaluate().isNotEmpty) return;
    }
    throw TestFailure('Timed out waiting for $f');
  }

  Future<void> holdFor(WidgetTester t, String marker) async {
    // ignore: avoid_print
    print('[hard] $marker');
    final end = DateTime.now().add(hold);
    while (DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await t.pump();
    }
  }

  testWidgets('window protections on the cover and on a vault screen', (t) async {
    expect(Features.secureWindow, isTrue, reason: 'run with --dart-define=SECURE_WINDOW=true');
    // Fresh install state.
    final container = await VaultService().containerFile();
    if (await container.exists()) await container.delete();
    await const FlutterSecureStorage().deleteAll();
    app.main();

    // First run opens on the setup screen, where the PIN is typed.
    await waitFor(t, find.text('Set your vault PIN'));

    // Autofill is off for the whole window, cover included: the phone's
    // password service is never told about a field in this app.
    const channel = MethodChannel('com.example.secretvault/security');
    final state = await channel.invokeMapMethod<String, Object?>('windowState');
    // View.IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS
    expect(state!['autofill'], 8);

    await holdFor(t, 'vault-screen');

    // Create a vault, lock it: the cover must behave like any app again.
    await typePin(t, 'hardening-pin');
    await t.tap(find.text('Next'));
    await t.pump();
    await typePin(t, 'hardening-pin');
    await t.tap(find.text('Create vault'));
    await waitFor(t, find.text('Add'));
    await Future<void>.delayed(const Duration(seconds: 1));
    await t.pump();
    await t.tap(find.byTooltip('Lock'));
    await waitFor(t, find.byKey(const Key('cover-title')));
    await holdFor(t, 'cover');

    if (await container.exists()) await container.delete();
    await const FlutterSecureStorage().deleteAll();
  });
}
