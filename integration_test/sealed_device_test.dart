// Sealed mode on a phone (docs/SEALED_DESIGN.md).
//
// Run through tool/sealed_phone_test.sh, which also runs the reader on the
// PC. Without SYNC_SERVER only the first test runs: that the phone computes
// the same sealed bytes as the PC (X25519, HKDF, AES-GCM, HMAC).
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sync_core/sync_core.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the phone seals exactly as the PC does (fixed vectors)', (tester) async {
    final v = await sealedVectors();
    for (final e in v.entries) {
      // ignore: avoid_print
      print('[sealed] vector ${e.key}=${e.value}');
    }
    expect(v, expectedSealedVectors);
  });
}
