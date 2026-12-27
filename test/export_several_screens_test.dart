// Exporting on screen: selecting several items in the vault, what is asked
// and said, the PIN for those who want it asked (one file or several), and a
// lock at each step: nothing of it may stay on the cover, nor any unfinished
// copy in the folder.
// (The export itself: export_several_test.dart.)
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/models/vault_state.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/screens/export_dialog.dart';
import 'package:gesture_unlock/screens/export_log_screen.dart';
import 'package:gesture_unlock/screens/export_several.dart';
import 'package:gesture_unlock/screens/fetch_dialog.dart';
import 'package:gesture_unlock/screens/file_viewer_screen.dart';
import 'package:gesture_unlock/screens/settings_screen.dart';
import 'package:gesture_unlock/screens/vault_home_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/export_pin.dart';
import 'package:gesture_unlock/services/export_store.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/auto_backup.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/text/texts.g.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/vault/vault_index.dart';
import 'package:provider/provider.dart';

import 'support/away.dart';
import 'support/disk_folder.dart';
import 'support/pins.dart';

const realPin = '48291357';

Uint8List bytes(int n, int seed) => Uint8List.fromList(List.generate(n, (i) => (i * 31 + seed) & 0xff));

void main() {
  late Directory tmp;
  late DiskFolder folder;
  late VaultService vault;
  late UnlockProvider unlock;
  late int picked;

  /// Every vibration the lock asks for.
  final felt = <String>[];
  final defaultPick = pickExportFolder;
  final defaultFetch = fetchOriginal;
  final defaultPlace = pickExportDestination;
  final defaultSink = exportSinkFor;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('export_screens');
    folder = DiskFolder(await Directory('${tmp.path}/out').create());
    picked = 0;
    pickExportFolder = () async {
      picked++;
      return folder;
    };
    pickExportDestination = (name, _) async {
      picked++;
      return '${folder.location}/$name';
    };
    exportSinkFor = (place) => FileExportSink(File(place));
    vault = VaultService(
      crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
    );
    unlock = UnlockProvider(
      vaultService: vault,
      authService: AuthService(),
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
      afterLock: () async {},
      vibrate: (pattern) => felt.add('$pattern'),
    );
  });

  tearDown(() async {
    pickExportFolder = defaultPick;
    fetchOriginal = defaultFetch;
    pickExportDestination = defaultPlace;
    exportSinkFor = defaultSink;
    unlock.dispose();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {} // Windows may still hold the vault file for a moment
  });

  Future<void> settle(WidgetTester t, [int rounds = 15]) async {
    for (var i = 0; i < rounds; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 20));
    }
  }

  /// Waits, on both clocks, until [ready].
  Future<void> until(WidgetTester t, bool Function() ready, String what) async {
    for (var i = 0; i < 400 && !ready(); i++) {
      await settle(t, 1);
    }
    expect(ready(), isTrue, reason: what);
  }

  VaultItem item(String id, String title, int size, {String? content}) => VaultItem(
        id: id,
        title: title,
        category: content == null ? ItemKind.document : ItemKind.note,
        mimeType: content == null ? 'application/pdf' : 'text/plain',
        content: content,
        fileSizeBytes: size,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      );

  final data = {'a': bytes(200000, 1), 'b': bytes(90000, 2), 'r': bytes(50000, 3)};

  /// The vault's list over the cover: a.pdf and b.pdf, a note, and r.pdf,
  /// of which only the backup has the full size.
  Future<void> home(WidgetTester t, {bool pin = false}) async {
    t.view.physicalSize = const Size(1080, 4800);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    await t.runAsync(() async {
      final s = await vault.create(pin: pb(realPin), initialChunks: 24);
      for (final MapEntry(:key, :value) in data.entries) {
        await s.importBytes(value, item(key, '$key.pdf', value.length));
      }
      await s.upsertItem(item('n', 'shopping', 4, content: 'milk'));
      final macKey = bytes(32, 9);
      final mac = await Hmac.sha256().calculateMac(data['r']!, secretKey: SecretKeyData(macKey));
      await s.release(
        'r',
        ReleasedRecord(
          manifestId: 'm',
          version: 'v',
          mac: mac.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
          size: data['r']!.length,
        ),
        macKey: macKey,
      );
      if (pin) await ExportPin.setAsks(s, true);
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
        Provider<AutoBackup>(
          create: (_) => AutoBackup(vaults: vault, sync: VaultSync(outbox: MemoryOutbox())),
          dispose: (_, a) => a.dispose(),
        ),
      ],
      child: RootedApp(vault: vault, home: const CoverHome()),
    ));
    unawaited(pushVaultScreen(const VaultHomeScreen()));
    await settle(t);
  }

  Finder key(String k) => find.byKey(Key(k));

  Future<void> select(WidgetTester t, List<String> titles) async {
    await t.longPress(find.text(titles.first));
    await settle(t, 3);
    for (final title in titles.skip(1)) {
      await t.tap(find.text(title));
      await settle(t, 3);
    }
  }

  Future<void> go(WidgetTester t) async {
    await t.tap(key('export-selected'));
    await settle(t, 5);
    await t.tap(key('export-several-go'));
    await settle(t, 5);
  }

  /// As [go], with the switch on that asks for the PIN.
  Future<void> toThePin(WidgetTester t) async {
    await t.runAsync(() => ExportPin.setAsks(vault.session!, true));
    await go(t);
    expect(key('confirm-pin-ok'), findsOneWidget, reason: 'the PIN is asked for');
  }

  Future<void> ownPin(WidgetTester t, [String pin = realPin]) async {
    await typePin(t, pin);
    await t.tap(key('confirm-pin-ok'));
  }

  List<String> listed() => [for (final r in ExportLog.records(vault.session!)) r.title]..sort();

  /// Closes the vault and the app; what a lock still has to do runs on the
  /// test's clock.
  Future<void> done(WidgetTester t) async {
    var closed = false;
    unawaited(vault.lock().then((_) => closed = true));
    await until(t, () => closed, 'the vault locked');
    await t.pump(const Duration(seconds: 2)); // the screen protection's own timer
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 1));
  }

  testWidgets('selecting: a long press or the menu starts it, a tap adds and removes, Back ends it', (t) async {
    await home(t);
    await t.longPress(find.text('a.pdf'));
    await settle(t, 3);
    expect(find.text('1 selected'), findsOneWidget);
    expect(key('selected-a'), findsOneWidget);
    expect(key('unselected-b'), findsOneWidget);
    expect(find.byType(FloatingActionButton), findsNothing);
    expect(find.byTooltip(Tx.panicLock), findsOneWidget, reason: 'the way out stays');

    await t.tap(find.text('b.pdf'));
    await settle(t, 3);
    expect(find.text('2 selected'), findsOneWidget);
    await t.tap(find.text('a.pdf'));
    await t.tap(find.text('b.pdf'));
    await settle(t, 3);
    expect(find.text('0 selected'), findsOneWidget);
    expect(t.widget<IconButton>(key('export-selected')).onPressed, isNull);

    await t.tap(key('select-all'));
    await settle(t, 3);
    expect(find.text('4 selected'), findsOneWidget);

    await t.binding.handlePopRoute();
    await settle(t);
    expect(key('selecting'), findsNothing);
    expect(find.byType(VaultHomeScreen), findsOneWidget, reason: 'only the selecting ended');

    await t.tap(find.byIcon(Icons.more_horiz_rounded).first);
    await settle(t);
    await t.tap(find.text(Tx.selectForExport));
    await settle(t);
    expect(find.text('1 selected'), findsOneWidget);
    await done(t);
  });

  testWidgets('says what an export is, asks for no PIN, and writes the copies as stored', (t) async {
    await home(t);
    await t.longPress(find.text('a.pdf'));
    await settle(t, 3);
    await t.tap(key('select-all'));
    await settle(t, 3);
    await t.tap(key('export-selected'));
    await settle(t, 5);
    expect(find.text(Tx.exportSeveralWhatXX('2 items', '283 KB')), findsOneWidget, reason: 'the note and the item in the backup are not in it');
    expect(find.text(Tx.exportSeveralNotesX(1)), findsOneWidget);
    expect(t.widget<SwitchListTile>(key('export-several-fetch')).value, isFalse, reason: 'nothing goes over the network unasked');
    expect(picked, 0, reason: 'nothing is picked before the yes');
    await t.tap(key('export-several-go'));
    await until(t, () => key('export-several-report').evaluate().isNotEmpty, 'it finished');
    expect(picked, 1);
    expect(find.text(Tx.exportSeveralAllX('2 items')), findsOneWidget);
    expect(folder.files, {'a.pdf': data['a'], 'b.pdf': data['b']});
    expect(listed(), ['a.pdf', 'b.pdf']);
    await t.tap(key('export-several-close'));
    await settle(t);
    expect(key('selecting'), findsNothing, reason: 'done with');
    await done(t);
  });

  testWidgets('no folder chosen: nothing is written', (t) async {
    pickExportFolder = () async => null;
    await home(t);
    await select(t, ['a.pdf']);
    await go(t);
    await settle(t);
    expect(key('export-several-dialog'), findsNothing);
    expect(listed(), isEmpty);
    await done(t);
  });

  testWidgets('an item only in the backup is fetched first if asked for; one that can\'t be is named', (t) async {
    var online = false;
    fetchOriginal = (s, id, {onProgress, stop}) async {
      if (!online) throw FetchCancelled();
      throw StateError('not in this test');
    };
    await home(t);
    await select(t, ['r.pdf']);
    await t.tap(key('export-selected'));
    await settle(t, 5);
    expect(find.text(Tx.exportSeveralNone), findsOneWidget);
    expect(t.widget<TextButton>(key('export-several-go')).onPressed, isNull, reason: 'nothing to export without the fetch');
    await t.tap(key('export-several-fetch'));
    await settle(t, 5);
    await t.tap(key('export-several-go'));
    await until(t, () => key('export-several-report').evaluate().isNotEmpty, 'it finished');
    expect(find.text(Tx.exportSeveralZero), findsOneWidget);
    expect(find.text(Tx.exportWhyNotFetched), findsOneWidget);
    expect(folder.releases, 1);
    online = true;
    await t.tap(key('export-several-close'));
    await settle(t);
    await done(t);
  });

  testWidgets('a copy that turned out different is named', (t) async {
    folder.onCheck = (copy) {
      if (copy.name == 'a.pdf') copy.file.writeAsBytesSync([1, 2, 3]);
    };
    await home(t);
    await select(t, ['a.pdf', 'b.pdf']);
    await go(t);
    await until(t, () => key('export-several-report').evaluate().isNotEmpty, 'it finished');
    expect(find.text(Tx.exportSeveralSomeXX(1, 2)), findsOneWidget);
    expect(find.text(Tx.exportWhyDiffers), findsOneWidget);
    expect(folder.files.keys, ['b.pdf']);
    await t.tap(key('export-several-close'));
    await settle(t);
    await done(t);
  });

  testWidgets('Cancel, and Back too, end the copy being written and say how far it got', (t) async {
    folder.onWrite = (copy, _) => copy.name == 'b.pdf' ? copy.stopped : null;
    for (final back in [false, true]) {
      if (!back) await home(t);
      await select(t, ['a.pdf', 'b.pdf']);
      await toThePin(t);
      await ownPin(t);
      bool held() => folder.made.isNotEmpty && folder.made.last.name.startsWith('b');
      await until(t, held, 'it is at one of them');
      expect(key('export-several-progress'), findsOneWidget);
      back ? await t.binding.handlePopRoute() : await t.tap(key('export-several-cancel'));
      await until(t, () => key('export-several-report').evaluate().isNotEmpty, 'it ended');
      expect(folder.files.keys, isNot(contains('b.pdf')));
      expect(listed(), isNot(contains('b.pdf')));
      await t.tap(key('export-several-close'));
      await settle(t);
      folder.made.clear();
    }
    await done(t);
  });

  testWidgets('deleting the last copy in a folder from the list lets go of the folder', (t) async {
    const ch = MethodChannel('app.media/out');
    final calls = <String>[];
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(ch, (c) async {
      calls.add(c.method);
      return c.method == 'delete' ? 'deleted' : true;
    });
    addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(ch, null));
    await home(t);
    await t.runAsync(() async {
      for (final n in ['1', '2']) {
        await ExportLog.add(vault.session!, ExportRecord(id: n, location: 'content://x/tree/f/document/f%2F$n', title: '$n.pdf', at: DateTime(2026), size: 1));
      }
    });
    unawaited(pushVaultScreen(const ExportLogScreen()));
    await settle(t);
    for (final last in [false, true]) {
      await t.tap(key('export-delete-${last ? 2 : 1}'));
      await settle(t);
      expect(calls.where((c) => c == 'releaseFolder'), hasLength(last ? 1 : 0));
    }
    await done(t);
  });

  /// Every way to an export of a.pdf, as far as the yes to it.
  final ways = <String, Future<void> Function(WidgetTester t)>{
    'several': (t) async {
      await select(t, ['a.pdf']);
      await go(t);
    },
    'one, from the list': (t) async {
      final row = find.ancestor(of: find.text('a.pdf'), matching: find.byWidgetPredicate((w) => w is InkWell && w.onLongPress != null));
      await t.tap(find.descendant(of: row, matching: find.byIcon(Icons.more_horiz_rounded)));
      await settle(t);
      await t.tap(find.text('Export'));
      await settle(t);
      await t.tap(key('export-confirm'));
      await settle(t, 5);
    },
    'one, from the viewer': (t) async {
      final a = vault.session!.entries.firstWhere((e) => e.item.id == 'a').item;
      unawaited(pushVaultScreen(FileViewerScreen(item: a)));
      await settle(t);
      await t.tap(find.byTooltip('Export'));
      await settle(t);
      await t.tap(key('export-confirm'));
      await settle(t, 5);
    },
  };
  final pinAsked = find.byKey(const Key('confirm-pin'));

  for (final MapEntry(key: way, value: export) in ways.entries) {
    group('$way:', () {
      Future<void> written(WidgetTester t) async {
        await until(t, () => listed().isNotEmpty && (way == 'several' ? key('export-several-report') : key('export-done')).evaluate().isNotEmpty, 'it finished');
        expect(picked, 1);
        expect(folder.files, {'a.pdf': data['a']});
        expect(listed(), ['a.pdf']);
      }

      void nothing() {
        expect(picked, 0, reason: 'no place is asked for');
        expect(folder.files, isEmpty);
        expect(listed(), isEmpty);
      }

      testWidgets('asks for no PIN unless the vault wants it', (t) async {
        await home(t);
        await export(t);
        expect(pinAsked, findsNothing);
        await written(t);
        await done(t);
      });

      testWidgets('with the switch on, the PIN comes after the yes and before the place', (t) async {
        await home(t, pin: true);
        await export(t);
        expect(pinAsked, findsOneWidget);
        nothing();
        await ownPin(t);
        await written(t);
        expect(unlock.failedAttempts, 0);
        await done(t);
      });

      testWidgets('with the switch on, a wrong PIN ends it, and counts', (t) async {
        await home(t, pin: true);
        await export(t);
        await ownPin(t, '11112222');
        await until(t, () => find.text('Not recognised.').evaluate().isNotEmpty, 'it is refused');
        await settle(t);
        nothing();
        expect(unlock.failedAttempts, 1);
        await done(t);
      });

      testWidgets("with the switch on, a decoy's PIN, the duress PIN and the stop code are refused like any wrong PIN", (t) async {
        await home(t, pin: true);
        await t.runAsync(() => giveOtherPins(vault.session!));
        final setOff = SetOff(vault);
        final seen = <String, Object>{};
        for (final MapEntry(key: whose, value: pin) in otherPins.entries) {
          await export(t);
          felt.clear();
          await ownPin(t, pin);
          await until(t, () => find.text('Not recognised.').evaluate().isNotEmpty, '$whose is refused');
          await until(t, () => pinAsked.evaluate().isEmpty, 'the question has gone');
          await settle(t);
          seen[whose] = [textsOnScreen(), '$felt'];
          expect(unlock.failedAttempts, seen.length, reason: '$whose counts');
          await t.pump(const Duration(seconds: 5)); // the message goes
          await settle(t);
          if (way != 'one, from the list') await t.binding.handlePopRoute(); // still selected, or open
          await settle(t);
        }
        for (final whose in seen.keys) {
          expect(seen[whose], seen.values.first, reason: whose);
        }
        nothing();
        expect((setOff.erased, setOff.queueAsked), (0, 0));
        expect(vault.isUnlocked, isTrue);
        await done(t);
      });

      testWidgets('with the switch on, the fifth refused PIN, wherever the others were typed, locks the vault', (t) async {
        await home(t, pin: true);
        for (var i = 0; i < 4; i++) {
          await t.runAsync(unlock.registerRefusedPin);
        }
        expect(vault.isUnlocked, isTrue);
        await export(t);
        await ownPin(t, '11112222');
        await until(t, () => !vault.isUnlocked, 'it locks');
        await settle(t);
        expectOnlyTheCover();
        expect(unlock.state, AccessState.lockout);
        expect(await t.runAsync(AuthService().getLockoutEndTime), isNotNull, reason: 'kept, for the next process');
        expect(picked, 0, reason: 'no place is asked for');
        expect(folder.files, isEmpty);
        VaultSession? again;
        unawaited(vault.unlockWithPin(pb(realPin)).then((s) => again = s));
        await until(t, () => again != null, 'the vault opens again');
        nothing();
        await done(t);
      });

      testWidgets('with the switch on, Cancel ends it', (t) async {
        await home(t, pin: true);
        await export(t);
        await t.tap(find.text('Cancel').last); // (the card under it has one too)
        await settle(t);
        expect(pinAsked, findsNothing);
        nothing();
        expect(unlock.failedAttempts, 0);
        await done(t);
      });

      for (final away in [true, false]) {
        testWidgets('a lock while the PIN is asked, ${away ? 'as the app is left' : 'on screen'}', (t) async {
          await home(t, pin: true);
          await export(t);
          expect(pinAsked, findsOneWidget);
          await (away ? lockInBackground(t, unlock) : lockOnScreen(t, unlock));
          await settle(t);
          if (away) returnToApp(t);
          await settle(t, 10);
          expectOnlyTheCover();
          expect(picked, 0);
          expect(folder.files, isEmpty);
          await done(t);
        });
      }
    });
  }

  group('the switch in Settings', () {
    final toggle = find.byKey(const Key('settings-export-pin'));
    bool on(WidgetTester t) => t.widget<Switch>(toggle).value;

    Future<void> settings(WidgetTester t) async {
      unawaited(pushVaultScreen(const SettingsScreen()));
      await settle(t);
    }

    // That it needs the PIN, both ways: test/settings_pin_test.dart.
    testWidgets('is off at first, and the PIN typed for it does for the visit', (t) async {
      await home(t);
      await settings(t);
      expect(on(t), isFalse, reason: 'off at first');
      await t.tap(toggle);
      await settle(t);
      expect(pinAsked, findsOneWidget);
      await ownPin(t);
      await until(t, () => on(t), 'on');
      expect(ExportPin.asks(vault.session!), isTrue);
      await settle(t);
      expect(pinAsked, findsNothing);

      await t.tap(toggle);
      await until(t, () => !on(t), 'off');
      expect(pinAsked, findsNothing);
      expect(ExportPin.asks(vault.session!), isFalse);
      await done(t);
    });

    testWidgets("a PIN typed for an export is not the visit's, nor the visit's an export's, and each export asks", (t) async {
      await home(t, pin: true);
      await settings(t);
      var exported = 0;
      // Over Settings, which stays open under it.
      Future<void> export() async {
        await ways['one, from the viewer']!(t);
        expect(pinAsked, findsOneWidget);
        expect(picked, exported);
        await ownPin(t);
        await until(t, () => listed().length == exported + 1, 'it is exported');
        exported++;
        await t.pump(const Duration(seconds: 5)); // the message goes
        await settle(t);
        Navigator.pop(t.element(find.byType(FileViewerScreen)));
        await settle(t);
      }

      await export();
      await t.tap(toggle);
      await settle(t);
      expect(pinAsked, findsOneWidget, reason: 'the visit has heard of none');
      await ownPin(t);
      await until(t, () => !on(t) && pinAsked.evaluate().isEmpty, 'off');
      await t.tap(toggle);
      await until(t, () => on(t), 'on, and not asked again on this visit');
      expect(pinAsked, findsNothing);
      await export();
      await export();
      await done(t);
    });

    testWidgets('is of one vault: the other keeps its own', (t) async {
      await home(t);
      await t.runAsync(() async {
        final real = vault.session!;
        await real.createDecoy(pin: pb('groceries'));
        await ExportPin.setAsks(real, true);
        await vault.lock();
        final decoy = (await vault.unlockWithPin(pb('groceries')))!;
        expect(ExportPin.asks(decoy), isFalse, reason: 'and nothing in it says that another one asks');
        await ExportPin.setAsks(decoy, true);
        await ExportPin.setAsks(decoy, false);
        await vault.lock();
        expect(ExportPin.asks((await vault.unlockWithPin(pb(realPin)))!), isTrue);
      });
      await done(t);
    });

    testWidgets('that can\'t be read asks', (t) async {
      await home(t);
      await t.runAsync(() => vault.session!.putExtra(ExportPin.key, {'a': 1}));
      expect(ExportPin.asks(vault.session!), isTrue);
      final s = vault.session!;
      await done(t);
      expect(ExportPin.asks(s), isTrue, reason: 'locked');
    });
  });

  testWidgets('leave is for one export out of the vault it was given for', (t) async {
    await home(t);
    await t.runAsync(() async {
      final provider = VaultProvider(vaultService: vault);
      final a = vault.session!.entries.firstWhere((e) => e.item.id == 'a').item;
      final leave = (await ExportPin.leave(vault.session!, () => fail('not asked')))!;
      expect((await provider.exportFiles([a], folder, leave)).single.ok, isTrue);
      await expectLater(provider.exportFiles([a], folder, leave), throwsStateError);
      await expectLater(provider.exportFile(a, FileExportSink(File('${tmp.path}/x')), leave, location: 'x'), throwsStateError);

      final old = (await ExportPin.leave(vault.session!, () => fail('not asked')))!;
      await vault.lock();
      await vault.unlockWithPin(pb(realPin));
      await expectLater(provider.exportFiles([a], folder, old), throwsStateError);
      expect(folder.files, hasLength(1));
      provider.dispose();
    });
    await done(t);
  });

  for (final away in [true, false]) {
    group(away ? 'locked as the app is left:' : 'locked on screen:', () {
      Future<void> lockAndBack(WidgetTester t, {Completer<void>? release}) async {
        await (away ? lockInBackground(t, unlock) : lockOnScreen(t, unlock));
        release?.complete(); // what was held goes on now, over the cover
        await settle(t);
        if (away) returnToApp(t);
        await settle(t, 10);
        expectOnlyTheCover();
      }

      Future<List<String>> listedAfter(WidgetTester t) async {
        VaultSession? s;
        unawaited(vault.unlockWithPin(pb(realPin)).then((v) => s = v));
        await until(t, () => s != null, 'it opens again');
        return listed();
      }

      testWidgets('while it asks', (t) async {
        await home(t);
        await select(t, ['a.pdf']);
        await t.tap(key('export-selected'));
        await settle(t, 5);
        await lockAndBack(t);
        expect(picked, 0);
        await done(t);
      });

      testWidgets('while the folder is being picked: nothing is written, and the folder is let go', (t) async {
        final hold = Completer<void>();
        pickExportFolder = () async {
          await hold.future;
          return folder;
        };
        await home(t);
        await select(t, ['a.pdf']);
        await toThePin(t);
        await ownPin(t);
        await settle(t);
        await lockAndBack(t, release: hold);
        expect(folder.files, isEmpty);
        expect(folder.releases, 1);
        await done(t);
      });

      testWidgets('while the folder is being picked, with copies from before in it: the folder is kept', (t) async {
        final hold = Completer<void>();
        pickExportFolder = () async {
          await hold.future;
          return folder;
        };
        await home(t);
        await t.runAsync(() => ExportLog.add(vault.session!,
            ExportRecord(id: 'x', location: '${folder.location}/old.pdf', title: 'old.pdf', at: DateTime(2026), size: 1)));
        await select(t, ['a.pdf']);
        await toThePin(t);
        await ownPin(t);
        await settle(t);
        await lockAndBack(t, release: hold);
        expect(folder.releases, 0, reason: 'they are deleted through it later');
        await done(t);
      });

      testWidgets('while it writes: the unfinished copy is gone, the finished one is listed', (t) async {
        folder.onWrite = (copy, _) => folder.made.length == 2 ? copy.stopped : null;
        await home(t);
        await select(t, ['a.pdf', 'b.pdf']);
        await toThePin(t);
        await ownPin(t);
        await until(t, () => folder.made.length == 2, 'it is at the second');
        final first = folder.made.first.name;
        await lockAndBack(t);
        expect(folder.files.keys, [first]);
        expect(await listedAfter(t), [first]);
        await done(t);
      });

      testWidgets('with its report on screen', (t) async {
        await home(t);
        await select(t, ['a.pdf']);
        await toThePin(t);
        await ownPin(t);
        await until(t, () => key('export-several-report').evaluate().isNotEmpty, 'it finished');
        await lockAndBack(t);
        expect(folder.files.keys, ['a.pdf']);
        await done(t);
      });
    });
  }
}
