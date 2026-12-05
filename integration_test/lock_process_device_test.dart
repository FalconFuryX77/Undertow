// A lock ends the app's main process (P1), in a normal build. Driven by
// tool/lock_process_test.sh, which builds this file as the app itself (not
// under `flutter test`, which would end with the process), installs it,
// and watches the app's processes from outside while this prints
// "[lockproc] …" lines to the log.
//
// The app is started afresh after every lock, and runs this file again
// from the top, so the phase it is in is kept in a small file in its own
// storage:
//   0  set up a vault, arm the hidden recorder, lock with the lock button
//      (on screen: the app should come back by itself, at the cover);
//   1  unlock; the script presses Home (lock in the background);
//   2  unlock; the script turns the screen off;
//   3  unlock, then the panic button (on screen again);
//   4  disarm the recorder, remove everything, done.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/config/features.dart';
import 'package:gesture_unlock/main.dart' as app;
import 'package:gesture_unlock/recorder/vault_recorder.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

const pin = 'lockproc-pin';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  void say(String s) {
    // ignore: avoid_print
    print('[lockproc] $s');
  }

  Future<void> waitFor(WidgetTester t, Finder f, {int seconds = 90}) async {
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

  /// Waits for the process to be ended by the lock; says so if it isn't.
  Future<void> awaitEnd(WidgetTester t) async {
    await idle(t, const Duration(seconds: 20));
    say('FAIL: still running 20 s after the lock, pid=$pid');
  }

  Future<File> phaseFile() async => File(p.join((await getApplicationSupportDirectory()).path, 'lockproc.phase'));

  VaultService vaults(WidgetTester t) => Provider.of<VaultService>(t.element(find.byType(Scaffold).first), listen: false);

  Future<void> unlock(WidgetTester t) async {
    await waitFor(t, find.byKey(const Key('cover-title')));
    for (var i = 0; i < 3; i++) {
      await t.tap(find.byKey(const Key('cover-title')));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await t.pump();
    }
    await waitFor(t, find.text('Unlock'));
    await t.enterText(find.byType(TextField).first, pin);
    await t.pump();
    await t.tap(find.text('Unlock'));
    await waitFor(t, find.byTooltip('Lock'));
    await idle(t, const Duration(seconds: 1));
  }

  testWidgets('a lock ends the main process; the recorder carries on', (t) async {
    expect(Features.endProcessOnLock, isTrue, reason: 'build without END_PROCESS_ON_LOCK=false');
    final phaseF = await phaseFile();
    final phase = await phaseF.exists() ? int.parse((await phaseF.readAsString()).trim()) : 0;
    say('phase$phase start pid=$pid');

    if (phase == 0) {
      final container = await VaultService().containerFile();
      if (await container.exists()) await container.delete();
      await const FlutterSecureStorage().deleteAll();
      app.main();
      await waitFor(t, find.text('Set your vault PIN'));
      final fields = find.byType(TextField);
      await t.enterText(fields.at(0), pin);
      await t.enterText(fields.at(1), pin);
      await t.tap(find.text('Create vault'));
      await waitFor(t, find.byTooltip('Lock'));
      await idle(t, const Duration(seconds: 1));
      // Arm the hidden recorder for this vault, the way its screen does.
      final session = vaults(t).session!;
      await session.putExtra(RecordingKeys.armedKey, true);
      await VaultRecorder.arm(await RecordingKeys.publicKey(session), vibrate: false);
      await idle(t, const Duration(seconds: 2));
      final st = await VaultRecorder.status();
      if (!st.armed) say('FAIL: the recorder did not arm (${st.error})');
      await phaseF.writeAsString('1');
      say('phase0 unlocked armed=${st.armed} pid=$pid');
      await idle(t, const Duration(seconds: 4)); // the script looks at the processes
      say('phase0 locking');
      await t.tap(find.byTooltip('Lock'));
      await awaitEnd(t);
      return;
    }

    app.main();
    await waitFor(t, find.byKey(const Key('cover-title')));
    final st = await VaultRecorder.status();
    say('phase$phase cover armed=${st.armed} pid=$pid');
    await idle(t, const Duration(seconds: 4)); // the script looks at the processes

    switch (phase) {
      case 1:
      case 2:
        await phaseF.writeAsString('${phase + 1}');
        await unlock(t);
        // The script now presses Home (1) or turns the screen off (2).
        say('phase$phase unlocked');
        await awaitEnd(t);
      case 3:
        await phaseF.writeAsString('4');
        await unlock(t);
        say('phase3 unlocked');
        await idle(t, const Duration(seconds: 2));
        say('phase3 locking');
        await t.tap(find.byTooltip('Panic lock'));
        await awaitEnd(t);
      default:
        await VaultRecorder.disarm();
        await idle(t, const Duration(seconds: 2));
        final container = await VaultService().containerFile();
        if (await container.exists()) await container.delete();
        await const FlutterSecureStorage().deleteAll();
        await phaseF.delete();
        say('done armed=${(await VaultRecorder.status()).armed}');
        await idle(t, const Duration(seconds: 600));
    }
  });
}
