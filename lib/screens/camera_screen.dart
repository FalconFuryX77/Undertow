import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';
import 'package:vibration/vibration.dart';

import '../camera/camera_choices.dart';
import '../camera/camera_quality.dart';
import '../camera/camera_zoom.dart';
import '../camera/picture_touch.dart';
import '../camera/same_frame.dart';
import '../camera/time_left.dart';
import '../camera/vault_camera.dart';
import '../navigation/vault_routes.dart';
import '../providers/unlock_provider.dart';
import '../providers/vault_provider.dart';
import '../recorder/overwrite.dart';
import '../recorder/vault_recorder.dart';
import '../services/security_channel_service.dart';
import '../services/vault_service.dart';
import '../theme/phone_bars.dart';
import '../theme/ui.dart';
import '../vault/vault_container.dart';
import 'camera_panel.dart';
import 'make_room.dart';
import 'overwrite_sheet.dart';
import 'settings_visit.dart';

/// Asks for a permission without the vault locking while Android's prompt
/// is up.
Future<bool> ensurePermission(BuildContext context, Permission permission) async {
  final unlock = context.read<UnlockProvider>();
  final status = await unlock.withoutAutoLock(() => permission.request());
  return status.isGranted;
}

enum _Shot { photo, video }

/// The in-vault camera: photos and videos go straight into the vault and
/// never into the phone's gallery. Photos are kept in memory until they're
/// stored, with their metadata (time, phone, settings and, if allowed, where)
/// kept as evidence of where they came from.
/// Videos are encrypted as they're recorded; leaving the screen or locking
/// stops a video, and it's kept.
///
/// Both at once, without modes: Photo and Video side by side, and a tap on
/// the picture does what the vault's owner chose ([CameraChoices]). While a
/// video runs, only Stop, or leaving, ends it. See docs/CAMERA_DESIGN.md.
class CameraScreen extends StatefulWidget {
  const CameraScreen({super.key});

  /// A video that was stopped is still use of the vault while it is being
  /// finished, but no longer than this: a camera that hangs can't hold the
  /// vault open. A little over what the phone's side allows itself: 1.5 s for
  /// a last photo (LAST_SHOT_MS, VaultCamera.kt), 15 + 25 s for the file
  /// (VideoRecorder.stop) and 10 s until the camera shows its picture again
  /// (VaultCamera.startSession). A camera that hangs may be tried several
  /// times there; that isn't waited for, the file is finished by then.
  static const finishing = Duration(seconds: 60);

  @override
  State<CameraScreen> createState() => _CameraScreenState();
}

class _CameraScreenState extends State<CameraScreen> with WidgetsBindingObserver {
  CameraInfo? _camera;
  CameraQuality _quality = CameraQuality.standard;
  CameraChoices _choices = const CameraChoices();
  bool _front = false;

  /// A lens that is a camera of its own; null: the usual one.
  String? _lens;

  // Off whenever the screen opens; kept while it is open.
  bool _light = false;
  String _flash = 'off';
  int _brightness = 0;

  /// The zoom, counted from the usual lens ([CameraZoom]); null: as the
  /// camera opens.
  double? _zoom;
  double _zoomFrom = 1;

  /// Where the picture is focused and held, from 0 to 1.
  Offset? _held;

  /// Where a tap has just focused.
  Offset? _focused;
  Timer? _focusedFor;

  bool _starting = false;
  bool _recording = false;
  bool _stopping = false;
  bool _shooting = false;

  /// How large photos during the video now recording are; null: none can
  /// be taken.
  ({int width, int height})? _photoDuring;
  bool get _photosToo => _photoDuring != null;
  DateTime? _recordingSince;
  Timer? _tick;
  bool _hot = false;

  /// This use of the camera, if the vault is set to replacing its oldest
  /// recordings when everything is full ([Overwrite]).
  Overwriting? _overwriting;
  final DateTime _openedAt = DateTime.now();

  /// There is something that may go; as far as was looked before a video.
  bool _mayReplace = false;

  /// The video now running goes on by replacing when the phone is full.
  bool _goesOn = false;

  /// And the phone was full since it began.
  bool _wasFull = false;

  /// It began by itself: then it may not, whatever is pressed meanwhile, and
  /// none of it takes the place of anything unasked later either.
  bool _byItself = false;

  /// For a photo pressed now: during such a video it may not either.
  Overwriting? get _overwritingForPhoto => _byItself && (_recording || _starting) ? null : _overwriting;
  bool _makingWay = false;
  int _movedMeanwhile = 0;

  /// How long a video can still be; null: not known (yet).
  TimeLeft? _left;

  /// The same for a video at each level, before one begins.
  Map<String, TimeLeft> _lefts = const {};
  final Map<String, ({int width, int height})?> _photoSizes = {};
  ({VaultRoom room, int? phoneFree})? _room;
  int _looks = 0;
  bool _looking = false;

  /// The seconds before a video, being kept or not.
  SecondsBefore _before = const SecondsBefore();
  Timer? _beforeCheck;

  /// What the phone's side was last told about them. It goes by that,
  /// whatever it still answers to earlier questions: after a video, or a
  /// photo, it begins to keep them again by itself. A new opening of the
  /// camera forgets it.
  bool _beforeTold = false;

  bool _panel = false;
  bool _dark = false;
  bool _darkHint = false;
  Timer? _darkHintFor;
  bool _barsDark = false;
  StreamSubscription<void>? _lockSub;
  bool _blink = false;

  /// The opening of the camera going on now, if any; and whether something
  /// was changed since, so that it has to be opened once more.
  Object? _opening;
  bool _again = false;
  bool _openedOnce = false;
  bool _failed = false;
  bool _asking = false;

  /// The app is not what is on the screen.
  bool _away = false;

  /// A button, or the picture, was pressed during [_opening], with this
  /// vault open: the press counts once the camera is ready. Forgotten as
  /// soon as anything comes between, so nothing is ever taken later or
  /// somewhere else.
  ({VaultSession vault, _Shot shot})? _pressedEarly;

  /// Whether photos may say where they were taken is asked once there was a
  /// first shot, and the screen was left alone for a moment.
  Timer? _quiet;
  bool _placeAsked = false;

  String? _message;
  bool _messageIsError = false;
  Timer? _messageFor;
  late final VaultProvider _vault;
  late final UnlockProvider _unlock;

  VaultSession? get _session => context.read<VaultService>().session;

  /// Asked again after everything that is waited for. A lock takes this
  /// screen away only with the next frame. Until then answers still reach it,
  /// and so does the app's coming back: nothing may be opened, filmed,
  /// listened to or asked for then.
  bool get _unlocked => mounted && _session != null;

  @override
  void initState() {
    super.initState();
    _vault = context.read<VaultProvider>();
    _unlock = context.read<UnlockProvider>();
    if (_session case final s?) {
      _quality = CameraQuality.of(s);
      _choices = CameraChoices.of(s);
      if (Overwrite.isOn(s)) _overwriting = Overwriting(_openedAt);
    }
    WidgetsBinding.instance.addObserver(this);
    SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    // Not only when this screen goes: the cover is drawn before that.
    _lockSub = context.read<VaultService>().onLocked.listen((_) => _darkBars(false));
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _away = state != AppLifecycleState.resumed;
    if (_away) _pressedEarly = null;
    // Nothing is listened to or filmed while the app isn't in front.
    if (state == AppLifecycleState.paused || state == AppLifecycleState.resumed) unawaited(_keepBefore());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    for (final t in [_beforeCheck, _tick, _quiet, _focusedFor, _darkHintFor, _messageFor]) {
      t?.cancel();
    }
    _lockSub?.cancel();
    _darkBars(false);
    final wasRecording = _recording || _starting;
    final replacing = _goesOn && _wasFull ? _overwriting : null;
    // Stops a video in progress (it's kept, encrypted) and frees the camera.
    VaultCamera.close().then((_) {
      if (wasRecording) unawaited(_moveIn(replacing).then((_) {}, onError: (Object _) {}));
    }).catchError((Object _) {});
    if (wasRecording) unawaited(SecurityChannelService.setKeepScreenOn(false));
    SystemChrome.setPreferredOrientations(const []);
    super.dispose();
  }

  void _say(String text, {bool error = false}) {
    if (!mounted) return;
    _messageFor?.cancel();
    // An error stays until something else is said.
    if (!error) {
      _messageFor = Timer(const Duration(seconds: 6), () {
        if (mounted) setState(() => _message = null);
      });
    }
    setState(() {
      _message = text;
      _messageIsError = error;
    });
  }

  static String _why(Object e) => e is PlatformException ? e.message ?? e.code : '$e';

  // ─── Opening ─────────────────────────────────────────────────────

  Future<void> _start() async {
    if (_asking) return;
    _asking = true;
    final allowed = await ensurePermission(context, Permission.camera);
    _asking = false;
    if (!allowed) {
      _say('The camera permission is needed.', error: true);
      return;
    }
    if (mounted) await _open();
  }

  /// Opens the camera with what is set now; [zoom] as far, else as before.
  /// [pressed]: what counts already, once it is ready.
  Future<void> _open({double? zoom, ({VaultSession vault, _Shot shot})? pressed}) async {
    if (!_unlocked) return;
    final opening = _opening = Object();
    _pressedEarly = pressed;
    var ready = false, atOnce = false;
    pressed = null;
    final openedIn = _session;
    _beforeTold = false;
    setState(() {
      _held = _focused = null;
      _light = false;
      _before = const SecondsBefore();
    });
    try {
      final c = await VaultCamera.open(front: _front, both: true, quality: _quality, lens: _lens);
      if (!_unlocked || _opening != opening) return;
      final z = CameraZoom(c.offers), at = z.clamp(zoom ?? _zoom ?? c.offers.zoomBase);
      setState(() {
        _camera = c;
        _front = c.front;
        _failed = false;
        _message = null;
        _zoom = at;
        _photoSizes.clear();
      });
      if ((z.ratio(at) - 1).abs() > .001) unawaited(VaultCamera.zoom(z.ratio(at)));
      // Set on this screen before it was opened anew.
      if (_flash != 'off') _flash = await VaultCamera.flash(_flash);
      if (_brightness != 0) _brightness = await VaultCamera.brightness(_brightness);
      unawaited(_showRoom());
      unawaited(_askPhotoSizes());
      // The press can still be forgotten while this waits.
      if (_opening == opening && _pressedEarly?.shot == _Shot.photo) await VaultCamera.settle();
      ready = true;
    } on PlatformException catch (e) {
      if (_opening == opening) {
        _failed = true;
        _say("The camera couldn't start: ${e.message}", error: true);
      }
    } finally {
      if (_opening == opening) { // no other one has begun since
        _opening = null;
        if (ready) {
          pressed = _pressedEarly;
          atOnce = !_openedOnce && _choices.recordAtOnce;
          _openedOnce = true;
        }
        _pressedEarly = null;
        if (mounted) setState(() {});
      }
    }
    if (!mounted || _opening != null) return;
    if (_again) {
      _again = false;
      return _open(pressed: pressed);
    }
    // A lock closes the vault first and takes this screen away after; a
    // screen being closed is still mounted while it slides out.
    if (pressed != null && _isOn(pressed.vault)) await _press(pressed.shot);
    // (After the press: there is nothing before it.)
    unawaited(_keepBefore());
    if (atOnce && pressed?.shot != _Shot.video && mounted) await _beginByItself(openedIn);
  }

  /// This screen is what is seen, with the vault [s] open.
  bool _isOn(VaultSession? s) =>
      mounted && s != null && identical(_session, s) && ModalRoute.of(context)?.isCurrent == true;

  /// After a setting that takes a new opening. Several in a row take one.
  void _openAnew() {
    if (_opening != null) {
      _again = true;
      _pressedEarly = null; // it was for the camera as it was then
    } else {
      unawaited(_open());
    }
  }

  /// "Record as soon as the camera opens": once there is a picture. It
  /// asks nothing by itself, and says why it doesn't begin.
  Future<void> _beginByItself(VaultSession? s) async {
    final microphone = await Permission.microphone.isGranted;
    if (!_isOn(s) || _panel) return;
    if (!microphone) return _say(Tx.atOnceNoMicrophone, error: true);
    final picture = await VaultCamera.firstPicture();
    if (!_isOn(s) || _away || _panel || _opening != null) return;
    if (!picture) return _say(Tx.atOnceNoPicture, error: true);
    await _startVideo(byItself: true);
  }

  // ─── The seconds before ──────────────────────────────────────────

  /// Keeps them if the vault's owner wants it, the vault is open and the app
  /// is in front. Otherwise they are switched off, also after a lock. Said at
  /// once, also while a video begins, runs or is being finished: it is for
  /// what comes after it, and the app may not run any more by then.
  Future<void> _keepBefore() async {
    if (_camera == null || _opening != null || !mounted) return;
    final want = _choices.secondsBefore && _unlocked && WidgetsBinding.instance.lifecycleState != AppLifecycleState.paused;
    if (want == _beforeTold && (_recording || _starting || want == _before.on && _before.off == null)) return;
    _beforeTold = want;
    await _askBefore(() => VaultCamera.secondsBefore(want));
  }

  Future<void> _askBefore(Future<SecondsBefore> Function() ask) async {
    final c = _camera;
    try {
      final b = await ask();
      if (!mounted || !identical(_camera, c) || _opening != null) return;
      final off = b.off != _before.off ? b.off : null;
      setState(() => _before = b);
      _beforeCheck?.cancel();
      if (b.on) _beforeCheck = Timer(const Duration(seconds: 3), _checkBefore);
      if (off != null) {
        _say(switch (off) {
          'hot' => Tx.secondsBeforeOffHot,
          'memory' => Tx.secondsBeforeOffMemory,
          'microphone' => Tx.secondsBeforeOffMicrophone,
          _ => Tx.secondsBeforeOffCamera,
        }, error: true);
      }
    } on PlatformException catch (e) {
      debugPrint('no seconds before: ${e.message}');
    }
  }

  void _checkBefore() {
    if (!mounted || _recording || _starting || _opening != null) return;
    unawaited(_askBefore(VaultCamera.secondsBeforeStatus));
  }

  // ─── The time left ───────────────────────────────────────────────

  /// Before a video: how long one can be, at each level.
  Future<void> _showRoom() async {
    final c = _camera;
    if (c == null || _recording) return;
    try {
      final now = await _vault.roomNow();
      if (!mounted || now == null || _recording || !identical(_camera, c)) return;
      final o = _overwriting, may = o != null && await _vault.mayReplace(o, Overwrite.leastPart);
      if (!mounted || _recording || !identical(_camera, c)) return;
      final free = now.phoneFree;
      final lefts = {
        for (final e in c.offers.videoLevels.entries)
          e.key: TimeLeft.of(
            rate: e.value.rate,
            // (What the camera said of it was true when it was opened.)
            phone: free == null ? e.value.left : TimeLeft.phoneLasts(free: free, rate: e.value.rate),
            room: now.room,
            phoneFree: free,
          ),
      };
      setState(() {
        _mayReplace = may;
        _lefts = lefts;
        _left = lefts[_quality.video];
      });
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
      if (!mounted || !_recording || _stopping) return;
      if (st.ended != null) {
        unawaited(_stopVideo());
        return;
      }
      if (_goesOn && st.tight) unawaited(_makeWay(st.done));
      final r = _room;
      setState(() {
        _hot = st.hot;
        if (r != null) _left = TimeLeft.of(rate: st.rate, phone: st.left, room: r.room, phoneFree: r.phoneFree, recorded: st.bytes);
      });
    } catch (e) {
      debugPrint('no time left to show: $e');
    } finally {
      _looking = false;
    }
  }

  /// The phone is full, and the video goes on: a finished part of it moves
  /// into the vault, where the oldest recordings give way to it.
  Future<void> _makeWay(List<String> done) async {
    final o = _overwriting;
    if (_makingWay || o == null || done.isEmpty) return;
    _makingWay = true;
    setState(() => _wasFull = true);
    try {
      o.ids.addAll(done);
      final r = await _vault.moveInReplacing(o, one: true);
      _movedMeanwhile += r.moved;
      // Nothing is left that may go: it ends as in any other vault.
      if (r.stuck && _recording) {
        await VaultCamera.goOnNoMore();
        if (mounted) setState(() => _goesOn = false);
      }
    } catch (e) {
      debugPrint('no room made: $e');
    } finally {
      _makingWay = false;
    }
  }

  /// What was recorded moves in: where there is room, and then, if a video
  /// went on when the phone was full, in place of the oldest.
  Future<int> _moveIn(Overwriting? replacing) async {
    final moved = await _vault.importRecordings(startedHere: true);
    if (replacing == null || _vault.waitingOf(replacing.ids) == 0) return moved;
    return moved + (await _vault.moveInReplacing(replacing)).moved;
  }

  /// How large photos during a video will be: at the level in use, so that
  /// the camera is asked before a video begins; at all, for the settings.
  Future<void> _askPhotoSizes() async {
    final c = _camera;
    if (c == null) return;
    for (final level in {_quality.video, if (_panel) ...c.offers.videoLevels.keys}) {
      if (_photoSizes.containsKey(level) || !c.offers.videoLevels.containsKey(level)) continue;
      try {
        final size = await VaultCamera.videoPhoto(level);
        if (!mounted || !identical(_camera, c) || _recording || _starting) return;
        setState(() => _photoSizes[level] = size);
      } on PlatformException catch (e) {
        debugPrint('photo size not known: ${e.message}');
      }
    }
  }

  // ─── Shots ───────────────────────────────────────────────────────

  Future<void> _press(_Shot shot) async {
    // A camera that failed to open is tried again, for this press.
    if (_failed && _opening == null) unawaited(_open());
    if (_camera == null && _opening == null) return _start();
    if (_opening != null) {
      final s = _session;
      _pressedEarly ??= s == null ? null : (vault: s, shot: shot);
      return;
    }
    if (_camera == null) return;
    return shot == _Shot.photo ? _takePhoto() : _startVideo();
  }

  void _tapped(Offset at) {
    switch (_choices.tap) {
      case PictureTap.focus:
        unawaited(_focus(at, hold: false));
      case PictureTap.photo:
        if (!_recording || _photosToo) unawaited(_press(_Shot.photo));
      case PictureTap.video:
        // Never ends one; what comes just after the first tap is still it.
        if (_starting || _stopping) return;
        if (!_recording) {
          unawaited(_press(_Shot.video));
        } else if (_photosToo) {
          unawaited(_press(_Shot.photo));
        }
    }
  }

  Future<void> _takePhoto() async {
    final session = _session;
    if (_shooting || session == null) return;
    // (Pressed while a video begins, it is taken once that has begun.)
    final during = (_recording || _starting) && !_stopping, overwriting = _overwritingForPhoto;
    setState(() => _shooting = true);
    // Looked at before: a photo that nothing can hold would be lost.
    final size = (during ? _photoDuring ?? _photoSizes[_quality.video] : null) ?? _camera?.photo;
    if (size != null && !await _vault.hasRoomForPhoto(photoBytes(size), overwriting: overwriting)) {
      if (mounted) setState(() => _shooting = false);
      _say(during ? Tx.storageFullNoPhotoVideoGoesOn : Tx.storageFullNoPhoto, error: true);
      return;
    }
    if (!mounted) return;
    if (!identical(_session, session)) return setState(() => _shooting = false); // locked since
    setState(() => _blink = true);
    Timer(const Duration(milliseconds: 90), () {
      if (mounted) setState(() => _blink = false);
    });
    // Needed if the vault locks before the photo is in it. It doesn't hold
    // up the photo.
    final key = RecordingKeys.publicKey(session).then<Uint8List?>((k) => k).catchError((Object _) => null);
    final ({Uint8List data, int width, int height, bool located, String? raw, String? rawError}) p;
    try {
      final raw = !during && (_camera?.raw ?? false);
      final sealTo = raw ? await key : null;
      if (!mounted || !identical(_session, session)) return; // locked since
      p = await VaultCamera.photo(publicKey: sealTo);
    } catch (e) {
      _say(during ? Tx.photoNotTakenVideoGoesOn(_why(e)) : "The photo wasn't taken: ${_why(e)}", error: true);
      return;
    } finally {
      if (mounted) setState(() => _shooting = false);
    }
    // The next one can be taken while this one is stored.
    var lost = false;
    try {
      // (The bytes arrive read-only from the platform channel, so they
      // can't be wiped here; the vault copy is encrypted at once.)
      if (await _vault.importPhoto(p.data, takenIn: session, key: await key, overwriting: overwriting) == null) {
        _say(_vault.waitingForRoom.value.forPhone ? Tx.phoneFullItWaits : Tx.noRoomItWaits, error: true);
      } else {
        _say(during
            ? Tx.photoSavedVideoGoesOn
            : p.located
                ? Tx.photoSavedToTheVaultWith
                : Tx.photoSavedToTheVaultNo);
      }
    } catch (e) {
      debugPrint('photo not stored: $e');
      _say(phoneIsFull(e) ? Tx.photoLostStorageFull : Tx.photoLost, error: true);
      lost = true;
    }
    if (p.rawError case final why? when !lost) _say(Tx.rawPhotoMissing(why), error: true);
    if (p.raw != null) {
      // Encrypted on the phone already: if it doesn't move in now, it does later.
      await _vault.importRecordings(startedHere: true).catchError((Object _) => 0);
      overwriting?.ids.add(p.raw!);
    }
    _saved();
  }

  Future<void> _startVideo({bool byItself = false}) async {
    final session = _session;
    if (session == null || _starting || _recording || _stopping) return;
    setState(() {
      _starting = true;
      _byItself = byItself;
      _panel = false;
    });
    try {
      final o = _overwriting;
      final goOn = o != null && !byItself && await _vault.mayReplace(o, Overwrite.leastPart);
      final rate = _camera?.offers.videoLevels[_quality.video]?.rate, free = await _vault.phoneFree();
      if (rate != null && free != null) {
        final phone = TimeLeft.phoneLasts(free: free, rate: rate);
        if (!TimeLeft(phone).canRecord && !(goOn && free >= Overwrite.toBegin(rate))) {
          if (mounted) setState(() => _left = TimeLeft(phone)); // says so
          return;
        }
      }
      if (!mounted || !identical(_session, session)) return;
      final mic = await ensurePermission(context, Permission.microphone);
      final pub = await RecordingKeys.publicKey(session);
      if (!mounted || !identical(_session, session)) return;
      final started = await VaultCamera.startVideo(pub, audio: mic, goOnWhenFull: goOn);
      if (!mounted) return;
      setState(() {
        _recording = true;
        _goesOn = goOn;
        _wasFull = false;
        _movedMeanwhile = 0;
        _photoDuring = started.photo;
        _recordingSince = DateTime.now().subtract(started.before);
        _before = const SecondsBefore();
        _left = null;
        _hot = false;
      });
      _buzz(const [0, 90]);
      unawaited(SecurityChannelService.setKeepScreenOn(true));
      _looks = 0;
      _tick = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        // Nobody touches the phone during a long video: that is no reason
        // for the vault to lock, which would end it. Not so once the app is
        // left: then it locks after its idle time, and the video is kept.
        _unlock.onOngoingUse();
        setState(() {});
        unawaited(_look());
      });
      final before = started.before.inSeconds;
      _say(
          !started.audio
              ? 'Recording without sound (the microphone is busy or not allowed).'
              : before > 0
                  ? Tx.recordingWithXBefore(before)
                  : Tx.recordingEncryptedAsItGoes,
          error: !started.audio);
    } catch (e) {
      _say("The video couldn't start: ${_why(e)}", error: true);
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  Future<void> _stopVideo() async {
    if (!_recording || _stopping) return;
    setState(() => _stopping = true);
    _tick?.cancel();
    // (Nothing is drawn anew: the time shown stands still.)
    _tick = Timer.periodic(const Duration(seconds: 1), (t) {
      _unlock.onOngoingUse();
      if (t.tick >= CameraScreen.finishing.inSeconds) t.cancel();
    });
    final replacing = _goesOn && _wasFull ? _overwriting : null;
    final ({String id, List<String> ids, Duration duration, Duration stalled, Duration soundMissing, String? error})? r;
    try {
      r = await VaultCamera.stopVideo();
    } catch (e) {
      _say(Tx.theVideoWasnTMovedIn, error: true);
      return;
    } finally {
      _tick?.cancel();
      unawaited(SecurityChannelService.setKeepScreenOn(false));
      _buzz(const [0, 60, 120, 60]);
      if (mounted) {
        setState(() {
          _recording = _stopping = _goesOn = false;
          _photoDuring = null;
          _left = null;
        });
        unawaited(_showRoom());
        // The camera has begun to keep the next ones by itself, if it was
        // last told to.
        if (_beforeTold) unawaited(_askBefore(VaultCamera.secondsBeforeStatus));
      }
    }
    // The next one can begin while this one moves in.
    _say(Tx.savingTheVideoToTheVault);
    final silent = secondsMissing(r?.soundMissing ?? Duration.zero);
    void end(String text, {required bool error}) =>
        _say(silent == null ? text : '$text ${Tx.soundMissingX(silent)}', error: error || silent != null);
    try {
      final before = _movedMeanwhile;
      if (!_byItself) _overwriting?.ids.addAll(r?.ids ?? const []);
      final moved = await _moveIn(replacing);
      final (text, isError) = _whatBecameOf(r?.ids ?? const [], r?.error, r?.stalled ?? Duration.zero, before + moved);
      end(text, error: isError);
    } catch (e) {
      end(Tx.theVideoWasnTMovedIn, error: true);
    }
    _saved();
  }

  /// Of this video only: others may wait as well.
  (String, bool) _whatBecameOf(List<String> ids, String? error, Duration stalled, int moved) {
    final parts = ids.isEmpty ? 1 : ids.length, waits = _vault.waitingOf(ids);
    final forPhone = _vault.waitingForRoom.value.forPhone;
    if (waits > 0 && waits == parts) return (forPhone ? Tx.phoneFullItWaits : Tx.noRoomItWaits, true);
    if (moved == 0) return (Tx.theVideoWasnTMovedIn, true);
    if (waits > 0) {
      final there = parts - waits, rest = forPhone ? Tx.phoneFullRestWaits : Tx.noRoomRestWaits;
      return (rest(there, parts, there == 1 ? 'is' : 'are', waits == 1 ? Tx.oneWaits : Tx.xWait(waits)), true);
    }
    final saved = switch (error) {
      null => parts > 1 ? Tx.videoSavedInXParts(parts) : Tx.videoSavedToTheVault,
      'storage almost full' => Tx.thePhoneIsFullVideoKept,
      final why => 'Video saved (it stopped early: $why).',
    };
    if (stalled < const Duration(milliseconds: 100)) return (saved, error != null);
    return ('$saved ${Tx.storageTooSlowX((stalled.inMilliseconds / 1000).toStringAsFixed(1))}', true);
  }

  /// Something was stored, or waits.
  void _saved() {
    if (!mounted) return;
    _looks = 0; // the vault's room is another one now
    unawaited(_showRoom());
    if (!_placeAsked) _askPlaceWhenQuiet();
  }

  void _askPlaceWhenQuiet() {
    _quiet?.cancel();
    _quiet = Timer(const Duration(seconds: 4), () async {
      if (!mounted || _recording || _starting || _shooting || _panel || _dark || !_isOn(_session)) return;
      _placeAsked = true;
      if (await Permission.locationWhenInUse.isGranted || !mounted || !_unlocked) return;
      // Optional: without it, photos and videos just don't record where.
      if (await ensurePermission(context, Permission.locationWhenInUse) && _unlocked) await VaultCamera.locate();
    });
  }

  void _buzz(List<int> pattern) {
    if (!_choices.buzz) return;
    unawaited(() async {
      try {
        if (await Vibration.hasVibrator()) await Vibration.vibrate(pattern: pattern);
      } catch (_) {}
    }());
  }

  // ─── Controls ────────────────────────────────────────────────────

  Future<void> _focus(Offset at, {required bool hold}) async {
    if (_camera?.offers.canFocus != true || _opening != null) return;
    _focusedFor?.cancel();
    setState(() {
      _held = hold ? at : null;
      _focused = at;
    });
    if (!hold) {
      _focusedFor = Timer(const Duration(seconds: 5), () {
        if (mounted) setState(() => _focused = null);
      });
    }
    try {
      await VaultCamera.focus(at.dx, at.dy, hold: hold);
    } on PlatformException catch (e) {
      debugPrint('not focused: ${e.message}');
    }
  }

  void _letGo() {
    setState(() => _held = _focused = null);
    unawaited(VaultCamera.followFocus().catchError((Object _) {}));
  }

  void _zoomTo(double zoom) {
    final c = _camera;
    if (c == null || _opening != null) return;
    final z = CameraZoom(c.offers);
    setState(() => _zoom = z.clamp(zoom));
    unawaited(VaultCamera.zoom(z.ratio(zoom)).catchError((Object _) {}));
  }

  /// To the next lens. One that is a camera of its own has to be opened,
  /// which would end a video: while one runs those are left out.
  void _nextLens() {
    final c = _camera;
    if (c == null || _opening != null || _starting || _stopping) return;
    final next = CameraZoom(c.offers).next(_zoom ?? 1, recording: _recording);
    if (next == null) return;
    if (next.lens == null) return _zoomTo(next.zoom);
    _lens = next.lens;
    unawaited(_open(zoom: next.zoom));
  }

  Future<void> _toggleLight() async {
    if (_opening != null) return;
    try {
      final on = await VaultCamera.torch(!_light);
      if (mounted) setState(() => _light = on);
    } on PlatformException catch (e) {
      debugPrint('no light: ${e.message}');
    }
  }

  void _setDark(bool on) {
    _darkHintFor?.cancel();
    if (on) {
      _darkHintFor = Timer(const Duration(seconds: 3), () {
        if (mounted) setState(() => _darkHint = false);
      });
    }
    setState(() => _dark = _darkHint = on);
    _darkBars(on);
  }

  /// The phone's own bars would stay lit in the dark.
  void _darkBars(bool on) {
    if (on == _barsDark) return;
    _barsDark = on;
    unawaited(on ? PhoneBars.dark() : PhoneBars.asAtStart());
  }

  // ─── Settings ────────────────────────────────────────────────────

  void _openPanel() {
    if (_recording || _starting || _stopping || _camera == null) return;
    setState(() => _panel = true);
    unawaited(_askPhotoSizes());
    unawaited(_showRoom());
  }

  Future<void> _setQuality(CameraQuality q) async {
    setState(() => _quality = q);
    _openAnew();
    try {
      await _vault.setCameraQuality(q);
    } catch (e) {
      _say("The setting wasn't saved: ${_why(e)}", error: true);
    }
  }

  Future<void> _setChoices(CameraChoices c) async {
    final s = _session, before = c.secondsBefore != _choices.secondsBefore;
    setState(() => _choices = c);
    try {
      if (s != null) await c.save(s);
      if (before && mounted) {
        // Asked for here, where it is switched on, and not at the first video.
        if (c.secondsBefore && _unlocked) await ensurePermission(context, Permission.microphone);
        await _keepBefore();
      }
    } catch (e) {
      _say("The setting wasn't saved: ${_why(e)}", error: true);
    }
  }

  /// Needs the PIN, on as well as off; on, after a warning and a hold.
  Future<void> _setOverwriting(bool on) async {
    final s = _session;
    if (s == null) return;
    try {
      if (on && !await askToOverwrite(context)) return;
      if (!mounted || !await mayChangeSetting(context) || !s.isOpen) return;
      await Overwrite.setReplacing(s, on);
      if (mounted) setState(() => _overwriting = on ? Overwriting(_openedAt) : null);
      unawaited(_showRoom());
    } catch (e) {
      _say("The setting wasn't saved: ${_why(e)}", error: true);
    }
  }

  void _switchCamera() {
    _front = !_front;
    _lens = null;
    _zoom = null;
    _openAnew();
  }

  // ─── What is seen ────────────────────────────────────────────────

  String get _elapsed {
    final since = _recordingSince;
    if (since == null) return '00:00';
    final d = DateTime.now().difference(since);
    String two(int n) => n.toString().padLeft(2, '0');
    return d.inHours > 0
        ? '${d.inHours}:${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}'
        : '${two(d.inMinutes)}:${two(d.inSeconds % 60)}';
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
    final mark = _held ?? _focused;
    return AspectRatio(
      aspectRatio: aspect,
      child: PictureTouch(
        key: const Key('camera-picture'),
        onTap: _tapped,
        onHold: (at) => _focus(at, hold: true),
        child: Stack(fit: StackFit.expand, children: [
          tex,
          if (_blink) const ColoredBox(color: Colors.black),
          if (mark != null)
            Align(
              alignment: Alignment(mark.dx * 2 - 1, mark.dy * 2 - 1),
              child: Container(
                key: const Key('camera-focus'),
                width: 72,
                height: 72,
                alignment: Alignment.topRight,
                decoration: BoxDecoration(border: Border.all(color: Ui.signal, width: 1.4), borderRadius: BorderRadius.circular(6)),
                child: _held == null ? null : const Icon(Icons.lock_rounded, size: 16, color: Ui.signal),
              ),
            ),
        ]),
      ),
    );
  }

  static const _glass = Color(0xB3141412);

  Widget _round(String key, IconData icon, String label, VoidCallback onPressed) => CameraButton(
        key: Key(key),
        label: label,
        onPressed: onPressed,
        child: Container(
          width: 52,
          height: 52,
          decoration: const BoxDecoration(color: _glass, shape: BoxShape.circle),
          child: Icon(icon, color: Ui.ink, size: 24),
        ),
      );

  Color _toneOf(TimeLeft left) => switch (left.tone(recording: _recording)) {
        LeftTone.plenty => Ui.ink,
        LeftTone.soon => Ui.signal,
        LeftTone.last => Ui.alert,
      };

  /// As high with everything in it as with nothing.
  Widget _top() {
    final left = _goesOn && _wasFull ? null : _left;
    return SizedBox(
      height: 52,
      child: Row(children: [
        _round('camera-close', Icons.close_rounded, 'Close camera', () => popVaultRoute(context)),
        Expanded(
          child: Center(
            child: !_recording && left == null && !_before.on
                ? const SizedBox.shrink()
                : Container(
                    margin: const EdgeInsets.symmetric(horizontal: 8),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                    decoration: BoxDecoration(color: _glass, borderRadius: BorderRadius.circular(20)),
                    // Smaller rather than cut off, with large letters.
                    child: FittedBox(fit: BoxFit.scaleDown, child: Row(mainAxisSize: MainAxisSize.min, children: [
                      if (_recording) ...[
                        Container(width: 9, height: 9, decoration: const BoxDecoration(color: Ui.alert, shape: BoxShape.circle)),
                        const SizedBox(width: 8),
                        Text(_elapsed, key: const Key('camera-timer'), style: Ui.data(color: Ui.ink, size: 14)),
                        if (left != null) Text(' · ', style: Ui.data(color: Ui.ink2, size: 14)),
                      ],
                      if (_before.on && !_recording) ...[
                        const Icon(Icons.history_rounded, size: 15, color: Ui.signal),
                        const SizedBox(width: 4),
                        Text(Tx.xSBefore(_before.keeps.inSeconds), key: const Key('camera-before-on'), style: Ui.data(color: Ui.signal, size: 14)),
                        if (left != null) Text(' · ', style: Ui.data(color: Ui.ink2, size: 14)),
                      ],
                      if (left != null)
                        Text(left.short(recording: _recording), key: const Key('camera-time-left'), style: Ui.data(color: _toneOf(left), size: 14)),
                      if (_recording ? _goesOn : _overwriting != null) ...[
                        const SizedBox(width: 6),
                        const Icon(Icons.autorenew_rounded, key: Key('camera-overwrite-on'), size: 15, color: Ui.signal),
                      ],
                    ])),
                  ),
          ),
        ),
        if (_recording || _camera == null)
          const SizedBox(width: 52)
        else
          _round('camera-settings', Icons.settings_rounded, 'Camera settings', _openPanel),
      ]),
    );
  }

  /// Between the top row and the buttons, over the picture: the zoom, and
  /// what comes and goes. That takes no room, so nothing a thumb may be on
  /// moves for it. It ends beside the zoom, however long it is.
  Widget _over(CameraInfo? c) {
    final zoom = c == null ? null : CameraZoom(c.offers), slides = zoom?.canZoom ?? false;
    final beside = slides ? ZoomSlider.width + 8 : 0.0;
    return Stack(children: [
      if (zoom != null && slides)
        Align(alignment: Alignment.centerRight, child: ZoomSlider(zoom: zoom, at: _zoom ?? 1, onZoom: _zoomTo)),
      Positioned.fill(
        right: beside,
        child: Align(
          alignment: Alignment.topCenter,
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              ValueListenableBuilder<double?>(
                valueListenable: _vault.videoProgress,
                builder: (context, progress, _) => progress == null
                    ? const SizedBox.shrink()
                    : Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: LinearProgressIndicator(key: const Key('camera-moving'), value: progress, color: Ui.ink2, minHeight: 3),
                      ),
              ),
              ValueListenableBuilder(valueListenable: _vault.waitingForRoom, builder: (context, waiting, _) => _notices(waiting)),
            ]),
          ),
        ),
      ),
      if (_held != null)
        Positioned.fill(
          right: beside,
          child: Align(
            alignment: Alignment.bottomCenter,
            child: CameraButton(
              key: const Key('camera-held'),
              label: Tx.focusHeld,
              onPressed: _letGo,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
                decoration: BoxDecoration(color: _glass, borderRadius: BorderRadius.circular(24)),
                child: Text(Tx.focusHeld, style: Ui.button(color: Ui.signal)),
              ),
            ),
          ),
        ),
    ]);
  }

  /// What there is to say, under the top row.
  Widget _notices(WaitingForRoom waiting) {
    final left = _left, waits = _recording ? null : waitingLine(waiting);
    final low = left != null && (left.worthSaying(recording: _recording) || (!_recording && !left.canRecord));
    final lower = switch (_quality.video) { 'best' => 'High', 'high' => 'Standard', 'standard' => 'Small', _ => null };
    final lines = [
      if (_goesOn && _wasFull)
        Text(Tx.fullOldestAreReplaced, key: const Key('camera-replacing'), style: Ui.body(size: 14, color: Ui.signal))
      else if (low)
        Text(
          _recording && _goesOn
              ? Tx.xLeftThenReplaced(TimeLeft.about(left.phone))
              : !_recording && _mayReplace && !left.canRecord
                  ? Tx.fullNextReplaces
                  : left.text(recording: _recording),
          key: const Key('camera-room'),
          style: Ui.body(size: 14, color: _toneOf(left)),
        ),
      if (_recording && _hot)
        Text(lower == null ? Tx.phoneIsHot : Tx.phoneIsHotX(lower), key: const Key('camera-hot'), style: Ui.body(size: 14, color: Ui.signal)),
      if (waits != null) Text(waits, key: const Key('camera-waiting'), style: Ui.body(size: 14)),
      if (_message case final m?)
        Text(m, key: const Key('camera-status'), style: Ui.body(size: 14, color: _messageIsError ? Ui.signal : Ui.ink)),
    ];
    if (lines.isEmpty) return const SizedBox.shrink();
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(color: _glass, borderRadius: BorderRadius.circular(Ui.radius)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        for (final (i, l) in lines.indexed) ...[if (i > 0) const SizedBox(height: 6), l],
        if (!_recording && !_starting && (waits != null || (left?.vaultFull ?? false)))
          CameraButton(
            key: const Key('camera-make-room'),
            label: Tx.makeRoom,
            onPressed: () => showMakeRoom(context).then((_) => _showRoom()),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Text(Tx.makeRoom, style: Ui.button(color: Ui.signal)),
            ),
          ),
      ]),
    );
  }

  Widget _small(String key, IconData icon, String label, VoidCallback onPressed, {bool on = false}) => Expanded(
        child: CameraButton(
          key: Key(key),
          label: label,
          onPressed: onPressed,
          child: Container(
            height: 54,
            margin: const EdgeInsets.symmetric(horizontal: 4),
            alignment: Alignment.center,
            decoration: BoxDecoration(color: on ? Ui.signal : _glass, borderRadius: BorderRadius.circular(18)),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(icon, size: 20, color: on ? Ui.onSignal : Ui.ink),
                const SizedBox(width: 8),
                Text(label, style: Ui.button(color: on ? Ui.onSignal : Ui.ink)),
              ]),
            ),
          ),
        ),
      );

  Widget _large(String key, IconData icon, String label, VoidCallback onPressed,
          {required Color color, required Color ink, bool dim = false, Duration dead = Duration.zero}) =>
      Expanded(
        key: ValueKey('$key-place'),
        child: CameraButton(
          key: Key(key),
          label: label,
          deadAtFirst: dead,
          onPressed: onPressed,
          child: Opacity(
            opacity: dim ? .55 : 1,
            child: Container(
              height: 104,
              margin: const EdgeInsets.symmetric(horizontal: 4),
              decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(26)),
              child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                Icon(icon, size: 34, color: ink),
                const SizedBox(height: 6),
                Text(label, style: Ui.body(size: 17, color: ink)),
              ]),
            ),
          ),
        ),
      );

  Widget _buttons(CameraInfo? c) {
    final zoom = c == null ? null : CameraZoom(c.offers);
    final lens = zoom?.next(_zoom ?? 1, recording: _recording);
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Row(children: [
        if (c?.hasFlash == true)
          _small('camera-light', _light ? Icons.flashlight_on_rounded : Icons.flashlight_off_rounded, 'Light', _toggleLight, on: _light),
        // Its place stays, when there is no lens to go to just now: Light and
        // Dark would move otherwise.
        if (zoom?.hasLenses ?? false)
          lens == null ? const Spacer() : _small('camera-zoom', Icons.zoom_in_rounded, 'Zoom', _nextLens),
        _small('camera-dark', Icons.dark_mode_outlined, Tx.dark, () => _setDark(true)),
      ]),
      const SizedBox(height: 10),
      Row(children: [
        // Its place stays, on a phone that takes no photos during a video:
        // Stop would lie where Photo was otherwise, and end the video for
        // whoever wanted a photo.
        if (_recording && !_photosToo)
          const Spacer()
        else
          _large('camera-photo', Icons.photo_camera_rounded, 'Photo', () => _press(_Shot.photo),
              color: Ui.ink, ink: Ui.canvas, dim: _shooting),
        if (_recording)
          _large('camera-stop', Icons.stop_rounded, 'Stop', _stopVideo,
              color: Ui.alert, ink: Colors.white, dim: _stopping, dead: CameraButton.afterStart)
        else
          _large('camera-video', Icons.videocam_rounded, 'Video', () => _press(_Shot.video),
              color: Ui.alert, ink: Colors.white, dim: _starting),
      ]),
    ]);
  }

  /// Everything black; a tap only brings the picture back.
  Widget _darkness() {
    final left = _left;
    final text = _darkHint
        ? (_recording ? Tx.darkRecording : Tx.darkIdle)
        : _recording && left != null && left.tone(recording: true) == LeftTone.last
            ? left.text(recording: true)
            : _messageIsError
                ? _message
                : null;
    void back() => _setDark(false);
    return PictureTouch(
      key: const Key('camera-darkness'),
      onTap: (_) => back(),
      onHold: (_) => back(),
      child: ColoredBox(
        color: Colors.black,
        child: Align(
          alignment: const Alignment(0, .8),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Text(text ?? '', textAlign: TextAlign.center, style: Ui.body(size: 14, color: const Color(0xFF55514A))),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = _camera;
    return PopScope(
      canPop: !_panel && !_dark,
      onPopInvokedWithResult: (popped, _) {
        if (popped) return;
        setState(() => _panel = false);
        if (_dark) _setDark(false);
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Listener(
          onPointerDown: (_) {
            if (_quiet?.isActive ?? false) _askPlaceWhenQuiet();
          },
          child: CameraTouches(
            onZoomStart: () => _zoomFrom = _zoom ?? 1,
            onZoom: (by) {
              if (!_dark && !_panel) _zoomTo(_zoomFrom * by);
            },
            child: Stack(fit: StackFit.expand, children: [
              SameFrame(
                hidden: _dark,
                child: Stack(children: [
                  Positioned.fill(
                    child: SafeArea(
                      bottom: false,
                      child: Align(
                        alignment: Alignment.topCenter,
                        child: c != null
                            ? _preview(c)
                            : _message == null
                                ? const Center(child: CircularProgressIndicator(color: Ui.ink2))
                                : null,
                      ),
                    ),
                  ),
                  SafeArea(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 14),
                      child: Column(children: [
                        _top(),
                        Expanded(child: _over(c)),
                        const SizedBox(height: 10),
                        _buttons(c),
                      ]),
                    ),
                  ),
                  if (_panel && c != null) ...[
                    Positioned.fill(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => setState(() => _panel = false),
                      ),
                    ),
                    Align(
                      alignment: Alignment.bottomCenter,
                      child: CameraPanel(
                        camera: c,
                        quality: _quality,
                        choices: _choices,
                        overwriting: _overwriting != null,
                        left: _lefts,
                        photos: _photoSizes,
                        flash: _flash,
                        brightness: _brightness,
                        onQuality: _setQuality,
                        onChoices: _setChoices,
                        onOverwriting: _setOverwriting,
                        onSwitch: _switchCamera,
                        onFlash: (mode) async {
                          final set = await VaultCamera.flash(mode).catchError((Object _) => 'off');
                          if (mounted) setState(() => _flash = set);
                        },
                        onBrightness: (steps) {
                          setState(() => _brightness = steps);
                          unawaited(VaultCamera.brightness(steps).catchError((Object _) => 0));
                        },
                        onDone: () => setState(() => _panel = false),
                      ),
                    ),
                  ],
                ]),
              ),
              if (_dark) Positioned.fill(child: _darkness()),
            ]),
          ),
        ),
      ),
    );
  }
}

/// The zoom, for one thumb: slides from anywhere on it, by how far the
/// thumb goes, so that nothing jumps when it is touched.
class ZoomSlider extends StatefulWidget {
  final CameraZoom zoom;
  final double at;
  final ValueChanged<double> onZoom;
  static const double width = 64;
  const ZoomSlider({super.key, required this.zoom, required this.at, required this.onZoom});

  @override
  State<ZoomSlider> createState() => _ZoomSliderState();
}

class _ZoomSliderState extends State<ZoomSlider> {
  static const double _knob = 48;
  double _from = 0;

  @override
  Widget build(BuildContext context) {
    final z = widget.zoom;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 260),
      child: LayoutBuilder(builder: (context, box) {
        if (box.maxHeight < _knob * 2) return const SizedBox.shrink();
        final way = box.maxHeight - _knob;
        // From its top: the furthest zoom is up.
        double down(double zoom) => way * (1 - z.place(zoom));
        return CameraSlide(
          key: const Key('camera-zoom-slider'),
          onStart: () => _from = z.place(widget.at),
          onSlide: (up) => widget.onZoom(z.at(_from + up / way)),
          child: SizedBox(
            width: ZoomSlider.width,
            child: Stack(clipBehavior: Clip.none, children: [
              Positioned(
                right: 6,
                top: 0,
                bottom: 0,
                width: 36,
                child: DecoratedBox(decoration: BoxDecoration(color: _CameraScreenState._glass, borderRadius: BorderRadius.circular(18))),
              ),
              for (final s in z.stops)
                Positioned(
                  right: 6,
                  width: 36,
                  top: down(s) + _knob / 2 - 9,
                  child: Text(CameraZoom.label(s), textAlign: TextAlign.center, style: Ui.data(color: Ui.ink2)),
                ),
              Positioned(
                right: 0,
                top: down(widget.at),
                child: Container(
                  width: _knob,
                  height: _knob,
                  alignment: Alignment.center,
                  decoration: const BoxDecoration(color: Ui.signal, shape: BoxShape.circle),
                  child: Text('${CameraZoom.label(widget.at)}×', key: const Key('camera-zoom-at'), style: Ui.data(color: Ui.onSignal)),
                ),
              ),
              // Beyond the longest lens there is nothing more to see.
              if (z.onlyEnlarges(widget.at))
                Positioned(
                  right: _knob + 6,
                  top: down(widget.at) + _knob / 2 - 9,
                  child: Text('enlarged', key: const Key('camera-enlarged'), style: Ui.data(color: Ui.ink2)),
                ),
            ]),
          ),
        );
      }),
    );
  }
}
