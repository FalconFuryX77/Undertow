import 'dart:io';

import 'package:flutter/services.dart';

/// The phone has no storage left.
class PhoneFullException implements Exception {
  const PhoneFullException();
}

/// Whether [e] says that the phone's storage is full: found out beforehand,
/// or while writing (Dart's error, or Android's).
bool phoneIsFull(Object e) => switch (e) {
      PhoneFullException() => true,
      FileSystemException(osError: final os) => os?.errorCode == 28 || (Platform.isWindows && os?.errorCode == 112),
      PlatformException(message: final m) => m?.contains('ENOSPC') ?? false,
      _ => false,
    };
