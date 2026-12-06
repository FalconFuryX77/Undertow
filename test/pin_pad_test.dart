// The app's own PIN keypad (P9): no system keyboard on the PIN screens, the
// PIN only ever as bytes that are wiped, nothing about the digits given to
// accessibility services, no per-key visual feedback.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/screens/lock_screen.dart';
import 'package:gesture_unlock/screens/pin_dialogs.dart';
import 'package:gesture_unlock/screens/setup_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/shake_detector.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/theme/pin_pad.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:provider/provider.dart';

import 'support/pins.dart';

/// Records what the screens hand over, instead of touching a container.
class _Capturing extends VaultService {
  _Capturing(Directory dir)
      : super(
          crypto: VaultCrypto(binding: FixedDeviceBinding(), pinParams: KdfParams.testing),
          storageDir: () async => dir,
        );

  Uint8List? given;
  Uint8List? copy;

  @override
  Future<bool> isSetUp() async => true;

  @override
  Future<VaultSession?> unlockWithPin(Uint8List pin) async {
    given = pin;
    copy = Uint8List.fromList(pin);
    return null;
  }

  @override
  Future<VaultSession> create({required Uint8List pin, int initialChunks = 0, void Function(double)? onProgress}) async {
    given = pin;
    copy = Uint8List.fromList(pin);
    throw StateError('not in this test');
  }
}

List<String> spoken(WidgetTester t) {
  final out = <String>[];
  void walk(SemanticsNode n) {
    final d = n.getSemanticsData();
    for (final s in [d.label, d.value, d.hint, d.tooltip]) {
      if (s.isNotEmpty) out.add(s);
    }
    n.visitChildren((c) {
      walk(c);
      return true;
    });
  }

  walk(t.binding.renderViews.first.owner!.semanticsOwner!.rootSemanticsNode!);
  return out;
}

void main() {
  late Directory tmp;
  late _Capturing vault;
  late UnlockProvider unlock;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    tmp = await Directory.systemTemp.createTemp('pin_pad');
    vault = _Capturing(tmp);
    unlock = UnlockProvider(
      vaultService: vault,
      authService: AuthService(),
      shakeDetector: ShakeDetector(accelStream: const Stream.empty()),
      afterLock: () async {},
    );
  });

  tearDown(() async {
    unlock.dispose();
    await tmp.delete(recursive: true);
  });

  /// A phone-sized screen (the default test surface is 800 x 600).
  void phone(WidgetTester t) {
    t.view.physicalSize = const Size(1080, 2340);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
  }

  Future<void> press(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pump();
    await t.tap(f);
  }

  Widget app(Widget home) => MultiProvider(
        providers: [
          Provider<VaultService>.value(value: vault),
          ChangeNotifierProvider<UnlockProvider>.value(value: unlock),
        ],
        child: MaterialApp(home: home),
      );

  group('PinBuffer', () {
    test('keeps bytes, hands over an exact copy, and zeroes everything it held', () {
      final b = PinBuffer();
      for (final c in '1234'.codeUnits) {
        b.add(c);
      }
      b.backspace();
      expect(b.debugStorage.sublist(0, 4), [0x31, 0x32, 0x33, 0], reason: 'a deleted digit is zeroed at once');
      final out = b.take();
      expect(out, [0x31, 0x32, 0x33]);
      expect(b.length, 0);
      expect(b.debugStorage.every((x) => x == 0), isTrue, reason: 'nothing left after handing it over');
      for (final c in '98'.codeUnits) {
        b.add(c);
      }
      final storage = b.debugStorage;
      b.dispose();
      expect(storage.every((x) => x == 0), isTrue, reason: 'disposing wipes it');
    });

    test('compares without copying, and stops at the maximum length', () {
      final a = PinBuffer(), b = PinBuffer();
      for (final c in '5555'.codeUnits) {
        a.add(c);
        b.add(c);
      }
      expect(a.sameAs(b), isTrue);
      b.add(0x35);
      expect(a.sameAs(b), isFalse);
      for (var i = 0; i < 100; i++) {
        a.add(0x31);
      }
      expect(a.length, 64);
    });
  });

  testWidgets('the lock screen: no system keyboard, digits typed as bytes, wiped after the check', (t) async {
    phone(t);
    final handle = t.ensureSemantics();
    await t.pumpWidget(app(const LockScreen()));
    await t.pump();
    expect(find.byType(EditableText), findsNothing, reason: 'nothing on this screen can bring up the keyboard');

    await typePin(t, '73915');
    await typePin(t, 'aZ ~');
    // Only dots: five digits and four characters typed.
    final dots = find.descendant(of: find.byKey(const Key('lock-pin')), matching: find.byType(Container));
    expect(dots, findsNWidgets(9 + 1), reason: 'the field itself and nine dots');
    expect(spoken(t).where((s) => RegExp(r'[0-9~]').hasMatch(s)), isEmpty,
        reason: 'no key and no part of the field is given to accessibility services');
    expect(find.descendant(of: find.byType(PinPad), matching: find.byWidgetPredicate((w) => w is InkResponse)), findsNothing,
        reason: 'no ripple or highlight on a pressed key');

    await press(t, find.text('Unlock'));
    await t.pump(const Duration(milliseconds: 100));
    expect(vault.copy, Uint8List.fromList('73915aZ ~'.codeUnits));
    expect(vault.given!.every((b) => b == 0), isTrue, reason: 'the bytes handed over are wiped once checked');
    await t.pump(const Duration(seconds: 3));
    handle.dispose();
  });

  testWidgets('setup: keypad only, 8 to 10 characters, typed twice; the PIN is wiped after use', (t) async {
    phone(t);
    await t.pumpWidget(app(const SetupScreen()));
    await t.pump();
    expect(find.byType(EditableText), findsNothing);

    await typePin(t, '1234567');
    await press(t, find.byKey(const Key('setup-submit')));
    await t.pump();
    expect(find.text('Use 8 to 10 characters. Letters and symbols make it much stronger.'), findsOneWidget);

    await typePin(t, '8');
    await press(t, find.byKey(const Key('setup-submit'))); // Next
    await t.pump();
    await typePin(t, '12345670');
    await press(t, find.byKey(const Key('setup-submit')));
    await t.pump();
    expect(find.text('The two entries do not match.'), findsOneWidget);
    expect(vault.given, isNull);

    await typePin(t, '12345678');
    await press(t, find.byKey(const Key('setup-submit')));
    await t.pump(const Duration(milliseconds: 100));
    expect(vault.copy, Uint8List.fromList('12345678'.codeUnits));
    expect(vault.given!.every((b) => b == 0), isTrue);
    await t.pump(const Duration(seconds: 1));
  });

  testWidgets('the new-PIN dialog: keypad, minimum, confirmation, bytes out', (t) async {
    phone(t);
    Uint8List? got;
    await t.pumpWidget(app(Builder(
      builder: (ctx) => TextButton(
        onPressed: () async => got = await askNewPin(ctx, title: 'Change PIN', hint: 'hint'),
        child: const Text('go'),
      ),
    )));
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    expect(find.byType(EditableText), findsNothing);
    await typePin(t, '123');
    await t.tap(find.byKey(const Key('new-pin-ok')));
    await t.pump();
    expect(find.text('Use 8 to 10 characters.'), findsOneWidget);
    await typePin(t, '45678');
    await t.tap(find.byKey(const Key('new-pin-ok')));
    await t.pump();
    await typePin(t, '12345678');
    await t.tap(find.byKey(const Key('new-pin-ok')));
    await t.pumpAndSettle();
    expect(got, Uint8List.fromList('12345678'.codeUnits));
    CryptoPrimitives.wipe(got);
  });

  testWidgets('a new PIN stops at 10 characters (Stage 4d); the lock screen takes the longer ones set earlier', (t) async {
    phone(t);
    Uint8List? got;
    await t.pumpWidget(app(Builder(
      builder: (ctx) => TextButton(
        onPressed: () async => got = await askNewPin(ctx, title: 'Change PIN', hint: 'hint'),
        child: const Text('go'),
      ),
    )));
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    await typePin(t, '123456789012345');
    await t.tap(find.byKey(const Key('new-pin-ok')));
    await t.pump();
    await typePin(t, '123456789012345');
    await t.tap(find.byKey(const Key('new-pin-ok')));
    await t.pumpAndSettle();
    expect(got, Uint8List.fromList('1234567890'.codeUnits), reason: 'the keypad took ten, no more');
    CryptoPrimitives.wipe(got);
    final lock = PinBuffer();
    for (final c in 'a long passphrase set earlier'.codeUnits) {
      lock.add(c);
    }
    expect(lock.length, 29);
    lock.dispose();
  });
}
