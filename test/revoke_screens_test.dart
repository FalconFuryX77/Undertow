// Stage 4d screens: the choice about the other phones (keep, revoke now,
// revoke after it has sent what it holds), as asked after a restore and on
// the Backup screen's phone rows (there against the real sync server,
// python + uvicorn, started here; that test is skipped without it).
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/screens/backup_screen.dart';
import 'package:gesture_unlock/screens/other_phones.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/auto_backup.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';
import 'package:sync_core/sync_core.dart';

import 'support/pins.dart';
import 'support/real_server.dart';

BackupDevice dev(String id, {bool canRestrict = true, DateTime? lastSent, bool restricted = false, DateTime? revokeBy}) =>
    BackupDevice(id, DateTime(2026, 3, 2), null, false,
        canRestrict: canRestrict, lastSent: lastSent, restricted: restricted, revokeBy: revokeBy);

void main() {
  PhoneDecision? result;
  var closed = false;

  Widget host(List<BackupDevice> others) => MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                key: const Key('open'),
                onPressed: () async {
                  result = await askOtherPhones(context, others, afterRestore: true);
                  closed = true;
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );

  void tall(WidgetTester t) {
    t.view.physicalSize = const Size(1080, 9000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
  }

  Future<void> open(WidgetTester t, List<BackupDevice> others) async {
    tall(t);
    result = null;
    closed = false;
    await t.pumpWidget(host(others));
    await t.tap(find.byKey(const Key('open')));
    await t.pumpAndSettle();
  }

  bool applyEnabled(WidgetTester t) => t.widget<TextButton>(find.byKey(const Key('phones-apply'))).onPressed != null;

  testWidgets('one row per phone, nothing chosen beforehand; Apply only once each has a choice', (t) async {
    await open(t, [dev('a', lastSent: DateTime(2026, 12, 1)), dev('b')]);
    expect(find.text('Another phone'), findsNWidgets(2));
    expect(find.text('Added 2026-03-02 · last sent something on 2026-12-01'), findsOneWidget);
    expect(find.text('Added 2026-03-02'), findsOneWidget);
    expect(find.byIcon(Icons.radio_button_checked), findsNothing, reason: 'nothing pre-selected');
    expect(find.text('Keep it'), findsNWidgets(2));
    expect(find.text('Revoke it now'), findsNWidgets(2));
    expect(find.text('Revoke it after it has sent what it holds'), findsNWidgets(2));
    expect(applyEnabled(t), isFalse);
    await t.tap(find.byKey(const Key('phone-a-revokeAfterSending')));
    await t.pump();
    expect(applyEnabled(t), isFalse, reason: 'the other phone has no choice yet');
    await t.tap(find.byKey(const Key('phone-b-keep')));
    await t.pump();
    expect(applyEnabled(t), isTrue);
    await t.tap(find.byKey(const Key('phone-b-revokeNow')));
    await t.pump();
    await t.tap(find.byKey(const Key('phones-apply')));
    await t.pumpAndSettle();
    expect(result!.choices, {'a': PhoneChoice.revokeAfterSending, 'b': PhoneChoice.revokeNow});
    expect(result!.erase, isEmpty, reason: 'nothing erased unless asked');
  });

  testWidgets('decide later says the other phone stays fully active, and changes nothing', (t) async {
    await open(t, [dev('a')]);
    expect(find.textContaining('stay fully active'), findsOneWidget);
    expect(find.textContaining('read and change everything in this backup'), findsOneWidget);
    await t.tap(find.byKey(const Key('phone-a-revokeNow')));
    await t.pump();
    await t.tap(find.byKey(const Key('phones-later')));
    await t.pumpAndSettle();
    expect(closed, isTrue);
    expect(result, isNull);
  });

  testWidgets('released items: what revoking does to them on that phone, and what to do first', (t) async {
    await open(t, [dev('a')]);
    expect(find.textContaining('it can no longer fetch their full size'), findsOneWidget);
    expect(find.textContaining('"Fetch everything back"'), findsOneWidget);
  });

  testWidgets('an older server: only keep or revoke now, and why', (t) async {
    await open(t, [dev('a', canRestrict: false)]);
    expect(find.textContaining('can only revoke a phone at once'), findsOneWidget);
    await t.tap(find.byKey(const Key('phone-a-revokeAfterSending')));
    await t.pump();
    expect(find.byIcon(Icons.radio_button_checked), findsNothing, reason: 'that choice is not there');
    expect(applyEnabled(t), isFalse);
    await t.tap(find.byKey(const Key('phone-a-revokeNow')));
    await t.pump();
    await t.tap(find.byKey(const Key('phones-apply')));
    await t.pumpAndSettle();
    expect(result!.choices, {'a': PhoneChoice.revokeNow});
  });

  testWidgets('also erase: offered only for a phone that can be, with the honest limits and the last day', (t) async {
    final erasable = BackupDevice('a', DateTime(2026, 3, 2), null, false,
        canRestrict: true, receiptKey: Uint8List(32), serverErases: true);
    final notErasable = BackupDevice('b', DateTime(2026, 3, 2), null, false, canRestrict: true, serverErases: true);
    await open(t, [erasable, notErasable]);
    expect(find.byKey(const Key('phone-a-erase')), findsNothing, reason: 'not before a revoke is chosen');
    await t.tap(find.byKey(const Key('phone-a-keep')));
    await t.pump();
    expect(find.byKey(const Key('phone-a-erase')), findsNothing, reason: 'nothing to erase when kept');
    await t.tap(find.byKey(const Key('phone-a-revokeNow')));
    await t.tap(find.byKey(const Key('phone-b-revokeAfterSending')));
    await t.pump();
    expect(find.byKey(const Key('phone-a-erase')), findsOneWidget);
    expect(find.byKey(const Key('phone-b-erase')), findsNothing);
    expect(find.byKey(const Key('phone-b-not-erasable')), findsOneWidget);
    expect(find.byKey(const Key('phones-erase-limits')), findsNothing, reason: 'not before erase is ticked');
    await t.tap(find.byKey(const Key('phone-a-erase')));
    await t.pump();
    expect(find.byKey(const Key('phones-erase-limits')), findsOneWidget);
    expect(find.textContaining('does not get the order'), findsOneWidget);
    expect(find.textContaining('it cannot prove that no copy exists'), findsOneWidget);
    expect(find.text('The order can act until ${dayText(orderLastDay())}; after that day the phone ignores it.'), findsOneWidget);
    await t.tap(find.byKey(const Key('phones-apply')));
    await t.pumpAndSettle();
    expect(result!.choices, {'a': PhoneChoice.revokeNow, 'b': PhoneChoice.revokeAfterSending});
    expect(result!.erase, {'a'});
  });

  test('the row says where an erase stands', () {
    BackupDevice withOrder(ServerOrder o, OrderStatus st) =>
        BackupDevice('a', DateTime(2026, 3, 2), DateTime(2026, 12, 6), false,
            order: o, eraseStatus: st, serverErases: true, receiptKey: Uint8List(32));
    final o = ServerOrder('x', 'now',
        ordered: DateTime(2026, 12, 6), validUntil: DateTime(2027, 12, 6), delivered: DateTime(2026, 12, 7), receiptDay: DateTime(2026, 12, 8));
    expect(eraseDetail(withOrder(o, OrderStatus.ordered)), 'erase ordered 2026-12-06, not received yet (the order can act until 2027-12-06)');
    expect(eraseDetail(withOrder(o, OrderStatus.delivered)), 'erase received 2026-12-07, no confirmation yet');
    expect(eraseDetail(withOrder(o, OrderStatus.confirmed)), 'erase confirmed on 2026-12-08');
    expect(eraseDetail(withOrder(o, OrderStatus.badReceipt)), contains('does not check out'));
    expect(eraseDetail(BackupDevice('b', DateTime(2026), null, false, serverErases: true)), 'cannot be erased remotely');
    expect(eraseDetail(BackupDevice('b', DateTime(2026), null, false, serverErases: false)), isNull,
        reason: 'an older server: nothing can be, nothing to single out');
    expect(
        eraseDetail(BackupDevice('c', DateTime(2026), DateTime(2026, 12, 6), false,
            order: o, eraseStatus: OrderStatus.ordered, serverErases: true)),
        'erase ordered 2026-12-06, but that phone cannot be erased remotely: it does not carry the order out',
        reason: 'its key withdrawn since');
  });

  test('Start over says when an erase order would go unconfirmed', () {
    BackupDevice d(OrderStatus st) => BackupDevice('a', DateTime(2026), null, false, eraseStatus: st, serverErases: true);
    expect(startOverOrderNote([d(OrderStatus.none), d(OrderStatus.confirmed)]), isNull);
    expect(startOverOrderNote([d(OrderStatus.ordered)]), contains('you will not see a confirmation for it'));
    expect(startOverOrderNote([d(OrderStatus.delivered)]), contains('you will not see its confirmation'));
  });

  test('the row says when a phone being revoked goes at the latest', () {
    expect(phoneDetail(dev('a', restricted: true, revokeBy: DateTime(2026, 12, 20), lastSent: DateTime(2026, 12, 6))),
        'Added 2026-03-02 · last sent something on 2026-12-06 · finishing what it holds, revoked by 2026-12-20 at the latest');
  });

  group('Backup screen, against the real server', () {
    RealServer? server;
    setUpAll(() async {
      // The test binding answers every request 400 unless told otherwise.
      HttpOverrides.global = null;
      server = await RealServer.start();
    });
    tearDownAll(() async => server?.stop());

    testWidgets('the phone rows: revoke after it has sent what it holds, then revoke now', (t) async {
      if (server == null) return markTestSkipped('python sync server not available');
      // The test binding answers every request 400 unless told otherwise.
      HttpOverrides.global = null;
      tall(t);
      FlutterSecureStorage.setMockInitialValues({});
      late Directory tmp;
      late VaultService vault;
      late UnlockProvider unlock;
      late AutoBackup auto;
      late Uint8List rs;
      late String oldDevice;
      await t.runAsync(() async {
        tmp = await Directory.systemTemp.createTemp('revoke_screens');
        vault = VaultService(
          crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8, minPinLength: 6),
          storageDir: () async => tmp,
        );
        unlock = UnlockProvider(
          vaultService: vault,
          authService: AuthService(),
          shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
          afterLock: () async {},
        );
        auto = AutoBackup(vaults: vault, sync: VaultSync(outbox: MemoryOutbox()));
        await vault.create(pin: pb('12345678'), initialChunks: 16);
        await vault.lock();
        await unlock.verifyPin(pb('12345678'));
        rs = VaultSync.newRecoverySecret();
        await VaultSync(outbox: MemoryOutbox()).connect(vault.session!, server: server!.url.toString(), recoverySecret: rs);
        // The other phone: registered with the same code.
        final api = SyncApi(server!.url);
        final accounts = await findAccounts(api, rs);
        final old = await recoverAccess(api, accounts.single, rs);
        oldDevice = old.device;
        // Its vault was open once: it holds an upload-only login.
        await useIdentity(api, old);
        await api.uploadToken();
        api.close();
      });
      addTearDown(() async {
        auto.dispose();
        unlock.dispose();
      });

      Future<void> settle({int rounds = 40}) async {
        for (var i = 0; i < rounds; i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
          await t.pump(const Duration(milliseconds: 25));
        }
      }

      await t.pumpWidget(MultiProvider(
        providers: [
          Provider<VaultService>.value(value: vault),
          ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
          ChangeNotifierProvider<VaultProvider>(create: (_) => VaultProvider(vaultService: vault)),
          Provider<AutoBackup>.value(value: auto),
        ],
        child: const MaterialApp(home: BackupScreen()),
      ));
      await settle(rounds: 10);
      await t.tap(find.byKey(const Key('devices-load')));
      await settle();
      expect(find.text('This phone'), findsOneWidget);
      expect(find.text('Another phone'), findsOneWidget);
      final revoke = find.byKey(Key('revoke-$oldDevice'));
      expect(find.descendant(of: revoke, matching: find.text('Revoke…')), findsOneWidget);

      // Keep: nothing is asked, nothing changes.
      await t.tap(revoke);
      await t.pumpAndSettle();
      await t.tap(find.byKey(Key('phone-$oldDevice-keep')));
      await t.pump();
      await t.tap(find.byKey(const Key('phones-apply')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('recovery-input')), findsNothing);

      // After it has sent what it holds: the PIN and the code, then the row says so.
      await t.tap(revoke);
      await t.pumpAndSettle();
      await t.tap(find.byKey(Key('phone-$oldDevice-revokeAfterSending')));
      await t.pump();
      await t.tap(find.byKey(const Key('phones-apply')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('recovery-input')), findsNothing, reason: 'the PIN first');
      await answerPin(t, '12345678');
      await settle(rounds: 10);
      await t.enterText(find.byKey(const Key('recovery-input')), VaultSync.formatRecoverySecret(rs));
      await t.tap(find.byKey(const Key('recovery-ok')));
      await settle(rounds: 80);
      expect(find.textContaining('finishing what it holds, revoked by'), findsOneWidget);
      final now = find.byKey(Key('revoke-$oldDevice'));
      expect(find.descendant(of: now, matching: find.text('Revoke now')), findsOneWidget);

      // Being revoked already: only "revoke now" is left, with the code.
      await t.tap(now);
      await t.pumpAndSettle();
      expect(find.byKey(Key('phone-$oldDevice-keep')), findsNothing);
      await answerPin(t, '12345678');
      await settle(rounds: 10);
      await t.enterText(find.byKey(const Key('recovery-input')), VaultSync.formatRecoverySecret(rs));
      await t.tap(find.byKey(const Key('recovery-ok')));
      await settle(rounds: 80);
      expect(find.textContaining('· revoked '), findsOneWidget);
      expect(find.byKey(Key('revoke-$oldDevice')), findsNothing);
      // Lock as the app does, on the test's clock (as release_screens_test).
      var locked = false;
      unlock.lockVault();
      vault.lock().then((_) => locked = true);
      for (var i = 0; i < 100 && !locked; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await t.pump();
      }
      expect(locked, isTrue);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(minutes: 10));
      await t.runAsync(() => tmp.delete(recursive: true));
    });
  });
}
