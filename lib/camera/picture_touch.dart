import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';

/// Touches on the camera's screen (docs/CAMERA_DESIGN.md, "Touches").
///
/// A tap on the picture begins a video or takes a photo, so nothing that is
/// not one may count as one: a pinch, a drag, a hold. As soon as a second finger
/// touches, nothing on the screen counts any more until every finger is off
/// it, wherever they are and in whichever order they come and go.
///
/// All of the screen that can be touched goes in [child]: the picture in a
/// [PictureTouch], every button in a [CameraButton], a slider in a
/// [CameraSlide].
class CameraTouches extends StatefulWidget {
  /// Two fingers, at least one of them on the picture: they begin to zoom...
  final VoidCallback? onZoomStart;

  /// ...and are now so many times as far apart as they were then.
  final ValueChanged<double>? onZoom;
  final Widget child;
  const CameraTouches({super.key, this.onZoomStart, this.onZoom, required this.child});

  /// How far a finger may move and still tap or hold: 5 mm. Flutter's own
  /// 18 is meant for lists, where a drag scrolls. Here a drag means nothing,
  /// and the hand is in a hurry.
  static const double slop = 30;

  /// From here on it is a hold.
  static const Duration hold = Duration(milliseconds: 500);

  @override
  State<CameraTouches> createState() => _CameraTouchesState();
}

class _CameraTouchesState extends State<CameraTouches> {
  /// Where each finger on the screen is, the first to touch it first.
  final Map<int, Offset> _fingers = {};
  final Set<int> _onPicture = {};

  /// What to call off when a second finger comes.
  final Map<int, VoidCallback> _callOff = {};

  /// There was a second finger since the screen was last touched by none.
  bool _several = false;
  double? _apart;

  void _down(PointerDownEvent e) {
    _fingers[e.pointer] = e.position;
    if (_fingers.length < 2) return;
    _several = true;
    for (final f in _callOff.values) {
      f();
    }
    _callOff.clear();
    _measure();
  }

  double _distance() {
    final two = _fingers.values.take(2).toList();
    return max(1, (two[0] - two[1]).distance);
  }

  void _measure() {
    _apart = null;
    if (_fingers.length < 2 || !_fingers.keys.take(2).any(_onPicture.contains)) return;
    _apart = _distance();
    widget.onZoomStart?.call();
  }

  void _move(PointerMoveEvent e) {
    if (!_fingers.containsKey(e.pointer)) return;
    _fingers[e.pointer] = e.position;
    final apart = _apart;
    if (apart != null && _fingers.keys.take(2).contains(e.pointer)) widget.onZoom?.call(_distance() / apart);
  }

  void _gone(PointerEvent e) {
    final zoomed = _fingers.keys.take(2).contains(e.pointer);
    _fingers.remove(e.pointer);
    _onPicture.remove(e.pointer);
    _callOff.remove(e.pointer);
    if (_fingers.isEmpty) _several = false;
    if (zoomed) _measure();
  }

  @override
  Widget build(BuildContext context) => _Touches(
        this,
        // Hears of a finger after the picture or button under it does.
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: _down,
          onPointerMove: _move,
          onPointerUp: _gone,
          onPointerCancel: _gone,
          child: widget.child,
        ),
      );
}

class _Touches extends InheritedWidget {
  final _CameraTouchesState touches;
  const _Touches(this.touches, {required super.child});

  static _CameraTouchesState of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<_Touches>()!.touches;

  @override
  bool updateShouldNotify(_Touches old) => touches != old.touches;
}

/// The camera's picture. Places are from 0 to 1, from its top left.
class PictureTouch extends StatefulWidget {
  /// One finger went down and lifted again: when it lifts.
  final ValueChanged<Offset>? onTap;

  /// One finger stays: while it is still there.
  final ValueChanged<Offset>? onHold;
  final Widget child;
  const PictureTouch({super.key, this.onTap, this.onHold, required this.child});

  @override
  State<PictureTouch> createState() => _PictureTouchState();
}

class _PictureTouchState extends State<PictureTouch> {
  int? _finger;
  Offset _from = Offset.zero;
  Timer? _hold;

  Offset _place(Offset at) {
    final size = context.size!;
    return Offset((at.dx / size.width).clamp(0, 1), (at.dy / size.height).clamp(0, 1));
  }

  void _forget() {
    _hold?.cancel();
    _finger = null;
  }

  void _down(PointerDownEvent e) {
    final touches = _Touches.of(context);
    touches._onPicture.add(e.pointer);
    _forget();
    _finger = e.pointer;
    _from = e.localPosition;
    touches._callOff[e.pointer] = _forget;
    _hold = Timer(CameraTouches.hold, () {
      _finger = null; // lifting it is no tap any more
      widget.onHold?.call(_place(_from));
    });
  }

  void _move(PointerMoveEvent e) {
    if (e.pointer == _finger && (e.localPosition - _from).distance > CameraTouches.slop) _forget();
  }

  void _up(PointerUpEvent e) {
    if (e.pointer != _finger) return;
    _forget();
    widget.onTap?.call(_place(_from));
  }

  @override
  void dispose() {
    _hold?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _Touches.of(context);
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _down,
      onPointerMove: _move,
      onPointerUp: _up,
      onPointerCancel: (e) {
        if (e.pointer == _finger) _forget();
      },
      child: widget.child,
    );
  }
}

/// A strip that one finger slides along.
class CameraSlide extends StatefulWidget {
  final VoidCallback onStart;

  /// So far up from where it went down.
  final ValueChanged<double> onSlide;
  final Widget child;
  const CameraSlide({super.key, required this.onStart, required this.onSlide, required this.child});

  @override
  State<CameraSlide> createState() => _CameraSlideState();
}

class _CameraSlideState extends State<CameraSlide> {
  int? _finger;
  double _from = 0;

  void _forget() => _finger = null;

  @override
  Widget build(BuildContext context) {
    final touches = _Touches.of(context);
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (e) {
        if (touches._several || touches._fingers.isNotEmpty) return;
        _finger = e.pointer;
        _from = e.position.dy;
        touches._callOff[e.pointer] = _forget;
        widget.onStart();
      },
      onPointerMove: (e) {
        if (e.pointer == _finger) widget.onSlide(_from - e.position.dy);
      },
      onPointerUp: (e) => _forget(),
      onPointerCancel: (e) => _forget(),
      child: widget.child,
    );
  }
}

/// A button on the camera's screen: pressed when the one finger on the
/// screen lifts from it.
class CameraButton extends StatefulWidget {
  final VoidCallback? onPressed;
  final String label;

  /// After it appeared, touches that begin within this time do nothing. For
  /// Stop, which takes the place of the button that started the video: the
  /// second half of a double tap must not end it.
  final Duration deadAtFirst;
  final Widget child;
  const CameraButton({super.key, required this.onPressed, required this.label, this.deadAtFirst = Duration.zero, required this.child});

  /// For Stop.
  static const Duration afterStart = Duration(milliseconds: 500);

  @override
  State<CameraButton> createState() => _CameraButtonState();
}

class _CameraButtonState extends State<CameraButton> {
  int? _finger;
  Timer? _dead;

  @override
  void initState() {
    super.initState();
    if (widget.deadAtFirst > Duration.zero) _dead = Timer(widget.deadAtFirst, () => _dead = null);
  }

  @override
  void dispose() {
    _dead?.cancel();
    super.dispose();
  }

  void _down(PointerDownEvent e) {
    if (_dead != null || _finger != null) return;
    _finger = e.pointer;
  }

  void _up(PointerUpEvent e) {
    if (e.pointer != _finger) return;
    _finger = null;
    if (_Touches.of(context)._several) return;
    if ((Offset.zero & context.size!).inflate(CameraTouches.slop).contains(e.localPosition)) widget.onPressed?.call();
  }

  @override
  Widget build(BuildContext context) {
    _Touches.of(context);
    return Semantics(
      button: true,
      label: widget.label,
      enabled: widget.onPressed != null,
      onTap: widget.onPressed,
      excludeSemantics: true,
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: _down,
        onPointerUp: _up,
        onPointerCancel: (e) {
          if (e.pointer == _finger) _finger = null;
        },
        child: widget.child,
      ),
    );
  }
}
