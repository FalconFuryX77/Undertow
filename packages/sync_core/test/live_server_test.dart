// Against a running server (the Docker stack, PostgreSQL): set SYNC_LIVE,
// e.g. SYNC_LIVE=http://127.0.0.1:8080 dart test test/live_server_test.dart
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show Ed25519, Sha256;
import 'package:http/io_client.dart';
import 'package:sync_core/sync_core.dart';
import 'package:test/test.dart';

/// SYNC_LIVE_CA: a CA certificate to trust (e.g. Caddy's local CA when
/// testing docker-compose.public.yml on localhost).
SyncApi _api(String url) {
  final ca = Platform.environment['SYNC_LIVE_CA'];
  if (ca == null) return SyncApi(Uri.parse(url));
  final ctx = SecurityContext(withTrustedRoots: false)..setTrustedCertificates(ca);
  return SyncApi(Uri.parse(url), client: IOClient(HttpClient(context: ctx)));
}

void main() {
  final live = Platform.environment['SYNC_LIVE'];
  test('lookup, devices, revoke and closing an account on a live server', () async {
    final api = _api(live!);
    final (id, rs) = await createAccount(api, invite: Platform.environment['SYNC_INVITE']);
    expect(await findAccounts(api, rs), [id.account]);
    final id2 = await recoverAccess(api, id.account, rs);
    await revokeDevices(api, id.account, rs, [id2.device]);
    final a = _api(live);
    await useIdentity(a, id);
    final devices = {for (final d in await a.devices()) d.id: d.revoked};
    expect(devices[id2.device], isNotNull);
    final engine = await SyncEngine.create(api: a, keys: await id.keys(), journal: MemoryJournalStore());
    await engine.backupSource(MemorySyncSource(Uint8List.fromList([1, 2, 3])), fileId: 'f', meta: {'title': 'f'});
    expect(await engine.liveFiles(), hasLength(1));
    await closeAccount(api, id.account, rs);
    expect(await findAccounts(api, rs), isEmpty);
    api.close();
    a.close();
  }, skip: live == null ? 'set SYNC_LIVE to a server URL' : null);

  test('Stage 4d: revoke after it has sent what it holds, on a live server', () async {
    final api = _api(live!);
    final (newPhone, rs) = await createAccount(api, invite: Platform.environment['SYNC_INVITE']);
    final old = await recoverAccess(api, newPhone.account, rs);
    // The old phone, with its vault open once: a full login and an
    // upload-only login for its locked queue.
    final oldFull = _api(live);
    await useIdentity(oldFull, old);
    final up = await oldFull.uploadToken();
    final oldLocked = _api(live)..useUploadToken(old.account, up.token);

    final r = await restrictDevices(api, newPhone.account, rs, [old.device]);
    expect(r[old.device]!.state, 'restricted');
    expect(r[old.device]!.revokeBy, isNotNull);
    // No full login any more: refused, and said why.
    final again = _api(live);
    await useIdentity(again, old);
    await expectLater(
      again.devices(),
      throwsA(isA<ApiException>().having((e) => e.status, 'status', 403).having((e) => e.body, 'body', contains('restricted'))),
    );
    // The locked queue still sends.
    final piece = Uint8List.fromList(List.generate(64, (i) => i));
    final id = hex(await sha256Of(piece));
    expect((await oldLocked.putPiece(id, piece)).created, isTrue);
    // The new phone sees it restricted, with its deadline.
    final mine = _api(live);
    await useIdentity(mine, newPhone);
    var row = (await mine.devices()).firstWhere((d) => d.id == old.device);
    expect(row.state, 'restricted');
    expect(row.revoked, isNull);
    // Its queue says it is empty: revoked now, and told so.
    await expectLater(oldLocked.checkin(queueEmpty: true), throwsA(isA<ApiException>().having((e) => e.status, 'status', 410)));
    row = (await mine.devices()).firstWhere((d) => d.id == old.device);
    expect(row.state, 'revoked');
    expect(row.revoked, isNotNull);
    await expectLater(oldLocked.putPiece(id, piece), throwsA(isA<ApiException>().having((e) => e.status, 'status', 410)));
    // Revoked now (DELETE) on another phone: its login is answered 410 too.
    final third = await recoverAccess(api, newPhone.account, rs);
    await revokeDevices(api, newPhone.account, rs, [third.device]);
    final t = _api(live);
    await useIdentity(t, third);
    await expectLater(t.devices(), throwsA(isA<ApiException>().having((e) => e.status, 'status', 410)));
    await closeAccount(api, newPhone.account, rs);
    for (final a in [api, oldFull, oldLocked, again, mine, t]) {
      a.close();
    }
  }, skip: live == null ? 'set SYNC_LIVE to a server URL' : null);

  test('Stage 4d: an erase order, its check-in, its receipt, on a live server', () async {
    final api = _api(live!);
    final (newPhone, rs) = await createAccount(api, invite: Platform.environment['SYNC_INVITE']);
    final old = await recoverAccess(api, newPhone.account, rs);
    final oldFull = _api(live);
    await useIdentity(oldFull, old);
    final listen = await oldFull.orderToken(days: 90);
    final oldLocked = _api(live)..useUploadToken(old.account, listen.token);
    expect(await oldLocked.checkin(queueEmpty: true), isNull, reason: 'no order yet');

    // A forged order (another key) is refused by the server.
    final forged = await EraseOrder.make(key: await Ed25519().newKeyPair(), account: old.account, device: old.device, mode: OrderMode.now);
    final rk = await RecoveryKeys.fromSecret(rs);
    final idx = await recoverySlot(api, newPhone.account, rk);
    await expectLater(api.sendOrder(old.account, rk.signing, old.device, forged.bytes, keyIndex: idx),
        throwsA(isA<ApiException>().having((e) => e.status, 'status', 400)));

    final order = await orderDevice(api, newPhone.account, rs, old.device, mode: OrderMode.now);
    final got = await oldLocked.checkin(queueEmpty: true);
    expect(got, order.bytes);
    final parsed = EraseOrder.parse(got!);
    expect(await parsed.verify(recoveryPublicKey: await recoveryPublicKey(rs), account: old.account, device: old.device), isTrue);

    final (seed, pub) = await ReceiptKey.generate();
    final receipt = await EraseReceipt.make(
        key: await Ed25519().newKeyPairFromSeed(seed), account: old.account, device: old.device, orderId: order.orderId);
    await oldLocked.sendReceipt(order.orderId, receipt.bytes);
    final mine = _api(live);
    await useIdentity(mine, newPhone);
    final row = (await mine.devices()).firstWhere((d) => d.id == old.device);
    expect(row.state, 'revoked');
    expect(row.order!.delivered, isNotNull);
    expect(await EraseReceipt.parse(row.order!.receipt!).verify(
        receiptPublicKey: pub, account: old.account, device: old.device, orderId: order.orderId), isTrue);
    await closeAccount(api, newPhone.account, rs);
    for (final a in [api, oldFull, oldLocked, mine]) {
      a.close();
    }
  }, skip: live == null ? 'set SYNC_LIVE to a server URL' : null);
}


Future<List<int>> sha256Of(List<int> data) async => (await Sha256().hash(data)).bytes;