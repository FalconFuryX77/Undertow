// The Backup screen shows every backup alarm not yet read, each with its
// own "I have read this": a newer alarm of another kind never hides an
// older one (Stage 4c; before, there was one slot).

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/screens/backup_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/auto_backup.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';

import 'support/pins.dart';

void main() {
  late Directory tmp;
  late VaultService vault;
  late UnlockProvider unlock;
  late AutoBackup auto;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('alarms');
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
    auto = AutoBackup(vaults: vault);
  });

  tearDown(() async {
    auto.dispose();
    unlock.dispose();
    if (vault.isUnlocked) await vault.lock();
    await tmp.delete(recursive: true);
  });

  testWidgets('two alarms of different kinds are both shown; reading one leaves the other', (t) async {
    // Tall enough that nothing needs scrolling.
    t.view.physicalSize = const Size(1080, 9000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    final at = DateTime(2026, 12, 6, 10);
    await t.runAsync(() async {
      final s = await vault.create(pin: pb('12345678'), initialChunks: 16);
      await s.putExtras({
        'sync.config': {
          'server': 'https://backup.example.org/',
          'identity': {'account': 'acct'},
        },
        'sync.alarm': [
          BackupAlarm('rollback', 1, at).toJson(),
          BackupAlarm('cert', 1, at.add(const Duration(minutes: 5))).toJson(),
        ],
      });
    });
    await t.pumpWidget(MultiProvider(
      providers: [
        Provider<VaultService>.value(value: vault),
        ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
        Provider<AutoBackup>.value(value: auto),
      ],
      child: const MaterialApp(home: BackupScreen()),
    ));
    await t.pump();

    final rollback = find.byKey(const Key('backup-alarm-rollback'));
    final cert = find.byKey(const Key('backup-alarm-cert'));
    expect(rollback, findsOneWidget);
    expect(cert, findsOneWidget);
    expect(find.textContaining('older or changed history'), findsOneWidget);
    expect(find.textContaining('certificate the phone does not accept'), findsOneWidget);

    List<String> kinds() => VaultSync.alarms(vault.session!).map((a) => a.kind).toList();

    // Waits for the screen itself: a short real delay (for the write and
    // the setState after it) and a frame, until [gone] is off it (10 s at most).
    Future<void> untilGone(Finder gone) async {
      final end = DateTime.now().add(const Duration(seconds: 10));
      while (gone.evaluate().isNotEmpty && DateTime.now().isBefore(end)) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await t.pump();
      }
    }

    final readCert = find.descendant(of: cert, matching: find.byKey(const Key('backup-alarm-dismiss')));
    // Each asks for the PIN here: Settings, which would remember it, is not
    // under this screen.
    Future<void> read(Finder button, List<String> left) async {
      await t.tap(button);
      await t.pumpAndSettle();
      await answerPin(t, '12345678');
      // The PIN is checked and the vault written in the test's own zone:
      // both clocks have to go on for that.
      for (var i = 0; i < 300 && !listEquals(kinds(), left); i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await t.pump(const Duration(milliseconds: 20));
      }
    }

    await read(readCert, ['rollback']);
    await untilGone(cert);
    expect(cert, findsNothing);
    expect(rollback, findsOneWidget, reason: 'reading one alarm leaves the other');
    expect(VaultSync.alarms(vault.session!).map((a) => a.kind), ['rollback']);

    final readRollback = find.descendant(of: rollback, matching: find.byKey(const Key('backup-alarm-dismiss')));
    await read(readRollback, []);
    await untilGone(find.byKey(const Key('backup-alarm')));
    expect(find.byKey(const Key('backup-alarm')), findsNothing);
    expect(VaultSync.alarms(vault.session!), isEmpty);

    await t.pumpWidget(const SizedBox()); // no lock takes the screen away here
    // Closed in the test's own zone, where the vault was written last.
    var closed = false;
    unawaited(vault.lock().then((_) => closed = true));
    for (var i = 0; i < 300 && !closed; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 20));
    }
    expect(closed, isTrue);
    await t.pump(const Duration(seconds: 1));
  });

  test('a single alarm kept by earlier versions is still read', () async {
    final s = await vault.create(pin: pb('12345678'), initialChunks: 16);
    await s.putExtra('sync.alarm', BackupAlarm('junk', 2, DateTime(2026, 12, 1)).toJson());
    expect([for (final a in VaultSync.alarms(s)) '${a.kind}:${a.count}'], ['junk:2']);
    expect(VaultSync.alarm(s)?.kind, 'junk');
    await VaultSync().dismissAlarm(s);
    expect(VaultSync.alarms(s), isEmpty);
  });
}
