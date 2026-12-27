// The vault camera's quality levels and controls on a phone or emulator,
// without a screen: every photo and video level the camera offers is taken
// and looked at (size, codec, sound), zoom, brightness, focus, flash and
// light are compared with what the camera itself reports for the pictures
// it then takes, a raw photo and a recording cut into parts move into the
// vault, nothing on the storage is readable meanwhile, what a full vault
// can't take waits and moves in once there is room, and a camera another app
// takes away leaves the recording kept.
//
// What this camera doesn't offer isn't tested; the lines "[ctl] ..." say
// what was. Run through tool/camera_controls_test.sh, which opens the
// phone's own camera app when this prints "[ctl] take".
//
// Uses a throwaway vault in the app's temp folder.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/camera/camera_quality.dart';
import 'package:gesture_unlock/camera/vault_camera.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/recorder/vault_recorder.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/shells/piece_sizes.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/vault/vault_index.dart';
import 'package:gesture_unlock/viewers/image_view.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

import 'support/pins.dart';

// ignore: avoid_print
void say(Object? s) => print('[ctl] $s');

/// Width and height as the JPEG's own header says.
(int, int) jpegSize(Uint8List j) {
  for (var i = 2; i + 9 < j.length;) {
    final m = j[i + 1];
    if (m >= 0xC0 && m <= 0xC2) return ((j[i + 7] << 8) | j[i + 8], (j[i + 5] << 8) | j[i + 6]);
    i += 2 + ((j[i + 2] << 8) | j[i + 3]);
  }
  return (0, 0);
}

/// The first directory of a TIFF (which a DNG is): tag to value or offset.
Map<int, int> tiffTags(Uint8List t) {
  final d = ByteData.sublistView(t);
  final e = t[0] == 0x49 ? Endian.little : Endian.big;
  expect(d.getUint16(2, e), 42, reason: 'a TIFF');
  final at = d.getUint32(4, e);
  return {
    for (var i = 0; i < d.getUint16(at, e); i++)
      d.getUint16(at + 2 + 12 * i, e): switch (d.getUint16(at + 4 + 12 * i, e)) {
        3 => d.getUint16(at + 10 + 12 * i, e),
        1 => d.getUint8(at + 10 + 12 * i),
        _ => d.getUint32(at + 10 + 12 * i, e),
      },
  };
}

bool holds(Uint8List hay, List<int> needle) {
  outer:
  for (var i = 0; i + needle.length <= hay.length; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (hay[i + j] != needle[j]) continue outer;
    }
    return true;
  }
  return false;
}

/// How long each picture of an MP4 is shown, in milliseconds, and the numbers
/// of those that stand on their own: its "stts" and "stss" boxes, of the
/// track that has "vmhd" (the picture's).
({List<double> times, List<int> keys}) pictures(Uint8List mp4) {
  final d = ByteData.sublistView(mp4);
  int find(String box, int from) {
    final n = latin1.encode(box);
    for (var i = from; i + 4 <= mp4.length; i++) {
      if (mp4[i] == n[0] && mp4[i + 1] == n[1] && mp4[i + 2] == n[2] && mp4[i + 3] == n[3]) return i;
    }
    return -1;
  }

  // (The boxes are looked for after "moov", not in the pictures.)
  final moov = find('moov', 0), track = find('vmhd', moov);
  expect(moov >= 0 && track > moov, isTrue, reason: 'an MP4 with pictures');
  var mdhd = find('mdhd', moov);
  for (var next = mdhd; next >= 0 && next < track; next = find('mdhd', next + 4)) {
    mdhd = next;
  }
  final scale = d.getUint32(mdhd + (mp4[mdhd + 4] == 1 ? 24 : 16));
  final stts = find('stts', track), out = <double>[];
  for (var i = 0; i < d.getUint32(stts + 8); i++) {
    final n = d.getUint32(stts + 12 + 8 * i), ms = d.getUint32(stts + 16 + 8 * i) * 1000 / scale;
    out.addAll(List.filled(n, ms));
  }
  final stss = find('stss', track);
  return (times: out, keys: [for (var i = 0; i < d.getUint32(stss + 8); i++) d.getUint32(stss + 12 + 4 * i) - 1]);
}

List<double> pictureTimes(Uint8List mp4) => pictures(mp4).times;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const camera = MethodChannel('app.media/camera');

  testWidgets('camera: levels, controls, raw, parts', (t) async {
    expect(await Permission.camera.isGranted, isTrue, reason: 'the script grants the camera');
    final base = await getTemporaryDirectory();
    final dir = await Directory('${base.path}/controls_it_${DateTime.now().microsecondsSinceEpoch}').create();
    final staging = Directory(await VaultRecorder.stagingPath());
    final before = staging.listSync().map((e) => e.path).toSet();
    List<File> staged() => [for (final f in staging.listSync().whereType<File>()) if (!before.contains(f.path)) f];

    final svc = VaultService(storageDir: () async => dir);
    await svc.create(pin: pb('control-t1'), initialChunks: 512);
    final vault = VaultProvider(vaultService: svc);
    final s = svc.session!;
    final pub = await RecordingKeys.publicKey(s);
    final emulator = RegExp('ranchu|goldfish').hasMatch('${(await Process.run('getprop', ['ro.hardware'])).stdout}');

    Future<CameraInfo> open(
        {bool video = false, bool both = false, CameraQuality quality = CameraQuality.standard, bool front = false}) async {
      final c = await VaultCamera.open(video: video, both: both, quality: quality, front: front);
      await t.pumpWidget(MaterialApp(home: Texture(textureId: c.textureId)));
      await VaultCamera.settle();
      return c;
    }

    Future<Map<String, Object?>> applied() async => (await camera.invokeMapMethod<String, Object?>('applied'))!;

    /// Goes on filming until [enough]. Not for a fixed time: a slow emulator
    /// needs a second and more for its first picture.
    Future<VideoStatus> filming(String what, bool Function(VideoStatus st) enough) async {
      final w = Stopwatch()..start();
      while (true) {
        final st = await VaultCamera.videoStatus();
        expect(st.recording, isTrue, reason: what);
        expect(st.ended, isNull, reason: what);
        if (enough(st)) return st;
        expect(w.elapsed, lessThan(const Duration(seconds: 60)), reason: '$what: only ${st.duration}, part ${st.part}');
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }

    // ── 0. How long until there is a picture ──
    // Without a screen, so without what Flutter needs to show one.
    Future<void> times(String what, Future<void> Function(void Function(String step) step) run) async {
      await VaultCamera.close();
      final w = Stopwatch()..start();
      final steps = <String>[];
      var last = 0;
      await run((step) {
        steps.add('$step ${w.elapsedMilliseconds - last}');
        last = w.elapsedMilliseconds;
      });
      say('time, $what: ${w.elapsedMilliseconds} ms (${steps.join(', ')})');
    }

    for (var i = 0; i < 3; i++) {
      await times('to a photo', (step) async {
        await VaultCamera.open();
        step('open');
        await VaultCamera.settle();
        step('settle');
        await VaultCamera.photo();
        step('photo');
      });
      await times('to a photo at a focused place', (step) async {
        await VaultCamera.open();
        step('open');
        await VaultCamera.focus(.5, .5);
        step('focus');
        await VaultCamera.photo();
        step('photo');
      });
      await times('to a video', (step) async {
        await VaultCamera.open(video: true);
        step('open');
        await VaultCamera.startVideo(pub);
        step('start');
        while ((await VaultCamera.videoStatus()).duration == Duration.zero) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        step('two pictures encoded');
      });
      await VaultCamera.stopVideo();
    }
    await vault.importRecordings(startedHere: true);

    // ── 1. What it offers ──
    var c = await open(quality: const CameraQuality(photo: 'full', raw: true));
    final o = c.offers;
    say('photo sizes ${o.photoLevels}, raw ${o.raw}');
    say('zoom ${o.zoomMin} to ${o.zoomMax}, stops ${o.zoomStops}, other lenses ${o.lenses}');
    say('light levels ${o.lightLevels}, flash ${c.hasFlash}, focus ${o.canFocus}, '
        'brightness ${o.brightnessMin}..${o.brightnessMax} by ${o.brightnessStep}, 10 bit ${o.tenBit}, less processing ${o.lessProcessed}');
    for (final e in o.videoLevels.entries) {
      final v = e.value;
      say('video ${e.key}: ${v.width}x${v.height} ${v.fps} fps, H.265 ${v.hevc}, ${v.bitRate} bit/s, stereo ${v.stereo}, room for ${v.left}');
      expect(v.left, greaterThan(Duration.zero));
    }
    expect(o.videoLevels.keys, containsAll(<String>['small', 'standard']));
    expect(o.photoLevels.keys, CameraQuality.photoLevels);
    expect(o.zoomStops, contains(1.0));
    expect(c.raw, o.raw != null, reason: 'raw photos are on if this camera makes any');

    // ── 2. The controls, by the camera's own account ──
    var a = await applied();
    say('at first $a');
    expect(a['flashMode'], 0, reason: 'flash and light are off when it opens');
    if (o.zoomMax > 1) {
      await VaultCamera.zoom(1.3);
      await VaultCamera.zoom(o.zoomMax); // only the last counts
      final z = await applied();
      final crop = (z['crop'] as List).cast<int>(), whole = (a['crop'] as List).cast<int>();
      final by = z['zoom'] != null && (z['zoom'] as double) > 1.01
          ? z['zoom'] as double
          : (whole[2] - whole[0]) / (crop[2] - crop[0]);
      say('zoomed: ${z['zoom']}, crop $crop');
      expect(by, closeTo(o.zoomMax, o.zoomMax * .03));
      await VaultCamera.zoom(1);
      expect((await applied())['zoom'] ?? 1.0, closeTo(1, .01));
    }
    if (o.brightnessMax > 0) {
      expect(await VaultCamera.brightness(o.brightnessMax + 50), o.brightnessMax, reason: 'no more than there is');
      expect((await applied())['brightness'], o.brightnessMax);
      expect(await VaultCamera.brightness(0), 0);
      expect((await applied())['brightness'], 0);
    }
    if (o.canFocus) {
      final found = await VaultCamera.focus(.25, .25, hold: true);
      final f = await applied();
      say('held at a quarter: found focus $found, $f');
      await Future<void>.delayed(const Duration(seconds: 6));
      final later = await applied();
      expect(later['aeRegions'], f['aeRegions'], reason: 'held: still there after six seconds');
      expect(later['aeLock'], f['aeLock']);
      await VaultCamera.followFocus();
      final free = await applied();
      expect(free['afMode'], a['afMode']);
      expect(free['aeLock'], isNot(true));
      await VaultCamera.focus(.75, .75);
      await Future<void>.delayed(const Duration(seconds: 6));
      expect((await applied())['afMode'], a['afMode'], reason: 'tapped: it follows the scene again after five seconds');
    }
    if (o.lightLevels > 0) {
      expect(await VaultCamera.torch(true, strength: .4), isTrue);
      expect((await applied())['flashMode'], 2, reason: 'the light is on');
      expect(await VaultCamera.torch(false), isFalse);
      expect((await applied())['flashMode'], 0);
      for (final (mode, ae) in [('on', 3), ('auto', 2)]) {
        expect(await VaultCamera.flash(mode), mode);
        expect((await applied())['aeMode'], ae);
        expect((await VaultCamera.photo()).data.length, greaterThan(1000));
      }
      // Opened again: off, whatever it was.
      c = await open(quality: const CameraQuality(photo: 'full', raw: true));
      expect((await applied())['aeMode'], 1);
    } else {
      expect(await VaultCamera.flash('on'), 'off', reason: 'there is none');
      expect(await VaultCamera.torch(true), isFalse);
    }

    // ── 3. A raw photo beside the JPEG ──
    if (o.raw != null) {
      final p = await VaultCamera.photo(publicKey: pub);
      expect(p.rawError, isNull);
      expect(p.raw, isNotNull);
      final file = staged().single;
      final sealed = await file.readAsBytes();
      // A DNG's values are plain 16-bit numbers and its tags plain text.
      expect(holds(sealed, latin1.encode('Exif')), isFalse);
      expect(holds(sealed, [0x49, 0x49, 42, 0]) && holds(sealed, latin1.encode(Platform.operatingSystem)), isFalse);
      expect(await vault.importRecordings(startedHere: true), 1);
      expect(staged(), isEmpty);
      final e = s.entries.singleWhere((e) => e.item.title.endsWith('.dng'));
      expect(e.item.category, ItemKind.image);
      final dng = await s.readAll(e);
      final tags = tiffTags(dng);
      say('raw ${e.item.title}: ${dng.length} bytes sealed as ${sealed.length}, tags ${tags.keys.length}, located ${p.located}');
      expect((tags[256], tags[257]), (o.raw!.width, o.raw!.height));
      expect(tags.containsKey(50706), isTrue, reason: 'its DNG version');
      expect(tags.containsKey(274), isTrue, reason: 'which way up');
      expect(tags.containsKey(34853), p.located, reason: 'where, exactly if the JPEG says so too');
      try {
        final img = await ImageSandbox.decode(Uint8List.fromList(dng));
        say('the viewer shows it as ${img.width}x${img.height}');
        img.dispose();
      } catch (err) {
        say('the viewer cannot show it: $err');
      }
      // Without a key there is only the JPEG.
      expect((await VaultCamera.photo()).raw, isNull);
      expect(staged(), isEmpty);
    } else {
      say('no raw photos with this camera: not tested');
    }

    // ── 4. Every photo size ──
    for (final level in CameraQuality.photoLevels) {
      c = await open(quality: CameraQuality(photo: level, lessProcessed: level == 'full'));
      final p = await VaultCamera.photo();
      final (w, h) = jpegSize(p.data);
      say('photo $level: ${w}x$h, ${p.data.length} bytes');
      expect({w, h}, {c.photo!.width, c.photo!.height}, reason: 'as large as it said');
      expect(c.photo, o.photoLevels[level], reason: 'as offered');
    }
    if (o.lessProcessed) {
      a = await applied();
      say('less processing: noise reduction ${a['noiseReduction']}, edges ${a['edge']}');
      expect(a['noiseReduction'] == 0 || a['edge'] == 0, isTrue);
    }

    // ── 5. Every video level, and one cut into parts ──
    Future<List<(IndexEntry, Map<String, Object?>)>> record(String level, {int seconds = 3, int parts = 1, int? partBytes}) async {
      c = await open(video: true, quality: CameraQuality(video: level));
      final had = s.entries.map((e) => e.item.id).toSet();
      final r = (await camera.invokeMapMethod<String, Object?>('startVideo', {'key': pub, 'audio': true, 'partBytes': ?partBytes}))!;
      final st = await filming(level, (st) => st.duration >= Duration(seconds: seconds) && st.part >= parts);
      expect(st.left, greaterThan(const Duration(minutes: 1)));
      expect(st.bytes, greaterThan(1000));
      expect(st.rate, greaterThan(0));
      if (partBytes == null) {
        expect((await VaultRecorder.pending()).map((p) => p.id), isNot(contains(r['id'])),
            reason: 'a file being written is never offered for import');
      }
      for (final f in staged()) {
        final head = await f.openRead(0, 1 << 16).expand((b) => b).toList();
        expect(holds(Uint8List.fromList(head), latin1.encode('video/')), isFalse, reason: 'sealed');
      }
      say('$level: ${st.duration.inMilliseconds} ms, part ${st.part}, stalled ${st.stalled.inMilliseconds} ms, hot ${st.hot}');
      expect((await VaultCamera.stopVideo())!.error, isNull);
      await vault.importRecordings(startedHere: true);
      expect(staged(), isEmpty);
      final v = [for (final e in s.entries) if (!had.contains(e.item.id)) e]
        ..sort((x, y) => x.item.title.length.compareTo(y.item.title.length));
      return [for (final e in v) (e, await VaultRecorder.probeMedia(await s.readAll(e)))];
    }

    for (final e in o.videoLevels.entries) {
      final want = e.value;
      final (entry, probe) = (await record(e.key)).single;
      final tracks = (probe['tracks'] as List).cast<Map<Object?, Object?>>();
      final v = tracks.firstWhere((x) => '${x['mime']}'.startsWith('video/'));
      final snd = tracks.where((x) => '${x['mime']}'.startsWith('audio/')).firstOrNull;
      say('${e.key}: ${entry.byteLength} bytes, $probe');
      expect(v['mime'], want.hevc ? 'video/hevc' : 'video/avc');
      expect((v['width'], v['height']), (want.width, want.height));
      expect(probe['frame'], isNotNull, reason: 'a frame decodes');
      expect(snd, isNotNull, reason: 'with sound');
      if (want.stereo) expect(snd!['rate'], 48000);
    }

    final parts = await record('small', seconds: 8, parts: 2, partBytes: 200000);
    for (final (e, probe) in parts) {
      say('${e.item.title}: ${e.byteLength} bytes, ${probe['durationMs']} ms, a frame ${probe['frame']}');
      expect(probe['frame'], isNotNull, reason: 'each part plays by itself');
    }
    expect(parts.length, greaterThan(1));
    expect(parts.last.$1.item.title, contains('(part '));

    // ── 5b. Photos during a video ──
    /// The newest item, once what was recorded has moved in.
    Future<(IndexEntry, Uint8List)> newest(Set<String> had) async {
      await vault.importRecordings(startedHere: true);
      final e = s.entries.singleWhere((e) => !had.contains(e.item.id) && e.item.category == ItemKind.video);
      return (e, await s.readAll(e));
    }

    Set<String> ids() => s.entries.map((e) => e.item.id).toSet();
    for (final level in o.videoLevels.keys) {
      c = await open(both: true, quality: CameraQuality(video: level));
      final size = await VaultCamera.videoPhoto(level);
      final had = ids();
      // Without a photo first, to see how even the pictures are by themselves.
      var gaps = <double>[], alone = 0.0;
      for (final photos in [false, true]) {
        final before = ids();
        final r = (await camera.invokeMapMethod<String, Object?>('startVideo', {'key': pub, 'audio': true}))!;
        expect(r['photo'], size == null ? isNull : [size.width, size.height], reason: 'as was said before the video');
        await filming(level, (st) => st.duration >= const Duration(seconds: 2));
        if (photos && size != null) {
          final w = Stopwatch()..start(), took = <int>[];
          for (var i = 0; i < 3; i++) {
            final p = await VaultCamera.photo();
            took.add(w.elapsedMilliseconds);
            w.reset();
            expect(jpegSize(p.data), anyOf((size.width, size.height), (size.height, size.width)));
          }
          for (final spoil in ['refused', 'late', 'given up']) {
            await expectLater(camera.invokeMethod('photo', {'spoil': spoil}), throwsA(isA<PlatformException>()), reason: spoil);
            expect((await VaultCamera.videoStatus()).ended, isNull, reason: 'a photo that is $spoil ends nothing');
          }
          expect((await VaultCamera.photo()).data.length, greaterThan(1000), reason: 'and the next one is taken');
          say('$level: photos during it ${size.width}x${size.height}, shared ${r['shared']}, after $took ms');
        } else if (photos) {
          await expectLater(VaultCamera.photo(), throwsA(isA<PlatformException>()));
          expect((await VaultCamera.videoStatus()).ended, isNull);
          say('$level: no photos during it with this camera');
        }
        final had = (await VaultCamera.videoStatus()).duration;
        final st = await filming(level, (st) => st.duration >= had + const Duration(seconds: 1));
        expect((await VaultCamera.stopVideo())!.error, isNull);
        final (_, mp4) = await newest(before);
        final probe = await VaultRecorder.probeMedia(mp4);
        expect(probe['frame'], isNotNull);
        final want = o.videoLevels[level]!.fps, rate = pictureTimes(mp4).length * 1000 / int.parse(probe['durationMs'] as String);
        say('$level, ${photos ? 'with photos' : 'without'}: ${rate.toStringAsFixed(1)} pictures a second of $want');
        // An emulator is as fast as the computer lets it be: there only the
        // two are compared.
        if (!emulator) expect(rate, greaterThan(want * .95), reason: 'as many as the level says');
        photos && size != null ? expect(rate, greaterThan(alone * .8), reason: 'photos do not slow it down') : alone = rate;
        final times = pictureTimes(mp4)..sort();
        final usual = times[times.length ~/ 2], lost = times.where((ms) => ms > usual * 1.6).length;
        say('$level, ${photos ? 'with photos' : 'without'}: ${times.length} pictures in ${probe['durationMs']} ms '
            '(recorder: ${st.duration.inMilliseconds}), usual ${usual.toStringAsFixed(1)} ms, longest ${times.last.toStringAsFixed(1)}, '
            '$lost longer than 1.6 times that; prepare ${r['prepareMs']} ms, session ${r['sessionMs']} ms');
        if (!photos) gaps = times;
        if (photos && size != null) {
          // An emulator drops pictures by itself: no more than twice the
          // longest it had without a photo, and half a second.
          expect(times.last, lessThan(gaps.last * 2 + 500), reason: 'the video did not stand still for a photo');
        }
      }
      expect(ids().length, had.length + 2);
      // An ordinary photo right after it.
      expect((await VaultCamera.photo()).data.length, greaterThan(1000));
    }

    // Stopped with a photo under way: pictures and sound end together.
    c = await open(both: true, quality: const CameraQuality(video: 'standard'));
    if (await VaultCamera.videoPhoto('standard') != null) {
      final before = ids();
      await VaultCamera.startVideo(pub);
      await filming('with a photo at the end', (st) => st.duration >= const Duration(seconds: 3));
      final last = VaultCamera.photo();
      expect((await VaultCamera.stopVideo())!.error, isNull);
      expect((await last).data.length, greaterThan(1000), reason: 'the photo just asked for counts');
      final (_, mp4) = await newest(before);
      final tracks = ((await VaultRecorder.probeMedia(mp4))['tracks'] as List).cast<Map<Object?, Object?>>();
      final ms = pictureTimes(mp4).fold(0.0, (a, b) => a + b);
      say('stopped with a photo under way: ${ms.round()} ms of pictures, tracks $tracks');
      for (final x in tracks) {
        if ('${x['mime']}'.startsWith('audio/')) expect((x['durationUs'] as num) / 1000, closeTo(ms, 400), reason: 'sound and pictures end together');
      }
    }

    // ── 5c. The seconds before a video ──
    c = await open(both: true, quality: const CameraQuality(video: 'standard'));
    var b = await VaultCamera.secondsBefore(true);
    say('seconds before: on ${b.on}, keeps ${b.keeps.inMilliseconds} ms, sound ${b.sound}, off ${b.off}');
    if (b.on) {
      // For longer than it keeps, counted from when it is as much as that.
      Future<Map<String, Object?>> status() async => (await camera.invokeMapMethod<String, Object?>('earlyStatus'))!;
      final since = Stopwatch()..start();
      while (((await status())['lengthMs'] as int) < b.keeps.inMilliseconds) {
        expect(since.elapsed, lessThan(const Duration(seconds: 60)), reason: '${await status()}');
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      await Future<void>.delayed(const Duration(seconds: 6));
      final kept = await status();
      say('kept after ${since.elapsedMilliseconds} ms: $kept');
      expect(staged(), isEmpty, reason: 'nothing of it is on the storage');
      expect(kept['lengthMs'], greaterThanOrEqualTo(b.keeps.inMilliseconds));
      final had = ids();
      final w = Stopwatch()..start();
      final r = await VaultCamera.startVideo(pub);
      say('a video with ${r.before.inMilliseconds} ms before it began within ${w.elapsedMilliseconds} ms');
      expect(r.before, greaterThan(const Duration(seconds: 3)));
      final pressedAt = DateTime.now();
      await filming('after the seconds before', (st) => st.duration >= r.before + const Duration(seconds: 2));
      expect((await VaultCamera.stopVideo())!.error, isNull);
      final (e, mp4) = await newest(had);
      final probe = await VaultRecorder.probeMedia(mp4);
      say('$probe');
      // No more was kept than it takes to begin with a picture that stands on
      // its own: from the second of these on it was too little. They come
      // after as many pictures as the level has in a second, however long an
      // emulator needs for them.
      final p = pictures(mp4), second = p.keys.length > 1 ? p.keys[1] : p.times.length;
      final group = p.times.take(second).fold(0.0, (a, b) => a + b);
      say('kept ${r.before.inMilliseconds} ms, the first $second pictures of it last ${group.round()} ms');
      expect(p.keys.first, 0);
      expect(r.before.inMilliseconds - group, lessThan(b.keeps.inMilliseconds + 50), reason: 'no more than that');
      expect(second, lessThanOrEqualTo(o.videoLevels['standard']!.fps + 1), reason: 'one stands on its own every second');
      expect(int.parse(probe['durationMs'] as String), greaterThan(r.before.inMilliseconds + 1000));
      expect(probe['frame'], isNotNull, reason: 'it begins with a picture that stands on its own');
      expect((probe['tracks'] as List).length, r.audio ? 2 : 1);
      expect(pressedAt.difference(e.item.createdAt).inMilliseconds, greaterThan(2500), reason: 'it says when it began, not when it was pressed');
      // The next ones are kept by themselves; a photo is taken beside them.
      b = await VaultCamera.secondsBeforeStatus();
      expect(b.on, isTrue);
      await Future<void>.delayed(const Duration(seconds: 1));
      expect((await VaultCamera.photo()).data.length, greaterThan(1000));
      expect((await VaultCamera.secondsBeforeStatus()).on, isTrue);
      b = await VaultCamera.secondsBefore(false);
      expect(b.on, isFalse);
      expect(staged(), isEmpty, reason: 'thrown away');
      expect((await VaultCamera.photo()).data.length, greaterThan(1000));
    }

    // ── 6. A vault without room: what does not fit waits, over a restart too ──
    final smallDir = await Directory('${dir.path}/small').create();
    VaultService small() => VaultService(
          crypto: VaultCrypto(binding: AndroidDeviceBinding(), growChunks: 4, pieceSizes: PieceSizes(capBytes: 4 * 1024 * 1024)), // 3 MiB of data
          storageDir: () async => smallDir,
        );
    var svc2 = small();
    await svc2.create(pin: pb('small-t1'), initialChunks: 16);
    var vault2 = VaultProvider(vaultService: svc2);
    final pub2 = await RecordingKeys.publicKey(svc2.session!);
    final filler = VaultItem(
      id: 'filler', title: 'filler', category: ItemKind.document, mimeType: 'application/octet-stream', //
      fileSizeBytes: 0, createdAt: DateTime.now(), updatedAt: DateTime.now(),
    );
    // Room for about one part.
    await svc2.session!.importBytes(Uint8List(await svc2.session!.roomLeft() - 350000), filler);
    await open(video: true, quality: const CameraQuality(video: 'small'));
    await camera.invokeMethod('startVideo', {'key': pub2, 'audio': true, 'partBytes': 200000});
    await filming('more than there is room for', (st) => st.duration >= const Duration(seconds: 8) && st.part >= 3);
    expect((await VaultCamera.stopVideo())!.error, isNull);
    final all = staged().length;
    final now = await vault2.importRecordings(startedHere: true);
    await open();
    // Larger than the little that is kept for the vault's index.
    final shot = Uint8List.fromList([...(await VaultCamera.photo()).data, ...Uint8List(300000)]);
    // The last bit of room goes, then the photo finds none.
    final left = await svc2.session!.roomLeft();
    if (left > 0) {
      await svc2.session!.importBytes(
        Uint8List(left),
        VaultItem(
          id: 'filler2', title: 'filler', category: ItemKind.document, mimeType: 'application/octet-stream', //
          fileSizeBytes: 0, createdAt: DateTime.now(), updatedAt: DateTime.now(),
        ),
      );
    }
    expect(await vault2.importPhoto(shot), isNull);
    say('full vault: $now of $all parts moved in, ${vault2.waitingForRoom.value.count} files wait with '
        '${vault2.waitingForRoom.value.bytes} bytes');
    expect(now, lessThan(all));
    expect(vault2.waitingForRoom.value.count, all - now + 1);
    expect(staged().length, all - now + 1);

    await svc2.lock();
    vault2.dispose();
    svc2 = small();
    vault2 = VaultProvider(vaultService: svc2);
    expect(await svc2.unlockWithPin(pb('small-t1')), isNotNull);
    await vault2.importRecordings();
    expect(vault2.waitingForRoom.value.count, all - now + 1, reason: 'still no room');
    await vault2.deleteItem(filler);
    for (var i = 0; i < 100 && staged().isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    expect(staged(), isEmpty, reason: 'all of it moved in by itself');
    final s2 = svc2.session!;
    final clips = [for (final e in s2.entries) if (e.item.category == ItemKind.video) e];
    expect(clips, hasLength(all));
    for (final e in clips) {
      expect((await VaultRecorder.probeMedia(await s2.readAll(e)))['frame'], isNotNull, reason: e.item.title);
    }
    expect(await s2.readAll(s2.entries.singleWhere((e) => e.item.category == ItemKind.image)), shot);
    say('after a new start and with room: ${clips.length} parts, the photo as it was');
    await svc2.lock();
    vault2.dispose();

    // ── 7. Another app takes the camera away ──
    await open(video: true);
    await VaultCamera.startVideo(pub);
    await filming('before it is taken away', (st) => st.duration >= const Duration(seconds: 2));
    say('take');
    var st = await VaultCamera.videoStatus();
    for (var i = 0; i < 60 && st.ended == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      st = await VaultCamera.videoStatus();
    }
    say('taken away: ${st.ended}, after ${st.duration.inMilliseconds} ms');
    if (st.ended != null) {
      final had = s.entries.length;
      final r = await VaultCamera.stopVideo();
      expect(r!.error, 'the camera was taken away');
      expect(await vault.importRecordings(startedHere: true), 1);
      expect(s.entries.length, had + 1, reason: 'what there was of it is kept');
      final probe = await VaultRecorder.probeMedia(await s.readAll(s.entries.reduce((x, y) => x.item.createdAt.isAfter(y.item.createdAt) ? x : y)));
      expect(probe['frame'], isNotNull);
    }

    await VaultCamera.close();
    await vault.importRecordings(startedHere: true);
    expect(staged(), isEmpty);
    await svc.lock();
    await dir.delete(recursive: true);
    say('done');
  }, timeout: const Timeout(Duration(minutes: 12)));
}
