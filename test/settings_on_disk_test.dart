// A wrong PIN counts, and a lockout runs, once that is on the phone's disk
// (SecurityChannelService.settingsOnDisk): whoever tries PINs could otherwise
// have the process end before it is. And where the phone does not say so,
// they count as well, a little later. The test is Android here. What a check
// that is cut short makes of it: left_and_asleep, cover_over_restore and
// unlock_flow, with the same disk.
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/security_channel_service.dart';

import 'support/late_disk.dart';

void main() {
  late LateDisk disk;
  setUp(() => disk = LateDisk());

  /// Android answers "settingsOnDisk" with this.
  void android(WidgetTester t, Future<Object?>? Function(MethodCall call) answer) =>
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(windowChannel, answer);

  for (final (what, write, key) in <(String, Future<void> Function(AuthService), String)>[
    ('a wrong PIN is counted', (auth) => auth.recordFailure(), 'failed_attempts'),
    ('a lockout begins', (auth) => auth.beginLockout(), 'lockout_end_time'),
  ]) {
    testWidgets('$what: not before it is on disk', (t) async {
      final written = Completer<void>();
      final asked = <String>[];
      android(t, (call) {
        asked.add(call.method);
        return written.future;
      });
      var done = false;
      unawaited(write(AuthService()).then((_) => done = true));
      await t.pump();
      expect(asked, ['settingsOnDisk']);
      expect(disk, contains(key), reason: 'asked only after it was written');
      expect(done, isFalse);
      written.complete();
      await t.pump();
      expect(done, isTrue);
    });

    for (final (how, answer) in <(String, Future<Object?> Function(MethodCall))>[
      ('nobody there to ask', (_) async => throw MissingPluginException()),
      ('an error', (_) async => throw PlatformException(code: 'disk')),
      ('it did not work', (_) async => false),
    ]) {
      testWidgets('$what, and $how: as ever', (t) async {
        android(t, answer);
        var done = false;
        unawaited(write(AuthService()).then((_) => done = true));
        await t.pump();
        expect(done, isTrue);
        expect(disk, contains(key));
      });
    }

    testWidgets('$what, and no answer: as ever, two seconds later', (t) async {
      android(t, (_) => Completer<void>().future);
      var done = false;
      unawaited(write(AuthService()).then((_) => done = true));
      await t.pump(const Duration(milliseconds: 1999));
      expect(done, isFalse);
      await t.pump(const Duration(milliseconds: 1));
      expect(done, isTrue);
      expect(disk, contains(key));
    });
  }

  testWidgets('not on Android: nothing is asked', (t) async {
    SecurityChannelService.debugAndroid = null;
    final asked = <String>[];
    android(t, (call) async => asked.add(call.method));
    await AuthService().recordFailure();
    await AuthService().beginLockout();
    expect(asked, isEmpty);
    expect(disk, contains('lockout_end_time'));
  });

  test('MainActivity: a commit of the file the plugin writes, on a thread of its own', () {
    final code = File('android/app/src/main/kotlin/com/videotrimmer/local/MainActivity.kt')
        .readAsStringSync()
        .replaceAll('\r\n', '\n');
    final body = RegExp(r'"settingsOnDisk" -> Thread \{\n([\s\S]*?)\n {16}\}\.start\(\)\n').firstMatch(code)?[1];
    expect(body, contains('getSharedPreferences("FlutterSecureStorage", MODE_PRIVATE).edit().commit()'));
    expect(body, contains('mainHandler.post { result.success(done) }'));
  });
}
