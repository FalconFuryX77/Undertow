// "When everything is full, replace the oldest" on a phone or emulator, with
// its own camera, recorder and vault file: a video goes on over several parts
// while old recordings give way, with a photo in the middle; and with nothing
// left that may go it ends by itself. Every part plays, none is missing.
//
// The phone isn't filled for it: debug builds let a test say how much storage
// is free (PhoneStorage.pretend). What is counted then is what waits outside
// the vault; the vault itself has one small piece and is really full. Parts
// are smaller than on a full phone (seconds of video, not 64 MB), and how
// fast this one moves them in says nothing about another.
//
// Run: tool/device_test.sh integration_test/replace_when_full_device_test.dart <device-id>
// Uses throwaway vaults in the app's temp folder.
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/camera/vault_camera.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/recorder/overwrite.dart';
import 'package:gesture_unlock/recorder/vault_recorder.dart';
import 'package:gesture_unlock/screens/camera_screen.dart';
import 'package:gesture_unlock/services/security_channel_service.dart';
import 'package:gesture_unlock/services/vault_service.dart';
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

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const camera = MethodChannel('app.media/camera');
  late Directory base, staging;
  late Set<String> stagedBefore;

  /// What a video is told to write, in bytes a second.
  late int rate;
  VaultService? svc;
  late VaultProvider vault;

  Future<void> pretend(int? free) =>
      camera.invokeMethod('pretendStorage', {'free': free, 'leastPart': free == null ? null : Overwrite.leastPart});

  setUpAll(() async {
    expect(await Permission.camera.isGranted, isTrue, reason: 'the script grants the camera');
    base = await getTemporaryDirectory();
    staging = Directory(await VaultRecorder.stagingPath());
    stagedBefore = staging.listSync().map((e) => e.path).toSet();
    final c = await VaultCamera.open(both: true);
    rate = c.offers.videoLevels['standard']!.rate;
    await VaultCamera.close();
    Overwrite.debugLeastPart = 2 * rate;
    say('a video is told to write $rate bytes a second');
  });

  tearDown(() async {
    await pretend(null);
    await VaultCamera.close();
    await svc?.lock();
  });
  tearDownAll(() => Overwrite.debugLeastPart = null);

  List<IndexEntry> entries() => svc!.session!.entries;
  Set<String> ids() => {for (final e in entries()) e.item.id};
  List<File> staged() => [for (final f in staging.listSync().whereType<File>()) if (!stagedBefore.contains(f.path)) f];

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

  /// A full vault with [old] recordings of six seconds each, a favourite and
  /// an imported file older than all of them, and what is left filled up by
  /// another one, of twelve seconds at least.
  /// Returns the content of those that must stay.
  Future<Map<String, Uint8List>> fullVault(int old) async {
    final dir = await Directory('${base.path}/full_it_${DateTime.now().microsecondsSinceEpoch}').create();
    final holds = (old * 6 + 14) * rate;
    final s = svc = VaultService(
      crypto: VaultCrypto(
        binding: AndroidDeviceBinding(),
        phoneFree: SecurityChannelService.usableBytes,
        growChunks: 16,
        pieceSizes: PieceSizes(capBytes: holds + (16 << 20), fillBytes: holds + (8 << 20)),
      ),
      storageDir: () async => dir,
    );
    await s.create(pin: pb('482913'), initialChunks: 64);
    vault = VaultProvider(vaultService: s);
    final stay = {
      'favourite': await put('favourite', rate, daysOld: 99, favorite: true),
      'imported': await put('imported', rate, daysOld: 98, tags: const []),
    };
    for (var i = 0; i < old; i++) {
      await put('old $i', 6 * rate, daysOld: 50 - i);
    }
    stay['rest'] = await put('rest', await s.session!.roomLeft(), daysOld: 97, tags: const []);
    expect((await s.session!.room()).fits(rate, null), isFalse, reason: 'it is full, whatever the phone has');
    await RecordingKeys.publicKey(s.session!);
    await Overwrite.setReplacing(s.session!, true);
    await vault.loadVault();
    // As much as 14 seconds of video: too little for one that may not go on.
    await pretend(Overwrite.spareBytes + 14 * rate);
    expect(await vault.phoneFree(), Overwrite.spareBytes + 14 * rate);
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

  /// The parts of the video in the vault: numbered without a gap, each plays,
  /// and each begins when the one before it ended.
  Future<int> checkParts() async {
    int number(VaultItem i) => int.parse(RegExp(r'\(part (\d+)\)').firstMatch(i.title)?.group(1) ?? '1');
    final parts = [
      for (final e in entries())
        if (e.item.category == ItemKind.video && e.item.tags.any((x) => x.startsWith('src:'))) e,
    ]..sort((a, b) => number(a.item).compareTo(number(b.item)));
    expect([for (final p in parts) number(p.item)], [for (var i = 1; i <= parts.length; i++) i]);
    DateTime? ended;
    for (final p in parts) {
      final probe = await VaultRecorder.probeMedia(await svc!.session!.readAll(p));
      final ms = int.parse(probe['durationMs'] as String);
      say('${p.item.title}: ${p.byteLength} bytes, $ms ms, a frame ${probe['frame']}'
          '${ended == null ? '' : ', ${p.item.createdAt.difference(ended).inMilliseconds} ms after the one before'}');
      expect(probe['frame'], isNotNull, reason: 'a frame decodes');
      expect(probe['tracks'], hasLength(2), reason: 'picture and sound');
      expect(p.item.title, isNot(contains('cut short')));
      if (ended != null) {
        expect(p.item.createdAt.difference(ended).inMilliseconds.abs(), lessThan(500), reason: 'nothing is missing between two parts');
      }
      ended = p.item.createdAt.add(Duration(milliseconds: ms));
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

  testWidgets('a video goes on while old ones give way, with a photo in the middle', (t) async {
    final stay = await fullVault(12), before = ids();
    await record(t);
    var part = 1;
    var photo = false, least = 1 << 60;
    final clock = Stopwatch()..start();
    // Three parts are finished, and moved in, while it goes on.
    while (vault.replaced.value.isEmpty || part < 4 || staged().length > 1) {
      if (clock.elapsed > const Duration(minutes: 5)) fail('part $part after five minutes, "${status(t)}"');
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
    say('at the least ${(least - Overwrite.spareBytes) / rate} seconds of storage were left');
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
  }, timeout: const Timeout(Duration(minutes: 9)));

  testWidgets('with nothing left that may go it ends by itself, and is whole', (t) async {
    final stay = await fullVault(2), before = ids();
    await record(t);
    final clock = Stopwatch()..start();
    await waitFor(t, () => !there('camera-timer'), 'it to end by itself', seconds: 240);
    say('it ended after ${clock.elapsed.inSeconds} s');
    await waitFor(t, () => vault.waitingForRoom.value.count > 0, 'the rest of it to wait', seconds: 60);
    say('${status(t)} (${vault.waitingForRoom.value.count} wait)');
    expect(staged(), hasLength(vault.waitingForRoom.value.count), reason: 'nothing is lost: it waits, encrypted');
    expect(await checkWhatWent(before, stay), {'old 0', 'old 1'});

    // With room it moves in, and nothing is missing.
    await pretend(null);
    await svc!.session!.delete('rest');
    await waitFor(t, () => staged().isEmpty, 'the rest to move in', seconds: 60);
    expect(await checkParts(), greaterThanOrEqualTo(2));
    await t.pumpWidget(const SizedBox());
  }, timeout: const Timeout(Duration(minutes: 9)));
}

bool listEquals(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
