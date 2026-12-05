// The two questions "start over" asks before anything changes: files only
// the old backup has (saved by revoked phones), and an old backup whose
// history fails its checks. The safe answer has the focus, so a stray Enter
// never deletes anything.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/screens/backup_screen.dart';
import 'package:gesture_unlock/sync/vault_sync.dart';

void main() {
  Future<T?> Function() host<T>(WidgetTester t, Future<T?> Function(BuildContext) open, List<Future<T?>?> out) => () async {
        await t.pumpWidget(MaterialApp(
          home: Builder(
            builder: (ctx) => TextButton(onPressed: () => out.add(open(ctx)), child: const Text('open')),
          ),
        ));
        await t.tap(find.text('open'));
        await t.pumpAndSettle();
        return null;
      };

  bool focused(WidgetTester t, Key key) {
    final focus = Focus.of(t.element(find.descendant(of: find.byKey(key), matching: find.byType(Text))));
    return focus.hasFocus;
  }

  testWidgets('files only the old backup has: the count, three choices, "bring back" has the focus', (t) async {
    final out = <Future<RevokedFiles?>?>[];
    await host<RevokedFiles>(t, (c) => showLeftBehindDialog(c, 3), out)();
    expect(find.textContaining('holds 3 files'), findsOneWidget);
    expect(find.textContaining('deleted with the old backup, for good'), findsOneWidget);
    expect(focused(t, const Key('left-behind-bring')), isTrue);
    expect(focused(t, const Key('left-behind-leave')), isFalse);
    // Enter takes the focused, safe choice.
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(await out.single, RevokedFiles.bringBack);

    for (final (key, want) in [
      (const Key('left-behind-leave'), RevokedFiles.leave),
      (const Key('left-behind-cancel'), null),
    ]) {
      final o = <Future<RevokedFiles?>?>[];
      await host<RevokedFiles>(t, (c) => showLeftBehindDialog(c, 1), o)();
      expect(find.textContaining('holds 1 file that is'), findsOneWidget);
      await t.tap(find.byKey(key));
      await t.pumpAndSettle();
      expect(await o.single, want);
    }
  });

  testWidgets('an old history that fails its checks: says what is lost; "cancel" has the focus', (t) async {
    final out = <Future<bool>?>[];
    await host<bool>(t, (c) => showWithoutOldHistoryDialog(c), out)();
    expect(find.textContaining('only the old backup holds is lost'), findsOneWidget);
    expect(focused(t, const Key('old-history-cancel')), isTrue);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(await out.single, isFalse);

    final o = <Future<bool>?>[];
    await host<bool>(t, (c) => showWithoutOldHistoryDialog(c), o)();
    await t.tap(find.byKey(const Key('old-history-go-on')));
    await t.pumpAndSettle();
    expect(await o.single, isTrue);
  });
}
