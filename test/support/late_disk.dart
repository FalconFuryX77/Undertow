// The app's sealed settings as Android keeps them. flutter_secure_storage
// writes with apply(): the app reads what it wrote at once, but Android puts
// it on disk only up to 100 ms later, or when it is asked to
// (SecurityChannelService.settingsOnDisk). A process that ends before that
// takes it along.
import 'dart:collection';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/services/security_channel_service.dart';

const windowChannel = MethodChannel('app.media/window');

class LateDisk extends MapBase<String, String> {
  var _memory = <String, String>{}, _disk = <String, String>{};

  /// Since the first write that is not on disk yet.
  Stopwatch? _waiting;

  /// Empty, and in use from now on, until the test is over.
  LateDisk() {
    FlutterSecureStorage.setMockInitialValues(this);
    SecurityChannelService.debugAndroid = true;
    final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(windowChannel, (call) async {
      if (call.method != 'settingsOnDisk') throw MissingPluginException();
      _write();
      return true;
    });
    addTearDown(() {
      SecurityChannelService.debugAndroid = null;
      messenger.setMockMethodCallHandler(windowChannel, null);
    });
  }

  void _write() {
    _disk = {..._memory};
    _waiting = null;
  }

  void _writeIfDue() {
    if ((_waiting?.elapsedMilliseconds ?? 0) >= 100) _write();
  }

  /// The process ends: from here on there is only what is on disk now.
  void processEnds() {
    _writeIfDue();
    _memory = {..._disk};
    _waiting = null;
  }

  void _changed() {
    _writeIfDue();
    _waiting ??= Stopwatch()..start();
  }

  @override
  Iterable<String> get keys => _memory.keys;
  @override
  String? operator [](Object? key) => _memory[key];
  @override
  void operator []=(String key, String value) {
    _changed();
    _memory[key] = value;
  }

  @override
  String? remove(Object? key) {
    _changed();
    return _memory.remove(key);
  }

  @override
  void clear() {
    _changed();
    _memory.clear();
  }
}
