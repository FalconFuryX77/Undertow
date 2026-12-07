"""Looks inside an APK for words that say what the app is (plan finding D2).

Usage: python tool/apk_words.py <app.apk> [--list N]

Unpacks every file (nested archives too: the shells' APKs inside assets),
and searches each file's bytes, and each file's path, for every word in
WORDS, case-insensitive, as UTF-8 and as UTF-16 (little and big endian;
Android's resource tables and binary XML keep strings in UTF-16). A hit is
allowed only if the whole token around it (letters, digits, _ . / -) is in
ALLOWED below, each with its reason. Prints the hits by file and word,
and exits 1 if any is left.

This is a casual look (what `strings` or a text search shows), not an
analysis: anyone who runs the app's code can read every text it shows.
"""
import io
import re
import sys
import zipfile

# What the app does, in the words its own screens use. Lower case.
WORDS = [
    'vault', 'decoy', 'duress', 'undertow', 'secretvault', 'secret vault', 'gesture_unlock', 'gesture unlock',
    'recovery code', 'recovery', 'erase', 'backup', 'back up', 'panic', 'stop code', 'sealed', 'reader',
    'hidden recorder', 'covert', 'disguise', 'evidence', 'forensic', 'checkpoint', 'coerced', 'coercion', 'encrypted',
    'unlock', 'passphrase', 'orbot', 'argon2', 'shell', 'transfer code', 'wipe', 'shred', 'lock screen',
    'secretvault v1 compliance', 'v1 compliance', 'wt-cover',
]

# Whole tokens that may contain a word, and why. Regular expressions,
# matched against the token in lower case.
ALLOWED = [
    # (file, token, why). File and token are regular expressions; the
    # token is matched in lower case.
    (r'AndroidManifest\.xml|resources\.arsc',
     r'(android:)?(allowbackup|fullbackupcontent|backupagent|backupinforeground|restoreanyversion|dataextractionrules)',
     "Android manifest attribute names, present in every app"),
    (r'classes\d*\.dex',
     r'(context\.)?(get)?nobackupfilesdir|isuserunlocked|setunlockeddevicerequired|unlockcanvasandpost|erasecolor|unlock',
     "Android/Java API names: Context.getNoBackupFilesDir, UserManager.isUserUnlocked, "
     "KeyGenParameterSpec.setUnlockedDeviceRequired, Surface.unlockCanvasAndPost, Bitmap.eraseColor, Lock.unlock"),
    (r'classes\d*\.dex',
     r'.*(imagereaders?|imagereaderqueue|perimagereaders?|bufferedreader|inputstreamreader|stringreader|java/io/reader'
     r'|adtsreader|flacframereader|h263reader|id3reader|pesreader|rtp\w*reader|wavheaderreader|createnewreader'
     r'|getactivereader|screenreaderfocusable|lastreaderdequeuedfrom).*',
     "class and method names of Java (java.io.*Reader), Android (ImageReader, screen readers), Media3 extractors "
     "and the Flutter embedding"),
    (r'classes\d*\.dex|lib/[^/]+/libapp\.so',
     r'\d?encrypted|.*(encryptedsharedpreferences|flutterencryptedstorage|__androidx_security_crypto_encrypted_prefs_\w*'
     r'|encrypted_keyset_field_number|encryptedkeyset_?|numbytesofencrypteddata).*',
     "flutter_secure_storage and the AndroidX Security / Tink libraries it uses (any app keeping settings with it)"),
    (r'classes\d*\.dex', r'(no|auto)-backup|backup',
     "WorkManager log texts: 'Migrating WorkDatabase to the no-backup directory', 'an auto-backup is in progress'"),
    (r'classes\d*\.dex', r'.*stacktracerecovery\w*', "kotlinx.coroutines internal class name"),
    (r'classes\d*\.dex', r'nativeshellholderid|shellholderlock|shell\.?|shells\.?',
     "the Flutter Android embedding ('shell' is the engine's own name for itself)"),
    (r'classes\d*\.dex|lib/[^/]+/libapp\.so', r'sealed\.?',
     "the Kotlin and Dart runtimes: 'sealed' is a class modifier in both languages"),
    (r'lib/[^/]+/libapp\.so', r'(dart)?argon2(-|i|d|id)?(mode\.?)?.*',
     "the cryptography package's Argon2 names (the algorithm's own name)"),
    (r'lib/[^/]+/libapp\.so', r'encrypted_size.?', "TLS error text in the Dart runtime's secure sockets"),
    (r'lib/[^/]+/libapp\.so', r'unlocked',
     "flutter_secure_storage's KeychainAccessibility.unlocked (an iOS option, compiled in on Android too)"),
    (r'lib/[^/]+/libapp\.so', r'eraseeof', "Flutter's keyboard key name LogicalKeyboardKey.eraseEof"),
    (r'res/[^/]+\.xml', r'cloud-backup', "the element name Android requires in data extraction rules"),
    (r'resources\.arsc', r'tag_screen_reader_focusable', "an AndroidX Core resource name"),
]

# Files that are byte for byte the same in every app built with this
# Flutter version and these plugins: their words are not the app's.
ALLOWED_FILES = [
    (r'lib/[^/]+/libflutter\.so', 'the Flutter engine (BoringSSL, Vulkan, and its own source paths "flutter/shell/...")'),
    (r'lib/[^/]+/libdartjni\.so', "the jni package's native helper (pthread_mutex_unlock)"),
]


def tokens_around(text, start, end):
    i, j = start, end
    # ASCII only: in a UTF-16 reading of binary data, random bytes become
    # letters of other scripts and would glue onto the token.
    while i > 0 and re.match(r'[A-Za-z0-9_./-]', text[i - 1]):
        i -= 1
    while j < len(text) and re.match(r'[A-Za-z0-9_./-]', text[j]):
        j += 1
    return text[i:j]


def allowed(name, token):
    base = name.split('!/')[-1]
    for fpat, tpat, _ in ALLOWED:
        if re.fullmatch(fpat, base) and re.fullmatch(tpat, token):
            return True
    return False


def scan_bytes(name, data, hits):
    views = [data.decode('latin-1')]
    for enc in ('utf-16-le', 'utf-16-be'):
        for off in (0, 1):
            views.append(data[off:len(data) - ((len(data) - off) % 2)].decode(enc, errors='replace'))
    seen = set()
    for v in views:
        low = v.lower()
        for w in WORDS:
            for m in re.finditer(re.escape(w), low):
                # Not in the middle of a lower-case word ("sensorbottom" is
                # not "orbot"); a capital starts a word ("ImageReader").
                if m.start() > 0 and v[m.start() - 1].isalpha() and v[m.start()].islower():
                    continue
                tok = tokens_around(low, m.start(), m.end())
                if allowed(name, tok):
                    continue
                key = (w, tok[:80])
                if key in seen:
                    continue
                seen.add(key)
                hits.append((name, w, tok[:80]))


def walk(name, data, hits):
    for pattern, _ in ALLOWED_FILES:
        if re.fullmatch(pattern, name):
            return
    scan_bytes('(path) ' + name, name.encode(), hits)
    if data[:2] == b'PK':
        try:
            z = zipfile.ZipFile(io.BytesIO(data))
        except zipfile.BadZipFile:
            z = None
        if z is not None:
            for info in z.infolist():
                if info.is_dir():
                    continue
                walk(name + '!/' + info.filename, z.read(info.filename), hits)
            return
    scan_bytes(name, data, hits)


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    path = sys.argv[1]
    show = 30
    if '--list' in sys.argv:
        show = int(sys.argv[sys.argv.index('--list') + 1])
    with open(path, 'rb') as f:
        data = f.read()
    hits = []
    z = zipfile.ZipFile(io.BytesIO(data))
    for info in z.infolist():
        if not info.is_dir():
            walk(info.filename, z.read(info.filename), hits)
    by_file = {}
    for f, w, tok in hits:
        by_file.setdefault(f, []).append((w, tok))
    for f in sorted(by_file, key=lambda k: -len(by_file[k])):
        print('%5d  %s' % (len(by_file[f]), f))
        for w, tok in by_file[f][:show]:
            print('         %-16s %s' % (w, tok))
    words = {}
    for _, w, _ in hits:
        words[w] = words.get(w, 0) + 1
    print('\nHITS %d (distinct word+token per file)' % len(hits))
    print('by word: ' + ', '.join('%s %d' % kv for kv in sorted(words.items(), key=lambda kv: -kv[1])))
    print('\nallowed tokens:')
    for f, p, why in ALLOWED:
        print('  in %s: %s\n      %s' % (f, p, why))
    print('allowed files:')
    for p, why in ALLOWED_FILES:
        print('  %s\n      %s' % (p, why))
    return 1 if hits else 0


if __name__ == '__main__':
    sys.exit(main())
