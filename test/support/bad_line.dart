// A line to a server that goes bad in the middle of an answer: it stops,
// drips, or is refused from then on. Bytes are passed on as they are, so
// what is behind it can be the real sync server.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

enum Fault {
  /// Part of the answer arrives, then nothing more; the connection stays
  /// open. New connections are taken and never answered.
  stops,

  /// The answer goes on at about 2 kB a second.
  drips,

  /// The connection breaks, and every new one is refused.
  refuses,
}

class BadLine {
  final Uri target;
  final int port;
  ServerSocket? _listener;
  final Set<Socket> _open = {};
  final Set<Timer> _timers = {};

  Fault? _fault;
  String _at = '';
  int _pass = 0;
  bool _broken = false;
  Completer<void> _reached = Completer<void>();

  /// Connections made and requests sent, to see that nobody tries again.
  int tries = 0;

  BadLine._(this.target, this._listener) : port = _listener!.port;
  Uri get url => Uri.parse('http://127.0.0.1:$port');

  static Future<BadLine> to(Uri target) async {
    final line = BadLine._(target, await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));
    line._listen();
    return line;
  }

  /// From the answer to the request that starts with [at] on ([after] of
  /// them pass whole first), the line has [fault]. Completes when some of
  /// that answer has arrived, and nothing (or little) more does.
  Future<void> breakAt(String at, Fault fault, {int after = 0}) {
    _at = at;
    _fault = fault;
    _pass = after;
    _broken = false;
    _reached = Completer<void>();
    return _reached.future;
  }

  /// The line is good again (for new connections).
  Future<void> repair() async {
    _fault = null;
    _broken = false;
    _drop();
    if (_listener == null) {
      _listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, port);
      _listen();
    }
  }

  Future<void> stop() async {
    _drop();
    await _listener?.close();
  }

  void _drop() {
    for (final t in _timers.toList()) {
      t.cancel();
    }
    _timers.clear();
    for (final s in _open.toList()) {
      s.destroy();
    }
    _open.clear();
  }

  void _listen() => _listener!.listen((client) async {
        tries++;
        _open.add(client);
        client.done.ignore();
        final Socket server;
        try {
          server = await Socket.connect(target.host, target.port);
        } catch (_) {
          client.destroy();
          return;
        }
        _open.add(server);
        server.done.ignore();
        var bad = _broken, cut = false;
        var left = 0; // of a broken answer, what still arrives at once
        client.listen((data) {
          final head = latin1.decode(data.sublist(0, min(200, data.length)));
          if (RegExp(r'^[A-Z]+ /').hasMatch(head)) {
            tries++;
            if (_fault != null && !_broken && head.startsWith(_at) && _pass-- <= 0) {
              _broken = bad = true;
              left = 1500;
            }
          }
          server.add(data);
        }, onDone: server.destroy, onError: (Object _) => server.destroy());
        server.listen((data) {
          if (!bad) {
            client.add(data);
            return;
          }
          if (cut) return;
          final now = min(left, data.length);
          left -= now;
          if (now > 0) client.add(data.sublist(0, now));
          switch (_fault) {
            case Fault.drips:
              var at = now;
              _timers.add(Timer.periodic(const Duration(milliseconds: 50), (t) {
                if (at >= data.length) return t.cancel();
                final to = min(at + 100, data.length);
                client.add(data.sublist(at, to));
                at = to;
              }));
            case Fault.refuses:
              cut = true;
              client.flush().whenComplete(client.destroy);
              _listener?.close();
              _listener = null;
            case Fault.stops || null:
              break;
          }
          if (!_reached.isCompleted) _reached.complete();
        }, onDone: () {
          if (!bad) client.destroy();
        }, onError: (Object _) => client.destroy());
      });
}
