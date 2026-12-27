// How much of the sound a video of the vault's camera and the sound recorder
// lose, a minute at a time, on a phone or emulator that has much to do: the
// screen is drawn, and once every core is kept busy.
//
// Run: tool/device_test.sh integration_test/sound_device_test.dart <device-id>
// Uses a throwaway vault in the app's temp folder.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/recorder/vault_recorder.dart';
import 'package:gesture_unlock/screens/camera_screen.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/text/texts.g.dart';
import 'package:gesture_unlock/vault/vault_index.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import 'support/mp4_track.dart';
import 'support/pins.dart';

// ignore: avoid_print
void say(Object? s) => print('[sound] $s');

const minute = Duration(seconds: 60);

/// Keeps one core busy.
void spin(Duration d) {
  for (final c = Stopwatch()..start(); c.elapsed < d;) {}
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late VaultService svc;
  late VaultProvider vault;

  setUpAll(() async {
    expect(await Permission.camera.isGranted && await Permission.microphone.isGranted, isTrue, reason: 'the script grants them');
    final base = await getTemporaryDirectory();
    final dir = await Directory('${base.path}/sound_it_${DateTime.now().microsecondsSinceEpoch}').create();
    svc = VaultService(storageDir: () async => dir);
    await svc.create(pin: pb('48291357'), initialChunks: 256);
    vault = VaultProvider(vaultService: svc);
    await vault.loadVault();
  });
  tearDownAll(() => svc.lock());

  Finder key(String k) => find.byKey(Key(k));
  bool there(String k) => key(k).evaluate().isNotEmpty;

  Future<void> waitFor(WidgetTester t, bool Function() ok, String what, {int seconds = 40}) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    while (!ok()) {
      if (DateTime.now().isAfter(end)) fail('Timed out waiting for $what');
      await t.pump(const Duration(milliseconds: 100));
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
  }

  Future<void> hold(WidgetTester t, Duration d) async {
    for (final c = Stopwatch()..start(); c.elapsed < d;) {
      await t.pump(const Duration(milliseconds: 100));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  }

  List<IndexEntry> of(String tag) => [for (final e in svc.session!.entries) if (e.item.tags.contains(tag)) e];

  testWidgets('the camera, three times a minute', (t) async {
    await t.pumpWidget(MultiProvider(
      providers: [
        Provider<VaultService>.value(value: svc),
        ChangeNotifierProvider.value(value: vault),
        ChangeNotifierProvider(create: (_) => UnlockProvider(vaultService: svc)),
      ],
      child: const MaterialApp(home: CameraScreen()),
    ));
    await waitFor(t, () => find.byType(Texture).evaluate().isNotEmpty, 'the preview');
    for (var i = 1; i <= 3; i++) {
      await t.tap(key('camera-video'));
      await waitFor(t, () => there('camera-timer'), 'the video');
      await hold(t, minute);
      await t.tap(key('camera-stop'));
      final saved = find.textContaining(Tx.videoSavedToTheVault);
      await waitFor(t, () => saved.evaluate().isNotEmpty, 'it to be in the vault');
      final told = (saved.evaluate().first.widget as Text).data!;
      expect(of('camera'), hasLength(i));
      final e = of('camera').reduce((a, b) => a.item.createdAt.isAfter(b.item.createdAt) ? a : b);
      final mp4 = await svc.session!.readAll(e), picture = Track.of(mp4, 'vide'), sound = Track.of(mp4, 'soun');
      final (:gaps, :atEnd) = soundMissing(picture, sound);
      final inGaps = gaps.fold(0.0, (a, b) => a + b), said = saidMissing(e.item.title);
      say('camera $i: "${e.item.title}", ${picture.steps.length} pictures in ${picture.lasts.round()} ms; '
          'missing ${inGaps.round()} ms of the sound, in ${gaps.length} gaps, the longest ${gaps.fold(0.0, max).round()} ms; '
          'it ends ${atEnd.round()} ms before the last picture (which is shown for ${picture.steps.last.round()} ms); its name says ${said.round()} ms');
      // Up to 300 ms at the end are not told; 150 for what is rounded.
      expect(said, greaterThan(inGaps + (atEnd > 450 ? atEnd : 0) - 150), reason: 'the name says how much is missing');
      await waitFor(t, () => there('camera-video'), 'the camera');
      say('camera $i: the app says "$told"');
    }
    await t.pumpWidget(const SizedBox());
    await hold(t, const Duration(seconds: 2));
  }, timeout: const Timeout(Duration(minutes: 6)));

  testWidgets('the sound recorder, left alone and on a busy phone', (t) async {
    final pub = await RecordingKeys.publicKey(svc.session!);
    Future<void> until(bool Function(RecorderStatus) ok) async {
      final end = DateTime.now().add(const Duration(seconds: 30));
      while (!ok(await VaultRecorder.status())) {
        if (DateTime.now().isAfter(end)) fail('Timed out waiting for the recorder');
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }

    for (final busy in [false, true]) {
      await VaultRecorder.record(pub);
      await until((s) => s.recording);
      final cores = busy ? Platform.numberOfProcessors * 2 : 0;
      for (var i = 0; i < cores; i++) {
        unawaited(Isolate.spawn(spin, minute));
      }
      await Future<void>.delayed(minute);
      await VaultRecorder.stop();
      await until((s) => !s.recording);
      expect(await vault.importRecordings(startedHere: true), 1);
      final VaultItem item = of('recording').reduce((a, b) => a.item.createdAt.isAfter(b.item.createdAt) ? a : b).item;
      say('recorder${busy ? ', $cores loops beside it' : ''}: "${item.title}", ${item.fileSizeBytes} bytes; '
          'missing ${vault.soundMissing.inMilliseconds} ms by the app\'s own count');
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
