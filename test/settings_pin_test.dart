// Settings about getting into the vault, locking it, and what happens to its
// data ask for the PIN before they change: each one here is tapped, with the
// PIN cancelled, wrong and right. Asked once for each visit to Settings.
// test/settings_pin_code_test.dart reads the code for settings that don't ask.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/cover/cover_settings.dart';
import 'package:gesture_unlock/models/vault_state.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/screens/settings_screen.dart';
import 'package:gesture_unlock/screens/settings_visit.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/export_pin.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/auto_backup.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/sealed_mode.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/text/texts.g.dart';
import 'package:gesture_unlock/theme/ui.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';

import 'support/away.dart';
import 'support/pins.dart';

const realPin = '48291357';
const decoyPin = 'groceries';

final Finder question = find.byKey(const Key('confirm-pin'));

/// The switch that is, or is in, the one widget [at] finds.
Finder switchAt(Finder at) => find.descendant(of: at, matching: find.byType(Switch), matchRoot: true);

class Setting {
  final String name;

  /// The screen it is on, opened from Settings. Null: Settings itself.
  final Finder? screen;

  /// Before the screen is opened: how the vault is set.
  final Future<void> Function(VaultSession s)? before;

  /// Everything up to the question for the PIN.
  final Future<void> Function(WidgetTester t) change;

  /// What is stored.
  final FutureOr<Object?> Function(VaultSession s) stored;

  /// What the screen shows of it, where that is more than what is stored.
  final Object? Function(WidgetTester t)? shown;

  /// What comes after the PIN, where that isn't the change itself.
  final Finder? next;

  const Setting(this.name, this.change, this.stored, {this.screen, this.before, this.shown, this.next});
}

final Finder _backup = find.widgetWithText(UiRow, Tx.backup);
final Finder _cover = find.byKey(const Key('settings-cover'));

Future<void> Function(WidgetTester) tapOn(Finder f) => (t) async {
      await t.tap(f);
      await t.pumpAndSettle();
    };

Future<void> Function(WidgetTester) tapKeys(List<String> keys) => (t) async {
      for (final k in keys) {
        await t.tap(find.byKey(Key(k)).last);
        await t.pumpAndSettle();
      }
    };

/// A switch, on [screen].
Setting toggle(String name, Finder at, FutureOr<Object?> Function(VaultSession) stored,
        {Finder? screen, Future<void> Function(VaultSession)? before}) =>
    Setting(name, tapOn(switchAt(at)), stored,
        screen: screen, before: before, shown: (t) => t.widget<Switch>(switchAt(at)).value);

final Finder _leave = find.widgetWithText(UiRow, 'Lock when I leave the app');
final Finder _exports = find.byKey(const Key('settings-export-pin'));

Future<void> _connected(VaultSession s) => s.putExtra('sync.config', {
      'server': 'https://backup.example.org/',
      'identity': {'account': 'acct'},
    });

Future<void> _offered(VaultSession s) => s.putExtra(
    SealedSettings.offerKey, {'on': true, 'pub': '00' * 32, 'fp': 'ab12 cd34', 'issued': '2026-01-01T00:00:00Z'});

final List<Setting> settings = [
  toggle('lock when I leave', _leave, (_) => AuthService().getAutoLockOnSwitch()),
  toggle('exports ask for the PIN: on', _exports, ExportPin.asks),
  toggle('exports ask for the PIN: off', _exports, ExportPin.asks, before: (s) => ExportPin.setAsks(s, true)),
  Setting('lock when idle', (t) async {
    await tapKeys(['idle-timeout'])(t);
    await tapOn(find.text('2m').hitTestable().last)(t);
  }, (_) => AuthService().getInactivityTimeout(),
      shown: (t) => t.widget<DropdownButton<int>>(find.byKey(const Key('idle-timeout'))).value),
  toggle('remote erase: not at all', find.byKey(Key(Tx.eraseOff)), (s) => VaultSync.eraseSettings(s).notErasable),
  Setting('remote erase: how often it asks', tapKeys([Tx.eraseCheckin, Tx.eraseOptionX(24)]),
      (s) => VaultSync.eraseSettings(s).checkinHours),
  Setting('remote erase: how long it confirms', tapKeys([Tx.eraseRetry, Tx.eraseOptionX(24)]),
      (s) => VaultSync.eraseSettings(s).retryHours),
  Setting('remote erase: how long it listens', tapKeys([Tx.eraseListen, Tx.eraseOptionX(30)]),
      (s) => VaultSync.eraseSettings(s).listenDays),
  toggle('remote erase: the notification', find.byKey(Key(Tx.eraseNotify)), (s) => VaultSync.eraseSettings(s).notify),
  Setting('the way in: the title', tapKeys(['door-title']), (_) => '${CoverSettings.instance.doorOrder}',
      screen: _cover, before: (_) => CoverSettings.instance.setDoor([3, 1, 2, 0, 4, 5, 6, 7, 8, 9])),
  Setting('the way in: the strip', tapKeys(['door-strip']), (_) => CoverSettings.instance.doorOrder,
      screen: _cover, next: find.byKey(const Key('door-setup-0'))),
  Setting('connecting', (t) async {
    await t.enterText(find.widgetWithText(TextField, 'Server address'), 'https://backup.example.org');
    await tapOn(find.text('Connect'))(t);
  }, (s) => VaultSync().status(s).isConnected,
      screen: _backup,
      before: (s) => s.putExtra('sync.config', null),
      next: find.byKey(const Key('recovery-code'))),
  Setting('disconnecting', (t) async {
    await tapOn(find.widgetWithText(UiRow, 'Disconnect'))(t);
    await tapOn(find.widgetWithText(TextButton, 'Disconnect'))(t);
  }, (s) => VaultSync().status(s).isConnected, screen: _backup),
  Setting('starting over', tapKeys(['start-over']), (s) => VaultSync().status(s).account,
      screen: _backup, next: find.byKey(const Key('recovery-input'))),
  toggle('back up by itself', find.byKey(Key(Tx.autoBackup)), AutoBackup.isEnabled, screen: _backup),
  toggle('previews first', find.byKey(const Key('previews-first')), VaultSync.previewsFirst, screen: _backup),
  toggle('full size on Wi-Fi', find.byKey(const Key('originals-wifi')), VaultSync.originalsOnWifiOnly, screen: _backup),
  toggle('upload while locked', find.byKey(const Key('locked-upload')), VaultSync.lockedUpload, screen: _backup),
  toggle('Tor', find.byKey(Key(Tx.backupTor)), VaultSync.usesTor, screen: _backup, before: (s) => s.putExtra('sync.tor', true)),
  Setting('the stop code', tapKeys(['stop-code']), VaultSync.hasStopCode,
      screen: _backup, next: find.byKey(const Key('new-pin-ok'))),
  Setting('what this phone keeps', tapKeys(['keep-setting', 'keep-previewsOnly', 'keep-confirm']),
      (s) => VaultSync.keepSettings(s).mode,
      screen: _backup, shown: (t) => find.text('Previews only').evaluate().length),
  Setting('how long old versions are kept', (t) async {
    await tapKeys(['free-space', 'retention-days'])(t);
    await tapOn(find.text('Keep for 7 days').hitTestable().last)(t);
    await tapKeys(['free-space-go'])(t);
  }, VaultSync.retentionDays, screen: _backup),
  Setting('sealing', tapKeys([Tx.sealedAccept]), SealedSettings.isOn, screen: _backup, before: _offered),
  Setting('not sealing', tapKeys([Tx.sealedDecline]), (s) => SealedSettings.offer(s) == null,
      screen: _backup, before: _offered),
  Setting('putting a backup alarm away', tapKeys([Tx.backupAlarmDismiss]), (s) => VaultSync.alarms(s).length,
      screen: _backup,
      before: (s) => s.putExtra('sync.alarm', [BackupAlarm('rollback', 1, DateTime(2026, 12, 6)).toJson()]),
      shown: (t) => find.byKey(Key(Tx.backupAlarmX('rollback'))).evaluate().length),
];

void main() {
  late Directory tmp;
  late VaultService vault;
  late UnlockProvider unlock;

  /// Every vibration the lock asks for.
  final felt = <String>[];

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    CoverSettings.instance = CoverSettings(MemoryCoverStore());
    await CoverSettings.instance.load(askSkin: false);
    tmp = await Directory.systemTemp.createTemp('settings_pin');
    vault = VaultService(
      crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
    );
    unlock = UnlockProvider(
      vaultService: vault,
      authService: AuthService(),
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
      afterLock: () async {},
      vibrate: (pattern) => felt.add('$pattern'),
    );
  });

  tearDown(() async {
    SettingsVisit.now = DateTime.now;
    unlock.dispose();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {} // Windows may still hold the vault file for a moment
  });

  Future<void> settle(WidgetTester t, [int rounds = 10]) async {
    for (var i = 0; i < rounds; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  /// Waits (vault work runs outside the test's clock) until [done].
  Future<void> until(WidgetTester t, bool Function() done) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await settle(t, 1);
    }
  }

  Future<void> openWith(WidgetTester t, String pin) async {
    unawaited(unlock.verifyPin(pb(pin)));
    await until(t, () => unlock.state == AccessState.open);
    expect(unlock.state, AccessState.open);
  }

  /// Settings over the cover, in the open vault. [keepsScreens]: a lock
  /// leaves them there, as the cover over a restore does.
  Future<void> show(WidgetTester t,
      {Future<void> Function(VaultSession)? before, String pin = realPin, bool decoy = false, bool keepsScreens = false}) async {
    t.view.physicalSize = const Size(1800, 36000); // so large that nothing scrolls, or is cut off
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    await t.runAsync(() async {
      final s = await vault.create(pin: pb(realPin), initialChunks: 24);
      if (decoy || pin == decoyPin) await s.createDecoy(pin: pb(decoyPin));
      await vault.lock();
      for (var i = 0; i < 100 && !unlock.stateKnown; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await openWith(t, pin);
    await t.runAsync(() async {
      await _connected(vault.session!);
      await before?.call(vault.session!);
    });
    await t.pumpWidget(MultiProvider(
      providers: [
        Provider<VaultService>.value(value: vault),
        ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
        Provider<AutoBackup>(
          create: (_) => AutoBackup(vaults: vault, sync: VaultSync(outbox: MemoryOutbox())),
          dispose: (_, a) => a.dispose(),
        ),
      ],
      child: keepsScreens
          ? const MaterialApp(home: SettingsScreen())
          : RootedApp(vault: vault, home: const CoverHome()),
    ));
    if (!keepsScreens) unawaited(pushVaultScreen(const SettingsScreen()));
    await settle(t);
  }

  Future<void> open(WidgetTester t, Finder? screen) async {
    if (screen == null) return;
    await t.tap(screen);
    await settle(t);
  }

  Future<void> answer(WidgetTester t, String pin) async {
    await answerPin(t, pin);
    await settle(t);
  }

  /// Locks, and waits until the vault's file is closed and, right after, the
  /// end of the process was asked for: until then no PIN opens anything.
  Future<void> lock(WidgetTester t) async {
    var closed = false;
    unlock.lockVault();
    unawaited(vault.lock().then((_) => closed = true));
    await until(t, () => closed);
    expect(closed, isTrue);
    await settle(t, 1);
  }

  Future<void> done(WidgetTester t) async {
    await lock(t);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 1));
  }

  Future<bool> locksOnLeaving(WidgetTester t) async => (await t.runAsync(() => AuthService().getAutoLockOnSwitch()))!;

  group('asks before it changes:', () {
    for (final x in settings) {
      testWidgets(x.name, (t) async {
        await show(t, before: x.before);
        await open(t, x.screen);
        final s = vault.session!;
        Future<Object?> stored() async => t.runAsync<Object?>(() async => await x.stored(s));
        final was = await stored(), wasShown = x.shown?.call(t);
        Future<void> unchanged(String when) async {
          expect(await stored(), was, reason: 'stored, $when');
          expect(x.shown?.call(t), wasShown, reason: 'on the screen, $when');
          if (x.next != null) expect(x.next, findsNothing, reason: when);
        }

        await x.change(t);
        await until(t, () => question.evaluate().isNotEmpty);
        expect(question, findsOneWidget);
        await unchanged('while it asks');
        await t.tap(find.widgetWithText(TextButton, 'Cancel'));
        await settle(t);
        expect(question, findsNothing);
        await unchanged('cancelled');
        expect(await t.runAsync(AuthService().getFailedAttempts), 0);

        await x.change(t);
        await until(t, () => question.evaluate().isNotEmpty);
        await answer(t, '11112222');
        await unchanged('after a wrong PIN');
        expect(await t.runAsync(AuthService().getFailedAttempts), 1, reason: 'counted, as at the lock screen');
        expect(find.text('Not recognised.'), findsOneWidget);

        await x.change(t);
        await until(t, () => question.evaluate().isNotEmpty);
        await answer(t, realPin);
        expect(question, findsNothing);
        if (x.next != null) {
          await until(t, () => x.next!.evaluate().isNotEmpty);
          expect(x.next, findsOneWidget);
        } else {
          for (var i = 0; i < 300 && await stored() == was; i++) {
            await settle(t, 1);
          }
          expect(await stored(), isNot(was));
          if (x.shown != null) expect(x.shown!(t), isNot(wasShown));
        }
        await done(t);
      });
    }
  });

  testWidgets('once a visit: not again on any of its screens, but again on the next visit', (t) async {
    await show(t);
    await t.tap(_leave);
    await t.pumpAndSettle();
    await answer(t, realPin);
    expect(await locksOnLeaving(t), isFalse);
    expect(unlock.autoLockOnSwitch, isFalse, reason: 'in force at once');
    await t.tap(_leave);
    await settle(t);
    expect(question, findsNothing);
    expect(await locksOnLeaving(t), isTrue);

    await open(t, _backup);
    await t.tap(find.byKey(const Key('previews-first')));
    await settle(t);
    expect(question, findsNothing);
    expect(VaultSync.previewsFirst(vault.session!), isFalse);
    await t.tap(find.byTooltip('Back'));
    await t.pumpAndSettle();
    await open(t, _cover);
    await t.tap(find.byKey(const Key('door-strip')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('door-setup-0')), findsOneWidget);
    rootNavigatorPop(t);
    await t.pumpAndSettle();
    rootNavigatorPop(t);
    await t.pumpAndSettle();

    // Left, and opened again.
    await t.tap(find.byTooltip('Back'));
    await t.pumpAndSettle();
    expect(find.text('cover'), findsOneWidget);
    unawaited(pushVaultScreen(const SettingsScreen()));
    await settle(t);
    await t.tap(_leave);
    await t.pumpAndSettle();
    expect(question, findsOneWidget);
    expect(await locksOnLeaving(t), isTrue);
    await done(t);
  });

  testWidgets('again after two minutes without a touch, and only without', (t) async {
    var clock = DateTime(2026, 1, 1, 12);
    SettingsVisit.now = () => clock;
    await show(t);
    await t.tap(_leave);
    await t.pumpAndSettle();
    await answer(t, realPin);
    // Touched every so often, four minutes long.
    for (var i = 0; i < 4; i++) {
      clock = clock.add(const Duration(seconds: 119));
      await t.tapAt(const Offset(5, 3900));
    }
    await t.tap(_leave);
    await settle(t);
    expect(question, findsNothing);
    expect(await locksOnLeaving(t), isTrue);

    clock = clock.add(SettingsVisit.quiet);
    await t.tap(_leave);
    await t.pumpAndSettle();
    expect(question, findsOneWidget, reason: 'the tap on the switch itself comes too late');
    await t.tap(find.widgetWithText(TextButton, 'Cancel'));
    await settle(t);
    expect(await locksOnLeaving(t), isTrue);

    // The clock was put back: not a way to keep it.
    await t.tap(_leave);
    await t.pumpAndSettle();
    await answer(t, realPin);
    clock = clock.subtract(const Duration(seconds: 1));
    await t.tap(_leave);
    await t.pumpAndSettle();
    expect(question, findsOneWidget);
    await done(t);
  });

  testWidgets('again once the vault was locked or covered, also with its screens still there', (t) async {
    await show(t, keepsScreens: true);
    await t.tap(_leave);
    await t.pumpAndSettle();
    await answer(t, realPin);
    expect(await locksOnLeaving(t), isFalse);
    await lock(t);
    await openWith(t, realPin);
    await settle(t);
    await t.tap(_leave);
    await t.pumpAndSettle();
    expect(question, findsOneWidget);
    expect(await locksOnLeaving(t), isFalse);

    // Locked while it asks: the PIN typed then isn't remembered.
    await lock(t);
    await openWith(t, realPin);
    await answer(t, realPin);
    final now = await locksOnLeaving(t);
    await t.tap(_leave);
    await t.pumpAndSettle();
    expect(question, findsOneWidget);
    expect(await locksOnLeaving(t), now);
    await done(t);
  });

  testWidgets('again once the app was left or the screen went off, with the vault still open', (t) async {
    await show(t);
    await t.tap(_leave);
    await t.pumpAndSettle();
    await answer(t, realPin);
    expect(await locksOnLeaving(t), isFalse);
    // The notification shade, or a dialog of Android's: not away.
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.tap(_leave);
    await settle(t);
    expect(question, findsNothing);
    final was = await locksOnLeaving(t);
    expect(was, isTrue);

    leaveApp(t);
    for (final s in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      t.binding.handleAppLifecycleStateChanged(s);
    }
    await settle(t);
    expect(vault.isUnlocked, isTrue);
    await t.tap(_leave);
    await t.pumpAndSettle();
    expect(question, findsOneWidget);
    expect(await locksOnLeaving(t), was);
    await done(t);
  });

  testWidgets('the fifth refused PIN, wherever it was typed, locks the vault and leaves only the cover', (t) async {
    await show(t, decoy: true);
    // Twice as the vault's own PIN for a setting.
    for (var i = 0; i < 2; i++) {
      await t.tap(_leave);
      await t.pumpAndSettle();
      await answer(t, '11112222');
    }
    // Once where it asks every time.
    await t.tap(find.text('Change PIN'));
    await t.pumpAndSettle();
    await answer(t, '11112222');
    expect(await t.runAsync(AuthService().getFailedAttempts), 3);

    // Once as a new PIN that is taken: the decoy's.
    await t.tap(find.text('Change PIN'));
    await t.pumpAndSettle();
    await answer(t, realPin);
    for (var i = 0; i < 2; i++) {
      await typePin(t, decoyPin);
      await t.tap(find.byKey(const Key('new-pin-ok')));
      await t.pump();
    }
    await until(t, () => find.textContaining("can't be used").evaluate().isNotEmpty);
    expect(await t.runAsync(AuthService().getFailedAttempts), 4);
    expect(vault.isUnlocked, isTrue);
    expect(find.text('cover'), findsNothing);

    // The fifth.
    await t.tap(find.text('Change PIN'));
    await t.pumpAndSettle();
    await answerPin(t, '11112222');
    await until(t, () => !vault.isUnlocked && find.text('cover').evaluate().isNotEmpty);
    await settle(t);
    expect(vault.isUnlocked, isFalse);
    expect(unlock.state, AccessState.lockout);
    expect(find.text('cover'), findsOneWidget);
    expect(find.byType(SettingsScreen), findsNothing);
    expect(question, findsNothing);
    expect(find.byType(SnackBar), findsNothing, reason: 'nothing on the cover says what happened');
    await done(t);
  });

  testWidgets('what asked before asks every time; a right PIN there counts for the visit', (t) async {
    await show(t);
    for (final again in [false, true]) {
      await t.tap(find.text('Change PIN'));
      await t.pumpAndSettle();
      expect(question, findsOneWidget, reason: again ? 'asked again' : 'asked');
      await answer(t, realPin);
      expect(find.byKey(const Key('new-pin-ok')), findsOneWidget);
      await t.tap(find.widgetWithText(TextButton, 'Cancel'));
      await t.pumpAndSettle();
    }
    await t.tap(_leave);
    await settle(t);
    expect(question, findsNothing);
    expect(await locksOnLeaving(t), isFalse);
    // And the other way round: a setting's PIN is not enough for these.
    await t.tap(find.byKey(Key(Tx.duressSet)));
    await t.pumpAndSettle();
    expect(question, findsOneWidget);
    await done(t);
  });

  testWidgets('in a decoy the same: its own PIN, and not the real one', (t) async {
    await show(t, pin: decoyPin);
    await t.tap(_leave);
    await t.pumpAndSettle();
    expect(question, findsOneWidget);
    await answer(t, realPin);
    expect(find.text('Not recognised.'), findsOneWidget);
    expect(await locksOnLeaving(t), isTrue);
    expect(await t.runAsync(AuthService().getFailedAttempts), 1);
    await t.tap(_leave);
    await t.pumpAndSettle();
    await answer(t, decoyPin);
    expect(await locksOnLeaving(t), isFalse);
    await done(t);
  });

  testWidgets("a decoy's PIN, the duress PIN and the stop code do nothing here: each is refused like any wrong PIN", (t) async {
    await show(t, before: giveOtherPins);
    final setOff = SetOff(vault);
    final seen = <String, Object>{};
    for (final MapEntry(key: whose, value: pin) in otherPins.entries) {
      await t.tap(_leave);
      await t.pumpAndSettle();
      felt.clear();
      await answer(t, pin);
      expect(find.text('Not recognised.'), findsOneWidget, reason: whose);
      seen[whose] = [textsOnScreen(), '$felt'];
      expect(await t.runAsync(AuthService().getFailedAttempts), seen.length, reason: '$whose counts');
      await t.pump(const Duration(seconds: 5)); // the message goes
      await t.pumpAndSettle();
    }
    for (final whose in seen.keys) {
      expect(seen[whose], seen.values.first, reason: whose);
    }
    expect((setOff.erased, setOff.queueAsked), (0, 0));
    expect(vault.isUnlocked, isTrue);
    expect(await locksOnLeaving(t), isTrue, reason: 'as it was');
    await done(t);
  });

  for (final exports in [false, true]) {
    testWidgets('moving the whole vault out asks for the PIN once, and every time, also with it typed for a setting before; '
        'exports ask ${exports ? 'too' : 'for none'}', (t) async {
      const copy = MethodChannel('app.media/copy');
      var places = 0;
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(copy, (c) async {
        if (c.method == 'create') places++;
        return null; // none was chosen
      });
      addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(copy, null));
      final go = find.byKey(const Key('move-out-go'));
      await show(t, before: (s) => ExportPin.setAsks(s, exports));
      await t.tap(_leave);
      await t.pumpAndSettle();
      await answer(t, realPin);
      await t.tap(_leave);
      await settle(t);
      expect(question, findsNothing, reason: 'the visit knows it');
      for (final pin in ['11112222', realPin, realPin]) {
        final before = places;
        await t.tap(find.text('Move to another phone or app'));
        await t.pumpAndSettle();
        expect(question, findsOneWidget);
        expect(go, findsNothing);
        await answer(t, pin);
        expect(question, findsNothing);
        if (pin != realPin) {
          expect(go, findsNothing);
          continue;
        }
        await t.tap(go);
        await settle(t);
        expect(question, findsNothing, reason: 'not once more');
        expect(places, before + 1);
      }
      await done(t);
    });
  }

  testWidgets('looking asks nothing', (t) async {
    await show(t);
    for (final screen in [_backup, _cover, find.byKey(const Key('settings-storage')), find.byKey(const Key('settings-phone'))]) {
      await open(t, screen);
      expect(question, findsNothing);
      rootNavigatorPop(t);
      await t.pumpAndSettle();
    }
    // The lists of a setting too: only choosing asks.
    await tapKeys([Tx.eraseCheckin])(t);
    expect(find.byKey(Key(Tx.eraseOptionX(24))), findsOneWidget);
    expect(question, findsNothing);
    await done(t);
  });
}

void rootNavigatorPop(WidgetTester t) => Navigator.pop(t.element(find.byType(Scaffold).last));
