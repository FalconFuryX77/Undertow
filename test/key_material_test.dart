import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';

/// Key material held as bytes is overwritten once used (P1). Text (a PIN
/// typed into a field) can't be, in Dart; see docs/THREAT_MODEL.md.
void main() {
  test('the PIN bytes given to Argon2id are overwritten once the key is derived', () async {
    final salt = Uint8List(16);
    final pinBytes = Uint8List.fromList(utf8.encode('p:482913'));
    final key = await CryptoPrimitives.argon2id(pinBytes, salt, KdfParams.testing);
    expect(pinBytes, everyElement(0), reason: 'the PIN, as bytes, must not outlive the derivation');

    // Same key as before the change: wiping happens only after use.
    final again = await CryptoPrimitives.argon2id(utf8.encode('p:482913'), salt, KdfParams.testing);
    expect(again, key);
    expect(key, isNot(everyElement(0)));
  });

  test('a read-only buffer is left alone rather than failing', () async {
    final ro = Uint8List.fromList(utf8.encode('p:1')).asUnmodifiableView();
    final key = await CryptoPrimitives.argon2id(ro, Uint8List(16), KdfParams.testing);
    expect(key, hasLength(CryptoPrimitives.keyLen));
  });
}
