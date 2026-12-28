// Certificate pinning (Stage 4b, N3) against real TLS servers.
//
// The certificates in test/tls are TEST ONLY (tool/make_test_tls.py): a
// test CA, the server's certificate ("right"), another key with a
// certificate from the same CA for the same names ("impostor": what someone
// who can get a certificate for the server's name would present), and a
// self-signed one. pins.json holds their pins as python and openssl compute
// them.
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:sync_core/sync_core.dart';
import 'package:test/test.dart';

const tls = 'test/tls';
final pins = jsonDecode(File('$tls/pins.json').readAsStringSync()) as Map<String, dynamic>;
String pin(String label) => pins[label] as String;

SecurityContext serverContext(String label) => SecurityContext()
  ..useCertificateChain('$tls/$label.pem')
  ..usePrivateKey('$tls/$label.key');

/// What a phone trusts in these tests: the test CA (so "impostor" is a
/// valid certificate for 127.0.0.1, as a real CA's would be).
SecurityContext trustingTestCa() => SecurityContext(withTrustedRoots: false)..setTrustedCertificates('$tls/ca.pem');

/// A TLS server that answers every request with `{"nonce": "n"}` and keeps
/// what it was sent.
class TlsServer {
  final HttpServer server;
  final List<HttpHeaders> seen = [];
  TlsServer._(this.server);
  int get port => server.port;

  static Future<TlsServer> start(String label) async {
    final s = TlsServer._(await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, serverContext(label)));
    s.server.listen((req) async {
      s.seen.add(req.headers);
      await req.drain<void>();
      req.response
        ..headers.contentType = ContentType.json
        ..write('{"nonce": "n", "expires_in": 120}');
      await req.response.close();
    });
    return s;
  }

  Future<void> close() => server.close(force: true);
}

/// An HTTP CONNECT proxy, as Orbot's HTTP tunnel port is.
class ConnectProxy {
  final ServerSocket socket;
  final List<String> targets = [];
  ConnectProxy._(this.socket);
  int get port => socket.port;

  static Future<ConnectProxy> start() async {
    final p = ConnectProxy._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));
    p.socket.listen((client) async {
      final buf = BytesBuilder();
      late StreamSubscription<Uint8List> sub;
      Socket? up;
      sub = client.listen((d) async {
        if (up != null) {
          up!.add(d);
          return;
        }
        buf.add(d);
        final text = latin1.decode(buf.toBytes());
        final end = text.indexOf('\r\n\r\n');
        if (end < 0) return;
        sub.pause();
        final m = RegExp(r'^CONNECT ([^ ]+):(\d+) HTTP').firstMatch(text);
        if (m == null) {
          client.add(latin1.encode('HTTP/1.1 405 Method Not Allowed\r\n\r\n'));
          await client.close();
          return;
        }
        p.targets.add('${m[1]}:${m[2]}');
        final u = await Socket.connect(m[1]!, int.parse(m[2]!));
        up = u;
        client.add(latin1.encode('HTTP/1.1 200 Connection established\r\n\r\n'));
        u.listen(client.add, onDone: () => client.destroy(), onError: (_) => client.destroy());
        sub.resume();
      }, onDone: () => up?.destroy(), onError: (_) => up?.destroy());
    });
    return p;
  }

  Future<void> close() => socket.close();
}

Future<http.Response> post(SyncApi api) => api.challenge('a' * 32).then((_) => http.Response('', 200));

void main() {
  group('pins in the address', () {
    test('one pin, two pins, openssl base64, and the address without them', () {
      final a = ServerAddress.parse('https://backup.example.org#pin=${pin('right')}');
      expect(a.pinned, isTrue);
      expect(a.uri.toString(), 'https://backup.example.org');
      expect(a.uri.hasFragment, isFalse, reason: 'the pin is never part of a request');
      expect(a.toString(), 'https://backup.example.org#pin=${pin('right')}');
      final b = ServerAddress.parse('https://h:8443/sync/#pin=${pin('right')},${pin('backup')}');
      expect(b.pins, hasLength(2));
      expect(b.uri.port, 8443);
      // As openssl prints it: standard base64 with padding.
      final std = base64.encode(ServerAddress.decodePin(pin('right'))!);
      expect(std, endsWith('='));
      expect(ServerAddress.parse('https://h#pin-sha256=$std').pins.single, ServerAddress.decodePin(pin('right')));
      expect(ServerAddress.parse('https://h').pinned, isFalse);
    });

    test('refused: a pin on http, a pin that is not one, junk after #', () {
      expect(() => ServerAddress.parse('http://127.0.0.1:8080#pin=${pin('right')}'), throwsFormatException);
      expect(() => ServerAddress.parse('https://h#pin=abc'), throwsFormatException);
      expect(() => ServerAddress.parse('https://h#pin='), throwsFormatException);
      expect(() => ServerAddress.parse('https://h#section'), throwsFormatException);
    });

    test('the pin of a certificate is what openssl and python compute', () async {
      for (final label in ['right', 'impostor', 'selfmade']) {
        // By lines: git may have written the file with Windows line endings.
        final pem = File('$tls/$label.pem').readAsLinesSync();
        final b64 = pem.where((l) => !l.startsWith('-----') && l.trim().isNotEmpty).join();
        expect(ServerAddress.encodePin(await spkiSha256(base64.decode(b64))), pin(label), reason: label);
      }
    });
  });

  group('the attack: a valid certificate for the name, but not the server key', () {
    late TlsServer impostor;
    setUp(() async => impostor = await TlsServer.start('impostor'));
    tearDown(() => impostor.close());

    test('without a pin the phone talks to it (what pinning is for)', () async {
      final api = SyncApi.forAddress(ServerAddress.parse('https://127.0.0.1:${impostor.port}'), context: trustingTestCa());
      await post(api);
      expect(impostor.seen, hasLength(1), reason: 'the impostor got the request');
      api.close();
    });

    test('with the pin it is refused before anything is sent, and not retried', () async {
      final api = SyncApi.forAddress(
        ServerAddress.parse('https://127.0.0.1:${impostor.port}#pin=${pin('right')}'),
        context: trustingTestCa(),
      );
      Object? error;
      try {
        await post(api);
      } catch (e) {
        error = e;
      }
      expect(error, isA<PinMismatchException>());
      expect(impostor.seen, isEmpty, reason: 'no request, no login, no token reached it');
      expect(isTransient(error!), isFalse);
      expect(isCertificateError(error), isTrue);
      api.close();
    });

    test('through a CONNECT proxy (Tor) too', () async {
      final proxy = await ConnectProxy.start();
      try {
        final api = SyncApi.forAddress(
          ServerAddress.parse('https://127.0.0.1:${impostor.port}#pin=${pin('right')}'),
          proxyHost: '127.0.0.1',
          proxyPort: proxy.port,
          context: trustingTestCa(),
        );
        await expectLater(post(api), throwsA(isA<PinMismatchException>()));
        expect(proxy.targets, ['127.0.0.1:${impostor.port}'], reason: 'it went through the proxy');
        expect(impostor.seen, isEmpty);
        api.close();
      } finally {
        await proxy.close();
      }
    });

    test('the engine does not retry it', () async {
      final proxy = await ConnectProxy.start();
      try {
        final api = SyncApi.forAddress(
          ServerAddress.parse('https://127.0.0.1:${impostor.port}#pin=${pin('right')}'),
          proxyHost: '127.0.0.1',
          proxyPort: proxy.port,
        );
        api.useUploadToken('a' * 32, 'token');
        final keys = await SyncKeys.derive(Uint8List(32));
        final engine = await SyncEngine.create(
          api: api,
          keys: keys,
          journal: MemoryJournalStore(),
          retry: const RetryPolicy(maxAttempts: 6, initialBackoff: Duration(milliseconds: 1)),
        );
        await expectLater(
          engine.backupSource(MemorySyncSource(Uint8List.fromList([1, 2, 3])), fileId: 'f'),
          throwsA(isA<PinMismatchException>()),
        );
        expect(proxy.targets, hasLength(1), reason: 'one try, not six');
        expect(impostor.seen, isEmpty);
        api.close();
      } finally {
        await proxy.close();
      }
    });
  });

  group('the right server', () {
    test('is reached with its pin, directly and through the proxy, CA-signed or self-made', () async {
      final proxy = await ConnectProxy.start();
      for (final label in ['right', 'selfmade']) {
        final s = await TlsServer.start(label);
        try {
          // No trusted CA at all: the pin is the check.
          final direct = SyncApi.forAddress(ServerAddress.parse('https://127.0.0.1:${s.port}#pin=${pin(label)}'),
              context: SecurityContext(withTrustedRoots: false));
          await post(direct);
          final tunnelled = SyncApi.forAddress(ServerAddress.parse('https://127.0.0.1:${s.port}#pin=${pin(label)}'),
              proxyHost: '127.0.0.1', proxyPort: proxy.port, context: SecurityContext(withTrustedRoots: false));
          await post(tunnelled);
          expect(s.seen, hasLength(2), reason: label);
          direct.close();
          tunnelled.close();
        } finally {
          await s.close();
        }
      }
      await proxy.close();
    });

    test('a backup pin is accepted (the operator moving to a new key)', () async {
      final s = await TlsServer.start('right');
      try {
        final api = SyncApi.forAddress(
          ServerAddress.parse('https://127.0.0.1:${s.port}#pin=${pin('backup')},${pin('right')}'),
          context: SecurityContext(withTrustedRoots: false),
        );
        await post(api);
        expect(s.seen, hasLength(1));
        api.close();
      } finally {
        await s.close();
      }
    });

    test('without a pin, an untrusted certificate is a certificate error, not "no network"', () async {
      final s = await TlsServer.start('selfmade');
      try {
        final api = SyncApi.forAddress(ServerAddress.parse('https://127.0.0.1:${s.port}'),
            context: SecurityContext(withTrustedRoots: false));
        Object? error;
        try {
          await post(api);
        } catch (e) {
          error = e;
        }
        expect(error, isNotNull);
        expect(isCertificateError(error!), isTrue, reason: '$error');
        expect(isTransient(error), isFalse);
        expect(s.seen, isEmpty);
        api.close();
      } finally {
        await s.close();
      }
    });
  });

  test('a whole backup and restore against the real server over pinned TLS', () async {
    final tmp = await Directory.systemTemp.createTemp('sync_tls');
    final port = await _freePort();
    final server = await Process.start(
      'python',
      [
        '-m', 'uvicorn', 'app.main:create_app', '--factory', '--port', '$port', '--log-level', 'warning',
        '--ssl-keyfile', File('$tls/right.key').absolute.path,
        '--ssl-certfile', File('$tls/right.pem').absolute.path,
      ],
      workingDirectory: Directory('../../server').absolute.path,
      environment: {
        'SYNC_DB_URL': 'sqlite:///${tmp.path.replaceAll('\\', '/')}/sync.db',
        'SYNC_BLOB_DIR': '${tmp.path}/blobs',
        'SYNC_STAGING_DIR': '${tmp.path}/staging',
      },
    );
    try {
      final address = ServerAddress.parse('https://127.0.0.1:$port#pin=${pin('right')}');
      SyncApi api() => SyncApi.forAddress(address, context: SecurityContext(withTrustedRoots: false));
      for (var i = 0;; i++) {
        try {
          final c = IOClient(pinnedHttpClient(pins: address.pins, context: SecurityContext(withTrustedRoots: false)));
          final r = await c.get(address.uri.resolve('/health'));
          c.close();
          if (r.statusCode == 200) break;
        } catch (_) {
          if (i > 100) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }
      final a = api();
      final (id, secret) = await createAccount(a);
      await useIdentity(a, id);
      final engine = await SyncEngine.create(api: a, keys: await id.keys(), journal: MemoryJournalStore());
      final data = Uint8List.fromList(List.generate(300 * 1024, (i) => (i * 7) % 251));
      await engine.backupSource(MemorySyncSource(data), fileId: 'f', meta: {'title': 'f.bin'});
      // N8: a small new file is five requests (logged in already): one
      // question about its piece, the piece, one about the manifest, the
      // manifest, the log record. Before Stage 4b: seven.
      final before = a.requests;
      await engine.backupSource(MemorySyncSource(Uint8List.fromList([1, 2, 3, 4, 5, 6, 7])), fileId: 'tiny');
      expect(a.requests - before, 5);
      // The lookup asks for a single-use challenge first (N12).
      final seen = <String>[];
      final b = SyncApi(
        address.uri,
        client: _Recording(IOClient(pinnedHttpClient(pins: address.pins, context: SecurityContext(withTrustedRoots: false))), seen),
      );
      final id2 = await recoverAccess(b, (await findAccounts(b, secret)).single, secret);
      expect(seen.take(2), ['POST /v1/recovery/challenge', 'POST /v1/recovery/lookup']);
      await useIdentity(b, id2);
      final fresh = await SyncEngine.create(api: b, keys: await id2.keys(), journal: MemoryJournalStore());
      final out = await fresh.restoreAll(Directory('${tmp.path}/out'));
      expect(await out.firstWhere((f) => f.path.endsWith('f.bin')).readAsBytes(), data);
      expect(out, hasLength(2));
      // The same server under a wrong pin: refused.
      final wrong = SyncApi.forAddress(ServerAddress.parse('https://127.0.0.1:$port#pin=${pin('impostor')}'),
          context: SecurityContext(withTrustedRoots: false));
      await expectLater(wrong.challenge(id.account), throwsA(isA<PinMismatchException>()));
      a.close();
      b.close();
      wrong.close();
    } finally {
      server.kill();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    }
  });
}

Future<int> _freePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final p = s.port;
  await s.close();
  return p;
}

class _Recording extends http.BaseClient {
  final http.Client inner;
  final List<String> seen;
  _Recording(this.inner, this.seen);
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    seen.add('${request.method} ${request.url.path}');
    return inner.send(request);
  }

  @override
  void close() => inner.close();
}
