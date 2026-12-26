import 'dart:async';

import 'package:flutter/material.dart';

/// Hiding the phone's bars gives the app more room, and [child] would move
/// for it. It stays as large, with the same edges kept free, for as long as
/// they are [hidden], and until they have had time to come back.
class SameFrame extends StatefulWidget {
  final bool hidden;
  final Widget child;
  const SameFrame({super.key, required this.hidden, required this.child});

  @override
  State<SameFrame> createState() => _SameFrameState();
}

class _SameFrameState extends State<SameFrame> {
  static const Duration _back = Duration(seconds: 1);

  /// With the bars there.
  ({Size size, EdgeInsets free})? _seen;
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
    if (!_keep) _seen = (size: now.size, free: now.padding);
    final (:size, :free) = _seen ?? (size: now.size, free: now.padding);
    return Align(
      alignment: Alignment.topLeft,
      child: SizedBox.fromSize(
        size: size,
        child: MediaQuery(data: now.copyWith(size: size, padding: free, viewPadding: free), child: widget.child),
      ),
    );
  }
}
