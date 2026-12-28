// The vault locks while something still runs that closes its screen or
// dialog at the end, or says how it went. It must not close the cover in
// their place, nor leave a message of the vault on it. Tried both ways: the
// app left (the lock takes the vault's screens away, but nothing is drawn in
// the background, so they are still mounted when the work ends), and a
// panic lock on screen (they are gone, and must not be asked for anything).
// (The fetch dialog: release_screens_test.dart.)
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/screens/backup_history_screen.dart';
import 'package:gesture_unlock/screens/backup_screen.dart';
import 'package:gesture_unlock/screens/export_dialog.dart';
import 'package:gesture_unlock/screens/file_viewer_screen.dart';
import 'package:gesture_unlock/screens/note_editor_screen.dart';
import 'package:gesture_unlock/screens/settings_screen.dart';
import 'package:gesture_unlock/screens/storage_screen.dart';
import 'package:gesture_unlock/screens/vault_home_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/export_pin.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/auto_backup.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/text/texts.g.dart';
import 'package:gesture_unlock/theme/ui.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/shells/android_shells.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';

import 'support/away.dart';
import 'support/pins.dart';
import 'support/real_server.dart';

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

/// Imports for real, and answers (or refuses with [refusal]) once [hold] is
/// completed.
class _HeldImports extends VaultProvider {
  final Completer<void> hold;
  final Object? refusal;
  _HeldImports(this.hold, this.refusal, {required super.vaultService});

  @override
  Future<VaultItem> importFile({
    required File sourceFile,
    required String title,
    required ItemKind category,
    required String mimeType,
    bool deleteOriginal = false,
    List<String> tags = const [],
  }) async {
    final item = await super.importFile(sourceFile: sourceFile, title: title, category: category, mimeType: mimeType);
    await hold.future;
    if (refusal != null) throw refusal!;
    return item;
  }
}

/// Answers "exported" once [hold] is completed.
class _HeldExports extends VaultProvider {
  final Completer<void> hold;
  _HeldExports(this.hold, {required super.vaultService});
  @override
  Future<bool> exportFile(VaultItem item, ExportSink sink, ExportLeave leave, {String? location}) async {
    await hold.future;
    return true;
  }
}

class _Picker extends FilePicker {
  final File picked;
  _Picker(this.picked);
  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    dynamic Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async =>
      FilePickerResult([PlatformFile(path: picked.path, name: 'scan.pdf', size: picked.lengthSync())]);
  @override
  Future<bool?> clearTemporaryFiles() async => true;
}

/// Android's installer: the question it shows stays open until [hold] is
/// completed.
class _HeldInstaller implements ShellInstaller {
  final Completer<void> hold;
  final bool allowed;
  _HeldInstaller(this.hold, {required this.allowed});
  @override
  Future<bool> canInstall() async {
    if (!allowed) await hold.future;
    return allowed;
  }

  @override
  Future<void> allowInstalls() async {}
  @override
  Future<String> install(int shell) async {
    await hold.future;
    return 'cancelled';
  }
}

/// A backup with one deleted file, whose work ends once [hold] is completed.
class _HeldSync extends VaultSync {
  final Completer<void> hold;
  _HeldSync(this.hold);
  @override
  Future<List<BackupFileHistory>> history(VaultSession session, {void Function(int, int, String)? onProgress}) async => [
        BackupFileHistory('gone', 'letter.pdf', false, [
          BackupVersionInfo('v1', 'm1', DateTime(2026), DateTime(2026, 2), true, true),
        ]),
      ];
  @override
  Future<String> restoreVersion(VaultSession session, BackupFileHistory file, BackupVersionInfo version) async {
    await hold.future;
    return 'letter.pdf (2026-01-01 00.00)';
  }

  @override
  Future<({int versions, int piecesDeleted})> removeNow(
      VaultSession session, BackupFileHistory file, Uint8List recoverySecret) async {
    await hold.future;
    return (versions: 1, piecesDeleted: 2);
  }
}

void main() {
  group('locked as the app is left:', () => _scenarios(away: true));
  group('locked on screen:', () => _scenarios(away: false));
}

void _scenarios({required bool away}) {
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
  Future<void> show(
    WidgetTester t,
    Widget screen, {
    VaultProvider? provider,
    Future<void> Function(VaultSession)? before,
  }) async {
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
      await before?.call(vault.session!);
    });
    await t.pumpWidget(MultiProvider(
      providers: [
        Provider<VaultService>.value(value: vault),
        ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
        ChangeNotifierProvider<VaultProvider>(create: (_) => provider ?? VaultProvider(vaultService: vault)),
        Provider<AutoBackup>(
          create: (_) => AutoBackup(vaults: vault, sync: VaultSync(outbox: MemoryOutbox())),
          dispose: (_, a) => a.dispose(),
        ),
      ],
      child: RootedApp(vault: vault, home: const CoverHome()),
    ));
    unawaited(pushVaultScreen(screen));
    await settle(t, 10);
  }

  Future<void> lockNow(WidgetTester t) => away ? lockInBackground(t, unlock) : lockOnScreen(t, unlock);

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
    if (away) returnToApp(t);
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
      await lockNow(t);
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
    await lockNow(t);
    copy.complete();
    await settle(t);
    expect(calls, ['create', 'copyOut', 'cancel', 'delete'], reason: 'stopped by the lock, and the copy deleted');
    await backToTheCover(t);
  });

  testWidgets('an export', (t) async {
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
    await lockNow(t);
    hold.complete();
    await settle(t);
    expect(sink.discarded, isTrue, reason: 'stopped by the lock');
    await backToTheCover(t);
  });

  testWidgets('an export that ends with another vault open by then', (t) async {
    // The last step of an export: its document is closed, the vault is done
    // with it, and a lock no longer waits for it.
    final hold = Completer<void>();
    final provider = _HeldExports(hold, vaultService: vault);
    pickExportDestination = (_, _) async => 'content://doc/2';
    await show(
      t,
      Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => exportWithConfirmation(context, vault.session!.entries.single.item),
            child: const Text('go'),
          ),
        ),
      ),
      provider: provider,
      before: (s) => s.createDecoy(pin: pb('groceries')),
    );
    await t.tap(find.text('go'));
    await settle(t);
    await t.tap(find.byKey(const Key('export-confirm')));
    await settle(t);
    await lockNow(t);
    await settle(t); // closed: until then no PIN opens anything
    if (away) returnToApp(t);
    bool? opened;
    unawaited(unlock.verifyPin(pb('groceries')).then((ok) => opened = ok));
    for (var i = 0; i < 500 && opened == null; i++) {
      await settle(t, 1);
    }
    expect(opened, isTrue);
    hold.complete();
    await settle(t);
    expect(vault.isUnlocked, isTrue);
    expect(find.byType(SnackBar), findsNothing, reason: 'one vault says nothing of the other');
    await lockOnScreen(t, unlock);
    await settle(t, 10);
    expectOnlyTheCover();
    await locked(t);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 1));
  });

  /// Keeps the vault's queue busy until [hold] is completed. What is asked
  /// for meanwhile waits behind it, and a lock still carries it out.
  void keepBusy(Completer<void> hold) {
    vault.session!
        .importStream(
          1,
          VaultItem(
            id: 'held',
            title: 'held',
            category: ItemKind.document,
            mimeType: 'application/pdf',
            fileSizeBytes: 1,
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
          (_) async {
            await hold.future;
            return Uint8List(1);
          },
        )
        .ignore();
  }

  /// Locks, lets the work end, and comes back.
  Future<void> lockThenFinish(WidgetTester t, Completer<void> hold) async {
    await settle(t, 5);
    await lockNow(t);
    hold.complete();
    await settle(t);
    await backToTheCover(t);
  }

  Future<void> holdToConfirm(WidgetTester t) async {
    await t.pumpAndSettle();
    final g = await t.startGesture(t.getCenter(find.byType(UiHoldButton)));
    await t.pump(const Duration(milliseconds: 150)); // on a sheet that can be dragged, a press counts after 100 ms
    await t.pump(const Duration(milliseconds: 1300));
    await g.up();
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(find.byType(UiHoldButton), findsNothing, reason: 'confirmed');
  }

  /// The items of the vault now, opened again.
  Future<List<VaultItem>> items(WidgetTester t) async {
    List<VaultItem>? found;
    unawaited(vault.unlockWithPin(pb(realPin)).then((s) => found = [for (final e in s!.entries) e.item]));
    for (var i = 0; i < 500 && found == null; i++) {
      await settle(t, 1);
    }
    await locked(t);
    return found!;
  }

  testWidgets('the file viewer: shredding the file shown', (t) async {
    late VaultItem item;
    await show(t, Builder(builder: (_) => FileViewerScreen(item: item)), before: (s) async => item = s.entries.single.item);
    final hold = Completer<void>();
    keepBusy(hold);
    await t.tap(find.byTooltip(Tx.shred));
    await holdToConfirm(t);
    await lockThenFinish(t, hold);
    expect((await items(t)).map((i) => i.id), isNot(contains('f')), reason: 'it was carried out');
  });

  testWidgets('the note editor: save and close', (t) async {
    await show(t, const NoteEditorScreen(category: ItemKind.note));
    final hold = Completer<void>();
    keepBusy(hold);
    await t.enterText(find.byType(TextField).first, 'Groceries');
    await t.tap(find.byTooltip('Save'));
    await lockThenFinish(t, hold);
    expect((await items(t)).map((i) => i.title), contains('Groceries'), reason: 'it was carried out');
  });

  testWidgets('a text file: the edited text saved', (t) async {
    late VaultItem item;
    await show(t, Builder(builder: (_) => FileViewerScreen(item: item)), before: (s) async {
      item = (await s.importBytes(Uint8List.fromList(utf8.encode('one')), VaultItem(
        id: 't',
        title: 'plan.txt',
        category: ItemKind.document,
        mimeType: 'text/plain',
        fileSizeBytes: 3,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      ))).item;
    });
    t.view.physicalSize = const Size(1800, 9000); // the test font is wider than the app's
    await settle(t);
    await t.tap(find.text('Edit'));
    await t.pump();
    await t.enterText(find.byType(TextField).first, 'one two');
    await t.pump();
    final hold = Completer<void>();
    keepBusy(hold);
    await t.tap(find.text('Save'));
    await lockThenFinish(t, hold);
    expect((await items(t)).firstWhere((i) => i.id == 't').fileSizeBytes, 7, reason: 'it was carried out');
  });

  testWidgets('home: a file shredded from the list', (t) async {
    await show(t, const VaultHomeScreen());
    await t.tap(find.byTooltip('More'));
    await t.pumpAndSettle();
    final hold = Completer<void>();
    keepBusy(hold);
    await t.tap(find.text(Tx.shred));
    await holdToConfirm(t);
    await lockThenFinish(t, hold);
    expect((await items(t)).map((i) => i.id), isNot(contains('f')), reason: 'it was carried out');
  });

  for (final (name, refusal) in [('done', null), ('refused: no room in the pieces', const NeedsMoreShellsException(1))]) {
    testWidgets('home: an import, $name', (t) async {
      final hold = Completer<void>();
      final picked = File('${tmp.path}/scan.pdf')..writeAsBytesSync(Uint8List(500));
      FilePicker.platform = _Picker(picked);
      await show(t, const VaultHomeScreen(), provider: _HeldImports(hold, refusal, vaultService: vault));
      await t.tap(find.text('Add'));
      await t.pumpAndSettle();
      await t.tap(find.text('Any other file'));
      await settle(t, 30);
      expect(vault.session!.entries, hasLength(2), reason: 'imported, and not yet answered');
      await lockThenFinish(t, hold);
    });
  }

  for (final remove in [false, true]) {
    testWidgets('version history: ${remove ? 'a file removed from the server' : 'a version restored'}', (t) async {
      final hold = Completer<void>();
      await show(t, BackupHistoryScreen(sync: _HeldSync(hold)));
      await t.tap(find.byKey(const Key('history-gone')));
      await t.pumpAndSettle();
      if (remove) {
        await t.tap(find.byKey(const Key('remove-now-gone')));
        await t.pumpAndSettle();
        await t.tap(find.byKey(const Key('remove-now-go')));
        await t.pumpAndSettle();
        await t.enterText(find.byKey(const Key('recovery-input')), VaultSync.formatRecoverySecret(VaultSync.newRecoverySecret()));
        await t.tap(find.byKey(const Key('recovery-ok')));
      } else {
        await t.tap(find.byKey(const Key('restore-version-gone-0')));
      }
      await lockThenFinish(t, hold);
    });
  }

  for (final allowed in [true, false]) {
    testWidgets('storage pieces: ${allowed ? 'an install cancelled' : 'installing not allowed'}', (t) async {
      final hold = Completer<void>();
      await show(t, StorageScreen(installer: _HeldInstaller(hold, allowed: allowed)));
      await t.tap(find.byKey(const Key('storage-add')));
      await settle(t);
      await ownPin(t);
      await lockThenFinish(t, hold);
    });
  }

  group('against the real server:', () {
    RealServer? server;
    setUpAll(() async {
      HttpOverrides.global = null;
      server = await RealServer.start();
    });
    tearDownAll(() async => server?.stop());

    testWidgets('starting over: the recovery code is not asked for on the cover', (t) async {
      if (server == null) return markTestSkipped('python sync server not available');
      final hold = Completer<void>();
      late HeldServerFront front;
      await show(t, const BackupScreen(), before: (s) async {
        front = await HeldServerFront.start(server!.url);
        await VaultSync(outbox: MemoryOutbox())
            .connect(s, server: front.url.toString(), recoverySecret: VaultSync.newRecoverySecret());
        front.hold = hold;
      });
      await t.tap(find.byKey(const Key('start-over')));
      await settle(t);
      await ownPin(t);
      for (var i = 0; i < 200 && front.waiting == 0; i++) {
        await settle(t, 1);
      }
      expect(front.waiting, greaterThan(0), reason: 'it asks the server for the phones first');
      await lockThenFinish(t, hold);
      await t.runAsync(front.stop);
    });

    for (final ending in ['right', 'wrong', 'no answer']) {
      testWidgets(ending, (t) async {
        if (server == null) return markTestSkipped('python sync server not available');
        HttpOverrides.global = null;
        final hold = Completer<void>();
        final code = VaultSync.newRecoverySecret();
        late HeldServerFront front;
        await show(t, const VaultHomeScreen(), before: (s) async {
          front = await HeldServerFront.start(server!.url);
          await VaultSync(outbox: MemoryOutbox()).connect(s, server: front.url.toString(), recoverySecret: code);
          // As a backup set up before the phone kept the code's public key.
          await s.putExtra('sync.config', Map<String, dynamic>.from(s.extras['sync.config'] as Map)..remove('rpk'));
          front.hold = hold;
        });
        await t.tap(find.text(Tx.typeTheRecoveryCode));
        await t.pumpAndSettle();
        final typed = ending == 'wrong' ? VaultSync.newRecoverySecret() : code;
        await t.enterText(find.byKey(const Key('recovery-input')), VaultSync.formatRecoverySecret(typed));
        await t.tap(find.byKey(const Key('recovery-ok')));
        for (var i = 0; i < 200 && front.waiting == 0; i++) {
          await settle(t, 1);
        }
        expect(front.waiting, 1, reason: 'the server was asked, and has not answered');
        front.answers = ending != 'no answer';
        await lockThenFinish(t, hold);
        await t.runAsync(front.stop);
      });
    }
  });
}
