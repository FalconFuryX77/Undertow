import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/vault/eraser.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/shells/android_shells.dart';
import 'package:gesture_unlock/vault/shells/piece_sizes.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:gesture_unlock/screens/storage_screen.dart';
import 'package:gesture_unlock/services/vault_mover.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';

import 'support/pins.dart';

/// Stage 4e device check, driven by tool/shells_test.sh (not `flutter
/// test`: that uninstalls the app between runs, and these phases need the
/// vault to outlive the app's process). Built as the app's entry point:
///   flutter build apk --debug -t integration_test/shells_device_main.dart
/// The script starts the app with `--es shellsTest <phase>`; the phase
/// writes `OK …` or `FAIL …` to files/shells_result.txt.
///
/// Small pieces (cap 8 MiB, fill 6 MiB, growth 1 MiB) so a few tens of MB
/// span many shells on the 12 GB emulator.
const pin = '48291377';
const duressPin = '99887766';
const mb = 1024 * 1024;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home: Scaffold(body: Center(child: Text('shells test')))));
  final dir = await getApplicationSupportDirectory();
  final result = File('${dir.path}/shells_result.txt');
  final phase = await AndroidShellHost.testPhase();
  String out;
  try {
    out = 'OK ${await run(phase ?? '', File('${dir.path}/thumbnails.cache'), dir)}';
  } catch (e, st) {
    out = 'FAIL $e\n$st';
  }
  await result.writeAsString(out, flush: true);
  // ignore: avoid_print
  print('SHELLS_TEST $phase: $out');
}

final crypto = VaultCrypto(
  binding: AndroidDeviceBinding(),
  growChunks: 16,
  shells: const AndroidShellHost(),
  pieceSizes: PieceSizes(capBytes: 8 * mb),
);

Uint8List bytesFor(int seed, int n) {
  final r = Random(seed);
  final out = Uint8List(n);
  for (var i = 0; i < n; i++) {
    out[i] = r.nextInt(256);
  }
  return out;
}

VaultItem meta(String id, int seed, int n) => VaultItem(
      id: id,
      title: '$seed:$n',
      category: ItemKind.document,
      mimeType: 'application/octet-stream',
      fileSizeBytes: n,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );

Future<VaultSession> open(File c) async => (await VaultContainer(c, crypto).unlockWithPin(Uint8List.fromList(pin.codeUnits)))!;

/// Imports, taking in free installed shells when the vault asks.
Future<void> add(VaultSession s, String id, int seed, int n) async {
  while (true) {
    try {
      await s.importBytes(bytesFor(seed, n), meta(id, seed, n));
      return;
    } on NeedsMoreShellsException catch (e) {
      final free = await s.freeShells();
      final want = s.hasShells ? e.shells : e.shells + 2;
      if (free.length < want) throw StateError('needs $want more shells, ${free.length} installed');
      await s.attachShells(free.take(want).toList());
    }
  }
}

/// Every item reads back as its title says.
Future<int> verify(VaultSession s) async {
  var n = 0;
  for (final e in s.entries) {
    final [seed, size] = e.item.title.split(':').map(int.parse).toList();
    final got = await s.readAll(e);
    final want = bytesFor(seed, size);
    if (got.length != want.length) throw StateError('${e.item.id}: ${got.length} bytes, not $size');
    for (var i = 0; i < want.length; i++) {
      if (got[i] != want[i]) throw StateError('${e.item.id}: differs at $i');
    }
    n++;
  }
  return n;
}

String describe(VaultSession s) =>
    'pieces=${[for (final p in s.storagePieces) '${p.role}${p.shell >= 0 ? '@${p.shell}' : ''}:${p.bytes}${p.lost ? '(lost)' : ''}'].join(',')} lost=${s.lostShells}';

Future<String> run(String phase, File c, Directory dir) async {
  switch (phase) {
    case 'create':
      if (await c.exists()) await c.delete();
      final s = await VaultContainer.create(c, crypto, pin: Uint8List.fromList(pin.codeUnits), initialChunks: 2);
      for (var i = 0; i < 8; i++) {
        await add(s, 'f$i', i, 4 * mb + 1000 * i);
      }
      final d = describe(s);
      await s.close();
      return 'created ${8} items; $d';
    case 'verify':
      final s = await open(c);
      final n = await verify(s);
      final d = describe(s);
      await s.close();
      return 'verified $n items; $d';
    case 'rebuild':
      final s = await open(c);
      final before = describe(s);
      final still = await s.rebuildShells();
      final n = await verify(s);
      await s.close();
      final again = await open(c);
      final after = describe(again);
      final lost = again.lostShells;
      await again.close();
      if (still.isNotEmpty || lost.isNotEmpty) throw StateError('still lost: $still $lost');
      return 'rebuilt; verified $n items; before $before; after $after';
    case 'write':
      // Writes until the script kills the process.
      final s = await open(c);
      await File('${dir.path}/shells_writing').writeAsString('1', flush: true);
      for (var k = 0;; k++) {
        await add(s, 'w$k', 1000 + k, 2 * mb + k);
        await s.delete('w$k'); // shreds inside the shells too
      }
    case 'install9':
      // Android shows its own confirmation; the script taps Install.
      final r = await AndroidShellHost.install(9);
      if (r != 'installed') throw StateError(r);
      return 'installed shell 9 through Android';
    case 'erase':
      await PhoneEraser.erase();
      for (var i = 0; i < 600 && await PhoneEraser.pending(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      if (await PhoneEraser.pending()) throw StateError('erase still pending');
      return 'erased';
    case 'setDuress':
      final s = await open(c);
      await s.setDuressPin(Uint8List.fromList(duressPin.codeUnits));
      await s.close();
      return 'duress PIN set';
    case 'duress':
      // What the lock screen does with a PIN (UnlockProvider.verifyPin):
      // VaultService.unlockWithPin, which erases on the duress PIN.
      final v = VaultService(crypto: crypto, storageDir: () async => dir);
      try {
        await v.unlockWithPin(Uint8List.fromList(duressPin.codeUnits));
        throw StateError('the duress PIN opened something');
      } on PhoneErasedException {
        // expected
      }
      for (var i = 0; i < 600 && await PhoneEraser.pending(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      if (await PhoneEraser.pending()) throw StateError('erase still pending');
      return 'duress PIN erased';
    case 'move':
      // Stage 4e: a vault spread over the shells moved out in parts through
      // the native writer (file:// stands in for the picked places), then
      // in again as another install would: its container gone, the same
      // shells taken again, the parts copied in through the native copy.
      if (await c.exists()) await c.delete();
      final a = VaultService(crypto: crypto, storageDir: () async => dir);
      final s = await a.create(pin: Uint8List.fromList(pin.codeUnits), initialChunks: 2);
      for (var i = 0; i < 6; i++) {
        await add(s, 'm$i', 300 + i, 4 * mb + 777 * i);
      }
      final before = describe(s);
      final count = s.movePartCount;
      final out = Directory('${(await getTemporaryDirectory()).path}/move_parts')..createSync(recursive: true);
      final uris = [for (var k = 0; k < count; k++) Uri.file('${out.path}/part${k + 1}.bak').toString()];
      final code = await VaultMover.moveOutParts(a, uris);
      final sizes = [for (var k = 0; k < count; k++) File('${out.path}/part${k + 1}.bak').lengthSync()];
      if (sizes.any((n) => n > crypto.pieceSizes.cap)) throw StateError('a part over the cap: $sizes');
      await a.lock();
      await c.delete();
      final dirB = Directory('${dir.path}/moved_in')..createSync(recursive: true);
      final b = VaultService(crypto: crypto, storageDir: () async => dirB);
      final copy = await VaultMover.copyIn(b, uris[0]);
      final info = await VaultContainer.transferInfo(copy, code);
      final needed = VaultContainer.shellsNeededFor(info.parts!, crypto);
      await VaultContainer.completePartsTransfer(copy, await b.containerFile(), crypto, code, [Uint8List.fromList('moved-in-55'.codeUnits)],
          (k, n) => VaultMover.copyPartIn(b, uris[k]));
      final moved = (await b.unlockWithPin(Uint8List.fromList('moved-in-55'.codeUnits)))!;
      final n = await verify(moved);
      final after = describe(moved);
      await b.lock();
      final left = [...out.listSync(), ...dirB.listSync()].map((e) => e.path.split('/').last).toList();
      out.deleteSync(recursive: true);
      dirB.deleteSync(recursive: true);
      if (n != 6) throw StateError('$n items after the move');
      return 'moved in $count parts $sizes (needed $needed pieces); verified $n items; before $before; after $after; left $left';
    case 'screen':
      // Settings > Storage pieces on screen; the script taps "Add storage
      // pieces" and Android's Install three times. In between the app asks
      // for the PIN, typed from here: nothing outside sees the keypad's keys.
      if (await c.exists()) await c.delete();
      final v = VaultService(crypto: crypto, storageDir: () async => dir);
      await v.create(pin: Uint8List.fromList(pin.codeUnits), initialChunks: 2);
      runApp(MultiProvider(
        providers: [
          Provider<VaultService>.value(value: v),
          ChangeNotifierProvider(create: (_) => UnlockProvider(vaultService: v)), // hears of a refused PIN
        ],
        child: const MaterialApp(home: StorageScreen()),
      ));
      final screen = LiveWidgetController(WidgetsBinding.instance);
      var asked = false;
      for (var i = 0; i < 360 && !(v.session?.hasShells ?? false); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (asked || find.byKey(const Key('confirm-pin')).evaluate().isEmpty) continue;
        asked = true; // typed once: a refused one is a failure
        await screen.pump(const Duration(milliseconds: 500)); // the question has stopped moving
        await typePin(screen, pin);
        await screen.tap(find.byKey(const Key('confirm-pin-ok')));
      }
      final s = v.session!;
      if (!s.hasShells) throw StateError('no shells taken in from the screen; the PIN ${asked ? 'asked for and typed' : 'never asked for'}');
      if (!asked) throw StateError('shells taken in from the screen without asking for the PIN');
      await add(s, 'g0', 500, 3 * mb);
      final d = describe(s);
      await v.lock();
      return 'the PIN asked for and typed; the screen added storage; $d';
    case 'opensNothing':
      try {
        final s = await VaultContainer(c, crypto).unlockWithPin(Uint8List.fromList(pin.codeUnits));
        if (s != null) {
          await s.close();
          throw StateError('the PIN still opens the vault');
        }
      } on ShellsMissingException {
        // Fine too: nothing can be read.
      }
      return 'no PIN opens it';
    default:
      return 'no phase';
  }
}
