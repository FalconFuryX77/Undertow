// The vault made at setup locks before a restore or a move in has ended.
// What comes at the end (questions about the backup, the vault's own
// screen) is not shown then: the app goes to its cover, as at any lock.
// Here the setup screen is the app's first screen, so a lock does not take
// it off the navigator.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/cover/gallery_home_screen.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/navigation/vault_routes.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/screens/setup_screen.dart';
import 'package:gesture_unlock/screens/vault_home_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_mover.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';

import 'support/away.dart';
import 'support/pins.dart';
import 'support/real_server.dart';

const oldPin = '48291357', newPin = '59302468';

/// Makes small vaults, whatever size setup asks for.
class _SmallVaults extends VaultService {
  _SmallVaults({super.crypto, super.storageDir});
  @override
  Future<VaultSession> create({
    required Uint8List pin,
    int initialChunks = 0,
    void Function(double progress)? onProgress,
  }) =>
      super.create(pin: pin, initialChunks: 24, onProgress: onProgress);
}

/// A keystore that answers the rollback guard only once [hold] is
/// completed: the end of an unlock, with the vault already open.
class _HeldBinding extends FixedDeviceBinding {
  Completer<void>? hold;
  int waiting = 0;
  _HeldBinding(super.key);
  @override
  Future<Uint8List> bind(Uint8List input) async {
    final h = hold;
    if (h != null && utf8.decode(input, allowMalformed: true) == 'sv/rollback-state-key') {
      waiting++;
      await h.future;
    }
    return super.bind(input);
  }
}

void main() {
  late Directory tmp;
  late VaultService old, vault;
  late _HeldBinding keystore;
  late UnlockProvider unlock;
  const copyChannel = MethodChannel('app.media/copy');

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('lock_at_setup');
    VaultCrypto crypto(DeviceBinding b) => VaultCrypto(binding: b, pinParams: KdfParams.testing, growChunks: 8);
    Directory dir(String n) => Directory('${tmp.path}/$n')..createSync();
    final from = dir('old'), to = dir('new');
    old = VaultService(crypto: crypto(FixedDeviceBinding(Uint8List(32)..fillRange(0, 32, 1))), storageDir: () async => from);
    keystore = _HeldBinding(Uint8List(32)..fillRange(0, 32, 2));
    vault = _SmallVaults(crypto: crypto(keystore), storageDir: () async => to);
    unlock = UnlockProvider(
      vaultService: vault,
      authService: AuthService(),
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
      afterLock: () async {},
    );
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(copyChannel, null);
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

  /// The old phone's vault, with one file.
  Future<VaultSession> oldVault() async {
    final s = await old.create(pin: pb(oldPin), initialChunks: 24);
    await s.importBytes(Uint8List(200000), VaultItem(
      id: 'f',
      title: 'report.pdf',
      category: ItemKind.document,
      mimeType: 'application/pdf',
      fileSizeBytes: 200000,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    ));
    return s;
  }

  Future<void> firstRun(WidgetTester t) async {
    t.view.physicalSize = const Size(1080, 9000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    await t.pumpWidget(MultiProvider(
      providers: [
        Provider<VaultService>.value(value: vault),
        ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
        ChangeNotifierProvider<VaultProvider>(create: (_) => VaultProvider(vaultService: vault)),
      ],
      child: RootedApp(vault: vault, home: const SetupScreen()),
    ));
    await settle(t, 3);
  }

  Future<void> locked(WidgetTester t) async {
    var closed = false;
    unawaited(vault.lock().then((_) => closed = true));
    await until(t, () => closed, 'the vault closes');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 1));
  }

  /// Waits, and sees that nothing of the vault is opened meanwhile, not
  /// even for one frame. ([away]: no frame is drawn, and what was on screen
  /// is still mounted; the navigator tells.)
  Future<void> nothingOpens(WidgetTester t, {bool away = false}) async {
    for (var i = 0; i < 40; i++) {
      await settle(t, 1);
      expect(vaultRoutes.stack, hasLength(1), reason: 'the vault is locked: nothing is opened over the cover');
      if (away) continue;
      expect(find.byType(VaultHomeScreen, skipOffstage: false), findsNothing);
      expect(find.byType(Dialog, skipOffstage: false), findsNothing);
    }
  }

  /// The app's real cover, alone.
  Future<void> expectTheCover(WidgetTester t) async {
    await nothingOpens(t);
    expect(find.byType(GalleryHomeScreen), findsOneWidget);
    expect(find.byType(SetupScreen), findsNothing);
  }

  group('a restore,', () {
    RealServer? server;
    setUpAll(() async {
      HttpOverrides.global = null;
      server = await RealServer.start();
    });
    tearDownAll(() async => server?.stop());

    /// Restores through the setup screen, until the server is asked for
    /// what [holds] picks. It answers once [hold] is completed.
    Future<HeldServerFront> restoreUntil(WidgetTester t, bool Function(HttpRequest) holds, Completer<void> hold) async {
      HttpOverrides.global = null;
      late HeldServerFront front;
      late String code;
      await t.runAsync(() async {
        front = await HeldServerFront.start(server!.url);
        final s = await oldVault();
        final sync = VaultSync(outbox: MemoryOutbox());
        code = await sync.connect(s, server: server!.url.toString(), recoverySecret: VaultSync.newRecoverySecret());
        await sync.backupAll(s);
        await old.lock();
      });
      await firstRun(t);
      await t.tap(find.byKey(const Key('setup-restore-toggle')));
      await t.pump();
      await t.enterText(find.byKey(const Key('restore-server')), front.url.toString());
      await t.enterText(find.byKey(const Key('restore-code')), code);
      front
        ..holds = holds
        ..hold = hold;
      for (var i = 0; i < 2; i++) {
        await typePin(t, newPin);
        await t.tap(find.byKey(const Key('setup-submit')));
        await t.pump();
      }
      await until(t, () => front.waiting > 0, 'the server is asked');
      return front;
    }

    Future<void> lockNow(WidgetTester t, {required bool away}) async {
      if (away) {
        leaveApp(t);
        await t.pump();
        unlock.lockVault();
      } else {
        unlock.triggerPanicLock();
      }
      await settle(t, 5);
    }

    Future<void> endsAtTheCover(WidgetTester t, HeldServerFront front, {required bool away}) async {
      if (away) {
        await nothingOpens(t, away: true);
        returnToApp(t);
      }
      await expectTheCover(t);
      expect(vault.isUnlocked, isFalse);
      await locked(t);
      await t.runAsync(front.stop);
    }

    // The phones of the backup are asked for last, and then asked about.
    bool phones(HttpRequest r) => r.method == 'GET' && r.uri.path.endsWith('/devices');
    bool files(HttpRequest r) => r.method == 'GET' && r.uri.path.startsWith('/v1/pieces/');

    for (final away in [true, false]) {
      final how = away ? 'locked as the app is left' : 'locked on screen';
      for (final answers in [true, false]) {
        testWidgets('$how while it asks for the other phones (${answers ? 'the server answers' : 'no answer'})', (t) async {
          if (server == null) return markTestSkipped('python sync server not available');
          final hold = Completer<void>();
          final front = await restoreUntil(t, phones, hold);
          expect(vault.session!.entries.single.item.title, 'report.pdf', reason: 'the files are back');
          await lockNow(t, away: away);
          front.answers = answers;
          hold.complete();
          await endsAtTheCover(t, front, away: away);
        });
      }

      testWidgets('$how while the files come back', (t) async {
        if (server == null) return markTestSkipped('python sync server not available');
        final hold = Completer<void>();
        final front = await restoreUntil(t, files, hold);
        await lockNow(t, away: away);
        hold.complete();
        await endsAtTheCover(t, front, away: away);
      });

      testWidgets('$how with a problem about the other phones on screen: they are not asked about again', (t) async {
        if (server == null) return markTestSkipped('python sync server not available');
        final hold = Completer<void>();
        final front = await restoreUntil(t, phones, hold);
        hold.complete();
        final now = find.byWidgetPredicate((w) => RegExp(r'^phone-.*-revokeNow$').hasMatch(switch (w.key) {
              ValueKey<String>(:final value) => value,
              _ => '',
            }));
        await until(t, () => now.evaluate().isNotEmpty, 'asked about the old phone');
        await t.tap(now);
        await t.pump();
        front
          ..answers = false
          ..holds = ((_) => false);
        await t.tap(find.byKey(const Key('phones-apply')));
        await until(t, () => find.text('OK').evaluate().isNotEmpty, 'it could not be done, which is said');
        await t.pumpAndSettle();
        await lockNow(t, away: away);
        await endsAtTheCover(t, front, away: away);
      });
    }
  });

  testWidgets('a move in, locked as the app is left while the moved vault opens', (t) async {
    late Uint8List code;
    late File copy;
    await t.runAsync(() async {
      final s = await oldVault();
      copy = File('${tmp.path}/trim-projects.bak');
      code = await s.exportForTransfer((offset, slot) async {
        final bytes = await (await old.containerFile()).readAsBytes();
        bytes.setRange(offset, offset + slot.length, slot);
        await copy.writeAsBytes(bytes);
      });
      await old.lock();
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(copyChannel, (c) async {
      switch (c.method) {
        case 'open':
          return 'content://doc/1';
        case 'copyIn':
          copy.copySync(c.arguments['path'] as String);
          return true;
        case 'progress':
          return {'done': 0, 'total': 0};
      }
      return null;
    });
    await firstRun(t);
    await t.tap(find.byKey(const Key('setup-move-in')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('move-in-pick')));
    await settle(t);
    await t.enterText(find.byKey(const Key('move-in-code')), VaultMover.formatCode(code));
    await t.tap(find.byKey(const Key('move-in-code-ok')));
    await settle(t);
    await typePin(t, newPin);
    final hold = keystore.hold = Completer<void>();
    await t.tap(find.byKey(const Key('move-in-finish')));
    await until(t, () => keystore.waiting > 0, 'the vault is open, and compared with the rollback record');
    expect(vault.isUnlocked, isTrue);

    leaveApp(t);
    await t.pump();
    unlock.lockVault();
    await settle(t, 5);
    hold.complete();
    await nothingOpens(t, away: true);
    returnToApp(t);
    await expectTheCover(t);
    expect(vault.isUnlocked, isFalse);
    await locked(t);
    // It was carried out: the vault is there, under its new PIN.
    bool? open;
    unawaited(vault.unlockWithPin(pb(newPin)).then((s) => open = s?.entries.single.item.title == 'report.pdf'));
    await until(t, () => open != null, 'the PIN is tried');
    expect(open, isTrue);
    await locked(t);
  });
}
