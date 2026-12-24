// The restores inside an open vault (Backup › "Restore files from the
// backup", and a single version from the history) go on when the app is
// left: a lock would cut them off. The vault locks when they end, if the app
// is still away. A panic lock stops them at once. (The restore at setup:
// lock_at_setup_test.dart. The cover meanwhile: cover_over_restore_test.dart.)
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/main.dart' show AppLifecycleScope;
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/models/vault_state.dart';
import 'package:gesture_unlock/navigation/vault_routes.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/screens/backup_history_screen.dart';
import 'package:gesture_unlock/screens/backup_screen.dart';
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

import 'support/away.dart';
import 'support/pins.dart';
import 'support/real_server.dart';

const realPin = '48291357';

void main() {
  late Directory tmp;
  late VaultService vault;
  late UnlockProvider unlock;
  late int processEnds;
  RealServer? server;

  setUpAll(() async {
    HttpOverrides.global = null;
    server = await RealServer.start();
  });
  tearDownAll(() async => server?.stop());

  setUp(() async {
    HttpOverrides.global = null;
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('restore_goes_on');
    vault = VaultService(
      crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
    );
    processEnds = 0;
    unlock = UnlockProvider(
      vaultService: vault,
      authService: AuthService(),
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
      afterLock: () async => processEnds++,
    );
  });

  tearDown(() async {
    unlock.dispose();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {} // Windows may still hold the vault file for a moment
  });

  Future<void> settle(WidgetTester t, [int rounds = 20]) async {
    for (var i = 0; i < rounds; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> until(WidgetTester t, bool Function() done, String what) async {
    for (var i = 0; i < 500 && !done(); i++) {
      await settle(t, 1);
    }
    expect(done(), isTrue, reason: what);
  }

  Future<void> locked(WidgetTester t) async {
    var closed = false;
    unawaited(vault.lock().then((_) => closed = true));
    await until(t, () => closed, 'the vault closes');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 1));
  }

  /// The names in the vault, opened again.
  Future<List<String>> titles(WidgetTester t) async {
    await locked(t);
    List<String>? found;
    unawaited(vault.unlockWithPin(pb(realPin)).then((s) => found = [for (final e in s!.entries) e.item.title]));
    await until(t, () => found != null, 'the PIN opens it');
    await locked(t);
    return found!;
  }

  bool pieces(HttpRequest r) => r.method == 'GET' && r.uri.path.startsWith('/v1/pieces/');

  /// An open vault whose one file is only in its backup by now, and
  /// [screen] of it over the cover. The server hands out no file until
  /// [hold] is completed.
  Future<HeldServerFront> show(WidgetTester t, Widget screen, Completer<void> hold) async {
    t.view.physicalSize = const Size(1080, 9000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    late HeldServerFront front;
    await t.runAsync(() async {
      front = await HeldServerFront.start(server!.url);
      await vault.create(pin: pb(realPin), initialChunks: 24);
      await vault.lock();
      for (var i = 0; i < 50 && !unlock.stateKnown; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await unlock.verifyPin(pb(realPin));
      final s = vault.session!;
      await s.importBytes(Uint8List(200000), VaultItem(
        id: 'f',
        title: 'report.pdf',
        category: ItemKind.document,
        mimeType: 'application/pdf',
        fileSizeBytes: 200000,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      ));
      final sync = VaultSync(outbox: MemoryOutbox());
      await sync.connect(s, server: front.url.toString(), recoverySecret: VaultSync.newRecoverySecret());
      await sync.backupAll(s);
      await s.delete('f');
    });
    front
      ..holds = pieces
      ..hold = hold;
    await t.pumpWidget(MultiProvider(
      providers: [
        Provider<VaultService>.value(value: vault),
        ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
        ChangeNotifierProvider<VaultProvider>(create: (_) => VaultProvider(vaultService: vault)),
        Provider<AutoBackup>(
          create: (_) => AutoBackup(vaults: vault, sync: VaultSync(outbox: MemoryOutbox())),
          dispose: (_, a) => a.dispose(),
        ),
      ],
      child: AppLifecycleScope(child: RootedApp(vault: vault, home: const CoverHome())),
    ));
    unawaited(pushVaultScreen(screen));
    await settle(t, 10);
    return front;
  }

  /// Starts the restore, up to its file being asked for.
  final restores = <String, Future<HeldServerFront> Function(WidgetTester, Completer<void>)>{
    'missing files': (t, hold) async {
      final front = await show(t, const BackupScreen(), hold);
      await t.tap(find.byKey(const Key('restore-missing')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('restore-latest')));
      await until(t, () => front.waiting > 0, 'the file is asked for');
      return front;
    },
    'one version, as a copy': (t, hold) async {
      final front = await show(t, const BackupHistoryScreen(), Completer<void>()..complete());
      await until(t, () => find.byKey(const Key('history-f')).evaluate().isNotEmpty, 'the history is read');
      await until(t, () => !vault.isBusy, 'all of it');
      front.hold = hold;
      await t.tap(find.byKey(const Key('history-f')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('restore-version-f-0')));
      await until(t, () => front.waiting > 0, 'the file is asked for');
      return front;
    },
  };

  restores.forEach((what, start) {
    group('$what:', () {
      testWidgets('the app left: it goes on to its end, then the vault locks', (t) async {
        if (server == null) return markTestSkipped('python sync server not available');
        final hold = Completer<void>();
        final front = await start(t, hold);
        leaveApp(t);
        await settle(t, 10);
        expect(vault.isUnlocked, isTrue, reason: 'a lock would cut it off');
        hold.complete();
        for (var i = 0; i < 500 && vault.isBusy; i++) {
          await settle(t, 1);
        }
        await settle(t, 2);
        expect(vault.isUnlocked, isFalse, reason: 'locked at once, not by the inactivity timer');
        expect(unlock.state, AccessState.locked);
        await until(t, () => processEnds == 1, 'the process ends, as after every lock of an open vault');
        returnToApp(t);
        await settle(t, 10);
        expectOnlyTheCover();
        expect(await titles(t), [contains('report')]);
        await t.runAsync(front.stop);
      });

      testWidgets('the app left and back before it has ended, and the PIN given: the vault stays open', (t) async {
        if (server == null) return markTestSkipped('python sync server not available');
        final hold = Completer<void>();
        final front = await start(t, hold);
        leaveApp(t);
        await settle(t, 5);
        returnToApp(t);
        await settle(t, 5);
        expect(unlock.isCovered, isTrue);
        unawaited(unlock.verifyPin(pb(realPin)));
        await until(t, () => unlock.state == AccessState.open, 'the PIN takes the cover away');
        hold.complete();
        await until(t, () => !vault.isBusy, 'it ends');
        await settle(t, 10);
        expect(vault.isUnlocked, isTrue);
        expect(vaultRoutes.stack, hasLength(2), reason: 'its screen is still there');
        expect(find.textContaining('Restored'), findsOneWidget);
        // The next time the app is left, it locks as ever.
        leaveApp(t);
        await t.pump();
        expect(vault.isUnlocked, isFalse);
        returnToApp(t);
        expect(await titles(t), [contains('report')]);
        await t.runAsync(front.stop);
      });

      testWidgets('a panic lock: it stops at once', (t) async {
        if (server == null) return markTestSkipped('python sync server not available');
        final hold = Completer<void>();
        final front = await start(t, hold);
        await lockOnScreen(t, unlock);
        expect(vault.isUnlocked, isFalse);
        hold.complete();
        await settle(t);
        expectOnlyTheCover();
        expect(await titles(t), isEmpty, reason: 'the restore was stopped');
        await t.runAsync(front.stop);
      });
    });
  });

  test('stopped by a panic lock, and not yet ended: it does not hold open the vault opened next', () async {
    await vault.create(pin: pb(realPin), initialChunks: 24);
    await unlock.onSetupComplete();
    final hold = Completer<void>();
    final restore = unlock.whileRestoring(() => hold.future);
    unlock.onAppPaused();
    expect(vault.isUnlocked, isTrue);
    unlock.onAppResumed();
    unlock.triggerPanicLock();
    expect(vault.isUnlocked, isFalse);
    await vault.unlockWithPin(pb(realPin));
    expect(vault.isUnlocked, isTrue);
    unlock.onAppPaused();
    expect(vault.isUnlocked, isFalse);
    hold.complete();
    await restore;
    await vault.lock();
  });

  test('other long work still ends when the app is left', () async {
    await vault.create(pin: pb(realPin), initialChunks: 24);
    await unlock.onSetupComplete();
    final hold = Completer<void>();
    final backup = vault.whileBusy(() => hold.future);
    unlock.onAppPaused();
    expect(vault.isUnlocked, isFalse);
    hold.complete();
    await backup;
    await vault.lock();
  });
}
