import 'dart:io';

import 'package:flutter/services.dart';

/// Keeps the app running when it is left while files come back from the
/// backup, with a neutral notification for as long (SyncService.kt).
/// Without it Android takes the network from an app that has been left
/// within seconds, and freezes it after about a minute: with the vault's
/// keys in memory, and deaf to a hard shake.
class KeepRunning {
  static const _channel = MethodChannel('app.media/run');

  /// Which [start] an answer belongs to.
  int _asked = 0;

  /// To be called with the app on screen. False if Android refuses: the app
  /// then stops soon after it is left. [onEnded]: it was kept running and no
  /// longer is (Android's time limit, say). The process ends within three
  /// seconds of that, unless [stop] says that the vault is seen to.
  Future<bool> start(void Function() onEnded) async {
    if (!Platform.isAndroid) return true;
    final mine = ++_asked;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'ended' && mine == _asked) onEnded();
    });
    bool kept;
    try {
      kept = await _channel.invokeMethod<bool>('start') ?? false;
    } catch (_) {
      kept = false;
    }
    // Stopped, or started again, meanwhile: a "no" is no longer news.
    return kept || mine != _asked;
  }

  Future<void> stop() async {
    if (!Platform.isAndroid) return;
    _asked++;
    try {
      await _channel.invokeMethod('stop');
    } catch (_) {}
  }
}
