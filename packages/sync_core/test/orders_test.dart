// Stage 4d: erase orders and receipts, the formats and their checks; the
// erase-receipt key in the log.
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:sync_core/sync_core.dart';
import 'package:test/test.dart';

import 'support/memory_server.dart';

const acct = '00112233445566778899aabbccddeeff', dev = 'ffeeddccbbaa99887766554433221100', other = '0123456789abcdef0123456789abcdef';

void main() {
  late SimpleKeyPair recovery;
  late Uint8List recoveryPub;

  setUp(() async {
    recovery = await Ed25519().newKeyPair();
    recoveryPub = Uint8List.fromList((await recovery.extractPublicKey()).bytes);
  });

  Future<EraseOrder> order({OrderMode mode = OrderMode.now, bool erase = true, int days = 30, SimpleKeyPair? key}) =>
      EraseOrder.make(key: key ?? recovery, account: acct, device: dev, mode: mode, erase: erase, validDays: days);

  group('orders', () {
    test('one fixed size; read back as made', () async {
      final o = await order(mode: OrderMode.afterDrain);
      expect(o.bytes, hasLength(orderLength));
      expect(orderLength, 118);
      final p = EraseOrder.parse(o.bytes);
      expect((p.account, p.device, p.orderId, p.mode, p.erase), (acct, dev, o.orderId, OrderMode.afterDrain, true));
      expect(p.validUntil, o.validUntil);
    });

    test('verifies only with the recovery key, for this account and device, until its day', () async {
      final o = await order();
      expect(await o.verify(recoveryPublicKey: recoveryPub, account: acct, device: dev), isTrue);
      final other0 = await Ed25519().newKeyPair();
      final forged = await order(key: other0);
      expect(await forged.verify(recoveryPublicKey: recoveryPub, account: acct, device: dev), isFalse, reason: 'another key');
      expect(await o.verify(recoveryPublicKey: recoveryPub, account: other, device: dev), isFalse, reason: 'another account');
      expect(await o.verify(recoveryPublicKey: recoveryPub, account: acct, device: other), isFalse, reason: 'another device');
      expect(await o.verify(recoveryPublicKey: recoveryPub, account: acct, device: dev, today: o.validUntil.add(const Duration(days: 1))),
          isFalse, reason: 'past its day');
      expect(await o.verify(recoveryPublicKey: recoveryPub, account: acct, device: dev, today: o.validUntil), isTrue,
          reason: 'on its last day');
      final noErase = await order(erase: false);
      expect(await noErase.verify(recoveryPublicKey: recoveryPub, account: acct, device: dev), isFalse, reason: 'erases nothing');
    });

    test('any changed byte breaks it, the tag included', () async {
      final o = await order();
      for (final i in [0, 20, 40, 48, 49, 52, 60, 117]) {
        final b = Uint8List.fromList(o.bytes)..[i] ^= 1;
        final p = () {
          try {
            return EraseOrder.parse(b);
          } on FormatException {
            return null;
          }
        }();
        if (p == null) continue;
        expect(await p.verify(recoveryPublicKey: recoveryPub, account: p.account, device: p.device), isFalse, reason: 'byte $i');
      }
      // Signed without the tag (as some other message of the protocol might
      // be): not an order.
      final body = o.bytes.sublist(0, orderBodyLength);
      final bare = await Ed25519().sign(body, keyPair: recovery);
      final noTag = EraseOrder.parse(Uint8List.fromList([...body, ...bare.bytes]));
      expect(await noTag.verify(recoveryPublicKey: recoveryPub, account: acct, device: dev), isFalse);
    });

    test('a receipt can not pass as an order, nor an order as a receipt', () async {
      final o = await order();
      expect(() => EraseReceipt.parse(o.bytes), throwsFormatException);
      final r = await EraseReceipt.make(key: recovery, account: acct, device: dev, orderId: o.orderId);
      expect(() => EraseOrder.parse(r.bytes), throwsFormatException);
    });
  });

  group('receipts', () {
    test('verify only with the phone key, for this order', () async {
      final (seed, pub) = await ReceiptKey.generate();
      final key = await Ed25519().newKeyPairFromSeed(seed);
      final o = await order();
      final r = await EraseReceipt.make(key: key, account: acct, device: dev, orderId: o.orderId);
      expect(r.bytes, hasLength(receiptLength));
      final p = EraseReceipt.parse(r.bytes);
      expect(await p.verify(receiptPublicKey: pub, account: acct, device: dev, orderId: o.orderId), isTrue);
      expect(p.steps, EraseSteps.all);
      expect(await p.verify(receiptPublicKey: recoveryPub, account: acct, device: dev, orderId: o.orderId), isFalse,
          reason: 'not the phone key');
      expect(await p.verify(receiptPublicKey: pub, account: acct, device: dev, orderId: '0' * 32), isFalse, reason: 'another order');
      final tampered = Uint8List.fromList(r.bytes)..[48] ^= 2;
      expect(await EraseReceipt.parse(tampered).verify(receiptPublicKey: pub, account: acct, device: dev, orderId: o.orderId), isFalse);
    });
  });

  group('the erase-receipt key in the log', () {
    test('each device\'s latest key, read from its own checked records', () async {
      final keys = await SyncKeys.derive(Uint8List.fromList(List.filled(32, 5)));
      final server = MemoryServer();
      final a = await SyncEngine.create(api: MemoryApi(server, 'devA'), keys: keys, journal: MemoryJournalStore());
      final b = await SyncEngine.create(api: MemoryApi(server, 'devB'), keys: keys, journal: MemoryJournalStore());
      final (_, k1) = await ReceiptKey.generate();
      final (_, k2) = await ReceiptKey.generate();
      await a.publishReceiptKey(k1);
      await a.backupSource(MemorySyncSource(Uint8List.fromList([1, 2, 3])), fileId: 'f', meta: {'title': 'f'});
      await a.publishReceiptKey(k2);
      final seen = await b.receiptKeys();
      expect(seen.keys, ['devA']);
      expect(seen['devA'], k2, reason: 'the latest');
      expect((await b.liveFiles()).map((f) => f.fileId), ['f'], reason: 'no file named by the key record');
    });
  });
}
