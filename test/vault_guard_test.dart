// Nothing of the vault is opened, closed or said once the screen it is done
// for has been taken off by a lock: not on the cover, and not on another
// vault opened since. The vault's screens do these things only through the
// functions in lib/navigation/vault_routes.dart. Here those are tried, and
// the code is read for anything that goes round them.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/navigation/vault_routes.dart';

import 'support/away.dart';

/// Everything a screen of the vault can do to what is on screen.
final Map<String, FutureOr<Object?> Function(BuildContext context, VoidCallback built)> actions = {
  'a dialog': (c, built) => showVaultDialog<int>(context: c, builder: (_) => _Opened(built)),
  'a sheet': (c, built) => showVaultSheet<int>(context: c, builder: (_) => _Opened(built)),
  'a date picker': (c, _) =>
      showVaultDatePicker(context: c, firstDate: DateTime(2024), lastDate: DateTime(2026), initialDate: DateTime(2025)),
  'a screen': (c, built) => pushVaultRoute<int>(c, MaterialPageRoute(builder: (_) => _Opened(built))),
  'closing': (c, _) => popVaultRoute(c),
  'a message': (c, _) => sayInVault(c, const SnackBar(content: Text('said'))),
  'a message in place of the last': (c, _) => sayInVault(c, const SnackBar(content: Text('said')), replace: true),
};

class _Opened extends StatelessWidget {
  final VoidCallback built;
  const _Opened(this.built);
  @override
  Widget build(BuildContext context) {
    built();
    return const SizedBox(height: 40, child: Text('opened'));
  }
}

class _Vault extends StatelessWidget {
  final String name;
  const _Vault(this.name);
  @override
  Widget build(BuildContext context) => Scaffold(body: Text(name));
}

void main() {
  /// The cover, with a screen of the vault over it. Gives its context.
  Future<BuildContext> open(WidgetTester t) async {
    vaultRoutes.stack.clear();
    await t.pumpWidget(MaterialApp(
      navigatorKey: rootNavigatorKey,
      scaffoldMessengerKey: rootMessengerKey,
      navigatorObservers: [vaultRoutes],
      home: const CoverHome(),
    ));
    unawaited(pushVaultScreen(const _Vault('vault')));
    await t.pumpAndSettle();
    return t.element(find.text('vault'));
  }

  for (final MapEntry(key: what, value: act) in actions.entries) {
    group('$what:', () {
      testWidgets('with its screen there, as ever', (t) async {
        final context = await open(t);
        unawaited(Future.value(act(context, () {})));
        await t.pumpAndSettle();
        switch (what) {
          case 'closing':
            expect(vaultRoutes.stack, hasLength(1));
          case 'a message' || 'a message in place of the last':
            expect(find.text('said'), findsOneWidget);
          default:
            expect(vaultRoutes.stack, hasLength(3));
        }
      });

      for (final (ending, another) in [('the cover', false), ('another vault', true)]) {
        testWidgets('its screen taken off as the app was left: $ending stays as it was', (t) async {
          final context = await open(t);
          leaveApp(t);
          await t.pump();
          clearVaultFromScreen();
          expect(context.mounted, isTrue, reason: 'nothing is drawn in the background');
          if (another) unawaited(pushVaultScreen(const _Vault('decoy')));
          var built = 0;
          Object? answer = 'none yet';
          unawaited(Future.value(act(context, () => built++)).then((a) => answer = a));
          await t.pump();
          expect(answer, isNull, reason: 'as if it had been cancelled');
          returnToApp(t);
          for (var i = 0; i < 30; i++) {
            await t.pump(const Duration(milliseconds: 20));
            expect(built, 0, reason: 'not drawn, not even for one frame');
            expect(vaultRoutes.stack, hasLength(another ? 2 : 1));
            expect(find.byType(SnackBar), findsNothing);
          }
          expect(find.text(another ? 'decoy' : 'cover'), findsOneWidget);
        });
      }

      testWidgets('its screen taken off with the app on screen: the cover stays as it was', (t) async {
        final context = await open(t);
        clearVaultFromScreen();
        await t.pumpAndSettle();
        expect(context.mounted, isFalse);
        Object? answer = 'none yet';
        unawaited(Future.value(act(context, () {})).then((a) => answer = a));
        await t.pumpAndSettle();
        expect(answer, isNull);
        expectOnlyTheCover();
      });
    });
  }

  testWidgets('an export says how it went when its screen is closed, but not once its vault has locked', (t) async {
    final context = await open(t);
    var isOpen = true;
    final say = sayWhileOpen(context, () => isOpen);
    popVaultRoute(context);
    await t.pumpAndSettle();
    say(const SnackBar(content: Text('exported')));
    await t.pumpAndSettle();
    expect(find.text('exported'), findsOneWidget);
    isOpen = false;
    clearVaultFromScreen();
    say(const SnackBar(content: Text('exported')));
    await t.pumpAndSettle();
    expectOnlyTheCover();
  });

  group('the code', () {
    // The cover does as it likes. The other three are the guard itself, what
    // opens the vault's own screen, and the app's root.
    const free = ['cover/', 'navigation/vault_routes.dart', 'navigation/open_vault.dart', 'main.dart'];

    test('no file of the vault opens, closes or says anything on its own', () {
      final found = <String>[];
      var read = 0;
      for (final f in Directory('lib').listSync(recursive: true).whereType<File>()) {
        final path = f.path.replaceAll('\\', '/').substring('lib/'.length);
        if (!path.endsWith('.dart') || free.any(path.startsWith)) continue;
        read++;
        found.addAll([for (final use in unguarded(f.readAsStringSync())) 'lib/$path:$use']);
      }
      expect(read, greaterThan(60), reason: 'the files were found');
      expect(found, isEmpty,
          reason: 'use showVaultDialog, showVaultSheet, pushVaultRoute, popVaultRoute or sayInVault '
              '(lib/navigation/vault_routes.dart)');
    });

    test('what the reading finds, and what it leaves', () {
      for (final bad in [
        'await showDialog<bool>(context: context, builder: b);',
        'showModalBottomSheet(context: context, builder: b);',
        'final d = await showTimePicker(context: context, initialTime: t);',
        'Navigator.push(context, route);',
        'Navigator.of(context).push(route);',
        'final nav = Navigator.of(context);',
        'if (mounted) Navigator.pop(context);',
        'await work; Navigator.of(context).pop();',
        'work.then((_) => Navigator.pop(context));',
        'work.whenComplete(() => Navigator.pop(context));',
        'ScaffoldMessenger.of(context).showSnackBar(m);',
        'messenger.showSnackBar(m);',
        'rootNavigatorKey.currentState?.push(route);',
        'Overlay.of(context).insert(entry);',
      ]) {
        expect(unguarded(bad), isNotEmpty, reason: bad);
      }
      for (final good in [
        'TextButton(onPressed: () => Navigator.pop(ctx, false), child: c)',
        'IconButton(onPressed: _busy ? null : () => Navigator.pop(context))',
        'TextButton(onPressed: _matches ? () => Navigator.pop(context, true) : null)',
        'IconButton(onPressed: () => Navigator.of(context).pop())',
        'IconButton(onPressed: () => Navigator.maybePop(context))',
        'await showVaultDialog<bool>(context: context, builder: b);',
        '// as showDialog( does',
      ]) {
        expect(unguarded(good), isEmpty, reason: good);
      }
    });
  });
}

/// The places (line and text) in [source] that open, close or say something
/// without the guard. A button whose whole answer is to close what it is on
/// may: it was tapped, so it is there.
List<String> unguarded(String source) {
  final code = source.replaceAll('\r\n', '\n').replaceAll(RegExp(r'(?<!:)//.*'), '');
  final uses = RegExp(r'\bshow(?:Adaptive|General|Cupertino)?Dialog\b|\bshow(?:Modal)?BottomSheet\b|\bshowCupertinoModalPopup\b'
      r'|\bshow(?:Date|DateRange|Time)Picker\b|\bshow(?:Menu|Search|AboutDialog|LicensePage)\b'
      r'|\bshowSnackBar\b|\bshowMaterialBanner\b|\bScaffoldMessenger\b|\bNavigator\b|\bOverlay(?:Entry|Portal)?\b'
      r'|\brootNavigatorKey\b|\brootMessengerKey\b');
  final button = RegExp(r'\bon[A-Z]\w*:\s*(?:\w+\s*\?\s*(?:null\s*:\s*)?)?\(\)\s*=>\s*$');
  final closes = RegExp(r'Navigator\.(?:pop|maybePop|of\(context\)\.pop)\(');
  // The end of setup and of a move in: see openAfterSetup.
  final afterSetup = RegExp(r'openAfterSetup\($');
  return [
    for (final m in uses.allMatches(code))
      if (!(button.hasMatch(code.substring(0, m.start)) && closes.matchAsPrefix(code, m.start) != null) &&
          !afterSetup.hasMatch(code.substring(0, m.start)))
        '${'\n'.allMatches(code.substring(0, m.start)).length + 1}: ${code.substring(m.start).split('\n').first}',
  ];
}
