import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import '../camera/vault_camera.dart';
import '../theme/app_fonts.dart';
import 'gallery_source.dart';

/// The cover's camera: photos and videos saved to the phone's own gallery
/// (DCIM/Camera), as any camera app does. Nothing here touches the vault.
/// It never records where a photo was taken.
///
/// The camera permission is asked for when it first opens, the microphone
/// when a first video starts, each with Android's own prompt.
class CoverCameraScreen extends StatefulWidget {
  const CoverCameraScreen({super.key});

  @override
  State<CoverCameraScreen> createState() => _CoverCameraScreenState();
}

class _CoverCameraScreenState extends State<CoverCameraScreen> with WidgetsBindingObserver {
  CameraInfo? _camera;
  bool _front = false;
  bool _video = false;
  bool _torch = false;
  bool _busy = false;
  bool _recording = false;
  bool _flash = false;
  bool _noPermission = false;
  DateTime? _since;
  Timer? _tick;
  Uint8List? _last;
  String? _error;

  /// The opening of the camera going on now, if any.
  Object? _opening;

  /// The shutter was pressed during [_opening]: the press counts once the
  /// camera is ready. Forgotten as soon as anything comes between, so
  /// nothing is ever taken later or somewhere else.
  bool _pressedEarly = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _tick?.cancel();
    unawaited(_close());
    SystemChrome.setPreferredOrientations(const []);
    super.dispose();
  }

  /// Off screen the phone takes the camera back: let go of it (a video is
  /// finished and kept), and open it again on return.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _pressedEarly = false;
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _tick?.cancel();
      unawaited(_close());
      if (mounted) {
        setState(() {
          _camera = null;
          _recording = false;
        });
      }
    } else if (state == AppLifecycleState.resumed && _camera == null && !_noPermission) {
      unawaited(_open());
    }
  }

  Future<void> _close() async {
    try {
      if (_recording) await VaultCamera.stopPlainVideo();
    } catch (_) {}
    try {
      await VaultCamera.close();
    } catch (_) {}
  }

  Future<void> _start() async {
    PermissionStatus s;
    try {
      s = await Permission.camera.request();
    } catch (_) {
      s = PermissionStatus.denied;
    }
    if (!mounted) return;
    if (!s.isGranted) {
      setState(() => _noPermission = true);
      return;
    }
    await _open();
  }

  Future<void> _open() async {
    final opening = _opening = Object();
    _pressedEarly = false;
    var ready = false, pressed = false;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final c = await VaultCamera.open(front: _front, video: _video, located: false);
      if (!mounted) return;
      setState(() {
        _camera = c;
        _front = c.front;
        _torch = false;
      });
      // The press can still be forgotten while this waits.
      if (_opening == opening && _pressedEarly && !_video) await VaultCamera.settle();
      ready = true;
    } on PlatformException {
      if (mounted) setState(() => _error = "The camera couldn't start. Another app may be using it.");
    } catch (_) {
      if (mounted) setState(() => _error = "The camera couldn't start.");
    } finally {
      if (_opening == opening) { // no other one has begun since
        _opening = null;
        pressed = ready && _pressedEarly;
        _pressedEarly = false;
        if (mounted) setState(() => _busy = false);
      }
    }
    // A screen being closed is still mounted while it slides out.
    if (!pressed || !mounted || ModalRoute.of(context)?.isCurrent != true) return;
    await _shutter();
  }

  Future<void> _setMode(bool video) async {
    if (_busy || _recording || video == _video) return;
    setState(() => _video = video);
    await _open();
  }

  Future<void> _switchCamera() async {
    if (_busy || _recording) return;
    setState(() => _front = !_front);
    await _open();
  }

  Future<void> _toggleTorch() async {
    if (_busy) return;
    final on = await VaultCamera.torch(!_torch);
    if (mounted) setState(() => _torch = on);
  }

  Future<void> _shutter() async {
    if (_opening != null) {
      _pressedEarly = true;
      return;
    }
    if (_busy || _camera == null) return;
    if (!_video) return _takePhoto();
    if (_recording) return _stopVideo();
    return _startVideo();
  }

  Future<void> _takePhoto() async {
    setState(() {
      _busy = true;
      _flash = true;
    });
    Timer(const Duration(milliseconds: 120), () {
      if (mounted) setState(() => _flash = false);
    });
    try {
      final p = await VaultCamera.photo();
      await Gallery.source.savePhoto(p.data);
      if (mounted) setState(() => _last = p.data);
    } catch (_) {
      _say("The photo wasn't saved.");
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _startVideo() async {
    setState(() => _busy = true);
    try {
      bool mic;
      try {
        mic = (await Permission.microphone.request()).isGranted;
      } catch (_) {
        mic = false;
      }
      await VaultCamera.startPlainVideo(audio: mic);
      if (!mounted) return;
      setState(() {
        _recording = true;
        _since = DateTime.now();
      });
      _tick = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } catch (_) {
      _say("The video couldn't start.");
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _stopVideo() async {
    setState(() => _busy = true);
    _tick?.cancel();
    try {
      await VaultCamera.stopPlainVideo();
    } catch (_) {
      _say("The video wasn't saved.");
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _recording = false;
        });
      }
    }
  }

  void _say(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  String get _elapsed {
    final since = _since;
    if (since == null) return '00:00';
    final d = DateTime.now().difference(since);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(d.inMinutes)}:${two(d.inSeconds % 60)}';
  }

  Widget _preview(CameraInfo c) {
    Widget tex = Texture(textureId: c.textureId);
    final sideways = c.sensorOrientation % 180 != 0;
    final aspect = sideways ? c.height / c.width : c.width / c.height;
    if (!c.handlesRotation) {
      tex = RotatedBox(quarterTurns: c.sensorOrientation ~/ 90, child: tex);
      if (c.front) {
        tex = Transform(alignment: Alignment.center, transform: Matrix4.diagonal3Values(-1, 1, 1), child: tex);
      }
    }
    return AspectRatio(aspectRatio: aspect, child: tex);
  }

  Widget _mode(String label, bool video) {
    final selected = _video == video;
    return TextButton(
      key: Key('cover-camera-${label.toLowerCase()}'),
      onPressed: _recording ? null : () => _setMode(video),
      child: Text(
        label,
        style: AppFonts.ui(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          letterSpacing: 1.1,
          color: selected ? const Color(0xFFFFD54F) : Colors.white70,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = _camera;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: Row(children: [
                IconButton(
                  tooltip: 'Close',
                  icon: const Icon(Icons.close_rounded, color: Colors.white),
                  onPressed: () => Navigator.pop(context),
                ),
                const Spacer(),
                if (_recording)
                  Container(
                    key: const Key('cover-camera-timer'),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(color: const Color(0xFFD93A3A), borderRadius: BorderRadius.circular(8)),
                    child: Text(_elapsed, style: AppFonts.ui(fontSize: 13, color: Colors.white)),
                  ),
                const Spacer(),
                if (c?.hasFlash == true)
                  IconButton(
                    tooltip: _torch ? 'Light off' : 'Light on',
                    icon: Icon(_torch ? Icons.flash_on_rounded : Icons.flash_off_rounded, color: Colors.white),
                    onPressed: _toggleTorch,
                  )
                else
                  const SizedBox(width: 48),
              ]),
            ),
            Expanded(
              child: Stack(alignment: Alignment.center, children: [
                if (c != null) Center(child: _preview(c)),
                if (_noPermission)
                  Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Text('The camera needs your permission.',
                          textAlign: TextAlign.center, style: AppFonts.ui(fontSize: 16, color: Colors.white)),
                      const SizedBox(height: 16),
                      FilledButton(onPressed: openAppSettings, child: const Text('Open Settings')),
                    ]),
                  )
                else if (_error != null)
                  Padding(
                    padding: const EdgeInsets.all(32),
                    child: Text(_error!, textAlign: TextAlign.center, style: AppFonts.ui(fontSize: 14, color: Colors.white70)),
                  )
                else if (c == null)
                  const CircularProgressIndicator(color: Colors.white54),
                if (_flash) Positioned.fill(child: Container(color: Colors.white)),
              ]),
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [_mode('PHOTO', false), const SizedBox(width: 12), _mode('VIDEO', true)],
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 4, 24, 20),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  SizedBox(
                    width: 52,
                    height: 52,
                    child: _last == null
                        ? null
                        : ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: Image.memory(_last!, fit: BoxFit.cover, cacheWidth: 160, gaplessPlayback: true),
                          ),
                  ),
                  GestureDetector(
                    key: const Key('cover-camera-shutter'),
                    onTap: _shutter,
                    child: Container(
                      width: 74,
                      height: 74,
                      decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 4)),
                      alignment: Alignment.center,
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 150),
                        width: _recording ? 28 : 58,
                        height: _recording ? 28 : 58,
                        decoration: BoxDecoration(
                          color: _video ? const Color(0xFFD93A3A) : Colors.white,
                          borderRadius: BorderRadius.circular(_recording ? 6 : 29),
                        ),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 52,
                    child: c?.canSwitch == true
                        ? IconButton(
                            tooltip: 'Switch camera',
                            icon: const Icon(Icons.cameraswitch_rounded, color: Colors.white, size: 30),
                            onPressed: _recording ? null : _switchCamera,
                          )
                        : null,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
