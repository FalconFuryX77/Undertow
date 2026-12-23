// Stands in for PreviewMaker.kt's "sound": reads the video from the URL it
// is given, as Android does, and hands out [m4a].
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeSound {
  final Uint8List m4a;

  /// Answer `sound` with this error code instead.
  String? fails;
  bool copied = true;

  /// While set, `sound` waits for it once the video was read.
  Completer<void>? holdStaging;

  /// While set, the second `read` waits for it.
  Completer<void>? holdReading;

  /// While set, `close` waits for it: the last thing after the sound is in
  /// the vault.
  Completer<void>? holdClosing;

  /// Reads nothing over the network (widget tests).
  bool offline;

  final calls = <String>[];
  final staged = Completer<void>(), reading = Completer<void>();

  /// What was read from the last URL.
  Uint8List? video;
  bool closed = false;
  String? _tag;
  Completer<void>? _stopped;
  int _at = 0, _reads = 0;

  FakeSound(this.m4a, {this.offline = false}) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('app.media/thumbs'), _handle);
  }

  bool get stopped => _stopped?.isCompleted ?? false;

  Future<Object?> _handle(MethodCall call) async {
    calls.add(call.method);
    final a = (call.arguments as Map).cast<String, Object?>();
    switch (call.method) {
      case 'sound':
        _tag = a['tag'] as String;
        final stop = _stopped = Completer<void>();
        _at = _reads = 0;
        closed = false;
        if (fails != null) throw PlatformException(code: fails!);
        final work = () async {
          if (!offline) video = await _get(Uri.parse(a['url'] as String));
          if (!staged.isCompleted) staged.complete();
          await holdStaging?.future;
        }();
        await Future.any([work, stop.future]);
        if (stop.isCompleted) throw PlatformException(code: 'stopped');
        return {'id': 1, 'length': m4a.length, 'copied': copied};
      case 'stop':
        if (a['tag'] == _tag && !_stopped!.isCompleted) _stopped!.complete();
        return null;
      case 'read':
        if (closed) throw PlatformException(code: 'read');
        if (++_reads == 2 && holdReading != null) {
          if (!reading.isCompleted) reading.complete();
          await Future.any([holdReading!.future, _stopped!.future]);
          if (stopped) throw PlatformException(code: 'read');
        }
        final end = min<int>(m4a.length, _at + min<int>(a['max'] as int, 200000));
        final out = Uint8List.sublistView(m4a, _at, end);
        _at = end;
        return out;
      case 'close':
        closed = true;
        await holdClosing?.future;
        return null;
    }
    return null;
  }

  static Future<Uint8List> _get(Uri url) async {
    final client = HttpClient();
    try {
      final res = await (await client.getUrl(url)).close();
      if (res.statusCode != 200) throw PlatformException(code: 'transcode', message: '${res.statusCode}');
      final out = BytesBuilder(copy: false);
      await res.forEach(out.add);
      return out.takeBytes();
    } on HttpException catch (e) {
      throw PlatformException(code: 'transcode', message: '$e');
    } finally {
      client.close(force: true);
    }
  }
}
