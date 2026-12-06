import 'dart:typed_data';

/// Rules for PINs, in one place.
class PinPolicy {
  PinPolicy._();

  /// The shortest new PIN the app accepts: for the vault, its decoy and the
  /// duress PIN alike. PINs set earlier that are shorter keep working; after
  /// such an unlock the vault suggests a longer one.
  ///
  /// This is the one place to change it.
  static const int minLength = 8;

  /// The longest new PIN (Stage 4d): for the vault, its decoy and the
  /// duress PIN alike. PINs and passphrases set earlier that are longer keep
  /// working, are never asked to change, and are kept when a vault moves to
  /// another phone.
  static const int maxNewLength = 10;

  /// The longest PIN or passphrase the keypad takes (at the lock screen, so
  /// that longer ones set earlier still open).
  static const int maxLength = 64;
}

/// A new PIN longer than [PinPolicy.maxNewLength].
class PinTooLongException implements Exception {
  final int maxLength;
  PinTooLongException(this.maxLength);
  @override
  String toString() => 'Use at most $maxLength characters.';
}

/// A new PIN shorter than [PinPolicy.minLength] (or the container's own
/// limit, see `VaultCrypto.minPinLength`).
class PinTooShortException implements Exception {
  final int minLength;
  PinTooShortException(this.minLength);
  @override
  String toString() => 'Use at least $minLength digits.';
}

/// Whether two PINs (as bytes) are the same.
bool samePin(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}
