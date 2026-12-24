"""Fails if an APK holds a native library that is not expected.

Usage: python tool/apk_libs.py <app.apk> [more.apk ...]

Flutter copies whatever lies in build/native_assets/android into the app. A
library left there by an older version of the project went into v3.0.0 to
v3.2.1 that way, unused. A new library belongs in EXPECTED only once it is
known where it comes from; tool/apk_words.py then has to allow its words too.
"""
import re
import sys
import zipfile

EXPECTED = {
    'libapp.so': "the app's own code (Dart)",
    'libflutter.so': 'the Flutter engine',
    'libdartjni.so': "the jni package's helper",
}


def unexpected(path):
    with zipfile.ZipFile(path) as z:
        libs = [n for n in z.namelist() if re.search(r'\.so(\.|$)', n)]
    if not libs:
        return ['no native library at all: not a Flutter app']
    return [n for n in libs if not re.fullmatch(r'lib/[^/]+/[^/]+', n) or n.split('/')[-1] not in EXPECTED]


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    bad = False
    for path in sys.argv[1:]:
        for name in unexpected(path):
            print('%s: unexpected: %s' % (path, name))
            bad = True
    if bad:
        print('Expected only: ' + ', '.join('%s (%s)' % kv for kv in EXPECTED.items()))
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main())
