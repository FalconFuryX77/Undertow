// Stage 4e: Settings > Storage pieces. Adding pieces (three the first
// time, each through the installer), refused and cancelled installs,
// repairing missing pieces, the piece size.
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/vault_provider.dart';
import 'package:gesture_unlock/screens/storage_screen.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/shells/android_shells.dart';
import 'package:gesture_unlock/vault/shells/piece_io.dart';
import 'package:gesture_unlock/vault/shells/piece_sizes.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';

import 'support/pins.dart';

/// Android's installer, as the screen sees it: installs into the folder
/// host, or says what it is told to.
class _Installer implements ShellInstaller {
  final FolderShellHost host;
  bool allowed = true;
  int allowAsked = 0;
  final List<int> asked = [];

  /// Answers by call (default "installed").
  final Map<int, String> answers = {};
  _Installer(this.host);

  @override
  Future<bool> canInstall() async => allowed;
  @override
  Future<void> allowInstalls() async => allowAsked++;
  @override
  Future<String> install(int shell) async {
    final a = answers[asked.length] ?? 'installed';
    asked.add(shell);
    if (a == 'installed') host.install(shell);
    return a;
  }
}

class _Waiting extends VaultProvider {
  int told = 0;
  _Waiting(VaultService vault) : super(vaultService: vault);
  @override
  void roomMade() => told++;
}

void main() {
  late Directory tmp;
  late FolderShellHost host;
  late VaultService vault;
  late _Installer installer;
  const mb = 1024 * 1024;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('storage_screen');
    host = FolderShellHost(Directory('${tmp.path}/shells'));
    vault = VaultService(
      crypto: VaultCrypto(
        binding: FixedDeviceBinding(),
        pinParams: KdfParams.testing,
        growChunks: 4,
        shells: host,
        pieceSizes: PieceSizes(capBytes: 2 * mb),
      ),
      storageDir: () async => tmp,
    );
    installer = _Installer(host);
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  void phone(WidgetTester t) {
    t.view.physicalSize = const Size(1080, 4000);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
  }

  Widget app() => Provider<VaultService>.value(
        value: vault,
        child: MaterialApp(home: StorageScreen(installer: installer)),
      );

  /// Lets the screen's real file work run, then redraws.
  Future<void> settle(WidgetTester t, [int rounds = 20]) async {
    for (var i = 0; i < rounds; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await t.pump(const Duration(milliseconds: 30));
    }
  }

  Uint8List data(int seed, int n) {
    final r = Random(seed);
    return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
  }

  VaultItem meta(String id) => VaultItem(
        id: id,
        title: id,
        category: ItemKind.document,
        mimeType: 'application/octet-stream',
        fileSizeBytes: 0,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      );

  /// Settles until [cond] holds (real file work runs between frames).
  Future<void> until(WidgetTester t, bool Function() cond, [int rounds = 300]) async {
    for (var i = 0; i < rounds && !cond(); i++) {
      await settle(t, 1);
    }
  }

  /// Locks the vault, then lets the messages' timers run out.
  Future<void> done(WidgetTester t) async {
    await t.pump(const Duration(seconds: 10));
    await t.pumpWidget(const SizedBox());
    // Started in the test's zone and driven both ways: what it waits for
    // may have begun in either zone.
    var locked = false;
    vault.lock().whenComplete(() => locked = true).ignore();
    await until(t, () => locked);
    expect(locked, isTrue, reason: 'locked');
    await t.pump(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 10)); // the messages' timers
  }

  /// Taps in the real zone, so the work the tap starts (real files) runs
  /// on its own, not only as frames are pumped.
  Future<void> tapRow(WidgetTester t, String key) async {
    await t.runAsync(() => t.tap(find.byKey(Key(key))));
    await settle(t);
  }

  /// The PIN is asked for each time: Settings, which would remember it, is
  /// not under this screen here.
  Future<void> addPieces(WidgetTester t) async {
    await t.runAsync(() => t.tap(find.byKey(const Key('storage-add'))));
    await settle(t);
    await typePin(t, '48291377');
    await t.runAsync(() => t.tap(find.byKey(const Key('confirm-pin-ok'))));
    await settle(t);
  }

  testWidgets('storage added: what waits for room is told', (t) async {
    phone(t);
    await t.runAsync(() => vault.create(pin: pb('48291377'), initialChunks: 8));
    final provider = _Waiting(vault);
    addTearDown(provider.dispose);
    await t.pumpWidget(ChangeNotifierProvider<VaultProvider>.value(value: provider, child: app()));
    await settle(t);
    expect(provider.told, 0);
    await addPieces(t);
    await until(t, () => vault.session!.hasShells);
    await settle(t);
    expect(provider.told, 1);
    await done(t);
  });

  testWidgets('a vault without pieces: the first tap asks for Android\'s permission, the next installs three and takes them in', (t) async {
    phone(t);
    await t.runAsync(() => vault.create(pin: pb('48291377'), initialChunks: 2));
    await t.pumpWidget(app());
    await settle(t, 5);
    expect(find.text('Three pieces: one for data, two for repairs'), findsOneWidget);
    expect(find.byKey(const Key('piece-main--1')), findsNothing, reason: 'no pieces yet');

    installer.allowed = false;
    await t.tap(find.byKey(const Key('storage-add')));
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(TextButton, 'Cancel'));
    await settle(t);
    expect(installer.allowAsked, 0, reason: 'without the PIN nothing is done');

    await addPieces(t);
    expect(installer.allowAsked, 1, reason: "Android's switch is opened");
    expect(installer.asked, isEmpty, reason: 'nothing installed without it');
    expect(find.textContaining('Allow this app to install apps'), findsOneWidget);
    expect(vault.session!.hasShells, isFalse);

    installer.allowed = true;
    await addPieces(t);
    await until(t, () => find.text('Storage added.').evaluate().isNotEmpty);
    expect(installer.asked, [0, 1, 2], reason: 'three, one install each');
    expect(vault.session!.hasShells, isTrue);
    expect(find.byKey(const Key('piece-main--1')), findsOneWidget);
    expect(find.byKey(const Key('piece-P-0')), findsOneWidget);
    expect(find.byKey(const Key('piece-Q-1')), findsOneWidget);
    expect(find.byKey(const Key('piece-data-2')), findsOneWidget);
    expect(find.text('Storage added.'), findsOneWidget);
    await done(t);
  });

  testWidgets('an install cancelled half-way takes nothing in; what was installed is used next time', (t) async {
    phone(t);
    await t.runAsync(() => vault.create(pin: pb('48291377'), initialChunks: 2));
    await t.pumpWidget(app());
    await settle(t, 5);
    installer.answers[1] = 'cancelled';
    await addPieces(t);
    expect(installer.asked, [0, 1], reason: 'stops at the cancelled one');
    expect(find.text('Not installed.'), findsOneWidget);
    expect(vault.session!.hasShells, isFalse, reason: 'not two for parity yet: nothing taken in');
    await addPieces(t);
    await until(t, () => vault.session!.hasShells);
    expect(installer.asked, [0, 1, 1, 2], reason: 'shell 0, already installed, is not asked for again');
    expect(vault.session!.hasShells, isTrue);
    await done(t);
  });

  testWidgets('two pieces missing: the screen says so; repair installs them again and rebuilds them', (t) async {
    phone(t);
    final items = {for (var i = 0; i < 4; i++) 'f$i': data(i, 700 * 1000)};
    late List<int> used;
    await t.runAsync(() async {
      final s = await vault.create(pin: pb('48291377'), initialChunks: 2);
      for (final i in [0, 1, 2, 3, 4]) {
        host.install(i);
      }
      await s.attachShells([0, 1, 2, 3, 4]);
      for (final e in items.entries) {
        await s.importBytes(e.value, meta(e.key));
      }
      used = [for (final p in s.storagePieces) if (p.shell >= 0 && p.bytes > 0) p.shell];
      await vault.lock();
      host.uninstall(used[0]);
      host.uninstall(used[1]);
      await vault.unlockWithPin(pb('48291377'));
    });
    expect(vault.session!.lostShells.length, 2);
    await t.pumpWidget(app());
    await settle(t, 5);
    expect(find.text('2 missing. Installs them again (one tap each) and rebuilds them.'), findsOneWidget);
    expect(find.text('Missing'), findsNWidgets(2));
    await tapRow(t, 'storage-repair');
    await until(t, () => find.text('Everything is whole again.').evaluate().isNotEmpty);
    expect(installer.asked.toSet(), {used[0], used[1]});
    expect(find.text('Everything is whole again.'), findsOneWidget);
    expect(find.byKey(const Key('storage-repair')), findsNothing);
    final s = vault.session!;
    expect(s.lostShells, isEmpty);
    await t.runAsync(() async {
      for (final e in s.entries) {
        expect(await s.readAll(e), items[e.item.id]);
      }
    });
    await done(t);
  });

  testWidgets('the piece size: automatic until chosen, then kept in the vault; only sizes under the cap', (t) async {
    phone(t);
    // A cap of 8 MiB: the debug builds' 6 MiB choice fits. Made in the
    // real zone, as setUp makes the others (it holds futures it awaits).
    await t.runAsync(() async => vault = VaultService(
      crypto: VaultCrypto(
        binding: FixedDeviceBinding(),
        pinParams: KdfParams.testing,
        growChunks: 4,
        shells: host,
        pieceSizes: PieceSizes(capBytes: 8 * mb),
      ),
      storageDir: () async => tmp,
    ));
    await t.runAsync(() => vault.create(pin: pb('48291377'), initialChunks: 2));
    await t.pumpWidget(app());
    await settle(t, 5);
    expect(find.text('Auto'), findsOneWidget);
    await t.tap(find.byKey(const Key('storage-piece-size')));
    await t.pumpAndSettle();
    expect(find.text('1 GB'), findsNothing, reason: 'over this cap');
    await t.tap(find.text('6 MB').hitTestable().last);
    await t.pumpAndSettle(); // the menu closes, then the PIN is asked for
    expect(vault.session!.pieceFillSetting, isNull);
    await answerPin(t, '48291377');
    await t.pumpAndSettle();
    await until(t, () => vault.session!.pieceFillSetting != null);
    expect(vault.session!.pieceFillSetting, 6 * mb);
    await until(t, () => find.text('6 MB').evaluate().isNotEmpty);
    expect(find.text('6 MB'), findsOneWidget);
    await done(t);
  });

  testWidgets('a piece size larger than the cap is not offered', (t) async {
    phone(t);
    await t.runAsync(() => vault.create(pin: pb('48291377'), initialChunks: 2)); // cap 2 MiB
    await t.pumpWidget(app());
    await settle(t, 5);
    await t.tap(find.byKey(const Key('storage-piece-size')));
    await t.pumpAndSettle();
    for (final c in ['2 GB', '1 GB', '500 MB', '8 MB']) {
      expect(find.text(c), findsNothing, reason: c);
    }
    await t.tapAt(const Offset(1, 1)); // closes the menu
    await t.pumpAndSettle();
    await done(t);
  });
}
