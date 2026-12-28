// The hidden recorder's capture keys, on a device: volume-down takes a
// photo (every press another, also while a video records), volume-up
// starts a video with sound at once and up again stops it; a held button
// counts once; all of it again with the screen off; everything arrives
// sealed and moves into the vault as real photos and videos with sound.
//
// Run through tool/capture_keys_test.sh, which presses the keys when this
// test prints "[cap] ...".
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/camera/camera_quality.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/recorder/vault_recorder.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'support/pins.dart';

/// Hardware key events (an emulator with root, or a person): the phases
/// that need a button held down, or the screen off.
const hardwareKeys = bool.fromEnvironment('HARDWARE_KEYS', defaultValue: false);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('capture keys: photos, video, held button, screen off, import', (t) async {
    expect(await Permission.microphone.isGranted, isTrue, reason: 'the script grants the microphone');
    expect(await Permission.camera.isGranted, isTrue, reason: 'the script grants the camera');
    final base = await getTemporaryDirectory();
    final dir = await Directory('${base.path}/capture_it_${DateTime.now().microsecondsSinceEpoch}').create();
    final staging = Directory(await VaultRecorder.stagingPath());
    final stagedBefore = staging.listSync().map((e) => e.path).toSet();

    final svc = VaultService(storageDir: () async => dir);
    final session = await svc.create(pin: pb('capture-t1'), initialChunks: 512);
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
    var videos = 0;

    // ── Down: a photo, at once; every press another ──
    ask('down');
    await until((s) => s.photos == photos + 1, 'the first photo');
    photos++;
    ask('down down');
    await until((s) => s.photos == photos + 2, 'two more photos');
    photos += 2;
    var now = await VaultRecorder.status();
    expect(now.recording, isFalse, reason: 'volume-down must not start a recording');
    expect(now.video, isFalse);

    // ── Up: a video with sound, at once ──
    ask('up');
    await until((s) => s.recording && s.video, 'the video to start');
    await hold(3);
    // ── Down during the video: a photo, and the video goes on ──
    ask('down');
    await until((s) => s.photos == photos + 1, 'a photo while the video records');
    photos++;
    now = await VaultRecorder.status();
    expect(now.recording && now.video, isTrue, reason: 'the photo must not end the video');
    await hold(1);
    // ── Up again: the video stops ──
    ask('up');
    await until((s) => !s.recording && !s.video, 'the video to stop');
    videos++;

    if (hardwareKeys) {
      // ── A held button counts once ──
      ask('hold-down');
      // From the photo, not from the request: on a busy PC the press comes
      // seconds later, and the camera has to open again after the video.
      await until((s) => s.photos > photos, 'a photo from the held button');
      await hold(4);
      now = await VaultRecorder.status();
      expect(now.photos, photos + 1, reason: 'holding volume-down did not take exactly one photo');
      expect(now.recording, isFalse);
      photos++;

      // ── With the screen really off ──
      // And at the level "High": it has stereo sound, on any phone.
      await VaultRecorder.arm(pub, vibrate: false, alwaysListen: false, trigger: keys, quality: const CameraQuality(video: 'high'));
      await until((s) => s.armed && s.capture, 're-arming');
      ask('screen-off down');
      await until((s) => s.photos == photos + 1, 'a photo with the screen off', seconds: 60, pump: false);
      photos++;
      ask('up');
      await until((s) => s.recording && s.video, 'a video with the screen off', seconds: 60, pump: false);
      await hold(3, pump: false);
      ask('down');
      await until((s) => s.photos == photos + 1, 'a photo during the video with the screen off',
          seconds: 60, pump: false);
      photos++;
      now = await VaultRecorder.status();
      expect(now.recording && now.video, isTrue, reason: 'the photo must not end the video (screen off)');
      await hold(1, pump: false);
      ask('up');
      await until((s) => !s.recording && !s.video, 'the video to stop with the screen off',
          seconds: 60, pump: false);
      videos++;
      ask('wake');
      await hold(2, pump: false);
    }

    await VaultRecorder.disarm();
    await until((s) => !s.armed, 'disarming', pump: false);

    // ── Everything moves in: real photos and videos with sound, no audio ──
    final taken = photos - photos0;
    expect(await vault.importRecordings(), taken + videos);
    final items = svc.session!.entries.map((e) => e.item).toList();
    final shots = items.where((i) => i.category == ItemKind.image).toList();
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
    expect(items.where((i) => i.tags.contains('recording')), isEmpty, reason: 'an audio-only recording was made');
    final clips = items.where((i) => i.category == ItemKind.video).toList();
    expect(clips, hasLength(videos));
    expect(items, hasLength(taken + videos), reason: 'something other than photos and videos moved in');
    clips.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    for (final (i, v) in clips.indexed) {
      expect(v.title, contains(VaultProvider.whileLocked), reason: v.title);
      final mp4 = await svc.session!.readAll(svc.session!.entryById(v.id)!);
      final probe = await VaultRecorder.probeMedia(mp4);
      final tracks = (probe['tracks'] as List).cast<Map<Object?, Object?>>();
      expect(tracks.any((x) => (x['mime'] as String).startsWith('video/')), isTrue, reason: '${v.title} has no picture');
      expect(tracks.any((x) => (x['mime'] as String).startsWith('audio/')), isTrue, reason: '${v.title} has no sound');
      final sound = tracks.firstWhere((x) => (x['mime'] as String).startsWith('audio/'));
      expect((sound['channels'], sound['rate']), i == 0 ? (1, 44100) : (2, 48000), reason: '${v.title} at its level');
      // MediaMetadataRetriever reports the duration as text.
      expect(int.parse(probe['durationMs'] as String), greaterThan(1500), reason: v.title);
    }
    // ignore: avoid_print
    print('[cap] moved in: ${shots.length} photos (${shots.first.fileSizeBytes} B the first), '
        '${clips.length} videos (screen-off phases: $hardwareKeys)');

    // Nothing is left behind.
    expect(staging.listSync().map((e) => e.path).toSet().difference(stagedBefore), isEmpty);
    await svc.lock();
    await dir.delete(recursive: true);
  });
}
