// Stage 4d part 2, step 2: a remote erase end to end with the real sync
// server (python + uvicorn, started here) and real vault containers. The old
// phone's locked listener is MemoryOutbox.listen, which does what Outbox.kt,
// Orders.kt and the Eraser's receipt do (those are tested natively, and on
// the emulator with tool/remote_erase_test.py).
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show Ed25519;
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/screens/other_phones.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:sync_core/sync_core.dart';
import 'support/pins.dart';
import 'support/real_server.dart';

VaultItem note(String id) => VaultItem(
      id: id,
      title: id,
      category: VaultCategory.note,
      mimeType: 'text/plain',
      fileSizeBytes: 0,
      createdAt: DateTime(2026, 12, 1),
      updatedAt: DateTime(2026, 12, 1),
      content: 'text of $id',
    );

void main() {
  late Directory tmp;
  late VaultCrypto crypto;
  RealServer? server;
  const fast = RetryPolicy(maxAttempts: 2, initialBackoff: Duration(milliseconds: 10), maxBackoff: Duration(milliseconds: 20));

  setUpAll(() async => server = await RealServer.start());
  tearDownAll(() async => server?.stop());

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('remote_erase');
    crypto = VaultCrypto(minPinLength: 1, binding: FixedDeviceBinding(), pinParams: KdfParams.testing, growChunks: 16);
  });

  tearDown(() async {
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  var n = 0;
  Future<VaultSession> vault() =>
      VaultContainer.create(File('${tmp.path}/c${n++}.bin'), crypto, pin: pb('482913'), initialChunks: 64);

  Future<void> sql(String statement, List<String> args) async {
    final r = await Process.run('python', [
      '-c',
      'import sqlite3,sys,base64; c=sqlite3.connect(sys.argv[1]); '
          'c.execute(sys.argv[2], [base64.b64decode(a[4:]) if a.startswith("b64:") else a for a in sys.argv[3:]]); c.commit()',
      '${server!.data.path}/sync.db',
      statement,
      ...args,
    ]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
  }

  /// The old phone: backed up, its queue armed and listening. The new phone:
  /// restored from the same code.
  late File fileA;
  Future<({VaultSession a, VaultSync syncA, MemoryOutbox outA, VaultSession b, VaultSync syncB, Uint8List rs, String old})>
      twoPhones({EraseSettings settings = const EraseSettings()}) async {
    final outA = MemoryOutbox();
    final syncA = VaultSync(outbox: outA, retry: fast);
    fileA = File('${tmp.path}/c$n.bin');
    final a = await vault();
    final rs = VaultSync.newRecoverySecret();
    await syncA.connect(a, server: server!.url.toString(), recoverySecret: rs);
    await syncA.setEraseSettings(a, settings);
    await a.upsertItem(note('n1'));
    await syncA.backupAll(a);
    final syncB = VaultSync(outbox: MemoryOutbox(), retry: fast);
    final b = await vault();
    await syncB.recoverInto(b, server: server!.url.toString(), recoverySecret: rs);
    final old = Map<String, dynamic>.from((a.extras['sync.config'] as Map)['identity'] as Map)['device'] as String;
    return (a: a, syncA: syncA, outA: outA, b: b, syncB: syncB, rs: rs, old: old);
  }

  /// The old phone's locked job: a check-in with its order-only login.
  Future<String> lockedCheckin(MemoryOutbox out) async {
    final l = out.state!['listen'] as Map;
    final api = SyncApi(server!.url)..useUploadToken(l['account'] as String, l['token'] as String);
    try {
      return await out.listen(api);
    } finally {
      api.close();
    }
  }

  Future<BackupDevice> row(VaultSync sync, VaultSession s, String id) async =>
      (await sync.devices(s)).firstWhere((d) => d.id == id);

  test('revoke now and erase: the old phone gets the order, erases, and the new phone sees it confirmed', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final p = await twoPhones();
    var r = await row(p.syncB, p.b, p.old);
    expect(r.erasable, isTrue, reason: 'it published its receipt key and listens');
    expect(r.eraseStatus, EraseStatus.none);
    expect(await lockedCheckin(p.outA), 'none', reason: 'nothing ordered yet');

    await p.syncB.applyChoices(p.b, p.rs, {p.old: PhoneChoice.revokeNow}, erase: {p.old});
    r = await row(p.syncB, p.b, p.old);
    expect(r.eraseStatus, EraseStatus.ordered);
    expect(r.revoked, isNotNull);
    expect(r.order!.validUntil!.difference(DateTime.now()).inDays, greaterThan(360), reason: 'a year to act');

    expect(await lockedCheckin(p.outA), 'erased');
    expect(p.outA.erasedBy, r.order!.id);
    r = await row(p.syncB, p.b, p.old);
    expect(r.eraseStatus, EraseStatus.confirmed);
    await p.a.close();
    await p.b.close();
  });

  test('a receipt that is not signed with that phone\'s key does not count as a confirmation', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final p = await twoPhones();
    await p.syncB.applyChoices(p.b, p.rs, {p.old: PhoneChoice.revokeNow}, erase: {p.old});
    final l = p.outA.state!['listen'] as Map;
    final api = SyncApi(server!.url)..useUploadToken(l['account'] as String, l['token'] as String);
    final order = EraseOrder.parse((await api.checkin(queueEmpty: true))!);
    // Someone with the order-only login (or the server) sends a receipt first.
    final forged = await EraseReceipt.make(key: await Ed25519().newKeyPair(), account: order.account, device: order.device, orderId: order.orderId);
    await api.sendReceipt(order.orderId, forged.bytes);
    api.close();
    expect((await row(p.syncB, p.b, p.old)).eraseStatus, EraseStatus.badReceipt);
    await p.a.close();
    await p.b.close();
  });

  test('after it has sent what it holds, then erase: the order comes only once it is revoked', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final p = await twoPhones();
    await p.syncB.applyChoices(p.b, p.rs, {p.old: PhoneChoice.revokeAfterSending}, erase: {p.old});
    final l = p.outA.state!['listen'] as Map;
    final api = SyncApi(server!.url)..useUploadToken(l['account'] as String, l['token'] as String);
    expect(await api.checkin(queueEmpty: false), isNull, reason: 'still sending: no order yet');
    api.close();
    expect(await lockedCheckin(p.outA), 'erased', reason: 'its empty queue revoked it, and the order came');
    expect((await row(p.syncB, p.b, p.old)).eraseStatus, EraseStatus.confirmed);
    await p.a.close();
    await p.b.close();
  });

  test('a hostile server: an order made with another key, or for another phone, is ignored, and said inside the vault',
      () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final p = await twoPhones();
    final l = p.outA.state!['listen'] as Map;
    final account = l['account'] as String;
    // Revoked (by the owner), and the server slips in an order of its own.
    await p.syncB.applyChoices(p.b, p.rs, {p.old: PhoneChoice.revokeNow});
    final forged = await EraseOrder.make(key: await Ed25519().newKeyPair(), account: account, device: p.old, mode: OrderMode.now);
    final day = DateTime.now().add(const Duration(days: 30)).toUtc().toIso8601String().substring(0, 10);
    await sql('insert into orders (id, account_id, device_id, blob, mode, valid_until, created_at) values (?, ?, ?, ?, ?, ?, ?)',
        [forged.orderId, account, p.old, 'b64:${base64Encode(forged.bytes)}', 'now', '$day 00:00:00.000000', '2026-01-01 00:00:00.000000']);
    expect(await lockedCheckin(p.outA), 'ignored');
    expect(p.outA.state, isNotNull, reason: 'nothing was erased');
    // An order really made with the recovery code, for another phone.
    final other = (await p.syncB.devices(p.b)).firstWhere((d) => d.isThisPhone).id;
    final real = await EraseOrder.make(key: (await RecoveryKeys.fromSecret(p.rs)).signing, account: account, device: other, mode: OrderMode.now);
    await sql('update orders set cancelled_at = ? where device_id = ?', ['2026-01-01 00:00:00.000000', p.old]);
    await sql('insert into orders (id, account_id, device_id, blob, mode, valid_until, created_at) values (?, ?, ?, ?, ?, ?, ?)',
        [real.orderId, account, p.old, 'b64:${base64Encode(real.bytes)}', 'now', '$day 00:00:00.000000', '2026-01-02 00:00:00.000000']);
    expect(await lockedCheckin(p.outA), 'ignored');
    expect(p.outA.state, isNotNull);
    // The old phone's vault, next opened, says so.
    await p.syncA.claimQueue(p.a);
    expect(VaultSync.alarms(p.a).any((x) => x.kind == 'order-refused'), isTrue);
    await p.a.close();
    await p.b.close();
  });

  test('"cannot be erased remotely" on the old phone: the new phone sees that it cannot', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final p = await twoPhones(settings: const EraseSettings(notErasable: true));
    final r = await row(p.syncB, p.b, p.old);
    expect(r.erasable, isFalse);
    expect(r.receiptKey, isNull);
    expect(p.outA.state!['listen'], isNull, reason: 'it does not listen');
    await p.a.close();
    await p.b.close();
  });

  test('"cannot be erased remotely" turned on later: the key is withdrawn, the new phone sees it, the phone stops listening',
      () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final p = await twoPhones();
    expect((await row(p.syncB, p.b, p.old)).erasable, isTrue);
    await p.syncA.setEraseSettings(p.a, const EraseSettings(notErasable: true));
    await p.syncA.backupAll(p.a);
    var r = await row(p.syncB, p.b, p.old);
    expect(r.erasable, isFalse, reason: 'its latest receipt-key record is empty');
    expect(r.receiptKey, isNull);
    expect(p.outA.state!['listen'], isNull, reason: 'it no longer listens');
    expect(eraseDetail(r), 'cannot be erased remotely');
    // Turned off again: the key is back.
    await p.syncA.setEraseSettings(p.a, const EraseSettings());
    await p.syncA.backupAll(p.a);
    r = await row(p.syncB, p.b, p.old);
    expect(r.erasable, isTrue);
    expect(p.outA.state!['listen'], isNotNull);
    await p.a.close();
    await p.b.close();
  });

  test('the old phone opened online after the order: it checks in for it at once', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final p = await twoPhones();
    await p.syncB.applyChoices(p.b, p.rs, {p.old: PhoneChoice.revokeNow}, erase: {p.old});
    // Its vault is opened again (a new unlock), with nothing new to send.
    await p.a.close();
    final a = (await VaultContainer(fileA, crypto).unlockWithPin(pb('482913')))!;
    await expectLater(p.syncA.backupAll(a), throwsA(isA<PhoneRefusedException>()));
    expect(p.outA.checkins, 1, reason: 'the queue was asked to check in now (natively, the order is carried out then)');
    await a.close();
    await p.b.close();
  });

  test('another phone of the account is told inside its vault that an erase was ordered', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final p = await twoPhones();
    final c = await vault();
    final syncC = VaultSync(outbox: MemoryOutbox(), retry: fast);
    await syncC.recoverInto(c, server: server!.url.toString(), recoverySecret: p.rs);
    await p.syncB.applyChoices(p.b, p.rs, {p.old: PhoneChoice.revokeNow}, erase: {p.old});
    await c.upsertItem(note('c1'));
    await syncC.backupAll(c);
    expect(VaultSync.alarms(c).where((x) => x.kind == 'erase-ordered').single.count, 1);
    await c.upsertItem(note('c2'));
    await syncC.backupAll(c);
    expect(VaultSync.alarms(c).where((x) => x.kind == 'erase-ordered').single.count, 1, reason: 'once per order');
    await p.a.close();
    await p.b.close();
    await c.close();
  });

  test('the phone that made the order is not warned about it; a third phone is, once', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final p = await twoPhones();
    final c = await vault();
    final syncC = VaultSync(outbox: MemoryOutbox(), retry: fast);
    await syncC.recoverInto(c, server: server!.url.toString(), recoverySecret: p.rs);
    await p.syncB.applyChoices(p.b, p.rs, {p.old: PhoneChoice.revokeNow}, erase: {p.old});
    // The ordering phone's next backups, in this unlock and the next one.
    await p.b.upsertItem(note('b1'));
    await p.syncB.backupAll(p.b);
    await p.b.upsertItem(note('b2'));
    await VaultSync(outbox: MemoryOutbox(), retry: fast).backupAll(p.b);
    expect(VaultSync.alarms(p.b).where((x) => x.kind == 'erase-ordered'), isEmpty, reason: 'it made the order');
    await c.upsertItem(note('c1'));
    await syncC.backupAll(c);
    expect(VaultSync.alarms(c).where((x) => x.kind == 'erase-ordered').single.count, 1);
    await p.a.close();
    await p.b.close();
    await c.close();
  });

  test('a server older than Stage 4d: the erase is refused before anything changes, and the phone says why', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final front = await OldServerFront.start(server!.url);
    try {
      final outA = MemoryOutbox();
      final syncA = VaultSync(outbox: outA, retry: fast);
      final a = await vault();
      final rs = VaultSync.newRecoverySecret();
      await syncA.connect(a, server: front.url.toString(), recoverySecret: rs);
      await syncA.backupAll(a);
      final b = await vault();
      final syncB = VaultSync(outbox: MemoryOutbox(), retry: fast);
      await syncB.recoverInto(b, server: front.url.toString(), recoverySecret: rs);
      final old = (await syncB.devices(b)).firstWhere((d) => !d.isThisPhone);
      expect(old.erasable, isFalse);
      await expectLater(syncB.applyChoices(b, rs, {old.id: PhoneChoice.revokeNow}, erase: {old.id}), throwsA(isA<EraseUnsupported>()));
      expect((await syncB.devices(b)).firstWhere((d) => d.id == old.id).revoked, isNull, reason: 'nothing changed');
      await a.close();
      await b.close();
    } finally {
      await front.stop();
    }
  });
}
