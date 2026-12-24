// What becomes of a restore onto a new phone when the app is left while the
// files come back: does Android let it go on, and what ends it. Driven by
// tool/restore_left_test.sh, which builds this file as the app itself,
// leaves the app, and reads the "[restoreleft] …" lines (one a second, for
// as long as the process runs). Needs the sync server at SYNC_SERVER, and
// at SLOW_SERVER the same one behind a slow line, which the restore uses.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/main.dart' as app;
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

import 'support/pins.dart';

const syncServer = String.fromEnvironment('SYNC_SERVER');
const slowServer = String.fromEnvironment('SLOW_SERVER');
const files = int.fromEnvironment('FILES', defaultValue: 40);
const newPin = 'new-phone1';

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

    // Started again after the lock: the cover, and the PIN opens a vault
    // with every file.
    if (await VaultService().isSetUp()) {
      app.main();
      await waitFor(find.byKey(const Key('cover-title')));
      say('cover pid=$pid');
      // The hidden entrance does nothing until the app has read its state.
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
      await typePin(t, newPin);
      await t.tap(find.text('Unlock'));
      await waitFor(find.byTooltip('Lock'));
      final vault = Provider.of<VaultService>(t.element(find.byType(Scaffold).first), listen: false);
      say('reopened files=${vault.session!.entries.length} of $files');
      return;
    }

    // The old phone: a vault in a temporary folder, backed up.
    final tmp = await Directory('${(await getTemporaryDirectory()).path}/oldphone').create();
    final old = VaultService(storageDir: () async => tmp);
    final s = await old.create(pin: pb('old-phone1'), initialChunks: 512);
    final random = Random(7);
    for (var i = 0; i < files; i++) {
      final bytes = Uint8List.fromList(List.generate(150000, (_) => random.nextInt(256)));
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
    say('coming back pid=$pid files=${vault.session?.entries.length}');
    // The test asks for no more frames (none come while the app is away):
    // the app draws its own, as it would without a test.
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
    final watch = Stopwatch()..start();
    while (vault.isUnlocked && watch.elapsed < const Duration(minutes: 14)) {
      await Future<void>.delayed(const Duration(seconds: 1));
      final texts = find.byKey(const Key('setup-progress')).evaluate();
      say('t=${watch.elapsed.inSeconds} files=${vault.session?.entries.length} busy=${vault.isBusy} '
          'open=${vault.isUnlocked} app=${binding.lifecycleState?.name} '
          'phones=${find.byKey(const Key('phones-later')).evaluate().isNotEmpty} '
          'says="${texts.isEmpty ? '' : (texts.first.widget as Text).data}"');
    }
    say('locked t=${watch.elapsed.inSeconds}');
    await Future<void>.delayed(const Duration(seconds: 30));
    say('FAIL: still running 30 s after the lock');
  }, timeout: const Timeout(Duration(minutes: 20)));
}
