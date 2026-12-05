// Small protections that had no test of their own:
//  - the setup and move-in screens block screenshots while they are open;
//  - recovery words are never offered to the keyboard as words;
//  - the file picker's readable copy of an import is removed.

import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/screens/move_in_screen.dart';
import 'package:gesture_unlock/screens/note_editor_screen.dart';
import 'package:gesture_unlock/screens/setup_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/picked_copies.dart';
import 'package:gesture_unlock/services/security_channel_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';

class _FakePicker extends FilePicker {
  int cleared = 0;
  final Directory cache;
  _FakePicker(this.cache);

  @override
  Future<bool?> clearTemporaryFiles() async {
    cleared++;
    for (final f in cache.listSync()) {
      f.deleteSync(recursive: true);
    }
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late VaultService vault;
  late UnlockProvider unlock;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    await SecurityChannelService.clearAll();
    tmp = await Directory.systemTemp.createTemp('stage1_hardening');
    vault = VaultService(
      crypto: VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 8),
      storageDir: () async => tmp,
    );
    unlock = UnlockProvider(
      vaultService: vault,
      authService: AuthService(),
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
    );
  });

  tearDown(() async {
    unlock.dispose();
    await tmp.delete(recursive: true);
  });

  Widget app(Widget home) => MultiProvider(
        providers: [
          Provider<VaultService>.value(value: vault),
          ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
        ],
        child: MaterialApp(home: home),
      );

  for (final (name, screen) in <(String, Widget)>[
    ('setup', const SetupScreen()),
    ('move-in', const MoveInScreen()),
  ]) {
    testWidgets('the $name screen blocks screenshots while it is open, and only then', (t) async {
      expect(SecurityChannelService.isSecure, isFalse);
      await t.pumpWidget(app(screen));
      await t.pump();
      expect(SecurityChannelService.isSecure, isTrue, reason: 'PINs and codes are typed here');
      await t.pumpWidget(app(const Scaffold(body: Text('cover'))));
      await t.pump();
      expect(SecurityChannelService.isSecure, isFalse, reason: 'the cover must allow screenshots again');
    });
  }

  testWidgets('recovery words get no suggestions, autocorrect or keyboard learning', (t) async {
    await t.pumpWidget(app(const NoteEditorScreen(category: VaultCategory.keySecret)));
    await t.pump();
    final words = t.widgetList<TextField>(find.byType(TextField)).last;
    expect(words.enableSuggestions, isFalse);
    expect(words.autocorrect, isFalse);
    expect(words.enableIMEPersonalizedLearning, isFalse);

    // An ordinary note keeps suggestions (it is prose), but never learning.
    await t.pumpWidget(app(const NoteEditorScreen(key: Key('note'))));
    await t.pump();
    for (final f in t.widgetList<TextField>(find.byType(TextField))) {
      expect(f.enableIMEPersonalizedLearning, isFalse);
    }
    await t.pumpWidget(const SizedBox());
  });

  test('the picker\'s readable copy of an import is removed, with anything else it left', () async {
    final cache = await Directory('${tmp.path}/picker').create();
    final picker = _FakePicker(cache);
    FilePicker.platform = picker;
    final copy = await File('${cache.path}/source-list.pdf').writeAsString('readable');
    final older = await File('${cache.path}/left-by-a-killed-import.jpg').writeAsString('readable');

    await dropPickedCopy(copy);
    expect(copy.existsSync(), isFalse);
    expect(older.existsSync(), isFalse, reason: 'a copy from an import that never finished was left behind');

    // Start-up sweep: nothing to name, everything goes.
    await File('${cache.path}/again.pdf').writeAsString('readable');
    await sweepPickedCopies();
    expect(cache.listSync(), isEmpty);
    expect(picker.cleared, 2);

    // A copy outside the picker's cache (some pickers hand one back) is
    // still deleted by name.
    final elsewhere = await File('${tmp.path}/elsewhere.txt').writeAsString('readable');
    await dropPickedCopy(elsewhere);
    expect(elsewhere.existsSync(), isFalse);
  });
}
