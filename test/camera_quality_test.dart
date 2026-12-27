// The camera's quality on the Dart side: what the vault's owner chose is
// kept in the vault, reaches the camera and the capture keys (also when the
// recorder arms itself again), and nothing unknown gets through. A long
// recording's parts, and a raw photo, move in under names of their own.
//
// A fake recorder and camera stand in for the Android side.
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/camera/camera_quality.dart';
import 'package:gesture_unlock/camera/vault_camera.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/recorder/vault_recorder.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/viewers/file_kind.dart';

import 'support/pins.dart';

final DateTime at = DateTime(2026, 12, 24, 14, 3, 9);

/// A staged file: its bytes, and what the native side says of it.
class Staged {
  final Uint8List data;
  final Map<String, Object?> says;
  int given = 0;
  Staged(this.data, this.says);
}

class FakeRecorder {
  Map<String, Object?>? armed;
  int pairs = 0;
  int arms = 0;
  final Map<String, Staged> staged = {};
  final List<Staged> open = [];

  Future<Object?> handle(MethodCall call) async {
    final a = (call.arguments as Map?)?.cast<String, Object?>() ?? const {};
    switch (call.method) {
      case 'status':
        return {
          'armed': armed != null, 'recording': false, 'startedAt': 0, 'triggers': 0, //
          'armedKey': armed == null ? null : await VaultRecorder.keyId(armed!['key'] as Uint8List),
        };
      case 'keyPair':
        pairs++;
        return {
          'pub': Uint8List.fromList(List.filled(16, pairs)),
          'priv': Uint8List.fromList(List.filled(8, pairs + 100)),
        };
      case 'arm':
        arms++;
        armed = a;
      case 'disarm':
        armed = null;
      case 'pending':
        return [for (final e in staged.entries) {'id': e.key, 'size': e.value.data.length, 'modified': 0}];
      case 'open':
        return staged.containsKey(a['id']) ? {'video': true} : null;
      case 'videoOpen':
        final s = staged[a['id']]!;
        open.add(s);
        return {
          'handle': open.length - 1, 'length': s.data.length, 'startedAt': at.millisecondsSinceEpoch, //
          'durationMs': 0, 'complete': true, ...s.says,
        };
      case 'videoRead':
        final s = open[a['handle'] as int];
        final n = min(a['max'] as int, s.data.length - s.given);
        s.given += n;
        return Uint8List.sublistView(s.data, s.given - n, s.given);
      case 'discard':
        staged.remove(a['id']);
    }
    return null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const pin = '482913';
  const chosen = CameraQuality(video: 'best', photo: 'full', raw: true, tenBit: true, lessProcessed: true);
  late Directory tmp;
  late VaultService vault;
  late VaultProvider provider;
  late FakeRecorder rec;
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('camera_quality');
    vault = VaultService(
      crypto: VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
    );
    provider = VaultProvider(vaultService: vault);
    rec = FakeRecorder();
    VaultRecorder.debugAvailable = true;
    messenger.setMockMethodCallHandler(const MethodChannel('app.media/rec'), rec.handle);
    await vault.create(pin: pb(pin), initialChunks: 48);
  });

  tearDown(() async {
    VaultRecorder.debugAvailable = null;
    messenger.setMockMethodCallHandler(const MethodChannel('app.media/rec'), null);
    messenger.setMockMethodCallHandler(const MethodChannel('app.media/camera'), null);
    await vault.lock();
    provider.dispose();
    await tmp.delete(recursive: true);
  });

  test('what was chosen is kept in the vault; what is not known counts as standard', () async {
    expect(CameraQuality.of(vault.session!), CameraQuality.standard);
    await chosen.save(vault.session!);
    await vault.lock();
    final s = (await vault.unlockWithPin(pb(pin)))!;
    expect(CameraQuality.of(s), chosen);

    await s.putExtra(CameraQuality.extraKey, {'video': 'enormous', 'photo': 7, 'raw': 'yes'});
    expect(CameraQuality.of(s), CameraQuality.standard);
    await s.putExtra(CameraQuality.extraKey, 'best');
    expect(CameraQuality.of(s), CameraQuality.standard);
  });

  test('the capture keys get the chosen quality, at once and whenever they are armed again', () async {
    final s = vault.session!;
    void expectBest() {
      expect(rec.armed!['videoLevel'], 'best');
      expect(rec.armed!['photoLevel'], 'full');
      expect(rec.armed!['tenBit'], isTrue);
      expect(rec.armed!['lessProcessed'], isTrue);
    }

    // Not armed: choosing arms nothing.
    await provider.setCameraQuality(chosen);
    expect(rec.arms, 0);

    // Armed by itself at unlock.
    await const TriggerSettings(capture: true).save(s);
    await s.putExtra(RecordingKeys.armedKey, true);
    await provider.claimRecorder();
    expect(rec.arms, 1);
    expectBest();
    expect(rec.armed!['capture'], isTrue);

    // Changed while armed: the keys hear of it, and keep their trigger.
    await provider.setCameraQuality(chosen.copyWith(video: 'small'));
    expect(rec.arms, 2);
    expect(rec.armed!['videoLevel'], 'small');
    expect(rec.armed!['capture'], isTrue);
    await provider.setCameraQuality(chosen);

    // Armed again with a new key, a day later.
    final old = Map<String, Object?>.of((s.extras[RecordingKeys.extraKey] as Map).cast<String, Object?>());
    old['at'] = DateTime.now().toUtc().subtract(const Duration(days: 2)).toIso8601String();
    await s.putExtra(RecordingKeys.extraKey, old);
    final before = rec.arms;
    await provider.importRecordings();
    expect(rec.arms, before + 1);
    expectBest();
  });

  test('armed for another vault: choosing here changes nothing there', () async {
    final s = vault.session!;
    await RecordingKeys.publicKey(s);
    await s.putExtra(RecordingKeys.armedKey, true);
    await VaultRecorder.arm(Uint8List.fromList(List.filled(16, 77)));
    final before = rec.armed;
    await provider.setCameraQuality(chosen);
    expect(rec.armed, same(before));
  });

  test('the parts of a long recording, and a raw photo, move in as what they are', () async {
    final s = vault.session!;
    await RecordingKeys.publicKey(s);
    Uint8List bytes(int seed) => Uint8List.fromList(List.generate(200000 + seed, (i) => (i * seed) & 0xff));
    rec.staged['a'] = Staged(bytes(3), {'part': 1});
    rec.staged['b'] = Staged(bytes(5), {'part': 2, 'complete': false});
    rec.staged['c'] = Staged(bytes(7), {'raw': true});
    expect(await provider.importRecordings(startedHere: true), 3);
    final items = {for (final e in s.entries) e.item.title: e};
    expect(items.keys, unorderedEquals([
      'Video 2026-12-24 14.03.09.mp4',
      'Video 2026-12-24 14.03.09 (part 2) (cut short).mp4',
      'Photo 2026-12-24 14.03.09.dng',
    ]));
    final dng = items['Photo 2026-12-24 14.03.09.dng']!;
    expect(dng.item.category, ItemKind.image);
    expect(dng.item.mimeType, 'image/x-adobe-dng');
    expect(await s.readAll(dng), bytes(7));
    expect(items['Video 2026-12-24 14.03.09.mp4']!.item.category, ItemKind.video);
    expect(viewerKindFor('Photo.dng', 'application/octet-stream'), ViewerKind.image);
    expect(rec.staged, isEmpty);
  });

  test('the camera gets the quality, says what it offers, and the cover camera asks for nothing special', () async {
    final asked = <Map<String, Object?>>[];
    messenger.setMockMethodCallHandler(const MethodChannel('app.media/camera'), (call) async {
      asked.add((call.arguments as Map).cast<String, Object?>());
      return {
        'textureId': 1, 'width': 640, 'height': 480, 'front': false, 'video': false, //
        'photo': [8160, 6144], 'rawOn': true, 'raw': [4080, 3072],
        'zoomMin': 0.6, 'zoomMax': 10, 'zoomStops': [0.6, 1, 3.0], 'lightLevels': 5, 'canFocus': true,
        'brightnessMin': -12, 'brightnessMax': 12, 'brightnessStep': 0.1666,
        'lenses': [{'id': '2', 'zoom': 5.0}],
        'photoLevels': {'full': [8160, 6144]},
        'videoLevels': {
          'best': {
            'width': 3840, 'height': 2160, 'fps': 60, 'hevc': true, 'tenBit': false, //
            'bitRate': 120000000, 'stereo': true, 'secondsLeft': 2280,
          },
        },
      };
    });
    final c = await VaultCamera.open(quality: chosen, lens: '2');
    expect(asked.last, containsPair('videoLevel', 'best'));
    expect(asked.last, containsPair('raw', true));
    expect(asked.last, containsPair('lens', '2'));
    expect(c.raw, isTrue);
    expect(c.photo, (width: 8160, height: 6144));
    final o = c.offers;
    expect(o.zoomStops, [0.6, 1.0, 3.0]);
    expect(o.lenses.single, (id: '2', zoom: 5.0));
    expect(o.videoLevels.keys, ['best']);
    expect(o.videoLevels['best']!.left, const Duration(minutes: 38));
    expect(o.raw, (width: 4080, height: 3072));

    await VaultCamera.open(located: false);
    expect(asked.last['located'], isFalse);
    expect(asked.last, containsPair('videoLevel', 'standard'));
    expect(asked.last, containsPair('raw', false));
  });

  test('what a photo can take at most, before it is taken', () {
    const little = 1024 * 1024;
    // The same numbers as in CameraPlanTest.kt: both sides count alike.
    expect(photoBytes((width: 1280, height: 720)), 1382400 + little);
    expect(photoBytes((width: 4080, height: 3060)), 18727200 + little);
    expect(photoBytes((width: 16320, height: 12240)), 64 * 1024 * 1024 + little);
  });

  test('a camera that says nothing of what it offers offers nothing', () async {
    messenger.setMockMethodCallHandler(const MethodChannel('app.media/camera'),
        (call) async => {'textureId': 1, 'width': 640, 'height': 480, 'front': false, 'video': true});
    final c = await VaultCamera.open(video: true);
    expect(c.photo, isNull);
    expect(c.raw, isFalse);
    expect(c.offers.zoomStops, [1.0]);
    expect(c.offers.videoLevels, isEmpty);
    expect(c.offers.lightLevels, 0);
    expect(c.offers.raw, isNull);
  });
}
