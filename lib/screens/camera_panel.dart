import 'package:gesture_unlock/text/texts.g.dart';
import 'package:flutter/material.dart';

import '../camera/camera_choices.dart';
import '../camera/camera_quality.dart';
import '../camera/time_left.dart';
import '../camera/vault_camera.dart';
import '../theme/ui.dart';

/// "900 MB", of a video at so many bytes a second: two figures, as it is an
/// estimate.
String perMinute(int rate) {
  var mb = rate * 60 / 1e6, tens = 1.0;
  while (mb / tens >= 100) {
    tens *= 10;
  }
  mb = (mb / tens).round() * tens;
  return mb >= 1000 ? '${(mb / 1000).toStringAsFixed(1)} GB' : '${mb.round()} MB';
}

/// "12 MP", of a photo.
String megapixels(({int width, int height}) s) {
  final mp = s.width * s.height / 1e6;
  return mp < 9.5 ? '${mp.toStringAsFixed(1).replaceFirst('.0', '')} MP' : '${mp.round()} MP';
}

/// The camera's settings, over the lower part of its picture: large tiles,
/// each tap goes to the next choice. What this phone can't do isn't there.
class CameraPanel extends StatelessWidget {
  final CameraInfo camera;
  final CameraQuality quality;
  final CameraChoices choices;

  /// The oldest recordings give way when everything is full.
  final bool overwriting;

  /// How long a video at each level can be, once it is known.
  final Map<String, TimeLeft> left;

  /// How large a photo during a video at each level is; null: none. Those
  /// not asked for yet are missing.
  final Map<String, ({int width, int height})?> photos;
  final String flash;
  final int brightness;
  final ValueChanged<CameraQuality> onQuality;
  final ValueChanged<CameraChoices> onChoices;
  final ValueChanged<bool> onOverwriting;
  final VoidCallback onSwitch;
  final ValueChanged<String> onFlash;
  final ValueChanged<int> onBrightness;
  final VoidCallback onDone;

  const CameraPanel({
    super.key,
    required this.camera,
    required this.quality,
    required this.choices,
    required this.overwriting,
    required this.left,
    required this.photos,
    required this.flash,
    required this.brightness,
    required this.onQuality,
    required this.onChoices,
    required this.onOverwriting,
    required this.onSwitch,
    required this.onFlash,
    required this.onBrightness,
    required this.onDone,
  });

  static const _videoNames = {'best': 'Best', 'high': 'High', 'standard': 'Standard', 'small': 'Small'};
  static const _photoNames = {'small': 'Small', 'standard': 'Standard', 'full': 'Full'};
  static const _flashNames = {'off': 'Off', 'auto': 'Auto', 'on': 'On'};

  Widget _heading(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
        child: Text(text, style: Ui.label()),
      );

  Widget _tapChoice() => _threeTiles([
        for (final (t, name) in [
          (PictureTap.video, Tx.startsAVideo),
          (PictureTap.photo, Tx.takesAPhoto),
          (PictureTap.focus, Tx.onlyFocuses),
        ])
          _Tile(
            key: Key('camera-tap-${t.name}'),
            on: choices.tap == t,
            onTap: () => onChoices(choices.copyWith(tap: t)),
            child: Text(name, style: Ui.body(size: 15, color: choices.tap == t ? Ui.onSignal : Ui.ink)),
          ),
      ]);

  Widget _threeTiles(List<Widget> tiles) => IntrinsicHeight(
        child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (final (i, t) in tiles.indexed) ...[if (i > 0) const SizedBox(width: 8), Expanded(child: t)],
        ]),
      );

  Widget _level(String id, VideoLevelInfo v) {
    final on = quality.video == id;
    final time = left[id];
    final shape = v.height >= 2160 ? '4K' : '${v.height}p';
    final what = [
      Tx.xVideo(shape),
      if (v.fps > 30) Tx.smootherMotion,
      if (v.stereo) Tx.stereoSound,
      if (v.tenBit) Tx.tenBitColour,
    ].join(', ');
    final photo = photos[id];
    return _Tile(
      key: Key('camera-video-$id'),
      on: on,
      onTap: () => onQuality(quality.copyWith(video: id)),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(_videoNames[id]!, style: Ui.body(color: on ? Ui.onSignal : Ui.ink)),
            const SizedBox(height: 2),
            Text(what, style: Ui.detail(color: on ? Ui.onSignal : Ui.ink2)),
            if (photos.containsKey(id))
              Text(
                // No line break between the number and its unit.
                photo == null ? Tx.noPhotosWhileFilming : Tx.photoWhileFilmingX(megapixels(photo).replaceFirst(' ', '\u00a0')),
                key: Key('camera-video-$id-photo'),
                style: Ui.detail(color: on ? Ui.onSignal : Ui.ink2),
              ),
          ]),
        ),
        const SizedBox(width: 8),
        Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Text(Tx.xAMinute(perMinute(v.rate)), style: Ui.data(color: on ? Ui.onSignal : Ui.ink)),
          const SizedBox(height: 4),
          if (time != null)
            Text(time.short(recording: true), key: Key('camera-video-$id-left'), style: Ui.data(color: on ? Ui.onSignal : Ui.ink2)),
        ]),
      ]),
    );
  }

  Widget _switch(String key, String title, String detail, bool on, ValueChanged<bool> set) => _Tile(
        key: Key(key),
        on: on,
        onTap: () => set(!on),
        child: Row(children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: Ui.body(color: on ? Ui.onSignal : Ui.ink)),
              if (detail.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(detail, style: Ui.detail(color: on ? Ui.onSignal : Ui.ink2)),
              ],
            ]),
          ),
          const SizedBox(width: 12),
          Text(on ? 'On' : 'Off', style: Ui.button(color: on ? Ui.onSignal : Ui.ink2)),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    final o = camera.offers;
    return Container(
      key: const Key('camera-panel'),
      constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .74),
      decoration: const BoxDecoration(color: Ui.surface, borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              _heading(Tx.tapOnThePicture),
              _tapChoice(),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text(Tx.whileRecordingATapTakesAPhoto, style: Ui.detail()),
              ),
              _heading('Video'),
              for (final id in _videoNames.keys)
                if (o.videoLevels[id] case final v?) _level(id, v),
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 0, 4, 0),
                child: Text(Tx.cameraQualityForKeysToo, style: Ui.detail()),
              ),
              _heading('Photo'),
              _threeTiles([
                for (final id in _photoNames.keys)
                  _Tile(
                    key: Key('camera-photo-$id'),
                    on: quality.photo == id,
                    onTap: () => onQuality(quality.copyWith(photo: id)),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(_photoNames[id]!, style: Ui.body(size: 15, color: quality.photo == id ? Ui.onSignal : Ui.ink)),
                      if (o.photoLevels[id] case final s?)
                        Text(megapixels(s), style: Ui.data(color: quality.photo == id ? Ui.onSignal : Ui.ink2)),
                    ]),
                  ),
              ]),
              if (camera.hasFlash)
                _Tile(
                  key: const Key('camera-flash'),
                  on: flash != 'off',
                  onTap: () => onFlash(switch (flash) { 'off' => 'auto', 'auto' => 'on', _ => 'off' }),
                  child: Row(children: [
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(Tx.flashForPhotos, style: Ui.body(color: flash != 'off' ? Ui.onSignal : Ui.ink)),
                        const SizedBox(height: 2),
                        Text(Tx.flashForPhotosDetail, style: Ui.detail(color: flash != 'off' ? Ui.onSignal : Ui.ink2)),
                      ]),
                    ),
                    const SizedBox(width: 12),
                    Text(_flashNames[flash] ?? 'Off', style: Ui.button(color: flash != 'off' ? Ui.onSignal : Ui.ink2)),
                  ]),
                ),
              if (o.raw case final r?)
                _switch('camera-raw', Tx.rawPhotoToo, Tx.rawPhotoTooDetail('${(r.width * r.height * 2 / 1e6).round()} MB'), quality.raw,
                    (v) => onQuality(quality.copyWith(raw: v))),
              _heading('Picture'),
              if (o.lessProcessed)
                _switch('camera-less', Tx.lessProcessing, Tx.lessProcessingDetail, quality.lessProcessed,
                    (v) => onQuality(quality.copyWith(lessProcessed: v))),
              if (o.tenBit)
                _switch('camera-ten', Tx.tenBitColour, Tx.tenBitColourDetail, quality.tenBit, (v) => onQuality(quality.copyWith(tenBit: v))),
              if (camera.canSwitch)
                _Tile(
                  key: const Key('camera-switch'),
                  onTap: onSwitch,
                  child: Row(children: [
                    Expanded(child: Text('Camera', style: Ui.body())),
                    Text(camera.front ? 'Front' : 'Back', style: Ui.button(color: Ui.ink)),
                    const SizedBox(width: 8),
                    const Icon(Icons.cameraswitch_rounded, size: 20, color: Ui.ink2),
                  ]),
                ),
              if (o.brightnessMax > o.brightnessMin)
                Row(children: [
                  const SizedBox(width: 4),
                  const Icon(Icons.brightness_6_rounded, size: 20, color: Ui.ink2),
                  Expanded(
                    child: Slider(
                      key: const Key('camera-brightness'),
                      min: o.brightnessMin.toDouble(),
                      max: o.brightnessMax.toDouble(),
                      divisions: o.brightnessMax - o.brightnessMin,
                      value: brightness.clamp(o.brightnessMin, o.brightnessMax).toDouble(),
                      onChanged: (v) => onBrightness(v.round()),
                    ),
                  ),
                  SizedBox(
                    width: 44,
                    child: Text(
                      brightness == 0 ? '0' : '${brightness > 0 ? '+' : ''}${(brightness * o.brightnessStep).toStringAsFixed(1)}',
                      textAlign: TextAlign.right,
                      style: Ui.data(size: 13),
                    ),
                  ),
                ]),
              _heading('Recording'),
              _switch('camera-at-once', Tx.atOnce, Tx.atOnceDetail, choices.recordAtOnce,
                  (v) => onChoices(choices.copyWith(recordAtOnce: v))),
              _switch('camera-before', Tx.secondsBefore, Tx.secondsBeforeDetail, choices.secondsBefore,
                  (v) => onChoices(choices.copyWith(secondsBefore: v))),
              _switch('camera-overwrite', Tx.replaceWhenFull, Tx.replaceWhenFullDetail, overwriting, onOverwriting),
              _switch('camera-buzz', Tx.buzzAtStartAndStop, '', choices.buzz, (v) => onChoices(choices.copyWith(buzz: v))),
            ]),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 14, 14),
          child: SizedBox(
            height: 56,
            child: FilledButton(
              key: const Key('camera-panel-done'),
              style: FilledButton.styleFrom(
                backgroundColor: Ui.ink,
                foregroundColor: Ui.canvas,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(Ui.radius)),
              ),
              onPressed: onDone,
              child: Text('Done', style: Ui.button(color: Ui.canvas)),
            ),
          ),
        ),
      ]),
    );
  }
}

/// A large tile: amber when it is on.
class _Tile extends StatelessWidget {
  final bool on;
  final VoidCallback onTap;
  final Widget child;
  const _Tile({super.key, this.on = false, required this.onTap, required this.child});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Material(
          color: on ? Ui.signal : Ui.raised,
          borderRadius: BorderRadius.circular(Ui.radius),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () {
              Ui.tick();
              onTap();
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 60),
              child: Padding(padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12), child: child),
            ),
          ),
        ),
      );
}
