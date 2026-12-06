// Stage 4d: what happens to the other phone after a restore (keep, revoke
// now, revoke after it has sent what it holds), with real vault containers
// and the real sync server (python + uvicorn, started here).
//
// Needs `pip install -r server/requirements.txt`. Skipped if the server
// can't be started.
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/auto_backup.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/vault/crypto_primitives.dart';
import 'package:gesture_unlock/vault/platform_keys.dart';
import 'package:gesture_unlock/vault/vault_container.dart';
import 'package:sync_core/sync_core.dart';
import 'support/pins.dart';
import 'support/real_server.dart';

Uint8List noise(int n, int seed) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

VaultItem note(String id, String text) => VaultItem(
      id: id,
      title: id,
      category: VaultCategory.note,
      mimeType: 'text/plain',
      fileSizeBytes: 0,
      createdAt: DateTime(2026, 12, 1),
      updatedAt: DateTime(2026, 12, 1),
      content: text,
    );

/// An [ApiException] of [status].
Matcher status(int status) => isA<ApiException>().having((e) => e.status, 'status', status);

void main() {
  late Directory tmp;
  late VaultCrypto crypto;
  RealServer? server;
  const fast = RetryPolicy(maxAttempts: 2, initialBackoff: Duration(milliseconds: 10), maxBackoff: Duration(milliseconds: 20));

  setUpAll(() async => server = await RealServer.start());
  tearDownAll(() async => server?.stop());

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('revoke_choices');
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

  /// The old phone: a vault backed up to [url], its locked queue armed, and
  /// one note saved while offline, waiting in that queue.
  Future<({VaultSession s, VaultSync sync, MemoryOutbox outbox, Uint8List rs, String account})> oldPhone(Uri url) async {
    final outbox = MemoryOutbox();
    final sync = VaultSync(outbox: outbox, retry: fast);
    final s = await vault();
    final rs = VaultSync.newRecoverySecret();
    await sync.connect(s, server: url.toString(), recoverySecret: rs);
    await s.upsertItem(note('first', 'sent at once'));
    await sync.backupAll(s);
    expect(await sync.queueStatus(s), isNotNull, reason: 'armed by the first backup');
    final real = Map<String, dynamic>.from(s.extras['sync.config'] as Map);
    await s.upsertItem(note('offline', 'saved with no signal'));
    await s.putExtra('sync.config', {...real, 'server': 'http://127.0.0.1:1'});
    expect((await sync.backupAll(s)).queued, 1);
    await s.putExtra('sync.config', real);
    return (s: s, sync: sync, outbox: outbox, rs: rs, account: sync.status(s).account!);
  }

  /// The old phone's locked job, with the upload-only login it holds.
  Future<int> lockedJob(Uri url, MemoryOutbox outbox, String account) async {
    final token = outbox.state?['token'] as String?;
    final api = SyncApi(url)..useUploadToken(account, token ?? 'none');
    try {
      return await outbox.deliver(api);
    } finally {
      api.close();
    }
  }

  test('revoke after it has sent what it holds: cut off at once, its queue still arrives, then it is revoked and goes quiet',
      () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final url = server!.url;
    final old = await oldPhone(url);

    // The new phone restores and sees the old one, active, with the day it
    // last sent something.
    final sync = VaultSync(outbox: MemoryOutbox(), retry: fast);
    final b = await vault();
    expect((await sync.recoverInto(b, server: url.toString(), recoverySecret: old.rs)).restored, 1,
        reason: 'the offline note is still only in the old phone\'s queue');
    final others = (await sync.devices(b)).where((d) => !d.isThisPhone).toList();
    expect(others, hasLength(1));
    final other = others.single;
    expect(other.isActive, isTrue);
    expect(other.canRestrict, isTrue);
    expect(other.lastSent, isNotNull);

    // A wrong code changes nothing.
    await expectLater(sync.applyChoices(b, VaultSync.newRecoverySecret(), {other.id: PhoneChoice.revokeAfterSending}),
        throwsA(isA<SyncSetupException>()));
    expect((await sync.devices(b)).firstWhere((d) => d.id == other.id).isActive, isTrue);

    await sync.applyChoices(b, old.rs, {other.id: PhoneChoice.revokeAfterSending});
    final row = (await sync.devices(b)).firstWhere((d) => d.id == other.id);
    expect(row.restricted, isTrue);
    expect(row.revoked, isNull);
    expect(row.revokeBy, isNotNull);
    expect(row.revokeBy!.isAfter(DateTime.now().add(const Duration(days: 6))), isTrue,
        reason: 'until its upload login expires (renewed at its last backup)');

    // The old phone, opened online: refused at once, told why, inside the
    // vault, once; nothing goes into its queue.
    final queued = old.outbox.queue.length;
    expect(queued, greaterThan(0));
    await old.s.upsertItem(note('after', 'written after the choice'));
    await expectLater(old.sync.backupAll(old.s), throwsA(isA<PhoneRefusedException>().having((e) => e.restricted, 'restricted', true)));
    await expectLater(old.sync.backupAll(old.s), throwsA(isA<PhoneRefusedException>()));
    expect(VaultSync.alarms(old.s).where((a) => a.kind == 'restricted').single.count, 1);
    expect(old.outbox.queue, hasLength(queued), reason: 'its queue is kept for the locked sender; nothing is added');

    // Locked, its queue still sends; once empty it says so, is revoked,
    // and stops for good.
    expect(await lockedJob(url, old.outbox, old.account), queued);
    expect(old.outbox.state!['refused'], 'revoked');
    expect(old.outbox.state!['token'], isNull);
    final gone = (await sync.devices(b)).firstWhere((d) => d.id == other.id);
    expect(gone.revoked, isNotNull);
    expect(gone.restricted, isFalse);
    expect(await lockedJob(url, old.outbox, old.account), 0, reason: 'nothing more is sent');

    // What it sent while restricted reached the backup.
    expect((await sync.restoreMissing(b)).restored, 1);
    expect(b.entryById('offline')!.item.content, 'saved with no signal');
    expect(b.entryById('after'), isNull);

    // Its next unlock says it is revoked, once; opened online it is refused.
    await old.sync.claimQueue(old.s);
    await old.sync.claimQueue(old.s);
    expect(VaultSync.alarms(old.s).where((a) => a.kind == 'revoked').single.count, 1);
    await expectLater(old.sync.backupAll(old.s), throwsA(isA<PhoneRefusedException>().having((e) => e.restricted, 'restricted', false)));
    await old.s.close();
    await b.close();
  });

  test('revoke now: its queue is refused at the first try, and the phone stops for good', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final url = server!.url;
    final old = await oldPhone(url);
    final sync = VaultSync(outbox: MemoryOutbox(), retry: fast);
    final b = await vault();
    await sync.recoverInto(b, server: url.toString(), recoverySecret: old.rs);
    final other = (await sync.devices(b)).firstWhere((d) => !d.isThisPhone);
    await sync.applyChoices(b, old.rs, {other.id: PhoneChoice.revokeNow});
    expect((await sync.devices(b)).firstWhere((d) => d.id == other.id).revoked, isNotNull);

    expect(await lockedJob(url, old.outbox, old.account), 0);
    expect(old.outbox.queue, isEmpty, reason: 'shredded: it can never be sent');
    expect(old.outbox.state!['refused'], 'revoked');
    await expectLater(old.sync.backupAll(old.s), throwsA(isA<PhoneRefusedException>()));
    expect((await sync.restoreMissing(b)).restored, 0, reason: 'what it still held never arrived');
    await old.s.close();
    await b.close();
  });

  test('keep: nothing changes', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final url = server!.url;
    final old = await oldPhone(url);
    final sync = VaultSync(outbox: MemoryOutbox(), retry: fast);
    final b = await vault();
    await sync.recoverInto(b, server: url.toString(), recoverySecret: old.rs);
    final other = (await sync.devices(b)).firstWhere((d) => !d.isThisPhone);
    await sync.applyChoices(b, old.rs, {other.id: PhoneChoice.keep});
    expect((await sync.devices(b)).firstWhere((d) => d.id == other.id).isActive, isTrue);
    final queued = old.outbox.queue.length;
    expect(await lockedJob(url, old.outbox, old.account), queued);
    expect(old.outbox.state!['refused'], isNull);
    await old.s.upsertItem(note('more', 'still backing up'));
    expect((await old.sync.backupAll(old.s)).uploaded, greaterThan(0));
    await old.s.close();
    await b.close();
  });

  test('revoke after sending: revoked at the deadline (its upload login expiring) when its queue never reports', () async {
    final short = await RealServer.start(env: {'SYNC_UPLOAD_TOKEN_TTL': '6'});
    if (short == null) return markTestSkipped('python sync server not available');
    try {
      final url = short.url;
      final old = await oldPhone(url);
      final sync = VaultSync(outbox: MemoryOutbox(), retry: fast);
      final b = await vault();
      await sync.recoverInto(b, server: url.toString(), recoverySecret: old.rs);
      final other = (await sync.devices(b)).firstWhere((d) => !d.isThisPhone);
      await sync.applyChoices(b, old.rs, {other.id: PhoneChoice.revokeAfterSending});
      expect((await sync.devices(b)).firstWhere((d) => d.id == other.id).restricted, isTrue);
      await Future<void>.delayed(const Duration(seconds: 7));
      final row = (await sync.devices(b)).firstWhere((d) => d.id == other.id);
      expect(row.revoked, isNotNull);
      expect(row.restricted, isFalse);
      await old.s.close();
      await b.close();
    } finally {
      await short.stop();
    }
  });

  test('a server older than Stage 4d: only "revoke now" is offered, and "after sending" changes nothing', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final front = await OldServerFront.start(server!.url);
    try {
      final old = await oldPhone(front.url);
      final sync = VaultSync(outbox: MemoryOutbox(), retry: fast);
      final b = await vault();
      await sync.recoverInto(b, server: front.url.toString(), recoverySecret: old.rs);
      final other = (await sync.devices(b)).firstWhere((d) => !d.isThisPhone);
      expect(other.canRestrict, isFalse);
      await expectLater(sync.applyChoices(b, old.rs, {other.id: PhoneChoice.revokeAfterSending}),
          throwsA(isA<RestrictUnsupported>()));
      expect((await sync.devices(b)).firstWhere((d) => d.id == other.id).isActive, isTrue);
      await sync.applyChoices(b, old.rs, {other.id: PhoneChoice.revokeNow});
      expect((await sync.devices(b)).firstWhere((d) => d.id == other.id).revoked, isNotNull);
      await old.s.close();
      await b.close();
    } finally {
      await front.stop();
    }
  });

  test('a revoked phone, opened: automatic backup tries once, says why, and stops until the next unlock', () async {
    if (server == null) return markTestSkipped('python sync server not available');
    final vaults = VaultService(crypto: crypto, storageDir: () async => Directory('${tmp.path}/auto'));
    final sync = CountingSync();
    final auto = AutoBackup(
      vaults: vaults,
      sync: sync,
      afterChange: const Duration(milliseconds: 200),
      afterChangeQueued: const Duration(milliseconds: 200),
      afterUnlock: const Duration(milliseconds: 200),
    );
    var s = await vaults.create(pin: pb('482913'), initialChunks: 64);
    final rs = VaultSync.newRecoverySecret();
    await sync.connect(s, server: server!.url.toString(), recoverySecret: rs);
    final id = Map<String, dynamic>.from((s.extras['sync.config'] as Map)['identity'] as Map);
    final device = id['device'] as String;
    final account = id['account'] as String;
    await vaults.lock();
    // Revoked with the code, elsewhere.
    final api = SyncApi(server!.url);
    await revokeDevices(api, account, rs, [device]);
    api.close();

    s = (await vaults.unlockWithPin(pb('482913')))!;
    for (var i = 0; i < 100 && auto.state.value.lastError == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(auto.state.value.lastError, BackupAlarm.revokedMessage);
    expect(auto.state.value.nextAttempt, isNull, reason: 'no retry is planned');
    final runs = sync.runs;
    await s.upsertItem(note('later', 'a change after the refusal'));
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(sync.runs, runs, reason: 'a change does not start another try');
    // The next unlock tries again (once).
    await vaults.lock();
    s = (await vaults.unlockWithPin(pb('482913')))!;
    for (var i = 0; i < 100 && sync.runs == runs; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(sync.runs, runs + 1);
    await vaults.lock();
    auto.dispose();
  });
}

/// Counts the backups automatic backup starts.
class CountingSync extends VaultSync {
  int runs = 0;
  CountingSync() : super(outbox: MemoryOutbox());

  @override
  Future<BackupSummary> backupAll(
    VaultSession session, {
    void Function(int done, int total, String title)? onProgress,
    bool offline = false,
    bool holdForWifi = true,
  }) {
    runs++;
    return super.backupAll(session, onProgress: onProgress, offline: offline, holdForWifi: holdForWifi);
  }
}
