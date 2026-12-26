// The vault made at setup locks before a restore or a move in has ended.
// What comes at the end (questions about the backup, the vault's own
// screen) is not shown then: the app goes to its cover, as at any lock.
// Here the setup screen is the app's first screen, so a lock does not take
// it off the navigator.
//
// And the app is left while the vault is still being made: the work ends,
// then the vault locks at once, as an open vault does whenever the app is
// left. A restore goes on until it has ended, whenever the app is left;
// only a panic lock stops it. (The restores inside a vault:
// restore_goes_on_test.dart.)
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
import 'package:gesture_unlock/main.dart' show AppLifecycleScope;
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/models/vault_state.dart';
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
import 'package:gesture_unlock/vault/shells/piece_io.dart';
import 'package:gesture_unlock/vault/shells/piece_sizes.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';

import 'support/away.dart';
import 'support/pins.dart';
import 'support/real_server.dart';

const oldPin = '48291357', newPin = '59302468';

// When the app is left during a restore.
const making = 'the vault is made', recording = 'that is recorded', coming = 'the files come back';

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

/// A keystore that answers only once [hold] is completed: the rollback
/// guard (the end of an unlock, with the vault already open), or with
/// [forPins] what makes a PIN's key (the vault is still being made).
class _HeldBinding extends FixedDeviceBinding {
  Completer<void>? hold;
  bool forPins = false;
  int waiting = 0;
  _HeldBinding(super.key);
  @override
  Future<Uint8List> bind(Uint8List input) async {
    final h = hold;
    if (h != null && (utf8.decode(input, allowMalformed: true) != 'sv/rollback-state-key') == forPins) {
      waiting++;
      await h.future;
    }
    return super.bind(input);
  }
}

/// Records an unlock (here: that setup is complete) once [hold] is completed.
class _HeldAuth extends AuthService {
  Completer<void>? hold;
  int waiting = 0;
  @override
  Future<void> recordSuccess() async {
    if (hold != null) {
      waiting++;
      await hold!.future;
    }
    await super.recordSuccess();
  }
}

void main() {
  late Directory tmp;
  late VaultService old, vault;
  late _HeldBinding keystore;
  late _HeldAuth auth;
  late UnlockProvider unlock;
  late int processEnds;
  const copyChannel = MethodChannel('app.media/copy');

  /// The old phone and the new one. [oldPieces], [newPieces]: vaults spread
  /// over storage pieces, 2 MB each at most.
  void makePhones({ShellHost? oldPieces, ShellHost? newPieces}) {
    VaultCrypto crypto(DeviceBinding b, ShellHost? pieces) => pieces == null
        ? VaultCrypto(binding: b, pinParams: KdfParams.testing, growChunks: 8)
        : VaultCrypto(
            binding: b,
            pinParams: KdfParams.testing,
            growChunks: 4,
            shells: pieces,
            pieceSizes: PieceSizes(capBytes: 2 * 1024 * 1024),
          );
    Directory dir(String n) => Directory('${tmp.path}/$n')..createSync();
    final from = dir('old'), to = dir('new');
    old = VaultService(
        crypto: crypto(FixedDeviceBinding(Uint8List(32)..fillRange(0, 32, 1)), oldPieces), storageDir: () async => from);
    keystore = _HeldBinding(Uint8List(32)..fillRange(0, 32, 2));
    vault = _SmallVaults(crypto: crypto(keystore, newPieces), storageDir: () async => to);
    processEnds = 0;
    unlock = UnlockProvider(
      vaultService: vault,
      authService: auth = _HeldAuth(),
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
      afterLock: () async => processEnds++,
    );
  }

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('lock_at_setup');
    makePhones();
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
      child: AppLifecycleScope(child: RootedApp(vault: vault, home: const SetupScreen(), cover: true)),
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

  /// Types the new PIN twice, which starts the work.
  Future<void> submitPin(WidgetTester t) async {
    for (var i = 0; i < 2; i++) {
      await typePin(t, newPin);
      await t.tap(find.byKey(const Key('setup-submit')));
      await t.pump();
    }
  }

  /// The work has ended with the app left: the vault has locked, the user
  /// finds the cover, and the PIN opens a whole vault.
  Future<void> endedLocked(WidgetTester t, {String? file}) async {
    await until(t, () => !vault.isUnlocked, 'the app was left: no vault stays open');
    await settle(t, 40);
    expect(vault.isUnlocked, isFalse);
    expect(unlock.state, AccessState.locked);
    expect(processEnds, 1, reason: 'as after every lock of an open vault');
    await nothingOpens(t, away: true);
    returnToApp(t);
    await expectTheCover(t);
    await locked(t);
    List<String>? titles;
    unawaited(vault.unlockWithPin(pb(newPin)).then((s) => titles = [for (final e in s!.entries) e.item.title]));
    await until(t, () => titles != null, 'the PIN opens it');
    expect(titles, file == null ? isEmpty : contains(file));
    await locked(t);
  }

  /// The work has ended with the app on screen: the vault is open.
  Future<void> endedOpen(WidgetTester t) async {
    await until(t, () => find.byType(VaultHomeScreen).evaluate().isNotEmpty, 'the vault opens');
    await t.pump(const Duration(seconds: 1));
    expect(vault.isUnlocked, isTrue);
    expect(unlock.state, AccessState.open);
    expect(processEnds, 0);
    unlock.lockVault();
    await locked(t);
  }

  group('a restore,', () {
    RealServer? server;
    setUpAll(() async {
      HttpOverrides.global = null;
      server = await RealServer.start();
    });
    tearDownAll(() async => server?.stop());

    /// Restores through the setup screen. The server answers what [holds]
    /// picks once [hold] is completed.
    Future<HeldServerFront> startRestore(WidgetTester t, bool Function(HttpRequest) holds, Completer<void> hold) async {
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
      await submitPin(t);
      return front;
    }

    /// The same, until the server is asked for that.
    Future<HeldServerFront> restoreUntil(WidgetTester t, bool Function(HttpRequest) holds, Completer<void> hold) async {
      final front = await startRestore(t, holds, hold);
      await until(t, () => front.waiting > 0, 'the server is asked');
      return front;
    }

    Future<void> lockNow(WidgetTester t, {required bool away}) async {
      if (away) {
        leaveApp(t);
        await t.pump();
        expect(vault.isUnlocked, isFalse, reason: 'the files are back: leaving the app locks again');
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

    /// The app is left at [when]; the restore goes on, until it asks for
    /// the files, which come once [hold] is completed.
    Future<HeldServerFront> leftWhile(WidgetTester t, String when, Completer<void> hold) async {
      final before = Completer<void>();
      if (when == making) {
        keystore
          ..hold = before
          ..forPins = true;
      } else if (when == recording) {
        auth.hold = before;
      }
      final front = await startRestore(t, files, hold);
      await until(t, () => switch (when) {
            making => keystore.waiting > 0,
            recording => auth.waiting > 0,
            _ => front.waiting > 0,
          }, when);
      leaveApp(t);
      await t.pump();
      before.complete();
      await until(t, () => front.waiting > 0, 'the restore goes on');
      await settle(t, 5);
      expect(vault.isUnlocked, isTrue, reason: 'a lock would cut it off');
      expect(vault.session!.entries, isEmpty, reason: 'nothing is back yet');
      return front;
    }

    for (final when in [making, recording, coming]) {
      for (final answers in [true, false]) {
        testWidgets('the app left while $when: it ${answers ? 'ends' : 'fails'}, then the vault locks', (t) async {
          if (server == null) return markTestSkipped('python sync server not available');
          final hold = Completer<void>();
          final front = await leftWhile(t, when, hold);
          front.answers = answers;
          hold.complete();
          for (var i = 0; i < 500 && vault.isBusy; i++) {
            await settle(t, 1);
            if (!answers) await t.pump(const Duration(seconds: 1)); // it tries again for a while
          }
          await settle(t, 2);
          expect(vault.isUnlocked, isFalse, reason: 'locked at once, not by the inactivity timer');
          await endedLocked(t, file: answers ? 'report.pdf' : null);
          await t.runAsync(front.stop);
        });
      }

      testWidgets('the app left while $when, and back before it has ended: the cover, and the PIN opens the vault', (t) async {
        if (server == null) return markTestSkipped('python sync server not available');
        final hold = Completer<void>();
        final front = await leftWhile(t, when, hold);
        returnToApp(t);
        await settle(t, 5);
        expect(vault.isUnlocked, isTrue, reason: 'coming back is not leaving: the restore is not cut off');
        expect(unlock.isCovered, isTrue);
        expect(unlock.state, AccessState.locked);
        expect(find.byType(GalleryHomeScreen), findsOneWidget);
        expect(find.byType(SetupScreen), findsNothing);
        unawaited(unlock.verifyPin(pb(newPin)));
        await until(t, () => find.byType(SetupScreen).evaluate().isNotEmpty, 'the PIN takes the cover away');
        expect(find.byType(GalleryHomeScreen), findsNothing);
        hold.complete();
        await until(t, () => find.byKey(const Key('phones-later')).evaluate().isNotEmpty, 'asked about the old phone');
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('phones-later')));
        await endedOpen(t);
        await t.runAsync(front.stop);
      });
    }

    testWidgets('back while $coming: nothing is left, and the app is not closed', (t) async {
      if (server == null) return markTestSkipped('python sync server not available');
      final closed = <String>[];
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (c) async {
        if (c.method == 'SystemNavigator.pop') closed.add(c.method);
        return null;
      });
      addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      final hold = Completer<void>();
      final front = await restoreUntil(t, files, hold);
      await t.binding.handlePopRoute();
      await settle(t, 5);
      expect(find.byType(SetupScreen), findsOneWidget);
      expect(closed, isEmpty, reason: 'the restore would end with the app');
      hold.complete();
      await until(t, () => find.byKey(const Key('phones-later')).evaluate().isNotEmpty, 'asked about the old phone');
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('phones-later')));
      await endedOpen(t);
      await t.runAsync(front.stop);
    });

    for (final leftBefore in [false, true]) {
      testWidgets('a panic lock while $coming${leftBefore ? ', the app left and back before' : ''}: it stops', (t) async {
        if (server == null) return markTestSkipped('python sync server not available');
        final hold = Completer<void>();
        final front = await (leftBefore ? leftWhile(t, coming, hold) : restoreUntil(t, files, hold));
        if (leftBefore) {
          returnToApp(t);
          await settle(t, 5);
        }
        await lockNow(t, away: false);
        expect(vault.isUnlocked, isFalse, reason: 'at once');
        hold.complete();
        await endsAtTheCover(t, front, away: false);
        List<Object>? back;
        unawaited(vault.unlockWithPin(pb(newPin)).then((s) => back = List.of(s!.entries)));
        await until(t, () => back != null, 'the PIN opens it');
        expect(back, isEmpty, reason: 'the restore was stopped');
        await locked(t);
      });
    }
  });

  group('a new vault,', () {
    for (final back in [false, true]) {
      testWidgets('the app left while it is made${back ? ', and back before that has ended: it opens' : ': it is made, then locks'}', (t) async {
        await firstRun(t);
        final making = keystore.hold = Completer<void>();
        keystore.forPins = true;
        await submitPin(t);
        await until(t, () => keystore.waiting > 0, 'the vault is being made');
        leaveApp(t);
        await t.pump();
        if (back) returnToApp(t);
        making.complete();
        back ? await endedOpen(t) : await endedLocked(t);
      });
    }

    testWidgets('open, and back from a picker that answered before the app was back: it stays open', (t) async {
      await firstRun(t);
      await submitPin(t);
      await until(t, () => find.byType(VaultHomeScreen).evaluate().isNotEmpty, 'the vault opens');
      final answer = Completer<void>();
      unawaited(unlock.withoutAutoLock(() => answer.future));
      leaveApp(t);
      await t.pump();
      expect(vault.isUnlocked, isTrue);
      answer.complete(); // as Android does: onActivityResult, then onResume
      await t.pump();
      returnToApp(t);
      await endedOpen(t);
    });

    test('a screen of the system that the app opened itself does not count as leaving', () async {
      final answer = Completer<void>();
      final picker = unlock.withoutAutoLock(() => answer.future);
      unlock.onAppPaused();
      await vault.create(pin: pb(newPin));
      await unlock.onSetupComplete();
      expect(vault.isUnlocked, isTrue);
      expect(unlock.state, AccessState.open);
      answer.complete();
      await picker;
      unlock.onAppResumed();
      expect(vault.isUnlocked, isTrue);
      await vault.lock();
    });
  });

  group('a move in,', () {
    /// Android's document picker and copier. [parts]: what the picker gives,
    /// one after the other. Each is asked first ([onPick], [onCopy]).
    void picker(List<File> parts, {Future<void> Function(int k)? onPick, Future<void> Function(int k)? onCopy}) {
      var picked = 0, copied = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(copyChannel, (c) async {
        switch (c.method) {
          case 'open':
            final k = picked++;
            await onPick?.call(k);
            return 'content://doc/$k';
          case 'copyIn':
            final k = copied++;
            await onCopy?.call(k);
            parts[k].copySync(c.arguments['path'] as String);
            return true;
          case 'progress':
            return {'done': 0, 'total': 0};
        }
        return null;
      });
    }

    /// Up to the new PIN typed, with the file (or its first part) and its
    /// code given.
    Future<void> upToThePin(WidgetTester t, Uint8List code) async {
      await firstRun(t);
      await t.tap(find.byKey(const Key('setup-move-in')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('move-in-pick')));
      await settle(t);
      await t.enterText(find.byKey(const Key('move-in-code')), VaultMover.formatCode(code));
      await t.tap(find.byKey(const Key('move-in-code-ok')));
      await settle(t);
      await typePin(t, newPin);
    }

    /// The old phone's vault as one file.
    Future<Uint8List> oneFile(WidgetTester t) async {
      late Uint8List code;
      final copy = File('${tmp.path}/trim-projects.bak');
      await t.runAsync(() async {
        final s = await oldVault();
        code = await s.exportForTransfer((offset, slot) async {
          final bytes = await (await old.containerFile()).readAsBytes();
          bytes.setRange(offset, offset + slot.length, slot);
          await copy.writeAsBytes(bytes);
        });
        await old.lock();
      });
      picker([copy]);
      return code;
    }

    /// The old phone's vault spread over storage pieces, as several files.
    Future<(List<File>, Uint8List)> inParts(WidgetTester t) async {
      final files = <int, File>{};
      late Uint8List code;
      unlock.dispose();
      await t.runAsync(() async {
        final from = FolderShellHost(Directory('${tmp.path}/old-pieces')), to = FolderShellHost(Directory('${tmp.path}/new-pieces'));
        makePhones(oldPieces: from, newPieces: to);
        final s = await old.create(pin: pb(oldPin), initialChunks: 2);
        for (var i = 0; i < 6; i++) {
          from.install(i);
          to.install(i);
        }
        await s.attachShells([0, 1, 2, 3, 4, 5]);
        for (var i = 0; i < 5; i++) {
          await s.importBytes(Uint8List(700000 + i), VaultItem(
            id: 'f$i',
            title: 'report$i.pdf',
            category: ItemKind.document,
            mimeType: 'application/pdf',
            fileSizeBytes: 700000 + i,
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ));
        }
        code = await s.exportPartsForTransfer((k, n) async => _FileSink(files[k] = File('${tmp.path}/part$k')));
        await old.lock();
      });
      expect(files.length, greaterThan(2));
      return ([for (var k = 0; k < files.length; k++) files[k]!], code);
    }

    /// Asked for part [k]: goes to the picker for it.
    Future<void> choosePart(WidgetTester t, int k, int n) async {
      await until(t, () => find.text('File ${k + 1} of $n').evaluate().isNotEmpty, 'asked for part ${k + 1}');
      await t.pump(const Duration(seconds: 1));
      await t.tap(find.byKey(const Key('move-in-part-pick')));
      await t.pump();
    }

    testWidgets('locked as the app is left while the moved vault opens', (t) async {
      final code = await oneFile(t);
      await upToThePin(t, code);
      final hold = keystore.hold = Completer<void>();
      await t.tap(find.byKey(const Key('move-in-finish')));
      await until(t, () => keystore.waiting > 0, 'the vault is open, and compared with the rollback record');
      expect(vault.isUnlocked, isTrue);

      leaveApp(t);
      await t.pump();
      await settle(t, 5);
      hold.complete();
      await endedLocked(t, file: 'report.pdf');
    });

    for (final back in [false, true]) {
      testWidgets('the app left while it is made${back ? ', and back before that has ended: it opens' : ': it ends, then the vault locks'}', (t) async {
        final code = await oneFile(t);
        await upToThePin(t, code);
        final making = keystore.hold = Completer<void>();
        keystore.forPins = true;
        await t.tap(find.byKey(const Key('move-in-finish')));
        await until(t, () => keystore.waiting > 0, 'the vault is being made');
        leaveApp(t);
        await t.pump();
        if (back) returnToApp(t);
        making.complete();
        back ? await endedOpen(t) : await endedLocked(t, file: 'report.pdf');
      });
    }

    testWidgets('in parts, the app left while the last one is copied: it ends, then the vault locks', (t) async {
      final (parts, code) = await inParts(t);
      final n = parts.length;
      final hold = Completer<void>();
      var copying = false;
      picker(parts, onCopy: (k) async {
        if (k < n - 1) return;
        copying = true;
        await hold.future;
      });
      await upToThePin(t, code);
      await t.tap(find.byKey(const Key('move-in-finish')));
      for (var k = 1; k < n; k++) {
        await choosePart(t, k, n);
      }
      await until(t, () => copying, 'the last part is being copied');
      leaveApp(t);
      await t.pump();
      hold.complete();
      await endedLocked(t, file: 'report4.pdf');
    });

    testWidgets('in parts, the app in the background only for the picker: the vault opens', (t) async {
      final (parts, code) = await inParts(t);
      final n = parts.length;
      Completer<void>? picking;
      picker(parts, onPick: (k) => k == 0 ? Future.value() : (picking = Completer<void>()).future);
      await upToThePin(t, code);
      await t.tap(find.byKey(const Key('move-in-finish')));
      // Setting the PIN takes a while on a phone: frames are drawn meanwhile.
      final making = keystore.hold = Completer<void>();
      keystore.forPins = true;
      for (var k = 1; k < n; k++) {
        await choosePart(t, k, n);
        await until(t, () => picking != null, 'the picker is up');
        leaveApp(t);
        await t.pump();
        picking!.complete(); // Android gives the answer before the app is back
        picking = null;
        await t.pump();
        returnToApp(t);
      }
      await until(t, () => keystore.waiting > 0, 'all parts are in');
      await t.pump();
      making.complete();
      await endedOpen(t);
    });
  });
}

/// A part written to a file, as the phone writes one to a picked document.
class _FileSink implements MovePartSink {
  final File file;
  final RandomAccessFile _raf;
  _FileSink(this.file) : _raf = file.openSync(mode: FileMode.write);

  @override
  Future<void> write(Uint8List bytes) async => _raf.writeFromSync(bytes);
  @override
  Future<void> close() async => _raf.closeSync();
  @override
  Future<void> discard() async {
    _raf.closeSync();
    file.deleteSync();
  }
}
