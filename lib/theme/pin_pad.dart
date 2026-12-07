import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../vault/pin_policy.dart';
import 'ui.dart';

/// A PIN being typed, as bytes: never a Dart `String`, so there's no
/// immutable copy the app can't wipe. Holds at most [PinPolicy.maxLength]
/// bytes in one fixed buffer, zeroed as characters are deleted and when the
/// buffer is cleared or disposed.
class PinBuffer extends ChangeNotifier {
  /// [max]: the most it takes ([PinPolicy.maxNewLength] where a new PIN is
  /// chosen; the lock screen takes longer ones set earlier).
  PinBuffer({int max = PinPolicy.maxLength}) : _buf = Uint8List(max);
  final Uint8List _buf;
  int _len = 0;

  int get length => _len;
  bool get isEmpty => _len == 0;

  /// Tests: the whole backing buffer, to check it is wiped.
  @visibleForTesting
  Uint8List get debugStorage => _buf;

  void add(int byte) {
    if (_len >= _buf.length) return;
    _buf[_len++] = byte;
    notifyListeners();
  }

  void backspace() {
    if (_len == 0) return;
    _buf[--_len] = 0;
    notifyListeners();
  }

  void clear() {
    _buf.fillRange(0, _buf.length, 0);
    final had = _len != 0;
    _len = 0;
    if (had) notifyListeners();
  }

  /// A copy of exactly what was typed (the caller wipes it, see
  /// `CryptoPrimitives.wipe`); the buffer itself is cleared.
  Uint8List take() {
    final out = Uint8List.fromList(Uint8List.sublistView(_buf, 0, _len));
    clear();
    return out;
  }

  /// Whether [other] holds the same PIN. Compares bytes; makes no copies.
  bool sameAs(PinBuffer other) => samePin(Uint8List.sublistView(_buf, 0, _len), Uint8List.sublistView(other._buf, 0, other._len));

  @override
  void dispose() {
    _buf.fillRange(0, _buf.length, 0);
    _len = 0;
    super.dispose();
  }
}

/// How many characters were typed, as dots, and nothing else. Hidden from
/// accessibility services, like every code in the vault.
class PinDots extends StatelessWidget {
  final PinBuffer buffer;
  final String hint;
  final bool error;
  const PinDots({super.key, required this.buffer, this.hint = '', this.error = false});

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: ListenableBuilder(
        listenable: buffer,
        builder: (_, _) {
          if (buffer.isEmpty) {
            return SizedBox(
              height: 22,
              child: Text(hint, style: Ui.body(color: Ui.ink3, size: 15)),
            );
          }
          return SizedBox(
            height: 22,
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (var i = 0; i < buffer.length; i++)
                  Container(
                    width: 10,
                    height: 10,
                    margin: const EdgeInsets.only(top: 6),
                    decoration: BoxDecoration(
                      color: error ? Ui.alert : Ui.ink,
                      shape: BoxShape.circle,
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// One PIN entry box: a label, the dots, and whether the keypad types into
/// it now. Tapping it makes it the one the keypad types into.
class PinField extends StatelessWidget {
  final PinBuffer buffer;
  final String hint;
  final bool active;
  final bool error;
  final VoidCallback? onTap;
  const PinField({super.key, required this.buffer, required this.hint, this.active = true, this.error = false, this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
        decoration: BoxDecoration(
          color: Ui.raised,
          borderRadius: BorderRadius.circular(Ui.control),
          border: Border.all(
            color: error ? Ui.alert : (active ? Ui.ink3 : Colors.transparent),
            width: 1.2,
          ),
        ),
        child: PinDots(buffer: buffer, hint: hint, error: error),
      ),
    );
  }
}

enum _Mode { digits, letters, symbols }

/// The app's own keypad, for every PIN in the app: the phone's keyboard
/// app never sees a PIN, so it can't log or learn it.
///
/// Digits first; "abc" switches to letters and "#+=" to symbols, for
/// passphrases (printable ASCII only). A key gives no visual sign of being
/// pressed (no ripple, no highlight, no pop-up): a shoulder-surfer or a
/// screen recording sees only the number of dots. The keys carry no labels
/// for accessibility services, so nothing reads out what is typed.
class PinPad extends StatefulWidget {
  final PinBuffer buffer;
  final bool enabled;

  /// Whether the letter and symbol layouts are offered.
  final bool passphrase;

  const PinPad({super.key, required this.buffer, this.enabled = true, this.passphrase = true});

  @override
  State<PinPad> createState() => _PinPadState();
}

class _PinPadState extends State<PinPad> {
  _Mode _mode = _Mode.digits;
  bool _shift = false;

  static const _digits = [
    ['1', '2', '3'],
    ['4', '5', '6'],
    ['7', '8', '9'],
  ];
  static const _letters = [
    ['q', 'w', 'e', 'r', 't', 'y', 'u', 'i', 'o', 'p'],
    ['a', 's', 'd', 'f', 'g', 'h', 'j', 'k', 'l'],
    ['z', 'x', 'c', 'v', 'b', 'n', 'm'],
  ];
  static const _symbols = [
    ['!', '@', '#', r'$', '%', '^', '&', '*', '(', ')'],
    ['-', '_', '=', '+', '[', ']', '{', '}', ';', ':'],
    ["'", '"', ',', '.', '<', '>', '/', '?', r'\', '|'],
  ];

  void _type(String ch) {
    if (!widget.enabled) return;
    widget.buffer.add(ch.codeUnitAt(0));
    if (_shift) setState(() => _shift = false);
  }

  Widget _key(String id, Widget face, VoidCallback onTap, {int flex = 1, bool dim = false}) {
    return Expanded(
      flex: flex,
      child: Padding(
        padding: const EdgeInsets.all(3),
        // No InkWell: nothing on screen changes when a key is pressed.
        child: GestureDetector(
          key: Key(id),
          behavior: HitTestBehavior.opaque,
          onTap: widget.enabled ? onTap : null,
          child: Container(
            height: _mode == _Mode.digits ? 54 : 46,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: dim ? Ui.surface : Ui.raised,
              borderRadius: BorderRadius.circular(Ui.control),
            ),
            child: face,
          ),
        ),
      ),
    );
  }

  Widget _char(String ch) {
    final shown = _shift ? ch.toUpperCase() : ch;
    return _key(
      'pin-key-$shown',
      Text(shown, style: Ui.body(size: _mode == _Mode.digits ? 24 : 18, color: widget.enabled ? Ui.ink : Ui.ink3)),
      () => _type(shown),
    );
  }

  Widget _icon(String id, IconData icon, VoidCallback onTap, {int flex = 1}) =>
      _key(id, Icon(icon, size: 22, color: Ui.ink2), onTap, flex: flex, dim: true);

  Widget _label(String id, String text, VoidCallback onTap, {int flex = 1}) =>
      _key(id, Text(text, style: Ui.data(size: 14, color: Ui.ink2)), onTap, flex: flex, dim: true);

  Widget get _backspace => _icon('pin-backspace', Icons.backspace_outlined, () {
        if (widget.enabled) widget.buffer.backspace();
      });

  Widget get _space => _label('pin-key-space', 'space', () => _type(' '), flex: 4);

  void _setMode(_Mode m) => setState(() {
        _mode = m;
        _shift = false;
      });

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    switch (_mode) {
      case _Mode.digits:
        for (final r in _digits) {
          rows.add(Row(children: [for (final c in r) _char(c)]));
        }
        rows.add(Row(children: [
          if (widget.passphrase) _label('pin-mode-abc', 'abc', () => _setMode(_Mode.letters)) else const Expanded(child: SizedBox()),
          _char('0'),
          _backspace,
        ]));
      case _Mode.letters:
        rows.add(Row(children: [for (final c in _letters[0]) _char(c)]));
        rows.add(Row(children: [const Spacer(), for (final c in _letters[1]) _char(c), const Spacer()]));
        rows.add(Row(children: [
          _icon('pin-shift', _shift ? Icons.keyboard_capslock_rounded : Icons.arrow_upward_rounded, () => setState(() => _shift = !_shift), flex: 2),
          for (final c in _letters[2]) _char(c),
          _backspace,
        ]));
        rows.add(Row(children: [
          _label('pin-mode-123', '123', () => _setMode(_Mode.digits), flex: 2),
          _label('pin-mode-sym', '#+=', () => _setMode(_Mode.symbols), flex: 2),
          _space,
        ]));
      case _Mode.symbols:
        for (final r in _symbols) {
          rows.add(Row(children: [for (final c in r) _char(c)]));
        }
        rows.add(Row(children: [
          _label('pin-mode-abc', 'abc', () => _setMode(_Mode.letters), flex: 2),
          _char('~'),
          _char('`'),
          _space,
          _backspace,
        ]));
    }
    return ExcludeSemantics(child: Column(mainAxisSize: MainAxisSize.min, children: rows));
  }
}
