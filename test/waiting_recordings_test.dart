// What was recorded and finds no room in the vault: it waits, encrypted,
// where it is; it moves in by itself once there is room, or at a later
// unlock, however long that takes; and it still says how it came.
//
// A fake recorder stands in for the Android side; the vault is a real one,
// with pieces of 2 MiB (1.5 MiB of data in the main one).
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/recorder/vault_recorder.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/bulk_crypto.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/shells/piece_io.dart';
import 'package:gesture_unlock/vault/shells/piece_sizes.dart';
import 'package:gesture_unlock/vault/vault_container.dart';

import 'support/pins.dart';

const int mb = 1024 * 1024;
final DateTime at = DateTime(2026, 12, 24, 14, 3, 9);

Uint8List noise(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

/// A staged file: whose it is, its bytes, what the native side says of it.
class Staged {
  final Uint8List pub;
  final Uint8List data;
  final Map<String, Object?> says;
  final bool photo;
  Staged(this.pub, this.data, this.says, {this.photo = false});
}

/// A phone whose storage turns out to be full when the container grows.
class FullDisk extends DartBulkCrypto {
  const FullDisk();
  @override
  Future<void> fillRandom(RandomAccessFile raf, File file, int offset, int length, {void Function(double progress)? onProgress}) async =>
      throw const FileSystemException('write failed', '', OSError('No space left on device', 28));
}

/// The staging area, which outlives the app.
class FakeRecorder {
  int pairs = 0;
  final Map<String, Staged> staged = {};
  final List<(Staged, int)> _open = [];

  /// The videos opened, by id: all of one is read for that.
  final List<String> opened = [];

  /// When they were finished.
  int modified = 0;

  /// Called when the waiting files are listed.
  Future<void> Function()? onList;

  /// The storage can't be read just now.
  bool failOpen = false;

  /// The phone has no room for another file.
  bool full = false;

  /// Files whose owner can't be told from outside: of version 2.1.0...
  final Set<String> old = {};

  /// ...or damaged.
  final Set<String> damaged = {};

  /// Sound recordings, not videos.
  final Set<String> sounds = {};

  /// A video can't be read to its end just now.
  bool failVideo = false;

  /// Called when a file is looked at.
  Future<void> Function(String id)? onLook;

  Future<Object?> handle(MethodCall call) async {
    final a = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
    bool mine(Staged s) => listEquals(s.pub, a['pub'] as Uint8List?);
    switch (call.method) {
      case 'status':
        return {'armed': false, 'recording': false, 'startedAt': 0, 'triggers': 0};
      case 'keyPair':
        pairs++;
        return {'pub': Uint8List.fromList(List.filled(16, pairs)), 'priv': Uint8List.fromList(List.filled(8, pairs + 100))};
      case 'pending':
        final list = [for (final e in staged.entries) {'id': e.key, 'size': e.value.data.length, 'modified': modified}];
        await onList?.call();
        return list;
      case 'owner':
        await onLook?.call(a['id'] as String);
        if (old.contains(a['id']) || damaged.contains(a['id'])) return VaultRecorder.ownerUnknown;
        final pubs = (a['pubs'] as List).cast<Uint8List>();
        final i = pubs.indexWhere((p) => listEquals(p, staged[a['id']]!.pub));
        return i < 0 ? VaultRecorder.ownerNone : i;
      case 'open':
        if (failOpen || damaged.contains(a['id'])) throw PlatformException(code: 'bulk');
        final s = staged[a['id']]!;
        if (!mine(s)) return null;
        if (sounds.contains(a['id'])) {
          return {'data': s.data, 'ext': 'm4a', 'startedAt': at.millisecondsSinceEpoch, 'durationMs': 0, 'complete': true, ...s.says};
        }
        if (!s.photo) return {'video': true};
        return {'photo': true, 'data': s.data, 'ext': 'jpg', 'startedAt': at.millisecondsSinceEpoch, 'durationMs': 0, 'complete': true};
      case 'videoOpen':
        if (failVideo) throw PlatformException(code: 'bulk');
        final s = staged[a['id']]!;
        if (!mine(s)) return null;
        opened.add(a['id'] as String);
        _open.add((s, 0));
        return {
          'handle': _open.length - 1, 'length': s.data.length, 'startedAt': at.millisecondsSinceEpoch, //
          'durationMs': 0, 'complete': true, ...s.says,
        };
      case 'videoRead':
        final h = a['handle'] as int;
        final (s, given) = _open[h];
        final n = min(a['max'] as int, s.data.length - given);
        _open[h] = (s, given + n);
        return Uint8List.sublistView(s.data, given, given + n);
      case 'keepPhoto':
        if (full) throw PlatformException(code: 'bulk', message: 'write failed: ENOSPC (No space left on device)');
        final id = 'photo${staged.length}';
        staged[id] = Staged(Uint8List.fromList(a['key'] as Uint8List), Uint8List.fromList(a['jpeg'] as Uint8List), const {}, photo: true);
        return id;
      case 'discard':
        staged.remove(a['id']);
    }
    return null;
  }
}

bool listEquals(Uint8List a, Uint8List? b) => b != null && a.length == b.length && [for (var i = 0; i < a.length; i++) a[i] == b[i]].every((x) => x);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const pin = '48291357';
  late Directory tmp;
  late FolderShellHost host;
  late VaultService vault;
  late VaultProvider provider;
  late FakeRecorder rec;
  int? phoneFree;

  /// Instead, a phone with so much free, less with all the vault takes.
  int? phoneSize;
  int used() => tmp.listSync(recursive: true).whereType<File>().fold(0, (n, f) => n + f.lengthSync());
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  /// The app starts: nothing but what is on the storage is left of before.
  void start({BulkCrypto? bulk}) {
    vault = VaultService(
      crypto: VaultCrypto(
        bulk: bulk,
        phoneFree: () async => phoneSize == null ? phoneFree : phoneSize! - used(),
        binding: FixedDeviceBinding(),
        pinParams: KdfParams.testing,
        growChunks: 4,
        shells: host,
        pieceSizes: PieceSizes(capBytes: 2 * mb),
      ),
      storageDir: () async => tmp,
    );
    provider = VaultProvider(vaultService: vault);
  }

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('waiting_recordings');
    host = FolderShellHost(Directory('${tmp.path}/shells'));
    rec = FakeRecorder();
    phoneFree = phoneSize = null;
    VaultRecorder.debugAvailable = true;
    messenger.setMockMethodCallHandler(const MethodChannel('app.media/rec'), rec.handle);
    start();
    await vault.create(pin: pb(pin), initialChunks: 8);
    await RecordingKeys.publicKey(vault.session!);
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
  Future<Uint8List> key() => RecordingKeys.publicKey(session());
  Future<void> stage(String id, Uint8List data, {int part = 1}) async => rec.staged[id] = Staged(await key(), data, {'part': part});
  List<String> titles() => [for (final e in session().entries) e.item.title]..sort();
  (int, int) waits() => (provider.waitingForRoom.value.count, provider.waitingForRoom.value.bytes);
  VaultItem item(String id) => VaultItem(
        id: id, title: id, category: ItemKind.document, mimeType: 'application/octet-stream', //
        fileSizeBytes: 0, createdAt: at, updatedAt: at,
      );
  Future<VaultItem> put(String id, int bytes) async {
    await session().importBytes(noise(bytes, id.hashCode), item(id));
    return item(id);
  }

  /// Until what the vault does by itself is done.
  Future<void> until(bool Function() ok, String what) async {
    for (var i = 0; i < 400 && !ok(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(ok(), isTrue, reason: what);
  }

  Future<void> restart({BulkCrypto? bulk}) async {
    await vault.lock();
    provider.dispose();
    start(bulk: bulk);
    expect(await vault.unlockWithPin(pb(pin)), isNotNull);
  }

  const video = 'Video 2026-12-24 14.03.09';

  group('sound that is missing', () {
    Future<void> three() async {
      Future<void> put(String id, int seed, Map<String, Object?> says) async => rec.staged[id] = Staged(await key(), noise(20000, seed), says);
      await put('v', 1, {'soundMissingMs': 3240});
      await put('s', 2, {'soundMissingMs': 12000, 'complete': false});
      await put('t', 3, {'soundMissingMs': 99});
      rec.sounds.addAll(['s', 't']);
    }

    test('is in the name, and of what was recorded while the vault was locked only there', () async {
      await three();
      expect(await provider.importRecordings(), 3);
      expect(titles(), [
        'Recording 2026-12-24 14.03.09 (cut short) (12.0 s of sound missing) (while locked).m4a',
        'Recording 2026-12-24 14.03.09 (while locked).m4a',
        '$video (3.2 s of sound missing) (while locked).mp4',
      ]);
      expect(provider.soundMissing, Duration.zero, reason: 'nobody waits to be told');
    });

    test('is in the name of what the open vault recorded, too, and told to the screen, each time anew', () async {
      await three();
      expect(await provider.importRecordings(startedHere: true), 3);
      expect(titles(), [
        'Recording 2026-12-24 14.03.09 (cut short) (12.0 s of sound missing).m4a',
        'Recording 2026-12-24 14.03.09.m4a',
        '$video (3.2 s of sound missing).mp4',
      ]);
      expect(provider.soundMissing, const Duration(milliseconds: 12099), reason: 'the camera counts its own');
      await provider.importRecordings(startedHere: true);
      expect(provider.soundMissing, Duration.zero);
    });
  });

  group('how much still fits', () {
    /// A file of [VaultSession.roomLeft] fits; one that is larger by the
    /// little that is kept for the index, and a chunk, does not.
    Future<void> check(String when) async {
      final room = await session().roomLeft();
      const chunk = 64 * 1024;
      await expectLater(session().importBytes(noise(room + 8 * chunk, 1), item('large')), throwsA(isA<NeedsMoreShellsException>()),
          reason: '$when: more than $room');
      expect(await session().roomLeft(), room, reason: '$when: a refusal takes nothing');
      await session().importBytes(noise(room, 2), item('fits'));
      expect(await session().roomLeft(), lessThan(3 * chunk), reason: when);
      await session().delete('fits');
    }

    test('counts what is free, what may still be added, and nothing of others', () async {
      await check('new');
      await put('a', 300000);
      await put('b', 500000);
      await check('with files');
      await session().delete('a');
      await check('after deleting one');

      // Three pieces more: one of them holds data.
      final before = await session().roomLeft();
      for (var i = 0; i < 3; i++) {
        host.install(i);
      }
      await session().attachShells([0, 1, 2]);
      expect(await session().roomLeft(), greaterThan(before + mb));
      await check('with storage pieces');
    });

    test('growing takes from the phone what it says, storage pieces and their spare copies too', () async {
      // By an open file: Windows is late to tell how large others have got.
      int length(File f) {
        final raf = f.openSync();
        try {
          return raf.lengthSync();
        } finally {
          raf.closeSync();
        }
      }

      int onPhone() => [for (final f in tmp.listSync(recursive: true).whereType<File>()) length(f)].fold(0, (a, b) => a + b);
      for (var i = 0; i < 4; i++) {
        host.install(i);
      }
      await session().attachShells([0, 1, 2, 3]);
      final costs = <int>{};
      const chunk = 64 * 1024, step = 4 * chunk;
      for (var i = 0; await session().roomLeft() > 200000; i++) {
        final room = await session().room(), before = onPhone(), size = await session().capacityBytes;
        await session().importBytes(noise(200000, i), item('f$i'));
        final grown = (await session().capacityBytes - size) ~/ chunk;
        expect(onPhone() - before, room.cost(grown), reason: '$i: $grown chunks');
        if (grown == 4) costs.add(onPhone() - before);
      }
      expect(costs, containsAll(<int>[step, 3 * step]), reason: 'in the main piece; in the first storage piece');
    });

    test('in a decoy it is the room below the other vault', () async {
      await put('a', 300000);
      final whole = await session().roomLeft();
      await session().createDecoy(pin: pb('73519428'));
      await vault.lock();
      expect(await vault.unlockWithPin(pb('73519428')), isNotNull);
      expect(await session().roomLeft(), lessThan(whole));
      await check('decoy');
      await vault.lock();
      expect(await vault.unlockWithPin(pb(pin)), isNotNull);
      expect(await session().readAll(session().entryById('a')!), noise(300000, 'a'.hashCode));
    });
  });

  test('a part that does not fit waits where it is, is not even opened, and holds up nothing', () async {
    await stage('p1', noise(400000, 1));
    await stage('p2', noise(4 * mb, 2), part: 2);
    await stage('p3', noise(200000, 3), part: 3);
    rec.staged['other'] = Staged(Uint8List.fromList(List.filled(16, 99)), noise(4 * mb, 4), const {});
    expect(await provider.importRecordings(startedHere: true), 2);
    expect(titles(), ['$video (part 3).mp4', '$video.mp4']);
    expect(rec.staged.keys, ['p2', 'other']);
    expect(waits(), (1, 4 * mb), reason: 'another vault\'s is not counted');
    expect(provider.waitingForRoom.value.forPhone, isFalse, reason: 'the vault itself is full');
    expect(rec.opened, isNot(contains('p2')), reason: 'all of it would be read for nothing');
  });

  test('one that only just does not fit is left whole', () async {
    // Within the margin of the first guess: it is opened, and then refused.
    final data = noise(await session().roomLeft() + 600000, 1);
    await stage('p1', data);
    expect(await provider.importRecordings(startedHere: true), 0);
    expect(rec.opened, ['p1']);
    expect(waits(), (1, data.length));
    expect(rec.staged['p1']!.data, data);
    expect(titles(), isEmpty);
  });

  test('it moves in by itself when something is deleted', () async {
    final big = await put('big', 900000);
    final data = noise(700000, 5);
    await stage('p1', data);
    expect(await provider.importRecordings(startedHere: true), 0);
    expect(waits(), (1, data.length));

    await provider.deleteItem(big);
    await until(() => rec.staged.isEmpty, 'the part moved in');
    await until(() => waits() == (0, 0), 'nothing waits');
    expect(titles(), ['$video.mp4'], reason: 'this vault recorded it: not "while locked"');
    expect(await session().readAll(session().entries.single), data);
    await until(() => provider.filteredItems.length == 1, 'the list shows it');
  });

  test('it moves in when the last of several things is deleted', () async {
    final four = [for (var i = 0; i < 4; i++) await put('f$i', 300000)];
    await stage('p1', noise(1300000, 5)); // fits once all four are gone
    expect(await provider.importRecordings(startedHere: true), 0);
    // Not one after the other has done: each may find the vault still too full.
    await Future.wait([for (final f in four) provider.deleteItem(f)]);
    await until(() => rec.staged.isEmpty, 'the part moved in');
  });

  test('room made while others are being looked at is not missed', () async {
    final big = await put('big', 900000);
    await stage('p1', noise(4 * mb, 16));
    await stage('p2', noise(700000, 17), part: 2);
    await stage('p3', noise(100000, 18), part: 3);
    // p2 was found too large when the run comes to p3: then there is room.
    rec.onLook = (id) async {
      if (id != 'p3') return;
      rec.onLook = null;
      await provider.deleteItem(big);
    };
    expect(await provider.importRecordings(startedHere: true), 1);
    await until(() => rec.staged.length == 1, 'the second part moved in');
    expect(titles(), ['$video (part 2).mp4', '$video (part 3).mp4']);
  });

  test('it moves in when storage was added', () async {
    final data = noise(1700000, 6);
    await stage('p1', data);
    expect(await provider.importRecordings(startedHere: true), 0);
    for (var i = 0; i < 3; i++) {
      host.install(i);
    }
    await session().attachShells([0, 1, 2]);
    provider.roomMade();
    await until(() => rec.staged.isEmpty, 'the part moved in');
    expect(await session().readAll(session().entries.single), data);
  });

  test('after a restart it still waits, and moves in once there is room', () async {
    final big = await put('big', 900000);
    final data = noise(700000, 7);
    await stage('p1', data, part: 2);
    expect(await provider.importRecordings(startedHere: true), 0);

    await restart();
    expect(waits(), (0, 0), reason: 'not known before the first look');
    await provider.loadVault();
    await until(() => waits() == (1, data.length), 'it is found waiting');
    expect(rec.staged.keys, ['p1']);

    await provider.deleteItem(big);
    await until(() => rec.staged.isEmpty, 'the part moved in');
    expect(titles(), ['$video (part 2)${VaultProvider.whileLocked}.mp4'], reason: 'nobody watched over it meanwhile');
    expect(await session().readAll(session().entries.single), data);
  });

  test('with room made before the restart it moves in at the unlock', () async {
    await put('big', 900000);
    final data = noise(700000, 8);
    await stage('p1', data);
    expect(await provider.importRecordings(startedHere: true), 0);
    // The app ends before it tries again.
    provider.dispose();
    await session().delete('big');
    await vault.lock();
    start();
    expect(await vault.unlockWithPin(pb(pin)), isNotNull);
    expect(rec.staged.keys, ['p1']);
    await provider.loadVault();
    await until(() => rec.staged.isEmpty, 'the part moved in');
    expect(await session().readAll(session().entries.single), data);
  });

  test('its key is kept as long as it waits, and forgotten afterwards', () async {
    final big = await put('big', 900000);
    final data = noise(700000, 9);
    final first = await key();
    await stage('p1', data);
    expect(await provider.importRecordings(startedHere: true), 0);

    /// Moves every date of the stored pairs back.
    Future<void> daysPass(int days) async {
      final s = session();
      String back(Object? d) => DateTime.parse(d as String).subtract(Duration(days: days)).toIso8601String();
      await s.putExtras({
        RecordingKeys.extraKey: {...(s.extras[RecordingKeys.extraKey] as Map).cast<String, Object?>()}..update('at', back),
        RecordingKeys.oldKey: [
          for (final o in (s.extras[RecordingKeys.oldKey] as List?) ?? const [])
            {...(o as Map).cast<String, Object?>()}..update('retired', back),
        ],
      });
    }

    bool known(Uint8List pub) => RecordingKeys.all(session()).any((k) => listEquals(k.pub, pub));
    await daysPass(2);
    await provider.importRecordings();
    final second = await key();
    expect(listEquals(second, first), isFalse, reason: 'the pair was replaced');
    for (var i = 0; i < 3; i++) {
      await daysPass(10);
      await provider.importRecordings();
    }
    expect(waits(), (1, data.length));
    expect(known(first), isTrue, reason: 'the recording could never be opened again');
    expect(known(second), isFalse, reason: 'nothing waits for this one: forgotten after a week');

    await provider.deleteItem(big);
    await until(() => rec.staged.isEmpty, 'the part moved in');
    expect(await session().readAll(session().entries.single), data);
    await provider.importRecordings();
    expect(known(first), isFalse, reason: 'nothing waits for it any more');
  });

  test('what came while the vault was locked says so, though it moves in after something recorded here', () async {
    final big = await put('big', 900000);
    await stage('old', noise(700000, 10));
    expect(await provider.importRecordings(), 0);
    await stage('new', noise(100000, 11), part: 2);
    expect(await provider.importRecordings(startedHere: true), 1);
    expect(titles(), ['$video (part 2).mp4', 'big']);
    await provider.deleteItem(big);
    await until(() => rec.staged.isEmpty, 'the older one moved in');
    expect(titles(), ['$video (part 2).mp4', '$video${VaultProvider.whileLocked}.mp4']);
  });

  test('and also if it moves in together with something recorded here', () async {
    await stage('old', noise(100000, 19));
    rec.failOpen = true;
    expect(await provider.importRecordings(), 0);
    rec.failOpen = false;
    await stage('new', noise(100000, 20), part: 2);
    expect(await provider.importRecordings(startedHere: true), 2);
    expect(titles(), ['$video (part 2).mp4', '$video${VaultProvider.whileLocked}.mp4']);
  });

  test('what is recorded while others are being moved in is moved in too', () async {
    await stage('old', noise(100000, 12));
    final listed = Completer<void>(), goOn = Completer<void>();
    rec.onList = () async {
      rec.onList = null;
      listed.complete();
      await goOn.future;
    };
    final first = provider.importRecordings();
    await listed.future;
    await stage('new', noise(100000, 13), part: 2);
    final second = provider.importRecordings(startedHere: true);
    goOn.complete();
    expect(await first, 1);
    expect(await second, 1);
    expect(titles(), ['$video (part 2).mp4', '$video${VaultProvider.whileLocked}.mp4']);
  });

  test('a photo that finds no room waits as well, rather than be lost', () async {
    final room = await session().roomLeft();
    final big = await put('big', room - 100000);
    final jpeg = noise(400000, 14);
    expect(await provider.importPhoto(jpeg), isNull);
    expect(waits(), (1, jpeg.length));
    expect(listEquals(rec.staged.values.single.pub, await key()), isTrue);
    await provider.deleteItem(big);
    await until(() => rec.staged.isEmpty, 'the photo moved in');
    final e = session().entries.single;
    expect(e.item.title, 'Photo 2026-12-24 14.03.09.jpg');
    expect(await session().readAll(e), jpeg);
    expect(await provider.importPhoto(jpeg), isNotNull, reason: 'with room it goes straight in');
  });

  for (final when in ['before it is stored', 'while it is stored']) {
    test('a photo is not lost when the vault locks $when: it waits, sealed to the vault it was taken in', () async {
      final takenIn = session(), pub = await key();
      final jpeg = noise(700000, 24);
      Future<Object?>? storing;
      if (when == 'while it is stored') {
        storing = provider.importPhoto(jpeg, takenIn: takenIn, key: pub);
        await Future<void>.delayed(Duration.zero);
      }
      await vault.lock();
      storing ??= provider.importPhoto(jpeg, takenIn: takenIn, key: pub);
      final stored = await storing;
      await vault.unlockWithPin(pb(pin));
      if (stored == null) {
        expect(rec.staged.values.single.data, jpeg);
        expect(listEquals(rec.staged.values.single.pub, pub), isTrue);
        expect(await provider.importRecordings(), 1);
      }
      final e = session().entries.single;
      expect(await session().readAll(e), jpeg);
      expect(rec.staged, isEmpty);
    });
  }

  for (final foundOut in ['beforehand', 'while it grows']) {
    test('a photo is not lost either when the phone is too full for the vault to grow, found out $foundOut', () async {
      await restart(bulk: foundOut == 'beforehand' ? null : const FullDisk());
      phoneFree = foundOut == 'beforehand' ? 20 * mb : null;
      final size = await session().capacityBytes;
      final jpeg = noise(700000, 21);
      expect(await provider.importPhoto(jpeg), isNull);
      expect(rec.staged.values.single.data, jpeg);
      expect(waits(), (1, jpeg.length));
      expect(provider.waitingForRoom.value.forPhone, isTrue, reason: 'more storage pieces would not help');
      expect(await session().capacityBytes, size, reason: 'the phone was not filled up for nothing');
      expect(await provider.importPhoto(noise(50000, 22)), isNotNull, reason: 'this one fits without growing');
      if (foundOut != 'beforehand') return;
      // It is tried again with every change, and once the phone has room...
      expect(rec.staged, hasLength(1));
      phoneFree = 200 * mb;
      await put('x', 1000);
      await until(() => rec.staged.isEmpty, 'the photo moved in');
    });
  }

  group('a photo is only taken if something can hold it:', () {
    const most = 700000;
    setUp(() async {
      // Two of its blocks stay free: enough for the small photo only.
      final free = (await session().room()).free;
      await put('fill', free - 2 * ContainerLayout.chunkPayload - 100);
    });

    test('the phone, where it can wait', () async {
      phoneFree = most;
      expect(await provider.hasRoomForPhoto(most), isTrue);
      expect(await provider.importPhoto(noise(most, 30)), isNull);
      expect(rec.staged, hasLength(1));
    });

    test('or the vault, though the phone has nothing left', () async {
      phoneFree = 0;
      expect(await provider.hasRoomForPhoto(100000), isTrue);
      rec.full = true;
      expect(await provider.importPhoto(noise(100000, 31)), isNotNull);
    });

    test('with neither, none', () async {
      phoneFree = 0;
      expect(await provider.hasRoomForPhoto(most), isFalse);
      phoneFree = most - 1;
      expect(await provider.hasRoomForPhoto(most), isFalse, reason: 'a part of it is of no use');
    });

    test('where it is not known, it is taken', () async {
      phoneFree = null;
      expect(await provider.hasRoomForPhoto(most), isTrue);
    });

    test('and if the phone fills up between the two, that is said, and nothing is left half done', () async {
      phoneFree = most;
      expect(await provider.hasRoomForPhoto(most), isTrue);
      phoneFree = 0;
      rec.full = true;
      await expectLater(provider.importPhoto(noise(most, 32)), throwsA(predicate(phoneIsFull)));
      expect(waits(), (0, 0), reason: 'nothing is said to wait that is not there');
      expect(titles(), ['fill']);
      rec.full = false;
      phoneFree = most;
      expect(await provider.importPhoto(noise(most, 33)), isNull);
      expect(waits(), (1, most), reason: 'the next one is kept');
    });
  });

  test('where the phone is too full for a whole step, the vault grows by the largest part of one that fits', () async {
    // Whole steps are four chunks here, the smallest one.
    const chunk = 64 * 1024;
    /// Fills the vault, then a photo with so many chunks free on the phone:
    /// by how many the vault grew for it, or null: it waits.
    Future<int?> grownWith(int has, int seed, {int takes = 4}) async {
      phoneSize = null;
      phoneFree = 200 * mb;
      final free = (await session().room()).free;
      if (free > 0) await put('fill$seed', free);
      phoneSize = used() + VaultRoom.spareBytes + has * chunk;
      final before = await session().capacityBytes;
      final photo = noise(takes * chunk - 5000, seed);
      final item = await provider.importPhoto(photo);
      final grown = (await session().capacityBytes - before) ~/ chunk;
      if (item == null) {
        expect(grown, lessThanOrEqualTo(has));
        expect(rec.staged.values.single.data, photo, reason: 'kept');
        rec.staged.clear();
        return null;
      }
      expect(await session().readAll(session().entryById(item.id)!), photo);
      return grown;
    }

    var has = 0;
    int? grown;
    while ((grown = await grownWith(has, has)) == null) {
      has++;
      expect(has, lessThan(4), reason: 'less than a whole step was enough');
    }
    expect(has, greaterThan(0));
    expect(grown, has, reason: 'by what there was, no more');
    for (final takes in [4, 5]) {
      expect((await grownWith(200, 200 + takes, takes: takes))! % 4, 0, reason: 'whole steps where there is room for them');
    }
  });

  test('nor is a video opened for nothing while the phone is too full; it waits', () async {
    for (var i = 0; i < 3; i++) {
      host.install(i);
    }
    await session().attachShells([0, 1, 2]);
    phoneFree = 20 * mb;
    final data = noise(2200000, 23);
    await stage('p1', data);
    expect(await provider.importRecordings(startedHere: true), 0);
    expect(waits(), (1, data.length));
    expect(rec.opened, isEmpty);
    expect(provider.waitingForRoom.value.forPhone, isTrue);
    phoneFree = 200 * mb;
    await put('x', 1000);
    await until(() => rec.staged.isEmpty, 'it moved in');
  });

  test('each vault is told only of its own, though both have something waiting', () async {
    // The other vault's: from its camera, and from the capture keys, which
    // seal to the same key while it is locked.
    await stage('mine1', noise(4 * mb, 30));
    await stage('mine2', noise(3 * mb, 31), part: 2);
    await session().createDecoy(pin: pb('73519428'));
    expect(await provider.importRecordings(startedHere: true), 0);
    expect(waits(), (2, 7 * mb));
    expect(provider.waitingOf(['mine1', 'gone']), 1, reason: 'of one video, not of all');

    await vault.lock();
    expect(await vault.unlockWithPin(pb('73519428')), isNotNull);
    await key(); // makes the decoy's pair
    await stage('decoy1', noise(5 * mb, 32));
    rec.staged['oldOfOther'] = Staged(rec.staged['mine1']!.pub, noise(mb, 33), const {});
    await stage('damaged', noise(6 * mb, 34));
    rec.old.add('oldOfOther');
    rec.damaged.add('damaged');
    expect(waits(), (0, 0), reason: 'nothing left of the other vault');
    expect(await provider.importRecordings(startedHere: true), 0);
    expect(waits(), (1, 5 * mb), reason: 'whose the others are, or that there are any, is not said');
    expect(provider.waitingOf(['mine1', 'mine2', 'decoy1', 'oldOfOther', 'damaged']), 1);

    await vault.lock();
    expect(await vault.unlockWithPin(pb(pin)), isNotNull);
    rec.staged.remove('oldOfOther');
    expect(await provider.importRecordings(), 0);
    expect(waits(), (2, 7 * mb), reason: "nor is this one told of the decoy's");
    expect(provider.waitingOf(['mine1', 'mine2', 'decoy1', 'damaged']), 2);
  });

  test('a lock forgets what waited: the next vault is not told', () async {
    await put('big', 900000);
    await stage('p1', noise(700000, 15));
    expect(await provider.importRecordings(startedHere: true), 0);
    expect(waits().$1, 1);
    await vault.lock();
    await until(() => waits() == (0, 0), 'forgotten');
  });
}
