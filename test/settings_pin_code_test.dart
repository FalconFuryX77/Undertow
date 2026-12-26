// Every setting about getting into the vault, locking it, and what happens to
// its data is changed only after the PIN (lib/screens/settings_visit.dart).
// Here the code is read for one that isn't, and for one nobody has decided
// about: whatever the settings screens can change is in one of the lists
// below, so a new setting has to be put in one. What the screens then do is
// tried in test/settings_pin_test.dart.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Asked for once a visit to Settings ([mayChangeSetting]).
const onceAVisit = {
  'setAutoLockOnSwitch', 'setInactivityTimeout', // when it locks
  'setDoor', // the way in from the cover
  'connect', 'disconnect', 'startOver', // where the data goes
  'setTor', 'setEnabled', 'setLockedUpload', 'setPreviewsFirst', 'setOriginalsOnWifiOnly', // how and when it goes there
  'setKeep', 'setRetentionDays', 'freeUpSpace', // what is kept, here and there
  'setStopCode', 'setEraseSettings', // what can be wiped from outside the vault
  'acceptReaderKey', 'declineReaderKey', // who can read the backup
  'applyChoices', // which phones can
  'attachShells', 'setPieceFill', // where the vault lies on the phone
  'dismissAlarm', // that something is wrong with the backup
  'rollbackSeen', // that an older copy of the vault was put back
  'setAsks', // whether an export asks for the PIN
  'setReplacing', // whether a recording may take the place of the oldest
};

/// Asked for every time, however lately it was typed.
const everyTime = {
  'changePin', 'changeDecoyPin', 'createDecoy', 'removeDecoy', 'standInDecoySetup', //
  'setDuressPin', 'removeDuressPin', //
  'eraseEverything', 'moveOut', 'moveOutParts',
};

/// Not asked for.
const notAsked = {
  'choose', // the name and icon in the launcher
  'backupAll', 'restoreMissing', 'rebuildShells', // copies what is there, or brings it back
  'dismissShortPinSuggestion', // read, and put away
  'registerRefusedPin', // a wrong PIN, counted
  'reloadSettings', // reads the lock settings again
  'deleteCopy', // what a stopped move out had written
  'install', 'allowInstalls', 'askNotifications', // Android asks
  'claimQueue', 'onUserActivity', 'withoutAutoLock', 'holdingInactivityLock', 'whileBusy', // no settings
  // Only reading.
  'status', 'devices', 'queueStatus', 'freeShells', 'installedShells', 'shellsNeededToGrow', 'canInstall', //
  'getAutoLockOnSwitch', 'getInactivityTimeout', 'findTor', 'pickDestination', 'progress', 'icon', 'state', //
  'read', 'eraseSettings', 'eraseOptionX', //
  'dispose', 'wipe', 'clear', // the screen's own things
  'take', // the leave for one export: nothing is changed
};

/// Not asked for on the camera's screen, which has settings of its own.
const notAskedByTheCamera = {
  'setCameraQuality', 'save', // how it films: nothing that is there is lost by it
  'onOngoingUse', 'setKeepScreenOn', 'setPreferredOrientations', 'removeObserver', // no settings
  'open', 'close', // the camera, not the vault
};

/// The screens the settings are on.
const settingsScreens = ['settings', 'backup', 'cover_choices', 'storage', 'camera'];

/// Where a setting may change without the PIN, and why.
const elsewhere = {
  'lib/screens/setup_screen.dart': 'sets up a vault: there is no PIN yet, or it was typed for this',
};

/// What the settings are kept by.
const keepers = [
  'lib/sync/vault_sync.dart',
  'lib/sync/auto_backup.dart',
  'lib/services/auth_service.dart',
  'lib/services/export_pin.dart',
  'lib/services/vault_service.dart',
  'lib/services/vault_mover.dart',
  'lib/services/security_channel_service.dart',
  'lib/providers/unlock_provider.dart',
  'lib/recorder/overwrite.dart',
  'lib/cover/cover_settings.dart',
  'lib/cover/skins.dart',
  'lib/vault/vault_container.dart',
  'lib/vault/shells/android_shells.dart',
];

String read(String path) =>
    File(path).readAsStringSync().replaceAll('\r\n', '\n').replaceAll(RegExp(r'(?<!:)//.*'), '');

/// Methods that do something: what they return is a Future or nothing.
Iterable<String> methodsOf(String source) =>
    RegExp(r'^  (?:static )?(?:Future<.*?>|Future|void) (\w+)(?:<\w+>)?\(', multiLine: true)
        .allMatches(source)
        .map((m) => m[1]!)
        .where((n) => !n.startsWith('_'));

/// A name that says it changes something, whoever it is asked of.
final changes = RegExp(r'^(?:set|put|save|write|store|enable|disable|choose|change|remove|delete|erase|revoke|forget|'
    r'reset|turn|clear)(?:[A-Z]\w*)?$');

final calls = RegExp(r'\.(\w+)(?:<\w+>)?\(');

final _member = RegExp(r'^  [A-Za-z_@].*', multiLine: true);

/// [code] without the groups that are over by its end and had code of their
/// own in them (a closure, a block): what is said there is not said here.
String reached(String code) {
  final out = StringBuffer();
  final open = <int>[];
  for (var i = 0; i < code.length; i++) {
    final c = code[i];
    if ('([{'.contains(c)) {
      open.add(out.length);
      out.write(c);
    } else if (')]}'.contains(c) && open.isNotEmpty) {
      final from = open.removeLast();
      final all = out.toString();
      final group = all.substring(from);
      if (group.startsWith('{') || group.contains('=>') || group.contains('{')) {
        out
          ..clear()
          ..write(all.substring(0, from + 1));
      }
      out.write(c);
    } else {
      out.write(c);
    }
  }
  return out.toString();
}

/// "Return unless the PIN was typed", where every other reason in the
/// condition returns too.
final _returns = RegExp(r'if \((?:[^&;]*\|\| )?!await mayChangeSetting\(context(?:, _visit)?\)(?: \|\| [^&;]*)?\) return;');

/// The wrappers, and that they are what they say.
final _wraps = {
  '_change': RegExp(r'Future<void> _change\(Future<void> Function\(\) change\) async \{\s*'
      r'(?:if \(await mayChangeSetting\(context, _visit\) && mounted\) await change\(\);'
      r'|if \(!await mayChangeSetting\(context\) \|\| !mounted\) return;\s*await change\(\);)'),
  '_guarded': RegExp(r'Future<void> _guarded\(Future<void> Function\(\) action\) async \{\s*'
      r'if \(await _visit\.askNow\(context\) && mounted\) await action\(\);'),
};

/// Whether what is at [at] in [source] is reached only after the PIN:
/// typed for this ([every]), or for the visit.
bool asked(String source, int at, {required bool every, Set<String> seen = const {}}) {
  final member = _member.allMatches(source).lastWhere((m) => m.start <= at);
  final before = reached(source.substring(member.start, at));
  if (!every && _returns.hasMatch(before)) return true;
  final wrapper = every ? '_guarded' : '_change';
  if (RegExp('\\b$wrapper\\((?:\\(\\) (?:async )?(?:=>|\\{)|\$)').hasMatch(before)) {
    return _wraps[wrapper]!.hasMatch(source);
  }
  // Otherwise every place that calls the method it is in.
  final name = RegExp(r'(_\w+)(?:<\w+>)?\(').firstMatch(member[0]!)?[1];
  if (name == null || seen.contains(name)) return false;
  final uses = [
    for (final m in RegExp('\\b$name\\b').allMatches(source))
      if (m.start < member.start || m.start > member.end) m.start,
  ];
  return uses.isNotEmpty && uses.every((u) => asked(source, u, every: every, seen: {...seen, name}));
}

/// The places in [source] that change a setting without asking.
List<String> unasked(String source) => [
      for (final m in calls.allMatches(source))
        if (onceAVisit.contains(m[1]) && !asked(source, m.start, every: false) ||
            everyTime.contains(m[1]) && !asked(source, m.start, every: true))
          '${'\n'.allMatches(source.substring(0, m.start)).length + 1}: ${m[1]}',
    ];

void main() {
  test('every setting is changed only after the PIN', () {
    var found = 0;
    final wrong = <String>[];
    for (final dir in ['screens', 'viewers', 'navigation', 'cover', 'camera', 'theme']) {
      for (final f in Directory('lib/$dir').listSync(recursive: true).whereType<File>()) {
        final path = f.path.replaceAll('\\', '/');
        if (!path.endsWith('.dart') || elsewhere.containsKey(path)) continue;
        final source = read(path);
        found += calls.allMatches(source).where((m) => {...onceAVisit, ...everyTime}.contains(m[1])).length;
        wrong.addAll([for (final u in unasked(source)) '$path:$u']);
      }
    }
    expect(found, greaterThanOrEqualTo(onceAVisit.length + everyTime.length), reason: 'the settings were found');
    expect(wrong, isEmpty, reason: 'ask first: mayChangeSetting (lib/screens/settings_visit.dart), or _guarded');
  });

  test('whatever the settings screens can change has been decided about', () {
    final kept = {for (final k in keepers) ...methodsOf(read(k))};
    expect({...onceAVisit, ...everyTime}.difference(kept), isEmpty, reason: 'the lists here are of what there is');
    final undecided = <String>{};
    for (final name in settingsScreens) {
      for (final m in calls.allMatches(read('lib/screens/${name}_screen.dart'))) {
        final n = m[1]!;
        if (!kept.contains(n) && !changes.hasMatch(n)) continue;
        if (name == 'camera' && notAskedByTheCamera.contains(n)) continue;
        if (!{...onceAVisit, ...everyTime, ...notAsked}.contains(n)) undecided.add('$name: $n');
      }
    }
    expect(undecided, isEmpty, reason: 'put each in one of the lists above, and behind the PIN if it is in the first two');
    expect(onceAVisit.intersection(everyTime).union(notAsked.intersection({...onceAVisit, ...everyTime})), isEmpty);
  });

  test('each question on the settings screens is needed: without it, the reading finds something', () {
    final questions = RegExp(r'if \([^{}]*?mayChangeSetting\(context\)[^{}]*?\) return;'
        r'|await mayChangeSetting\(context, _visit\) &&|await _visit\.askNow\(context\) &&'
        r'|\b_change(?=\(\(\))|\b_guarded(?=\()(?!\(Future)');
    var tried = 0;
    for (final name in settingsScreens) {
      final source = read('lib/screens/${name}_screen.dart');
      for (final q in questions.allMatches(source)) {
        tried++;
        expect(unasked(source.replaceRange(q.start, q.end, '')), isNotEmpty,
            reason: '$name: ${source.substring(q.start).split('\n').first}');
      }
    }
    expect(tried, greaterThan(30));
  });

  group('the reading:', () {
    const change = '''
  Future<void> _change(Future<void> Function() change) async {
    if (await mayChangeSetting(context, _visit) && mounted) await change();
  }
''';
    const guarded = '''
  Future<void> _guarded(Future<void> Function() action) async {
    if (await _visit.askNow(context) && mounted) await action();
  }
''';
    String screen(String members) => 'class S {\n$change$guarded$members}\n';

    for (final (what, code) in [
      ('nothing asked', '''
  Future<void> _tor(bool v) async {
    await _sync.setTor(s, v);
  }
'''),
      ('asked after it', '''
  Future<void> _tor(bool v) async {
    await _sync.setTor(s, v);
    if (!await mayChangeSetting(context)) return;
  }
'''),
      ('the answer not looked at', '''
  Future<void> _tor(bool v) async {
    await mayChangeSetting(context);
    await _sync.setTor(s, v);
  }
'''),
      ('asked only sometimes', '''
  Future<void> _tor(bool v) async {
    if (v && !await mayChangeSetting(context)) return;
    await _sync.setTor(s, v);
  }
'''),
      ('asked only in one case', '''
  Future<void> _tor(bool v) async {
    if (v) {
      if (!await mayChangeSetting(context)) return;
    }
    await _sync.setTor(s, v);
  }
'''),
      ('asked for the switch beside it', '''
  Widget build(BuildContext context) => Column(children: [
        Switch(onChanged: (v) => _change(() => _sync.setKeep(s, v))),
        Switch(onChanged: (v) async {
          if (!await mayChangeSetting(context)) return;
          await _sync.setKeep(s, v);
        }),
        Switch(onChanged: (v) => _sync.setTor(s, v)),
      ]);
'''),
      ('a method called once with, once without', '''
  Future<void> _tor() async {
    await _sync.setTor(s, true);
  }

  Widget build(BuildContext context) => Column(children: [
        Row(onTap: () => _change(_tor)),
        Row(onTap: _tor),
      ]);
'''),
      ('once a visit, where it is every time', '''
  Widget build(BuildContext context) => Row(onTap: () => _change(() => session.changePin(pin)));
'''),
    ]) {
      test('finds: $what', () => expect(unasked(screen(code)), hasLength(1)));
    }

    test('finds: a wrapper that no longer asks', () {
      final code = screen('  Widget build(BuildContext context) => Row(onTap: () => _change(() => _sync.setTor(s, v)));\n');
      expect(unasked(code), isEmpty);
      expect(unasked(code.replaceFirst('await mayChangeSetting(context, _visit) && mounted', 'mounted')), hasLength(1));
    });

    test('leaves what asks', () {
      expect(
          unasked(screen('''
  Future<void> _tor(bool v) async {
    final ok = await showVaultDialog<bool>(context: context, builder: (_) => Row());
    if (ok != true || !mounted || !await mayChangeSetting(context) || !mounted) return;
    for (final x in all) {
      await _sync.setTor(s, v);
    }
  }

  Future<void> _erase() async {
    await _guarded(() => unlock.eraseEverything());
  }

  Future<void> _pin({required bool decoy}) async {
    await session.changePin(pin);
  }

  Widget build(BuildContext context) => Column(children: [
        Row(onTap: () => _guarded(() => _pin(decoy: false))),
        Row(onTap: () => _tor(true)),
        Switch(onChanged: _busy ? null : (v) => _change(() => _sync.setKeep(s, v))),
        Switch(onChanged: (v) => _change(() async {
              if (v) await ask();
              await _sync.setKeep(s, v);
            })),
      ]);
''')),
          isEmpty);
    });
  });
}
