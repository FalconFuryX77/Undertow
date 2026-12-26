// "When everything is full, replace the oldest" on a phone or emulator, with
// its own camera, recorder and vault file: a video goes on over several parts
// while old recordings give way, with a photo in the middle; and with nothing
// left that may go it ends by itself. Every part plays, no picture is missing.
//
// The phone isn't filled for it: debug builds let a test say how much storage
// is free (PhoneStorage.pretend). What is counted then is what waits outside
// the vault; the vault itself has one small piece and is really full. Parts
// are smaller than on a full phone (half a minute of what this camera writes,
// measured first, not 64 MB), and how fast this one moves them in says
// nothing about another.
//
// Run: tool/device_test.sh integration_test/replace_when_full_device_test.dart <device-id>
// Uses throwaway vaults in the app's temp folder.
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/camera/time_left.dart';
import 'package:gesture_unlock/camera/vault_camera.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/recorder/overwrite.dart';
import 'package:gesture_unlock/recorder/vault_recorder.dart';
import 'package:gesture_unlock/screens/camera_screen.dart';
import 'package:gesture_unlock/services/security_channel_service.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/text/texts.g.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/shells/piece_sizes.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/vault/vault_index.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import 'support/pins.dart';

// ignore: avoid_print
void say(Object? s) => print('[full] $s');

/// [n] bytes that differ for each [seed].
Uint8List noise(int n, int seed) {
  final r = Random(seed), block = Uint8List.fromList(List.generate(1 << 16, (_) => r.nextInt(256))), out = Uint8List(n);
  for (var at = 0; at < n; at += block.length) {
    out.setRange(at, min(n, at + block.length), block);
  }
  return out;
}

/// When a track of an MP4 starts, in milliseconds after the earliest one, and
/// how long each of its pictures (or blocks of sound) lasts.
class Track {
  final double starts;
  final List<double> steps;
  double get lasts => steps.fold(0, (a, b) => a + b);
  const Track(this.starts, this.steps);

  static Track of(Uint8List mp4, String kind) {
    final d = ByteData.sublistView(mp4);
    Iterable<(int, int)> boxes(String type, int from, int to) sync* {
      for (var at = from; at + 8 <= to;) {
        final size = d.getUint32(at) == 1 ? d.getUint64(at + 8) : d.getUint32(at);
        if (String.fromCharCodes(mp4, at + 4, at + 8) == type) yield (at + 8, at + size);
        at += size;
      }
    }

    (int, int) box(List<String> path, (int, int) within) =>
        path.fold(within, (w, type) => boxes(type, w.$1, w.$2).first);
    for (final trak in boxes('trak', boxes('moov', 0, mp4.length).first.$1, boxes('moov', 0, mp4.length).first.$2)) {
      final hdlr = box(['mdia', 'hdlr'], trak).$1;
      if (String.fromCharCodes(mp4, hdlr + 8, hdlr + 12) != kind) continue;
      final scale = d.getUint32(box(['mdia', 'mdhd'], trak).$1 + 12), elst = box(['edts', 'elst'], trak).$1;
      final stts = box(['mdia', 'minf', 'stbl', 'stts'], trak).$1;
      return Track(d.getInt32(elst + 12) == -1 ? d.getUint32(elst + 8).toDouble() : 0, [
        for (var i = 0; i < d.getUint32(stts + 4); i++)
          ...List.filled(d.getUint32(stts + 8 + 8 * i), d.getUint32(stts + 12 + 8 * i) * 1000 / scale),
      ]);
    }
    throw StateError('no track of $kind');
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const camera = MethodChannel('app.media/camera');
  late Directory base, staging;
  late Set<String> stagedBefore;

  /// What a video is told to write, in bytes a second (an emulator's still
  /// picture takes much less), and how large its parts are to be.
  late int rate, part;

  /// The storage pretended to be free.
  late int free;
  VaultService? svc;
  late VaultProvider vault;

  List<File> staged() => [for (final f in staging.listSync().whereType<File>()) if (!stagedBefore.contains(f.path)) f];

  /// Of this test's own only.
  void clearStaged() {
    for (final f in staged()) {
      f.deleteSync();
    }
  }

  Future<void> pretend(int? free) =>
      camera.invokeMethod('pretendStorage', {'free': free, 'leastPart': free == null ? null : Overwrite.leastPart});

  setUpAll(() async {
    expect(await Permission.camera.isGranted, isTrue, reason: 'the script grants the camera');
    base = await getTemporaryDirectory();
    staging = Directory(await VaultRecorder.stagingPath());
    stagedBefore = staging.listSync().map((e) => e.path).toSet();
    final c = await VaultCamera.open(both: true);
    rate = c.offers.videoLevels['standard']!.rate;
    // What it does write, and what a photo takes, for the sizes below.
    await VaultCamera.firstPicture();
    await VaultCamera.startVideo((await VaultRecorder.newKeyPair()).pub);
    await Future<void>.delayed(const Duration(seconds: 15));
    final photo = (await VaultCamera.photo()).data.length;
    final r = (await VaultCamera.stopVideo())!;
    final written = staged().fold(0, (n, f) => n + f.lengthSync()) * 1000 ~/ r.duration.inMilliseconds;
    clearStaged();
    await VaultCamera.close();
    part = [25 * written, 3 * photo, 600000].reduce(max);
    Overwrite.debugLeastPart = part;
    free = Overwrite.toBegin(rate) + 8 * written;
    say('a video is told to write $rate bytes a second and writes $written; a photo during it has $photo');
    say('so parts have $part bytes at the least, and ${free - Overwrite.spareBytes} are free beside what always stays so');
  });

  tearDown(() async {
    await pretend(null);
    await VaultCamera.close();
    await svc?.lock();
    clearStaged();
  });
  tearDownAll(() => Overwrite.debugLeastPart = null);

  List<IndexEntry> entries() => svc!.session!.entries;
  Set<String> ids() => {for (final e in entries()) e.item.id};

  Future<Uint8List> put(String id, int bytes, {int daysOld = 1, List<String> tags = const ['camera'], bool favorite = false}) async {
    final at = DateTime.now().subtract(Duration(days: daysOld)), data = noise(bytes, id.hashCode);
    await svc!.session!.importBytes(
      data,
      VaultItem(
        id: id, title: 'Video $id', category: ItemKind.video, mimeType: 'video/mp4', fileSizeBytes: bytes, //
        createdAt: at, updatedAt: at, tags: tags, isFavorite: favorite,
      ),
    );
    return data;
  }

  /// A full vault with [old] recordings, each a little smaller than a part, a
  /// favourite and an imported file older than all of them, and what is left
  /// filled up by another one, larger than three parts.
  /// Returns the content of those that must stay.
  Future<Map<String, Uint8List>> fullVault(int old) async {
    final dir = await Directory('${base.path}/full_it_${DateTime.now().microsecondsSinceEpoch}').create();
    final each = part * 7 ~/ 10, holds = old * each + 4 * part;
    final s = svc = VaultService(
      crypto: VaultCrypto(
        binding: AndroidDeviceBinding(),
        phoneFree: SecurityChannelService.usableBytes,
        growChunks: 16,
        pieceSizes: PieceSizes(capBytes: holds + (16 << 20), fillBytes: holds + (8 << 20)),
      ),
      storageDir: () async => dir,
    );
    await s.create(pin: pb('48291357'), initialChunks: 64);
    vault = VaultProvider(vaultService: s);
    final stay = {
      'favourite': await put('favourite', part ~/ 4, daysOld: 99, favorite: true),
      'imported': await put('imported', part ~/ 4, daysOld: 98, tags: const []),
    };
    for (var i = 0; i < old; i++) {
      await put('old $i', each, daysOld: 50 - i);
    }
    stay['rest'] = await put('rest', await s.session!.roomLeft(), daysOld: 97, tags: const []);
    expect((await s.session!.room()).fits(part ~/ 4, null), isFalse, reason: 'it is full, whatever the phone has');
    await RecordingKeys.publicKey(s.session!);
    await Overwrite.setReplacing(s.session!, true);
    await vault.loadVault();
    // Too little for a video that may not go on.
    expect(TimeLeft(TimeLeft.phoneLasts(free: free, rate: rate)).canRecord, isFalse);
    await pretend(free);
    expect(await vault.phoneFree(), free);
    return stay;
  }

  Finder key(String k) => find.byKey(Key(k));
  bool there(String k) => key(k).evaluate().isNotEmpty;
  String status(WidgetTester t) => there('camera-status') ? t.widget<Text>(key('camera-status')).data ?? '' : '';

  Future<void> waitFor(WidgetTester t, bool Function() ok, String what, {int seconds = 30}) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    while (!ok()) {
      if (DateTime.now().isAfter(end)) fail('Timed out waiting for $what; the screen says "${status(t)}"');
      await t.pump(const Duration(milliseconds: 100));
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
  }

  Future<void> record(WidgetTester t) async {
    await t.pumpWidget(MultiProvider(
      providers: [
        Provider<VaultService>.value(value: svc!),
        ChangeNotifierProvider.value(value: vault),
        ChangeNotifierProvider(create: (_) => UnlockProvider(vaultService: svc!)),
      ],
      child: MaterialApp(key: UniqueKey(), home: const CameraScreen()),
    ));
    await waitFor(t, () => find.byType(Texture).evaluate().isNotEmpty, 'the preview');
    await waitFor(t, () => there('camera-overwrite-on'), 'the mark that it is on');
    await t.tap(key('camera-video'));
    await waitFor(t, () => there('camera-timer'), 'the video');
  }

  /// The parts of the video in the vault, in order: numbered without a gap,
  /// each plays, and at a cut no picture is missing. An emulator leaves out
  /// seconds of the sound, also of a video that is not cut; how much is only
  /// said. But the sound must end where the picture does: so what was left out
  /// is a gap in its place, and the rest is not heard too early.
  Future<int> checkParts() async {
    int number(VaultItem i) => int.parse(RegExp(r'\(part (\d+)\)').firstMatch(i.title)?.group(1) ?? '1');
    final parts = [
      for (final e in entries())
        if (e.item.category == ItemKind.video && e.item.tags.any((x) => x.startsWith('src:'))) e,
    ]..sort((a, b) => number(a.item).compareTo(number(b.item)));
    expect([for (final p in parts) number(p.item)], [for (var i = 1; i <= parts.length; i++) i]);
    ({double lastPicture, double soundEnds, double longest})? before;
    for (final p in parts) {
      final mp4 = await svc!.session!.readAll(p);
      final probe = await VaultRecorder.probeMedia(mp4);
      expect(probe['frame'], isNotNull, reason: 'a frame decodes');
      expect(p.item.title, isNot(contains('cut short')));
      final picture = Track.of(mp4, 'vide'), sound = Track.of(mp4, 'soun');
      // Milliseconds from the first picture of the first part. (A part's date
      // is that of its first picture.)
      final at = p.item.createdAt.difference(parts.first.item.createdAt).inMilliseconds.toDouble();
      final soundAt = at + sound.starts - picture.starts;
      final longest = picture.steps.reduce(max);
      say('${p.item.title}: ${p.byteLength} bytes, a frame ${probe['frame']}; ${picture.steps.length} pictures in ${picture.lasts.round()} ms, '
          'at most ${longest.round()} ms apart; sound ${sound.lasts.round()} ms, from ${(sound.starts - picture.starts).round()} ms after the first picture');
      final frame = sound.steps.reduce(min), gaps = [for (final x in sound.steps) if (x > frame + 1) x - frame];
      final apart = sound.starts + sound.lasts - (picture.starts + picture.lasts - picture.steps.last);
      say('  sound left out: ${gaps.fold(0.0, (a, b) => a + b).round()} ms in ${gaps.length} gaps, the longest ${gaps.fold(0.0, max).round()} ms; '
          'it ends ${apart.round()} ms after the last picture');
      if (p == parts.last) {
        expect(apart.abs(), lessThan(longest + 250), reason: 'the sound ends where the picture does');
      }
      if (before case final b?) {
        say('  at the cut: ${(at - b.lastPicture).round()} ms from the last picture to the next; '
            '${(soundAt - b.soundEnds).round()} ms from the end of the sound to its next beginning');
        expect(at - b.lastPicture, greaterThan(0));
        expect(at - b.lastPicture, lessThan(max(longest, b.longest) + 50), reason: 'no picture is missing between two parts');
      }
      before = (lastPicture: at + picture.lasts - picture.steps.last, soundEnds: soundAt + sound.lasts, longest: longest);
    }
    return parts.length;
  }

  /// What went, by the vault's own list; and what must have stayed did.
  Future<Set<String>> checkWhatWent(Set<String> before, Map<String, Uint8List> stay) async {
    final s = svc!.session!, went = before.difference(ids());
    say('gone: ${went.toList()..sort()}');
    expect(went, {for (var i = 0; i < went.length; i++) 'old $i'}, reason: 'the oldest first');
    expect(Overwrite.gone(s), went);
    expect({for (final r in Overwrite.log(s)) r.title}, {for (final id in went) 'Video $id'});
    expect(Overwrite.log(s), hasLength(went.length));
    expect(vault.replaced.value, hasLength(went.length));
    for (final MapEntry(key: id, value: data) in stay.entries) {
      expect(listEquals(await s.readAll(s.entryById(id)!), data), isTrue, reason: '$id is as it was');
    }
    return went;
  }

  testWidgets('to compare with: a video that is not cut, with room for all of it', (t) async {
    await fullVault(1);
    await svc!.session!.delete('rest');
    await pretend(null);
    await record(t);
    for (final clock = Stopwatch()..start(); clock.elapsed < const Duration(seconds: 60);) {
      await t.pump(const Duration(milliseconds: 100));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    await t.tap(key('camera-stop'));
    await waitFor(t, () => there('camera-video') && status(t).contains('saved') && staged().isEmpty, 'it to be saved', seconds: 60);
    expect(await checkParts(), 1);
    expect(Overwrite.log(svc!.session!), isEmpty);
    expect(ids(), containsAll(['old 0', 'favourite', 'imported']));
    await t.pumpWidget(const SizedBox());
  }, timeout: const Timeout(Duration(minutes: 4)));

  testWidgets('a video goes on while old ones give way, with a photo in the middle', (t) async {
    final stay = await fullVault(12), before = ids();
    await record(t);
    var part = 1; // the one being written
    var photo = false, least = 1 << 60;
    final clock = Stopwatch()..start();
    // Three parts are finished, and moved in, while it goes on.
    while (vault.replaced.value.isEmpty || part < 4 || staged().length > 1) {
      if (clock.elapsed > const Duration(minutes: 8)) fail('part $part after eight minutes, "${status(t)}"');
      await t.pump(const Duration(milliseconds: 100));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final st = await VaultCamera.videoStatus();
      expect(st.ended, isNull, reason: 'it goes on');
      if (st.part != part) say('part ${st.part} after ${clock.elapsed.inSeconds} s; ${vault.replaced.value.length} gave way');
      part = st.part;
      least = min(least, (await vault.phoneFree())!);
      if (part == 2 && !photo && there('camera-photo')) {
        photo = true;
        await t.tap(key('camera-photo'));
        say('a photo was taken');
      }
    }
    expect(there('camera-timer'), isTrue);
    expect(there('camera-replacing'), isTrue, reason: 'it says so');
    expect(least, greaterThan(Overwrite.spareBytes));
    say('the least free storage seen: ${least ~/ 1000000} MB, ${(least - Overwrite.spareBytes) ~/ 1000} kB more than what always stays free');
    await t.tap(key('camera-stop'));
    await waitFor(t, () => there('camera-video') && staged().isEmpty, 'all of it to move in', seconds: 120);
    await waitFor(t, () => status(t).contains('saved'), 'what became of it');
    say(status(t));

    expect(await checkParts(), greaterThanOrEqualTo(4));
    expect(entries().where((e) => e.item.category == ItemKind.image), hasLength(photo ? 1 : 0));
    if (!photo) say('this camera takes no photos during a video: not tested');
    expect(vault.waitingForRoom.value.count, 0);
    expect((await checkWhatWent(before, stay)).length, inInclusiveRange(3, 11));
    await t.pumpWidget(const SizedBox());
  }, timeout: const Timeout(Duration(minutes: 11)));

  testWidgets('with nothing left that may go it ends by itself, and is whole', (t) async {
    final stay = await fullVault(2), before = ids();
    await record(t);
    final clock = Stopwatch()..start();
    var least = 1 << 60;
    final looking = Timer.periodic(const Duration(milliseconds: 500), (_) async => least = min(least, await vault.phoneFree() ?? least));
    await waitFor(t, () => !there('camera-timer'), 'it to end by itself', seconds: 420);
    looking.cancel();
    say('the least free storage seen: ${least ~/ 1000000} MB, ${(least - Overwrite.spareBytes) ~/ 1000} kB more than what always stays free');
    say('it ended after ${clock.elapsed.inSeconds} s');
    await waitFor(t, () => there('camera-video') && !status(t).contains(Tx.savingTheVideoToTheVault), 'what became of it', seconds: 90);
    expect(vault.waitingForRoom.value.count, greaterThan(0), reason: 'the rest of it waits');
    say('${status(t)} (${vault.waitingForRoom.value.count} wait)');
    expect(staged(), hasLength(vault.waitingForRoom.value.count), reason: 'nothing is lost: it waits, encrypted');
    expect(await checkWhatWent(before, stay), {'old 0', 'old 1'});

    // With room it moves in, and nothing is missing.
    await pretend(null);
    await svc!.session!.delete('rest');
    await waitFor(t, () => staged().isEmpty, 'the rest to move in', seconds: 60);
    expect(await checkParts(), greaterThanOrEqualTo(2));
    await t.pumpWidget(const SizedBox());
  }, timeout: const Timeout(Duration(minutes: 11)));
}

bool listEquals(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
