// "When everything is full, replace the oldest": what goes, when, that it is
// written down with it, and all it must never do. A real vault with pieces
// of 2 MiB and a fake recorder; how full the phone is, is only said.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/recorder/overwrite.dart';
import 'package:gesture_unlock/recorder/vault_recorder.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/shells/piece_sizes.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/vault/vault_index.dart';

import 'support/pins.dart';
import 'waiting_recordings_test.dart' show FakeRecorder, Staged, mb, noise;

/// A backup that has what the test says.
class Backup implements BackupOfItems {
  final Map<String, Elsewhere> has = {};
  bool reached = true;

  /// It says now that it hasn't got these.
  final Set<String> lost = {};
  final List<String> left = [];

  /// Called while it is asked, and when something has just left for it.
  Future<void> Function()? onAsk, onLeft;

  @override
  Future<Elsewhere Function(IndexEntry)> look(VaultSession s) async => (e) => has[e.item.id] ?? Elsewhere.never;

  @override
  Future<There> ask(VaultSession s, IndexEntry e) async {
    await onAsk?.call();
    if (lost.contains(e.item.id)) throw StateError('not there');
    return There(DateTime(2026, 12, reached ? 24 : 3), asked: reached);
  }

  @override
  Future<void> leaveThere(VaultSession s, IndexEntry e, Map<String, Object?> Function(String title) note) async {
    left.add(e.item.id);
    await s.deleteAll({e.item.id}, extras: (_) => note(e.item.title)); // stands in for a release: its room is free
    await onLeft?.call();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final opened = DateTime(2026, 12, 24, 12);
  late Directory tmp;
  late VaultService vault;
  late VaultProvider provider;
  late FakeRecorder rec;
  late Backup backup;
  int? phoneFree;

  void start({bool withBackup = true}) {
    vault = VaultService(
      crypto: VaultCrypto(
        phoneFree: () async => phoneFree,
        binding: FixedDeviceBinding(),
        pinParams: KdfParams.testing,
        growChunks: 4,
        pieceSizes: PieceSizes(capBytes: 2 * mb),
      ),
      storageDir: () async => tmp,
    );
    provider = VaultProvider(vaultService: vault, backupOfItems: withBackup ? backup : null);
  }

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('replace_when_full');
    rec = FakeRecorder()..modified = opened.add(const Duration(hours: 1)).millisecondsSinceEpoch;
    backup = Backup();
    VaultRecorder.debugAvailable = true;
    messenger.setMockMethodCallHandler(const MethodChannel('app.media/rec'), rec.handle);
    start();
    await vault.create(pin: pb('48291357'), initialChunks: 8);
    await RecordingKeys.publicKey(vault.session!);
    await Overwrite.setReplacing(vault.session!, true);
    phoneFree = 10 * mb; // full, for a phone: the vault can't grow any more
  });

  tearDown(() async {
    VaultRecorder.debugAvailable = null;
    messenger.setMockMethodCallHandler(const MethodChannel('app.media/rec'), null);
    await vault.lock();
    provider.dispose();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {} // Windows may still hold the vault file for a moment
  });

  VaultSession session() => vault.session!;
  Set<String> ids() => {for (final e in session().entries) e.item.id};
  Set<String> moved() => {for (final e in session().entries) ...e.item.tags.where((t) => t.startsWith('src:'))};

  /// Something recorded with the app's camera, so many days before, when
  /// the phone still had storage.
  Future<void> put(String id, int bytes, {int daysOld = 1, List<String> tags = const ['camera'], bool favorite = false}) async {
    final at = opened.subtract(Duration(days: daysOld)), now = phoneFree;
    phoneFree = null;
    await session().importBytes(
      noise(bytes, id.hashCode),
      VaultItem(
        id: id, title: 'Video $id', category: ItemKind.video, mimeType: 'video/mp4', fileSizeBytes: bytes, //
        createdAt: at, updatedAt: at, tags: tags, isFavorite: favorite,
      ),
    );
    phoneFree = now;
  }

  /// Until nothing more fits. (The vault keeps some blocks for its index, so
  /// what goes has to be a little larger than what comes.)
  Future<void> fill() async {
    final room = await session().roomLeft();
    if (room > 0) await put('rest', room, tags: const []);
  }

  Future<void> stage(String id, int bytes, {Map<String, Object?> says = const {'part': 1}, bool photo = false}) async =>
      rec.staged[id] = Staged(await RecordingKeys.publicKey(session()), noise(bytes, id.hashCode), says, photo: photo);
  Overwriting use(List<String> ids) => Overwriting(opened)..ids.addAll(ids);
  Future<List<String>> would() async => [for (final x in (await provider.wouldGoForWaiting())!) x.item.id];

  test('a finished part takes the place of the oldest; that is noted, and of what is gone the id is kept', () async {
    await put('new', 300000, daysOld: 1);
    await put('old', 300000, daysOld: 9);
    await put('middle', 300000, daysOld: 5);
    await fill();
    await stage('part', 100000);
    final r = await provider.moveInReplacing(use(['part']));
    expect((r.moved, r.stuck), (1, false));
    expect(ids(), containsAll(['new', 'middle', 'rest']));
    expect(ids(), isNot(contains('old')));
    expect(moved(), {'src:part'});
    expect(rec.staged, isEmpty);
    final log = provider.replaced.value.single;
    expect((log.title, log.bytes, log.kept), ('Video old', 300000, Kept.gone));
    expect(log.recorded, opened.subtract(const Duration(days: 9)));
    expect(Overwrite.gone(session()), {'old'});

    // It is still there after a lock, until it has been looked at.
    await vault.lock();
    expect(provider.replaced.value, isEmpty);
    await vault.unlockWithPin(pb('48291357'));
    await provider.loadVault();
    expect(provider.replaced.value, hasLength(1));
    await provider.replacedSeen(provider.replaced.value);
    expect(provider.replaced.value, isEmpty);
    expect(Overwrite.gone(session()), {'old'}, reason: 'the backup still has to know');
  });

  test('switched off, nothing goes and the recording waits', () async {
    await Overwrite.setReplacing(session(), false);
    await put('old', 300000);
    await fill();
    await stage('part', 100000);
    expect(await provider.mayReplace(use([]), 1000), isFalse);
    expect((await provider.moveInReplacing(use(['part']))).stuck, isTrue);
    await provider.importRecordings(startedHere: true);
    expect(ids(), contains('old'));
    expect(rec.staged, contains('part'));
    expect(provider.waitingForRoom.value.count, 1);
  });

  test('only what was named may do it: not what came in while the vault was locked', () async {
    await put('old', 300000);
    await fill();
    await stage('from the keys', 100000);
    await provider.importRecordings();
    expect(ids(), contains('old'), reason: 'a full vault alone replaces nothing');
    await provider.moveInReplacing(use(['another']));
    expect(ids(), contains('old'));
    expect(provider.waitingForRoom.value.count, 1, reason: 'and it goes on waiting');

    // Asked for, and answered.
    expect(await would(), ['old']);
    expect(ids(), contains('old'), reason: 'asking takes nothing');
    await provider.replaceForWaiting((await provider.wouldGoForWaiting())!);
    expect(ids(), isNot(contains('old')));
    expect(session().entries.firstWhere((e) => e.item.tags.contains('src:from the keys')).item.title, contains('(while locked)'));
    expect(provider.waitingForRoom.value.count, 0);
  });

  test('nor what was recorded after the first of what waits was finished', () async {
    rec.modified = opened.subtract(const Duration(days: 3)).millisecondsSinceEpoch;
    await put('newer', 300000, daysOld: 1);
    await put('older', 300000, daysOld: 9, favorite: true);
    await fill();
    await stage('from the keys', 100000);
    await provider.importRecordings();
    expect(provider.waitingForRoom.value.count, 1);
    expect(await provider.wouldGoForWaiting(), isNull);
    await session().upsertItem(session().entryById('older')!.item.copyWith(isFavorite: false));
    expect(await would(), ['older']);
  });

  test('its owner said yes to what was shown: if that no longer is enough, nothing else goes instead', () async {
    await put('oldest', 300000, daysOld: 9);
    await put('old', 300000, daysOld: 5);
    await fill();
    await stage('from the keys', 100000);
    await provider.importRecordings();
    final shown = (await provider.wouldGoForWaiting())!;
    expect([for (final x in shown) x.item.id], ['oldest']);
    await session().upsertItem(session().entryById('oldest')!.item.copyWith(isFavorite: true));
    await provider.replaceForWaiting(shown);
    expect(ids(), containsAll(['oldest', 'old']));
    expect(rec.staged, contains('from the keys'));
    expect(provider.waitingForRoom.value.count, 1);
    expect(await would(), ['old'], reason: 'which is asked about now');
  });

  test('nor is anything lost of which it was said that it stays in the backup', () async {
    await put('there', 300000, daysOld: 9);
    await put('nowhere', 300000, daysOld: 5);
    await fill();
    backup.has['there'] = Elsewhere.had;
    await stage('from the keys', 400000);
    await provider.importRecordings();
    final shown = (await provider.wouldGoForWaiting())!;
    expect([for (final x in shown) (x.item.id, x.stays)], [('there', true), ('nowhere', false)]);
    backup.has.clear(); // the vault was disconnected from it meanwhile
    await provider.replaceForWaiting(shown);
    expect(ids(), containsAll(['there', 'nowhere']));
    expect(provider.waitingForRoom.value.count, 1);
  });

  test('while the phone has storage, that is not offered, nor done: it can be added to the vault', () async {
    await put('old', 300000);
    await fill();
    await stage('from the keys', 100000);
    await provider.importRecordings();
    phoneFree = Overwrite.spareBytes + 100000;
    expect(await provider.wouldGoForWaiting(), isNull);
    phoneFree = Overwrite.spareBytes + 99999;
    final shown = (await provider.wouldGoForWaiting())!;
    phoneFree = Overwrite.spareBytes + 100000; // something else was deleted while it was shown
    await provider.replaceForWaiting(shown);
    await pumpEventQueue(times: 200);
    expect(ids(), contains('old'));
    expect(provider.waitingForRoom.value.count, 1);
    phoneFree = null; // not known: not full
    expect(await provider.wouldGoForWaiting(), isNull);
  });

  group('what turns out to be nothing new costs nothing:', () {
    Future<void> costsNothing(Set<String> stays) async {
      final before = ids();
      expect((await provider.moveInReplacing(use(['part']))).moved, 0);
      expect(ids(), before);
      expect(provider.replaced.value, isEmpty);
      expect(rec.staged.keys, stays);
    }

    setUp(() async {
      await put('old', 300000);
      await fill();
    });

    test('a video that moved in before', () async {
      await stage('part', 100000);
      await session().upsertItem(session().entryById('rest')!.item.copyWith(tags: ['camera', 'src:part']));
      await costsNothing({});
    });

    test('an empty one', () async {
      await stage('part', 100000, says: const {'empty': true});
      await costsNothing({});
    });

    test('a damaged one', () async {
      await stage('part', 100000);
      rec.damaged.add('part');
      await costsNothing({'part'});
    });

    test('one that cannot be opened to the end', () async {
      await stage('part', 100000);
      rec.failVideo = true;
      await costsNothing({'part'});
    });

    test("another vault's", () async {
      rec.staged['part'] = Staged(Uint8List.fromList(List.filled(16, 99)), noise(100000, 1), const {'part': 1});
      await costsNothing({'part'});
      expect(provider.waitingForRoom.value.count, 0);
    });

    test('and a photo and a sound recording only once they have been opened', () async {
      for (final photo in [true, false]) {
        await stage('part', 100000, photo: photo);
        if (!photo) rec.sounds.add('part');
        rec.failOpen = true;
        await costsNothing({'part'});
        rec.failOpen = false;
      }
      expect((await provider.moveInReplacing(use(['part']))).moved, 1);
      expect(ids(), isNot(contains('old')));
    });
  });

  test('a photo and a part of a video at the same time: each has its place, and what went is noted once', () async {
    for (var i = 0; i < 6; i++) {
      await put('$i', 120000, daysOld: 9 - i);
    }
    await put('there', 120000, daysOld: 20);
    backup.has['there'] = Elsewhere.had;
    await fill();
    phoneFree = 50000;
    await stage('part', 300000);
    final before = ids(), o = use(['part']);
    final jpegs = [noise(60000, 1), noise(60000, 2)];
    final part = provider.moveInReplacing(o, one: true);
    final photos = [for (final j in jpegs) provider.importPhoto(j, overwriting: o)];
    expect((await part).stuck, isFalse, reason: 'or the video would end');
    expect(await Future.wait(photos), everyElement(isNotNull));
    expect(moved(), {'src:part'});
    final went = before.difference(ids());
    expect(went, contains('there'));
    expect(went.length, greaterThan(3));
    expect([for (final r in Overwrite.log(session())) r.title]..sort(), [for (final id in went) 'Video $id']..sort());
    expect(session().extras[Overwrite.goneKey], unorderedEquals(went.difference({'there'})));
    expect(provider.waitingForRoom.value.count, 0);
  });

  test('a photo does not take the place just made for a part', () async {
    await put('there', 800000, daysOld: 20);
    backup.has['there'] = Elsewhere.had;
    await fill();
    phoneFree = 50000;
    await stage('part', 600000);
    final o = use(['part']);
    late Future<VaultItem?> photo;
    var stored = false;
    bool? tooSoon;
    backup.onLeft = () async {
      photo = provider.importPhoto(noise(600000, 1), overwriting: o);
      unawaited(photo.then((_) => stored = true));
      // Time enough, if nothing held it back.
      await Future<void>.delayed(const Duration(milliseconds: 400));
      tooSoon = stored;
    };
    final r = await provider.moveInReplacing(o, one: true);
    expect(backup.left, ['there']);
    expect(tooSoon, isFalse);
    expect(r.stuck, isFalse, reason: 'or the video would end');
    expect(moved(), {'src:part'});
    // Nothing is left that may go for the photo: it waits, and is not lost.
    expect(await photo, isNull);
    expect(provider.waitingForRoom.value.count, 1);
  });

  test('several that go together are noted together, the oldest first', () async {
    await put('a', 200000, daysOld: 9);
    await put('c', 200000, daysOld: 3);
    await put('b', 200000, daysOld: 5);
    await fill();
    await stage('part', 300000);
    expect((await provider.moveInReplacing(use(['part']))).moved, 1);
    expect([for (final r in provider.replaced.value) r.title], ['Video a', 'Video b']);
    expect(session().extras[Overwrite.goneKey], ['a', 'b']);
    expect(ids(), contains('c'));
  });

  test('what goes while the list is looked at stays on it', () async {
    await put('a', 300000, daysOld: 9);
    await put('b', 300000, daysOld: 5);
    await fill();
    await stage('1', 100000);
    await provider.moveInReplacing(use(['1']));
    final shown = provider.replaced.value;
    expect([for (final r in shown) r.title], ['Video a']);
    // Something else is being noted at that moment, and isn't there yet.
    final b = Replaced('Video b', opened, 300000, Kept.gone);
    final noting = session().changeExtras(
        () => {Overwrite.logKey: [for (final r in [...Overwrite.log(session()), b]) r.toJson()]});
    expect(Overwrite.log(session()), hasLength(1));
    await Future.wait([noting, provider.replacedSeen(shown)]);
    expect([for (final r in Overwrite.log(session())) r.title], ['Video b']);
    expect([for (final r in provider.replaced.value) r.title], ['Video b']);
    expect(Overwrite.gone(session()), {'a'});
  });

  test('a favourite marked at the last moment stays', () async {
    await put('there', 300000, daysOld: 20);
    await put('old', 300000, daysOld: 9);
    await put('new', 300000, daysOld: 5);
    await fill();
    backup.has['there'] = Elsewhere.had;
    backup.lost.add('there');
    // It is chosen while the mark is on its way: behind something else that
    // is being saved, and ahead of the deleting.
    late Future<void> marked;
    backup.onAsk = () async => unawaited(() async {
          for (var i = 0; i < 100; i++) {
            await null; // (no file is read meanwhile: the vault's room is still being looked at)
          }
          unawaited(session().putExtra('one', 1));
          unawaited(session().putExtra('two', 2));
          marked = session().upsertItem(session().entryById('old')!.item.copyWith(isFavorite: true));
        }());
    await stage('part', 100000);
    expect((await provider.moveInReplacing(use(['part']))).moved, 1);
    await marked;
    expect(ids(), containsAll(['there', 'old']));
    expect(Overwrite.gone(session()), {'new'});
  });

  test('if what may go is not enough, all of it stays, and it is said', () async {
    await put('old', 300000);
    await put('favourite', 400000, daysOld: 9, favorite: true);
    await put('imported', 400000, daysOld: 9, tags: const []);
    await fill();
    await stage('part', 400000);
    expect(await provider.mayReplace(use([]), 400000), isFalse);
    expect(await provider.mayReplace(use([]), 50000), isTrue);
    final r = await provider.moveInReplacing(use(['part']));
    expect((r.moved, r.stuck), (0, true));
    expect(ids(), containsAll(['old', 'favourite', 'imported']));
    expect(rec.staged, contains('part'));
    expect(provider.replaced.value, isEmpty);
  });

  test('free places in the vault are taken first, and then nothing has to go', () async {
    await put('old', 300000);
    await put('deleted', 600000, tags: const []);
    await session().delete('deleted');
    await stage('part', 100000);
    expect((await provider.moveInReplacing(use(['part']))).moved, 1);
    expect(ids(), contains('old'));
  });

  test('while a video runs the smallest part goes first, and alone', () async {
    await put('old', 300000, daysOld: 9);
    await put('newer', 700000, daysOld: 5);
    await fill();
    await stage('large', 600000);
    await stage('small', 200000);
    final o = use(['large', 'small']);
    expect((await provider.moveInReplacing(o, one: true)).moved, 1);
    expect(moved(), {'src:small'});
    expect(ids(), contains('newer'));
    expect((await provider.moveInReplacing(o)).moved, 1);
    expect(moved(), {'src:small', 'src:large'});
    expect(ids(), isNot(contains('newer')));
  });

  group('the backup', () {
    test('what it has goes first, and it says whether it could be asked', () async {
      await put('old', 300000, daysOld: 9);
      await put('there', 300000, daysOld: 2);
      await fill();
      backup.has['there'] = Elsewhere.had;
      await stage('part', 100000);
      backup.reached = false;
      expect((await provider.moveInReplacing(use(['part']))).moved, 1);
      expect(backup.left, ['there']);
      expect(ids(), contains('old'));
      expect(provider.replaced.value.single.kept, Kept.elsewhereUnchecked);
      expect(provider.replaced.value.single.on, DateTime(2026, 12, 3));
      expect(Overwrite.gone(session()), isEmpty);
    });

    test('if it says now that it has not got it, that one stays, and another goes', () async {
      await put('old', 300000, daysOld: 9);
      await put('lost', 300000, daysOld: 20); // the oldest, so the next to go if nothing kept it
      await fill();
      backup.has['lost'] = Elsewhere.had;
      backup.lost.add('lost');
      await stage('part', 100000);
      expect((await provider.moveInReplacing(use(['part']))).moved, 1);
      expect(ids(), contains('lost'));
      expect(ids(), isNot(contains('old')));
      expect(Overwrite.gone(session()), {'old'});
    });

    test('a vault that has one which cannot be asked gives nothing up', () async {
      provider.dispose();
      provider = VaultProvider(vaultService: vault);
      await put('old', 300000);
      await fill();
      expect(await provider.mayReplace(use([]), 1000), isTrue);
      await session().putExtra('sync.config', {'server': 'https://backup.example.org'});
      expect(await provider.mayReplace(use([]), 1000), isFalse);
    });
  });

  test('a vault file that was found rolled back gives nothing up', () async {
    await put('old', 300000);
    await fill();
    session().rolledBack = true;
    await stage('part', 100000);
    expect(await provider.mayReplace(use([]), 1000), isFalse);
    expect((await provider.moveInReplacing(use(['part']))).stuck, isTrue);
    expect(ids(), contains('old'));
  });

  test('a photo does it too, but only once the phone is full as well', () async {
    await put('old', 600000);
    await fill();
    final jpeg = noise(300000, 7);
    phoneFree = Overwrite.spareBytes + 300000;
    expect(await provider.importPhoto(jpeg, overwriting: use([])), isNull, reason: 'it waits on the phone');
    expect(ids(), contains('old'));
    phoneFree = 1 * mb;
    expect(await provider.hasRoomForPhoto(4 * mb), isFalse);
    expect(await provider.hasRoomForPhoto(4 * mb, overwriting: use([])), isFalse, reason: 'not even then');
    expect(await provider.hasRoomForPhoto(1 * mb + 1, overwriting: use([])), isFalse);
    phoneFree = 50000;
    expect(await provider.hasRoomForPhoto(300000), isFalse);
    expect(await provider.hasRoomForPhoto(300000, overwriting: use([])), isTrue);
    expect(await provider.importPhoto(jpeg, overwriting: use([])), isNotNull);
    expect(ids(), isNot(contains('old')));
  });

  test('several go in one commit or none does', () async {
    await put('a', 100000);
    await put('b', 100000);
    final before = session().extras;
    await expectLater(session().deleteAll({'a', 'b'}, extras: (_) => {'j': 1, 'k': Object()}), throwsA(anything));
    expect(ids(), containsAll(['a', 'b']));
    expect(session().extras, before);
    await session().deleteAll({'a', 'b', 'never there'}, extras: (gone) => {'k': gone.length});
    expect(ids(), isEmpty);
    expect(session().extras['k'], 2, reason: 'those that were there');
    await vault.lock();
    await vault.unlockWithPin(pb('48291357'));
    expect(ids(), isEmpty);
    expect(session().extras['k'], 2, reason: 'those that were there');
  });
}
