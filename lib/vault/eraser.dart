import 'package:gesture_unlock/text/texts.g.dart';
import 'package:flutter/services.dart';

/// Erases everything this app keeps on the phone (Stage 4d): the native
/// eraser (Eraser.kt). The future completes once the hardware keys are gone
/// (after that nothing can be read, on any phone); overwriting the
/// container and the other files goes on behind, and is finished at the
/// next start if the app ends first.
///
/// Replaced in tests (no phone there).
class PhoneEraser {
  PhoneEraser._();

  static const MethodChannel _ch = MethodChannel('app.media/clean');

  static Future<void> Function() erase = () async {
    await _ch.invokeMethod<bool>(Tx.erase2);
  };

  /// Device tests: whether an erase is still unfinished.
  static Future<bool> pending() async => await _ch.invokeMethod<bool>('pending') ?? false;
}
