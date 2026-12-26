// What becomes of a restore onto a new phone when the app is left while the
// files come back: does Android let it go on, what is on screen on return,
// and what ends it. Driven by tool/restore_left_test.sh, which builds this
// file as the app itself, leaves the app, and reads the "[restoreleft] …"
// lines (one a second, for as long as the process runs). Needs the sync
// server at SYNC_SERVER, and at SLOW_SERVER the same one behind a slow line,
// which the restore uses. The script says through the system property
// debug.restoreleft which PIN is to be typed on the cover: "own" or "decoy"
// (set from the start, the new vault also gets a decoy); "resume": started
// again, the restore is too, and every file is compared at its end.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/cover/gallery_home_screen.dart';
import 'package:gesture_unlock/main.dart' as app;
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/screens/setup_screen.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

import 'support/pins.dart';

const syncServer = String.fromEnvironment('SYNC_SERVER');
const slowServer = String.fromEnvironment('SLOW_SERVER');
const files = int.fromEnvironment('FILES', defaultValue: 40);
const newPin = 'new-phone1', decoyPin = 'decoy-pin1';

Uint8List photo(int i) {
  final random = Random(i);
  return Uint8List.fromList(List.generate(150000, (_) => random.nextInt(256)));
}

Future<String> asked() async => ('${(await Process.run('getprop', ['debug.restoreleft'])).stdout}').trim();

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  void say(String s) {
    // ignore: avoid_print
    print('[restoreleft] $s');
  }

  testWidgets('a restore goes on when the app is left', (t) async {
    Future<void> waitFor(Finder f, {int seconds = 90}) async {
      final end = DateTime.now().add(Duration(seconds: seconds));
      while (f.evaluate().isEmpty) {
        if (DateTime.now().isAfter(end)) {
          say('FAIL: timed out waiting for $f');
          throw TestFailure('Timed out waiting for $f');
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
        await t.pump();
      }
    }

    Future<void> tap(Finder f) async {
      await waitFor(f);
      for (var i = 0; i < 20; i++) {
        await t.ensureVisible(f);
        for (var k = 0; k < 4; k++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await t.pump();
        }
        if (f.hitTestable().evaluate().isNotEmpty) break;
      }
      await t.tap(f);
      await t.pump();
    }

    // In by the cover's hidden entrance, and [pin] at the lock screen.
    Future<void> type(String pin) async {
      // The entrance does nothing until the app has read its state.
      for (var tries = 0; tries < 5 && find.text('Unlock').evaluate().isEmpty; tries++) {
        for (var i = 0; i < 3; i++) {
          await t.tap(find.byKey(const Key('cover-title')));
          await Future<void>.delayed(const Duration(milliseconds: 150));
          await t.pump();
        }
        for (var i = 0; i < 15 && find.text('Unlock').evaluate().isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          await t.pump();
        }
      }
      await waitFor(find.text('Unlock'), seconds: 5);
      await typePin(t, pin);
      await t.tap(find.text('Unlock'));
      say('typed $pin');
    }

    // Started again after the lock: the cover (or, after a decoy's PIN on
    // the cover over a restore, the lock screen), and a PIN opens a vault.
    if (await VaultService().isSetUp()) {
      app.main();
      await waitFor(find.byType(MaterialApp));
      await waitFor(find.byWidgetPredicate((w) => w is GalleryHomeScreen));
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await t.pump();
      }
      say('started again pid=$pid at ${find.text('Unlock').evaluate().isEmpty ? 'the cover' : 'the lock screen'}');
      await type(await asked() == 'decoy' ? decoyPin : newPin);
      await waitFor(find.byTooltip('Lock'));
      final vault = Provider.of<VaultService>(t.element(find.byType(Scaffold).first), listen: false);
      final session = vault.session!;
      Future<int> whole() async {
        var n = 0;
        for (final e in session.entries) {
          final bytes = await session.readAll(e);
          if (listEquals(bytes, photo(int.parse(e.item.id.split('-').last)))) n++;
        }
        return n;
      }

      say('reopened files=${session.entries.length} of $files, whole=${await whole()}');
      if (await asked() == 'resume') {
        final unlock = Provider.of<UnlockProvider>(t.element(find.byType(Scaffold).first), listen: false);
        final r = await unlock.whileRestoring(() => VaultSync().restoreMissing(session));
        say('resumed: ${r.restored} restored, ${r.alreadyHere} already there, ${r.failed.length} failed; '
            'files=${session.entries.length}, whole=${await whole()}');
        final b = await VaultSync().backupAll(session);
        say('resumed, backed up again: ${b.uploaded} sent, ${b.unchanged} unchanged');
      }
      return;
    }

    // The old phone: a vault in a temporary folder, backed up.
    final tmp = await Directory('${(await getTemporaryDirectory()).path}/oldphone').create();
    final old = VaultService(storageDir: () async => tmp);
    final s = await old.create(pin: pb('old-phone1'), initialChunks: 512);
    for (var i = 0; i < files; i++) {
      final bytes = photo(i);
      await s.importBytes(bytes, VaultItem(
        id: 'photo-$i',
        title: 'photo-$i.jpg',
        category: ItemKind.image,
        mimeType: 'image/jpeg',
        fileSizeBytes: bytes.length,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      ));
    }
    final sync = VaultSync();
    final code = await sync.connect(s, server: syncServer, invite: 'dev-invite', recoverySecret: VaultSync.newRecoverySecret());
    await sync.backupAll(s);
    await old.lock();
    await tmp.delete(recursive: true);

    app.main();
    await tap(find.byKey(const Key('setup-restore-toggle')));
    await waitFor(find.byKey(const Key('restore-server')));
    await t.enterText(find.byKey(const Key('restore-server')), slowServer);
    await t.enterText(find.byKey(const Key('restore-code')), code);
    await tap(find.byKey(const Key('setup-pin')));
    await typePin(t, newPin);
    await tap(find.byKey(const Key('setup-submit')));
    await typePin(t, newPin);
    final vault = Provider.of<VaultService>(t.element(find.byType(Scaffold).first), listen: false);
    await tap(find.byKey(const Key('setup-submit')));
    for (var i = 0; i < 600 && (vault.session?.entries.length ?? 0) == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await t.pump();
    }
    if (await asked() == 'decoy') await vault.session!.createDecoy(pin: pb(decoyPin));
    final unlock = Provider.of<UnlockProvider>(t.element(find.byType(Scaffold).first), listen: false);
    say('coming back pid=$pid files=${vault.session?.entries.length}');
    // The test asks for no more frames (none come while the app is away):
    // the app draws its own, as it would without a test.
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
    final watch = Stopwatch()..start();
    var typed = false;
    while (vault.isUnlocked && watch.elapsed < const Duration(minutes: 14)) {
      await Future<void>.delayed(const Duration(seconds: 1));
      final here = binding.lifecycleState == AppLifecycleState.resumed;
      if (here && unlock.isCovered && !typed && (await asked()).isNotEmpty) {
        typed = true;
        await type(await asked() == 'decoy' ? decoyPin : newPin);
      }
      final texts = find.byKey(const Key('setup-progress')).evaluate();
      say('t=${watch.elapsed.inSeconds} files=${vault.session?.entries.length} busy=${vault.isBusy} '
          'open=${vault.isUnlocked} covered=${unlock.isCovered} app=${binding.lifecycleState?.name} '
          // Without a frame, what was drawn last.
          'sees=${find.byType(GalleryHomeScreen).evaluate().isNotEmpty ? 'cover' : ''}'
          '${find.byType(SetupScreen).evaluate().isNotEmpty ? 'restore' : ''} '
          'says="${texts.isEmpty ? '' : (texts.first.widget as Text).data}"');
    }
    say('locked t=${watch.elapsed.inSeconds}');
    await Future<void>.delayed(const Duration(seconds: 30));
    say('FAIL: still running 30 s after the lock');
  }, timeout: const Timeout(Duration(minutes: 20)));
}
