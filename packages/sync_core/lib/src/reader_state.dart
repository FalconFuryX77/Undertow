import 'texts.g.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/dart.dart';
import 'package:cryptography/cryptography.dart';

import 'crypto.dart' as c;
import 'crypto.dart' show IntegrityException, hex, randomBytes, unhex;
import 'engine.dart' show JournalStore;
import 'sealed.dart';
import 'setup.dart';

/// The reader program's state file (docs/SEALED_DESIGN.md §4.6): the
/// reader's private key, and once joined, the server and the reader's own
/// device identity (which holds the account's sync root key), plus its
/// journal (the chain positions it has seen, for the rollback checks).
///
/// `0x01 ‖ salt(16) ‖ memory KiB (u32) ‖ iterations (u32) ‖ seal(K, JSON, aad)`
/// with `K = Argon2id(passphrase, salt)`, `aad = "undertow/reader-state/v1"`.
class ReaderState {
  static const int version = 1;
  static final List<int> aad = utf8.encode(Tx.undertowReaderStateV);
  static const int defaultMemoryKiB = 64 * 1024;
  static const int defaultIterations = 3;

  ReaderKeyPair key;
  String? server;
  SyncIdentity? identity;
  Map<String, dynamic> journal;

  ReaderState(this.key, {this.server, this.identity, Map<String, dynamic>? journal}) : journal = journal ?? {};

  Map<String, dynamic> toJson() => {
        Tx.reader: hex(key.privateKey),
        'server': ?server,
        'identity': ?identity?.toJson(),
        'journal': journal,
      };

  static Future<ReaderState> fromJson(Map<String, dynamic> j) async => ReaderState(
        await ReaderKeyPair.fromPrivate(unhex(j[Tx.reader] as String)),
        server: j['server'] as String?,
        identity: j['identity'] == null ? null : SyncIdentity.fromJson(Map<String, dynamic>.from(j['identity'] as Map)),
        journal: Map<String, dynamic>.from((j['journal'] as Map?) ?? const {}),
      );
}

/// Reads and writes a [ReaderState] file under one passphrase. The key
/// derived from the passphrase is kept while the program runs, so the
/// journal can be saved without running Argon2id again.
class ReaderStateFile {
  final File file;
  final Uint8List _salt;
  final int _memory, _iterations;
  final Uint8List _key;
  ReaderStateFile._(this.file, this._salt, this._memory, this._iterations, this._key);

  static Future<Uint8List> _derive(String passphrase, List<int> salt, int memory, int iterations) async {
    final k = await DartArgon2id(parallelism: 1, memory: memory, iterations: iterations, hashLength: 32)
        .deriveKey(secretKey: SecretKeyData(utf8.encode(passphrase)), nonce: salt);
    return Uint8List.fromList(await k.extractBytes());
  }

  /// A new file (refused if [file] exists) holding [state].
  static Future<ReaderStateFile> create(
    File file,
    String passphrase,
    ReaderState state, {
    int memoryKiB = ReaderState.defaultMemoryKiB,
    int iterations = ReaderState.defaultIterations,
  }) async {
    if (await file.exists()) throw StateError('${file.path} exists already; nothing was changed');
    if (passphrase.isEmpty) throw ArgumentError(Tx.thePassphraseIsEmpty);
    final salt = randomBytes(16);
    final f = ReaderStateFile._(file, salt, memoryKiB, iterations, await _derive(passphrase, salt, memoryKiB, iterations));
    await f.save(state);
    return f;
  }

  /// Opens [file]. [IntegrityException] for a wrong passphrase or a file
  /// that was changed; [FormatException] for something that is not one.
  static Future<(ReaderStateFile, ReaderState)> open(File file, String passphrase) async {
    final b = await file.readAsBytes();
    if (b.length < 1 + 16 + 8 + 28 || b[0] != ReaderState.version) throw FormatException(Tx.notAReaderKeyFile);
    final salt = b.sublist(1, 17);
    final bd = ByteData.sublistView(b);
    final memory = bd.getUint32(17), iterations = bd.getUint32(21);
    if (memory < 8 || memory > 4 * 1024 * 1024 || iterations < 1 || iterations > 100) {
      throw FormatException(Tx.notAReaderKeyFile);
    }
    final key = await _derive(passphrase, salt, memory, iterations);
    final plain = await c.open(key, b.sublist(25), ReaderState.aad);
    final state = await ReaderState.fromJson(jsonDecode(utf8.decode(plain)) as Map<String, dynamic>);
    return (ReaderStateFile._(file, salt, memory, iterations, key), state);
  }

  /// Writes [state], whole, through a temporary file.
  Future<void> save(ReaderState state) async {
    final head = ByteData(25)
      ..setUint8(0, ReaderState.version)
      ..setUint32(17, _memory)
      ..setUint32(21, _iterations);
    final out = head.buffer.asUint8List()..setRange(1, 17, _salt);
    final sealed = await c.seal(_key, utf8.encode(jsonEncode(state.toJson())), ReaderState.aad);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsBytes([...out, ...sealed], flush: true);
    await tmp.rename(file.path);
  }
}

/// The reader's journal, kept inside its encrypted state file.
class ReaderJournalStore implements JournalStore {
  final ReaderStateFile file;
  final ReaderState state;
  ReaderJournalStore(this.file, this.state);
  @override
  Future<Map<String, dynamic>> load() async => jsonDecode(jsonEncode(state.journal)) as Map<String, dynamic>;
  @override
  Future<void> save(Map<String, dynamic> journal) async {
    state.journal = jsonDecode(jsonEncode(journal)) as Map<String, dynamic>;
    await file.save(state);
  }
}

/// A 32-byte code as typed or printed: 64 hex digits, spaces and dashes
/// ignored. Null if it isn't one.
Uint8List? parseCode(String text) {
  final h = text.replaceAll(RegExp(r'[\s-]'), '').toLowerCase();
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(h)) return null;
  return unhex(h);
}

/// 32 bytes as 16 groups of four hex digits, to write on paper.
String formatCode(List<int> bytes) {
  final h = hex(bytes);
  return [for (var i = 0; i < h.length; i += 4) h.substring(i, i + 4)].join(' ');
}

/// Wrong passphrase, or a changed file.
bool isWrongPassphrase(Object e) => e is IntegrityException;
