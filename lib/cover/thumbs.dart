import 'dart:typed_data';

import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';

import 'cover_theme.dart';
import 'gallery_source.dart';

/// Thumbnails in memory, the most recently used kept. "Clear cache" and a
/// lock empty it.
class ThumbCache {
  static const int max = 600;
  static final LinkedHashMap<String, Uint8List?> _cache = LinkedHashMap();
  static final Map<String, Future<Uint8List?>> _loading = {};

  static Uint8List? peek(MediaItem item) {
    final v = _cache.remove(item.uri);
    if (v != null) _cache[item.uri] = v;
    return v;
  }

  static bool has(MediaItem item) => _cache.containsKey(item.uri);

  static Future<Uint8List?> load(MediaItem item, {int size = 256}) {
    if (_cache.containsKey(item.uri)) return Future.value(peek(item));
    return _loading.putIfAbsent(item.uri, () async {
      Uint8List? bytes;
      try {
        bytes = await Gallery.source.thumbnail(item, size);
      } catch (_) {
        bytes = null;
      }
      _loading.remove(item.uri);
      _cache[item.uri] = bytes;
      while (_cache.length > max) {
        _cache.remove(_cache.keys.first);
      }
      return bytes;
    });
  }

  static void clear() {
    _cache.clear();
    _loading.clear();
  }
}

/// A picture's thumbnail, filling its box; a plain box until it arrives.
class MediaThumb extends StatefulWidget {
  final MediaItem? item;
  const MediaThumb(this.item, {super.key});

  @override
  State<MediaThumb> createState() => _ThumbState();
}

class _ThumbState extends State<MediaThumb> {
  Uint8List? _bytes;

  @override
  void initState() {
    super.initState();
    _fetch();
  }

  @override
  void didUpdateWidget(MediaThumb old) {
    super.didUpdateWidget(old);
    if (old.item != widget.item) {
      _bytes = null;
      _fetch();
    }
  }

  void _fetch() {
    final item = widget.item;
    if (item == null) return;
    final ready = ThumbCache.peek(item);
    if (ready != null) {
      _bytes = ready;
      return;
    }
    unawaited(ThumbCache.load(item).then((b) {
      if (mounted && widget.item == item && b != null) setState(() => _bytes = b);
    }));
  }

  @override
  Widget build(BuildContext context) {
    final p = CoverPalette.of(context);
    final b = _bytes;
    return Container(
      color: p.empty,
      child: b == null
          ? null
          : Image.memory(b, fit: BoxFit.cover, gaplessPlayback: true, width: double.infinity, height: double.infinity),
    );
  }
}
