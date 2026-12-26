import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:io';
import 'dart:typed_data';

/// One piece's file, read and written at positions (synchronously, like the
/// container's own file access).
abstract class PieceIo {
  int length();

  /// Reads up to `buf.length` bytes at [offset]; fewer only at the end of
  /// the file. Returns how many.
  int readInto(int offset, Uint8List buf);

  void write(int offset, List<int> bytes);
  void truncate(int length);
  void sync();
  void close();
}

/// A piece on a file this process opens itself (the main piece; shells in
/// tests).
class FilePieceIo implements PieceIo {
  final RandomAccessFile raf;
  FilePieceIo(this.raf);

  static FilePieceIo open(File f) {
    f.parent.createSync(recursive: true);
    return FilePieceIo(f.openSync(mode: FileMode.append));
  }

  @override
  int length() => raf.lengthSync();

  @override
  int readInto(int offset, Uint8List buf) {
    raf.setPositionSync(offset);
    var got = 0;
    while (got < buf.length) {
      final n = raf.readIntoSync(buf, got, buf.length);
      if (n == 0) break;
      got += n;
    }
    return got;
  }

  @override
  void write(int offset, List<int> bytes) {
    final len = raf.lengthSync();
    if (offset > len) {
      // Never leave a hole of unwritten bytes: zeros up to [offset].
      raf.setPositionSync(len);
      raf.writeFromSync(Uint8List(offset - len));
    }
    raf.setPositionSync(offset);
    raf.writeFromSync(bytes);
  }

  @override
  void truncate(int length) => raf.truncateSync(length);

  @override
  void sync() => raf.flushSync();

  @override
  void close() => raf.closeSync();
}

/// Where shells come from: the bundled shell apps on the phone
/// (AndroidShellHost), or folders in tests.
abstract class ShellHost {
  /// How many shells there are (shell numbers 0 … count-1).
  int get count;

  /// The shells installed and usable now.
  Future<List<int>> installed();

  /// The shell's file, or null if it can't be used now.
  Future<PieceIo?> open(int shell);
}

/// Shells as folders `<dir>/shell<N>/store.bin` (tests and desktop): a
/// shell is "installed" while its folder exists.
class FolderShellHost implements ShellHost {
  final Directory dir;
  @override
  final int count;
  FolderShellHost(this.dir, {this.count = 10});

  Directory folder(int shell) => Directory(Tx.xShellX(dir.path, shell));
  File file(int shell) => File('${folder(shell).path}/store.bin');

  void install(int shell) => folder(shell).createSync(recursive: true);

  /// As Android does on uninstall: the shell and its file are gone.
  void uninstall(int shell) {
    if (folder(shell).existsSync()) folder(shell).deleteSync(recursive: true);
  }

  @override
  Future<List<int>> installed() async => [for (var i = 0; i < count; i++) if (folder(i).existsSync()) i];

  @override
  Future<PieceIo?> open(int shell) async {
    if (!folder(shell).existsSync()) return null;
    return FilePieceIo.open(file(shell));
  }
}
