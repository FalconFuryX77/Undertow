// The rule "the upload queue belongs to the vault that was open last" has to
// hold through the app's real wiring: any unlock, of any vault, with or
// without a backup account, and with no network. And whoever looks at the
// queue, changes it and notes that does so in turn: a claim (the Backup
// screen makes one each time it is drawn) while a backup sets the queue up
// (that part against the real sync server, python + uvicorn, started here).
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/screens/backup_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/auto_backup.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/text/texts.g.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/eraser.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';
import 'package:sync_core/sync_core.dart';
import 'support/phone_outbox.dart';
import 'support/pins.dart';
import 'support/real_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const realPin = '482913', decoyPin = '111222', duressPin = '999000';
  late Directory tmp;
  late VaultService vault;
  late MemoryOutbox outbox;
  late AutoBackup auto;

  Future<void> eventually(bool Function() ok, String what) async {
    final end = DateTime.now().add(const Duration(seconds: 10));
    while (!ok()) {
      if (DateTime.now().isAfter(end)) fail('timed out waiting for: $what');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// A queue as the real vault would have left it, with something waiting.
  Future<void> leaveQueue() async {
    await outbox.arm(
      server: 'https://backup.example.org',
      tor: false,
      token: 'upload-only-login',
      expires: DateTime.now().add(const Duration(days: 10)),
      armId: 'the-real-vaults-queue',
      stopTag: Uint8List.fromList([1, 2, 3]),
    );
    await outbox.enqueue(log: false, id: 'ab' * 32, data: Uint8List(64));
  }

  VaultService newVault() => VaultService(
        crypto: VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
        storageDir: () async => tmp,
      );

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('queue_wiring');
    vault = newVault();
    outbox = MemoryOutbox();
    auto = AutoBackup(vaults: vault, sync: VaultSync(outbox: outbox));
    final s = await vault.create(pin: pb(realPin), initialChunks: 48);
    await s.createDecoy(pin: pb(decoyPin));
    await s.setDuressPin(pb(duressPin));
    await vault.lock();
  });

  tearDown(() async {
    auto.dispose();
    await vault.lock();
    await tmp.delete(recursive: true);
  });

  test('opening the decoy leaves no queue, login or stop code of another vault on the phone', () async {
    await leaveQueue();
    expect(await vault.unlockWithPin(pb(decoyPin)), isNotNull);
    await eventually(() => outbox.state == null, 'the other vault’s queue to be wiped');
    expect(outbox.queue, isEmpty);
  });

  test('a duress PIN opens nothing: the eraser takes the queue with everything else (Stage 4d)', () async {
    await leaveQueue();
    var erased = 0;
    final before = PhoneEraser.erase;
    PhoneEraser.erase = () async => erased++;
    addTearDown(() => PhoneEraser.erase = before);
    await expectLater(vault.unlockWithPin(pb(duressPin)), throwsA(isA<PhoneErasedException>()));
    expect(erased, 1);
    expect(vault.session, isNull, reason: 'no vault opened');
    // On the phone the eraser shreds the queue (Eraser.kt, EraserTest);
    // nothing in Dart opened a vault that could have touched it.
  });

  test('a wrong PIN touches nothing', () async {
    await leaveQueue();
    expect(await vault.unlockWithPin(pb('000000')), isNull);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(outbox.state, isNotNull);
    expect(outbox.queue.length, 1);
  });

  group('in turn', () {
    RealServer? server;
    late HeldServerFront front;
    late PhoneOutbox queue;
    late VaultSession s;
    late VaultSync sync;

    /// The requests so far, and those kept waiting for the server.
    final requests = <String>[];
    final held = <String, Completer<void>>{};
    const mint = 'POST /v1/auth/upload-token', turnOff = 'DELETE /v1/auth/upload-token';

    setUpAll(() async {
      // The test binding answers every request 400 unless told otherwise.
      HttpOverrides.global = null;
      server = await RealServer.start();
    });
    tearDownAll(() async => server?.stop());

    setUp(() async {
      auto.dispose(); // nothing here backs up by itself
      if (server == null) return;
      HttpOverrides.global = null;
      requests.clear();
      held.clear();
      front = await HeldServerFront.start(server!.url);
      front.waitsFor = (r) {
        final request = '${r.method} ${r.uri.path}';
        requests.add(request);
        return held[request]?.future;
      };
      queue = PhoneOutbox();
      sync = VaultSync(outbox: queue, retry: const RetryPolicy(maxAttempts: 1));
      s = (await vault.unlockWithPin(pb(realPin)))!;
      await sync.connect(s, server: front.url.toString(), recoverySecret: VaultSync.newRecoverySecret());
      requests.clear();
    });

    tearDown(() async {
      if (server == null) return;
      for (final h in held.values) {
        if (!h.isCompleted) h.complete();
      }
      await front.stop();
    });

    void inTurn(String what, Future<void> Function() body) => test(what, () async {
          if (server == null) return markTestSkipped('python sync server not available');
          await body();
        });

    Map<String, dynamic> noted(VaultSession s) => (s.extras['sync.locked'] as Map?)?.cast<String, dynamic>() ?? {};

    /// Long enough for whatever doesn't wait its turn to go ahead.
    Future<void> aMoment() => Future<void>.delayed(const Duration(milliseconds: 150));

    /// A backup that has come to [request], which the server doesn't answer yet.
    Future<Future<BackupSummary>> backupHeldAt(String request) async {
      held[request] = Completer();
      final backup = sync.backupAll(s)..ignore();
      await eventually(() => requests.contains(request), request);
      return backup;
    }

    /// Everything else that is to be written in the vault waits for this
    /// write, and it for [go].
    Future<({Future<void> done, void Function() go})> aLongWrite() async {
      final begun = Completer<void>(), reading = Completer<Uint8List>();
      final now = DateTime(2026, 12, 1);
      final meta = VaultItem(
        id: 'long',
        title: 'long',
        category: ItemKind.document,
        mimeType: 'application/octet-stream',
        fileSizeBytes: 0,
        createdAt: now,
        updatedAt: now,
      );
      final done = s.importStream(10, meta, (_) {
        begun.complete();
        return reading.future;
      }).then<void>((_) {}, onError: (Object _) {});
      void go() {
        if (!reading.isCompleted) reading.complete(Uint8List(10));
      }

      addTearDown(go); // the vault can't be locked before
      await begun.future;
      return (done: done, go: go);
    }

    /// The queue as armed is this vault's, and nothing is left to be done about it.
    Future<void> expectSetUp() async {
      expect(await sync.queueStatus(s), isNotNull);
      expect(noted(s)['revoke'], isNull);
    }

    /// Whether the server still takes [token].
    Future<bool> valid(String token) async {
      final api = SyncApi(server!.url)..useUploadToken(sync.status(s).account!, token);
      try {
        await api.missing(['00' * 32]);
        return true;
      } on ApiException catch (e) {
        expect(e.status, 401);
        return false;
      } finally {
        api.close();
      }
    }

    inTurn('a claim still looking, or stopping leftovers, as a first backup comes to set the queue up: it is set up', () async {
      for (final unanswered in ['status', 'stop']) {
        final backup = await backupHeldAt(mint);
        final claiming = Completer<void>();
        var its = true; // the claim's own call, and no later one
        Future<void>? wait(String call) {
          if (!its || call != unanswered) return null;
          its = false;
          return claiming.future;
        }

        // It has looked, and hasn't heard yet; or its stop isn't over yet.
        unanswered == 'status' ? queue.answer = wait : queue.before = wait;
        queue.asked.clear();
        final claim = VaultSync(outbox: queue).claimQueue(s);
        await eventually(() => queue.asked.contains(unanswered), 'the claim to ask');
        held.remove(mint)!.complete();
        await aMoment();
        claiming.complete();
        expect(await claim, isFalse, reason: unanswered);
        await backup;
        await expectSetUp();
        // As at first, for the next one.
        await queue.stop();
        await sync.claimQueue(s);
        requests.clear();
      }
    });

    inTurn('a claim right after the queue was armed, before that is noted: it is not taken for another vault’s', () async {
      final arming = Completer<void>();
      queue.answer = (call) => call == 'arm' ? arming.future : null;
      final backup = sync.backupAll(s)..ignore();
      await eventually(() => queue.state != null, 'the queue to be armed');
      final claim = VaultSync(outbox: queue).claimQueue(s);
      await aMoment();
      arming.complete();
      expect(await claim, isFalse);
      await backup;
      await expectSetUp();
    });

    inTurn('the Backup screen’s claim, and a setting, do not wait for the server while a backup sets the queue up', () async {
      await sync.backupAll(s);
      await queue.stop();
      for (final request in [turnOff, 'POST /v1/auth/order-token', mint]) {
        requests.clear();
        final backup = await backupHeldAt(request);
        await sync.claimQueue(s).timeout(const Duration(seconds: 2));
        await sync.setLockedUpload(s, true).timeout(const Duration(seconds: 2));
        expect(held[request]!.isCompleted, isFalse);
        held.remove(request)!.complete();
        await backup;
        await expectSetUp();
        await queue.stop();
      }
    });

    inTurn('stopped while a backup waits for a new login: not set up by it, the old login is turned off by the next', () async {
      for (final claimed in [true, false]) {
        await sync.backupAll(s);
        final old = queue.state!['token'] as String;
        queue.state!['expires'] = DateTime.now().add(const Duration(days: 1)); // to be renewed
        requests.clear();
        final backup = await backupHeldAt(mint);
        await queue.stop(); // the stop code, or "Clear cache"
        if (claimed) {
          expect(await sync.claimQueue(s), isTrue);
          expect(noted(s)['arm'], isNull);
        }
        held.remove(mint)!.complete();
        await backup; // goes through all the same
        expect(queue.state, isNull, reason: 'claimed: $claimed');
        expect(noted(s)['revoke'], isTrue);
        expect(noted(s)['arm'] == null, claimed);
        expect(await valid(old), isTrue);
        await sync.backupAll(s);
        await expectSetUp();
        expect(await valid(old), isFalse, reason: 'claimed: $claimed');
        expect(await valid(queue.state!['token'] as String), isTrue);
      }
    });

    inTurn('locked upload switched off while a backup waits for its login: it stays off, and the next backup turns the login off',
        () async {
      final backup = await backupHeldAt(mint);
      await sync.setLockedUpload(s, false);
      held.remove(mint)!.complete();
      await backup;
      expect(VaultSync.lockedUpload(s), isFalse, reason: 'back on by itself');
      expect(queue.state, isNull);
      expect(requests, isNot(contains(turnOff)));
      await sync.backupAll(s);
      expect(requests, contains(turnOff));
      expect(queue.state!['listen'], isNotNull, reason: 'it still listens for an order');
      expect(queue.state!['token'], '');
      expect(VaultSync.lockedUpload(s), isFalse);
      await expectSetUp();
    });

    inTurn('switched on again while a backup turns the login off: it stays on', () async {
      await sync.setEraseSettings(s, const EraseSettings(notErasable: true));
      await sync.backupAll(s);
      await sync.setLockedUpload(s, false);
      final backup = await backupHeldAt(turnOff);
      await sync.setLockedUpload(s, true);
      held.remove(turnOff)!.complete();
      await backup;
      expect(VaultSync.lockedUpload(s), isTrue);
      await sync.backupAll(s);
      await expectSetUp();
    });

    inTurn('a stop code set, or removed, while a backup waits for a login is the one that counts', () async {
      final first = await backupHeldAt(mint);
      expect(await sync.setStopCode(s, pb('stop-code-77')), isFalse, reason: 'no queue yet');
      held.remove(mint)!.complete();
      await first;
      expect(VaultSync.hasStopCode(s), isTrue);
      expect((await queue.status()).hasStopCode, isTrue);

      queue.state!['expires'] = DateTime.now().add(const Duration(days: 1));
      requests.clear();
      final second = await backupHeldAt(mint);
      await sync.setStopCode(s, null);
      held.remove(mint)!.complete();
      await second;
      expect(VaultSync.hasStopCode(s), isFalse);
      expect((await queue.status()).hasStopCode, isFalse);
      await expectSetUp();
    });

    inTurn('a setting changed as the queue is being armed reaches it: Tor, a stop code, and "off"', () async {
      for (final (what, change, inForce) in <(String, Future<void> Function(), bool Function())>[
        ('Tor', () => sync.setTor(s, true), () => queue.state!['tor'] == true),
        ('a stop code', () => sync.setStopCode(s, pb('stop-code-77')), () => queue.state!['stop'] != null),
        ('off', () => sync.setLockedUpload(s, false), () => queue.state == null),
      ]) {
        final arming = Completer<void>();
        queue.answer = (call) => call == 'arm' ? arming.future : null;
        final backup = sync.backupAll(s)..ignore();
        await eventually(() => queue.state != null, 'the queue to be armed');
        expect(inForce(), isFalse);
        final changed = change();
        await aMoment();
        arming.complete();
        await changed;
        expect(inForce(), isTrue, reason: what);
        await backup;
        expect(inForce(), isTrue, reason: '$what, after the backup');
        // From the start for the next one.
        await sync.setTor(s, false);
        await sync.setStopCode(s, null);
        await queue.stop();
        await sync.claimQueue(s);
      }
      expect(VaultSync.lockedUpload(s), isFalse);
    });

    inTurn('locked while a backup waits for a login: no queue is set up, others get their turn, the next backup turns it off',
        () async {
      // Being locked, but a write still has to end.
      final backup = await backupHeldAt(mint);
      final write = await aLongWrite();
      final locking = vault.lock();
      await eventually(() => s.isClosing, 'the lock to begin');
      queue.asked.clear();
      held.remove(mint)!.complete();
      await eventually(() => queue.asked.contains('status'), 'the backup to come to the queue');
      await aMoment();
      expect(queue.asked, isNot(contains('arm')));
      write.go();
      await write.done;
      await locking;
      await backup.then<void>((_) {}, onError: (Object _) {});
      expect(queue.state, isNull);

      // Locked altogether.
      s = (await vault.unlockWithPin(pb(realPin)))!;
      expect(noted(s)['revoke'], isTrue);
      requests.clear();
      final second = await backupHeldAt(mint);
      expect(requests, contains(turnOff));
      await vault.lock();
      held.remove(mint)!.complete();
      await expectLater(second, throwsA(anything));
      expect(queue.state, isNull);
      s = (await vault.unlockWithPin(pb(realPin)))!;
      expect(await sync.claimQueue(s).timeout(const Duration(seconds: 2)), isFalse);
      expect(noted(s)['revoke'], isTrue);
      requests.clear();
      await sync.backupAll(s);
      expect(requests.where((r) => r == turnOff || r == mint), [turnOff, mint]);
      await expectSetUp();
    });

    inTurn('arming fails: whoever is next gets their turn, and the next backup sets the queue up with another login', () async {
      queue.before = (call) => call == 'arm' ? throw PlatformException(code: 'outbox') : null;
      await expectLater(sync.backupAll(s), throwsA(isA<PlatformException>()));
      expect(await sync.claimQueue(s).timeout(const Duration(seconds: 2)), isFalse);
      queue.before = (_) => null;
      requests.clear();
      await sync.backupAll(s).timeout(const Duration(seconds: 20));
      expect(requests.where((r) => r == turnOff || r == mint), [turnOff, mint]);
      await expectSetUp();
    });

    inTurn('a queue that is still there when a login is turned off is set up anew', () async {
      await sync.backupAll(s);
      queue.state!['expires'] = DateTime.now().add(const Duration(days: 1));
      final arm = queue.state!['arm'], old = queue.state!['token'] as String;
      queue.before = (call) => call == 'arm' ? throw PlatformException(code: 'outbox') : null;
      await expectLater(sync.backupAll(s), throwsA(isA<PlatformException>()));
      queue.before = (_) => null;
      queue.state!['expires'] = DateTime.now().add(const Duration(days: 10)); // nothing else to do about it
      await sync.backupAll(s);
      expect(queue.state!['arm'], arm);
      expect(await valid(old), isFalse);
      expect(await valid(queue.state!['token'] as String), isTrue);
      await expectSetUp();
    });

    inTurn('disconnected while a first backup sets the queue up: none stays, whichever comes first', () async {
      final cfg = s.extras['sync.config'];
      // The backup still waits for its login.
      final backup = await backupHeldAt(mint);
      await sync.disconnect(s);
      held.remove(mint)!.complete();
      await backup.then<void>((_) {}, onError: (Object _) {});
      expect(queue.state, isNull);

      // It has it, and sets the queue up while the server is told.
      await s.putExtra('sync.config', cfg);
      requests.clear();
      final second = await backupHeldAt(mint);
      requests.clear();
      held[turnOff] = Completer();
      final disconnect = sync.disconnect(s);
      await eventually(() => requests.contains(turnOff), turnOff);
      held.remove(mint)!.complete();
      await eventually(() => queue.state != null, 'the queue to be armed');
      held.remove(turnOff)!.complete();
      await disconnect;
      await second.then<void>((_) {}, onError: (Object _) {});
      expect(queue.state, isNull, reason: 'the phone would go on sending to a forgotten account');
      expect(noted(s)['arm'], isNull);
    });

    inTurn('an alarm raised as another is marked as read is there afterwards, and the one read is not', () async {
      await sync.backupAll(s);
      for (final readFirst in [true, false]) {
        await s.putExtra('sync.alarm', [
          {'kind': 'junk', 'n': 1, 'at': DateTime(2026, 12, 1).toIso8601String()},
        ]);
        queue.state!['ignored'] = 'an order, $readFirst'; // raises one at the next claim
        final write = await aLongWrite();
        late Future<void> read, raised;
        if (readFirst) read = sync.dismissAlarm(s, 'junk');
        raised = sync.claimQueue(s);
        await aMoment();
        if (!readFirst) read = sync.dismissAlarm(s, 'junk');
        write.go();
        await Future.wait([write.done, read, raised]);
        expect(VaultSync.alarms(s).map((a) => a.kind), ['order-refused'], reason: 'read first: $readFirst');
        await s.delete('long');
      }
    });

    testWidgets('the Backup screen, drawn all the time during a first backup by hand: the queue is set up', (t) async {
      if (server == null) return markTestSkipped('python sync server not available');
      HttpOverrides.global = null; // the test binding has set its own again
      // For the tearDown: the one here ends on this test's clock, which stands still by then.
      addTearDown(() => vault = newVault());
      t.view.physicalSize = const Size(1080, 9000);
      t.view.devicePixelRatio = 3;
      addTearDown(t.view.reset);
      // Each stop takes a while, and so does each answer to setting it up.
      Future<void> aWhile() => Future<void>.delayed(const Duration(milliseconds: 10));
      queue.before = (call) => call == 'stop' ? aWhile() : null;
      queue.answer = (call) => call == 'arm' ? aWhile() : null;
      const channel = MethodChannel('app.media/sync');
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, queue.onChannel);
      addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
      final unlock = UnlockProvider(
        vaultService: vault,
        authService: AuthService(),
        shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
        afterLock: () async {},
      );
      addTearDown(unlock.dispose);
      await t.pumpWidget(MultiProvider(
        providers: [
          Provider<VaultService>.value(value: vault),
          ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
          ChangeNotifierProvider<VaultProvider>(create: (_) => VaultProvider(vaultService: vault)),
          Provider<AutoBackup>.value(value: auto),
        ],
        child: const MaterialApp(home: BackupScreen()),
      ));
      Future<void> drawnAgain() async {
        t.element(find.byType(BackupScreen)).markNeedsBuild();
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await t.pump(const Duration(milliseconds: 5));
      }

      await drawnAgain();
      expect(find.text(Tx.onButNotSetUpOn), findsOneWidget);
      await t.tap(find.text(Tx.backUpNow));
      for (var i = 0; i < 2000 && sync.status(s).lastBackup == null && find.textContaining('before it finished').evaluate().isEmpty; i++) {
        await drawnAgain();
      }
      for (var i = 0; i < 40; i++) {
        await drawnAgain();
      }
      expect(sync.status(s).lastBackup, isNotNull, reason: 'the backup failed');
      expect(queue.asked.where((c) => c == 'arm').length, 1);
      expect(queue.state, isNotNull);
      expect(noted(s)['arm'], queue.state!['arm']);
      expect(find.text(Tx.onWithNoSignalNewThings), findsOneWidget);

      // Lock, on the test's clock, with the screen gone as in the app.
      await t.pumpWidget(const SizedBox());
      var locked = false;
      vault.lock().then((_) => locked = true);
      for (var i = 0; i < 100 && !locked; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await t.pump();
      }
      expect(locked, isTrue);
      await t.pump(const Duration(minutes: 10));
    });
  });
}
