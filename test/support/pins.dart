import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/vault/eraser.dart';
import 'package:gesture_unlock/vault/vault_container.dart';

/// A PIN as the bytes the app's keypad produces (tests only).
Uint8List pb(String pin) => Uint8List.fromList(utf8.encode(pin));

/// Any of these is a wrong PIN for a question inside the open vault. What the
/// last three do, they do only at the lock screen ([giveOtherPins]).
const otherPins = {
  'a wrong PIN': '11112222',
  "a decoy's PIN": '33334444',
  'the duress PIN': '99900011',
  'the stop code': '55566677',
};

Future<void> giveOtherPins(VaultSession s) async {
  await s.createDecoy(pin: pb(otherPins["a decoy's PIN"]!));
  await s.setDuressPin(pb(otherPins['the duress PIN']!));
  await VaultSync(outbox: MemoryOutbox()).setStopCode(s, pb(otherPins['the stop code']!));
}

/// What a PIN can set off at the lock screen, noted from now on: how often
/// everything was erased, and the upload queue asked whether to stop.
class SetOff {
  int erased = 0, queueAsked = 0;

  SetOff(VaultService vault) {
    final erase = PhoneEraser.erase, onWrongPin = vault.onWrongPin;
    PhoneEraser.erase = () async => erased++;
    vault.onWrongPin = (_) async => queueAsked++;
    addTearDown(() {
      PhoneEraser.erase = erase;
      vault.onWrongPin = onWrongPin;
    });
  }
}

/// Every text on the screen.
Set<String> textsOnScreen() => {for (final e in find.byType(RichText).evaluate()) (e.widget as RichText).text.toPlainText()};

/// Types [pin] on the app's keypad (PinPad), switching between its digit,
/// letter and symbol layouts as needed.
Future<void> typePin(WidgetTester t, String pin) async {
  Finder k(String id) => find.byKey(Key(id));
  // On a small screen the keypad may be partly below the fold.
  Future<void> press(Finder f) async {
    await t.ensureVisible(f);
    await t.pump();
    await t.tap(f);
  }
  for (final c in pin.split('')) {
    final upper = c.toUpperCase() == c && c.toLowerCase() != c;
    final digit = RegExp(r'[0-9]').hasMatch(c);
    final letter = RegExp(r'[a-zA-Z ]').hasMatch(c);
    var typed = false;
    for (var i = 0; i < 4 && !typed; i++) {
      final id = c == ' ' ? 'pin-key-space' : 'pin-key-${upper ? c.toLowerCase() : c}';
      if (k(id).evaluate().isNotEmpty) {
        if (upper) {
          await press(k('pin-shift'));
          await t.pump();
          await press(k('pin-key-$c'));
        } else {
          await press(k(id));
        }
        await t.pump();
        typed = true;
        break;
      }
      final String next;
      if (digit) {
        next = k('pin-mode-123').evaluate().isNotEmpty ? 'pin-mode-123' : 'pin-mode-abc';
      } else if (letter) {
        next = 'pin-mode-abc';
      } else {
        next = k('pin-mode-sym').evaluate().isNotEmpty ? 'pin-mode-sym' : 'pin-mode-abc';
      }
      await press(k(next));
      await t.pump();
    }
    if (!typed) throw StateError('no key for "$c" on the keypad');
  }
}

/// Answers the question for the open vault's PIN (askCurrentPin), which must
/// be showing.
Future<void> answerPin(WidgetTester t, String pin) async {
  expect(find.byKey(const Key('confirm-pin')), findsOneWidget, reason: 'it asks for the PIN');
  await typePin(t, pin);
  await t.tap(find.byKey(const Key('confirm-pin-ok')));
}
