import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../cover/cover_settings.dart';
import '../cover/door.dart';
import '../cover/skins.dart';
import '../navigation/vault_routes.dart';
import '../theme/app_fonts.dart';
import '../theme/ui.dart';
import 'settings_visit.dart';

/// Inside the vault: the cover app's name and icon in the launcher, and
/// its way in to this lock screen. The same for every vault on the phone.
class CoverChoicesScreen extends StatefulWidget {
  const CoverChoicesScreen({super.key});

  @override
  State<CoverChoicesScreen> createState() => _CoverChoicesScreenState();
}

class _CoverChoicesScreenState extends State<CoverChoicesScreen> {
  Skin _current = Skin.defaultSkin;
  Skin? _pending;

  /// Each skin's icon, asked for when its place in the grid is first built.
  final Map<String, Future<Uint8List?>> _icons = {};

  CoverSettings get _settings => CoverSettings.instance;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final s = await Skins.state();
    if (!mounted) return;
    setState(() {
      _current = s.current;
      _pending = s.pending;
    });
  }

  Future<Uint8List?> _icon(Skin k) => _icons[k.id] ??= Skins.icon(k, size: 168);

  Future<void> _chooseSkin(Skin k) async {
    try {
      await Skins.choose(k);
    } catch (_) {
      _toast("That couldn't be changed.");
      return;
    }
    if (!mounted) return;
    setState(() => _pending = k == _current ? null : k);
    if (k != _current) {
      _toast('${k.label} shows in the launcher after you leave the app. A shortcut on the home screen goes; add the new icon again.');
    }
  }

  void _toast(String msg) {
    sayInVault(context, SnackBar(backgroundColor: Ui.raised, content: Text(msg)));
  }

  Future<void> _useTitle() async {
    if (!await mayChangeSetting(context)) return;
    await _settings.setDoor(null);
    if (mounted) setState(() {});
  }

  Future<void> _useStrip() async {
    if (!await mayChangeSetting(context) || !mounted) return;
    final order = await pushVaultRoute<List<int>>(
      context,
      MaterialPageRoute(builder: (_) => const DoorSetupScreen()),
    );
    if (order == null || !mounted) return;
    final ok = await showVaultDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('No other way in'),
        content: Text(
          Tx.fromNowOnOnlyThisOrder,
          style: Ui.detail(),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(
            key: const Key('door-warning-ok'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Use the strip', style: TextStyle(color: Ui.alert)),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _settings.setDoor(order);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final chosen = _pending ?? _current;
    return Scaffold(
      appBar: AppBar(title: const Text('Cover app')),
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(child: _wayIn()),
          SliverToBoxAdapter(
            child: UiGroup(label: 'Name and icon in the launcher', margin: _groupMargin, children: [
              ListTile(
                key: const Key('skin-now'),
                leading: _SkinIcon(_icon(chosen), size: 40),
                title: Text(chosen.label, style: Ui.body()),
                subtitle: Text(_pending == null ? 'In the launcher now' : 'Shows after you leave the app', style: Ui.detail()),
              ),
            ]),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(Ui.gutter, 0, Ui.gutter, 16),
              child: Text(
                'Only the launcher changes. Android\'s Settings and its permission prompts always call the app '
                '"${Skin.appName}". A new icon does not hide the app from a tool that scans phones: the app\'s '
                'package and signing certificate are the same on every phone, and the names below can be read in '
                'the app\'s file.',
                style: Ui.detail(color: Ui.ink3),
              ),
            ),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(Ui.gutter - 8, 0, Ui.gutter - 8, 24),
            sliver: SliverGrid.builder(
              // Four across on a phone, more on a wider screen; the row
              // grows with the phone's text size.
              gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 100,
                mainAxisExtent: 76 + MediaQuery.textScalerOf(context).scale(34),
              ),
              itemCount: Skin.all.length,
              itemBuilder: (_, i) => _tile(Skin.all[i], chosen: Skin.all[i] == chosen),
            ),
          ),
        ],
      ),
    );
  }

  static const _groupMargin = EdgeInsets.fromLTRB(Ui.gutter, 0, Ui.gutter, 12);

  /// One skin: its icon over its name, as in a launcher.
  Widget _tile(Skin k, {required bool chosen}) => Semantics(
        button: true,
        selected: chosen,
        child: InkWell(
          key: Key('skin-${k.id}'),
          borderRadius: BorderRadius.circular(Ui.control),
          onTap: () => _chooseSkin(k),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
            child: Column(children: [
              Stack(clipBehavior: Clip.none, children: [
                _SkinIcon(_icon(k), size: 52),
                if (chosen)
                  const Positioned(
                    right: -5,
                    bottom: -5,
                    child: CircleAvatar(
                      radius: 11,
                      backgroundColor: Ui.canvas,
                      child: CircleAvatar(
                        radius: 9,
                        backgroundColor: Ui.signal,
                        child: Icon(Icons.check_rounded, size: 14, color: Ui.onSignal),
                      ),
                    ),
                  ),
              ]),
              const SizedBox(height: 8),
              Flexible(
                child: Text(
                  k.label,
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AppFonts.ui(fontSize: 12, height: 1.2, color: chosen ? Ui.ink : Ui.ink2),
                ),
              ),
            ]),
          ),
        ),
      );

  Widget _wayIn() {
    final strip = _settings.stripDoor;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          UiGroup(label: Tx.wayInToThisLockScreen, margin: _groupMargin, children: [
            UiRow(
              key: const Key('door-title'),
              title: 'Three quick taps on the title',
              detail: 'The default',
              chevron: false,
              trailing: strip ? null : const Icon(Icons.check_rounded, color: Ui.signal),
              onTap: strip ? _useTitle : null,
            ),
            UiRow(
              key: const Key('door-strip'),
              title: 'Ten taps on the Recent strip',
              detail: strip ? 'In your own order. Tap to set a new order.' : 'Each of its ten places once, in your own order',
              chevron: !strip,
              trailing: strip ? const Icon(Icons.check_rounded, color: Ui.signal) : null,
              onTap: _useStrip,
            ),
          ]),
          Padding(
            padding: const EdgeInsets.fromLTRB(Ui.gutter, 0, Ui.gutter, 24),
            child: Text(
              'Neither shows anything when tapped, right or wrong. The strip counts places, not pictures, so a '
              'new photo does not change the order. Pause no longer than five seconds between taps.',
              style: Ui.detail(color: Ui.ink3),
            ),
          ),
        ],
      ),
    );
  }
}

/// A skin's icon, or a quiet round place while Android draws it.
class _SkinIcon extends StatelessWidget {
  final Future<Uint8List?> icon;
  final double size;

  const _SkinIcon(this.icon, {required this.size});

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List?>(
        future: icon,
        builder: (_, s) => SizedBox.square(
          dimension: size,
          child: s.data == null
              ? const DecoratedBox(decoration: BoxDecoration(color: Ui.surface, shape: BoxShape.circle))
              : Image.memory(s.data!, gaplessPlayback: true, filterQuality: FilterQuality.medium),
        ),
      );
}

/// Setting the strip order: the ten places as on the strip, tapped in the
/// order to remember, then once more to confirm.
class DoorSetupScreen extends StatefulWidget {
  const DoorSetupScreen({super.key});

  @override
  State<DoorSetupScreen> createState() => _DoorSetupScreenState();
}

class _DoorSetupScreenState extends State<DoorSetupScreen> {
  final List<int> _first = [];
  final List<int> _second = [];
  bool _confirming = false;
  String? _problem;

  List<int> get _taps => _confirming ? _second : _first;

  void _tap(int place) {
    if (_taps.contains(place)) return;
    setState(() {
      _problem = null;
      _taps.add(place);
    });
    if (_taps.length < StripDoor.places) return;
    if (!_confirming) {
      setState(() => _confirming = true);
      return;
    }
    if (_sameOrder()) {
      popVaultRoute(context, List<int>.of(_first));
    } else {
      setState(() {
        _first.clear();
        _second.clear();
        _confirming = false;
        _problem = 'The two orders were different. Start again.';
      });
    }
  }

  bool _sameOrder() {
    for (var i = 0; i < StripDoor.places; i++) {
      if (_first[i] != _second[i]) return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Strip order')),
      body: Padding(
        padding: const EdgeInsets.all(Ui.gutter),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _confirming ? 'Tap them again, in the same order' : 'Tap all ten places in an order you will remember',
              style: Ui.heading(),
            ),
            const SizedBox(height: 10),
            Text(
              'These are the ten places of the Recent strip at the top of the gallery, from left to right. '
              'On the gallery they show your latest pictures, and nothing happens when you tap them.',
              style: Ui.detail(),
            ),
            const SizedBox(height: 24),
            Row(children: [
              for (var i = 0; i < StripDoor.places; i++)
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 1.5),
                    child: AspectRatio(
                      aspectRatio: 1,
                      child: InkWell(
                        key: Key('door-setup-$i'),
                        onTap: () => _tap(i),
                        child: Container(
                          decoration: BoxDecoration(color: Ui.raised, borderRadius: BorderRadius.circular(4)),
                          alignment: Alignment.center,
                          child: _taps.contains(i)
                              ? Text('${_taps.indexOf(i) + 1}', style: Ui.data(color: Ui.signal, size: 13))
                              : null,
                        ),
                      ),
                    ),
                  ),
                ),
            ]),
            const SizedBox(height: 16),
            Text('${_taps.length} of ${StripDoor.places}', style: Ui.data()),
            if (_problem != null) ...[
              const SizedBox(height: 12),
              Text(_problem!, key: const Key('door-setup-problem'), style: Ui.detail(color: Ui.alert)),
            ],
            const Spacer(),
            if (_taps.isNotEmpty)
              TextButton(
                onPressed: () => setState(() {
                  _first.clear();
                  _second.clear();
                  _confirming = false;
                }),
                child: const Text('Start again'),
              ),
          ],
        ),
      ),
    );
  }
}
