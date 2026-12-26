import 'package:gesture_unlock/text/texts.g.dart';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'parity.dart';
import 'piece_io.dart';
import 'piece_sizes.dart';
import 'piece_table.dart';

/// The vault needs more room than the pieces it has (Stage 4e): more
/// shells must be installed. Nothing was written.
class NeedsMoreShellsException implements Exception {
  /// How many more shells would let this write through (at least 1).
  final int shells;
  const NeedsMoreShellsException(this.shells);
  @override
  String toString() => Tx.needsmoreshellsexceptionX(shells);
}

/// More than two shells are missing: the vault can't be opened (Stage 4e).
class ShellsMissingException implements Exception {
  final List<int> missing;
  const ShellsMissingException(this.missing);
  @override
  String toString() => Tx.shellsmissingexceptionX(missing);
}

/// A vault spread over storage shells moves in parts
/// (VaultSession.exportPartsForTransfer), never as one file: one file would
/// be larger than the cap, and hold only the main piece if copied natively.
class MoveSpreadVaultException implements Exception {
  const MoveSpreadVaultException();
  @override
  String toString() => 'moved in parts only';
}

/// What one piece is, for the vault's settings.
class PieceInfo {
  /// -1: the main piece; else the shell number.
  final int shell;

  /// 'main', 'data', 'P' or 'Q'.
  final String role;
  final int bytes;
  final bool lost;
  const PieceInfo(this.shell, this.role, this.bytes, this.lost);
}

/// The container's bytes spread over pieces (docs/SHELLS_DESIGN.md §2–§5),
/// looking like the one file the container expects.
///
/// Chunk 0 and the main piece's data are the main file itself; after them
/// come the data shells in order, each up to its capacity; P and Q hold
/// dual parity over the data shells. Writes to a data shell keep P and Q
/// right; reads from a lost one are rebuilt from the others.
///
/// Only the members the container uses are implemented.
class PieceStore implements RandomAccessFile {
  static const int header = PieceSizes.chunk;
  static const int _step = 1024 * 1024;

  final RandomAccessFile main;
  final PieceTable table;
  final Uint8List _key;
  final ShellHost host;

  /// One per data shell (table.data[1:]); null if lost.
  final List<PieceIo?> _data;
  PieceIo? _p, _q;
  bool _pLost, _qLost;
  final List<bool> _dataLost;

  int _pos = 0;
  bool _closed = false;
  DateTime _lastTableWrite = DateTime.now();
  bool _grown = false;

  /// Tests: no dirty marks are written (to show what they protect).
  static bool debugSkipDirtyMarks = false;

  /// Tests: called before each write to a piece (shell number, -2 for
  /// the main piece); throwing there stands for the process ending.
  static void Function(int shell)? debugBeforePieceWrite;

  PieceStore._(this.main, this.table, this._key, this.host, this._data, this._dataLost, this._p, this._q, this._pLost, this._qLost);

  // ─── Geometry ───────────────────────────────────────────────────

  int get _mainEnd => header + table.data[0].$2;

  /// Where the main piece ends in the container (chunk 0 and its data).
  int get mainEnd => _mainEnd;
  int get _shellCount => table.data.length - 1;
  int _capOf(int j) => table.data[j + 1].$2;
  int _startOf(int j) {
    var s = _mainEnd;
    for (var i = 0; i < j; i++) {
      s += _capOf(i);
    }
    return s;
  }

  int get _capacity => _startOf(_shellCount);

  /// How much of data shell [j] is in use (its logical length).
  int _lenOf(int j, [int? total]) => (((total ?? table.length) - _startOf(j)).clamp(0, _capOf(j))).toInt();
  int get _parityLen {
    var m = 0;
    for (var j = 0; j < _shellCount; j++) {
      m = max(m, _lenOf(j));
    }
    return m;
  }

  int get _regionBytes => table.regionChunks * PieceSizes.chunk;

  List<int> get lostShells => [
        for (var j = 0; j < _shellCount; j++) if (_dataLost[j]) table.data[j + 1].$1,
        if (_pLost) table.p,
        if (_qLost) table.q,
      ];

  List<PieceInfo> get pieces => [
        PieceInfo(-1, 'main', min(table.length, _mainEnd), false),
        for (var j = 0; j < _shellCount; j++) PieceInfo(table.data[j + 1].$1, 'data', _lenOf(j), _dataLost[j]),
        PieceInfo(table.p, 'P', _parityLen, _pLost),
        PieceInfo(table.q, 'Q', _parityLen, _qLost),
      ];

  /// What growing from [length] by [bytes] takes from the phone: the data,
  /// and what the two parity pieces get longer by.
  int costOfGrowing(int length, int bytes) {
    int parity(int length) => [for (var j = 0; j < _shellCount; j++) _lenOf(j, length)].fold(0, max);
    final to = min(_capacity, length + bytes);
    return to - length + 2 * (parity(to) - parity(length));
  }

  /// Data shells' capacity left beyond the logical length.
  int get roomLeft => _capacity - table.length;

  // ─── Making and opening ─────────────────────────────────────────

  /// Region size for a cap: at most 64 regions in any piece.
  static int regionChunksFor(int cap) => max(1, (cap ~/ PieceSizes.chunk + 63) ~/ 64);

  /// Turns a plain container into one with shells (all still empty): one
  /// table write. [mainCapacity] is how far the main piece fills (after
  /// chunk 0); it must hold what the container has now.
  static Future<PieceStore> create(
    RandomAccessFile main,
    Uint8List key,
    ShellHost host,
    PieceSizes sizes, {
    required int mainCapacity,
    required int p,
    required int q,
    List<int> data = const [],
    int? dataCapacity,
  }) async {
    final length = main.lengthSync();
    if (length > header + mainCapacity) throw ArgumentError('the main piece already holds more than its capacity');
    if (header + mainCapacity > sizes.cap) throw ArgumentError('main piece over the cap');
    final cap = dataCapacity ?? sizes.fill;
    // Nothing is written into the shells yet, but they start empty.
    for (final s in [...data, p, q]) {
      final io = await host.open(s) ?? (throw StateError(Tx.shellXIsNotThere(s)));
      io.truncate(0);
      io.sync();
      io.close();
    }
    final t = PieceTable(
      cap: sizes.cap,
      length: length,
      regionChunks: regionChunksFor(sizes.cap),
      data: [(-1, mainCapacity), for (final s in data) (s, cap)],
      p: p,
      q: q,
    );
    debugBeforePieceWrite?.call(-2);
    t.write(main, key);
    return (await open(main, t, key, host))!;
  }

  /// Opens the pieces of [table]. Throws [ShellsMissingException] if more
  /// than two are lost. Dirty regions are made right first, if every piece
  /// they need is there.
  static Future<PieceStore?> open(RandomAccessFile main, PieceTable table, Uint8List key, ShellHost host) async {
    final m = table.data.length - 1;
    final ios = <PieceIo?>[];
    final missing = <int>[];
    final store = PieceStore._(main, table, Uint8List.fromList(key), host, List.filled(m, null, growable: true), List.filled(m, false, growable: true), null, null, false, false);
    Future<PieceIo?> check(int shell, int expected) async {
      final io = await host.open(shell);
      if (io == null) return null;
      if (io.length() < expected) {
        io.close();
        return null;
      }
      return io;
    }

    for (var j = 0; j < m; j++) {
      final io = await check(table.data[j + 1].$1, store._lenOf(j));
      store._data[j] = io;
      store._dataLost[j] = io == null;
      if (io == null) missing.add(table.data[j + 1].$1);
      ios.add(io);
    }
    store._p = await check(table.p, store._parityLen);
    store._pLost = store._p == null;
    if (store._pLost) missing.add(table.p);
    store._q = await check(table.q, store._parityLen);
    store._qLost = store._q == null;
    if (store._qLost) missing.add(table.q);
    if (missing.length > 2) {
      store._closeShells();
      throw ShellsMissingException(missing);
    }
    store._resyncDirty();
    return store;
  }

  // ─── Reading ────────────────────────────────────────────────────

  Uint8List _readPiece(PieceIo io, int offset, int n, int validLen) {
    final out = Uint8List(n);
    final want = (validLen - offset).clamp(0, n).toInt();
    if (want > 0) io.readInto(offset, Uint8List.sublistView(out, 0, want));
    return out;
  }

  /// Data shell [j]'s bytes at [offset] (zeros beyond its length).
  Uint8List _readData(int j, int offset, int n) {
    if (!_dataLost[j]) return _readPiece(_data[j]!, offset, n, _lenOf(j));
    return _rebuildRange(offset, n)[j];
  }

  /// Every data shell's bytes over a range, the lost ones rebuilt.
  List<Uint8List> _rebuildRange(int offset, int n) {
    final pl = _parityLen;
    final data = <Uint8List?>[
      for (var j = 0; j < _shellCount; j++) _dataLost[j] ? null : _readPiece(_data[j]!, offset, n, _lenOf(j)),
    ];
    final p = _pLost ? null : _readPiece(_p!, offset, n, pl);
    final q = _qLost ? null : _readPiece(_q!, offset, n, pl);
    return DualParity.rebuild(data, p, q, n);
  }

  int _read(int at, Uint8List buf) {
    final end = min(at + buf.length, table.length);
    var done = 0;
    while (at + done < end) {
      final pos = at + done;
      if (pos < _mainEnd) {
        final n = min(end, _mainEnd) - pos;
        main.setPositionSync(pos);
        var got = 0;
        while (got < n) {
          final r = main.readIntoSync(buf, done + got, done + n);
          if (r == 0) break;
          got += r;
        }
        done += n;
      } else {
        final j = _shellAt(pos);
        final off = pos - _startOf(j);
        final n = min(end - pos, _capOf(j) - off);
        buf.setRange(done, done + n, _readData(j, off, n));
        done += n;
      }
    }
    return done;
  }

  int _shellAt(int pos) {
    var s = _mainEnd;
    for (var j = 0; j < _shellCount; j++) {
      if (pos < s + _capOf(j)) return j;
      s += _capOf(j);
    }
    throw StateError('beyond the pieces');
  }

  // ─── Writing ────────────────────────────────────────────────────

  void _markDirty(int offset, int n) {
    if (debugSkipDirtyMarks) return;
    final first = offset ~/ _regionBytes, last = (offset + n - 1) ~/ _regionBytes;
    var added = false;
    for (var r = first; r <= last; r++) {
      added |= table.dirty.add(r);
    }
    if (added) _writeTable();
  }

  void _writeTable() {
    debugBeforePieceWrite?.call(-2);
    table.write(main, _key);
    _lastTableWrite = DateTime.now();
  }

  void _writeData(int j, int offset, Uint8List bytes, int newTotal) {
    _markDirty(offset, bytes.length);
    final old = (offset < _lenOf(j)) ? _readData(j, offset, bytes.length) : Uint8List(bytes.length);
    final delta = Uint8List.fromList(bytes);
    DualParity.xorInto(delta, old);
    final pl = _parityLen;
    if (!_dataLost[j]) {
      debugBeforePieceWrite?.call(table.data[j + 1].$1);
      _data[j]!.write(offset, bytes);
    }
    if (!_pLost) {
      final p = _readPiece(_p!, offset, bytes.length, pl);
      DualParity.xorInto(p, delta);
      debugBeforePieceWrite?.call(table.p);
      _p!.write(offset, p);
    }
    if (!_qLost) {
      final q = _readPiece(_q!, offset, bytes.length, pl);
      DualParity.mulXorInto(q, delta, j);
      debugBeforePieceWrite?.call(table.q);
      _q!.write(offset, q);
    }
  }

  void _write(int at, List<int> bytes) {
    final end = at + bytes.length;
    if (end > _capacity) {
      // Whole shells of the fill size would be needed for the rest.
      final over = end - _capacity;
      final per = _shellCount > 0 ? _capOf(_shellCount - 1) : table.data[0].$2;
      throw NeedsMoreShellsException(max(1, (over + per - 1) ~/ per));
    }
    final src = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    var done = 0;
    while (done < src.length) {
      final pos = at + done;
      if (pos < _mainEnd) {
        final n = min(end, _mainEnd) - pos;
        debugBeforePieceWrite?.call(-2);
        main.setPositionSync(pos);
        main.writeFromSync(src, done, done + n);
        done += n;
      } else {
        final j = _shellAt(pos);
        final off = pos - _startOf(j);
        final n = min(end - pos, _capOf(j) - off);
        _writeData(j, off, Uint8List.sublistView(src, done, done + n), end);
        done += n;
        if (pos + n > table.length) {
          // Grown: in memory now, on disk at the next flush.
          table.length = pos + n;
          _grown = true;
        }
      }
    }
    if (end > table.length) {
      table.length = end;
      _grown = true;
    }
  }

  /// Fills [length] bytes at [offset] with random bytes (growth and
  /// shredding). [mainFill] does the main piece's part (natively on
  /// Android); [random] gives the bytes for the shells' part, whose parity
  /// must see them. Ends with a flush, which records any growth.
  Future<void> fillRandom(
    int offset,
    int length,
    Future<void> Function(int offset, int length) mainFill,
    Future<Uint8List> Function(int n) random,
  ) async {
    final end = offset + length;
    if (end > _capacity) {
      final per = _shellCount > 0 ? _capOf(_shellCount - 1) : table.data[0].$2;
      throw NeedsMoreShellsException(max(1, (end - _capacity + per - 1) ~/ per));
    }
    var at = offset;
    if (at < _mainEnd) {
      final n = min(end, _mainEnd) - at;
      await mainFill(at, n);
      at += n;
      if (at > table.length) {
        table.length = at;
        _grown = true;
      }
    }
    while (at < end) {
      final n = min(_step, end - at);
      _pos = at;
      writeFromSync(await random(n));
      at += n;
    }
    await flush();
  }

  // ─── Keeping parity right ───────────────────────────────────────

  /// P and Q of the dirty regions computed again from the data, then the
  /// list cleared. Only with every data shell there (else they stay dirty).
  void _resyncDirty() {
    if (table.dirty.isEmpty) return;
    if (_dataLost.any((l) => l)) return;
    final pl = _parityLen;
    for (final r in table.dirty.toList()..sort()) {
      final from = r * _regionBytes;
      final to = min(pl, from + _regionBytes);
      for (var o = from; o < to; o += _step) {
        final n = min(_step, to - o);
        final (p, q) = DualParity.encode([for (var j = 0; j < _shellCount; j++) _readPiece(_data[j]!, o, n, _lenOf(j))], n);
        if (!_pLost) _p!.write(o, p);
        if (!_qLost) _q!.write(o, q);
      }
    }
    if (!_pLost) _p!.sync();
    if (!_qLost) _q!.sync();
    table.dirty.clear();
    _writeTable();
  }

  // ─── Shells: adding, rebuilding ─────────────────────────────────

  /// Adds data shells (empty) after the last, each of [capacity] bytes.
  Future<void> addDataShells(List<int> shells, int capacity) async {
    for (final s in shells) {
      final io = await host.open(s) ?? (throw StateError(Tx.shellXIsNotThere(s)));
      io.truncate(0);
      io.sync();
      table.data.add((s, capacity));
      _data.add(io);
      _dataLost.add(false);
    }
    _writeTable();
  }

  /// Rebuilds every lost piece into its shell (installed again) or into
  /// [replacements] (other installed shells, in order). Each file is
  /// emptied and written front to back, then synced; a rebuild cut off
  /// leaves it short, so it reads as lost again next time. Returns the
  /// shells still lost (no shell to rebuild into).
  Future<List<int>> rebuild(List<int> replacements, {void Function(double)? onProgress}) async {
    final spare = List.of(replacements);
    final targets = <int, PieceIo>{}; // piece index (data j, -1 = P, -2 = Q) → io
    final still = <int>[];
    Future<void> target(int piece, int shell, void Function(int) reassign) async {
      var io = await host.open(shell);
      if (io == null && spare.isNotEmpty) {
        final s = spare.removeAt(0);
        io = await host.open(s);
        if (io != null) reassign(s);
      }
      if (io == null) {
        still.add(shell);
        return;
      }
      io.truncate(0);
      io.sync();
      targets[piece] = io;
    }

    for (var j = 0; j < _shellCount; j++) {
      if (!_dataLost[j]) continue;
      final cap = _capOf(j);
      await target(j, table.data[j + 1].$1, (s) => table.data[j + 1] = (s, cap));
    }
    if (_pLost) await target(-1, table.p, (s) => table.p = s);
    if (_qLost) await target(-2, table.q, (s) => table.q = s);
    if (targets.isEmpty) return still;
    final pl = _parityLen;
    for (var o = 0; o < pl; o += _step) {
      final n = min(_step, pl - o);
      final data = _rebuildRange(o, n);
      for (final MapEntry(key: piece, value: io) in targets.entries) {
        if (piece >= 0) {
          final len = (_lenOf(piece) - o).clamp(0, n).toInt();
          if (len > 0) io.write(o, Uint8List.sublistView(data[piece], 0, len));
        } else {
          final (p, q) = DualParity.encode(data, n);
          io.write(o, piece == -1 ? p : q);
        }
      }
      onProgress?.call((o + n) / pl);
    }
    for (final MapEntry(key: piece, value: io) in targets.entries) {
      io.sync();
      if (piece >= 0) {
        _data[piece] = io;
        _dataLost[piece] = false;
      } else if (piece == -1) {
        _p = io;
        _pLost = false;
      } else {
        _q = io;
        _qLost = false;
      }
    }
    _writeTable();
    _resyncDirty();
    return still;
  }

  // ─── RandomAccessFile ───────────────────────────────────────────

  @override
  void setPositionSync(int position) => _pos = position;

  @override
  Future<RandomAccessFile> setPosition(int position) async {
    _pos = position;
    return this;
  }

  @override
  int positionSync() => _pos;

  @override
  Future<int> position() async => _pos;

  @override
  Uint8List readSync(int count) {
    final buf = Uint8List(max(0, min(count, table.length - _pos)));
    final n = _read(_pos, buf);
    _pos += n;
    return buf;
  }

  @override
  int readIntoSync(List<int> buffer, [int start = 0, int? end]) {
    final e = end ?? buffer.length;
    final tmp = Uint8List(max(0, min(e - start, table.length - _pos)));
    final n = _read(_pos, tmp);
    buffer.setRange(start, start + n, tmp);
    _pos += n;
    return n;
  }

  @override
  void writeFromSync(List<int> buffer, [int start = 0, int? end]) {
    final e = end ?? buffer.length;
    final part = (start == 0 && e == buffer.length) ? buffer : buffer.sublist(start, e);
    _write(_pos, part);
    _pos += e - start;
  }

  @override
  int lengthSync() => table.length;

  @override
  Future<int> length() async => table.length;

  @override
  void flushSync() {
    main.flushSync();
    for (final io in [..._data, _p, _q]) {
      io?.sync();
    }
    // Everything written so far is on disk, parity included: growth is
    // recorded, and the dirty list can go (not at every flush: each table
    // write is one more sync).
    final quiet = DateTime.now().difference(_lastTableWrite) > const Duration(seconds: 3);
    if (_grown || (table.dirty.isNotEmpty && quiet)) {
      if (quiet) table.dirty.clear();
      _grown = false;
      _writeTable();
    }
  }

  @override
  Future<RandomAccessFile> flush() async {
    flushSync();
    return this;
  }

  void _closeShells() {
    for (final io in [..._data, _p, _q]) {
      try {
        io?.close();
      } catch (_) {}
    }
  }

  @override
  void closeSync() {
    if (_closed) return;
    _closed = true;
    try {
      main.flushSync();
      for (final io in [..._data, _p, _q]) {
        io?.sync();
      }
      if (table.dirty.isNotEmpty || _grown) {
        table.dirty.clear();
        _writeTable();
      }
    } finally {
      for (var i = 0; i < _key.length; i++) {
        _key[i] = 0;
      }
      _closeShells();
      main.closeSync();
    }
  }

  @override
  Future<void> close() async => closeSync();

  /// Tests: the process ends here: every file closed, nothing more written.
  void debugDrop() {
    _closed = true;
    _closeShells();
    main.closeSync();
  }

  @override
  String get path => main.path;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('PieceStore: ${invocation.memberName}');
}
