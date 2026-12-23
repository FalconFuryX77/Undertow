// "Save only the audio" on a real phone: the sound of a vault video becomes
// an item of its own. From the viewer's menu for a phone's usual AAC, whose
// frames must come out as they were; then formats that have to be converted,
// a video without sound, a file that is no video, and the vault locking
// midway. What is staged is unreadable, and nothing is left behind.
//
// Uses a throwaway vault in the app's temp folder, like viewers_device_test.
//
//   tool/device_test.sh integration_test/save_sound_device_test.dart <device-id>
//
// --dart-define=LONG_VIDEO=<path the app can read> also takes the sound of
// that video, and prints how much memory it took.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/recorder/vault_recorder.dart';
import 'package:gesture_unlock/screens/file_viewer_screen.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/text/texts.g.dart';
import 'package:gesture_unlock/viewers/file_kind.dart';
import 'package:gesture_unlock/viewers/video_sound.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

import 'fixtures/media_fixtures.dart';
import 'support/pins.dart';

const longVideo = String.fromEnvironment('LONG_VIDEO');

/// The boxes named [name] directly inside [box].
List<Uint8List> boxes(Uint8List box, String name) {
  final out = <Uint8List>[];
  final d = ByteData.sublistView(box);
  for (var at = 0; at + 8 <= box.length;) {
    final size = d.getUint32(at);
    if (size < 8) break; // no 64-bit or open-ended boxes in these files
    if (latin1.decode(box.sublist(at + 4, at + 8)) == name) out.add(Uint8List.sublistView(box, at + 8, at + size));
    at += size;
  }
  return out;
}

/// The samples of the sound track of an MP4, read apart from the app's code.
List<Uint8List> soundFrames(Uint8List mp4) {
  for (final trak in boxes(boxes(mp4, 'moov').single, 'trak')) {
    final mdia = boxes(trak, 'mdia').single;
    if (latin1.decode(boxes(mdia, 'hdlr').single.sublist(8, 12)) != 'soun') continue;
    final stbl = boxes(boxes(mdia, 'minf').single, 'stbl').single;
    ByteData table(String name) => ByteData.sublistView(boxes(stbl, name).single);
    final stsz = table('stsz'), stsc = table('stsc');
    final wide = boxes(stbl, 'co64').isNotEmpty;
    final stco = table(wide ? 'co64' : 'stco');
    final out = <Uint8List>[];
    var run = 0;
    for (var chunk = 0; chunk < stco.getUint32(4); chunk++) {
      while (run + 1 < stsc.getUint32(4) && stsc.getUint32(8 + 12 * (run + 1)) <= chunk + 1) {
        run++;
      }
      var at = wide ? stco.getUint64(8 + 8 * chunk) : stco.getUint32(8 + 4 * chunk);
      for (var i = 0; i < stsc.getUint32(8 + 12 * run + 4); i++) {
        final size = stsz.getUint32(4) != 0 ? stsz.getUint32(4) : stsz.getUint32(12 + 4 * out.length);
        out.add(Uint8List.sublistView(mp4, at, at + size));
        at += size;
      }
    }
    return out;
  }
  return [];
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the sound of a vault video becomes an item of its own', (t) async {
    final base = await getTemporaryDirectory();
    final data = (await getApplicationSupportDirectory()).parent;
    final dir = await Directory('${base.path}/sound_it_${DateTime.now().microsecondsSinceEpoch}').create();
    final staging = Directory('${data.path}/no_backup/pv');

    /// Every file of the app outside the test's vault.
    Set<String> appFiles() => {
          for (final e in data.listSync(recursive: true, followLinks: false))
            // profileInstalled: a marker androidx.profileinstaller writes
            // after an install, unrelated to vault data.
            if (e is File && !e.path.startsWith(dir.path) && !e.path.endsWith('/profileInstalled')) e.path,
        };
    List<File> staged() => staging.existsSync() ? staging.listSync().whereType<File>().toList() : [];
    Future<void> nothingStaged(String when) async {
      // Overwritten and deleted on a thread of its own.
      for (var i = 0; i < 50 && staged().isNotEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(staged(), isEmpty, reason: when);
    }

    final svc = VaultService(storageDir: () async => dir);
    var session = await svc.create(pin: pb('sounds-t1'), initialChunks: 256);
    final filmed = DateTime(2026, 12, 5, 21, 14);
    final files = {
      'street (while locked).mp4': base64.decode(clipMp4Base64),
      'silent.mp4': base64.decode(silentMp4Base64),
      'opus.mkv': base64.decode(opusMkvBase64),
      'amr.3gp': base64.decode(amr3gpBase64),
      'broken.mp4': Uint8List.fromList(List.generate(30000, (i) => Random(i).nextInt(256))),
    };
    for (final MapEntry(key: name, value: bytes) in files.entries) {
      await session.importBytes(
        Uint8List.fromList(bytes),
        VaultItem(
          id: name,
          title: name,
          category: ItemKind.video,
          mimeType: mimeForName(name),
          fileSizeBytes: 0,
          createdAt: filmed,
          updatedAt: filmed,
          tags: [if (name.contains('while locked')) VaultProvider.whileLockedTag],
        ),
      );
    }
    final vault = VaultProvider(vaultService: svc);
    final unlock = UnlockProvider(vaultService: svc);
    // The first look at the lock settings makes their key file, which gets to
    // the disk a moment later. Once it is there, anything new is the sound's.
    await unlock.reloadSettings();
    final settings = File('${data.path}/shared_prefs/FlutterSecureKeyStorage.xml');
    for (var i = 0; i < 100 && !settings.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(settings.existsSync(), isTrue, reason: 'the key file of the lock settings');
    final before = appFiles();
    expect(staged(), isEmpty);

    VaultItem video(String name) => session.entryById(name)!.item;

    // ── From the viewer's menu ──
    await t.pumpWidget(MultiProvider(
      providers: [
        Provider<VaultService>.value(value: svc),
        ChangeNotifierProvider.value(value: vault),
        ChangeNotifierProvider.value(value: unlock),
      ],
      child: MaterialApp(home: FileViewerScreen(item: video('street (while locked).mp4'))),
    ));
    Future<void> until(Finder f, String what) async {
      final end = DateTime.now().add(const Duration(seconds: 30));
      while (f.evaluate().isEmpty) {
        if (DateTime.now().isAfter(end)) {
          final shown = find.byType(Text).evaluate().map((e) => (e.widget as Text).data).whereType<String>().join(' | ');
          fail('Timed out waiting for $what. On screen: $shown');
        }
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    await until(find.byKey(const Key('media-duration')), 'the video to load');
    await t.tap(find.byKey(const Key('viewer-more')));
    await until(find.byKey(const Key('save-sound')), 'the menu');
    await t.pump(const Duration(milliseconds: 400));
    await t.tap(find.byKey(const Key('save-sound')));
    await until(find.byKey(const Key('sound-saved')), 'the sound to be saved');
    expect(find.text(Tx.soundSavedAsX('street (while locked).m4a')), findsOneWidget, reason: 'copied as it is');

    final sound = session.entries.singleWhere((e) => !files.containsKey(e.item.id));
    expect(sound.item.title, 'street (while locked).m4a');
    expect(sound.item.mimeType, 'audio/mp4');
    expect(sound.item.createdAt, filmed);
    expect(sound.item.tags, [VaultProvider.whileLockedTag]);
    final m4a = await session.readAll(sound);
    final clip = files['street (while locked).mp4']!;
    expect(await session.readAll(session.entryById('street (while locked).mp4')!), clip, reason: 'the video is untouched');

    /// Android's own reading of [m4a]: sound only, about 3 s of it.
    Future<void> checkSound(Uint8List m4a, String what, {int within = 200}) async {
      final probe = await VaultRecorder.probeMedia(m4a);
      final tracks = (probe['tracks'] as List).cast<Map<Object?, Object?>>();
      // ignore: avoid_print
      print('[sound] $what: ${m4a.length} B, ${probe['durationMs']} ms, ${probe['samples']} frames, ${tracks.map((e) => e['mime'])}');
      expect(tracks.map((e) => e['mime']), ['audio/mp4a-latm'], reason: '$what: a sound track and no picture');
      expect(int.parse(probe['durationMs'] as String), closeTo(3000, within), reason: '$what: as long as the video');
    }

    await checkSound(m4a, 'AAC');
    final frames = soundFrames(clip), kept = soundFrames(m4a);
    // ignore: avoid_print
    print('[sound] AAC frames: ${frames.length} in the video, ${kept.length} in the sound');
    expect(kept.length, greaterThan(60));
    // (The encoder's silent lead-in may be left out, as when playing.)
    expect(frames.length - kept.length, inInclusiveRange(0, 2));
    expect(kept, frames.sublist(frames.length - kept.length), reason: 'the frames are as they were');
    await t.pumpWidget(const SizedBox()); // the player closes
    await nothingStaged('after saving');

    // ── What is staged, while it is there ──
    final server = (await vault.openMediaStream(video('street (while locked).mp4')))!;
    final taken = await VideoSound.take(server.uri, 'look');
    final bin = staged().single.readAsBytesSync();
    for (final word in ['ftyp', 'moov', 'mdat', 'mp4a', 'esds']) {
      expect(latin1.decode(bin).contains(word), isFalse, reason: '"$word" is readable in the staging file');
    }
    // Nor any of the sound itself: a frame's bytes are nowhere in it.
    expect(latin1.decode(bin).contains(latin1.decode(kept[30])), isFalse);
    expect(latin1.decode(m4a).contains(latin1.decode(kept[30])), isTrue, reason: 'and the check would see them');
    await taken.close();
    await server.close();
    await nothingStaged('after a look');

    // ── Other formats are converted ──
    // (Android's encoder adds about three frames: 64 ms at 48 kHz, but 384 ms
    // at the 8 kHz of AMR.)
    for (final (name, within) in [('opus.mkv', 200), ('amr.3gp', 500)]) {
      final r = await vault.saveSound(video(name));
      expect(r.copied, isFalse, reason: name);
      await checkSound(await session.readAll(session.entryById(r.item.id)!), name, within: within);
    }

    // ── Nothing to save ──
    final held = session.entries.length;
    await expectLater(vault.saveSound(video('silent.mp4')), throwsA(isA<NoSoundException>()));
    await expectLater(vault.saveSound(video('broken.mp4')), throwsA(isA<SoundUnreadableException>()));
    expect(session.entries, hasLength(held));
    await nothingStaged('after failures');

    // ── A long video ──
    if (longVideo.isNotEmpty) {
      final f = File(longVideo);
      final long = await session.importStream(
        f.lengthSync(),
        VaultItem(
          id: 'long',
          title: 'long.mp4',
          category: ItemKind.video,
          mimeType: 'video/mp4',
          fileSizeBytes: f.lengthSync(),
          createdAt: filmed,
          updatedAt: filmed,
        ),
        ChunkedFile(f).read,
      );
      // Held whole anywhere, it would show as memory growing all the way.
      final memory = <int>[ProcessInfo.currentRss >> 20];
      final clock = Stopwatch()..start();
      final r = await vault.saveSound(long.item, onProgress: (p) {
        if (p * 10 >= memory.length) memory.add(ProcessInfo.currentRss >> 20);
      });
      // ignore: avoid_print
      print('[sound] long video: ${long.byteLength >> 20} MB -> ${r.item.fileSizeBytes >> 20} MB in ${clock.elapsed.inSeconds} s, '
          'copied ${r.copied}; memory at the start and each tenth, in MB: ${memory.join(' ')}');
      await nothingStaged('after a long video');
    }

    // ── The vault locks midway: while the video is read, and while the sound is moved in ──
    for (final (name, at) in [
      ('street (while locked).mp4', 0.0),
      ('street (while locked).mp4', 0.9),
      if (longVideo.isNotEmpty) ...[('long', 0.3), ('long', 0.9)],
    ]) {
      final ids = session.entries.map((e) => e.item.id).toSet();
      Future<void>? locking;
      var saved = false;
      try {
        await vault.saveSound(video(name), onProgress: (p) {
          if (p > at) locking ??= svc.lock();
        });
        saved = true;
      } on StateError catch (e) {
        expect(e.message, Tx.vaultLockedDuringX('import'));
      }
      expect(locking, isNotNull);
      await locking;
      expect(svc.isUnlocked, isFalse);
      await nothingStaged('after a lock past $at');
      // ignore: avoid_print
      print('[sound] locked past $at of $name: ${saved ? 'it was just saved' : 'nothing saved'}');
      // A small sound is moved in by one write: the lock may come right
      // after it. Then it is there whole.
      if (at < 0.9 || name == 'long') expect(saved, isFalse);
      session = (await svc.unlockWithPin(pb('sounds-t1')))!;
      final more = session.entries.where((e) => !ids.contains(e.item.id)).toList();
      expect(more, hasLength(saved ? 1 : 0), reason: 'after a lock past $at');
      if (saved) expect(soundFrames(await session.readAll(more.single)), kept, reason: 'never a part of it');
    }

    final added = appFiles().difference(before);
    // ignore: avoid_print
    print('[sound] files added to app storage: ${added.isEmpty ? 'none' : added.join(', ')}');
    expect(added, isEmpty);
    await svc.lock();
    await dir.delete(recursive: true);
  });
}

/// A file handed out in parts, as importStream asks for them.
class ChunkedFile {
  final RandomAccessFile _f;
  ChunkedFile(File f) : _f = f.openSync();
  Future<Uint8List> read(int max) => _f.read(max);
}
