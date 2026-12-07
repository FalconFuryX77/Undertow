import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:video_player/video_player.dart';

import '../theme/app_fonts.dart';
import '../util/format.dart';
import 'cover_settings.dart';
import 'cover_theme.dart';
import 'gallery_home_screen.dart' show clockText, mediaDeleteConfirmed;
import 'gallery_source.dart';
import 'thumbs.dart';
import 'trim_editor_screen.dart';

/// One photo or video at a time, full screen: swipe between them, pinch or
/// double-tap to zoom a photo, play a video. Share, delete, details, and
/// Trim for a video. Pops true if anything changed.
class MediaViewerScreen extends StatefulWidget {
  final List<MediaItem> items;
  final int initial;
  const MediaViewerScreen({super.key, required this.items, required this.initial});

  @override
  State<MediaViewerScreen> createState() => _MediaViewerScreenState();
}

class _MediaViewerScreenState extends State<MediaViewerScreen> {
  late final List<MediaItem> _items = List.of(widget.items);
  late final PageController _pages = PageController(initialPage: widget.initial);
  late int _index = widget.initial;
  bool _chrome = true;
  bool _zoomed = false;
  bool _changed = false;

  MediaItem get _item => _items[_index];

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  Future<void> _share() async {
    try {
      await Gallery.source.share([_item]);
    } catch (_) {}
  }

  Future<void> _delete() async {
    final item = _item;
    if (!await mediaDeleteConfirmed(context, 1)) return;
    bool done;
    try {
      done = await Gallery.source.delete([item]);
    } catch (_) {
      done = false;
    }
    if (!done || !mounted) return;
    _changed = true;
    setState(() {
      _items.remove(item);
      if (_index >= _items.length) _index = _items.length - 1;
    });
    if (_items.isEmpty) Navigator.pop(context, true);
  }

  Future<void> _trim() async {
    final saved = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => TrimEditorScreen(uri: _item.uri)),
    );
    if (saved == true) _changed = true;
  }

  void _details() {
    final i = _item;
    final p = CoverPalette.of(context);
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Column(
            key: const Key('viewer-details'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Details', style: AppFonts.ui(fontSize: 18, fontWeight: FontWeight.w600, color: p.ink)),
              const SizedBox(height: 14),
              _fact(p, 'Name', i.name),
              _fact(p, 'Date', DateFormat('d MMM y, HH:mm').format(i.added)),
              if (i.width > 0) _fact(p, 'Size', '${i.width} × ${i.height}'),
              if (i.isVideo) _fact(p, 'Length', clockText(i.duration)),
              if (i.size > 0) _fact(p, 'File', formatBytes(i.size)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _fact(CoverPalette p, String k, String v) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(width: 72, child: Text(k, style: AppFonts.ui(fontSize: 14, color: p.ink2))),
          Expanded(child: Text(v, style: AppFonts.ui(fontSize: 14, color: p.ink))),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: CoverSettings.instance,
      builder: (context, _) => Theme(
        data: CoverSettings.instance.theme.palette.themeData(),
        child: Builder(builder: _screen),
      ),
    );
  }

  Widget _screen(BuildContext context) {
    final item = _items.isEmpty ? null : _item;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) Navigator.pop(context, _changed);
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        extendBodyBehindAppBar: true,
        appBar: _chrome
            ? AppBar(
                backgroundColor: Colors.black54,
                foregroundColor: Colors.white,
                leading: IconButton(
                  tooltip: 'Back',
                  icon: const Icon(Icons.arrow_back_rounded),
                  onPressed: () => Navigator.pop(context, _changed),
                ),
                title: item == null
                    ? null
                    : Text(DateFormat('d MMM y, HH:mm').format(item.added),
                        style: AppFonts.ui(fontSize: 15, color: Colors.white)),
              )
            : null,
        body: PageView.builder(
          key: const Key('viewer-pages'),
          controller: _pages,
          physics: _zoomed ? const NeverScrollableScrollPhysics() : const PageScrollPhysics(),
          itemCount: _items.length,
          onPageChanged: (i) => setState(() {
            _index = i;
            _zoomed = false;
          }),
          itemBuilder: (_, i) {
            final it = _items[i];
            return it.isVideo
                ? _VideoPage(key: ValueKey(it.uri), item: it, active: i == _index, onTap: _toggleChrome)
                : _PhotoPage(
                    key: ValueKey(it.uri),
                    item: it,
                    onTap: _toggleChrome,
                    onZoom: (z) {
                      if (z != _zoomed && mounted) setState(() => _zoomed = z);
                    },
                  );
          },
        ),
        bottomNavigationBar: _chrome && item != null
            ? Container(
                color: Colors.black54,
                child: SafeArea(
                  top: false,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      _action(const Key('viewer-share'), Icons.share_outlined, 'Share', _share),
                      if (item.isVideo) _action(const Key('viewer-trim'), Icons.content_cut_rounded, 'Trim', _trim),
                      _action(const Key('viewer-details-button'), Icons.info_outline_rounded, 'Details', _details),
                      _action(const Key('viewer-delete'), Icons.delete_outline_rounded, 'Delete', _delete),
                    ],
                  ),
                ),
              )
            : null,
      ),
    );
  }

  void _toggleChrome() => setState(() => _chrome = !_chrome);

  Widget _action(Key key, IconData icon, String label, VoidCallback onTap) => InkWell(
        key: key,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, color: Colors.white, size: 22),
            const SizedBox(height: 4),
            Text(label, style: AppFonts.ui(fontSize: 11, color: Colors.white70)),
          ]),
        ),
      );
}

/// A photo that can be zoomed: pinch, or double-tap.
class _PhotoPage extends StatefulWidget {
  final MediaItem item;
  final VoidCallback onTap;
  final ValueChanged<bool> onZoom;
  const _PhotoPage({super.key, required this.item, required this.onTap, required this.onZoom});

  @override
  State<_PhotoPage> createState() => _PhotoPageState();
}

class _PhotoPageState extends State<_PhotoPage> {
  final TransformationController _t = TransformationController();
  Uint8List? _full;
  bool _failed = false;
  TapDownDetails? _doubleTapAt;

  @override
  void initState() {
    super.initState();
    _t.addListener(_onTransform);
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final b = await Gallery.source.image(widget.item, 2560);
      if (mounted) setState(() => b == null ? _failed = true : _full = b);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  void _onTransform() => widget.onZoom(_t.value.getMaxScaleOnAxis() > 1.01);

  @override
  void dispose() {
    _t.removeListener(_onTransform);
    _t.dispose();
    super.dispose();
  }

  void _doubleTap() {
    if (_t.value.getMaxScaleOnAxis() > 1.01) {
      _t.value = Matrix4.identity();
      return;
    }
    final at = _doubleTapAt?.localPosition ?? Offset.zero;
    const s = 2.5;
    _t.value = Matrix4.identity()
      ..translateByDouble(-at.dx * (s - 1), -at.dy * (s - 1), 0, 1)
      ..scaleByDouble(s, s, 1, 1);
  }

  @override
  Widget build(BuildContext context) {
    final full = _full;
    final Widget picture;
    if (full != null) {
      picture = Image.memory(full, fit: BoxFit.contain, gaplessPlayback: true);
    } else if (_failed) {
      picture = Center(
        child: Text("This picture can't be shown.", style: AppFonts.ui(fontSize: 14, color: Colors.white70)),
      );
    } else {
      final thumb = ThumbCache.peek(widget.item);
      picture = thumb == null
          ? const SizedBox.expand()
          : Image.memory(thumb, fit: BoxFit.contain, gaplessPlayback: true);
    }
    return GestureDetector(
      onTap: widget.onTap,
      onDoubleTapDown: (d) => _doubleTapAt = d,
      onDoubleTap: _doubleTap,
      child: InteractiveViewer(
        transformationController: _t,
        minScale: 1,
        maxScale: 6,
        child: SizedBox.expand(child: picture),
      ),
    );
  }
}

/// A video: its thumbnail and a play button until played, then the player
/// with a bar to seek.
class _VideoPage extends StatefulWidget {
  final MediaItem item;
  final bool active;
  final VoidCallback onTap;
  const _VideoPage({super.key, required this.item, required this.active, required this.onTap});

  @override
  State<_VideoPage> createState() => _VideoPageState();
}

class _VideoPageState extends State<_VideoPage> {
  VideoPlayerController? _c;
  bool _failed = false;

  @override
  void didUpdateWidget(_VideoPage old) {
    super.didUpdateWidget(old);
    if (!widget.active) _c?.pause();
  }

  @override
  void dispose() {
    _c?.dispose();
    super.dispose();
  }

  Future<void> _play() async {
    var c = _c;
    if (c == null) {
      c = VideoPlayerController.contentUri(Uri.parse(widget.item.uri));
      try {
        await c.initialize();
      } catch (_) {
        await c.dispose();
        if (mounted) setState(() => _failed = true);
        return;
      }
      if (!mounted) {
        await c.dispose();
        return;
      }
      c.addListener(() {
        if (mounted) setState(() {});
      });
      setState(() => _c = c);
    }
    if (c.value.isPlaying) {
      await c.pause();
    } else {
      if (c.value.position >= c.value.duration) await c.seekTo(Duration.zero);
      await c.play();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = _c;
    final thumb = ThumbCache.peek(widget.item);
    return GestureDetector(
      onTap: widget.onTap,
      child: Container(
        color: Colors.black,
        child: Stack(
          alignment: Alignment.center,
          children: [
            if (c != null && c.value.isInitialized)
              Center(
                child: AspectRatio(
                  aspectRatio: c.value.aspectRatio <= 0 ? 16 / 9 : c.value.aspectRatio,
                  child: VideoPlayer(c),
                ),
              )
            else if (thumb != null)
              Positioned.fill(child: Image.memory(thumb, fit: BoxFit.contain, gaplessPlayback: true)),
            if (_failed)
              Text("This video can't be played.", style: AppFonts.ui(fontSize: 14, color: Colors.white70))
            else if (c == null || !c.value.isPlaying)
              IconButton(
                key: const Key('viewer-play'),
                iconSize: 72,
                tooltip: 'Play',
                icon: const Icon(Icons.play_circle_fill_rounded, color: Colors.white70),
                onPressed: _play,
              )
            else
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: _play,
                ),
              ),
            if (c != null && c.value.isInitialized)
              Positioned(
                left: 16,
                right: 16,
                bottom: 96,
                child: Row(children: [
                  Text(clockText(c.value.position), style: AppFonts.ui(fontSize: 12, color: Colors.white)),
                  const SizedBox(width: 10),
                  Expanded(
                    child: VideoProgressIndicator(
                      c,
                      allowScrubbing: true,
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      colors: VideoProgressColors(
                        playedColor: CoverPalette.of(context).accent,
                        bufferedColor: Colors.white24,
                        backgroundColor: Colors.white12,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(clockText(c.value.duration), style: AppFonts.ui(fontSize: 12, color: Colors.white)),
                ]),
              ),
          ],
        ),
      ),
    );
  }
}
