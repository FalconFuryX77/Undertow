import 'package:flutter/widgets.dart';

/// A code that must be read by eye only: the recovery code, a transfer code.
///
/// It is left out of what the phone tells accessibility services, so an app
/// granted that permission can't read it off the screen, and a screen
/// reader says nothing at all for it: nothing in the vault is read aloud.
class HiddenCode extends StatelessWidget {
  final String code;
  final TextStyle style;
  const HiddenCode(this.code, {super.key, required this.style});

  @override
  Widget build(BuildContext context) => ExcludeSemantics(child: Text(code, style: style));
}
