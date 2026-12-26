import 'dart:async';

import 'package:flutter/material.dart';

/// Hiding the phone's status bar frees the edge it was on, and [child] would
/// move up for it. The same edges are kept free for as long as it is
/// [hidden], and until it has had time to come back.
class SameFrame extends StatefulWidget {
  final bool hidden;
  final Widget child;
  const SameFrame({super.key, required this.hidden, required this.child});

  @override
  State<SameFrame> createState() => _SameFrameState();
}

class _SameFrameState extends State<SameFrame> {
  static const Duration _back = Duration(seconds: 1);

  /// With the bar there.
  EdgeInsets? _seen;
  bool _keep = false;
  Timer? _release;

  @override
  void didUpdateWidget(SameFrame old) {
    super.didUpdateWidget(old);
    if (widget.hidden == old.hidden) return;
    _release?.cancel();
    _keep = true;
    if (!widget.hidden) {
      _release = Timer(_back, () {
        if (mounted) setState(() => _keep = false);
      });
    }
  }

  @override
  void dispose() {
    _release?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final now = MediaQuery.of(context);
    if (!_keep) _seen = now.padding;
    final free = _seen ?? now.padding;
    return MediaQuery(data: now.copyWith(padding: free, viewPadding: free), child: widget.child);
  }
}
