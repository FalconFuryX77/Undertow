// Does a PIN do its work if the phone itself locks while it is being checked?
// The duress PIN, the stop code, a wrong PIN and the right one, typed at the
// app's own lock screen, while tool/pin_power_test.sh presses the power button
// of an emulator that has a screen lock. The script builds this file as the
// app itself and decides nothing by it: this types, and says what the check
// asks the phone for and is told, and what the PIN did, in lines
// "[pinpower] <process> <milliseconds since 1970> …". That clock is the one
// logcat's own times come from.
//
// What to do comes through the system property debug.pinpower:
//   setup            (read at the start) make a vault with all four PINs
//   again            (read at the start) use the one that is there, with no
//                    wrong PIN counted
//   type:<which>:<n> type that PIN at the lock screen ("fifth": a wrong one,
//                    with four counted before it)
//   look:<n>         say what is there now, inside and on screen
// Any other word at the start: the app has come back by itself, and nothing
// is changed before the script has looked.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/cover/gallery_home_screen.dart';
import 'package:gesture_unlock/main.dart' as app;
import 'package:gesture_unlock/models/vault_state.dart';
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/screens/lock_screen.dart';
import 'package:gesture_unlock/screens/setup_screen.dart';
import 'package:gesture_unlock/screens/vault_home_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:gesture_unlock/sync/outbox.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';
import 'package:gesture_unlock/vault/eraser.dart';
import 'package:integration_test/integration_test.dart';
import 'package:provider/provider.dart';

import 'support/pins.dart';

const pins = {'own': '24681357', 'duress': '97531864', 'stopcode': '86420753', 'wrong': '11223344', 'fifth': '11223344'};

/// How long before a PIN goes in the script is told when it will. The script
/// presses the button up to 7.5 s before: a slow emulator took six from the
/// button to the lock.
const notice = Duration(seconds: 9);

Future<String> asked() async => ('${(await Process.run('getprop', ['debug.pinpower'])).stdout}').trim();

void say(String s) {
  // ignore: avoid_print
  print('[pinpower] $pid ${DateTime.now().millisecondsSinceEpoch} $s');
}

/// From the moment a PIN goes in.
bool watching = false;

/// Says what the check asks Android for, and what it is told.
class _Listening extends TestDefaultBinaryMessenger {
  _Listening(super.delegate);

  static const _codec = StandardMethodCodec();
  static const _settings = 'plugins.it_nomads.com/flutter_secure_storage';
  static const _channels = {'app.media/hw', 'app.media/sync', 'app.media/clean', 'app.media/window', _settings};

  /// The call in one or two words; null: not worth a line.
  static String? _name(String channel, ByteData message) {
    if (!_channels.contains(channel)) return null;
    final call = _codec.decodeMethodCall(message);
    final args = call.arguments is Map ? call.arguments as Map : const {};
    return switch ((channel, call.method)) {
      // The hardware key that works only while the phone is unlocked: once
      // for the vault's file, then as often as a guess is to cost.
      ('app.media/hw', 'hwChain') => 'key ${args['rounds']}',
      ('app.media/hw', 'deviceHmac') => 'oldkey',
      ('app.media/sync', 'stopIfMatches') => 'stopcode',
      ('app.media/window', 'settingsOnDisk') => 'disk',
      ('app.media/window', 'endProcess') => 'end',
      ('app.media/clean', 'pending') => null,
      ('app.media/clean', _) => 'erase',
      (_settings, 'write') when args['key'] == 'failed_attempts' => 'count ${args['value']}',
      _ => null,
    };
  }

  @override
  Future<ByteData?>? send(String channel, ByteData? message) {
    final name = watching && message != null ? _name(channel, message) : null;
    if (name == null) return super.send(channel, message);
    say('ask $name');
    final answer = super.send(channel, message);
    answer?.then((data) {
      try {
        final out = data == null ? null : _codec.decodeEnvelope(data);
        say('got $name ${out is bool ? out : 'ok'}');
      } on PlatformException catch (e) {
        say('got $name FAILED ${e.code}: ${e.message}');
      }
    }, onError: (Object e) => say('got $name FAILED $e'));
    return answer;
  }
}

class _Binding extends IntegrationTestWidgetsFlutterBinding {
  @override
  TestDefaultBinaryMessenger createBinaryMessenger() => _Listening(super.createBinaryMessenger());
}

class _States with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => say('app ${state.name}');
}

/// A vault with a duress PIN and a stop code in force.
Future<void> setUpVault() async {
  final vault = VaultService();
  final s = await vault.create(pin: pb(pins['own']!), initialChunks: 512);
  await s.setDuressPin(pb(pins['duress']!));
  // What a first backup leaves behind, without a server: the queue, and its
  // number in the vault, by which the vault knows it as its own. Its login has
  // run out: so the background job has nothing to do, and Android does not
  // start the app for it in the middle of a try. The stop code does not care.
  const outbox = PlatformOutbox();
  await outbox.arm(
    server: 'https://backup.invalid',
    tor: false,
    token: 'test-token',
    expires: DateTime.now().subtract(const Duration(days: 1)),
    armId: 'arm-test',
  );
  await s.putExtra('sync.locked', {'arm': 'arm-test'});
  final inForce = await VaultSync().setStopCode(s, pb(pins['stopcode']!));
  for (var i = 0; i < 3; i++) {
    await outbox.enqueue(log: false, id: 'piece$i', data: Uint8List(20000));
  }
  final rounds = s.debugHardwareRounds;
  await vault.lock();
  say('${inForce ? '' : 'FAIL: '}set up, stop code in force: $inForce, a guess costs $rounds rounds of the key');
}

void main() {
  final binding = _Binding();

  Future<void> run(WidgetTester t) async {
    Future<void> pumps(int times) async {
      for (var i = 0; i < times; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        await t.pump();
      }
    }

    Future<void> waitFor(Finder f, {int seconds = 60}) async {
      final end = DateTime.now().add(Duration(seconds: seconds));
      while (f.evaluate().isEmpty) {
        if (DateTime.now().isAfter(end)) throw TestFailure('Timed out waiting for $f');
        await pumps(1);
      }
    }

    bool there(Type screen) => find.byType(screen).evaluate().isNotEmpty;
    String onScreen() => there(VaultHomeScreen)
        ? 'the vault'
        : there(LockScreen)
            ? 'the lock screen'
            : there(SetupScreen)
                ? 'setup'
                : there(GalleryHomeScreen)
                    ? 'the cover'
                    : 'something else';

    // By the cover's hidden entrance to the lock screen, if there is one.
    Future<void> enter({required int times}) async {
      for (var tries = 0; tries < times && onScreen() == 'the cover'; tries++) {
        for (var i = 0; i < 3; i++) {
          await t.tap(find.byKey(const Key('cover-title')));
          await pumps(1);
        }
        for (var i = 0; i < 12 && onScreen() == 'the cover'; i++) {
          await pumps(1);
        }
      }
    }

    final how = await asked();
    if (how == 'setup') await setUpVault();
    if (how == 'again' && await VaultService().state() == InstallState.setUp) await AuthService().setFailedAttempts(0);
    app.main();
    await waitFor(find.byType(GalleryHomeScreen));
    final home = t.element(find.byType(GalleryHomeScreen));
    final unlock = Provider.of<UnlockProvider>(home, listen: false);
    final vault = Provider.of<VaultService>(home, listen: false);
    vault.onUnlocked.listen((_) => say('opened'));
    vault.onLocked.listen((_) => say('closed'));
    var was = '';
    unlock.addListener(() {
      final now = '${unlock.state.name}${unlock.keystoreTrouble ? ' (the key store did not answer)' : ''}';
      if (now != was) say('state $now');
      was = now;
    });
    binding.addObserver(_States());
    await pumps(7);
    // The test asks for no more frames (none come while the phone is locked):
    // the app draws its own, as it would without a test.
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
    say('ready');

    Future<void> type(String which) async {
      if (which == 'fifth') await AuthService().setFailedAttempts(UnlockProvider.maxFailedAttempts - 1);
      await enter(times: 5);
      await waitFor(find.text('Unlock'), seconds: 5);
      await typePin(t, pins[which]!);
      final at = DateTime.now().add(notice);
      say('soon ${at.millisecondsSinceEpoch}');
      await Future<void>.delayed(at.difference(DateTime.now()));
      watching = true;
      say('typed $which');
      // No frame is asked for from here on: with the screen off none comes.
      await t.tap(find.text('Unlock'));
      for (var i = 0; i < 300 && unlock.state == AccessState.authenticating; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }

    Future<void> look(String n) async {
      final state = await VaultService().state();
      final unfinished = await PhoneEraser.pending();
      final queue = await const PlatformOutbox().status();
      // An erased phone holds no settings, and reading one would make them.
      final wrong = state == InstallState.setUp ? await AuthService().getFailedAttempts() : null;
      final lockout = state == InstallState.setUp ? await AuthService().getLockoutEndTime() : null;
      final open = vault.isUnlocked;
      var sees = 'not on screen', behind = '-', says = '';
      if (binding.lifecycleState == AppLifecycleState.resumed) {
        await pumps(3);
        sees = onScreen();
        if (sees == 'the cover') {
          await enter(times: 2);
          behind = onScreen() == 'the cover' ? 'nothing' : onScreen();
        }
        says = [
          for (final e in find.descendant(of: find.byType(LockScreen), matching: find.byType(Text)).evaluate())
            if (((e.widget as Text).data ?? '').length > 8) (e.widget as Text).data!,
        ].join(' | ');
      }
      say('look $n state=${state.name} unfinished=$unfinished wrong=${wrong ?? '-'} '
          'lockout=${lockout?.difference(DateTime.now()).inSeconds ?? '-'} '
          'queue=${queue.armed ? queue.count : 'gone'} open=$open sees="$sees" behind it="$behind" says="$says"');
    }

    // A look may be asked for before the app has come back.
    var last = how.startsWith('look:') ? '' : how;
    final end = DateTime.now().add(const Duration(minutes: 20));
    while (DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final ask = await asked();
      if (ask == last) continue;
      last = ask;
      final words = ask.split(':');
      if (words.first == 'type') await type(words[1]);
      if (words.first == 'look') await look(words[1]);
    }
  }

  testWidgets('a PIN, and the power button', (t) async {
    try {
      await run(t);
    } catch (e) {
      say('FAIL: $e');
      rethrow;
    }
  }, timeout: const Timeout(Duration(minutes: 25)));
}
