// The warning that an older copy of the vault file was put back stays due
// until it has been read on the screen of the vault it is about. A lock may
// come first: the app left while the PIN is checked, or while the warning is
// shown. Nothing outside that vault says anything of it.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/cover/gallery_home_screen.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/screens/vault_home_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';

import 'support/away.dart';
import 'support/pins.dart';

const real = '48291357', decoy = '59302468';

VaultItem note(String id) => VaultItem(
      id: id,
      title: id,
      category: ItemKind.note,
      mimeType: 'text/plain',
      fileSizeBytes: 0,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
      content: 'x',
    );

void main() {
  late Directory tmp;
  late VaultService vault;
  late UnlockProvider unlock;
  final warning = find.byKey(const Key('rollback-warning'));

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('rollback_warning');
    vault = VaultService(
      crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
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

  /// The app on its cover, with an earlier copy of the vault file put back:
  /// the real vault has changed since, the decoy has not.
  Future<void> rolledBack(WidgetTester t) async {
    await t.runAsync(() async {
      final s = await vault.create(pin: pb(real), initialChunks: 24);
      await s.createDecoy(pin: pb(decoy));
      await vault.lock();
      final container = await vault.containerFile();
      final older = await container.readAsBytes();
      await (await vault.unlockWithPin(pb(real)))!.upsertItem(note('added since'));
      await vault.lock();
      await container.writeAsBytes(older, flush: true);
    });
    unlock = UnlockProvider(
      vaultService: vault,
      authService: AuthService(),
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
      afterLock: () async {},
    );
    await t.pumpWidget(MultiProvider(
      providers: [
        Provider<VaultService>.value(value: vault),
        ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
        ChangeNotifierProvider<VaultProvider>(create: (_) => VaultProvider(vaultService: vault)),
      ],
      child: RootedApp(vault: vault, home: const GalleryHomeScreen()),
    ));
    await settle(t, 5);
  }

  /// Types [pin]; [away]: the app is left before it has been checked.
  Future<void> type(WidgetTester t, String pin, {bool away = false}) async {
    bool? opened;
    unawaited(unlock.verifyPin(pb(pin)).then((ok) => opened = ok));
    if (away) {
      leaveApp(t);
      unlock.onAppPaused();
    }
    for (var i = 0; i < 500 && opened == null; i++) {
      await settle(t, 1);
    }
    expect(opened, !away);
    if (away) {
      returnToApp(t);
      unlock.onAppResumed();
    }
    await settle(t);
    await t.pump(const Duration(seconds: 1)); // the screen's transition ends
    expect(find.byType(VaultHomeScreen), away ? findsNothing : findsOneWidget);
  }

  Future<void> lock(WidgetTester t) async {
    await lockOnScreen(t, unlock);
    await settle(t);
    expect(warning, findsNothing);
    expect(find.byType(GalleryHomeScreen), findsOneWidget);
  }

  final read = find.byKey(const Key('rollback-read'));

  Future<void> putAway(WidgetTester t, String pin) async {
    await t.tap(read);
    await settle(t);
    await answerPin(t, pin);
    await settle(t);
  }

  Future<void> end(WidgetTester t) async {
    await lock(t);
    var closed = false;
    unawaited(vault.lock().then((_) => closed = true));
    for (var i = 0; i < 500 && !closed; i++) {
      await settle(t, 1);
    }
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 1));
  }

  testWidgets('the app left while the PIN is checked: the next unlock warns, once it is read not again', (t) async {
    await rolledBack(t);
    await type(t, real, away: true);
    expect(warning, findsNothing, reason: 'the cover says nothing');
    await type(t, real, away: true);
    await type(t, real);
    expect(warning, findsOneWidget);
    await putAway(t, real);
    await lock(t);
    await type(t, real);
    expect(warning, findsNothing);
    await end(t);
  });

  testWidgets('only the PIN puts it away: closed any other way, the next unlock warns again', (t) async {
    await rolledBack(t);
    final ways = <String, Future<void> Function()>{
      'later': () => t.tap(find.text('Later')),
      'a tap beside it': () => t.tapAt(const Offset(5, 5)),
      'no PIN typed': () async {
        await t.tap(read);
        await settle(t);
        expect(find.byKey(const Key('confirm-pin')), findsOneWidget);
        await t.tap(find.text('Cancel'));
      },
      'a wrong PIN': () async {
        await putAway(t, '11112222');
        expect(find.text('Not recognised.'), findsOneWidget);
      },
      "another vault's PIN": () => putAway(t, decoy),
    };
    for (final MapEntry(key: how, value: close) in ways.entries) {
      await type(t, real);
      expect(warning, findsOneWidget, reason: 'before: $how');
      await close();
      await settle(t);
      expect(warning, findsNothing, reason: 'the vault can be used: $how');
      expect(vault.session!.rolledBack, isTrue, reason: how);
      await lock(t);
    }
    expect(await t.runAsync(AuthService().getFailedAttempts), 2, reason: 'counted, as at the lock screen');
    await type(t, real);
    await putAway(t, real);
    expect(vault.session!.rolledBack, isFalse);
    await lock(t);
    await type(t, real);
    expect(warning, findsNothing);
    await end(t);
  });

  testWidgets('a lock while it is shown: shown again', (t) async {
    await rolledBack(t);
    await type(t, real);
    expect(warning, findsOneWidget);
    await lock(t);
    await type(t, real);
    expect(warning, findsOneWidget);
    await end(t);
  });

  testWidgets('due in one vault, the other does not mention it', (t) async {
    await rolledBack(t);
    await type(t, real, away: true);
    await type(t, decoy);
    expect(warning, findsNothing);
    await lock(t);
    await type(t, real);
    expect(warning, findsOneWidget);
    await end(t);
  });
}
