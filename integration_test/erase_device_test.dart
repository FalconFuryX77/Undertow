// Stage 4d on a device: the duress PIN typed at the real lock screen, and
// "Erase everything on this phone" from inside the vault. After each, from
// the test: the hardware keys are gone, the container is the same size and
// overwritten, no staged recording, preview or queue is left, the hidden
// entrance does nothing, the cover still trims a video, and no PIN opens
// the container. Then the phone is used again as after "clear data": a
// fresh vault works.
//
// Two more scenarios stop an erase right after the keys went: the next start
// finishes it, or the upload job does by itself.
//
// Run with tool/device_test.sh, once per scenario (each needs the app
// freshly started; without the option it is "duress"):
//   bash tool/device_test.sh integration_test/erase_device_test.dart <device> \
//     --dart-define=ERASE_SCENARIO=<duress|inside|resume|job>
// tool/erase_kill_test.sh checks an interrupted erase from outside, with the
// app's process really ended in between.
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart' show Sha256;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/cover/video_trimmer.dart';
import 'package:gesture_unlock/main.dart' as app;
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/screens/lock_screen.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/vault/eraser.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

import 'fixtures/media_fixtures.dart';
import 'support/pins.dart';

const realPin = '24681357', decoyPin = '13572468', duressPin = '97531864';

/// Which scenario this run tests (one per run: each needs the app freshly
/// started, and Flutter's app can be started once per process).
const scenario = String.fromEnvironment('ERASE_SCENARIO', defaultValue: 'duress');

void say(String s) {
  // ignore: avoid_print
  print('[erase] $s');
}

VaultItem item(String id, String title, {String? content}) => VaultItem(
      id: id,
      title: title,
      category: content != null ? ItemKind.note : ItemKind.image,
      mimeType: content != null ? 'text/plain' : 'image/png',
      fileSizeBytes: 0,
      createdAt: DateTime(2026, 12, 1),
      updatedAt: DateTime(2026, 12, 1),
      content: content,
    );

/// Everything under the app's data folder and its folders on shared
/// storage, as paths (for the log).
Future<List<String>> listing() async {
  final data = (await getApplicationSupportDirectory()).parent;
  final out = <String>[];
  await for (final e in data.list(recursive: true, followLinks: false)) {
    if (e is File) out.add(e.path.substring(data.path.length + 1));
  }
  for (final d in [await getExternalStorageDirectory(), ...?await getExternalCacheDirectories()]) {
    if (d == null || !await d.exists()) continue;
    await for (final e in d.list(recursive: true, followLinks: false)) {
      if (e is File) out.add('external:${e.path.substring(d.parent.path.length + 1)}');
    }
  }
  out.sort();
  return out;
}

/// Every folder the app can write to (Eraser.OnPhone.roots).
Future<List<Directory>> roots() async {
  final support = await getApplicationSupportDirectory();
  final data = support.parent;
  return [
    support,
    Directory('${data.path}/no_backup'),
    await getTemporaryDirectory(),
    await getApplicationDocumentsDirectory(),
    Directory('${data.path}/shared_prefs'),
    Directory('${data.path}/databases'),
    (await getExternalStorageDirectory())!,
    ...?await getExternalCacheDirectories(),
  ];
}

Future<String> head(File f) async {
  final raf = await f.open();
  try {
    return (await Sha256().hash(await raf.read(1 << 20))).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  } finally {
    await raf.close();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  Future<void> waitFor(WidgetTester t, Finder f, {int seconds = 60, bool gone = false}) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    while (f.evaluate().isEmpty != gone) {
      if (DateTime.now().isAfter(end)) {
        final onScreen = find
            .byType(Text)
            .evaluate()
            .map((e) => (e.widget as Text).data ?? (e.widget as Text).textSpan?.toPlainText())
            .whereType<String>()
            .toSet()
            .join(' | ');
        fail('Timed out waiting for ${gone ? 'absence of ' : ''}$f. On screen: $onScreen');
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await t.pump();
    }
  }

  Future<void> settle(WidgetTester t, [int ms = 600]) async {
    for (var i = 0; i < ms ~/ 100; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await t.pump();
    }
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await waitFor(t, f);
    await settle(t, 700);
    await t.ensureVisible(f);
    await settle(t, 300);
    await t.tap(f);
    await t.pump();
  }

  Future<void> tripleTapTitle(WidgetTester t) async {
    final title = find.byKey(const Key('cover-title'));
    await waitFor(t, title);
    await settle(t, 700);
    for (var i = 0; i < 3; i++) {
      await t.tap(title, warnIfMissed: false);
      await t.pump(const Duration(milliseconds: 120));
    }
  }

  /// A vault with files, a decoy and a duress PIN, a recording waiting in
  /// the staging area and an armed upload queue. Returns the container.
  Future<File> fillPhone() async {
    final vault = VaultService();
    expect(await vault.state(), InstallState.none, reason: 'starts from a fresh install');
    final s = await vault.create(pin: pb(realPin), initialChunks: 256);
    await s.importBytes(Uint8List.fromList(List.generate(300000, (i) => (i * 13) & 0xff)), item('p', 'evidence.png'));
    await s.upsertItem(item('n', 'Contacts', content: 'meet at 6'));
    await s.createDecoy(pin: pb(decoyPin));
    await s.setDuressPin(pb(duressPin));
    await vault.lock();
    final staging = await const MethodChannel('app.media/rec').invokeMethod<String>('stagingPath');
    await File('$staging/rec-test').writeAsBytes(Uint8List(5000));
    await const PlatformOutbox().arm(
      server: 'https://backup.invalid',
      tor: false,
      token: 'test-token',
      expires: DateTime.now().add(const Duration(days: 1)),
      armId: 'arm-test',
    );
    expect((await const PlatformOutbox().status()).armed, isTrue);
    expect(await AndroidDeviceBinding().keysPresent(), isTrue);
    // A file no version names, in every folder the app can write to; and a
    // decrypted export as versions before 3.4 left one.
    for (final d in await roots()) {
      await d.create(recursive: true);
      await File('${d.path}/unknown-future-file').writeAsString('erased by rule');
    }
    final downloads = await getDownloadsDirectory();
    await downloads!.create(recursive: true);
    await File('${downloads.path}/Interview notes.pdf').writeAsBytes(List.filled(4096, 7));
    say('before: ${(await listing()).join(', ')}');
    return vault.containerFile();
  }

  /// What must be true after an erase.
  Future<void> checkErased(WidgetTester t, File container, int size, String before) async {
    for (var i = 0; i < 600 && await PhoneEraser.pending(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await t.pump();
    }
    expect(await PhoneEraser.pending(), isFalse, reason: 'the erase finished');
    expect(await AndroidDeviceBinding().keysPresent(), isFalse, reason: 'the hardware keys are gone');
    expect(await VaultService().state(), InstallState.cleared);
    expect(await container.length(), size, reason: 'the container is kept at its size');
    expect(await head(container), isNot(before), reason: 'and overwritten');
    final staging = await const MethodChannel('app.media/rec').invokeMethod<String>('stagingPath');
    expect(Directory(staging!).listSync().whereType<File>(), isEmpty, reason: 'no staged recording');
    expect((await const PlatformOutbox().status()).armed, isFalse, reason: 'no queue state');
    final files = await listing();
    say('left in the app folder: ${files.join(', ')}');
    expect(files.where((f) => f.contains('unknown-future-file')), isEmpty, reason: 'erased by rule, in every folder');
    expect(files.where((f) => f.contains('Interview notes.pdf')), isEmpty, reason: 'an old decrypted export');
    expect(files.where((f) => f.contains('thumbnails.idx')), isEmpty, reason: 'no rollback state');
    expect(files.where((f) => f.contains('/rc/') || f.contains('/pv/') || f.contains('media_cache/')), isEmpty);
    expect(files.where((f) => f.contains('FlutterSecure')), isEmpty, reason: 'no lock screen counters, nor their key');
    // The hidden entrance does nothing.
    await tripleTapTitle(t);
    await settle(t, 1500);
    expect(find.byType(LockScreen), findsNothing, reason: 'no PIN screen anywhere');
    expect(find.byKey(const Key('setup-submit')), findsNothing, reason: 'no setup');
    say('hidden entrance does nothing');
    // The cover still trims a video.
    final dir = await getTemporaryDirectory();
    final src = File('${dir.path}/clip_${DateTime.now().microsecondsSinceEpoch}.mp4');
    await src.writeAsBytes(base64.decode(clipMp4Base64));
    final out = await VideoTrimmer.trim(Uri.file(src.path).toString(), const Duration(milliseconds: 1000),
        const Duration(milliseconds: 2500),
        mute: true);
    expect((await VideoTrimmer.info(out)).duration.inMilliseconds, inInclusiveRange(1300, 2600));
    expect(await VideoTrimmer.delete(out), isTrue, reason: 'only the clip made here is deleted');
    await src.delete();
    say('the cover trims a video');
    // No PIN opens the container (this makes new keys: done last).
    final c = VaultContainer(container, VaultCrypto(binding: AndroidDeviceBinding()));
    for (final p in [realPin, decoyPin, duressPin]) {
      expect(await c.unlockWithPin(pb(p)), isNull, reason: 'no PIN opens it: $p');
    }
    say('no PIN opens the container');
  }

  /// "Clear data": no container, no keys left over. A fresh vault works.
  Future<void> useAgain(File container) async {
    await container.delete();
    await const FlutterSecureStorage().deleteAll();
    final v = VaultService();
    expect(await v.state(), InstallState.none);
    await v.create(pin: pb('11223344'), initialChunks: 64);
    await v.lock();
    expect(await v.unlockWithPin(pb('11223344')), isNotNull, reason: 'a working fresh app');
    await v.lock();
    await container.delete();
    say('used again after clearing: a fresh vault works');
  }

  testWidgets('the duress PIN at the lock screen erases everything; the app is only the cover', skip: scenario != 'duress', (t) async {
    final container = await fillPhone();
    final size = await container.length();
    final before = await head(container);
    app.main();
    await tripleTapTitle(t);
    await waitFor(t, find.text('Unlock'));
    await settle(t, 500);
    await typePin(t, duressPin);
    await tap(t, find.text('Unlock'));
    await waitFor(t, find.byType(LockScreen), gone: true, seconds: 60);
    await waitFor(t, find.byKey(const Key('cover-title')));
    expect(find.text('Not recognised.'), findsNothing, reason: 'no wrong-PIN message');
    say('duress PIN typed: back on the cover');
    await checkErased(t, container, size, before);
    await useAgain(container);
  });

  testWidgets('erase everything from inside the vault, after its PIN', skip: scenario != 'inside', (t) async {
    final container = await fillPhone();
    final size = await container.length();
    final before = await head(container);
    app.main();
    await tripleTapTitle(t);
    await waitFor(t, find.text('Unlock'));
    await settle(t, 500);
    await typePin(t, realPin);
    await tap(t, find.text('Unlock'));
    await tap(t, find.byTooltip('Settings'));
    await settle(t, 400);
    await t.scrollUntilVisible(find.byKey(const Key('erase-everything')), 300,
        scrollable: find.byType(Scrollable).first, maxScrolls: 40);
    await tap(t, find.byKey(const Key('erase-everything')));
    await tap(t, find.byKey(const Key('erase-continue')));
    await waitFor(t, find.byKey(const Key('confirm-pin')));
    await settle(t, 400);
    await typePin(t, realPin);
    await tap(t, find.byKey(const Key('confirm-pin-ok')));
    await waitFor(t, find.byKey(const Key('cover-title')), seconds: 60);
    await waitFor(t, find.byTooltip('Settings'), gone: true);
    say('erased from inside: back on the cover');
    await checkErased(t, container, size, before);
    await useAgain(container);
  });

  testWidgets('an erase stopped right after the keys went is finished at the next start', skip: scenario != 'resume', (t) async {
    const ch = MethodChannel('app.media/clean');
    final container = await fillPhone();
    final size = await container.length();
    final before = await head(container);
    // The upload job also finishes a pending erase (scenario "job"): it
    // would race the start-up here, so this scenario has no queue.
    await const PlatformOutbox().stop();
    await ch.invokeMethod<bool>('eraseThroughKeys');
    expect(await PhoneEraser.pending(), isTrue);
    expect(await AndroidDeviceBinding().keysPresent(), isFalse, reason: 'the keys went first');
    expect(await VaultService().state(), InstallState.cleared, reason: 'already nothing opens');
    final staging = await const MethodChannel('app.media/rec').invokeMethod<String>('stagingPath');
    expect(File('$staging/rec-test').existsSync(), isTrue, reason: 'stopped before the files were shredded');
    final mid = await head(container);
    say('stopped after the keys: pending, keys gone, files not yet shredded');
    // The next start: the same code MainActivity.onCreate runs.
    await ch.invokeMethod<bool>('resumeAsAtStart');
    app.main();
    await waitFor(t, find.byKey(const Key('cover-title')));
    await checkErased(t, container, size, before);
    expect(await head(container), isNot(mid), reason: 'the next start overwrote it');
    await useAgain(container);
  });

  testWidgets('an erase stopped right after the keys went is finished by the upload job alone', skip: scenario != 'job', (t) async {
    const ch = MethodChannel('app.media/clean');
    final container = await fillPhone(); // the queue is armed: its job is scheduled
    final size = await container.length();
    final before = await head(container);
    await ch.invokeMethod<bool>('eraseThroughKeys');
    expect(await AndroidDeviceBinding().keysPresent(), isFalse);
    // No start-up runs here: only the job can finish it.
    await const PlatformOutbox().kick();
    for (var i = 0; i < 600 && await PhoneEraser.pending(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    expect(await PhoneEraser.pending(), isFalse, reason: 'the job finished it');
    expect(await head(container), isNot(before));
    say('the upload job finished the erase by itself');
    app.main();
    await waitFor(t, find.byKey(const Key('cover-title')));
    await checkErased(t, container, size, before);
    await useAgain(container);
  });
}
