// Stage 4c screens: the mark on a released item, the viewer's kept copy and
// its fetch (done, offline, cancelled), the delete warning, the Backup
// screen's "Keep on this phone" with its warning and hold, and the guards.
// No server: fetching is a stand-in that writes the original back.

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/recorder/overwrite.dart';
import 'package:gesture_unlock/screens/backup_screen.dart';
import 'package:gesture_unlock/screens/fetch_dialog.dart';
import 'package:gesture_unlock/screens/file_viewer_screen.dart';
import 'package:gesture_unlock/screens/make_room.dart';
import 'package:gesture_unlock/screens/vault_home_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/auto_backup.dart';
import 'package:gesture_unlock/sync/keep_less.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/vault/vault_index.dart';
import 'package:provider/provider.dart';

import 'support/away.dart';
import 'support/pins.dart';

final Uint8List macKey = Uint8List.fromList(List.generate(32, (i) => 3 * i));

Uint8List noise(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

Future<String> macOf(Uint8List data) async {
  final m = await Hmac.sha256().calculateMac(data, secretKey: SecretKeyData(macKey));
  return m.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

/// With something that waits for room, and what would go for it.
class _Waits extends VaultProvider {
  _Waits(this.would, {required super.vaultService}) {
    waitingForRoom.value = const WaitingForRoom(3, 5000000);
  }
  List<WouldGo>? would;
  final List<List<String>> replacedFor = [];
  @override
  Future<List<WouldGo>?> wouldGoForWaiting() async => would;
  @override
  Future<void> replaceForWaiting(List<WouldGo> items) async => replacedFor.add([for (final x in items) x.item.id]);
}

/// Lets work started inside the app (by a dialog opening) finish: the
/// vault's file I/O runs outside the test's fake clock, its continuations
/// inside it.
Future<void> settle(WidgetTester t, {int rounds = 30}) async {
  for (var i = 0; i < rounds; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await t.pump(const Duration(milliseconds: 20));
  }
}

void main() {
  late Directory tmp;
  late VaultService vault;
  late UnlockProvider unlock;
  late AutoBackup auto;
  final photo = noise(300000, 1);
  final defaultFetch = fetchOriginal;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('release_screens');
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
    fetchOriginal = defaultFetch;
    auto.dispose();
    unlock.dispose();
    // Each test locks the vault itself, on the test's clock (see done). A
    // test that failed before that must not hang here.
    if (vault.isUnlocked) await vault.lock().timeout(const Duration(seconds: 5), onTimeout: () {});
    await tmp.delete(recursive: true);
  });

  void phone(WidgetTester t) {
    t.view.physicalSize = const Size(1080, 12000); // tall enough that nothing scrolls
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
  }

  /// With [locks]: the app's own navigator, cleared when that vault locks,
  /// as main.dart does.
  Widget app(Widget home, {VaultService? locks, VaultProvider? items}) => MultiProvider(
        providers: [
          Provider<VaultService>.value(value: vault),
          ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
          ChangeNotifierProvider<VaultProvider>(create: (_) => items ?? VaultProvider(vaultService: vault)),
          Provider<AutoBackup>.value(value: auto),
        ],
        child: locks == null ? MaterialApp(home: home) : RootedApp(vault: locks, home: home),
      );

  VaultItem photoItem() => VaultItem(
        id: 'p',
        title: 'photo.jpg',
        category: ItemKind.image,
        mimeType: 'image/jpeg',
        fileSizeBytes: photo.length,
        createdAt: DateTime(2026, 1, 1),
        updatedAt: DateTime(2026, 1, 1),
      );

  /// A vault with the photo released (kept copy: a few bytes), and a
  /// second photo still full size; connected to a (pretend) backup.
  Future<VaultSession> released() async {
    await vault.create(pin: pb('12345678'), initialChunks: 16);
    await vault.lock();
    await unlock.verifyPin(pb('12345678'));
    final s = vault.session!;
    await s.importBytes(photo, photoItem());
    await s.importBytes(noise(1000, 2), photoItem().copyWith(id: 'q', title: 'other.jpg'));
    await s.release(
      'p',
      ReleasedRecord(manifestId: 'm', version: 'v', mac: await macOf(photo), size: photo.length),
      macKey: macKey,
      preview: KeptCopy.bytes(noise(800, 3), 'image/jpeg'),
    );
    await s.putExtra('sync.config', {
      'server': 'https://backup.example.org/',
      'identity': {'account': 'acct'},
    });
    return s;
  }

  /// Fetching as the real one does it: the original streamed back in.
  Future<void> fakeFetch(VaultSession s, String id, {void Function(double)? onProgress}) async {
    var at = 0;
    await s.rematerialize(id, length: photo.length, macKey: macKey, onProgress: onProgress, read: (max) async {
      final end = min<int>(photo.length, at + min<int>(max, 50000));
      final out = Uint8List.sublistView(photo, at, end);
      at = end;
      return out;
    });
  }

  /// Locks the vault, letting what the screen still had running finish
  /// (its continuations run on the test's fake clock).
  Future<void> done(WidgetTester t) async {
    var closed = false;
    unlock.lockVault();
    vault.lock().then((_) => closed = true);
    for (var i = 0; i < 100 && !closed; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump();
    }
    expect(closed, isTrue, reason: 'the vault locked');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
  }

  testWidgets('the list marks a released item, quietly, and only that one', (t) async {
    phone(t);
    await t.runAsync(released);
    await t.pumpWidget(app(const VaultHomeScreen()));
    await settle(t, rounds: 10);
    expect(find.byKey(const Key('released-mark-p')), findsOneWidget);
    expect(find.byKey(const Key('released-mark-q')), findsNothing);
    expect(find.text('Full size is in the backup'), findsOneWidget);
    await done(t);
  });

  // What gave way when everything was full never looks as if its copy in the
  // backup had been read back.
  final on = DateTime(2026, 12, 3, 11);
  for (final (name, there, says) in [
    ('asked', There(on, asked: true), 'The backup says it has all of it (asked on 2026-12-03).'),
    ('not asked', There(on, asked: false), 'In the backup when last seen on 2026-12-03.'),
    ('not handed over', There(on, asked: true, failed: DateTime(2026, 12, 9)), 'The backup did not hand it over whole on 2026-12-09.'),
  ]) {
    testWidgets('an item that gave way has its own words and mark: $name', (t) async {
      phone(t);
      await t.runAsync(() async {
        final s = await released();
        await s.putExtra(Overwrite.thereKey, Overwrite.withThere(s, 'p', there));
      });
      await t.pumpWidget(app(const VaultHomeScreen()));
      await settle(t, rounds: 10);
      expect(find.text(says), findsOneWidget);
      expect(find.textContaining('Full size is in the backup'), findsNothing);
      expect(find.byIcon(Icons.cloud_done_outlined), findsNothing);
      await t.pumpWidget(app(FileViewerScreen(item: photoItem())));
      await settle(t, rounds: 10);
      expect(find.text('This is a smaller copy. $says'), findsOneWidget);
      expect(find.textContaining('Full size is in the backup'), findsNothing);
      expect(find.byIcon(Icons.cloud_done_outlined), findsNothing);
      await done(t);
    });
  }

  testWidgets('what gave way is listed, from when and where it is now, until it has been looked at', (t) async {
    phone(t);
    await t.runAsync(() async {
      final s = await released();
      await s.putExtra(Overwrite.logKey, [
        for (final r in [
          Replaced('Video a.mp4', DateTime(2026, 11, 2), 3000000, Kept.gone),
          Replaced('Video b.mp4', DateTime(2026, 11, 3), 4000000, Kept.inBackup, on),
          Replaced('Video c.mp4', DateTime(2026, 11, 4), 5000000, Kept.inBackupUnchecked, on),
        ])
          r.toJson(),
      ]);
    });
    await t.pumpWidget(app(const VaultHomeScreen()));
    await settle(t, rounds: 10);
    expect(t.widget<Text>(find.byKey(const Key('home-replaced'))).data, '3 older recordings were replaced');
    await t.tap(find.byKey(const Key('home-replaced-show')));
    await settle(t);
    for (final (title, day, became) in [
      ('Video a.mp4', '2026-11-02', 'Gone for good'),
      ('Video b.mp4', '2026-11-03', 'The backup says it has all of it (asked on 2026-12-03).'),
      ('Video c.mp4', '2026-11-04', 'In the backup when last seen on 2026-12-03.'),
    ]) {
      expect(find.text(title), findsOneWidget);
      final detail = t.widget<Text>(find.textContaining(day)).data!;
      expect(detail, endsWith(became));
    }
    await t.tap(find.byKey(const Key('replaced-seen')));
    await settle(t);
    expect(find.byKey(const Key('replaced-list')), findsNothing);
    expect(find.byKey(const Key('home-replaced')), findsNothing);
    expect(Overwrite.log(vault.session!), isEmpty);
    await done(t);
  });

  testWidgets('what came in while locked replaces nothing unasked: which would go is shown, and held to confirm', (t) async {
    phone(t);
    await t.runAsync(released);
    final items = _Waits([(item: photoItem().copyWith(id: 'old', title: 'Video old.mp4'), inBackup: false)], vaultService: vault);
    await t.pumpWidget(app(const VaultHomeScreen(), items: items));
    await settle(t, rounds: 10);
    expect(t.widget<Text>(find.byKey(const Key('home-waiting'))).data, allOf(contains('3 recordings wait for room'), endsWith('Replace the oldest?')));
    // Something else would go by now: that is what is shown, and agreed to.
    items.would = [
      (item: photoItem().copyWith(id: 'older', title: 'Video older.mp4'), inBackup: false),
      (item: photoItem().copyWith(id: 'kept', title: 'Video kept.mp4'), inBackup: true),
    ];
    await t.tap(find.byKey(const Key('home-replace')));
    await settle(t);
    expect(find.text('Video older.mp4'), findsOneWidget);
    expect(find.text('Video old.mp4'), findsNothing);
    // What becomes of each stands with it.
    String detail(String title) => t
        .widget<Text>(find.descendant(
            of: find.ancestor(of: find.text(title), matching: find.byType(Column)).first, matching: find.textContaining(' · ')))
        .data!;
    expect(detail('Video older.mp4'), endsWith('· Gone for good'));
    expect(detail('Video kept.mp4'), endsWith('· Stays in the backup'));
    await t.tap(find.byKey(const Key('replace-hold')));
    await settle(t);
    expect(items.replacedFor, isEmpty, reason: 'a tap is not a hold');
    final g = await t.startGesture(t.getCenter(find.byKey(const Key('replace-hold'))));
    await t.pump(const Duration(milliseconds: 150)); // the sheet can be dragged: until then it isn't a hold
    await t.pump(const Duration(milliseconds: 1200));
    await g.up();
    await settle(t);
    expect(items.replacedFor, [
      ['older', 'kept'],
    ]);
    expect(find.byKey(const Key('replace-waiting')), findsNothing);
    await done(t);
  });

  testWidgets('or room is made another way; and if nothing may go, only that is offered', (t) async {
    phone(t);
    await t.runAsync(released);
    final items = _Waits([(item: photoItem().copyWith(id: 'old', title: 'Video old.mp4'), inBackup: false)], vaultService: vault);
    await t.pumpWidget(app(const VaultHomeScreen(), items: items));
    await settle(t, rounds: 10);
    await t.tap(find.byKey(const Key('home-replace')));
    await settle(t);
    await t.tap(find.byKey(const Key('replace-another')));
    await settle(t);
    expect(find.byKey(const Key('replace-waiting')), findsNothing);
    expect(find.byType(MakeRoomSheet), findsOneWidget);
    expect(items.replacedFor, isEmpty);
    Navigator.of(t.element(find.byType(MakeRoomSheet))).pop();
    await settle(t);
    items.would = null;
    items.waitingForRoom.value = const WaitingForRoom(2, 4000000);
    await settle(t, rounds: 10);
    expect(find.byKey(const Key('home-replace')), findsNothing);
    expect(find.byKey(const Key('home-make-room')), findsOneWidget);
    expect(find.textContaining('Replace the oldest?'), findsNothing);
    await done(t);
  });

  testWidgets('a video with nothing on the phone says, in the list and opened, that it has to be fetched first', (t) async {
    phone(t);
    final video = photoItem().copyWith(id: 'v', title: 'v.mp4', category: ItemKind.video, mimeType: 'video/mp4');
    await t.runAsync(() async {
      final s = await released();
      await s.importBytes(photo, video);
      await s.release(
        'v',
        ReleasedRecord(manifestId: 'm', version: 'v', mac: await macOf(photo), size: photo.length),
        macKey: macKey,
        preview: null,
      );
      await s.putExtra(Overwrite.thereKey, Overwrite.withThere(s, 'v', There(on, asked: true)));
    });
    const first = 'Not on this phone: it has to be fetched back before it can be played.';
    await t.pumpWidget(app(const VaultHomeScreen()));
    await settle(t, rounds: 10);
    expect(find.text(first), findsOneWidget);
    await t.pumpWidget(app(FileViewerScreen(item: video)));
    await settle(t, rounds: 10);
    expect(find.text(first), findsOneWidget);
    expect(find.text('The backup says it has all of it (asked on 2026-12-03).'), findsOneWidget);
    expect(find.byKey(const Key('fetch-full')), findsOneWidget);
    await done(t);
  });

  testWidgets('the viewer: the kept copy with its line; fetched, the full size and no line', (t) async {
    phone(t);
    await t.runAsync(released);
    var calls = 0;
    fetchOriginal = (s, id, {onProgress, stop}) async {
      calls++;
      await fakeFetch(s, id, onProgress: onProgress);
    };
    await t.pumpWidget(app(FileViewerScreen(item: photoItem())));
    await settle(t, rounds: 10);
    expect(find.byKey(const Key('released-banner')), findsOneWidget);
    expect(find.text('Full size is in the backup. This is a smaller copy.'), findsOneWidget);
    await t.tap(find.byKey(const Key('fetch-full')));
    await settle(t);
    expect(calls, 1);
    expect(find.byKey(const Key('fetch-dialog')), findsNothing);
    expect(find.byKey(const Key('released-banner')), findsNothing);
    expect(vault.session!.entryById('p')!.isReleased, isFalse);
    Uint8List? back;
    vault.session!.readAll(vault.session!.entryById('p')!).then((b) => back = b);
    await settle(t, rounds: 10);
    expect(back, photo);
    await done(t);
  });

  testWidgets('offline: "Only the preview is on this phone." and a retry that works once back online', (t) async {
    phone(t);
    await t.runAsync(released);
    var online = false;
    fetchOriginal = (s, id, {onProgress, stop}) async {
      if (!online) {
        throw SyncSetupException('Only the preview is on this phone. The backup could not be reached; try again '
            'with a connection.');
      }
      await fakeFetch(s, id, onProgress: onProgress);
    };
    await t.pumpWidget(app(FileViewerScreen(item: photoItem())));
    await settle(t, rounds: 10);
    await t.tap(find.byKey(const Key('fetch-full')));
    await settle(t, rounds: 10);
    expect(find.byKey(const Key('fetch-error')), findsOneWidget);
    expect(find.textContaining('Only the preview is on this phone.'), findsOneWidget);
    expect(vault.session!.entryById('p')!.isReleased, isTrue);
    online = true;
    await t.tap(find.byKey(const Key('fetch-retry')));
    await settle(t);
    expect(find.byKey(const Key('fetch-dialog')), findsNothing);
    expect(vault.session!.entryById('p')!.isReleased, isFalse);
    await done(t);
  });

  testWidgets('cancelled: nothing changes, the kept copy is still shown', (t) async {
    phone(t);
    await t.runAsync(released);
    fetchOriginal = (s, id, {onProgress, stop}) async {
      await stop; // as the real one on a dead line: only Cancel ends it
      throw const FetchCancelled();
    };
    await t.pumpWidget(app(FileViewerScreen(item: photoItem())));
    await settle(t, rounds: 10);
    await t.tap(find.byKey(const Key('fetch-full')));
    await t.pump(const Duration(milliseconds: 50));
    expect(find.byKey(const Key('fetch-progress')), findsOneWidget);
    await t.tap(find.byKey(const Key('fetch-cancel')));
    await settle(t);
    await t.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const Key('fetch-dialog')), findsNothing);
    expect(find.byKey(const Key('released-banner')), findsOneWidget);
    expect(vault.session!.entryById('p')!.isReleased, isTrue);
    await done(t);
  });

  // However the fetch ends, a lock before that has taken the dialog off the
  // navigator. In the background no frame is drawn, so it is still mounted.
  for (final (how, end) in <(String, Object?)>[
    ('fails', StateError('locked')),
    ('is cancelled', const FetchCancelled()),
    ('is done', null),
  ]) {
    for (final away in [true, false]) {
      testWidgets('a lock ${away ? 'as the app is left' : 'on screen'}, then the fetch $how: the dialog goes with the vault, the cover stays', (t) async {
        phone(t);
        await t.runAsync(released);
        final hold = Completer<void>();
        var ended = false;
        fetchOriginal = (s, id, {onProgress, stop}) async {
          await hold.future;
          ended = true;
          if (end != null) throw end;
        };
        await t.pumpWidget(app(const CoverHome(), locks: vault));
        unawaited(pushVaultScreen(FileViewerScreen(item: photoItem())));
        await settle(t, rounds: 20);
        await t.tap(find.byKey(const Key('fetch-full')));
        await t.pump(const Duration(milliseconds: 50));
        expect(find.byKey(const Key('fetch-progress')), findsOneWidget);
        await (away ? lockInBackground(t, unlock) : lockOnScreen(t, unlock));
        expect(find.byKey(const Key('fetch-dialog'), skipOffstage: false), away ? findsOneWidget : findsNothing,
            reason: 'mounted only where no frame was drawn since');
        hold.complete();
        await settle(t, rounds: 10);
        expect(ended, isTrue);
        if (away) returnToApp(t);
        await settle(t, rounds: 10);
        expectOnlyTheCover();
        await done(t);
      });
    }
  }

  testWidgets('locked as the fetch is asked for: the dialog closes by itself', (t) async {
    phone(t);
    await t.runAsync(() async {
      await released();
      await vault.lock();
    });
    bool? got;
    await t.pumpWidget(app(Scaffold(
      body: Builder(
        builder: (context) => TextButton(
          onPressed: () async => got = await fetchFullSize(context, photoItem()),
          child: const Text('go'),
        ),
      ),
    )));
    await t.tap(find.text('go'));
    await settle(t, rounds: 10);
    expect(got, isFalse);
    expect(find.byKey(const Key('fetch-dialog')), findsNothing);
    expect(find.text('go'), findsOneWidget);
    await done(t);
  });

  testWidgets('after the server did not hand a file over, the line says so and offers to try again', (t) async {
    phone(t);
    await t.runAsync(() async {
      final s = await released();
      await s.putExtra('sync.alarm', [BackupAlarm('unserved', 1, DateTime.now()).toJson()]);
    });
    await t.pumpWidget(app(FileViewerScreen(item: photoItem())));
    await settle(t, rounds: 10);
    expect(find.text('The backup server did not hand a file over last time.'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    await done(t);
  });

  testWidgets('shredding a released item warns that the backup holds the only full copy', (t) async {
    phone(t);
    await t.runAsync(released);
    await t.pumpWidget(app(FileViewerScreen(item: photoItem())));
    await settle(t, rounds: 10);
    await t.tap(find.byTooltip('Shred'));
    await t.pumpAndSettle();
    expect(find.textContaining('Its full size is only in the backup.'), findsOneWidget);
    expect(find.textContaining('when the backup is next freed up'), findsOneWidget);
    await done(t);
  });

  testWidgets('Backup screen: the setting, its warning before it is on, the hold, fetch everything, the guards', (t) async {
    phone(t);
    late VaultSession s;
    await t.runAsync(() async => s = await released());
    await t.pumpWidget(app(const BackupScreen()));
    await settle(t, rounds: 10);
    expect(find.byKey(const Key('keep-setting')), findsOneWidget);
    expect(find.text('Everything'), findsOneWidget);
    expect(find.byKey(const Key('fetch-all')), findsOneWidget);
    expect(find.textContaining('1 item has its full size only in the backup.'), findsOneWidget);

    // Turning it on: the warning first, then the setting.
    await t.tap(find.byKey(const Key('keep-setting')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('keep-previewsOnly')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('keep-warning')), findsOneWidget);
    for (final words in [
      'The backup server then holds the only full copy',
      'it does not make the phone safer if it is taken',
      'The vault file on the phone does not get smaller',
    ]) {
      expect(find.textContaining(words), findsOneWidget, reason: words);
    }
    await t.tap(find.byKey(const Key('keep-confirm')));
    await t.pumpAndSettle();
    await answerPin(t, '12345678');
    await settle(t, rounds: 10);
    expect(VaultSync.keepSettings(s).mode, KeepMode.previewsOnly);
    expect(find.text('Previews only'), findsOneWidget);

    // Cancelled at the warning: nothing changes.
    await t.tap(find.byKey(const Key('keep-setting')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('keep-recent')));
    await t.pumpAndSettle();
    await t.tap(find.text('Cancel'));
    await settle(t, rounds: 5);
    expect(VaultSync.keepSettings(s).mode, KeepMode.previewsOnly);

    // The hold: visible, with how to lift it.
    await t.runAsync(() => s.putExtra(KeepSettings.key, const KeepSettings(mode: KeepMode.previewsOnly, hold: true).toJson()));
    await t.pumpWidget(app(const BackupScreen(key: Key('again'))));
    await settle(t, rounds: 10);
    expect(find.byKey(const Key('keep-hold')), findsOneWidget);
    expect(find.textContaining('until you choose a setting again here'), findsOneWidget);

    // Disconnect is refused with the reason, before any question.
    await t.tap(find.text('Disconnect'));
    await settle(t, rounds: 5);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.textContaining('Fetch everything back to this phone before disconnecting'), findsOneWidget);
    expect(VaultSync().status(s).isConnected, isTrue);
    // So is starting over.
    await t.tap(find.byKey(const Key('start-over')));
    await settle(t, rounds: 5);
    expect(find.textContaining('Fetch everything back to this phone before starting over'), findsOneWidget);

    // Fetch everything back: then nothing is left only in the backup.
    fetchOriginal = (s, id, {onProgress, stop}) => fakeFetch(s, id, onProgress: onProgress);
    await t.tap(find.byKey(const Key('fetch-all')));
    await settle(t);
    expect(VaultSync.releasedCount(s), 0);
    expect(find.text('Everything is full size on this phone again.'), findsOneWidget);
    await done(t);
  });
}
