import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../cover/cover_settings.dart';
import '../cover/door.dart';
import '../cover/skins.dart';
import '../theme/ui.dart';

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
  final Map<String, Uint8List?> _icons = {};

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
    for (final k in Skin.all) {
      final b = await Skins.icon(k);
      if (!mounted) return;
      setState(() => _icons[k.id] = b);
    }
  }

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
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(backgroundColor: Ui.raised, content: Text(msg)));
  }

  Future<void> _useTitle() async {
    await _settings.setDoor(null);
    if (mounted) setState(() {});
  }

  Future<void> _useStrip() async {
    final order = await Navigator.push<List<int>>(
      context,
      MaterialPageRoute(builder: (_) => const DoorSetupScreen()),
    );
    if (order == null || !mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('No other way in'),
        content: Text(
          'From now on only this order on the strip opens the lock screen; three taps on the title do nothing. '
          'If you forget the order, nothing can reset it, and this vault can no longer be opened on this phone. '
          'Only a backup, restored with your recovery code, would bring your files back.',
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
    final strip = _settings.stripDoor;
    return Scaffold(
      appBar: AppBar(title: const Text('Cover app')),
      body: ListView(
        padding: const EdgeInsets.only(top: 8, bottom: 24),
        children: [
          UiGroup(label: 'Name and icon in the launcher', children: [
            for (final k in Skin.all)
              ListTile(
                key: Key('skin-${k.id}'),
                leading: SizedBox(
                  width: 40,
                  height: 40,
                  child: _icons[k.id] == null ? null : Image.memory(_icons[k.id]!, gaplessPlayback: true),
                ),
                title: Text(k.label, style: Ui.body()),
                subtitle: _pending == k
                    ? Text('Shows after you leave the app', style: Ui.detail())
                    : null,
                trailing: (_pending ?? _current) == k ? const Icon(Icons.check_rounded, color: Ui.signal) : null,
                onTap: () => _chooseSkin(k),
              ),
          ]),
          Padding(
            padding: const EdgeInsets.fromLTRB(Ui.gutter, 0, Ui.gutter, 16),
            child: Text(
              'Only the launcher changes. Android\'s Settings and its permission prompts always call the app '
              '"${Skin.appName}". A new icon does not hide the app from a tool that scans phones: the app\'s '
              'package and signing certificate are the same on every phone.',
              style: Ui.detail(color: Ui.ink3),
            ),
          ),
          UiGroup(label: 'Way in to this lock screen', children: [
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
            padding: const EdgeInsets.fromLTRB(Ui.gutter, 0, Ui.gutter, 16),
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
      Navigator.pop(context, List<int>.of(_first));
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
