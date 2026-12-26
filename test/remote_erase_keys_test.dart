// Stage 4d part 2, step 1: what the old phone needs to be erasable, set up
// while its vault is open: the recovery public key (only from a code the
// phone holds and the server accepted), the receipt key (its public half in
// the backup log), the order-only login, the phone's settings, all handed
// to the locked queue when it is armed. Real vault containers and the real
// sync server (python + uvicorn, started here).
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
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
      category: ItemKind.note,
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
    tmp = await Directory.systemTemp.createTemp('remote_erase_keys');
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

  Future<void> dropKey(VaultSession s) async {
    final cfg = Map<String, dynamic>.from(s.extras['sync.config'] as Map)..remove('rpk');
    await s.putExtra('sync.config', cfg);
  }

  test('the recovery public key: kept at connect and restore, from the code in hand', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final sync = VaultSync(outbox: MemoryOutbox(), retry: fast);
    final a = await vault();
    final rs = VaultSync.newRecoverySecret();
    await sync.connect(a, server: server!.url.toString(), recoverySecret: rs);
    final pub = await recoveryPublicKey(rs);
    expect(VaultSync.recoveryPublicKeyOf(a), pub);
    expect(VaultSync.erasable(a), isTrue);
    expect(VaultSync.recoveryKeyPromptDue(a), isFalse);
    final b = await vault();
    await sync.recoverInto(b, server: server!.url.toString(), recoverySecret: rs);
    expect(VaultSync.recoveryPublicKeyOf(b), pub);
    await a.close();
    await b.close();
  });

  test('a vault set up before: asked once; a wrong code keeps nothing; the right one, checked by the server, is kept',
      () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final sync = VaultSync(outbox: MemoryOutbox(), retry: fast);
    final a = await vault();
    final rs = VaultSync.newRecoverySecret();
    await sync.connect(a, server: server!.url.toString(), recoverySecret: rs);
    await dropKey(a);
    expect(VaultSync.erasable(a), isFalse);
    expect(VaultSync.recoveryKeyPromptDue(a), isTrue);
    await expectLater(sync.captureRecoveryKey(a, VaultSync.newRecoverySecret()), throwsA(isA<SyncSetupException>()));
    expect(VaultSync.recoveryPublicKeyOf(a), isNull, reason: 'a code the server refused is not kept');
    await sync.captureRecoveryKey(a, rs);
    expect(VaultSync.recoveryPublicKeyOf(a), await recoveryPublicKey(rs));
    expect(VaultSync.recoveryKeyPromptDue(a), isFalse);
    // Put away instead: not asked again.
    await dropKey(a);
    await sync.recoveryKeyPromptSeen(a);
    expect(VaultSync.recoveryKeyPromptDue(a), isFalse);
    await a.close();
  });

  test('any code prompt the server accepts keeps the key too (here: revoking another phone)', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final sync = VaultSync(outbox: MemoryOutbox(), retry: fast);
    final a = await vault();
    final rs = VaultSync.newRecoverySecret();
    await sync.connect(a, server: server!.url.toString(), recoverySecret: rs);
    final other = await recoverAccess(SyncApi(server!.url), sync.status(a).account!, rs);
    await dropKey(a);
    await sync.applyChoices(a, rs, {other.device: PhoneChoice.revokeNow});
    expect(VaultSync.recoveryPublicKeyOf(a), await recoveryPublicKey(rs));
    await a.close();
  });

  test('arming hands the listener to the locked queue; the receipt key is in the log for the other phones', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final outbox = MemoryOutbox();
    final sync = VaultSync(outbox: outbox, retry: fast);
    final a = await vault();
    final rs = VaultSync.newRecoverySecret();
    await sync.connect(a, server: server!.url.toString(), recoverySecret: rs);
    await a.upsertItem(note('n1'));
    await sync.backupAll(a);
    final listen = Map<String, Object?>.from(outbox.state!['listen'] as Map);
    final cfg = Map<String, dynamic>.from((a.extras['sync.config'] as Map)['identity'] as Map);
    expect(listen['account'], cfg['account']);
    expect(listen['device'], cfg['device']);
    expect(base64Decode(listen['rpk'] as String), await recoveryPublicKey(rs), reason: 'the key of the code this phone held');
    expect(listen['checkinMinutes'], 60, reason: 'hourly by default');
    expect(listen['retryHours'], 30 * 24, reason: '30 days by default');
    expect((await outbox.status()).listening, isTrue);
    // The order-only login works for a check-in, and nothing else.
    final api = SyncApi(server!.url)..useUploadToken(cfg['account'] as String, listen['token'] as String);
    expect(await api.checkin(queueEmpty: true), isNull);
    await expectLater(api.putPiece('0' * 64, Uint8List(1)), throwsA(isA<ApiException>().having((e) => e.status, 'status', 403)));
    api.close();
    // Another phone of the account reads this phone's receipt key from the log.
    final b = await vault();
    final syncB = VaultSync(outbox: MemoryOutbox(), retry: fast);
    await syncB.recoverInto(b, server: server!.url.toString(), recoverySecret: rs);
    final engineApi = SyncApi(server!.url);
    final idB = SyncIdentity.fromJson(Map<String, dynamic>.from((b.extras['sync.config'] as Map)['identity'] as Map));
    await useIdentity(engineApi, idB);
    final engine = await SyncEngine.create(api: engineApi, keys: await idB.keys(), journal: MemoryJournalStore());
    final keys = await engine.receiptKeys();
    final seed = base64Decode(listen['seed'] as String);
    expect(keys[cfg['device']], await ReceiptKey.publicKeyOf(seed));
    engineApi.close();
    await a.close();
    await b.close();
  });

  test('"cannot be erased remotely": no listener, no key published; turned back on, both at the next backup', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final outbox = MemoryOutbox();
    final sync = VaultSync(outbox: outbox, retry: fast);
    final a = await vault();
    final rs = VaultSync.newRecoverySecret();
    await sync.connect(a, server: server!.url.toString(), recoverySecret: rs);
    await sync.setEraseSettings(a, const EraseSettings(notErasable: true));
    await sync.backupAll(a);
    expect(outbox.state!['listen'], isNull);
    expect(a.extras['sync.receipt'], isNull, reason: 'no receipt key made or published');
    await sync.setEraseSettings(a, const EraseSettings(checkinHours: 3, retryHours: 12, listenDays: 30));
    await sync.backupAll(a);
    final listen = Map<String, Object?>.from(outbox.state!['listen'] as Map);
    expect(listen['checkinMinutes'], 180);
    expect(listen['retryHours'], 12);
    // Changed while it listens (its login still fresh): armed again.
    await sync.setEraseSettings(a, const EraseSettings(checkinHours: 6, retryHours: 1, listenDays: 30));
    await sync.backupAll(a);
    expect((outbox.state!['listen'] as Map)['checkinMinutes'], 360);
    expect((outbox.state!['listen'] as Map)['retryHours'], 1, reason: 'the shortest window reaches the phone as it is');
    await a.close();
  });

  test('locked upload off: the queue still listens, with no upload login', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final outbox = MemoryOutbox();
    final sync = VaultSync(outbox: outbox, retry: fast);
    final a = await vault();
    await sync.connect(a, server: server!.url.toString(), recoverySecret: VaultSync.newRecoverySecret());
    await sync.setLockedUpload(a, false);
    await sync.backupAll(a);
    expect(outbox.state!['listen'], isNotNull);
    expect(outbox.state!['token'], '', reason: 'nothing that can upload');
    await a.close();
  });

  test('opening another vault (a decoy) removes the listener; its own vault arms it again', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final outbox = MemoryOutbox();
    final sync = VaultSync(outbox: outbox, retry: fast);
    final a = await vault();
    await sync.connect(a, server: server!.url.toString(), recoverySecret: VaultSync.newRecoverySecret());
    await sync.backupAll(a);
    expect((await outbox.status()).listening, isTrue);
    final decoy = await vault(); // stands for the decoy: another vault, no queue of its own
    await sync.claimQueue(decoy);
    expect((await outbox.status()).listening, isFalse);
    expect(outbox.state, isNull);
    await sync.claimQueue(a);
    await sync.backupAll(a);
    expect((await outbox.status()).listening, isTrue);
    await a.close();
    await decoy.close();
  });

  test('a server older than Stage 4d: no listener, and backup goes on', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final front = await OldServerFront.start(server!.url);
    try {
      final outbox = MemoryOutbox();
      final sync = VaultSync(outbox: outbox, retry: fast);
      final a = await vault();
      await sync.connect(a, server: front.url.toString(), recoverySecret: VaultSync.newRecoverySecret());
      await a.upsertItem(note('n'));
      expect((await sync.backupAll(a)).uploaded, greaterThan(0));
      expect(outbox.state!['listen'], isNull);
      expect(outbox.state!['token'], isNotEmpty, reason: 'uploading while locked is unaffected');
      await a.close();
    } finally {
      await front.stop();
    }
  });

  test('settings: only the offered check-in intervals, never under an hour; bounded windows', () {
    expect(EraseSettings.fromJson({'checkin': 0}).checkinHours, 1);
    expect(EraseSettings.fromJson({'checkin': 5}).checkinHours, 1);
    expect(EraseSettings.fromJson({'checkin': 24}).checkinHours, 24);
    expect(EraseSettings.fromJson({'retry': 0}).retryHours, 1);
    expect(EraseSettings.fromJson({'listen': 99999}).listenDays, 3650);
    expect(EraseSettings.fromJson(null).toJson(), const EraseSettings().toJson());
    expect(const EraseSettings().notErasable, isFalse, reason: 'erasable by default');
    expect(const EraseSettings().notify, isFalse, reason: 'no Android notification by default');
  });
}
