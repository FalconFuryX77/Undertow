import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';

import '../camera/camera_quality.dart';
import '../camera/time_left.dart';
import '../camera/vault_camera.dart';
import '../providers/unlock_provider.dart';
import '../providers/vault_provider.dart';
import '../recorder/vault_recorder.dart';
import '../services/vault_service.dart';
import '../theme/app_fonts.dart';
import '../theme/ui.dart';
import '../vault/vault_container.dart';

const _accent = Ui.ink2;

/// Asks for a permission without the vault locking while Android's prompt
/// is up.
Future<bool> ensurePermission(BuildContext context, Permission permission) async {
  final unlock = context.read<UnlockProvider>();
  final status = await unlock.withoutAutoLock(() => permission.request());
  return status.isGranted;
}

/// The in-vault camera: photos and videos go straight into the vault and
/// never into the phone's gallery. Photos are kept in memory until they're
/// stored, with their metadata (time, phone, settings and, if allowed, where)
/// kept as evidence of where they came from.
/// Videos are encrypted as they're recorded; leaving the screen or locking
/// stops a video, and it's kept.
class CameraScreen extends StatefulWidget {
  const CameraScreen({super.key});

  @override
  State<CameraScreen> createState() => _CameraScreenState();
}

class _CameraScreenState extends State<CameraScreen> with WidgetsBindingObserver {
  CameraInfo? _camera;
  bool _front = false;
  bool _video = false;
  bool _torch = false;
  bool _busy = false;
  bool _recording = false;
  bool _flash = false;
  DateTime? _recordingSince;
  Timer? _tick;

  /// How long a video can still be; null: not known (yet), or for photos.
  TimeLeft? _left;
  ({VaultRoom room, int? phoneFree})? _room;
  int _looks = 0;
  bool _looking = false;
  Completer<void>? _holdLock;

  /// The opening of the camera going on now, if any.
  Object? _opening;

  /// The shutter was pressed during [_opening], with this vault open: the
  /// press counts once the camera is ready. Forgotten as soon as anything
  /// comes between, so nothing is ever taken later or somewhere else.
  VaultSession? _pressedEarly;

  String? _message;
  bool _messageIsError = false;
  int _saved = 0;
  late final VaultProvider _vault;

  @override
  void initState() {
    super.initState();
    _vault = context.read<VaultProvider>();
    WidgetsBinding.instance.addObserver(this);
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _pressedEarly = null;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _tick?.cancel();
    final wasRecording = _recording;
    // Stops a video in progress (it's kept, encrypted) and frees the camera.
    VaultCamera.close().then((_) {
      if (wasRecording) unawaited(_vault.importRecordings(startedHere: true).catchError((Object _) => 0));
    }).catchError((Object _) {});
    _releaseLock();
    SystemChrome.setPreferredOrientations(const []);
    super.dispose();
  }

  void _say(String text, {bool error = false}) {
    if (!mounted) return;
    setState(() {
      _message = text;
      _messageIsError = error;
    });
  }

  Future<void> _start() async {
    if (!await ensurePermission(context, Permission.camera)) {
      _say('The camera permission is needed.', error: true);
      return;
    }
    // Optional: without it, photos and videos just don't record where.
    if (mounted) await ensurePermission(context, Permission.locationWhenInUse);
    await _open();
  }

  Future<void> _open() async {
    final opening = _opening = Object();
    _pressedEarly = null;
    var ready = false;
    VaultSession? pressedIn;
    setState(() => _busy = true);
    try {
      final c = await VaultCamera.open(front: _front, video: _video);
      if (!mounted) return;
      setState(() {
        _camera = c;
        _front = c.front;
        _torch = false;
        _message = null;
        _left = null;
      });
      if (_video) unawaited(_showRoom());
      // The press can still be forgotten while this waits.
      if (_opening == opening && _pressedEarly != null && !_video) await VaultCamera.settle();
      ready = true;
    } on PlatformException catch (e) {
      _say("The camera couldn't start: ${e.message}", error: true);
    } finally {
      if (_opening == opening) { // no other one has begun since
        _opening = null;
        if (ready) pressedIn = _pressedEarly;
        _pressedEarly = null;
        if (mounted) setState(() => _busy = false);
      }
    }
    if (pressedIn == null || !mounted) return;
    // A lock closes the vault first and takes this screen away after; a
    // screen being closed is still mounted while it slides out.
    if (!identical(context.read<VaultService>().session, pressedIn)) return;
    if (ModalRoute.of(context)?.isCurrent != true) return;
    await _shutter();
  }

  /// Before a video: how long one can be.
  Future<void> _showRoom() async {
    final c = _camera, v = c?.offers.videoLevels[CameraQuality.standard.video];
    if (v == null) return;
    try {
      final now = await _vault.roomNow();
      if (!mounted || now == null || _recording || !_video || !identical(_camera, c)) return;
      final free = now.phoneFree;
      // (What the camera said of it was true when it was opened.)
      final phone = free == null ? v.left : TimeLeft.phoneLasts(free: free, rate: v.rate);
      setState(() => _left = TimeLeft.of(rate: v.rate, phone: phone, room: now.room, phoneFree: free));
    } catch (e) {
      debugPrint('no time left to show: $e');
    }
  }

  /// Every second of a video: how long it can go on; and if it ended by
  /// itself, what there is of it moves in.
  Future<void> _look() async {
    if (_looking) return;
    _looking = true;
    try {
      final st = await VaultCamera.videoStatus();
      // The vault's room, less often: a large one takes a moment to count.
      if (_looks++ % 10 == 0) {
        final now = await _vault.roomNow();
        final free = now?.phoneFree;
        _room = now == null ? null : (room: now.room, phoneFree: free == null ? null : free + st.bytes);
      }
      if (!mounted || !_recording || _busy) return;
      if (st.ended != null) {
        unawaited(_stopVideo());
        return;
      }
      final r = _room;
      if (r == null) return;
      setState(() => _left = TimeLeft.of(rate: st.rate, phone: st.left, room: r.room, phoneFree: r.phoneFree, recorded: st.bytes));
    } catch (e) {
      debugPrint('no time left to show: $e');
    } finally {
      _looking = false;
    }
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
      _pressedEarly = context.read<VaultService>().session;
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
      // (The bytes arrive read-only from the platform channel, so they
      // can't be wiped here; the vault copy is encrypted at once.)
      if (await _vault.importPhoto(p.data) == null) {
        _say(_vault.waitingForRoom.value.forPhone ? Tx.phoneFullItWaits : Tx.noRoomItWaits, error: true);
        return;
      }
      _saved++;
      _say(p.located
          ? Tx.photoSavedToTheVaultWith
          : Tx.photoSavedToTheVaultNo);
    } catch (e) {
      _say("The photo wasn't saved: $e", error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _startVideo() async {
    final session = context.read<VaultService>().session;
    if (session == null) return;
    setState(() => _busy = true);
    try {
      final rate = _camera?.offers.videoLevels[CameraQuality.standard.video]?.rate, free = await _vault.phoneFree();
      if (rate != null && free != null) {
        final phone = TimeLeft.phoneLasts(free: free, rate: rate);
        if (!TimeLeft(phone).canRecord) {
          if (mounted) setState(() => _left = TimeLeft(phone)); // says so
          return;
        }
      }
      final mic = await ensurePermission(context, Permission.microphone);
      final pub = await RecordingKeys.publicKey(session);
      final started = await VaultCamera.startVideo(pub, audio: mic);
      _holdInactivityLock();
      if (!mounted) return;
      setState(() {
        _recording = true;
        _recordingSince = DateTime.now();
        _left = null;
      });
      _looks = 0;
      _tick = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        setState(() {});
        unawaited(_look());
      });
      _say(started.audio ? Tx.recordingEncryptedAsItGoes : 'Recording without sound (the microphone is busy or not allowed).');
    } catch (e) {
      _say("The video couldn't start: $e", error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _stopVideo() async {
    setState(() => _busy = true);
    _tick?.cancel();
    try {
      final r = await VaultCamera.stopVideo();
      if (mounted) {
        setState(() {
          _recording = false;
          _left = null;
        });
      }
      _say(Tx.savingTheVideoToTheVault);
      final moved = await _vault.importRecordings(startedHere: true);
      // Of this video only: others may wait as well.
      final parts = r?.ids.length ?? 1, waits = _vault.waitingOf(r?.ids ?? const []);
      if (waits > 0 && waits == parts) {
        _say(_vault.waitingForRoom.value.forPhone ? Tx.phoneFullItWaits : Tx.noRoomItWaits, error: true);
        return;
      }
      if (moved == 0) {
        _say(Tx.theVideoWasnTMovedIn, error: true);
        return;
      }
      _saved++;
      if (waits > 0) {
        final there = parts - waits;
        final rest = _vault.waitingForRoom.value.forPhone ? Tx.phoneFullRestWaits : Tx.noRoomRestWaits;
        _say(rest(there, parts, there == 1 ? 'is' : 'are', waits == 1 ? Tx.oneWaits : Tx.xWait(waits)), error: true);
        return;
      }
      _say(
        switch (r?.error) {
          null => parts > 1 ? Tx.videoSavedInXParts(parts) : Tx.videoSavedToTheVault,
          'storage almost full' => Tx.thePhoneIsFullVideoKept,
          final why => 'Video saved (it stopped early: $why).',
        },
        error: r?.error != null,
      );
    } catch (e) {
      _say(Tx.theVideoWasnTMovedIn, error: true);
    } finally {
      _releaseLock();
      if (mounted) {
        setState(() {
          _busy = false;
          _recording = false;
        });
        if (_video) unawaited(_showRoom());
      }
    }
  }

  /// Keeps the vault from locking for inactivity while a video records.
  void _holdInactivityLock() {
    if (_holdLock != null) return;
    final c = Completer<void>();
    _holdLock = c;
    unawaited(context.read<UnlockProvider>().holdingInactivityLock(() => c.future));
  }

  void _releaseLock() {
    final c = _holdLock;
    _holdLock = null;
    if (c != null && !c.isCompleted) c.complete();
  }

  String get _elapsed {
    final since = _recordingSince;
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

  Widget _modeButton(String label, bool video) {
    final selected = _video == video;
    return TextButton(
      key: Key('camera-mode-${label.toLowerCase()}'),
      onPressed: _recording ? null : () => _setMode(video),
      child: Text(
        label,
        style: AppFonts.ui(
          fontSize: 13,
          fontWeight: selected ? FontWeight.w500 : FontWeight.w500,
          color: selected ? _accent : Ui.ink2,
          letterSpacing: 1.2,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = _camera;
    return ValueListenableBuilder<double?>(
      valueListenable: _vault.videoProgress,
      builder: (context, progress, _) => Scaffold(
        backgroundColor: Colors.black,
        body: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Row(
                  children: [
                    IconButton(
                      tooltip: 'Close camera',
                      icon: const Icon(Icons.close_rounded, color: Ui.ink),
                      onPressed: () => Navigator.pop(context),
                    ),
                    const Spacer(),
                    if (_recording)
                      Container(
                        key: const Key('camera-timer'),
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(color: Ui.alert, borderRadius: BorderRadius.circular(8)),
                        child: Text(_elapsed, style: AppFonts.firaCode(fontSize: 13, color: Ui.ink)),
                      ),
                    const Spacer(),
                    if (c?.hasFlash == true)
                      IconButton(
                        key: const Key('camera-torch'),
                        tooltip: _torch ? 'Turn the light off' : 'Turn the light on',
                        icon: Icon(_torch ? Icons.flash_on_rounded : Icons.flash_off_rounded, color: Ui.ink),
                        onPressed: _toggleTorch,
                      )
                    else
                      const SizedBox(width: 48),
                  ],
                ),
              ),
              Expanded(
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    if (c != null) Center(child: _preview(c)),
                    if (c == null && _message == null) const CircularProgressIndicator(color: _accent),
                    if (_flash) Positioned.fill(child: Container(color: Ui.ink)),
                    if (progress != null)
                      Positioned.fill(
                        child: Container(
                          color: Colors.black87,
                          alignment: Alignment.center,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                width: 200,
                                child: LinearProgressIndicator(value: progress, color: _accent),
                              ),
                              const SizedBox(height: 12),
                              Text(Tx.movingTheVideoIntoTheVault,
                                  style: AppFonts.ui(fontSize: 13, color: Ui.ink2)),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              if (_message != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: Text(
                    _message!,
                    key: const Key('camera-status'),
                    textAlign: TextAlign.center,
                    style: AppFonts.ui(fontSize: 12, color: _messageIsError ? Ui.alert : Ui.ink2),
                  ),
                ),
              if (_left case final left? when _video)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: Text(
                    left.text(recording: _recording),
                    key: const Key('camera-time-left'),
                    textAlign: TextAlign.center,
                    style: AppFonts.ui(
                      fontSize: 12,
                      color: switch (left.tone(recording: _recording)) {
                        LeftTone.plenty => Ui.ink2,
                        LeftTone.soon => Ui.signal,
                        LeftTone.last => Ui.alert,
                      },
                    ),
                  ),
                ),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [_modeButton('PHOTO', false), const SizedBox(width: 12), _modeButton('VIDEO', true)],
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 4, 24, 20),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    SizedBox(
                      width: 56,
                      child: Text(
                        _saved == 0 ? '' : '$_saved saved',
                        key: const Key('camera-saved'),
                        style: AppFonts.ui(fontSize: 11, color: Ui.ink2),
                      ),
                    ),
                    GestureDetector(
                      key: const Key('camera-shutter'),
                      onTap: _shutter,
                      child: Container(
                        width: 74,
                        height: 74,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: Ui.ink, width: 4),
                        ),
                        alignment: Alignment.center,
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 150),
                          width: _recording ? 28 : 58,
                          height: _recording ? 28 : 58,
                          decoration: BoxDecoration(
                            color: _video ? Ui.alert : Ui.ink,
                            borderRadius: BorderRadius.circular(_recording ? 6 : 29),
                          ),
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 56,
                      child: c?.canSwitch == true
                          ? IconButton(
                              key: const Key('camera-switch'),
                              tooltip: 'Switch camera',
                              icon: const Icon(Icons.cameraswitch_rounded, color: Ui.ink, size: 30),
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
      ),
    );
  }
}
