// The real sync server (python + uvicorn) for a test file: started on a
// free port with its own data folder, stopped and removed afterwards.
// Null when python or the server's requirements aren't there.
import 'dart:async';
import 'dart:io';

class RealServer {
  final Process process;
  final Uri url;
  final Directory data;
  RealServer._(this.process, this.url, this.data);

  /// [env]: extra SYNC_ settings (e.g. a short upload login lifetime).
  static Future<RealServer?> start({Map<String, String> env = const {}}) async {
    final data = await Directory.systemTemp.createTemp('real_server');
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    Process p;
    try {
      p = await Process.start(
        'python',
        ['-m', 'uvicorn', 'app.main:create_app', '--factory', '--port', '$port', '--log-level', 'warning'],
        workingDirectory: '${Directory.current.path}/server',
        environment: {
          'SYNC_DB_URL': 'sqlite:///${data.path.replaceAll('\\', '/')}/sync.db',
          'SYNC_BLOB_DIR': '${data.path}/blobs',
          'SYNC_STAGING_DIR': '${data.path}/staging',
          ...env,
        },
      );
      p.stderr.drain<void>();
      p.stdout.drain<void>();
    } catch (_) {
      await data.delete(recursive: true);
      return null;
    }
    final url = Uri.parse('http://127.0.0.1:$port');
    final client = HttpClient();
    var up = false;
    for (var i = 0; i < 80 && !up; i++) {
      try {
        final r = await (await client.getUrl(url.resolve('/health'))).close();
        up = r.statusCode == 200;
        await r.drain<void>();
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
    client.close(force: true);
    final s = RealServer._(p, url, data);
    if (!up) {
      await s.stop();
      return null;
    }
    return s;
  }

  Future<void> stop() async {
    process.kill();
    await process.exitCode.timeout(const Duration(seconds: 5), onTimeout: () => -1);
    for (var i = 0; i < 10; i++) {
      try {
        await data.delete(recursive: true);
        return;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
  }
}

/// One request to a front. Once that is [stopped], which cuts whatever is
/// going on there, nothing that becomes of a request is a test's fault.
Future<void> _answer(bool Function() stopped, Future<void> Function() answer) async {
  try {
    await answer();
  } catch (_) {
    if (!stopped()) rethrow;
  }
}

/// Stands in front of [target] as a server older than Stage 4d: no
/// "restrict", check-in, orders or order-only logins (404), and no device
/// states in the list.
class OldServerFront {
  final HttpServer _server;
  final HttpClient _client = HttpClient();
  bool _stopped = false;
  OldServerFront._(this._server);
  Uri get url => Uri.parse('http://127.0.0.1:${_server.port}');

  static Future<OldServerFront> start(Uri target) async {
    final s = OldServerFront._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    s._server.listen((req) => _answer(() => s._stopped, () async {
      final body = await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
      final path = req.uri.path;
      if (path.endsWith('/restrict') || path == '/v1/checkin' || path.endsWith('/order-token') || path.endsWith('/order') ||
          path.startsWith('/v1/orders/')) {
        req.response
          ..statusCode = 404
          ..write('{"detail":"Not Found"}');
        await req.response.close();
        return;
      }
      final out = await s._client.openUrl(req.method, target.resolve(req.uri.toString()));
      req.headers.forEach((k, v) {
        if (k != 'host') out.headers.set(k, v);
      });
      out.add(body);
      final res = await out.close();
      var text = await res.transform(const SystemEncoding().decoder).join();
      if (req.uri.path.endsWith('/devices') && req.method == 'GET' && res.statusCode == 200) {
        text = text.replaceAll(RegExp(r',"state":"[a-z]+","revoke_by":(null|"[^"]*"),"last_sent":(null|"[^"]*")'), '');
      }
      req.response.statusCode = res.statusCode;
      req.response.headers.contentType = ContentType.json;
      req.response.write(text);
      await req.response.close();
    }));
    return s;
  }

  Future<void> stop() async {
    _stopped = true;
    _client.close(force: true);
    await _server.close(force: true);
  }
}

/// Stands in front of [target] and, once [hold] is set, passes requests (all,
/// or those [holds] picks) on only when it is completed (or, with
/// [answers] false, drops them then).
class HeldServerFront {
  final HttpServer _server;
  final HttpClient _client = HttpClient();
  bool _stopped = false;
  HeldServerFront._(this._server);
  Uri get url => Uri.parse('http://127.0.0.1:${_server.port}');
  Completer<void>? hold;
  bool Function(HttpRequest request) holds = (_) => true;
  bool answers = true;
  int waiting = 0;

  /// Or, asked at each request: what that one waits for, if anything.
  Future<void>? Function(HttpRequest request)? waitsFor;

  static Future<HeldServerFront> start(Uri target) async {
    final s = HeldServerFront._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    s._server.listen((req) => _answer(() => s._stopped, () async {
      try {
        final body = await req.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
        final hold = s.hold;
        if (hold != null && !hold.isCompleted && s.holds(req)) {
          s.waiting++;
          await hold.future;
        }
        await s.waitsFor?.call(req);
        if (!s.answers) {
          (await req.response.detachSocket(writeHeaders: false)).destroy();
          return;
        }
        final out = await s._client.openUrl(req.method, target.resolve(req.uri.toString()));
        req.headers.forEach((k, v) {
          if (k != 'host') out.headers.set(k, v);
        });
        out.add(body);
        final res = await out.close();
        req.response.statusCode = res.statusCode;
        req.response.headers.contentType = res.headers.contentType;
        // Else a chunk goes out that this answer can't have, and is read as the next one.
        if (res.statusCode == HttpStatus.noContent) req.response.contentLength = 0;
        await req.response.addStream(res);
        await req.response.close();
      } on IOException {
        // The app has hung up (a lock ends what it was fetching or sending).
      }
    }));
    return s;
  }

  Future<void> stop() async {
    _stopped = true;
    _client.close(force: true);
    await _server.close(force: true);
  }
}
