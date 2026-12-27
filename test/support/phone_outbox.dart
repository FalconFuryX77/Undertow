// An upload queue that takes its calls as the phone does (CallOrder in
// Outbox.kt): one after another in the order they are asked for, but a stop
// at once; and the queue is not set up if a stop was over between that being
// asked for and its turn.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:gesture_unlock/sync/outbox.dart';

class PhoneOutbox extends MemoryOutbox {
  /// What a call waits for once it has its turn, and what its answer waits for.
  Future<void>? Function(String call) before = (_) => null, answer = (_) => null;

  /// The calls so far, as they were asked for.
  final List<String> asked = [];

  int _stops = 0;
  Future<void> _turn = Future.value(), _lock = Future.value();

  Future<T> _holdingLock<T>(String call, Future<T> Function() work) {
    final run = _lock.then((_) async {
      await before(call);
      return work();
    });
    _lock = run.then((_) {}, onError: (Object _) {});
    return run;
  }

  Future<T> _inTurn<T>(String call, Future<T> Function() work) async {
    asked.add(call);
    final run = _turn.then((_) => _holdingLock(call, work));
    _turn = run.then((_) {}, onError: (Object _) {});
    final out = await run;
    await answer(call);
    return out;
  }

  @override
  Future<OutboxStatus> status() => _inTurn('status', super.status);

  @override
  Future<void> arm({
    required String server,
    List<String> pins = const [],
    String? torSigner,
    required bool tor,
    required String token,
    required DateTime expires,
    required String armId,
    Uint8List? stopTag,
    Map<String, Object?>? listen,
  }) {
    final stopsBefore = _stops;
    return _inTurn('arm', () {
      if (_stops != stopsBefore) throw PlatformException(code: 'outbox', message: 'not armed');
      return super.arm(
        server: server,
        pins: pins,
        torSigner: torSigner,
        tor: tor,
        token: token,
        expires: expires,
        armId: armId,
        stopTag: stopTag,
        listen: listen,
      );
    });
  }

  @override
  Future<bool> enqueue({required bool log, String? id, int counter = 0, required Uint8List data}) =>
      _inTurn('enqueue', () => super.enqueue(log: log, id: id, counter: counter, data: data));

  @override
  Future<List<OutboxEntry>> entries() => _inTurn('entries', super.entries);

  @override
  Future<Uint8List> read(String name) => _inTurn('read', () => super.read(name));

  @override
  Future<void> remove(String name) => _inTurn('remove', () => super.remove(name));

  @override
  Future<void> setStopTag(Uint8List? tag) => _inTurn('setStop', () => super.setStopTag(tag));

  @override
  Future<void> setTor(bool tor, {String? torSigner}) =>
      _inTurn('setTor', () => super.setTor(tor, torSigner: torSigner));

  @override
  Future<void> stop() async {
    asked.add('stop');
    await _holdingLock('stop', () async {
      await super.stop();
      _stops++;
    });
    await answer('stop');
  }

  /// The same behind the channel the app talks to the phone's queue on.
  Future<Object?> onChannel(MethodCall call) async {
    final a = (call.arguments as Map?) ?? const {};
    switch (call.method) {
      case 'status':
        final s = await status();
        return {
          'armed': s.armed,
          'arm': s.armId,
          'expires': s.expires?.millisecondsSinceEpoch,
          'count': s.count,
          'bytes': s.bytes,
          'cap': s.cap,
          'stop': s.hasStopCode,
          'tor': s.tor,
          'refused': s.refused,
          'listening': s.listening,
          'ignoredOrder': s.ignoredOrder,
        };
      case 'arm':
        await arm(
          server: a['server'] as String,
          tor: a['tor'] == true,
          token: a['token'] as String,
          expires: DateTime.fromMillisecondsSinceEpoch(a['expires'] as int),
          armId: a['arm'] as String,
          stopTag: a['stop'] as Uint8List?,
          listen: (a['listen'] as Map?)?.cast<String, Object?>(),
        );
      case 'stop':
        await stop();
      case 'entries':
        return const <Object?>[];
    }
    return null;
  }
}
