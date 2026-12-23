// "Save only the audio" (VaultProvider.saveSound): the new item's name,
// date, label and content, the video left as it was, no sound, a damaged
// video, a lock or a stop midway, and the backup of the result. The
// phone's part is a stand-in that reads the video from the vault's stream
// as the real one does (integration_test/save_sound_device_test.dart runs
// the real one).
@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/vault/vault_index.dart';
import 'package:gesture_unlock/viewers/file_kind.dart';
import 'package:gesture_unlock/viewers/video_sound.dart';

import 'support/fake_sound.dart';
import 'support/pins.dart';
import 'support/real_server.dart';

Uint8List noise(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const pin = '482913';
  late Directory tmp;
  late VaultService vault;
  late VaultProvider provider;
  late FakeSound phone;
  final mp4 = noise(700000, 1), m4a = noise(500000, 2);
  final taken = DateTime(2026, 12, 5, 14, 3, 11);

  VaultItem clip({String title = 'Video 2026-12-05.mp4', List<String> tags = const ['camera', 'src:0f.bin']}) => VaultItem(
        id: 'v',
        title: title,
        category: ItemKind.video,
        mimeType: 'video/mp4',
        fileSizeBytes: 0,
        createdAt: taken,
        updatedAt: taken,
        tags: tags,
        isFavorite: true,
      );

  setUp(() async {
    HttpOverrides.global = null; // the stand-in really reads the loopback stream
    tmp = await Directory.systemTemp.createTemp('save_sound');
    vault = VaultService(
      crypto: VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
    );
    provider = VaultProvider(vaultService: vault);
    phone = FakeSound(m4a);
    await vault.create(pin: pb(pin), initialChunks: 48);
  });

  tearDown(() async {
    await vault.lock();
    provider.dispose();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {} // Windows may still hold the vault file for a moment
  });

  Future<VaultSession> reopened() async {
    await vault.lock();
    return (await vault.unlockWithPin(pb(pin)))!;
  }

  test('the sound becomes an item of its own, with the date of the video and its name; the video stays as it was', () async {
    final s = vault.session!;
    await s.importBytes(mp4, clip());
    final seen = <double>[];
    final r = await provider.saveSound(clip(), onProgress: seen.add);
    expect(r.copied, isTrue);
    expect(phone.video, mp4, reason: 'read from the private stream');
    expect(phone.closed, isTrue, reason: 'what was staged goes');
    expect(seen, isNotEmpty);
    expect(seen.last, 1);
    for (var i = 1; i < seen.length; i++) {
      expect(seen[i], greaterThanOrEqualTo(seen[i - 1]));
    }
    expect(provider.allItems.map((i) => i.title), containsAll(['Video 2026-12-05.mp4', 'Video 2026-12-05.m4a']));

    final after = await reopened();
    expect(after.entries, hasLength(2));
    final a = after.entryById(r.item.id)!, v = after.entryById('v')!;
    expect(a.item.title, 'Video 2026-12-05.m4a');
    expect(a.item.createdAt, taken);
    expect(a.item.mimeType, 'audio/mp4');
    expect(viewerKindFor(a.item.title, a.item.mimeType), ViewerKind.audio);
    expect(a.item.tags, isEmpty, reason: 'not a camera item, and not the staged file the video came from');
    expect(await after.readAll(a), m4a);
    expect(v.item.toMap(), clip().copyWith(fileSizeBytes: mp4.length).toMap());
    expect(await after.readAll(v), mp4);
  });

  test('the sound of a video captured while locked says so too, in its name and its tags', () async {
    final v = clip(
      title: 'Video 2026-12-05${VaultProvider.whileLocked}.mp4',
      tags: const ['camera', 'src:0f.bin', VaultProvider.whileLockedTag],
    );
    await vault.session!.importBytes(mp4, v);
    final r = await provider.saveSound(v);
    final a = (await reopened()).entryById(r.item.id)!.item;
    expect(a.title, 'Video 2026-12-05${VaultProvider.whileLocked}.m4a');
    expect(a.tags, [VaultProvider.whileLockedTag]);
  });

  test('names: only the ending of a video is replaced', () async {
    for (final (from, to) in [
      ('Interview.MOV', 'Interview.m4a'),
      ('Anna v1.2', 'Anna v1.2.m4a'),
      ('.mp4', 'Audio.m4a'),
    ]) {
      await vault.session!.importBytes(mp4, clip(title: from));
      final r = await provider.saveSound(clip());
      expect(r.item.title, to);
      await vault.session!.delete('v');
    }
  });

  test('a video with no sound, a format this phone cannot read, a full phone: said as such, nothing added', () async {
    await vault.session!.importBytes(mp4, clip());
    for (final (code, what) in [
      ('silent', isA<NoSoundException>()),
      ('transcode', isA<SoundUnreadableException>()),
      ('full', isA<PhoneFullException>()),
    ]) {
      phone.fails = code;
      await expectLater(provider.saveSound(clip()), throwsA(what), reason: code);
      expect(vault.session!.entries, hasLength(1));
    }
  });

  test('converted sound is reported as converted', () async {
    await vault.session!.importBytes(mp4, clip());
    phone.copied = false;
    expect((await provider.saveSound(clip())).copied, isFalse);
  });

  test('a damaged video is refused as damaged', () async {
    final e = await vault.session!.importBytes(mp4, clip());
    final raf = await (await vault.containerFile()).open(mode: FileMode.append);
    final at = ContainerLayout.chunkOffset(e.extents.expand((x) => x.chunks).elementAt(6)) + 100;
    await raf.setPosition(at);
    final b = (await raf.read(1))[0];
    await raf.setPosition(at);
    await raf.writeByte(b ^ 0xff);
    await raf.close();
    await expectLater(provider.saveSound(clip()), throwsA(isA<TamperedDataException>()));
    expect(vault.session!.entries, hasLength(1));
  });

  test('a video whose full size is not on the phone is refused, not taken from its smaller copy', () async {
    final s = vault.session!;
    await s.importBytes(mp4, clip());
    await s.debugPutEntry(IndexEntry(
      item: clip(),
      byteLength: mp4.length,
      released: ReleasedRecord(manifestId: 'm', version: 'v', mac: '00', size: mp4.length),
    ));
    await expectLater(provider.saveSound(clip()), throwsA(isA<NoFileDataException>()));
    expect(phone.calls, isEmpty);
  });

  for (final (moment, atStaging) in [('while the sound is taken out', true), ('while it moves in', false)]) {
    test('a lock $moment stops the work at once and leaves no half item', () async {
      await vault.session!.importBytes(mp4, clip());
      final never = Completer<void>();
      atStaging ? phone.holdStaging = never : phone.holdReading = never;
      Object? error;
      final run = provider.saveSound(clip()).then<void>((_) {}, onError: (Object e) => error = e);
      await (atStaging ? phone.staged : phone.reading).future;
      expect(vault.isBusy, isTrue, reason: 'the inactivity lock waits for it');

      // The lock itself is not held up by it, and Android is told.
      await vault.lock().timeout(const Duration(seconds: 20));
      await run.timeout(const Duration(seconds: 20));
      expect(error, isA<StateError>());
      expect(phone.stopped, isTrue, reason: 'the phone was told to stop');
      if (!atStaging) expect(phone.closed, isTrue);
      expect(vault.isBusy, isFalse);
      expect(provider.allItems, isEmpty);

      final s = (await vault.unlockWithPin(pb(pin)))!;
      expect(s.entries.map((e) => e.item.id), ['v']);
      expect(await s.readAll(s.entryById('v')!), mp4);
    });

    test('stopped by the user $moment: nothing is added', () async {
      await vault.session!.importBytes(mp4, clip());
      final never = Completer<void>(), stop = Completer<void>();
      atStaging ? phone.holdStaging = never : phone.holdReading = never;
      final run = expectLater(provider.saveSound(clip(), stop: stop.future), throwsA(isA<SoundStopped>()));
      await (atStaging ? phone.staged : phone.reading).future;
      stop.complete();
      await run.timeout(const Duration(seconds: 20));
      expect(vault.session!.entries, hasLength(1));
    });
  }

  test('the new item is backed up, and restored, like any other', () async {
    final server = await RealServer.start();
    if (server == null) return markTestSkipped('python sync server not available');
    try {
      final s = vault.session!;
      await s.importBytes(mp4, clip());
      final sync = VaultSync(outbox: MemoryOutbox());
      await sync.connect(s, server: server.url.toString(), recoverySecret: VaultSync.newRecoverySecret());
      expect((await sync.backupAll(s)).uploaded, 1);
      final commits = <int>[];
      final sub = vault.commits.listen(commits.add);
      final id = (await provider.saveSound(clip())).item.id;
      await pumpEventQueue();
      expect(commits, isNotEmpty, reason: 'what starts an automatic backup');
      await sub.cancel();
      expect((await sync.backupAll(s)).uploaded, 1);
      await s.delete(id);
      await sync.restoreMissing(s);
      final back = s.entries.singleWhere((e) => e.item.title == 'Video 2026-12-05.m4a');
      expect(back.item.createdAt, taken);
      expect(await s.readAll(back), m4a);
    } finally {
      await server.stop();
    }
  });
}
