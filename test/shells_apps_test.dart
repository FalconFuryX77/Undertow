import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/vault/shells/shell_apps.dart';

/// Stage 4e: the shell list is written in four places (the Gradle build,
/// Shells.kt, the manifest's queries and Dart); they must agree, or a shell
/// is built that the app can't see or open.
void main() {
  test('the shell lists in Gradle, Kotlin, the manifest and Dart agree', () {
    final gradle = File('android/shell/build.gradle.kts').readAsStringSync();
    final pairs = RegExp(r'"(\w+)" to "([^"]+)"').allMatches(gradle).map((m) => (m[1]!, m[2]!)).toList();
    expect([for (final (s, _) in pairs) s], ShellApps.suffixes);
    expect([for (final (_, l) in pairs) l], ShellApps.labels);

    final kt = File('android/app/src/main/kotlin/com/example/gesture_unlock/Shells.kt').readAsStringSync();
    final ktList = RegExp(r'SUFFIXES = listOf\(([^)]*)\)').firstMatch(kt)![1]!;
    expect(RegExp(r'"(\w+)"').allMatches(ktList).map((m) => m[1]).toList(), ShellApps.suffixes);

    final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    final queried = RegExp(r'<package android:name="\$\{applicationId\}\.(\w+)"/>').allMatches(manifest).map((m) => m[1]).toList();
    expect(queried, ShellApps.suffixes);

    final app = File('android/app/build.gradle.kts').readAsStringSync();
    expect(app, contains('val shellCount = ${ShellApps.suffixes.length}'));
  });

  test('a shell asks for no permission and has no activity (so no launcher icon)', () {
    final m = File('android/shell/src/main/AndroidManifest.xml').readAsStringSync();
    expect(m, isNot(contains('<uses-permission')));
    expect(m, isNot(contains('<activity')));
    expect(m, contains('android:allowBackup="false"'));
    expect(m, contains('android:protectionLevel="signature"'));
    expect(RegExp(r'<provider[^>]*android:permission=').hasMatch(m), isTrue, reason: 'the provider is guarded');
  });
}
