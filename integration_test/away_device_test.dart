// What Dart hears, and draws, when the app comes back to the screen: how long
// it was away, before any state of the app and before any frame. And a vault
// left open too long while Dart's timers stood still, as they do when the
// phone sleeps: it locks through that alone. Driven by tool/away_test.sh,
// which builds this file as the app itself, leaves the app and opens it
// again, and reads the "[away] <process> <number> …" lines.
//
// The script says through the system property debug.away how the app is to
// start: "<lock when left: on or off>:<idle time in seconds>:<timers: real or
// still>". The first start sets up a vault, every other opens it; both end at
// "ready". Then "pick" opens Android's file picker and "ask" asks for the
// microphone. Empty at the start: started again by itself after a lock, the
// app stays at its cover.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/cover/gallery_home_screen.dart';
import 'package:gesture_unlock/main.dart' as app;
import 'package:gesture_unlock/providers/unlock_provider.dart';
import 'package:gesture_unlock/screens/recorder_screen.dart';
import 'package:gesture_unlock/screens/vault_home_screen.dart';
import 'package:gesture_unlock/services/auth_service.dart';
import 'package:gesture_unlock/services/vault_service.dart';
import 'package:integration_test/integration_test.dart';
import 'package:provider/provider.dart';

import 'support/pins.dart';

const pin = 'awaytest-1';

Future<String> asked() async => ('${(await Process.run('getprop', ['debug.away'])).stdout}').trim();

int _number = 0;
void say(String s) {
  // ignore: avoid_print
  print('[away] $pid ${++_number} $s');
}

/// The open vault's, once it is ready to be left.
UnlockProvider? unlock;

/// When Dart heard that the app was left, by the phone's clock. That one runs
/// on in sleep too, and is not the one MainActivity reads.
DateTime? leftAt;
int get sinceLeft => leftAt == null ? -1 : DateTime.now().difference(leftAt!).inMilliseconds;

/// Every frame is said from the moment the app is left until a second after it
/// is back.
DateTime? quietFrom;

/// Sleep, for Dart: a timer of ten seconds and more never ends. (Shorter ones
/// do: the test itself, and drawing, need them.)
bool timersStandStill = false;

class _Standing implements Timer {
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}

/// Hears what Android says on the app's own channel, before the app does.
class _Listening extends TestDefaultBinaryMessenger {
  _Listening(super.delegate);

  @override
  void setMessageHandler(String channel, MessageHandler? handler) {
    if (channel != 'app.media/window' || handler == null) return super.setMessageHandler(channel, handler);
    super.setMessageHandler(channel, (data) {
      final call = const StandardMethodCodec().decodeMethodCall(data);
      quietFrom = null;
      say('message ${call.method} ${call.arguments} clock=$sinceLeft vault=${unlock?.state.name}');
      final answer = handler(data);
      say('after it vault=${unlock?.state.name}');
      return answer;
    });
  }
}

class _Binding extends IntegrationTestWidgetsFlutterBinding {
  @override
  TestDefaultBinaryMessenger createBinaryMessenger() => _Listening(super.createBinaryMessenger());

  /// A test's binding asks the engine for frame after frame, whatever state
  /// the app is in. The app's own does not ask while it is away: then only a
  /// frame the engine itself wants is drawn. So that it is the same here.
  @override
  void handleDrawFrame() {
    final policy = framePolicy;
    if (!framesEnabled) framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.benchmark;
    super.handleDrawFrame();
    framePolicy = policy;
  }
}

class _States with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) leftAt = DateTime.now();
    quietFrom = state == AppLifecycleState.resumed ? DateTime.now().add(const Duration(seconds: 1)) : null;
    say('state ${state.name}');
  }
}

void main() => runZoned(
      _main,
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, f) => timersStandStill && duration >= const Duration(seconds: 10)
            ? _Standing()
            : parent.createTimer(zone, duration, f),
      ),
    );

void _main() {
  final binding = _Binding();
  // Before the app's own observer, and after the frame is built.
  binding.addObserver(_States());
  binding.addPersistentFrameCallback((_) {
    if (unlock == null || (quietFrom != null && DateTime.now().isAfter(quietFrom!))) return;
    final there = find.byType(VaultHomeScreen, skipOffstage: false).evaluate().isNotEmpty;
    say('frame ${there ? 'vault' : 'cover'} $sinceLeft');
  });

  Future<void> run(WidgetTester t) async {
    Future<void> pumps(int times) async {
      for (var i = 0; i < times; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        await t.pump();
      }
    }

    Future<void> waitFor(Finder f, {int seconds = 90}) async {
      final end = DateTime.now().add(Duration(seconds: seconds));
      while (f.evaluate().isEmpty) {
        if (DateTime.now().isAfter(end)) throw TestFailure('Timed out waiting for $f');
        await pumps(1);
      }
    }

    final how = await asked();
    final known = await VaultService().isSetUp();
    app.main();
    if (how.isEmpty) {
      await waitFor(find.byType(GalleryHomeScreen));
      await pumps(7);
      say('started again at ${find.text('Unlock').evaluate().isEmpty ? 'the cover' : 'the lock screen'}');
      binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
      await Future<void>.delayed(const Duration(minutes: 5));
      return;
    }

    if (known) {
      await waitFor(find.byKey(const Key('cover-title')));
      // The hidden entrance does nothing until the app has read its state.
      for (var tries = 0; tries < 5 && find.text('Unlock').evaluate().isEmpty; tries++) {
        for (var i = 0; i < 3; i++) {
          await t.tap(find.byKey(const Key('cover-title')));
          await pumps(1);
        }
        for (var i = 0; i < 15 && find.text('Unlock').evaluate().isEmpty; i++) {
          await pumps(1);
        }
      }
      await waitFor(find.text('Unlock'), seconds: 5);
      await typePin(t, pin);
      await t.tap(find.text('Unlock'));
    } else {
      await waitFor(find.text('Set your vault PIN'));
      await typePin(t, pin);
      await t.tap(find.text('Next'));
      await t.pump();
      await typePin(t, pin);
      await t.tap(find.text('Create vault'));
    }
    await waitFor(find.byTooltip('Lock'));
    await pumps(7);

    final home = t.element(find.byType(VaultHomeScreen));
    final provider = Provider.of<UnlockProvider>(home, listen: false);
    final vault = Provider.of<VaultService>(home, listen: false);
    final [lock, idle, timers] = how.split(':');
    await AuthService().setAutoLockOnSwitch(lock == 'on');
    await AuthService().setInactivityTimeout(int.parse(idle));
    await provider.reloadSettings();
    timersStandStill = timers == 'still';
    provider.onUserActivity(); // the idle time starts anew, as it is set now
    // The test asks for no more frames (none come while the app is away): the
    // app draws its own, as it would without a test.
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
    unlock = provider;
    quietFrom = DateTime.now();
    say('ready lock=${provider.autoLockOnSwitch} idle=${provider.inactivityTimeoutSeconds} timers=$timers');

    var last = how;
    while (vault.isUnlocked) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final now = await asked();
      if (now == last) continue;
      last = now;
      switch (now) {
        case 'pick':
          await t.tap(find.text('Add'));
          await Future<void>.delayed(const Duration(seconds: 1));
          await t.tap(find.text('Document'));
          say('picker asked for');
        case 'ask':
          unawaited(ensureMicrophone(home).then((granted) => say('microphone: $granted')));
          say('microphone asked for');
      }
    }
    say('locked');
    await Future<void>.delayed(const Duration(seconds: 9)); // the longest that is not a standing timer
    say('FAIL: the process still runs 9 s after the lock');
  }

  testWidgets('away, and back', (t) async {
    try {
      await run(t);
    } catch (e) {
      say('FAIL: $e');
      rethrow;
    }
  }, timeout: const Timeout(Duration(minutes: 20)));
}
