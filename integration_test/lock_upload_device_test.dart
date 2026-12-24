// An upload that is running when a lock ends the app's main process is not
// lost: Android starts the queue's background job again in a fresh process
// and it finishes, with the app never opened in between. Driven by
// tool/lock_upload_test.sh, which builds this file as the app itself (not
// under `flutter test`, whose run would end with the process), runs a sync
// server behind a slow relay, and watches from outside while this prints
// "[lockup] …" lines to the log.
//
//   0  set up a vault, connect it, queue about 24 MB while "offline", let
//      the background job start sending, and say so: the script presses
//      Home (a lock in the background, which ends the process) mid-upload;
//   1  (started by the script only once the queue on disk is empty) unlock
//      and back up: everything must already be on the server.
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/config/features.dart';
import 'package:gesture_unlock/main.dart' as app;
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/auto_backup.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:sync_core/sync_core.dart';

import 'support/pins.dart';

const pin = '24681357';
const server = String.fromEnvironment('SYNC_SERVER');
const files = 6;
const fileSize = 4 * 1024 * 1024;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  void say(String s) {
    // ignore: avoid_print
    print('[lockup] $s');
  }

  Future<void> waitFor(WidgetTester t, Finder f, {int seconds = 120}) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    while (DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await t.pump();
      if (f.evaluate().isNotEmpty) return;
    }
    say('FAIL: timed out waiting for $f');
    throw TestFailure('Timed out waiting for $f');
  }

  Future<void> idle(WidgetTester t, Duration d) async {
    final end = DateTime.now().add(d);
    while (DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await t.pump();
    }
  }

  Future<File> phaseFile() async => File(p.join((await getApplicationSupportDirectory()).path, 'lockup.phase'));
  VaultService vaults(WidgetTester t) => Provider.of<VaultService>(t.element(find.byType(Scaffold).first), listen: false);
  const fast = RetryPolicy(maxAttempts: 2, initialBackoff: Duration(milliseconds: 50), maxBackoff: Duration(milliseconds: 100));

  testWidgets('an upload cut off by a lock finishes on its own', (t) async {
    expect(Features.endProcessOnLock, isTrue, reason: 'build without END_PROCESS_ON_LOCK=false');
    if (server.isEmpty) {
      say('FAIL: needs --dart-define=SYNC_SERVER');
      return;
    }
    final phaseF = await phaseFile();
    final phase = await phaseF.exists() ? int.parse((await phaseF.readAsString()).trim()) : 0;
    say('phase$phase start pid=$pid');
    const outbox = PlatformOutbox();

    if (phase == 0) {
      await outbox.stop();
      final container = await VaultService().containerFile();
      if (await container.exists()) await container.delete();
      await const FlutterSecureStorage().deleteAll();
      app.main();
      await waitFor(t, find.text('Set your vault PIN'));
      await typePin(t, pin);
      await t.tap(find.text('Next'));
      await t.pump();
      await typePin(t, pin);
      await t.tap(find.text('Create vault'));
      await waitFor(t, find.byTooltip('Lock'));
      await idle(t, const Duration(seconds: 1));
      // What follows (connect, 24 MB in, two backups, the job getting
      // part-way) is the app working with nobody touching the screen. On a
      // busy PC it took longer than the 30 s idle lock, which locked the
      // vault mid-backup ("vault is locked"): the vault is held open, as a
      // long task in the app does, until the script presses Home.
      final busy = Completer<void>();
      unawaited(Provider.of<UnlockProvider>(t.element(find.byType(Scaffold).first), listen: false)
          .holdingInactivityLock(() => busy.future));

      final s = vaults(t).session!;
      final sync = VaultSync(retry: fast);
      // The open app backs up by itself a few seconds after a change. On a
      // slow device it had sent the files below before this test could queue
      // them: only what is asked for here is sent.
      await s.putExtra(AutoBackup.enabledKey, false);
      try {
        await sync.connect(s, server: server, recoverySecret: VaultSync.newRecoverySecret(), invite: 'dev-invite');
      } catch (e) {
        // Said in the log the script reads, or it only sees "nothing was queued".
        say('FAIL: could not connect to $server: $e');
        rethrow;
      }
      await sync.backupAll(s);
      if ((await sync.queueStatus(s)) == null) say('FAIL: the upload queue was not set up');
      final real = Map<String, dynamic>.from(s.extras['sync.config'] as Map);
      final rng = Random(11);
      for (var i = 0; i < files; i++) {
        final data = Uint8List(fileSize);
        for (var k = 0; k < data.length; k += 8) {
          data[k] = rng.nextInt(256);
        }
        final now = DateTime.now();
        await s.importBytes(
          data,
          VaultItem(id: 'big$i', title: 'big$i.bin', category: ItemKind.document, mimeType: 'application/octet-stream',
              fileSizeBytes: data.length, createdAt: now, updatedAt: now),
        );
      }
      // No connection: everything goes into the native queue.
      await s.putExtra('sync.config', {...real, 'server': 'http://127.0.0.1:1'});
      final q = await sync.backupAll(s);
      await s.putExtra('sync.config', real);
      final total = (await outbox.status()).count;
      say('phase0 queued files=${q.queued} entries=$total');
      if (q.queued != files) say('FAIL: expected $files files queued, got ${q.queued}');
      await outbox.kick();
      // Wait until the background job is part-way through.
      final until = DateTime.now().add(const Duration(minutes: 3));
      var left = total;
      while (left >= total || left == 0) {
        if (DateTime.now().isAfter(until)) {
          say('FAIL: the background job never got part-way (left=$left of $total)');
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
        left = (await outbox.status()).count;
      }
      await phaseF.writeAsString('1');
      busy.complete();
      say('phase0 uploading remaining=$left of $total pid=$pid');
      // The script presses Home now: the vault locks and the process ends.
      await idle(t, const Duration(seconds: 30));
      say('FAIL: still running 30 s after the lock, pid=$pid');
      return;
    }

    // Phase 1: the script started the app again once the queue was empty.
    app.main();
    await waitFor(t, find.byKey(const Key('cover-title')));
    final st = await outbox.status();
    say('phase1 cover queue count=${st.count}');
    // Three taps open the PIN screen only if they are quick, and a slow
    // device can take longer than that to draw what comes between them: tap
    // again, as a person would.
    for (var tries = 0; tries < 10 && find.text('Unlock').evaluate().isEmpty; tries++) {
      for (var i = 0; i < 3; i++) {
        await t.tap(find.byKey(const Key('cover-title')));
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      await idle(t, const Duration(seconds: 3));
    }
    await waitFor(t, find.text('Unlock'));
    await typePin(t, pin);
    await t.tap(find.text('Unlock'));
    await waitFor(t, find.byTooltip('Lock'));
    final s = vaults(t).session!;
    // Held open here too: sending again what the queue lost takes longer than
    // the 30 s idle lock. The lock would cut it off and start this phase
    // over, and only what was then still missing would be reported.
    final settled = await Provider.of<UnlockProvider>(t.element(find.byType(Scaffold).first), listen: false)
        .holdingInactivityLock(() => VaultSync(retry: fast).backupAll(s));
    say('phase1 backup uploaded=${settled.uploaded} unchanged=${settled.unchanged} queued=${settled.queued}');
    if (settled.uploaded != 0 || settled.queued != 0) say('FAIL: something was missing from the server');
    if (settled.unchanged < files) say('FAIL: expected at least $files items on the server, found ${settled.unchanged}');
    await outbox.stop();
    await phaseF.delete();
    await vaults(t).lock();
    final container = await VaultService().containerFile();
    if (await container.exists()) await container.delete();
    await const FlutterSecureStorage().deleteAll();
    say('done');
    await idle(t, const Duration(seconds: 600));
  });
}
