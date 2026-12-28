// End-to-end UI flow on a real device or emulator.
//
// Before running, grant the cover app's storage permissions so no system
// dialog interrupts the test (see tool/device_test.sh).
//
// Run:  flutter test integration_test/app_flow_test.dart -d <device>
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'dart:convert';

import 'package:gesture_unlock/main.dart' as app;
import 'package:gesture_unlock/vault/eraser.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/services/security_channel_service.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/theme/hidden_code.dart';
import 'package:gesture_unlock/theme/ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:integration_test/integration_test.dart';

import 'support/pins.dart';

/// Optional: --dart-define=SYNC_SERVER=http://127.0.0.1:8080 also drives the
/// Backup screen against a running sync server.
const syncServer = String.fromEnvironment('SYNC_SERVER');
const syncInvite = String.fromEnvironment('SYNC_INVITE', defaultValue: 'dev-invite');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  // New PINs are 8 to 10 characters (Stage 4d).
  const realPin = 'flow-real';
  const decoyPin = 'flow-decy';
  const duressPin = 'flow-dure';
  const noteTitle = 'Checkpoint notes';

  Future<void> waitFor(
    WidgetTester t,
    Finder f, {
    Duration timeout = const Duration(seconds: 45),
    bool gone = false,
  }) async {
    final end = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await t.pump();
      if (f.evaluate().isEmpty == gone) return;
    }
    final onScreen = find
        .byType(Text)
        .evaluate()
        .map((e) => (e.widget as Text).data ?? (e.widget as Text).textSpan?.toPlainText())
        .whereType<String>()
        .where((s) => s.trim().isNotEmpty)
        .toSet()
        .join(' | ');
    final what = gone ? 'absence of $f' : '$f';
    throw TestFailure('Timed out waiting for $what. On screen: $onScreen');
  }

  Future<void> settle(WidgetTester t, [int ms = 600]) async {
    for (var i = 0; i < ms ~/ 100; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await t.pump();
    }
  }

  /// Waits for [f], lets any route transition finish (routes ignore input
  /// while animating), then taps it.
  Future<void> tapWhenReady(WidgetTester t, Finder f) async {
    await waitFor(t, f);
    await settle(t, 700);
    // On a real phone the keyboard can cover a button; scroll it into view.
    await t.ensureVisible(f);
    await settle(t, 300);
    await t.tap(f);
    await t.pump();
  }

  /// Scrolls the screen's list until [f] is built, then taps it. For rows
  /// far down a long list, which a lazy list doesn't build until scrolled to.
  Future<void> scrollToAndTap(WidgetTester t, Finder f) async {
    await settle(t, 400);
    await t.scrollUntilVisible(f, 300, scrollable: find.byType(Scrollable).first, maxScrolls: 40);
    await tapWhenReady(t, f);
  }

  /// Sensitive settings ask for the open vault's PIN first.
  Future<void> confirmPin(WidgetTester t, String pin) async {
    await waitFor(t, find.byKey(const Key('confirm-pin')));
    await settle(t, 400);
    await typePin(t, pin);
    await tapWhenReady(t, find.byKey(const Key('confirm-pin-ok')));
  }

  /// A new PIN, twice, on the keypad of the new-PIN dialog.
  Future<void> newPin(WidgetTester t, String pin) async {
    await waitFor(t, find.byKey(const Key('new-pin-ok')));
    await settle(t, 400);
    await typePin(t, pin);
    await tapWhenReady(t, find.byKey(const Key('new-pin-ok'))); // Next
    await typePin(t, pin);
    await tapWhenReady(t, find.byKey(const Key('new-pin-ok'))); // Save
  }

  /// The system keyboard is not up (the PIN screens draw their own keypad).
  void expectNoSystemKeyboard(WidgetTester t, String where) {
    expect(find.byType(EditableText), findsNothing, reason: '$where: no text field to bring up the keyboard');
    final insets = t.binding.platformDispatcher.views.first.viewInsets.bottom;
    expect(insets, 0, reason: '$where: the system keyboard is not on screen');
  }

  /// The covert entrance: three quick taps on the cover app's title.
  Future<void> openLockScreen(WidgetTester t) async {
    final title = find.byKey(const Key('cover-title'));
    await waitFor(t, title);
    await settle(t, 700);
    for (var i = 0; i < 3; i++) {
      await t.tap(title, warnIfMissed: false);
      await t.pump(const Duration(milliseconds: 120));
    }
    await waitFor(t, find.text('Unlock'));
  }

  Future<void> enterPin(WidgetTester t, String pin) async {
    await waitFor(t, find.text('Unlock'));
    await settle(t, 500);
    await typePin(t, pin);
    await settle(t, 300);
    expectNoSystemKeyboard(t, 'lock screen');
    await tapWhenReady(t, find.text('Unlock'));
  }

  Future<void> lock(WidgetTester t) async {
    await tapWhenReady(t, find.byTooltip('Lock'));
    await waitFor(t, find.text('Add'), gone: true);
    await waitFor(t, find.byKey(const Key('cover-title')));
  }

  testWidgets('first run → vault → note → lock → covert reopen → decoy', (t) async {
    // Fresh install state.
    final container = await VaultService().containerFile();
    if (await container.exists()) await container.delete();
    await const FlutterSecureStorage().deleteAll();

    app.main();

    // ── Setup (PIN only in this build) ──
    await waitFor(t, find.text('Set your vault PIN'));
    await settle(t, 500);
    await typePin(t, realPin);
    expectNoSystemKeyboard(t, 'setup');
    await tapWhenReady(t, find.text('Next'));
    await typePin(t, realPin);
    final setupClock = Stopwatch()..start();
    await tapWhenReady(t, find.text('Create vault'));
    await waitFor(t, find.text('Add'), timeout: const Duration(seconds: 90));
    // ignore: avoid_print
    print('[timing] setup → inside vault: ${setupClock.elapsedMilliseconds} ms');
    expect(await container.exists(), isTrue);

    // ── Add a note ──
    await tapWhenReady(t, find.text('Add'));
    await waitFor(t, find.text('Note'));
    await tapWhenReady(t, find.text('Note'));
    await waitFor(t, find.text('Note').last);
    // Let the editor finish sliding in: until then the vault list (with its
    // own search field) is still on screen underneath.
    await settle(t, 800);
    await t.enterText(find.widgetWithText(TextField, 'Title'), noteTitle);
    await t.enterText(
      find.widgetWithText(TextField, 'Write something'),
      'Met source at 14:00. Do not record names.',
    );
    await tapWhenReady(t, find.byIcon(Icons.check_rounded));
    await waitFor(t, find.text(noteTitle));
    await waitFor(t, find.text('1 item'), timeout: const Duration(seconds: 10));

    // ── Lock: back to the cover app, vault UI gone ──
    await lock(t);
    expect(find.text(noteTitle), findsNothing);

    // ── Wrong PIN is refused ──
    await openLockScreen(t);
    await enterPin(t, 'not-the-pin');
    await waitFor(t, find.text('Not recognised.'), timeout: const Duration(seconds: 20));
    expect(find.text('Add'), findsNothing);
    await settle(t, 1500);

    // ── Right PIN reopens the vault with the note ──
    final unlockClock = Stopwatch()..start();
    await enterPin(t, realPin);
    await waitFor(t, find.text(noteTitle));
    // ignore: avoid_print
    print('[timing] PIN entry → note visible: ${unlockClock.elapsedMilliseconds} ms');

    // ── Create a decoy from Settings ──
    await tapWhenReady(t, find.byTooltip('Settings'));
    await waitFor(t, find.text('Set up a decoy vault'));
    await tapWhenReady(t, find.text('Set up a decoy vault'));
    await confirmPin(t, realPin);
    await newPin(t, decoyPin);
    await waitFor(t, find.text('Change decoy PIN'), timeout: const Duration(seconds: 30));
    await tapWhenReady(t, find.byIcon(Icons.arrow_back_rounded));
    await waitFor(t, find.text('Add'));
    await lock(t);

    // ── Decoy PIN opens an empty vault with no trace of the real one ──
    await openLockScreen(t);
    await enterPin(t, decoyPin);
    await waitFor(t, find.text('Add'));
    expect(find.text(noteTitle), findsNothing);
    await tapWhenReady(t, find.byTooltip('Settings'));
    await waitFor(t, find.text('Change PIN'));
    // The decoy's Settings look like a lone real vault's: the same decoy
    // section, offering to set one up (it can't be told apart at a glance).
    expect(find.text('Decoy vault'), findsOneWidget);
    expect(find.text('Set up a decoy vault'), findsOneWidget);
    expect(find.text('Change decoy PIN'), findsNothing);
    await tapWhenReady(t, find.byIcon(Icons.arrow_back_rounded));
    await waitFor(t, find.text('Add'));
    await lock(t);

    // ── And the real vault still has its note ──
    await openLockScreen(t);
    await enterPin(t, realPin);
    await waitFor(t, find.text(noteTitle));

    // ── An encrypted image opens in the viewer, and closing the viewer
    //    must NOT drop screenshot protection for the vault underneath ──
    final ctx = t.element(find.text('Add'));
    final vaultService = Provider.of<VaultService>(ctx, listen: false);
    final tmp = await getTemporaryDirectory();
    final png = File('${tmp.path}/pic.png')
      ..writeAsBytesSync(base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
      ));
    await vaultService.session!.importFile(
      png,
      VaultItem(
        id: 'img-1',
        title: 'evidence.png',
        category: ItemKind.image,
        mimeType: 'image/png',
        fileSizeBytes: 0,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      ),
    );
    await Provider.of<VaultProvider>(ctx, listen: false).loadVault();
    expect(SecurityChannelService.isSecure, isTrue, reason: 'vault open → protected');
    await tapWhenReady(t, find.text('evidence.png'));
    await waitFor(t, find.byKey(const Key('image-sandboxed')));
    expect(find.textContaining('integrity check'), findsNothing);
    expect(SecurityChannelService.isSecure, isTrue);
    await settle(t, 500);
    await t.pageBack();
    await waitFor(t, find.text('Add'));
    await settle(t, 600);
    expect(SecurityChannelService.isSecure, isTrue, reason: 'closing the viewer must keep the vault protected');

    // ── Backup screen: connect to a server and back the vault up ──
    if (syncServer.isNotEmpty) {
      await tapWhenReady(t, find.byTooltip('Settings'));
      // The row, not the group label above it, which reads 'Backup' too.
      // Below the Erase group (Stage 4d): scrolled to.
      await scrollToAndTap(t, find.widgetWithText(UiRow, 'Backup'));
      await waitFor(t, find.text('Connect'));
      await settle(t, 500);
      await t.enterText(find.widgetWithText(TextField, 'Server address'), syncServer);
      await t.enterText(find.widgetWithText(TextField, 'Invite code (if the server needs one)'), syncInvite);
      // The address field has a note under it now (Stage 4b): with the
      // keyboard up the button can fall out of the built part of the list.
      FocusManager.instance.primaryFocus?.unfocus();
      await settle(t, 800);
      await scrollToAndTap(t, find.text('Connect'));
      // Asked for once in this visit to Settings: not for the switch, nor
      // for starting over, below.
      await confirmPin(t, realPin);
      // The code is shown and confirmed before the account is created.
      await waitFor(t, find.byKey(const Key('recovery-code')));
      final code = t.widget<HiddenCode>(find.byKey(const Key('recovery-code'))).code;
      expect(RegExp(r'^([0-9a-f]{4} ){15}[0-9a-f]{4}$').hasMatch(code), isTrue);
      await tapWhenReady(t, find.byKey(const Key('recovery-written')));
      // The code is hidden now; two of its groups are asked for.
      await waitFor(t, find.byKey(const Key('recovery-group-0')));
      expect(find.byKey(const Key('recovery-code')), findsNothing);
      final groups = code.split(' ');
      for (var i = 0; i < 2; i++) {
        final label = t.widget<TextField>(find.byKey(Key('recovery-group-$i'))).decoration!.labelText!;
        final n = int.parse(RegExp(r'Group (\d+)').firstMatch(label)!.group(1)!);
        await t.enterText(find.byKey(Key('recovery-group-$i')), groups[n - 1]);
      }
      await t.pump();
      await tapWhenReady(t, find.byKey(const Key('recovery-confirm')));
      await waitFor(t, find.text('Not backed up yet'));
      // Stage 4b: an address without a pin is said to be not pinned.
      expect(find.textContaining('Not pinned'), findsOneWidget);
      // Automatic backup is on by default once connected. It is turned off
      // here, as a user can, so that what "Back up now" reports below is
      // its own work: with uploads while locked on, the automatic run
      // starts 3 s after any change, and this test's taps take about 4 s
      // (settles and scrolling), so the automatic run got there first
      // ("0 sent", "0 removed"), the expected text never came, and the
      // 30 s inactivity lock took the vault off the screen.
      expect(t.widget<Switch>(find.byKey(const Key('auto-backup'))).value, isTrue);
      await scrollToAndTap(t, find.byKey(const Key('auto-backup')));
      await settle(t, 400);
      expect(t.widget<Switch>(find.byKey(const Key('auto-backup'))).value, isFalse);
      await t.scrollUntilVisible(find.text('Back up now'), -300, scrollable: find.byType(Scrollable).first, maxScrolls: 40);
      final backupClock = Stopwatch()..start();
      await tapWhenReady(t, find.text('Back up now'));
      // The automatic run may still have started before it was turned off
      // (3 s after connecting): then it sent the two, and this run found
      // them up to date. Either way both are on the server now.
      await waitFor(
        t,
        find.byWidgetPredicate((w) =>
            w is Text &&
            ((w.data ?? '').contains('Backup finished: 2 sent') ||
                (w.data ?? '').contains('Backup finished: 0 sent, 2 already up to date'))),
        timeout: const Duration(seconds: 90),
      );
      // ignore: avoid_print
      print('[timing] Back up now → finished: ${backupClock.elapsedMilliseconds} ms'
          '${find.textContaining('Backup finished: 2 sent').evaluate().isEmpty ? ' (the automatic run had sent them)' : ''}');
      // A second tap has nothing new to send.
      await tapWhenReady(t, find.text('Back up now'));
      await waitFor(t, find.textContaining('Backup finished: 0 sent, 2 already up to date'),
          timeout: const Duration(seconds: 60));
      // Restoring finds nothing missing.
      await scrollToAndTap(t, find.byKey(const Key('restore-missing')));
      await tapWhenReady(t, find.byKey(const Key('restore-latest')));
      await waitFor(t, find.textContaining('Nothing to restore'), timeout: const Duration(seconds: 60));
      // The account's phones: just this one.
      await scrollToAndTap(t, find.byKey(const Key('devices-load')));
      await waitFor(t, find.text('This phone'));
      expect(find.text('Another phone'), findsNothing);

      // ── Stage 4a: what the backup's checks found is shown until read ──
      await tapWhenReady(t, find.byIcon(Icons.arrow_back_rounded));
      await waitFor(t, find.text('Settings'));
      await vaultService.session!.putExtra('sync.alarm', BackupAlarm('junk', 2, DateTime.now()).toJson());
      // Below the Erase group (Stage 4d): scrolled to.
      await scrollToAndTap(t, find.widgetWithText(UiRow, 'Backup'));
      await waitFor(t, find.byKey(const Key('backup-alarm')));
      expect(find.textContaining('sent the real pieces again'), findsOneWidget);
      await tapWhenReady(t, find.byKey(const Key('backup-alarm-dismiss')));
      await waitFor(t, find.byKey(const Key('backup-alarm')), gone: true);
      expect(VaultSync.alarm(vaultService.session!), isNull);

      // ── Remove from the backup now: the note leaves the vault, then the server ──
      final noteId = vaultService.session!.entries.firstWhere((e) => e.item.title == noteTitle).item.id;
      await vaultService.session!.delete(noteId);
      // Dismissing scrolled the list; the button is at the top.
      await settle(t, 400);
      await t.scrollUntilVisible(find.text('Back up now'), -300, scrollable: find.byType(Scrollable).first, maxScrolls: 40);
      await tapWhenReady(t, find.text('Back up now'));
      await waitFor(t, find.textContaining('1 removed'), timeout: const Duration(seconds: 60));
      await scrollToAndTap(t, find.byKey(const Key('history-open')));
      await waitFor(t, find.byKey(Key('history-$noteId')), timeout: const Duration(seconds: 60));
      await tapWhenReady(t, find.byKey(Key('history-$noteId')));
      await tapWhenReady(t, find.byKey(Key('remove-now-$noteId')));
      await tapWhenReady(t, find.byKey(const Key('remove-now-go')));
      await waitFor(t, find.byKey(const Key('recovery-input')));
      await t.enterText(find.byKey(const Key('recovery-input')), code);
      await tapWhenReady(t, find.byKey(const Key('recovery-ok')));
      await waitFor(t, find.textContaining('from the server.'), timeout: const Duration(seconds: 25));
      await waitFor(t, find.byKey(Key('remove-now-$noteId')), gone: true, timeout: const Duration(seconds: 60));
      await tapWhenReady(t, find.byIcon(Icons.arrow_back_rounded));
      await waitFor(t, find.byKey(const Key('history-open')));

      // ── Start over: a new account, with a NEW recovery code ──
      final oldAccount = VaultSync().status(vaultService.session!).account;
      await scrollToAndTap(t, find.byKey(const Key('start-over')));
      await waitFor(t, find.byKey(const Key('recovery-input')));
      await t.enterText(find.byKey(const Key('recovery-input')), code);
      await tapWhenReady(t, find.byKey(const Key('recovery-ok')));
      await waitFor(t, find.byKey(const Key('recovery-code')));
      final newCode = t.widget<HiddenCode>(find.byKey(const Key('recovery-code'))).code;
      expect(newCode, isNot(code));
      expect(find.textContaining('NEW recovery code'), findsOneWidget);
      await tapWhenReady(t, find.byKey(const Key('recovery-written')));
      await waitFor(t, find.byKey(const Key('recovery-group-0')));
      final newGroups = newCode.split(' ');
      for (var i = 0; i < 2; i++) {
        final label = t.widget<TextField>(find.byKey(Key('recovery-group-$i'))).decoration!.labelText!;
        final n = int.parse(RegExp(r'Group (\d+)').firstMatch(label)!.group(1)!);
        await t.enterText(find.byKey(Key('recovery-group-$i')), newGroups[n - 1]);
      }
      await t.pump();
      await tapWhenReady(t, find.byKey(const Key('recovery-confirm')));
      // Done, or an error (shown before the inactivity lock can hide it).
      await waitFor(
        t,
        find.byWidgetPredicate((w) =>
            (w is Text && (w.data ?? '').contains('Moved to a new backup account')) ||
            (w is Icon && w.icon == Icons.error_outline_rounded)),
        timeout: const Duration(seconds: 180),
      );
      expect(find.byIcon(Icons.error_outline_rounded), findsNothing,
          reason: find.byType(Text).evaluate().map((e) => (e.widget as Text).data ?? '').join(' | '));
      expect(VaultSync().status(vaultService.session!).account, isNot(oldAccount));
      expect(VaultSync().startOverPending(vaultService.session!), isFalse);
      await tapWhenReady(t, find.byIcon(Icons.arrow_back_rounded));
      // Settings is still scrolled down to Backup, so look for its title.
      await waitFor(t, find.text('Settings'));
      await waitFor(t, find.text('Back up now'), gone: true);
      await tapWhenReady(t, find.byIcon(Icons.arrow_back_rounded));
      await waitFor(t, find.text('Add'));
    }

    // ── A duress PIN, set from Settings (Stage 4d: no decoy needed). Typed at
    //    the lock screen it erases everything on the phone; nothing opens,
    //    and the app is only the cover from then on ──
    await tapWhenReady(t, find.byTooltip('Settings'));
    await scrollToAndTap(t, find.text('Set up a duress PIN'));
    await confirmPin(t, realPin);
    await waitFor(t, find.textContaining('Duress PIN: erases everything on this phone; nothing opens.'));
    await tapWhenReady(t, find.byKey(const Key('duress-understood')));
    await newPin(t, duressPin);
    await waitFor(t, find.text('Change duress PIN'), timeout: const Duration(seconds: 30));
    await tapWhenReady(t, find.byIcon(Icons.arrow_back_rounded));
    await waitFor(t, find.text('Add'));
    await lock(t);
    final size = await container.length();
    await openLockScreen(t);
    await enterPin(t, duressPin);
    await waitFor(t, find.text('Unlock'), gone: true, timeout: const Duration(seconds: 30));
    await waitFor(t, find.byKey(const Key('cover-title')));
    expect(find.text('Not recognised.'), findsNothing);
    for (var i = 0; i < 300 && await PhoneEraser.pending(); i++) {
      await settle(t, 200);
    }
    expect(await container.length(), size, reason: 'the vault file stays, overwritten, at its size');
    // The covert entrance does nothing now.
    final title = find.byKey(const Key('cover-title'));
    for (var i = 0; i < 3; i++) {
      await t.tap(title, warnIfMissed: false);
      await t.pump(const Duration(milliseconds: 120));
    }
    await settle(t, 1500);
    expect(find.text('Unlock'), findsNothing);
    await settle(t, 1500);
    expect(SecurityChannelService.isSecure, isFalse, reason: 'cover app must behave like a normal app');

    // ignore: avoid_print
    print('[info] container size: ${(await container.length()) ~/ (1024 * 1024)} MiB on ${Platform.operatingSystem}');
  });
}
