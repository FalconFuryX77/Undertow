import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../navigation/open_vault.dart';
import '../navigation/vault_routes.dart';
import '../providers/unlock_provider.dart';
import '../screens/lock_screen.dart';
import '../screens/setup_screen.dart';
import '../services/security_channel_service.dart';
import '../services/vault_service.dart';
import '../sync/outbox.dart';
import '../theme/app_fonts.dart';
import 'cover_camera_screen.dart';
import 'cover_settings.dart';
import 'cover_settings_screen.dart';
import 'cover_theme.dart';
import 'door.dart';
import 'gallery_source.dart';
import 'media_viewer_screen.dart';
import 'thumbs.dart';

/// Tests: the clock the two ways in read.
@visibleForTesting
DateTime Function() coverClock = DateTime.now;

/// The cover app: a gallery of the phone's own photos and videos, newest
/// first and grouped by day, with a camera, a viewer and the trimmer.
///
/// The ways in to the vault's PIN screen (see door.dart), both silent:
///  - by default, three quick taps on the title;
///  - if chosen inside the vault, the strip of ten recent pictures at the
///    top, each place tapped once in the user's own order. The title then
///    does nothing.
/// The strip is the same in both cases, and its taps never show anything:
/// no ripple, no sound, no vibration, no change on screen.
class GalleryHomeScreen extends StatefulWidget {
  const GalleryHomeScreen({super.key});

  @override
  State<GalleryHomeScreen> createState() => _GalleryHomeScreenState();
}

class _GalleryHomeScreenState extends State<GalleryHomeScreen> with WidgetsBindingObserver {
  static const int _pageSize = 240;

  final CoverSettings _settings = CoverSettings.instance;
  final TitleTaps _titleTaps = TitleTaps();
  StripDoor? _strip;
  List<int>? _stripFor;

  MediaAccess? _access;
  List<MediaItem> _items = const [];

  /// Whether a list was read since access was given. Until then no [_items]
  /// means "not known yet", not "none".
  bool _listRead = false;
  bool _loading = false;
  bool _more = true;
  bool _askedThisRun = false;
  final Set<MediaItem> _selected = {};
  StreamSubscription<Object?>? _unlockSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    SecurityChannelService.clearAll();
    _settings.addListener(_onSettings);
    if (!_settings.loaded) unawaited(_settings.load());
    _unlockSub = context.read<UnlockProvider>().onVaultUnlocked.listen((_) {
      if (!mounted) return;
      final nav = Navigator.of(context);
      nav.popUntil((route) => route.isFirst);
      openVaultHome(nav, open: context.read<VaultService>().isUnlocked);
    });
    unawaited(_start());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _settings.removeListener(_onSettings);
    _unlockSub?.cancel();
    super.dispose();
  }

  void _onSettings() {
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _titleTaps.reset();
      _strip?.reset();
    } else if (state == AppLifecycleState.resumed) {
      // Photos taken with another app, or access given in Settings.
      unawaited(_start(ask: false));
    }
  }

  // ─── Loading ───────────────────────────────────────────────────

  /// At the first open in a run, asks for access with Android's own prompt,
  /// as a gallery does.
  Future<void> _start({bool ask = true}) async {
    MediaAccess a;
    try {
      a = await Gallery.source.access();
      if (a == MediaAccess.none && ask && !_askedThisRun) {
        _askedThisRun = true;
        a = await Gallery.source.askAccess();
      }
    } catch (_) {
      a = MediaAccess.none;
    }
    if (!mounted) return;
    setState(() => _access = a);
    if (a == MediaAccess.all || a == MediaAccess.some) {
      await _reload();
    } else {
      setState(() {
        _items = const [];
        _listRead = false;
      });
    }
  }

  Future<void> _reload() async {
    try {
      final first = await Gallery.source.page(0, _pageSize);
      if (!mounted) return;
      setState(() {
        _items = first;
        _listRead = true;
        _more = first.length == _pageSize;
        _selected.retainAll(first.toSet());
      });
    } catch (_) {
      // Says nothing about the phone's pictures: what was known stays.
    }
  }

  Future<void> _loadMore() async {
    if (_loading || !_more) return;
    _loading = true;
    try {
      final next = await Gallery.source.page(_items.length, _pageSize);
      if (!mounted) return;
      setState(() {
        _items = [..._items, ...next];
        _more = next.length == _pageSize;
      });
    } catch (_) {
      _more = false;
    } finally {
      _loading = false;
    }
  }

  Future<void> _askAgain() async {
    if (_access == MediaAccess.blocked) {
      await Gallery.source.openSettings();
      return;
    }
    try {
      final a = await Gallery.source.askAccess();
      if (!mounted) return;
      setState(() => _access = a);
      if (a == MediaAccess.all || a == MediaAccess.some) await _reload();
    } catch (_) {}
  }

  // ─── The ways in ───────────────────────────────────────────────

  void _onTitleTap() {
    if (!_settings.loaded || _settings.stripDoor) return;
    if (_titleTaps.tap(coverClock())) _openVaultDoor();
  }

  void _onStripTap(int place) {
    if (!_settings.loaded) return;
    final order = _settings.doorOrder;
    if (order == null) return;
    if (_strip == null || _stripFor == null || !_sameOrder(_stripFor!, order)) {
      _strip = StripDoor(order);
      _stripFor = order;
    }
    if (_strip!.tap(place, coverClock())) _openVaultDoor();
  }

  static bool _sameOrder(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void _openVaultDoor() {
    // Erased (Stage 4d): the app is only the cover, and this does nothing.
    // Not known yet (just after start): nothing either, rather than a guess.
    final unlock = context.read<UnlockProvider>();
    if (!unlock.stateKnown || unlock.isErased) return;
    final setUp = unlock.isSetupComplete;
    Navigator.push(
      context,
      MaterialPageRoute(
        settings: RouteSettings(name: '$vaultRoutePrefix${setUp ? 'lock' : 'setup'}'),
        builder: (_) => setUp ? const LockScreen() : const SetupScreen(),
      ),
    );
  }

  // ─── Actions ───────────────────────────────────────────────────

  /// An ordinary "Clear cache": the thumbnails, decoded images, and (the
  /// quiet part) the queue that uploads while the vault is locked, with
  /// its login. Nothing in the vault or on the server is touched. The
  /// vault notices at its next unlock, and its next backup with a
  /// connection turns the old login off on the server and sets the queue
  /// up again by itself (since v3.3; see SYNC_DESIGN §9.1).
  Future<void> _clearCache() async {
    ThumbCache.clear();
    PaintingBinding.instance.imageCache.clear();
    setState(() {});
    try {
      await const PlatformOutbox().stop();
    } catch (_) {}
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Cache cleared')));
  }

  Future<void> _openItem(int index) async {
    final changed = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => MediaViewerScreen(items: _items, initial: index)),
    );
    if (changed == true && mounted) await _reload();
  }

  Future<void> _openCamera() async {
    await Navigator.push(context, MaterialPageRoute(builder: (_) => const CoverCameraScreen()));
    if (mounted && (_access == MediaAccess.all || _access == MediaAccess.some)) await _reload();
  }

  Future<void> _shareSelected() async {
    try {
      await Gallery.source.share(_selected.toList());
    } catch (_) {}
  }

  Future<void> _deleteSelected() async {
    final items = _selected.toList();
    if (items.isEmpty) return;
    if (!await mediaDeleteConfirmed(context, items.length)) return;
    bool done;
    try {
      done = await Gallery.source.delete(items);
    } catch (_) {
      done = false;
    }
    if (!mounted) return;
    if (done) {
      setState(_selected.clear);
      await _reload();
    }
  }

  // ─── Screen ────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _settings,
      builder: (context, _) => Theme(
        data: _settings.theme.palette.themeData(),
        child: Builder(builder: _scaffold),
      ),
    );
  }

  Widget _scaffold(BuildContext context) {
    final p = CoverPalette.of(context);
    final selecting = _selected.isNotEmpty;
    return PopScope(
      canPop: !selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && selecting) setState(_selected.clear);
      },
      child: Scaffold(
        appBar: selecting ? _selectionBar(p) : _titleBar(p),
        floatingActionButton: selecting
            ? null
            : FloatingActionButton(
                key: const Key('cover-camera'),
                tooltip: 'Camera',
                backgroundColor: p.accent,
                foregroundColor: p.onAccent,
                onPressed: _openCamera,
                child: const Icon(Icons.photo_camera_outlined),
              ),
        body: _body(p),
      ),
    );
  }

  PreferredSizeWidget _titleBar(CoverPalette p) => AppBar(
        title: GestureDetector(
          key: const Key('cover-title'),
          behavior: HitTestBehavior.opaque,
          onTap: _onTitleTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(_settings.skin.label),
          ),
        ),
        actions: [
          PopupMenuButton<String>(
            key: const Key('cover-menu'),
            icon: Icon(Icons.more_vert_rounded, color: p.ink2),
            onSelected: (v) {
              if (v == 'cache') unawaited(_clearCache());
              if (v == 'settings') {
                Navigator.push(context, MaterialPageRoute(builder: (_) => const CoverSettingsScreen()));
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(key: Key('cover-settings'), value: 'settings', child: Text('Settings')),
              PopupMenuItem(key: Key('cover-clear-cache'), value: 'cache', child: Text('Clear cache')),
            ],
          ),
        ],
      );

  PreferredSizeWidget _selectionBar(CoverPalette p) => AppBar(
        leading: IconButton(
          tooltip: 'Cancel',
          icon: const Icon(Icons.close_rounded),
          onPressed: () => setState(_selected.clear),
        ),
        title: Text('${_selected.length} selected', key: const Key('cover-selected-count')),
        actions: [
          IconButton(
            key: const Key('cover-share-selected'),
            tooltip: 'Share',
            icon: const Icon(Icons.share_outlined),
            onPressed: _shareSelected,
          ),
          IconButton(
            key: const Key('cover-delete-selected'),
            tooltip: 'Delete',
            icon: const Icon(Icons.delete_outline_rounded),
            onPressed: _deleteSelected,
          ),
        ],
      );

  Widget _body(CoverPalette p) {
    final a = _access;
    final strip = _RecentStrip(items: _items.take(StripDoor.places).toList(), onTap: _onStripTap);
    if (a == MediaAccess.none || a == MediaAccess.blocked) {
      return Column(children: [
        strip,
        Expanded(
          child: _Message(
            icon: Icons.photo_library_outlined,
            title: 'See your photos and videos here',
            text: a == MediaAccess.blocked
                ? 'Access to photos and videos is turned off for this app. You can turn it on in the phone\'s Settings.'
                : 'Allow access to the photos and videos on this phone to see them here.',
            action: a == MediaAccess.blocked ? 'Open Settings' : 'Allow access',
            actionKey: const Key('cover-allow'),
            onAction: _askAgain,
          ),
        ),
      ]);
    }
    if (!_listRead) {
      return Column(children: [strip, const Spacer()]);
    }
    if (_items.isEmpty) {
      return Column(children: [
        strip,
        const Expanded(
          child: _Message(
            icon: Icons.photo_outlined,
            title: 'No photos or videos yet',
            text: 'Photos and videos you take or save on this phone show up here.',
          ),
        ),
      ]);
    }
    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (n.metrics.extentAfter < 1500) unawaited(_loadMore());
        return false;
      },
      child: RefreshIndicator(
        color: p.accent,
        onRefresh: _reload,
        child: CustomScrollView(
          key: const Key('cover-grid'),
          slivers: [
            SliverToBoxAdapter(child: strip),
            for (final s in _sections()) ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 18, 16, 8),
                  child: Text(s.label, style: AppFonts.ui(fontSize: 14, fontWeight: FontWeight.w600, color: p.ink)),
                ),
              ),
              SliverGrid(
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 4,
                  mainAxisSpacing: 2,
                  crossAxisSpacing: 2,
                ),
                delegate: SliverChildBuilderDelegate(
                  (_, i) => _tile(p, s.start + i),
                  childCount: s.count,
                ),
              ),
            ],
            const SliverToBoxAdapter(child: SizedBox(height: 96)),
          ],
        ),
      ),
    );
  }

  List<({String label, int start, int count})> _sections() {
    final out = <({String label, int start, int count})>[];
    var start = 0;
    while (start < _items.length) {
      final day = _dayOf(_items[start].added);
      var end = start + 1;
      while (end < _items.length && _dayOf(_items[end].added) == day) {
        end++;
      }
      out.add((label: dayLabel(day, DateTime.now()), start: start, count: end - start));
      start = end;
    }
    return out;
  }

  static DateTime _dayOf(DateTime t) => DateTime(t.year, t.month, t.day);

  Widget _tile(CoverPalette p, int index) {
    final item = _items[index];
    final selected = _selected.contains(item);
    return GestureDetector(
      key: Key('cover-item-$index'),
      onTap: () {
        if (_selected.isNotEmpty) {
          setState(() => selected ? _selected.remove(item) : _selected.add(item));
        } else {
          unawaited(_openItem(index));
        }
      },
      onLongPress: () => setState(() => _selected.add(item)),
      child: Stack(
        fit: StackFit.expand,
        children: [
          MediaThumb(item),
          if (item.isVideo)
            Positioned(
              right: 4,
              bottom: 4,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.play_arrow_rounded, size: 14, color: Colors.white),
                Text(clockText(item.duration),
                    style: AppFonts.ui(fontSize: 11, color: Colors.white, fontWeight: FontWeight.w600)),
              ]),
            ),
          if (_selected.isNotEmpty)
            Container(
              color: selected ? Colors.black38 : null,
              alignment: Alignment.topRight,
              padding: const EdgeInsets.all(4),
              child: Icon(
                selected ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                size: 20,
                color: selected ? p.accent : Colors.white70,
              ),
            ),
        ],
      ),
    );
  }
}

/// The ten most recent pictures, in ten fixed places. Each place takes a
/// tap and shows nothing for it, whatever the tap means (see door.dart).
class _RecentStrip extends StatelessWidget {
  final List<MediaItem> items;
  final void Function(int place) onTap;
  const _RecentStrip({required this.items, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final p = CoverPalette.of(context);
    return Padding(
      key: const Key('cover-strip'),
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 0, 0, 6),
            child: Text('Recent', style: AppFonts.ui(fontSize: 13, color: p.ink2)),
          ),
          Row(
            children: [
              for (var i = 0; i < StripDoor.places; i++)
                Expanded(
                  child: GestureDetector(
                    key: Key('cover-strip-$i'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onTap(i),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 1.5),
                      child: AspectRatio(
                        aspectRatio: 1,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: MediaThumb(i < items.length ? items[i] : null),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Message extends StatelessWidget {
  final IconData icon;
  final String title;
  final String text;
  final String? action;
  final Key? actionKey;
  final VoidCallback? onAction;
  const _Message({
    required this.icon,
    required this.title,
    required this.text,
    this.action,
    this.actionKey,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    final p = CoverPalette.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 56, color: p.ink2),
            const SizedBox(height: 16),
            Text(title,
                textAlign: TextAlign.center,
                style: AppFonts.ui(fontSize: 18, fontWeight: FontWeight.w600, color: p.ink)),
            const SizedBox(height: 8),
            Text(text, textAlign: TextAlign.center, style: AppFonts.ui(fontSize: 14, color: p.ink2, height: 1.35)),
            if (action != null) ...[
              const SizedBox(height: 20),
              FilledButton(key: actionKey, onPressed: onAction, child: Text(action!)),
            ],
          ],
        ),
      ),
    );
  }
}

/// "Today", "Yesterday", "Mon 30 Nov", or "30 Nov 2025" for other years.
String dayLabel(DateTime day, DateTime now) {
  final today = DateTime(now.year, now.month, now.day);
  final d = DateTime(day.year, day.month, day.day);
  final diff = today.difference(d).inDays;
  if (diff == 0) return 'Today';
  if (diff == 1) return 'Yesterday';
  if (d.year == today.year) return DateFormat('EEE d MMM').format(d);
  return DateFormat('d MMM y').format(d);
}

String clockText(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(h > 0 ? 2 : 1, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}

/// Before Android 11 the system asks nothing for a delete: the gallery
/// asks itself, as galleries do there.
Future<bool> mediaDeleteConfirmed(BuildContext context, int count) async {
  bool system;
  try {
    system = await Gallery.source.systemConfirms;
  } catch (_) {
    system = false;
  }
  if (system) return true;
  if (!context.mounted) return false;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      content: Text(count == 1 ? 'Delete this item from the phone?' : 'Delete these $count items from the phone?'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        TextButton(key: const Key('cover-delete-confirm'), onPressed: () => Navigator.pop(ctx, true), child: const Text('Delete')),
      ],
    ),
  );
  return ok == true;
}
