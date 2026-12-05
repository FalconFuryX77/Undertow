import 'dart:io';

import 'package:file_picker/file_picker.dart';

/// The system file picker hands the app a readable *copy* of the chosen
/// file, under its real name, in the app's cache. It must not outlive the
/// import.

/// Removes one picked copy, and whatever else the picker left behind.
Future<void> dropPickedCopy(File copy) async {
  try {
    await copy.delete();
  } catch (_) {}
  await sweepPickedCopies();
}

/// Removes every copy the picker has left in the cache. Run at start-up
/// too: an app that was killed in the middle of an import never reached its
/// own clean-up.
Future<void> sweepPickedCopies() async {
  try {
    await FilePicker.platform.clearTemporaryFiles();
  } catch (_) {
    // No picker on this platform, or nothing to clear.
  }
}
