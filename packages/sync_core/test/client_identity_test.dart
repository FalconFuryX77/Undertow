// What every request says about the client sending it.

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sync_core/src/api.dart';
import 'package:test/test.dart';

void main() {
  test('every request carries the one fixed client name, never the runtime default', () async {
    final seen = <String?>[];
    final client = MockClient((http.Request r) async {
      seen.add(r.headers['User-Agent'] ?? r.headers['user-agent']);
      return http.Response('{"accounts":[],"nonce":"n","expires_in":1}', 200);
    });
    final api = SyncApi(Uri.parse('https://backup.example.org'), client: client);
    await api.challenge('a1');
    expect(seen, isNotEmpty);
    expect(seen.toSet(), {SyncApi.userAgent});
    expect(SyncApi.userAgent.toLowerCase(), isNot(contains('dart')));
  });
}
