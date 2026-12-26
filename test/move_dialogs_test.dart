// Stage 4e: the screens of a move in parts (a vault spread over storage
// pieces). Settings says how many files it makes and asks for a place for
// each before anything is written (a cancelled pick deletes the documents
// already made); Move a vault here says how many storage pieces the copy
// needs and how many are there, offers to add them, and goes no further.
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/screens/move_in_screen.dart';
import 'package:gesture_unlock/screens/settings_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_mover.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/shells/piece_io.dart';
import 'package:gesture_unlock/vault/shells/piece_sizes.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';

import 'support/pins.dart';

const realPin = '48291357';
const mb = 1024 * 1024;

/// A part written to a file.
class _FileSink implements MovePartSink {
  final File file;
  final RandomAccessFile _raf;
  _FileSink(this.file) : _raf = file.openSync(mode: FileMode.write);
  @override
  Future<void> write(Uint8List bytes) async => _raf.writeFromSync(bytes);
  @override
  Future<void> close() async => _raf.closeSync();
  @override
  Future<void> discard() async {}
}

void main() {
  late Directory tmp;
  late FolderShellHost hostA, hostB;
  late VaultService a, b;
  final calls = <MethodCall>[];
  const copyChannel = MethodChannel('app.media/copy');

  VaultCrypto crypto(FolderShellHost h, int seed) => VaultCrypto(
        binding: FixedDeviceBinding(Uint8List(32)..fillRange(0, 32, seed)),
        pinParams: KdfParams.testing,
        growChunks: 4,
        shells: h,
        pieceSizes: PieceSizes(capBytes: 2 * mb),
      );

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('move_dialogs');
    hostA = FolderShellHost(Directory('${tmp.path}/a/shells'));
    hostB = FolderShellHost(Directory('${tmp.path}/b/shells'));
    a = VaultService(crypto: crypto(hostA, 1), storageDir: () async => Directory('${tmp.path}/a'));
    b = VaultService(crypto: crypto(hostB, 2), storageDir: () async => Directory('${tmp.path}/b'));
    calls.clear();
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(copyChannel, null);
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  void tall(WidgetTester t) {
    t.view.physicalSize = const Size(1080, 9000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
  }

  UnlockProvider provider(VaultService v) => UnlockProvider(
        vaultService: v,
        authService: AuthService(),
        shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
        afterLock: () async {},
      );

  Widget app(VaultService v, UnlockProvider u, Widget home) => MultiProvider(
        providers: [
          Provider<VaultService>.value(value: v),
          ChangeNotifierProvider<UnlockProvider>.value(value: u),
        ],
        child: MaterialApp(home: home),
      );

  Future<void> settle(WidgetTester t, [int rounds = 30]) async {
    for (var i = 0; i < rounds; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 20));
    }
  }

  /// A vault spread over six shells on phone A.
  Future<VaultSession> spread() async {
    final s = await a.create(pin: pb(realPin), initialChunks: 2);
    for (var i = 0; i < 6; i++) {
      hostA.install(i);
    }
    await s.attachShells([0, 1, 2, 3, 4, 5]);
    final r = Random(1);
    for (var i = 0; i < 4; i++) {
      await s.importBytes(Uint8List.fromList(List.generate(700 * 1000, (_) => r.nextInt(256))), VaultItem(
        id: 'f$i',
        title: 'f$i',
        category: ItemKind.document,
        mimeType: 'application/octet-stream',
        fileSizeBytes: 0,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      ));
    }
    return s;
  }

  testWidgets('Settings: says how many files; a pick cancelled half-way deletes the documents made, writes nothing', (t) async {
    tall(t);
    late UnlockProvider u;
    late int parts;
    await t.runAsync(() async {
      final s = await spread();
      parts = s.movePartCount;
      await a.lock();
      u = provider(a);
      for (var i = 0; i < 50 && !u.stateKnown; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await u.verifyPin(pb(realPin));
    });
    expect(parts, greaterThan(2));
    var picks = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(copyChannel, (c) async {
      calls.add(c);
      if (c.method == 'create') return ++picks == 1 ? 'content://doc/1' : null; // the second pick is cancelled
      return true;
    });
    await t.pumpWidget(app(a, u, const SettingsScreen()));
    await t.pump();
    await t.tap(find.text('Move to another phone or app'));
    await t.pumpAndSettle();
    await typePin(t, realPin);
    await t.tap(find.byKey(const Key('confirm-pin-ok')));
    await settle(t);
    expect(find.textContaining('it goes as $parts files, none over 3 GB'), findsOneWidget);
    await t.tap(find.byKey(const Key('move-out-go')));
    await settle(t);
    expect([for (final c in calls) c.method], ['create', 'create', 'delete'],
        reason: 'a place for the first, the second cancelled, the first document deleted; nothing opened or written');
    expect(calls.first.arguments['name'], 'trim-projects-1-of-$parts.bak');
    expect(calls.last.arguments['uri'], 'content://doc/1');
    await t.pumpWidget(const SizedBox());
    // Locked from the test's zone: the PIN check queued work there.
    var locked = false;
    a.lock().whenComplete(() => locked = true).ignore();
    for (var i = 0; i < 200 && !locked; i++) {
      await settle(t, 1);
    }
    expect(locked, isTrue);
    await t.pump(const Duration(minutes: 1));
    u.dispose();
  });

  testWidgets('Move a vault here: a copy in parts says how many storage pieces it needs, offers to add them, writes nothing', (t) async {
    tall(t);
    late List<File> parts;
    late Uint8List code;
    late int needed;
    late UnlockProvider u;
    await t.runAsync(() async {
      final s = await spread();
      final files = <int, File>{};
      code = await s.exportPartsForTransfer((k, n) async => _FileSink(files[k] = File('${tmp.path}/part$k')));
      parts = [for (var k = 0; k < files.length; k++) files[k]!];
      await a.lock();
      needed = VaultContainer.shellsNeededFor((await VaultContainer.transferInfo(parts[0], code)).parts!, b.crypto);
      hostB.install(0); // one there
      u = provider(b);
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(copyChannel, (c) async {
      calls.add(c);
      switch (c.method) {
        case 'open':
          return Uri.file(parts[0].path).toString();
        case 'copyIn':
          File(c.arguments['path'] as String)
            ..parent.createSync(recursive: true)
            ..writeAsBytesSync(File(Uri.parse(c.arguments['uri'] as String).toFilePath()).readAsBytesSync());
          return true;
        case 'progress':
          return {'done': 0, 'total': 0};
      }
      return null;
    });
    await t.pumpWidget(app(b, u, const MoveInScreen()));
    await t.pump();
    await t.tap(find.byKey(const Key('move-in-pick')));
    await settle(t);
    await t.enterText(find.byKey(const Key('move-in-code')), VaultMover.formatCode(code));
    await t.tap(find.byKey(const Key('move-in-code-ok')));
    await settle(t);
    expect(find.text('This needs $needed storage pieces on this phone, and 1 are there. Add the other ${needed - 1} '
        '(one tap each), then continue.'), findsOneWidget);
    expect(find.byKey(const Key('move-in-add-pieces')), findsOneWidget);
    expect(find.byKey(const Key('move-in-pin-0')), findsNothing, reason: 'no further: no PINs asked for');
    expect(hostB.file(0).existsSync(), isFalse, reason: 'no storage piece written');
    expect(File('${tmp.path}/b/thumbnails.cache').existsSync(), isFalse, reason: 'no vault made');
    expect([for (final c in calls) c.method].where((m) => m != 'progress'), ['open', 'copyIn'],
        reason: 'only the first part copied in');
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(minutes: 1));
    u.dispose();
  });
}
