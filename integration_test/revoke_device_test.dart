// Stage 4d on a device: a new phone restores through the real first-run UI
// and, before the vault opens, is asked about the other phone of the
// backup (nothing chosen beforehand); it chooses "revoke after it has sent
// what it holds". The old phone (a vault in a temp folder, its locked
// queue in memory) is then refused a full login at once, its queue still
// arrives, its report of an empty queue gets it revoked, and it is refused
// for good.
//
// Needs a sync server the phone can reach: tool/revoke_test.sh starts one.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/main.dart' as app;
import 'package:gesture_unlock/models/vault_item.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sync_core/sync_core.dart';
import 'support/pins.dart';

const syncServer = String.fromEnvironment('SYNC_SERVER');

void say(String s) {
  // ignore: avoid_print
  print('[revoke] $s');
}

VaultItem note(String id, String title, String text) {
  final now = DateTime.now();
  return VaultItem(
    id: id,
    title: title,
    category: VaultCategory.note,
    mimeType: 'text/plain',
    fileSizeBytes: 0,
    createdAt: now,
    updatedAt: now,
    content: text,
  );
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('restore, then the other phone: revoke after it has sent what it holds', (t) async {
    if (syncServer.isEmpty) return markTestSkipped('set SYNC_SERVER');
    expect(await VaultService().isSetUp(), isFalse, reason: 'not a first run: the app already holds a vault');

    // The old phone: backed up, its locked queue armed (in memory), and a
    // note saved with no signal waiting in that queue.
    final tmp = await Directory('${(await getTemporaryDirectory()).path}/oldphone_${DateTime.now().microsecondsSinceEpoch}')
        .create();
    final old = VaultService(storageDir: () async => tmp);
    final s = await old.create(pin: pb('old-phone-pin'), initialChunks: 256);
    final outbox = MemoryOutbox();
    final oldSync = VaultSync(outbox: outbox);
    final rs = VaultSync.newRecoverySecret();
    final code = await oldSync.connect(s, server: syncServer, recoverySecret: rs);
    await s.upsertItem(note('note-1', 'Contacts', 'Driver: ask for Sami'));
    await oldSync.backupAll(s);
    final real = Map<String, dynamic>.from(s.extras['sync.config'] as Map);
    await s.upsertItem(note('note-2', 'Offline', 'saved with no signal'));
    await s.putExtra('sync.config', {...real, 'server': 'http://127.0.0.1:1'});
    expect((await oldSync.backupAll(s)).queued, 1);
    await s.putExtra('sync.config', real);
    final account = (real['identity'] as Map)['account'] as String;
    say('old phone backed up, one note queued');

    // The new phone: the app, from scratch.
    app.main();
    Future<void> waitFor(Finder f, {int seconds = 60}) async {
      final end = DateTime.now().add(Duration(seconds: seconds));
      while (f.evaluate().isEmpty) {
        if (DateTime.now().isAfter(end)) {
          final onScreen = find
              .byType(Text)
              .evaluate()
              .map((e) => (e.widget as Text).data ?? (e.widget as Text).textSpan?.toPlainText())
              .whereType<String>()
              .where((s) => s.trim().isNotEmpty)
              .toSet()
              .join(' | ');
          fail('Timed out waiting for $f. On screen: $onScreen');
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
        await t.pump();
      }
    }

    Future<void> tap(Finder f) async {
      await waitFor(f);
      final end = DateTime.now().add(const Duration(seconds: 20));
      while (true) {
        await t.ensureVisible(f);
        for (var i = 0; i < 4; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await t.pump();
        }
        if (f.hitTestable().evaluate().isNotEmpty) break;
        if (DateTime.now().isAfter(end)) fail('$f never became tappable');
      }
      await t.tap(f);
      await t.pump();
    }

    await tap(find.byKey(const Key('setup-restore-toggle')));
    await waitFor(find.byKey(const Key('restore-server')));
    await t.enterText(find.byKey(const Key('restore-server')), syncServer);
    await t.enterText(find.byKey(const Key('restore-code')), code.toUpperCase());
    await tap(find.byKey(const Key('setup-pin')));
    await typePin(t, 'new-phone-pin');
    await tap(find.byKey(const Key('setup-submit'))); // Next
    await typePin(t, 'new-phone-pin');
    await tap(find.byKey(const Key('setup-submit'))); // Restore vault

    // Before the vault opens: the other phone, with its days, nothing chosen.
    await waitFor(find.byKey(const Key('phones-apply')), seconds: 120);
    final day = DateTime.now().toUtc();
    final today = '${day.year}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';
    expect(find.textContaining('last sent something on $today'), findsOneWidget);
    expect(find.byIcon(Icons.radio_button_checked), findsNothing);
    expect(find.textContaining('stay fully active'), findsOneWidget);
    expect(find.textContaining('it can no longer fetch their full size'), findsOneWidget);
    expect(t.widget<TextButton>(find.byKey(const Key('phones-apply'))).onPressed, isNull);
    say('asked about the other phone, nothing chosen');
    final after = find.byWidgetPredicate((w) => w.key is ValueKey<String> && (w.key as ValueKey<String>).value.endsWith('-revokeAfterSending'));
    await tap(after);
    await tap(find.byKey(const Key('phones-apply')));

    // The vault opens with what the old phone had sent.
    await waitFor(find.text('Contacts'), seconds: 120);
    expect(find.text('Offline'), findsNothing, reason: 'still only in the old phone\'s queue');
    say('new phone has the restored vault');

    // The old phone, opened online: refused a full login at once.
    await expectLater(oldSync.backupAll(s), throwsA(isA<PhoneRefusedException>().having((e) => e.restricted, 'restricted', true)));
    expect(VaultSync.alarms(s).any((a) => a.kind == 'restricted'), isTrue);
    say('old phone refused a full login, told it is being revoked');
    // Locked, its queue still arrives; its report gets it revoked.
    final up = SyncApi(Uri.parse(syncServer))..useUploadToken(account, outbox.state!['token'] as String);
    expect(await outbox.deliver(up), greaterThan(0));
    up.close();
    expect(outbox.state!['refused'], 'revoked');
    say('old phone queue sent, reported empty, revoked');
    await expectLater(oldSync.backupAll(s), throwsA(isA<PhoneRefusedException>().having((e) => e.restricted, 'restricted', false)));
    say('old phone refused for good');
    await old.lock();
    await tmp.delete(recursive: true);
  });
}
