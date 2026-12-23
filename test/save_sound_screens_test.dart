// "Save only the audio" on screen: where it is offered, what it says when
// it worked, when there is nothing to save, when the full size is only in
// the backup or sealed away, and that Cancel, Back and a lock end it (after
// a lock, nothing of it closes, opens or says anything on the cover).
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/screens/fetch_dialog.dart';
import 'package:gesture_unlock/screens/file_viewer_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/sealed_mode.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/vault/vault_index.dart';
import 'package:provider/provider.dart';

import 'support/away.dart';
import 'support/fake_sound.dart';
import 'support/pins.dart';

final Uint8List macKey = Uint8List.fromList(List.generate(32, (i) => 3 * i));

Uint8List noise(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

/// Lets the vault's file I/O (outside the test's clock) and what waits for
/// it (inside) go on.
Future<void> settle(WidgetTester t, {int rounds = 20}) async {
  for (var i = 0; i < rounds; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await t.pump(const Duration(milliseconds: 20));
  }
}

/// Goes on until [ok], however busy the computer is; the check that follows
/// says what is missing if it never comes.
Future<void> until(WidgetTester t, bool Function() ok) async {
  for (var i = 0; i < 1000 && !ok(); i++) {
    await settle(t, rounds: 1);
  }
  await settle(t); // and what moves on the screen comes to rest
}

void main() {
  late Directory tmp;
  late VaultService vault;
  late UnlockProvider unlock;
  late FakeSound phone;
  final mp4 = noise(90000, 1), m4a = noise(70000, 2);
  final defaultFetch = fetchOriginal;

  VaultItem item(String title, String mime, ItemKind kind) => VaultItem(
        id: 'v',
        title: title,
        category: kind,
        mimeType: mime,
        fileSizeBytes: mp4.length,
        createdAt: DateTime(2026, 12, 5),
        updatedAt: DateTime(2026, 12, 5),
      );
  final clip = item('clip.mp4', 'video/mp4', ItemKind.video);

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('sound_screens');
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
    phone = FakeSound(m4a, offline: true);
  });

  tearDown(() async {
    fetchOriginal = defaultFetch;
    unlock.dispose();
    if (vault.isUnlocked) await vault.lock().timeout(const Duration(seconds: 5), onTimeout: () {});
    try {
      await tmp.delete(recursive: true);
    } catch (_) {} // Windows may still hold the vault file for a moment
  });

  /// An open vault holding [it], shown in the viewer, above the cover.
  Future<VaultSession> show(WidgetTester t, VaultItem it, {Future<void> Function(VaultSession)? then}) async {
    late VaultSession s;
    await t.runAsync(() async {
      await vault.create(pin: pb('12345678'), initialChunks: 16);
      await vault.lock();
      await unlock.verifyPin(pb('12345678'));
      s = vault.session!;
      await s.importBytes(mp4, it);
      await then?.call(s);
    });
    await t.pumpWidget(MultiProvider(
      providers: [
        Provider<VaultService>.value(value: vault),
        ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
        ChangeNotifierProvider<VaultProvider>(create: (_) => VaultProvider(vaultService: vault)),
      ],
      child: RootedApp(vault: vault, home: const CoverHome()),
    ));
    unawaited(pushVaultScreen(FileViewerScreen(item: it)));
    await settle(t);
    return s;
  }

  /// Chooses "Save only the audio" and waits for [then] to be shown.
  Future<void> choose(WidgetTester t, {required Finder then}) async {
    await t.tap(find.byKey(const Key('viewer-more')));
    await settle(t);
    await t.tap(find.text('Save only the audio'));
    await until(t, () => then.evaluate().isNotEmpty);
  }

  Future<void> done(WidgetTester t) async {
    var closed = false;
    unlock.lockVault();
    unawaited(vault.lock().then((_) => closed = true));
    for (var i = 0; i < 1000 && !closed; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump();
    }
    expect(closed, isTrue, reason: 'the vault locked');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 10));
  }

  List<String> titles(VaultSession s) => [for (final e in s.entries) e.item.title];

  testWidgets('a video offers it, by name; saved, it says as what', (t) async {
    final s = await show(t, clip);
    await choose(t, then: find.byKey(const Key('sound-saved')));
    expect(find.text('Saved as “clip.m4a”.'), findsOneWidget);
    expect(find.byKey(const Key('sound-dialog')), findsNothing);
    expect(titles(s), ['clip.m4a', 'clip.mp4']);
    await done(t);
  });

  testWidgets('a recording and a photo do not offer it', (t) async {
    await show(t, item('memo.m4a', 'audio/mp4', ItemKind.document));
    expect(find.byKey(const Key('viewer-more')), findsNothing);
    await done(t);
  });

  testWidgets('converted sound is said to be converted', (t) async {
    phone.copied = false;
    await show(t, clip);
    await choose(t, then: find.byKey(const Key('sound-saved')));
    expect(find.textContaining('Saved as “clip.m4a”. This kind of sound'), findsOneWidget);
    expect(find.textContaining('The video still has the original.'), findsOneWidget);
    await done(t);
  });

  testWidgets('no sound: said plainly, and nothing is saved', (t) async {
    phone.fails = 'silent';
    final s = await show(t, clip);
    await choose(t, then: find.byKey(const Key('sound-error')));
    expect(find.text('No sound was found in this video. Nothing was saved.'), findsOneWidget);
    expect(find.byKey(const Key('sound-progress')), findsNothing);
    await t.tap(find.byKey(const Key('sound-close')));
    await settle(t);
    expect(find.byKey(const Key('sound-dialog')), findsNothing);
    expect(find.byKey(const Key('sound-saved')), findsNothing);
    expect(titles(s), ['clip.mp4']);
    await done(t);
  });

  testWidgets('no room on the phone is said as such', (t) async {
    phone.fails = 'full';
    await show(t, clip);
    await choose(t, then: find.byKey(const Key('sound-error')));
    expect(find.text('There is not enough free space on this phone. Nothing was saved.'), findsOneWidget);
    await done(t);
  });

  Future<void> release(VaultSession s) async => s.debugPutEntry(IndexEntry(
        item: clip,
        byteLength: mp4.length,
        released: ReleasedRecord(manifestId: 'm', version: 'v', mac: '00', size: mp4.length),
      ));

  testWidgets('full size only in the backup: asked, fetched, then saved; not asked again', (t) async {
    final s = await show(t, clip, then: release);
    var fetched = 0;
    fetchOriginal = (s, id, {onProgress, cancelled}) async {
      fetched++;
      await s.delete(id);
      await s.importBytes(mp4, clip);
    };
    await choose(t, then: find.byKey(const Key('fetch-first')));
    expect(find.byKey(const Key('fetch-first')), findsOneWidget);
    await t.tap(find.text('Cancel'));
    await settle(t);
    expect(fetched, 0);
    expect(phone.calls, isNot(contains('sound')));

    await choose(t, then: find.byKey(const Key('fetch-first')));
    await t.tap(find.byKey(const Key('fetch-first-ok')));
    await until(t, () => find.byKey(const Key('sound-saved')).evaluate().isNotEmpty);
    expect(fetched, 1);
    expect(find.text('Saved as “clip.m4a”.'), findsOneWidget);
    expect(titles(s), ['clip.m4a', 'clip.mp4']);
    await done(t);
  });

  testWidgets('a sealed item: says that only the reader can open it; no fetch is offered', (t) async {
    await show(t, clip, then: (s) async {
      await release(s);
      await s.putExtra(SealedSettings.itemsKey, ['v']);
    });
    await choose(t, then: find.byType(SnackBar));
    expect(find.textContaining('only the reader on your computer can open it'), findsOneWidget);
    expect(find.byKey(const Key('fetch-first')), findsNothing);
    expect(phone.calls, isNot(contains('sound')));
    await done(t);
  });

  for (final how in ['Cancel', 'Back']) {
    testWidgets('$how ends the work, with nothing saved', (t) async {
      phone.holdStaging = Completer();
      final s = await show(t, clip);
      await choose(t, then: find.byKey(const Key('sound-progress')));
      expect(find.byKey(const Key('sound-progress')), findsOneWidget);
      if (how == 'Cancel') {
        await t.tap(find.byKey(const Key('sound-cancel')));
      } else {
        await t.binding.handlePopRoute();
      }
      await until(t, () => find.byKey(const Key('sound-dialog')).evaluate().isEmpty);
      expect(phone.stopped, isTrue);
      expect(find.byKey(const Key('sound-dialog')), findsNothing);
      expect(find.byType(FileViewerScreen), findsOneWidget, reason: 'the viewer stays');
      expect(titles(s), ['clip.mp4']);
      await done(t);
    });
  }

  for (final (how, away) in [('panic lock', false), ('lock as the app is left', true)]) {
    Future<void> lockNow(WidgetTester t) => away ? lockInBackground(t, unlock) : lockOnScreen(t, unlock);

    /// Back in the app: the cover as it was, with nothing of the vault on it
    /// then or later.
    Future<void> onlyTheCover(WidgetTester t) async {
      await settle(t);
      if (away) returnToApp(t);
      for (var i = 0; i < 20; i++) {
        await settle(t, rounds: 1);
        expectOnlyTheCover();
        expect(find.textContaining('clip'), findsNothing);
      }
    }

    /// What the vault holds, opened anew.
    Future<List<String>> held(WidgetTester t) async {
      // (Pumped while waiting: the lock still running needs the test's clock.)
      VaultSession? again;
      unawaited(vault.unlockWithPin(pb('12345678')).then((s) => again = s));
      await until(t, () => again != null);
      return titles(again!);
    }

    testWidgets('a $how midway: the dialog goes with the vault, the cover stays, nothing was saved', (t) async {
      phone.holdStaging = Completer();
      await show(t, clip);
      await choose(t, then: find.byKey(const Key('sound-progress')));
      expect(find.byKey(const Key('sound-progress')), findsOneWidget);
      await lockNow(t);
      await until(t, () => phone.stopped);
      expect(phone.stopped, isTrue);
      await onlyTheCover(t);
      expect(await held(t), ['clip.mp4']);
      await done(t);
    });

    testWidgets('a $how when the sound is in the vault, before the dialog has closed: the cover stays, and it is not said',
        (t) async {
      final hold = phone.holdClosing = Completer();
      await show(t, clip);
      await choose(t, then: find.byKey(const Key('sound-progress')));
      await until(t, () => phone.closed);
      expect(find.byKey(const Key('sound-dialog')), findsOneWidget);
      await lockNow(t);
      hold.complete();
      await onlyTheCover(t);
      expect(await held(t), ['clip.m4a', 'clip.mp4']);
      await done(t);
    });

    testWidgets('a $how while the full size is fetched first: the sound is not begun, and nothing opens on the cover',
        (t) async {
      final hold = Completer<void>(), fetching = Completer<void>();
      fetchOriginal = (s, id, {onProgress, cancelled}) {
        fetching.complete();
        return hold.future;
      };
      await show(t, clip, then: release);
      await choose(t, then: find.byKey(const Key('fetch-first')));
      await t.tap(find.byKey(const Key('fetch-first-ok')));
      await until(t, () => fetching.isCompleted);
      expect(find.byKey(const Key('fetch-dialog')), findsOneWidget);
      await lockNow(t);
      hold.complete();
      await onlyTheCover(t);
      expect(phone.calls, isNot(contains('sound')));
      await done(t);
    });
  }
}
