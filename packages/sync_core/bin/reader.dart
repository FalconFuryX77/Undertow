// The reader: opens a vault's sealed backup on a computer
// (docs/SEALED_DESIGN.md). The phone can put material into the backup but
// can't read it back; this program holds the private key that can.
//
//   dart run bin/reader.dart init  --key reader.key [--from-code CODE]
//   dart run bin/reader.dart join  --key reader.key --server URL[#pin=PIN] --code RECOVERY_CODE
//   dart run bin/reader.dart list  --key reader.key
//   dart run bin/reader.dart get   --key reader.key OUT_DIR [--as-of 2026-12-01T00:00:00Z]
//   dart run bin/reader.dart off   --key reader.key --code RECOVERY_CODE
//   dart run bin/reader.dart fingerprint --key reader.key
//
// The passphrase of the key file is read from the environment variable
// UNDERTOW_READER_PASSPHRASE if set, else typed (not shown). A code can be
// given in a file instead (--code-file, --from-code-file), so it stays out
// of the shell's history and the process list.
import 'dart:convert';
import 'dart:io';

import 'package:sync_core/src/reader_state.dart';
import 'package:sync_core/sync_core.dart';

Never usage([String? why]) {
  if (why != null) stderr.writeln('error: $why\n');
  stderr.writeln('''usage:
  reader init        --key FILE [--from-code CODE | --from-code-file FILE]
  reader join        --key FILE --server URL --code CODE | --code-file FILE
  reader list        --key FILE
  reader get         --key FILE OUT_DIR [--as-of ISO-TIME]
  reader off         --key FILE --code CODE | --code-file FILE
  reader fingerprint --key FILE
The key file's passphrase: UNDERTOW_READER_PASSPHRASE, or typed.''');
  exit(64);
}

Never fail(String why, [int code = 1]) {
  stderr.writeln('error: $why');
  exit(code);
}

String _passphrase({bool twice = false}) {
  final env = Platform.environment['UNDERTOW_READER_PASSPHRASE'];
  if (env != null && env.isNotEmpty) return env;
  if (!stdin.hasTerminal) fail('no passphrase: set UNDERTOW_READER_PASSPHRASE or run in a terminal');
  String ask(String prompt) {
    stdout.write(prompt);
    stdin.echoMode = false;
    try {
      return stdin.readLineSync(encoding: utf8) ?? '';
    } finally {
      stdin.echoMode = true;
      stdout.writeln();
    }
  }

  final p = ask('Passphrase for the key file: ');
  if (twice && ask('Again: ') != p) fail('the two passphrases differ');
  if (p.isEmpty) fail('the passphrase is empty');
  return p;
}

String? _codeText(Map<String, String> opts, String name) {
  final f = opts['$name-file'];
  if (f != null) return File(f).readAsStringSync();
  return opts[name];
}

Future<(ReaderStateFile, ReaderState)> _open(File keyFile) async {
  if (!await keyFile.exists()) fail('no key file at ${keyFile.path}; run init first');
  try {
    return await ReaderStateFile.open(keyFile, _passphrase());
  } on IntegrityException {
    fail('wrong passphrase, or the key file was changed');
  } on FormatException {
    fail('${keyFile.path} is not a reader key file');
  }
}

Future<(SyncEngine, SyncApi)> _engine(ReaderStateFile f, ReaderState s) async {
  final id = s.identity;
  final server = s.server;
  if (id == null || server == null) fail('this key has not joined a backup yet; run join first');
  final api = SyncApi.forAddress(ServerAddress.parse(server));
  await useIdentity(api, id);
  final engine = await SyncEngine.create(api: api, keys: await id.keys(), journal: ReaderJournalStore(f, s), readers: [s.key]);
  return (engine, api);
}

Future<void> main(List<String> argv) async {
  if (argv.isEmpty) usage();
  final cmd = argv.first;
  final opts = <String, String>{};
  final rest = <String>[];
  for (var i = 1; i < argv.length; i++) {
    final a = argv[i];
    if (a.startsWith('--')) {
      if (i + 1 >= argv.length) usage('$a needs a value');
      opts[a.substring(2)] = argv[++i];
    } else {
      rest.add(a);
    }
  }
  final keyFile = File(opts['key'] ?? usage('--key is required'));

  switch (cmd) {
    case 'init':
      if (await keyFile.exists()) fail('${keyFile.path} exists already; nothing was changed');
      final fromCode = _codeText(opts, 'from-code');
      final ReaderKeyPair key;
      if (fromCode != null) {
        final b = parseCode(fromCode) ?? fail('that is not a reader code (64 hex digits)');
        key = await ReaderKeyPair.fromPrivate(b);
      } else {
        key = await ReaderKeyPair.generate();
      }
      await ReaderStateFile.create(keyFile, _passphrase(twice: true), ReaderState(key));
      stdout.writeln('key file:     ${keyFile.path}');
      stdout.writeln('fingerprint:  ${await readerFingerprint(key.publicKey)}');
      if (fromCode == null) {
        stdout.writeln('\nreader code:  ${formatCode(key.privateKey)}');
        stdout.writeln('\nWrite the reader code on paper and keep it apart from this computer.');
        stdout.writeln('With the key file lost, it is the only way to open the sealed backup:');
        stdout.writeln('the recovery code can not. (init --from-code makes a key file from it.)');
      }

    case 'join':
      final server = opts['server'] ?? usage('--server is required');
      final code = parseCode(_codeText(opts, 'code') ?? usage('--code or --code-file is required')) ??
          fail('that is not a recovery code (64 hex digits)');
      final (f, s) = await _open(keyFile);
      final api = SyncApi.forAddress(ServerAddress.parse(server));
      try {
        final accounts = await findAccounts(api, code);
        if (accounts.isEmpty) fail('no backup on that server opens with this recovery code');
        if (accounts.length > 1) fail('this recovery code opens ${accounts.length} backups on that server; none was joined');
        final id = await recoverAccess(api, accounts.single, code);
        s
          ..server = server
          ..identity = id
          ..journal = {};
        await f.save(s);
        final (engine, eapi) = await _engine(f, s);
        final rk = await RecoveryKeys.fromSecret(code);
        await engine.publishReaderKey(await ReaderAnnouncement.make(key: rk.signing, account: id.account, publicKey: s.key.publicKey));
        eapi.close();
        stdout.writeln('joined account ${id.account} as device ${id.device}');
        stdout.writeln('published reader key ${await readerFingerprint(s.key.publicKey)}');
        stdout.writeln('Open the vault on the phone: at its next backup it asks to seal to this key.');
        stdout.writeln('Compare the fingerprint it shows with the one above.');
      } on ApiException catch (e) {
        fail('the server answered ${e.status}');
      } finally {
        api.close();
      }

    case 'off':
      final code = parseCode(_codeText(opts, 'code') ?? usage('--code or --code-file is required')) ??
          fail('that is not a recovery code (64 hex digits)');
      final (f, s) = await _open(keyFile);
      final (engine, api) = await _engine(f, s);
      final rk = await RecoveryKeys.fromSecret(code);
      await engine.publishReaderKey(await ReaderAnnouncement.make(key: rk.signing, account: s.identity!.account));
      api.close();
      stdout.writeln('published: sealed mode off. The phone asks to confirm at its next backup.');
      stdout.writeln('What was sealed stays sealed; only this reader can open it.');

    case 'list':
      final (f, s) = await _open(keyFile);
      final (engine, api) = await _engine(f, s);
      for (final e in await engine.liveFiles()) {
        try {
          final m = await engine.manifestOf(e.manifestId);
          final meta = await engine.metaOf(m);
          stdout.writeln('${m.isSealed ? 'sealed' : 'plain '}  ${e.time.toUtc().toIso8601String()}  ${m.size.toString().padLeft(12)}  '
              '${meta['mime'] ?? '-'}  ${meta['title'] ?? e.fileId}');
        } on IntegrityException catch (x) {
          stdout.writeln('unreadable  ${e.fileId}: ${x.message}');
        }
      }
      api.close();

    case 'get':
      if (rest.length != 1) usage('give exactly one output directory');
      final asOfText = opts['as-of'];
      final asOf = asOfText == null ? null : (DateTime.tryParse(asOfText) ?? usage('--as-of: not a date'));
      final (f, s) = await _open(keyFile);
      final (engine, api) = await _engine(f, s);
      var failed = 0;
      final out = await engine.restoreAll(Directory(rest.single), asOf: asOf, onError: (id, e) {
        failed++;
        stderr.writeln('NOT restored $id: $e');
      });
      for (final file in out) {
        stdout.writeln('restored ${file.path} (${await file.length()} bytes, verified)');
      }
      api.close();
      if (failed > 0) fail('$failed files could not be restored');

    case 'fingerprint':
      final (_, s) = await _open(keyFile);
      stdout.writeln('fingerprint:  ${await readerFingerprint(s.key.publicKey)}');
      stdout.writeln('public key:   ${hex(s.key.publicKey)}');

    default:
      usage('unknown command $cmd');
  }
}
