// Stage 3b screens: the short-PIN suggestion, "This phone", "What I
// exported", and the export list kept inside the vault.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/screens/export_log_screen.dart';
import 'package:gesture_unlock/screens/phone_screen.dart';
import 'package:gesture_unlock/screens/vault_home_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/export_store.dart';
import 'package:gesture_unlock/services/security_channel_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';

import 'support/pins.dart';

/// db1 refuses (a keystore that fails, or can't make the key).
class _ChainFails extends FixedDeviceBinding {
  @override
  Future<Uint8List> chain(Uint8List input, int n) async => throw KeystoreUnavailableException('db1 refused');
}

void main() {
  late Directory tmp;
  late VaultService vault;
  late UnlockProvider unlock;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('stage3b');
    vault = VaultService(
      // Vaults set up by earlier versions could have 6-digit PINs.
      crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8, minPinLength: 6),
      storageDir: () async => tmp,
    );
    unlock = UnlockProvider(
      vaultService: vault,
      authService: AuthService(),
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
      afterLock: () async {},
    );
  });

  tearDown(() async {
    unlock.dispose();
    await vault.lock();
    await tmp.delete(recursive: true);
  });

  void phone(WidgetTester t) {
    t.view.physicalSize = const Size(1080, 2340);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
  }

  Widget app(Widget home) => MultiProvider(
        providers: [
          Provider<VaultService>.value(value: vault),
          ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
          ChangeNotifierProvider<VaultProvider>(create: (_) => VaultProvider(vaultService: vault)),
        ],
        child: MaterialApp(home: home),
      );

  test('a PIN shorter than the minimum still opens, and the vault suggests a longer one until the lock', () async {
    await vault.create(pin: pb('123456'), initialChunks: 16);
    await vault.lock();
    expect(await unlock.verifyPin(pb('123456')), isTrue);
    expect(unlock.shortPinSuggested, isTrue);
    unlock.lockVault();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(unlock.shortPinSuggested, isFalse, reason: 'in memory only, gone with the lock');
    await unlock.verifyPin(pb('123456'));
    unlock.dismissShortPinSuggestion();
    expect(unlock.shortPinSuggested, isFalse);
    unlock.lockVault();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    await (await vault.unlockWithPin(pb('123456')))!.changePin(pb('12345678'));
    await vault.lock();
    expect(await unlock.verifyPin(pb('12345678')), isTrue);
    expect(unlock.shortPinSuggested, isFalse);
  });

  test('a keystore failure is not a wrong PIN: no lockout count, a plain message; a later unlock works', () async {
    await vault.create(pin: pb('12345678'), initialChunks: 16);
    await vault.lock();
    final broken = VaultService(
      crypto: VaultCrypto(binding: _ChainFails(), pinParams: KdfParams.testing, growChunks: 8, minPinLength: 6),
      storageDir: () async => tmp,
    );
    final auth = AuthService();
    final u = UnlockProvider(
      vaultService: broken,
      authService: auth,
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
      afterLock: () async {},
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    for (var i = 0; i < UnlockProvider.maxFailedAttempts + 1; i++) {
      expect(await u.verifyPin(pb('12345678')), isFalse);
      expect(u.keystoreTrouble, isTrue);
    }
    expect(await auth.getFailedAttempts(), 0, reason: 'never counted');
    expect(await auth.getLockoutEndTime(), isNull, reason: 'no lockout');
    u.dispose();
    expect(await unlock.verifyPin(pb('12345678')), isTrue, reason: 'with the keystore back, it opens');
    expect(unlock.keystoreTrouble, isFalse);
  });

  testWidgets('the suggestion is one line in the vault, and it can be dismissed', (t) async {
    phone(t);
    await t.runAsync(() async {
      await vault.create(pin: pb('123456'), initialChunks: 16);
      await vault.lock();
      await unlock.verifyPin(pb('123456'));
    });
    await t.pumpWidget(app(const VaultHomeScreen()));
    await t.pump();
    expect(find.byKey(const Key('short-pin-hint')), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing, reason: 'a line, not a dialog');
    await t.tap(find.descendant(of: find.byKey(const Key('short-pin-hint')), matching: find.byKey(const Key('suggestion-dismiss'))));
    await t.pump();
    expect(find.byKey(const Key('short-pin-hint')), findsNothing);
    await t.runAsync(() async {
      unlock.lockVault(); // stops the inactivity timer
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
  });

  testWidgets('This phone: each fact with its reason, read-only', (t) async {
    phone(t);
    const facts = PhoneFacts(
      screenLock: false,
      keyLevel: 'software',
      unlockedOnly: true,
      accessibility: ['Screen Helper'],
      keyboard: 'Fancy Keys',
      keyboardIsSystem: false,
      release: '16',
      sdk: 36,
      patch: '2026-11-05',
    );
    await t.pumpWidget(app(PhoneScreen(load: () async => facts)));
    await t.pump();
    expect(find.text('Screen lock: none'), findsOneWidget);
    expect(find.textContaining('anyone holding it can use it'), findsOneWidget);
    expect(find.text('Vault key: Software only'), findsOneWidget);
    expect(find.textContaining('With no screen lock, nothing stops the key being used'), findsOneWidget,
        reason: 'with no screen lock the phone is never locked');
    expect(find.textContaining('only while the phone is unlocked'), findsNothing);
    expect(find.text('Accessibility services: Screen Helper'), findsOneWidget);
    expect(find.text('Keyboard: Fancy Keys (installed separately)'), findsOneWidget);
    await t.scrollUntilVisible(find.text('Android 16 · security patch 2026-11-05'), 200);
    expect(find.text('Android 16 · security patch 2026-11-05'), findsOneWidget);
    expect(find.byType(Switch), findsNothing, reason: 'nothing to change here');
    await t.pumpAndSettle();
    await t.pump(const Duration(seconds: 1)); // the window-protection timer of an earlier lock
  });

  testWidgets('This phone: the vault key line for a locked phone, on Android 15+ and on 14 and older', (t) async {
    phone(t);
    PhoneFacts facts(int sdk) => PhoneFacts(
          screenLock: true,
          keyLevel: 'tee',
          unlockedOnly: sdk >= 35,
          accessibility: const [],
          keyboard: 'Keys',
          keyboardIsSystem: true,
          release: '$sdk',
          sdk: sdk,
          patch: '2026-11-05',
        );
    await t.pumpWidget(app(PhoneScreen(key: const Key('a'), load: () async => facts(35))));
    await t.pump();
    expect(find.text('Screen lock: set'), findsOneWidget);
    expect(find.textContaining('works only while the phone is unlocked'), findsOneWidget);
    expect(find.textContaining('With no screen lock'), findsNothing);
    await t.pumpWidget(app(PhoneScreen(key: const Key('b'), load: () async => facts(34))));
    await t.pump();
    expect(find.textContaining('keeps working while the phone is locked; Android 15 and later'), findsOneWidget);
    expect(find.textContaining('works only while the phone is unlocked'), findsNothing);
    await t.pumpAndSettle();
    await t.pump(const Duration(seconds: 1));
  });

  testWidgets('What I exported: delete one, honest about a copy out of reach, delete all, old folder', (t) async {
    phone(t);
    final old = Directory('${tmp.path}/downloads')..createSync();
    File('${old.path}/old-photo.jpg').writeAsBytesSync([1, 2, 3]);
    final deleted = <String>[];
    late VaultSession s;
    await t.runAsync(() async {
      s = await vault.create(pin: pb('12345678'), initialChunks: 16);
      for (final (id, u) in [('a', 'content://x/a'), ('b', 'content://x/b'), ('c', 'content://x/c'), ('d', 'content://x/d')]) {
        await ExportLog.add(s, ExportRecord(id: id, location: u, title: '$id.pdf', at: DateTime(2026, 12, 5), size: 10));
      }
    });
    Future<DeleteOutcome> del(String u) async {
      deleted.add(u);
      return switch (u) {
        'content://x/b' => DeleteOutcome.gone,
        'content://x/d' => DeleteOutcome.failed,
        _ => DeleteOutcome.deleted,
      };
    }

    await t.pumpWidget(app(ExportLogScreen(
      exists: (u) async => u != 'content://x/b',
      delete: del,
      legacy: () => LegacyExports.list(dir: () async => old),
    )));
    for (var i = 0; i < 5; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump();
    }
    expect(find.textContaining('can no longer be reached from here'), findsOneWidget, reason: 'b was moved or deleted');
    expect(find.text('old-photo.jpg'), findsOneWidget);

    await t.runAsync(() async {
      await t.tap(find.byKey(const Key('export-delete-a')));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await t.pump();
    expect(find.text('"a.pdf" deleted.'), findsOneWidget);
    expect(ExportLog.records(s).map((r) => r.id), ['b', 'c', 'd']);

    await t.runAsync(() async {
      await t.tap(find.byKey(const Key('export-delete-b')));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await t.pump();
    expect(find.textContaining('"b.pdf" can no longer be reached from here'), findsOneWidget,
        reason: 'honest: it was not deleted by the app');
    expect(ExportLog.records(s).map((r) => r.id), ['c', 'd']);

    await t.runAsync(() async {
      await t.tap(find.byKey(const Key('exports-delete-all')));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await t.pump();
    expect(find.textContaining('1 deleted.'), findsOneWidget);
    expect(find.textContaining('could no longer be reached'), findsNothing);
    expect(find.textContaining('1 could not be deleted and are still listed'), findsOneWidget);
    expect(ExportLog.records(s).map((r) => r.id), ['d'], reason: 'a failed delete stays listed');

    await t.scrollUntilVisible(find.byKey(const Key('old-exports-delete-all')), 200);
    await t.ensureVisible(find.byKey(const Key('old-exports-delete-all')));
    await t.pumpAndSettle();
    await t.runAsync(() async {
      await t.tap(find.byKey(const Key('old-exports-delete-all')));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await t.pump();
    expect(old.listSync(), isEmpty);
    await t.runAsync(() => vault.lock());
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
  });

  test('the export list is kept inside the vault, encrypted', () async {
    final s = await vault.create(pin: pb('12345678'), initialChunks: 16);
    await ExportLog.add(s, ExportRecord(id: 'z', location: 'content://EXPORTMARKER/doc', title: 'TITLEMARKER.pdf', at: DateTime(2026), size: 1));
    await vault.lock();
    final raw = String.fromCharCodes(await (await vault.containerFile()).readAsBytes());
    expect(raw.contains('EXPORTMARKER'), isFalse);
    expect(raw.contains('TITLEMARKER'), isFalse);
    final again = (await vault.unlockWithPin(pb('12345678')))!;
    expect(ExportLog.records(again).single.title, 'TITLEMARKER.pdf');
    CryptoPrimitives.wipe(null);
  });
}
