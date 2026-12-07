import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/services.dart';

import 'piece_io.dart';
import 'shell_apps.dart';

/// The bundled shell apps on the phone (Shells.kt): which are installed,
/// opening one's file, installing one through Android's installer.
class AndroidShellHost implements ShellHost {
  static const MethodChannel _ch = MethodChannel('app.media/packs');

  const AndroidShellHost();

  @override
  int get count => ShellApps.suffixes.length;

  @override
  Future<List<int>> installed() async => (await _ch.invokeListMethod<int>('installed')) ?? const [];

  @override
  Future<PieceIo?> open(int shell) async {
    final fd = await _ch.invokeMethod<int>('open', {'slot': shell});
    if (fd == null || fd < 0) return null;
    return FdPieceIo(fd);
  }

  /// Whether Android lets this app install apps ("Install unknown apps").
  static Future<bool> canInstall() async => await _ch.invokeMethod<bool>('canInstall') ?? false;

  /// Opens Android's switch for that.
  static Future<void> allowInstalls() => _ch.invokeMethod('allowInstalls');

  /// Hands shell [shell] to Android's installer, which asks the user.
  /// "installed", "cancelled" or "failed: …".
  static Future<String> install(int shell) async => await _ch.invokeMethod<String>('install', {'slot': shell}) ?? 'failed';

  /// Device tests (debug builds): the phase tool/shells_test.sh asked for.
  static Future<String?> testPhase() => _ch.invokeMethod<String>('testPhase');
}

/// Installing shells (the Storage pieces screen): Android's installer on
/// the phone, a stand-in in tests.
abstract class ShellInstaller {
  /// Whether Android lets this app install apps ("Install unknown apps").
  Future<bool> canInstall();

  /// Opens Android's switch for that.
  Future<void> allowInstalls();

  /// "installed", "cancelled" or "failed: …".
  Future<String> install(int shell);
}

class AndroidShellInstaller implements ShellInstaller {
  const AndroidShellInstaller();
  @override
  Future<bool> canInstall() => AndroidShellHost.canInstall();
  @override
  Future<void> allowInstalls() => AndroidShellHost.allowInstalls();
  @override
  Future<String> install(int shell) => AndroidShellHost.install(shell);
}

ShellHost? defaultShellHost() => Platform.isAndroid ? const AndroidShellHost() : null;

/// A shell's file through a descriptor the shell handed over: positioned
/// reads and writes straight on it (libc through dart:ffi), owned and
/// closed here.
class FdPieceIo implements PieceIo {
  final int fd;
  bool _closed = false;
  FdPieceIo(this.fd);

  static final DynamicLibrary _libc = DynamicLibrary.process();
  static final _pread = _libc.lookupFunction<Int64 Function(Int32, Pointer<Uint8>, IntPtr, Int64), int Function(int, Pointer<Uint8>, int, int)>('pread64');
  static final _pwrite = _libc.lookupFunction<Int64 Function(Int32, Pointer<Uint8>, IntPtr, Int64), int Function(int, Pointer<Uint8>, int, int)>('pwrite64');
  static final _fsync = _libc.lookupFunction<Int32 Function(Int32), int Function(int)>('fsync');
  static final _ftruncate = _libc.lookupFunction<Int32 Function(Int32, Int64), int Function(int, int)>('ftruncate64');
  static final _lseek = _libc.lookupFunction<Int64 Function(Int32, Int64, Int32), int Function(int, int, int)>('lseek64');
  static final _close = _libc.lookupFunction<Int32 Function(Int32), int Function(int)>('close');
  static final _malloc = _libc.lookupFunction<Pointer<Uint8> Function(IntPtr), Pointer<Uint8> Function(int)>('malloc');
  static final _free = _libc.lookupFunction<Void Function(Pointer<Uint8>), void Function(Pointer<Uint8>)>('free');

  static const int _bufSize = 1 << 20;
  static Pointer<Uint8>? _buf;
  static Pointer<Uint8> get _b => _buf ??= _malloc(_bufSize);

  void _check() {
    if (_closed) throw FileSystemException(Tx.shellFileClosed);
  }

  @override
  int length() {
    _check();
    final n = _lseek(fd, 0, 2 /* SEEK_END */);
    if (n < 0) throw FileSystemException(Tx.shellFileSize);
    return n;
  }

  @override
  int readInto(int offset, Uint8List buf) {
    _check();
    var got = 0;
    while (got < buf.length) {
      final want = buf.length - got < _bufSize ? buf.length - got : _bufSize;
      final n = _pread(fd, _b, want, offset + got);
      if (n < 0) throw FileSystemException(Tx.shellFileRead);
      if (n == 0) break;
      buf.setRange(got, got + n, _b.asTypedList(n));
      got += n;
    }
    return got;
  }

  @override
  void write(int offset, List<int> bytes) {
    _check();
    final len = length();
    if (offset > len) write(len, Uint8List(offset - len));
    var done = 0;
    while (done < bytes.length) {
      final n = bytes.length - done < _bufSize ? bytes.length - done : _bufSize;
      _b.asTypedList(n).setRange(0, n, bytes, done);
      var w = 0;
      while (w < n) {
        final r = _pwrite(fd, _b + w, n - w, offset + done + w);
        if (r <= 0) throw FileSystemException(Tx.shellFileWrite);
        w += r;
      }
      done += n;
    }
  }

  @override
  void truncate(int length) {
    _check();
    if (_ftruncate(fd, length) != 0) throw FileSystemException(Tx.shellFileTruncate);
  }

  @override
  void sync() {
    _check();
    if (_fsync(fd) != 0) throw FileSystemException(Tx.shellFileSync);
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _close(fd);
  }

  /// Not used; the buffer lives as long as the process.
  static void debugFreeBuffer() {
    final b = _buf;
    if (b != null) _free(b);
    _buf = null;
  }
}
