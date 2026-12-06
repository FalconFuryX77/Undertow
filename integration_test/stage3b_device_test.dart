// Stage 3b in the real app on a device: a vault left by v3.4 (6-digit PIN,
// decoy, duress PIN) opens through the new keypad and is upgraded; the
// vault suggests a longer PIN and setting the duress PIN again; "This
// phone" and "What I exported" show; an export through the real picker
// path is listed and deleted from the vault.
//
// Prints "[shot] <name>" when a screen is ready to photograph:
// tool/stage3b_shots.sh takes the screenshots (run with
// --dart-define=SECURE_WINDOW=false, as tool/device_test.sh does).
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/main.dart' as app;
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/screens/export_dialog.dart';
import 'package:gesture_unlock/screens/export_log_screen.dart';
import 'package:gesture_unlock/screens/phone_screen.dart';
import 'package:gesture_unlock/screens/settings_screen.dart';
import 'package:gesture_unlock/services/export_store.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

import 'support/pins.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  Future<void> idle(WidgetTester t, int ms) async {
    for (var i = 0; i < ms ~/ 100; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await t.pump();
    }
  }

  Future<void> waitFor(WidgetTester t, Finder f, {int seconds = 60}) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    while (f.evaluate().isEmpty) {
      if (DateTime.now().isAfter(end)) throw TestFailure('Timed out waiting for $f');
      await idle(t, 150);
    }
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await waitFor(t, f);
    await idle(t, 500);
    await t.ensureVisible(f);
    await idle(t, 200);
    await t.tap(f);
    await t.pump();
  }

  Future<void> shot(WidgetTester t, String name) async {
    await idle(t, 800);
    // ignore: avoid_print
    print('[shot] $name');
    await idle(t, 2500);
  }

  /// The list of the screen on top (not one under it, or a text field's).
  Finder list(WidgetTester t) {
    final screens = [find.byType(ExportLogScreen), find.byType(PhoneScreen), find.byType(SettingsScreen)];
    for (final sc in screens) {
      if (sc.evaluate().isNotEmpty) {
        return find.descendant(of: sc, matching: find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.down)).first;
      }
    }
    return find.byType(Scrollable).first;
  }

  Future<void> openLockScreen(WidgetTester t) async {
    await waitFor(t, find.byKey(const Key('cover-title')));
    await idle(t, 700);
    for (var i = 0; i < 3; i++) {
      await t.tap(find.byKey(const Key('cover-title')), warnIfMissed: false);
      await t.pump(const Duration(milliseconds: 120));
    }
    await waitFor(t, find.text('Unlock'));
  }

  testWidgets('a v3.4 vault in the app: keypad, upgrade, suggestions, This phone, exports', (t) async {
    final svc = VaultService();
    final container = await svc.containerFile();
    if (await container.exists()) await container.delete();
    await const FlutterSecureStorage().deleteAll();
    // A vault as v3.4 left it on this phone: a 6-digit PIN under the old
    // single-HMAC key, a decoy and a duress PIN.
    final old = VaultCrypto(binding: AndroidDeviceBinding(), minPinLength: 1, legacyWrites: true);
    final s0 = await VaultContainer.create(container, old, pin: pb('135790'), initialChunks: 64);
    final now = DateTime.now();
    await s0.importBytes(
      Uint8List.fromList(List.generate(40000, (i) => i & 0xff)),
      VaultItem(id: 'doc', title: 'Interview notes.pdf', category: VaultCategory.document, mimeType: 'application/pdf',
          fileSizeBytes: 40000, createdAt: now, updatedAt: now),
    );
    await s0.createDecoy(pin: pb('246802'));
    await s0.setDuressPin(pb('975310'));
    await s0.close();
    // An export left by an earlier version in the app's hidden folder.
    final legacy = await getDownloadsDirectory();
    await legacy!.create(recursive: true);
    await File('${legacy.path}/Old export.jpg').writeAsBytes(List.filled(2048, 7));

    app.main();
    await openLockScreen(t);
    await typePin(t, '1357');
    await shot(t, 'lock_screen_digits');
    await tap(t, find.byKey(const Key('pin-mode-abc')));
    await shot(t, 'lock_screen_letters');
    await tap(t, find.byKey(const Key('pin-mode-123')));
    for (var i = 0; i < 4; i++) {
      await tap(t, find.byKey(const Key('pin-backspace')));
    }
    expect(find.byType(EditableText), findsNothing);
    await typePin(t, '135790');
    await tap(t, find.text('Unlock'));
    await waitFor(t, find.byTooltip('Lock'), seconds: 90);
    final session = Provider.of<VaultService>(t.element(find.byTooltip('Lock')), listen: false).session!;
    expect(session.pinSlotRewritten, isTrue, reason: 'upgraded at this unlock');
    expect(find.byKey(const Key('short-pin-hint')), findsOneWidget);
    // Stage 4d: first, once, what the duress PIN does now (the renewal
    // hint waits until that has been read).
    expect(find.byKey(const Key('duress-meaning-hint')), findsOneWidget);
    await shot(t, 'vault_suggestions');

    // This phone
    await tap(t, find.byTooltip('Settings'));
    await waitFor(t, find.byType(SettingsScreen));
    await idle(t, 800);
    await t.scrollUntilVisible(find.byKey(const Key('settings-phone')), 300, scrollable: list(t));
    await tap(t, find.byKey(const Key('settings-phone')));
    await waitFor(t, find.byKey(const Key('phone-key-level')));
    await shot(t, 'this_phone');
    await tap(t, find.byIcon(Icons.arrow_back_rounded).last);
    await idle(t, 1000);

    // An export, written where a picker would have put it (the system
    // picker is another app's screen and isn't driven here), then listed
    // and deleted from the vault.
    final out = File('${(await getTemporaryDirectory()).path}/Interview notes.pdf');
    if (await out.exists()) await out.delete();
    pickExportDestination = (name, mime) async => Uri.file(out.path).toString();
    await tap(t, find.byTooltip('Back').last);
    await idle(t, 1000);
    await waitFor(t, find.text('Interview notes.pdf'));
    final ctx = t.element(find.text('Interview notes.pdf'));
    final item = Provider.of<VaultProvider>(ctx, listen: false).allItems.single;
    final exporting = exportWithConfirmation(ctx, item);
    await waitFor(t, find.byKey(const Key('export-confirm')));
    await shot(t, 'export_confirm');
    await tap(t, find.byKey(const Key('export-confirm')));
    await exporting;
    await waitFor(t, find.byKey(const Key('export-done')));
    expect(await out.length(), 40000);
    expect(ExportLog.records(session).single.title, 'Interview notes.pdf');

    await tap(t, find.byTooltip('Settings'));
    await waitFor(t, find.byType(SettingsScreen));
    await idle(t, 800);
    await t.scrollUntilVisible(find.byKey(const Key('settings-exports')), 300, scrollable: list(t));
    await tap(t, find.byKey(const Key('settings-exports')));
    await waitFor(t, find.text('Old export.jpg'));
    await shot(t, 'what_i_exported');
    final rec = ExportLog.records(session).single;
    await tap(t, find.byKey(Key('export-delete-${rec.id}')));
    await waitFor(t, find.text('"Interview notes.pdf" deleted.'));
    expect(await out.exists(), isFalse);
    expect(ExportLog.records(session), isEmpty);
    await t.scrollUntilVisible(find.byKey(const Key('old-exports-delete-all')), 300, scrollable: list(t));
    await tap(t, find.byKey(const Key('old-exports-delete-all')));
    await waitFor(t, find.text('1 earlier export deleted.'));
    expect(await File('${legacy.path}/Old export.jpg').exists(), isFalse);
    await tap(t, find.byIcon(Icons.arrow_back_rounded).last);
    await idle(t, 1000);

    // The new-PIN dialog (change PIN, after the PIN check), then cancel.
    await t.scrollUntilVisible(find.text('Change PIN'), -300, scrollable: list(t));
    await tap(t, find.text('Change PIN'));
    await waitFor(t, find.byKey(const Key('confirm-pin')));
    await typePin(t, '135790');
    await tap(t, find.byKey(const Key('confirm-pin-ok')));
    await waitFor(t, find.byKey(const Key('new-pin-ok')), seconds: 30);
    await typePin(t, '1234');
    await shot(t, 'new_pin_dialog');
    await tap(t, find.text('Cancel'));
    await tap(t, find.byIcon(Icons.arrow_back_rounded));
    await tap(t, find.byTooltip('Lock'));
    await waitFor(t, find.byKey(const Key('cover-title')));

    // The setup screen, as a new user sees it.
    await svc.lock();
    await container.delete();
    // ignore: avoid_print
    print('[stage3b] done');
  });

  testWidgets('setup screen', (t) async {
    final container = await VaultService().containerFile();
    if (await container.exists()) await container.delete();
    app.main();
    await waitFor(t, find.text('Set your vault PIN'));
    await typePin(t, '2468');
    await t.drag(find.byType(SingleChildScrollView).first, const Offset(0, 2000)); // back to the top
    await shot(t, 'setup');
  });
}
