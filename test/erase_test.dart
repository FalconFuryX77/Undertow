// Stage 4d: the duress PIN and "Erase everything on this phone" hand over
// to the eraser; the three states the app can find (never set up, set up,
// erased) and what each shows; using the phone again after an erase; the
// PIN length rule. The native eraser itself is tested in EraserTest.kt and
// on the emulator (integration_test/erase_device_test.dart).
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/cover/gallery_home_screen.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/models/vault_state.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/screens/settings_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/auto_backup.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/eraser.dart';
import 'package:gesture_unlock/vault/pin_policy.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';

import 'package:gesture_unlock/cover/cover_settings.dart';
import 'package:gesture_unlock/cover/cover_theme.dart';

import 'support/pins.dart';

/// Counts every use of the sealed settings store. On Android its first use
/// in a process makes the store's key file (shared_prefs/
/// FlutterSecureKeyStorage.xml), which an erased phone must not hold.
class CountingStorage implements FlutterSecureStorage {
  int calls = 0;
  @override
  dynamic noSuchMethod(Invocation i) {
    calls++;
    return Future<Null>.value(null);
  }
}

class CountingCoverStore implements CoverStore {
  int calls = 0;
  @override
  Future<String?> read(String key) async {
    calls++;
    return null;
  }

  @override
  Future<void> write(String key, String? value) async => calls++;
}

const realPin = '48291357', decoyPin = '11122233', duressPin = '99900011';

void main() {
  late Directory tmp;
  late FixedDeviceBinding binding;
  late VaultService vault;
  late AuthService auth;
  late int erases;
  late int processEnds;
  final defaultErase = PhoneEraser.erase;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('erase_test');
    binding = FixedDeviceBinding(Uint8List.fromList(List.filled(32, 9)));
    vault = VaultService(
      crypto: VaultCrypto(binding: binding, pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
    );
    auth = AuthService();
    erases = 0;
    processEnds = 0;
    // What the native eraser does to what Dart can see: the hardware keys
    // go, the container stays, overwritten with random bytes.
    PhoneEraser.erase = () async {
      erases++;
      binding.forget();
      final f = await vault.containerFile();
      final n = await f.length();
      await f.writeAsBytes(CryptoPrimitives.randomBytes(n), flush: true);
    };
  });

  tearDown(() async {
    PhoneEraser.erase = defaultErase;
    if (vault.isUnlocked) await vault.lock();
    await tmp.delete(recursive: true);
  });

  UnlockProvider provider() => UnlockProvider(
        vaultService: vault,
        authService: auth,
        shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
        afterLock: () async => processEnds++,
      );

  Future<void> setUpVault() async {
    final s = await vault.create(pin: pb(realPin), initialChunks: 24);
    await s.upsertItem(VaultItem(
      id: 'n',
      title: 'note',
      category: ItemKind.note,
      mimeType: 'text/plain',
      fileSizeBytes: 0,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
      content: 'x',
    ));
    await s.createDecoy(pin: pb(decoyPin));
    await s.setDuressPin(pb(duressPin));
    await vault.lock();
  }

  Future<void> settled(UnlockProvider u) async {
    for (var i = 0; i < 50 && !u.stateKnown; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  group('the three states', () {
    test('never set up, set up, erased; and back to never set up when the data is cleared', () async {
      expect(await vault.state(), InstallState.none);
      await setUpVault();
      expect(await vault.state(), InstallState.setUp);
      final size = await (await vault.containerFile()).length();
      await vault.eraseEverything();
      expect(await vault.state(), InstallState.cleared);
      expect(await (await vault.containerFile()).length(), size, reason: 'the container is kept at its size');
      // No PIN opens anything: the keys it was made with are gone.
      for (final p in [realPin, decoyPin, duressPin]) {
        expect(await VaultContainer(await vault.containerFile(), vault.crypto).unlockWithPin(pb(p)), isNull, reason: p);
      }
      // "Clear data" / reinstall: no container, no keys. A fresh app.
      await (await vault.containerFile()).delete();
      expect(await vault.state(), InstallState.none);
      final s = await vault.create(pin: pb('20262027'), initialChunks: 16);
      await vault.lock();
      expect(s.isOpen, isFalse);
      expect(await vault.state(), InstallState.setUp);
      expect(await vault.unlockWithPin(pb('20262027')), isNotNull, reason: 'a working fresh app');
    });

    test('a keystore that does not answer never makes a container look erased', () async {
      await setUpVault();
      final v = VaultService(
        crypto: VaultCrypto(binding: _Silent(), pinParams: KdfParams.testing),
        storageDir: () async => tmp,
      );
      expect(await v.state(), InstallState.setUp);
    });
  });

  group('the duress PIN', () {
    test('erases everything: nothing opens, no failed attempt is counted, the app ends as at a lock', () async {
      await setUpVault();
      final u = provider();
      await settled(u);
      expect(u.isErased, isFalse);
      expect(await u.verifyPin(pb(duressPin)), isFalse);
      expect(erases, 1);
      expect(vault.session, isNull);
      expect(u.isErased, isTrue);
      expect(u.isSetupComplete, isTrue, reason: 'the cover stays; setup is not offered');
      expect(u.state, AccessState.locked, reason: 'not "failed": no wrong-PIN feedback');
      expect(await auth.getFailedAttempts(), 0, reason: 'nothing written for the lock screen');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(processEnds, 1);
      expect(await vault.state(), InstallState.cleared);
      expect(await vault.unlockWithPin(pb(realPin)), isNull);
      u.dispose();
    });

    test('the real and decoy PINs still open their vaults; a wrong PIN erases nothing', () async {
      await setUpVault();
      final u = provider();
      await settled(u);
      expect(await u.verifyPin(pb('00000000')), isFalse);
      expect(erases, 0);
      expect(await auth.getFailedAttempts(), 1);
      expect(await vault.unlockWithPin(pb(decoyPin)), isNotNull);
      await vault.lock();
      expect(await vault.unlockWithPin(pb(realPin)), isNotNull);
      await vault.lock();
      expect(erases, 0);
      u.dispose();
    });

    test('a later start finds the phone erased: the cover only', () async {
      await setUpVault();
      final u = provider();
      await settled(u);
      await u.verifyPin(pb(duressPin));
      u.dispose();
      final again = provider();
      await settled(again);
      expect(again.isErased, isTrue);
      again.dispose();
    });
  });

  group('a duress PIN set by an earlier version', () {
    test('does the new thing at once, is explained once, and set again its slot holds no vault key', () async {
      final file = await vault.containerFile();
      final earlier = VaultCrypto(binding: binding, pinParams: KdfParams.testing, growChunks: 8, legacyWrites: true);
      final old = await VaultContainer.create(file, earlier, pin: pb(realPin), initialChunks: 24);
      await old.createDecoy(pin: pb(decoyPin));
      await old.setDuressPin(pb(duressPin));
      await old.close();
      final c = VaultContainer(file, vault.crypto);
      expect(await c.debugDuressIsVaultKey(pb(realPin), pb(duressPin)), isTrue, reason: 'as earlier versions wrote it');
      // Typed at the lock screen: the erase, not the decoy.
      final u = provider();
      await settled(u);
      expect(await u.verifyPin(pb(duressPin)), isFalse);
      expect(erases, 1);
      u.dispose();
    });

    test('the vault says once what it does now; setting it again ends that', () async {
      final file = await vault.containerFile();
      final earlier = VaultCrypto(binding: binding, pinParams: KdfParams.testing, growChunks: 8, legacyWrites: true);
      final old = await VaultContainer.create(file, earlier, pin: pb(realPin), initialChunks: 24);
      await old.setDuressPin(pb(duressPin));
      await old.close();
      var s = (await vault.unlockWithPin(pb(realPin)))!;
      expect(s.duressNoticeDue, isTrue);
      await s.duressNoticeSeen();
      expect(s.duressNoticeDue, isFalse);
      await vault.lock();
      s = (await vault.unlockWithPin(pb(realPin)))!;
      expect(s.duressNoticeDue, isFalse, reason: 'once');
      await s.setDuressPin(pb('77665544'));
      await vault.lock();
      expect(await VaultContainer(file, vault.crypto).debugDuressIsVaultKey(pb(realPin), pb('77665544')), isFalse);
    });
  });

  group('erase everything from inside the vault', () {
    test('closes the vault and erases', () async {
      await setUpVault();
      final u = provider();
      await settled(u);
      expect(await u.verifyPin(pb(realPin)), isTrue);
      await u.eraseEverything();
      expect(erases, 1);
      expect(vault.session, isNull);
      expect(u.isErased, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(processEnds, 1);
      u.dispose();
    });
  });

  group('PIN length (Stage 4d)', () {
    test('new PINs: 8 to 10 characters, for the vault, its decoy and the duress PIN', () async {
      final s = await vault.create(pin: pb('1234567890'), initialChunks: 24);
      await expectLater(s.changePin(pb('12345678901')), throwsA(isA<PinTooLongException>()));
      await expectLater(s.createDecoy(pin: pb('abcdefghijk')), throwsA(isA<PinTooLongException>()));
      await expectLater(s.setDuressPin(pb('zyxwvutsrqp')), throwsA(isA<PinTooLongException>()));
      await expectLater(s.changePin(pb('1234567')), throwsA(isA<PinTooShortException>()));
      await s.changePin(pb('abcdefghij'));
      await vault.lock();
      await expectLater(vault.create(pin: pb('12345678901')), throwsA(isA<PinTooLongException>()));
      expect(PinPolicy.maxNewLength, 10);
    });

    test('a longer PIN or passphrase set earlier keeps working, and is never asked to change', () async {
      final earlier = VaultCrypto(binding: binding, pinParams: KdfParams.testing, growChunks: 8, maxPinLength: 64);
      final file = await vault.containerFile();
      final s = await VaultContainer.create(file, earlier, pin: pb('a long passphrase'), initialChunks: 16);
      await s.close();
      final again = await vault.unlockWithPin(pb('a long passphrase'));
      expect(again, isNotNull);
      final u = provider();
      await settled(u);
      expect(u.shortPinSuggested, isFalse);
      u.dispose();
    });
  });

  group('an erased phone holds nothing in the sealed settings store', () {
    test('starting the app (the lock state) reads nothing from it', () async {
      await setUpVault();
      await vault.eraseEverything();
      final store = CountingStorage();
      final u = UnlockProvider(
        vaultService: vault,
        authService: AuthService(storage: store),
        shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
        afterLock: () async {},
      );
      await settled(u);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(u.isErased, isTrue);
      expect(store.calls, 0, reason: 'no lock settings or counters read');
      u.dispose();
    });

    test('set up: the same start does read it (so the test above means something)', () async {
      await setUpVault();
      final store = CountingStorage();
      final u = UnlockProvider(
        vaultService: vault,
        authService: AuthService(storage: store),
        shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
        afterLock: () async {},
      );
      await settled(u);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(store.calls, greaterThan(0));
      u.dispose();
    });

    test('the cover settings: not read, and a theme chosen is not written, when erased', () async {
      final store = CountingCoverStore();
      final c = CoverSettings(store);
      await c.load(askSkin: false, persist: false);
      await c.setTheme(GalleryTheme.moss);
      expect(c.theme, GalleryTheme.moss, reason: 'still applies while the app runs');
      expect(store.calls, 0);
      final kept = CoverSettings(store);
      await kept.load(askSkin: false);
      expect(store.calls, greaterThan(0), reason: 'a set-up phone reads them');
    });
  });

  group('screens', () {
    Widget app(UnlockProvider u, Widget home) => MultiProvider(
          providers: [
            Provider<VaultService>.value(value: vault),
            ChangeNotifierProvider<UnlockProvider>.value(value: u),
            ChangeNotifierProvider<VaultProvider>(create: (_) => VaultProvider(vaultService: vault)),
            Provider<AutoBackup>(create: (_) => AutoBackup(vaults: vault), dispose: (_, a) => a.dispose()),
          ],
          child: MaterialApp(home: home),
        );

    void tall(WidgetTester t) {
      t.view.physicalSize = const Size(1080, 9000);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
    }

    testWidgets('erased: the hidden entrance does nothing; set up: it opens the PIN screen', (t) async {
      tall(t);
      late UnlockProvider u;
      await t.runAsync(() async {
        await setUpVault();
        await vault.eraseEverything();
        u = provider();
        await settled(u);
      });
      await t.pumpWidget(app(u, const GalleryHomeScreen()));
      await t.pump();
      for (var i = 0; i < 3; i++) {
        await t.tap(find.byKey(const Key('cover-title')));
        await t.pump(const Duration(milliseconds: 100));
      }
      await t.pump(const Duration(seconds: 1));
      await t.pump(const Duration(seconds: 1));
      expect(find.byKey(const Key('setup-submit')), findsNothing, reason: 'no setup');
      expect(find.text('Unlock'), findsNothing, reason: 'no PIN screen');
      expect(find.byKey(const Key('cover-title')), findsOneWidget);
      u.dispose();
    });

    testWidgets('set up: the same taps open the PIN screen (so the test above means something)', (t) async {
      tall(t);
      late UnlockProvider u;
      await t.runAsync(() async {
        await setUpVault();
        u = provider();
        await settled(u);
      });
      await t.pumpWidget(app(u, const GalleryHomeScreen()));
      await t.pump();
      for (var i = 0; i < 3; i++) {
        await t.tap(find.byKey(const Key('cover-title')));
        await t.pump(const Duration(milliseconds: 100));
      }
      await t.pump(const Duration(seconds: 1));
      await t.pump(const Duration(seconds: 1));
      expect(find.byKey(const Key('cover-title')), findsNothing, reason: 'the PIN screen is on top');
      u.dispose();
    });

    testWidgets('settings: erase everything needs the explanation, then this vault\'s PIN; another PIN erases nothing',
        (t) async {
      tall(t);
      late UnlockProvider u;
      await t.runAsync(() async {
        await setUpVault();
        u = provider();
        await settled(u);
        await u.verifyPin(pb(realPin));
      });
      await t.pumpWidget(app(u, const SettingsScreen()));
      await t.pump();
      await t.tap(find.byKey(const Key('erase-everything')));
      await t.pumpAndSettle();
      expect(find.textContaining('Every vault on this phone, decoy vaults included'), findsOneWidget);
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      expect(erases, 0, reason: 'cancelled');

      Future<void> attempt(String pin) async {
        await t.tap(find.byKey(const Key('erase-everything')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('erase-continue')));
        await t.pumpAndSettle();
        await typePin(t, pin);
        await t.tap(find.byKey(const Key('confirm-pin-ok')));
        for (var i = 0; i < 60; i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
          await t.pump(const Duration(milliseconds: 20));
        }
      }

      await attempt(decoyPin);
      expect(erases, 0, reason: 'the decoy PIN is not this vault\'s PIN');
      await attempt(duressPin);
      expect(erases, 0, reason: 'the duress PIN typed here erases nothing either');
      await attempt(realPin);
      expect(erases, 1);
      expect(u.isErased, isTrue);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(minutes: 1));
      u.dispose();
    });

    testWidgets('settings: remote erase, in plain words, with its switch and how often it asks', (t) async {
      tall(t);
      late UnlockProvider u;
      late VaultSession s;
      await t.runAsync(() async {
        s = await vault.create(pin: pb(realPin), initialChunks: 24);
        await s.putExtra('sync.config', {'server': 'https://backup.invalid', 'identity': {'account': 'a'}, 'rpk': '00' * 32});
        await vault.lock();
        u = provider();
        await settled(u);
        await u.verifyPin(pb(realPin));
        s = vault.session!;
      });
      await t.pumpWidget(app(u, const SettingsScreen()));
      await t.pump();
      expect(find.text(SettingsScreenTexts.on), findsOneWidget);
      expect(find.textContaining('It does so even if it never sends anything else while locked'), findsOneWidget);
      expect(find.text('1 hour'), findsOneWidget);
      final sw = find.descendant(of: find.byKey(const Key('erase-off')), matching: find.byType(Switch));
      expect(t.widget<Switch>(sw).value, isFalse, reason: 'off by default');
      expect(t.widget<Switch>(sw).onChanged, isNotNull);
      expect(find.byKey(const Key('erase-checkin')), findsOneWidget);
      // Switched on (as the switch saves it): no interval to choose, and it says so.
      await t.runAsync(() => VaultSync().setEraseSettings(s, const EraseSettings(notErasable: true)));
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(app(u, const SettingsScreen()));
      await t.pump();
      expect(find.text(SettingsScreenTexts.off), findsOneWidget);
      expect(t.widget<Switch>(sw).value, isTrue);
      expect(find.byKey(const Key('erase-checkin')), findsNothing);
      await t.runAsync(() => vault.lock());
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(minutes: 1));
      u.dispose();
    });

    testWidgets('settings: confirming an erase can be kept to 1, 3 or 6 hours', (t) async {
      tall(t);
      late UnlockProvider u;
      late VaultSession s;
      await t.runAsync(() async {
        s = await vault.create(pin: pb(realPin), initialChunks: 24);
        await s.putExtra('sync.config', {'server': 'https://backup.invalid', 'identity': {'account': 'a'}, 'rpk': '00' * 32});
        await vault.lock();
        u = provider();
        await settled(u);
        await u.verifyPin(pb(realPin));
        s = vault.session!;
      });
      await t.pumpWidget(app(u, const SettingsScreen()));
      await t.pump();
      for (final (h, label) in const [(1, '1 hour'), (3, '3 hours'), (6, '6 hours')]) {
        await t.tap(find.byKey(const Key('erase-retry')));
        await t.pumpAndSettle();
        expect(find.descendant(of: find.byType(SimpleDialog), matching: find.text(label)), findsOneWidget);
        await t.tapAt(const Offset(4, 4)); // closed without choosing
        await t.pumpAndSettle();
        // Chosen (as the dialog saves it): kept, and shown in its row.
        await t.runAsync(() => VaultSync().setEraseSettings(s, EraseSettings(retryHours: h)));
        expect(VaultSync.eraseSettings(s).retryHours, h);
        await t.pumpWidget(const SizedBox());
        await t.pumpWidget(app(u, const SettingsScreen()));
        await t.pump();
        expect(find.descendant(of: find.byKey(const Key('erase-retry')), matching: find.text(label)), findsOneWidget);
      }
      await t.runAsync(() => vault.lock());
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(minutes: 1));
      u.dispose();
    });

    testWidgets('settings: the duress PIN is offered without a decoy, and says what it does', (t) async {
      tall(t);
      late UnlockProvider u;
      await t.runAsync(() async {
        await vault.create(pin: pb(realPin), initialChunks: 24);
        await vault.lock();
        u = provider();
        await settled(u);
        await u.verifyPin(pb(realPin));
      });
      await t.pumpWidget(app(u, const SettingsScreen()));
      await t.pump();
      expect(find.byKey(const Key('duress-set')), findsOneWidget, reason: 'no decoy needed');
      expect(find.text('Duress PIN: erases everything on this phone; nothing opens'), findsOneWidget);
      expect(find.text('Decoy PIN: opens a second vault'), findsOneWidget);
      expect(SettingsScreen.debugDuressExplanation, contains('Duress PIN: erases everything on this phone; nothing opens.'));
      expect(SettingsScreen.debugDuressExplanation, contains('A decoy PIN is different: it opens a second vault.'));
      await t.runAsync(() => vault.lock());
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(minutes: 1));
      u.dispose();
    });
  });
}

/// A keystore that does not answer.
class _Silent implements DeviceBinding {
  @override
  Future<Uint8List> bind(Uint8List input) => throw KeystoreUnavailableException();
  @override
  Future<Uint8List> chain(Uint8List input, int rounds) => throw KeystoreUnavailableException();
  @override
  Future<Duration> measureRound() => throw KeystoreUnavailableException();
  @override
  Future<bool> keysPresent() => throw KeystoreUnavailableException();
}
