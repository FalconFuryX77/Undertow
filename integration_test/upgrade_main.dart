// For tool/upgrade_names_test.sh: built into the app from before the
// renames and into the app after them. Without a vault it makes one with
// a known PIN and writes a mark into it; with one it opens it with that
// PIN and reads the mark back. The result goes to a file the script reads
// with run-as. Uses only VaultService calls both versions have.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:path_provider/path_provider.dart';

const pin = 'Upgr-2026x'; // 8 to 10 characters

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MaterialApp(home: Scaffold(body: Center(child: Text('upgrade check')))));
  final out = File('${(await getApplicationSupportDirectory()).path}/upgrade_result.txt');
  String result;
  try {
    final svc = VaultService();
    final pinBytes = utf8.encode(pin);
    if (!await (await svc.containerFile()).exists()) {
      final s = await svc.create(pin: pinBytes, initialChunks: 64);
      await s.putExtra('upgrade.mark', 'made before the update');
      await svc.lock();
      result = 'created';
    } else {
      final s = await svc.unlockWithPin(pinBytes);
      result = s == null ? 'not opened' : 'opened: ${s.extras['upgrade.mark']}';
      await svc.lock();
    }
  } catch (e) {
    result = 'error: $e';
  }
  await out.writeAsString(result, flush: true);
}
