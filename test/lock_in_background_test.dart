// The vault locks as the app is left while something long still runs with a
// progress dialog, or says at its end how it went. The lock takes the
// vault's screens away, but nothing is drawn in the background, so they are
// still mounted when the work ends: it must not close the cover in place of
// its dialog, nor leave a message of the vault on the cover.
// (The fetch dialog: release_screens_test.dart.)
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/navigation/vault_routes.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/screens/export_dialog.dart';
import 'package:gesture_unlock/screens/settings_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/text/texts.g.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';

import 'support/away.dart';
import 'support/pins.dart';

const realPin = '48291357';

/// An export's document that takes no byte until [hold] is completed.
class _HeldSink implements ExportSink {
  final Completer<void> hold;
  bool discarded = false;
  _HeldSink(this.hold);
  @override
  Future<void> open() => hold.future;
  @override
  Future<void> write(Uint8List bytes) async {}
  @override
  Future<void> close() async {}
  @override
  Future<void> discard() async => discarded = true;
}

void main() {
  late Directory tmp;
  late VaultService vault;
  late UnlockProvider unlock;
  const copyChannel = MethodChannel('app.media/copy');
  final defaultPick = pickExportDestination;
  final defaultSink = exportSinkFor;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('lock_in_background');
    vault = VaultService(
      crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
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
    pickExportDestination = defaultPick;
    exportSinkFor = defaultSink;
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

  /// An open vault, and [screen] of it over the cover.
  Future<void> show(WidgetTester t, Widget screen) async {
    t.view.physicalSize = const Size(1080, 9000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    await t.runAsync(() async {
      final s = await vault.create(pin: pb(realPin), initialChunks: 24);
      await s.importBytes(Uint8List(200000), VaultItem(
        id: 'f',
        title: 'report.pdf',
        category: ItemKind.document,
        mimeType: 'application/pdf',
        fileSizeBytes: 200000,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      ));
      await vault.lock();
      for (var i = 0; i < 50 && !unlock.stateKnown; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await unlock.verifyPin(pb(realPin));
    });
    await t.pumpWidget(MultiProvider(
      providers: [
        Provider<VaultService>.value(value: vault),
        ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
        ChangeNotifierProvider<VaultProvider>(create: (_) => VaultProvider(vaultService: vault)),
      ],
      child: RootedApp(vault: vault, home: const CoverHome()),
    ));
    unawaited(pushVaultScreen(screen));
    await settle(t, 10);
  }

  Future<void> ownPin(WidgetTester t) async {
    await typePin(t, realPin);
    await t.tap(find.byKey(const Key('confirm-pin-ok')));
    await settle(t);
  }

  // Waited for with pumps: what a lock still has to do runs on the test's clock.
  Future<void> locked(WidgetTester t) async {
    var closed = false;
    unawaited(vault.lock().then((_) => closed = true));
    for (var i = 0; i < 500 && !closed; i++) {
      await settle(t, 1);
    }
    expect(closed, isTrue);
    await t.pump(const Duration(seconds: 2)); // the screen protection's own timer
  }

  Future<bool> opens(WidgetTester t, String pin) async {
    bool? open;
    unawaited(vault.unlockWithPin(pb(pin)).then((s) => open = s != null));
    for (var i = 0; i < 500 && open == null; i++) {
      await settle(t, 1);
    }
    await locked(t);
    return open == true;
  }

  /// Back in the app: the cover as it was. Then waits for the vault's file
  /// to close.
  Future<void> backToTheCover(WidgetTester t) async {
    returnToApp(t);
    await settle(t, 10);
    expectOnlyTheCover();
    await locked(t);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 1));
  }

  for (final early in [false, true]) {
    testWidgets('setting up a decoy, locked ${early ? 'before' : 'after'} its progress is shown', (t) async {
      await show(t, const SettingsScreen());
      await t.tap(find.text(Tx.setUpADecoyVault));
      await settle(t);
      await ownPin(t);
      for (final again in [false, true]) {
        await typePin(t, 'groceries');
        await t.tap(find.byKey(const Key('new-pin-ok')));
        again ? await t.pump() : await t.pumpAndSettle();
      }
      const shown = Duration(milliseconds: 450); // its progress is shown after 400 ms
      if (!early) {
        await t.pump(shown);
        await t.pump(const Duration(milliseconds: 50));
        expect(find.byKey(Key(Tx.decoyProgress)), findsOneWidget);
      }
      await lockInBackground(t, unlock);
      if (early) await t.pump(shown);
      await settle(t);
      await backToTheCover(t);
      expect(await opens(t, 'groceries'), isTrue, reason: 'it was carried out, so it had something to say');
    });
  }

  testWidgets('moving the vault out', (t) async {
    final copy = Completer<void>();
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(copyChannel, (c) async {
      if (c.method != 'progress') calls.add(c.method);
      switch (c.method) {
        case 'create':
          return 'content://doc/1';
        case 'progress':
          return {'done': 0, 'total': 0};
        case 'copyOut':
          await copy.future;
          throw PlatformException(code: 'cancelled');
      }
      return true;
    });
    await show(t, const SettingsScreen());
    await t.tap(find.text('Move to another phone or app'));
    await settle(t);
    await ownPin(t);
    await t.tap(find.byKey(const Key('move-out-go')));
    await settle(t);
    expect(find.text(Tx.copyingTheVault), findsOneWidget);
    await lockInBackground(t, unlock);
    copy.complete();
    await settle(t);
    expect(calls, ['create', 'copyOut', 'cancel', 'delete'], reason: 'stopped by the lock, and the copy deleted');
    await backToTheCover(t);
  });

  for (final away in [true, false]) {
    testWidgets('an export, with the app ${away ? 'left' : 'still on screen (panic lock)'}', (t) async {
      final hold = Completer<void>();
      final sink = _HeldSink(hold);
      pickExportDestination = (_, _) async => 'content://doc/2';
      exportSinkFor = (_) => sink;
      await show(t, Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => exportWithConfirmation(context, vault.session!.entries.single.item),
            child: const Text('go'),
          ),
        ),
      ));
      await t.tap(find.text('go'));
      await settle(t);
      await t.tap(find.byKey(const Key('export-confirm')));
      await settle(t);
      if (away) {
        await lockInBackground(t, unlock);
      } else {
        unlock.triggerPanicLock();
        await settle(t, 5);
        expect(vaultRoutes.stack, hasLength(1));
      }
      hold.complete();
      await settle(t);
      expect(sink.discarded, isTrue, reason: 'stopped by the lock');
      await backToTheCover(t);
    });
  }
}
