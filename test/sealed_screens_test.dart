// Sealed mode on screen: the reader (a computer) is never offered the
// choices meant for phones (revoke, erase), on the Backup screen or in the
// prompt after a restore; and a restore says how many files it left sealed.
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

BackupDevice phone(String id) => BackupDevice(id, DateTime(2026, 3, 2), null, false, canRestrict: true);
BackupDevice reader(String id) => BackupDevice(id, DateTime(2026, 3, 2), null, false, canRestrict: true, isReader: true);

void main() {
  void tall(WidgetTester t) {
    t.view.physicalSize = const Size(1080, 9000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
  }

  Widget host(Future<void> Function(BuildContext) onTap) => MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(child: TextButton(key: const Key('open'), onPressed: () => onTap(context), child: const Text('open'))),
          ),
        ),
      );

  testWidgets('the prompt after a restore asks about phones only, never about the reader', (t) async {
    tall(t);
    var closed = false;
    PhoneDecision? result;
    await t.pumpWidget(host((c) async {
      result = await askOtherPhones(c, [reader('r1'), phone('p1')], afterRestore: true);
      closed = true;
    }));
    await t.tap(find.byKey(const Key('open')));
    await t.pumpAndSettle();
    expect(find.text('Another phone'), findsOneWidget);
    expect(find.byKey(const Key('phone-p1-keep')), findsOneWidget);
    expect(find.byKey(const Key('phone-r1-keep')), findsNothing);
    expect(find.byKey(const Key('phone-r1-revokeNow')), findsNothing);
    expect(closed, isFalse);
    expect(result, isNull);
  });

  testWidgets('with only the reader left, nothing is asked and nothing changes', (t) async {
    tall(t);
    var closed = false;
    PhoneDecision? result = const PhoneDecision({});
    await t.pumpWidget(host((c) async {
      result = await askOtherPhones(c, [reader('r1')], afterRestore: true);
      closed = true;
    }));
    await t.tap(find.byKey(const Key('open')));
    await t.pumpAndSettle();
    expect(find.byType(OtherPhonesDialog), findsNothing);
    expect(closed, isTrue);
    expect(result, isNull);
  });

  testWidgets('a restore says how many files it left sealed in the backup', (t) async {
    tall(t);
    await t.pumpWidget(host((c) => tellSealedSkipped(c, 2)));
    await t.tap(find.byKey(const Key('open')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('restore-sealed')), findsOneWidget);
    expect(find.textContaining('2 files in this backup are sealed'), findsOneWidget);
    await t.tap(find.byKey(const Key('restore-sealed-ok')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('restore-sealed')), findsNothing);
  });

  group('Backup screen, against the real server', () {
    RealServer? server;
    setUpAll(() async {
      HttpOverrides.global = null;
      server = await RealServer.start();
    });
    tearDownAll(() async => server?.stop());

    testWidgets('the reader is listed as "Reader (computer)", with no revoke or erase choice', (t) async {
      if (server == null) return markTestSkipped('python sync server not available');
      HttpOverrides.global = null;
      tall(t);
      FlutterSecureStorage.setMockInitialValues({});
      late Directory tmp;
      late VaultService vault;
      late UnlockProvider unlock;
      late AutoBackup auto;
      late String readerDevice;
      await t.runAsync(() async {
        tmp = await Directory.systemTemp.createTemp('sealed_screens');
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
        final Uint8List rs = VaultSync.newRecoverySecret();
        await VaultSync(outbox: MemoryOutbox()).connect(vault.session!, server: server!.url.toString(), recoverySecret: rs);
        // The reader joins: its own device, its key announced with the code.
        final api = SyncApi(server!.url);
        final account = (await findAccounts(api, rs)).single;
        final id = await recoverAccess(api, account, rs);
        readerDevice = id.device;
        await useIdentity(api, id);
        final e = await SyncEngine.create(api: api, keys: await id.keys(), journal: MemoryJournalStore());
        final key = await ReaderKeyPair.generate();
        await e.publishReaderKey(await ReaderAnnouncement.make(
            key: (await RecoveryKeys.fromSecret(rs)).signing, account: account, publicKey: key.publicKey));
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
      for (var i = 0; i < 40 && find.text('This phone').evaluate().isEmpty; i++) {
        await settle(rounds: 20); // the server's answer, however busy the computer is
      }
      expect(find.text('This phone'), findsOneWidget);
      expect(find.text('Reader (computer)'), findsOneWidget);
      expect(find.text('Another phone'), findsNothing);
      expect(find.byKey(Key('device-$readerDevice')), findsOneWidget);
      expect(find.byKey(Key('revoke-$readerDevice')), findsNothing, reason: 'no revoke or erase choice for the reader');

      // The vault's own lock first: only the first of two waits for the last
      // write of the rollback state (thumbnails.idx), and while that file is
      // open Windows does not let the folder be deleted.
      var locked = false;
      vault.lock().then((_) => locked = true);
      unlock.lockVault();
      for (var i = 0; i < 1500 && !locked; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await t.pump();
      }
      expect(locked, isTrue, reason: 'every file of the vault is closed');
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(minutes: 10));
      await t.runAsync(() => tmp.delete(recursive: true));
    });
  });
}
