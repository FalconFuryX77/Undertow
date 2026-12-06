// What the vault reads from the phone about Orbot (TorProxy.query in
// TorProxy.kt): whether Orbot itself named the port. Current Orbot never
// answers other apps; then the phone reports Orbot's default port, 8118,
// not confirmed (Stage 4b review).
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const ch = MethodChannel('app.vault/outbox');

  test('the phone says whether Orbot named the port', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    Map<String, Object?> reply = {'installed': true, 'signer': 'aa', 'decision': 'use', 'httpPort': 8118, 'confirmed': false};
    messenger.setMockMethodCallHandler(ch, (call) async => call.method == 'orbot' ? reply : null);
    try {
      var info = await const PlatformOrbotProbe().query();
      expect(info.decision, 'use');
      expect(info.httpPort, 8118);
      expect(info.confirmed, isFalse);
      reply = {'installed': true, 'signer': 'aa', 'decision': 'use', 'httpPort': 9150, 'confirmed': true};
      info = await const PlatformOrbotProbe().query();
      expect(info.httpPort, 9150);
      expect(info.confirmed, isTrue);
    } finally {
      messenger.setMockMethodCallHandler(ch, null);
    }
  });
}
