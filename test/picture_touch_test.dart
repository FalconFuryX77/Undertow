// Touches on the camera's screen: a tap on the picture is a photo, so a
// pinch, a drag or a hold must never count as one, however the fingers come
// and go; no finger of a pinch presses a button; and Stop does nothing for
// the moment after it appears where the start button was.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gesture_unlock/camera/picture_touch.dart';

void main() {
  late List<String> did;
  late List<double> zooms;

  Future<void> screen(WidgetTester t, {bool stop = false}) => t.pumpWidget(Directionality(
        textDirection: TextDirection.ltr,
        child: CameraTouches(
          onZoomStart: () => did.add('zoom'),
          onZoom: (z) => zooms.add(z),
          child: Column(children: [
            Expanded(
              child: PictureTouch(
                key: const Key('picture'),
                onTap: (p) => did.add('tap'),
                onHold: (p) => did.add('hold'),
                child: const SizedBox.expand(),
              ),
            ),
            CameraButton(
              key: Key(stop ? 'stop' : 'start'),
              label: stop ? 'Stop' : 'Video',
              deadAtFirst: stop ? CameraButton.afterStart : Duration.zero,
              onPressed: () => did.add(stop ? 'stop' : 'start'),
              child: const SizedBox(width: 80, height: 80),
            ),
          ]),
        ),
      ));

  setUp(() {
    did = [];
    zooms = [];
  });

  const a = Offset(300, 200), b = Offset(500, 200);
  const ms = Duration(milliseconds: 1);
  Offset button(WidgetTester t, [String key = 'start']) => t.getCenter(find.byKey(Key(key)));

  testWidgets('one finger, down and up: a tap, when it lifts, where it went down', (t) async {
    final places = <Offset>[];
    await t.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: CameraTouches(child: PictureTouch(onTap: places.add, child: const SizedBox.expand())),
    ));
    final f = await t.startGesture(const Offset(200, 450));
    await t.pump(ms * 200);
    expect(places, isEmpty, reason: 'not yet');
    await f.up();
    expect(places, [const Offset(.25, .75)]);
    await t.pump(ms * 1000);
    expect(places, hasLength(1));
  });

  testWidgets('a hurried tap may slip a little; a drag is none, nor a hold, even back where it began', (t) async {
    await screen(t);
    var f = await t.startGesture(a);
    await f.moveBy(const Offset(20, 15)); // 25
    await f.up();
    expect(did, ['tap']);

    did.clear();
    f = await t.startGesture(a);
    await f.moveBy(const Offset(0, 40));
    await f.moveBy(const Offset(0, -40));
    await t.pump(ms * 1000);
    await f.up();
    expect(did, isEmpty);
  });

  testWidgets('a finger that stays holds, while it is there, and is no tap when it lifts', (t) async {
    await screen(t);
    final f = await t.startGesture(a);
    await t.pump(ms * 490);
    expect(did, isEmpty);
    await t.pump(ms * 20);
    expect(did, ['hold']);
    await f.up();
    expect(did, ['hold']);
  });

  testWidgets('a pinch zooms and does nothing else, whichever finger lifts first and however late', (t) async {
    await screen(t);
    for (final firstLiftsFirst in [true, false]) {
      did.clear();
      zooms.clear();
      final one = await t.startGesture(a, pointer: 1);
      await t.pump(ms * 30);
      final two = await t.startGesture(b, pointer: 2);
      await two.moveTo(const Offset(700, 200));
      expect(zooms.last, 2);
      await one.moveTo(const Offset(600, 200));
      expect(zooms.last, .5);
      await (firstLiftsFirst ? one : two).up();
      await t.pump(ms * 700); // the other one stays as long as a hold
      await (firstLiftsFirst ? two : one).up();
      await t.pump(ms * 700);
      expect(did, ['zoom']);
    }
    // Then a tap counts again.
    await t.tapAt(a);
    expect(did, ['zoom', 'tap']);
  });

  testWidgets('two fingers that lift at once, without moving: nothing', (t) async {
    await screen(t);
    final one = await t.startGesture(a, pointer: 1), two = await t.startGesture(b, pointer: 2);
    await one.up();
    await two.up();
    expect(did, ['zoom']);
  });

  testWidgets('a second finger that lands late ends the tap, and the hold that was coming', (t) async {
    await screen(t);
    final one = await t.startGesture(a, pointer: 1);
    await t.pump(ms * 450);
    final two = await t.startGesture(b, pointer: 2);
    await t.pump(ms * 600);
    expect(did, ['zoom'], reason: 'no hold');
    await two.up();
    await one.up();
    expect(did, ['zoom']);
  });

  testWidgets('a second finger during a hold makes it a zoom', (t) async {
    await screen(t);
    final one = await t.startGesture(a, pointer: 1);
    await t.pump(ms * 600);
    expect(did, ['hold']);
    final two = await t.startGesture(b, pointer: 2);
    await two.moveTo(const Offset(900, 200));
    expect(zooms, [3]);
    await one.up();
    await two.up();
    expect(did, ['hold', 'zoom']);
  });

  testWidgets('a finger that comes back while the other never left: nothing', (t) async {
    await screen(t);
    final one = await t.startGesture(a, pointer: 1);
    var two = await t.startGesture(b, pointer: 2);
    await two.up();
    two = await t.startGesture(b, pointer: 3);
    await two.up();
    await one.up();
    expect(did, ['zoom', 'zoom']);
  });

  testWidgets('no finger of a pinch presses a button, the first or the second, whichever lifts first', (t) async {
    await screen(t);
    for (final onButtonFirst in [true, false]) {
      for (final liftsFirst in [true, false]) {
        did.clear();
        final first = await t.startGesture(onButtonFirst ? button(t) : a, pointer: 1);
        await t.pump(ms * 300);
        final second = await t.startGesture(onButtonFirst ? a : button(t), pointer: 2);
        await t.pump(ms * 50);
        await (liftsFirst ? first : second).up();
        await (liftsFirst ? second : first).up();
        expect(did, ['zoom'], reason: 'the button first: $onButtonFirst, the first lifts first: $liftsFirst');
      }
    }
  });

  testWidgets('two fingers beside the picture do not zoom, and press nothing', (t) async {
    await screen(t);
    final one = await t.startGesture(button(t) - const Offset(20, 0), pointer: 1);
    final two = await t.startGesture(button(t) + const Offset(20, 0), pointer: 2);
    await two.moveBy(const Offset(60, 0));
    await one.up();
    await two.up();
    expect(did, isEmpty);
    expect(zooms, isEmpty);
  });

  testWidgets('a button is pressed when the finger lifts from it, not beside it', (t) async {
    await screen(t);
    final f = await t.startGesture(button(t));
    expect(did, isEmpty);
    await f.up();
    expect(did, ['start']);
    final g = await t.startGesture(button(t));
    await g.moveBy(const Offset(-200, 0));
    await g.up();
    expect(did, ['start']);
  });

  testWidgets('Android takes a touch away: nothing, and the next one counts', (t) async {
    await screen(t);
    final f = await t.startGesture(a);
    await f.cancel();
    await t.pump(ms * 700);
    final g = await t.startGesture(button(t));
    await g.cancel();
    expect(did, isEmpty);
    await t.tapAt(a);
    await t.tapAt(button(t));
    expect(did, ['tap', 'start']);
  });

  testWidgets('Stop does nothing for half a second after it appears; then a tap is enough', (t) async {
    await screen(t);
    final at = button(t);
    await t.tapAt(at);
    await screen(t, stop: true);
    await t.pump(ms * 200);
    await t.tapAt(at); // the second half of a double tap
    expect(did, ['start']);
    // One that begins in time and lifts later doesn't count either.
    await t.pump(ms * 290);
    final f = await t.startGesture(at);
    await t.pump(ms * 100);
    await f.up();
    expect(did, ['start']);
    await t.tapAt(at);
    expect(did, ['start', 'stop']);
  });
}
