// The hidden recorder's capture keys, on a device: volume-down takes a
// photo (every press another, also while recording), volume-up starts
// audio, up twice quickly makes it a video, up again stops; a held button
// counts once; all of it with the screen off; everything arrives sealed
// and moves into the vault as real photos, audio and video.
//
// Run through tool/capture_keys_test.sh, which presses the keys when this
// test prints "[cap] ...".
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/recorder/vault_recorder.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

/// Hardware key events (an emulator with root, or a person): the phases
/// that need a button held down, or the screen off.
const hardwareKeys = bool.fromEnvironment('HARDWARE_KEYS', defaultValue: false);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('capture keys: photos, audio, video, held button, screen off, import', (t) async {
    expect(await Permission.microphone.isGranted, isTrue, reason: 'the script grants the microphone');
    expect(await Permission.camera.isGranted, isTrue, reason: 'the script grants the camera');
    final base = await getTemporaryDirectory();
    final dir = await Directory('${base.path}/capture_it_${DateTime.now().microsecondsSinceEpoch}').create();
    final staging = Directory(await VaultRecorder.stagingPath());
    final stagedBefore = staging.listSync().map((e) => e.path).toSet();

    final svc = VaultService(storageDir: () async => dir);
    final session = await svc.create(pin: 'capture-test-1', initialChunks: 512);
    final vault = VaultProvider(vaultService: svc);
    final pub = await RecordingKeys.publicKey(session);
    const keys = TriggerSettings(capture: true);
    await t.pumpWidget(const MaterialApp(home: Scaffold(body: Center(child: Text('capture keys test')))));

    Future<RecorderStatus> until(bool Function(RecorderStatus) ok, String what, {int seconds = 30, bool pump = true}) async {
      final end = DateTime.now().add(Duration(seconds: seconds));
      while (true) {
        final s = await VaultRecorder.status();
        if (ok(s)) return s;
        if (DateTime.now().isAfter(end)) {
          fail('Timed out waiting for $what (armed=${s.armed} capture=${s.capture} recording=${s.recording} '
              'video=${s.video} photos=${s.photos} error=${s.error})');
        }
        if (pump) await t.pump(const Duration(milliseconds: 100));
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
    }

    Future<void> hold(int seconds, {bool pump = true}) async {
      final end = DateTime.now().add(Duration(seconds: seconds));
      while (DateTime.now().isBefore(end)) {
        if (pump) await t.pump(const Duration(milliseconds: 100));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }

    void ask(String what) {
      // ignore: avoid_print
      print('[cap] $what');
    }

    await VaultRecorder.arm(pub, vibrate: false, alwaysListen: true, trigger: keys);
    final armed = await until((s) => s.armed && s.capture, 'arming with the capture keys');
    final photos0 = armed.photos;
    var photos = photos0;

    // ── Down: a photo, at once; every press another ──
    ask('down');
    await until((s) => s.photos == photos + 1, 'the first photo');
    photos++;
    ask('down down');
    await until((s) => s.photos == photos + 2, 'two more photos');
    photos += 2;
    expect((await VaultRecorder.status()).recording, isFalse);

    // ── Up: audio, at once; down still takes photos; up stops ──
    ask('up');
    final audio = await until((s) => s.recording, 'audio to start');
    expect(audio.video, isFalse);
    await hold(2);
    ask('down');
    await until((s) => s.photos == photos + 1, 'a photo while audio records');
    photos++;
    expect((await VaultRecorder.status()).recording, isTrue, reason: 'the photo must not end the recording');
    ask('up');
    await until((s) => !s.recording, 'audio to stop');

    // ── Up twice quickly: video; down takes a photo from it; up stops ──
    ask('up up');
    await until((s) => s.recording && s.video, 'the video to start');
    await hold(3);
    ask('down');
    await until((s) => s.photos == photos + 1, 'a photo while video records');
    photos++;
    expect((await VaultRecorder.status()).video, isTrue, reason: 'the photo must not end the video');
    await hold(1);
    ask('up');
    await until((s) => !s.recording && !s.video, 'the video to stop');

    if (hardwareKeys) {
      // ── A held button counts once ──
      ask('hold-down');
      await hold(4);
      expect((await VaultRecorder.status()).photos, photos + 1, reason: 'holding the button took more than one photo');
      photos++;

      // ── With the screen really off ──
      await VaultRecorder.arm(pub, vibrate: false, alwaysListen: false, trigger: keys);
      await until((s) => s.armed && s.capture, 're-arming');
      ask('screen-off down');
      await until((s) => s.photos == photos + 1, 'a photo with the screen off', seconds: 60, pump: false);
      photos++;
      // Audio only here. The test's key presses arrive too slowly with the
      // screen off for two of them to land within half a second, so a video
      // started with the screen off is not covered by this test.
      ask('up');
      await until((s) => s.recording && !s.video, 'audio with the screen off', seconds: 60, pump: false);
      await hold(3, pump: false);
      ask('up');
      await until((s) => !s.recording, 'audio to stop with the screen off', seconds: 60, pump: false);
      ask('wake');
      await hold(2, pump: false);
    }

    await VaultRecorder.disarm();
    await until((s) => !s.armed, 'disarming', pump: false);

    // ── Everything moves in: real photos, one audio, the videos ──
    const expectedVideos = 1;
    final expectedAudio = hardwareKeys ? 2 : 1;
    final taken = photos - photos0;
    expect(await vault.importRecordings(), taken + expectedAudio + expectedVideos);
    final items = svc.session!.entries.map((e) => e.item).toList();
    final shots = items.where((i) => i.category == VaultCategory.image).toList();
    expect(shots, hasLength(taken));
    for (final shot in shots) {
      expect(shot.title, contains(VaultProvider.whileLocked), reason: 'the vault did not see it being taken');
      final bytes = await svc.session!.readAll(svc.session!.entryById(shot.id)!);
      expect(bytes[0] == 0xFF && bytes[1] == 0xD8, isTrue, reason: '${shot.title} is not a JPEG');
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      expect(frame.image.width, greaterThan(300), reason: shot.title);
      expect(frame.image.height, greaterThan(300), reason: shot.title);
      frame.image.dispose();
    }
    expect(items.where((i) => i.tags.contains('recording')), hasLength(expectedAudio));
    final videos = items.where((i) => i.category == VaultCategory.video).toList();
    expect(videos, hasLength(expectedVideos));
    for (final v in videos) {
      final mp4 = await svc.session!.readAll(svc.session!.entryById(v.id)!);
      final probe = await VaultRecorder.probeMedia(mp4);
      final tracks = (probe['tracks'] as List).cast<Map<Object?, Object?>>();
      expect(tracks.any((x) => (x['mime'] as String).startsWith('video/')), isTrue, reason: v.title);
      expect(tracks.any((x) => (x['mime'] as String).startsWith('audio/')), isTrue, reason: '${v.title} has no sound');
      expect((probe['durationMs'] as num).toInt(), greaterThan(1500), reason: v.title);
    }
    // ignore: avoid_print
    print('[cap] moved in: ${shots.length} photos (${shots.first.fileSizeBytes} B the first), $expectedAudio audio, ${videos.length} video');

    // The half second of audio a video replaces is not kept, and nothing
    // else is left behind.
    expect(staging.listSync().map((e) => e.path).toSet().difference(stagedBefore), isEmpty);
    await svc.lock();
    await dir.delete(recursive: true);
  });
}
