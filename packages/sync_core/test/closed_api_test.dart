// SyncApi.close ends everything the client does at once: an open request,
// an answer that is only half there, the wait before the next try. Nothing
// is tried again after it.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:sync_core/sync_core.dart';
import 'package:test/test.dart';

const atOnce = Duration(seconds: 1);

/// The pieces of a server that never comes back: every request fails as a
/// dropped connection does.
class _Dropped extends SyncApi {
  int asked = 0;
  _Dropped() : super(Uri.parse('http://dropped.invalid/'));
  @override
  Future<Uint8List> getPiece(String id, {int from = 0, String? aside}) async {
    asked++;
    throw const SocketException('dropped');
  }
}

void main() {
  late HttpServer server;
  late int requests;
  late void Function(HttpRequest) answer;

  setUp(() async {
    requests = 0;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) {
      requests++;
      answer(r);
    });
  });
  tearDown(() => server.close(force: true));

  SyncApi api() => SyncApi(Uri.parse('http://127.0.0.1:${server.port}'));

  test('a request that gets no answer ends with the client', () async {
    final asked = Completer<void>();
    answer = (_) => asked.complete();
    final a = api();
    final end = expectLater(a.challenge('x').timeout(const Duration(seconds: 5)), throwsA(isA<ApiClosedException>()));
    await asked.future;
    final clock = Stopwatch()..start();
    a.close();
    await end;
    expect(clock.elapsed, lessThan(atOnce));
  });

  test('so does one whose answer stops half way', () async {
    final half = Completer<void>();
    answer = (r) async {
      r.response.contentLength = 1000;
      r.response.add(Uint8List(500));
      await r.response.flush();
      half.complete();
    };
    final a = api();
    final end = expectLater(a.challenge('x').timeout(const Duration(seconds: 5)), throwsA(isA<ApiClosedException>()));
    await half.future;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final clock = Stopwatch()..start();
    a.close();
    await end;
    expect(clock.elapsed, lessThan(atOnce));
  });

  test('a closed client asks nothing any more', () async {
    answer = (r) => r.response.close();
    final a = api()..close();
    await expectLater(a.challenge('x'), throwsA(isA<ApiClosedException>()));
    await expectLater(a.pause(const Duration(minutes: 1)), throwsA(isA<ApiClosedException>()));
    a.close(); // twice is as good as once
    expect(requests, 0);
  });

  test('the engine stops waiting for its next try, and makes none', () async {
    final a = _Dropped();
    final engine = await SyncEngine.create(
      api: a,
      keys: await SyncKeys.derive(Uint8List(32)),
      journal: MemoryJournalStore(),
      retry: const RetryPolicy(initialBackoff: Duration(minutes: 1), maxBackoff: Duration(minutes: 1)),
    );
    final end = expectLater(
        engine.manifestOf('00' * 32).timeout(const Duration(seconds: 5)), throwsA(isA<ApiClosedException>()));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(a.asked, 1);
    final clock = Stopwatch()..start();
    a.close();
    await end;
    expect(clock.elapsed, lessThan(atOnce));
    expect(a.asked, 1);
  });

  test('a closed client is not a dropped connection', () {
    expect(isTransient(const ApiClosedException()), isFalse);
  });

  test('an answer that came is not lost by closing afterwards', () async {
    answer = (r) {
      r.response.write('{"nonce":"n"}');
      r.response.close();
    };
    final a = api();
    expect(await a.challenge('x'), 'n');
    a.close();
  });
}
