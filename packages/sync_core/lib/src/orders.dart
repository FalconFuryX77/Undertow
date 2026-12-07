import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'crypto.dart';

/// Erase orders and their receipts (Stage 4d). See server/app/orders.py for
/// the same formats as the server checks them.
///
/// An order is made on the new phone and signed with the account's
/// recovery key (only the holder of the recovery code can make one); the
/// old phone checks it against the recovery public key it was given while
/// it held the code. A receipt is signed by a key only the old phone holds
/// ([ReceiptKey]); its public key reaches the new phone inside the
/// encrypted backup log, so the server can neither forge nor swap it.
///
/// Both are of one fixed size. Each signature covers a tag naming what it
/// is (an order can't pass as a receipt, nor as any other signed message
/// of the protocol) and every field: the account, the device, the order id
/// and, for an order, its mode and the last day it may be carried out.

const List<int> orderTag = [
  // 'undertow/erase-order/v1'
  117, 110, 100, 101, 114, 116, 111, 119, 47, 101, 114, 97, 115, 101, 45, 111, 114, 100, 101, 114, 47, 118, 49
];
const List<int> receiptTag = [
  // 'undertow/erase-receipt/v1'
  117, 110, 100, 101, 114, 116, 111, 119, 47, 101, 114, 97, 115, 101, 45, 114, 101, 99, 101, 105, 112, 116, 47, 118, 49
];

const int orderBodyLength = 54;
const int orderLength = orderBodyLength + 64;
const int receiptBodyLength = 49;
const int receiptLength = receiptBodyLength + 64;

/// How the device is revoked; the erase follows once it is.
enum OrderMode { now, afterDrain }

final DateTime _epoch = DateTime.utc(1970);

Uint8List _id16(String hexId) {
  final b = unhex(hexId);
  if (b.length != 16) throw ArgumentError('an id is 16 bytes (32 hex digits): $hexId');
  return b;
}

class EraseOrder {
  final String account, device, orderId;
  final OrderMode mode;
  final bool erase;

  /// The last day (UTC) it may be carried out.
  final DateTime validUntil;
  final Uint8List bytes;
  EraseOrder._(this.account, this.device, this.orderId, this.mode, this.erase, this.validUntil, this.bytes);

  static Uint8List _body(String account, String device, String orderId, OrderMode mode, bool erase, DateTime validUntil) {
    final b = BytesBuilder()
      ..add(_id16(account))
      ..add(_id16(device))
      ..add(_id16(orderId))
      ..addByte(mode == OrderMode.now ? 0 : 1)
      ..addByte(erase ? 1 : 0);
    final days = ByteData(4)..setUint32(0, validUntil.toUtc().difference(_epoch).inDays);
    b.add(days.buffer.asUint8List());
    return b.toBytes();
  }

  /// A new order, signed with the recovery [key]; valid [validDays] days.
  static Future<EraseOrder> make({
    required SimpleKeyPair key,
    required String account,
    required String device,
    required OrderMode mode,
    bool erase = true,
    int validDays = 365,
    DateTime? now,
  }) async {
    final today = (now ?? DateTime.now()).toUtc();
    final until = DateTime.utc(today.year, today.month, today.day).add(Duration(days: validDays));
    final orderId = hex(randomBytes(16));
    final body = _body(account, device, orderId, mode, erase, until);
    final sig = await Ed25519().sign([...orderTag, ...body], keyPair: key);
    return EraseOrder._(account, device, orderId, mode, erase, until, Uint8List.fromList([...body, ...sig.bytes]));
  }

  /// Reads [bytes] (no signature check: see [verify]).
  static EraseOrder parse(Uint8List bytes) {
    if (bytes.length != orderLength) throw FormatException('an order is $orderLength bytes');
    final mode = switch (bytes[48]) { 0 => OrderMode.now, 1 => OrderMode.afterDrain, _ => throw FormatException('unknown mode') };
    final days = ByteData.sublistView(bytes, 50, 54).getUint32(0);
    return EraseOrder._(
      hex(bytes.sublist(0, 16)),
      hex(bytes.sublist(16, 32)),
      hex(bytes.sublist(32, 48)),
      mode,
      bytes[49] & 1 == 1,
      _epoch.add(Duration(days: days)),
      Uint8List.fromList(bytes),
    );
  }

  /// Whether this order was signed by the holder of [recoveryPublicKey],
  /// is for [account] and [device], and its day has not passed ([today],
  /// UTC). Everything the old phone checks before it erases.
  Future<bool> verify({
    required Uint8List recoveryPublicKey,
    required String account,
    required String device,
    DateTime? today,
  }) async {
    if (this.account != account || this.device != device || !erase) return false;
    final t = (today ?? DateTime.now()).toUtc();
    if (DateTime.utc(t.year, t.month, t.day).isAfter(validUntil)) return false;
    return Ed25519().verify(
      [...orderTag, ...bytes.sublist(0, orderBodyLength)],
      signature: Signature(bytes.sublist(orderBodyLength), publicKey: SimplePublicKey(recoveryPublicKey, type: KeyPairType.ed25519)),
    );
  }
}

/// What the old phone reports it did ([EraseReceipt.steps]): one bit each.
class EraseSteps {
  static const int keys = 1, container = 2, files = 4, work = 8;
  static const int all = keys | container | files | work;
}

class EraseReceipt {
  final String account, device, orderId;
  final int steps;
  final Uint8List bytes;
  EraseReceipt._(this.account, this.device, this.orderId, this.steps, this.bytes);

  static Uint8List _body(String account, String device, String orderId, int steps) =>
      (BytesBuilder()
            ..add(_id16(account))
            ..add(_id16(device))
            ..add(_id16(orderId))
            ..addByte(steps))
          .toBytes();

  /// Signed with the old phone's receipt [key] (the phone does this
  /// natively; this is for tests and the format).
  static Future<EraseReceipt> make({
    required SimpleKeyPair key,
    required String account,
    required String device,
    required String orderId,
    int steps = EraseSteps.all,
  }) async {
    final body = _body(account, device, orderId, steps);
    final sig = await Ed25519().sign([...receiptTag, ...body], keyPair: key);
    return EraseReceipt._(account, device, orderId, steps, Uint8List.fromList([...body, ...sig.bytes]));
  }

  static EraseReceipt parse(Uint8List bytes) {
    if (bytes.length != receiptLength) throw FormatException('a receipt is $receiptLength bytes');
    return EraseReceipt._(
      hex(bytes.sublist(0, 16)),
      hex(bytes.sublist(16, 32)),
      hex(bytes.sublist(32, 48)),
      bytes[48],
      Uint8List.fromList(bytes),
    );
  }

  /// Whether the phone that holds [receiptPublicKey] signed this receipt,
  /// for this [account], [device] and [orderId].
  Future<bool> verify({
    required Uint8List receiptPublicKey,
    required String account,
    required String device,
    required String orderId,
  }) async {
    if (this.account != account || this.device != device || this.orderId != orderId) return false;
    return Ed25519().verify(
      [...receiptTag, ...bytes.sublist(0, receiptBodyLength)],
      signature: Signature(bytes.sublist(receiptBodyLength), publicKey: SimplePublicKey(receiptPublicKey, type: KeyPairType.ed25519)),
    );
  }
}

/// The old phone's receipt key pair: an Ed25519 seed made once, when the
/// locked queue is first armed with a listener. The seed is kept in the
/// vault and in the queue's state (sealed under the phone's keystore key
/// `rc0`); the public key goes into the backup log ([LogOp.receiptKey]).
class ReceiptKey {
  static Future<(Uint8List seed, Uint8List publicKey)> generate() async {
    final seed = randomBytes(32);
    return (seed, await publicKeyOf(seed));
  }

  static Future<Uint8List> publicKeyOf(Uint8List seed) async =>
      Uint8List.fromList((await (await Ed25519().newKeyPairFromSeed(seed)).extractPublicKey()).bytes);
}
