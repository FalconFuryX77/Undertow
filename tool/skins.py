"""The launcher skins, written everywhere they are needed from one list.

The list is `Skin.all` in lib/cover/skins.dart (id, name in the launcher,
alias class). Android needs it in three more places, which this writes:
  - the activity-aliases in android/app/src/main/AndroidManifest.xml
  - the map ALIASES in android/.../Skins.kt
  - each icon's two wrappers, res/mipmap-anydpi-v26 (adaptive, with the
    one-colour layer) and res/mipmap-anydpi (Android 7)

  python tool/skins.py gen      write them
  python tool/skins.py check    fail if one is out of date

The drawings are not made here: a skin needs res/drawable/ic_skin_<id>_bg,
_fg and _mono.xml. To add one, draw those three, add its line to the list,
run gen, then the tests ("skins" in test/cover_test.dart).

An id or alias in use must not change: a phone keeps its choice by them.
"""
import os
import re
import sys
from xml.sax.saxutils import escape

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DART = 'lib/cover/skins.dart'
MANIFEST = 'android/app/src/main/AndroidManifest.xml'
KOTLIN = 'android/app/src/main/kotlin/com/videotrimmer/local/Skins.kt'
RES = 'android/app/src/main/res'

ALIAS = '''        <activity-alias
            android:name=".{alias}"
            android:targetActivity=".MainActivity"
            android:label="{label}"
            android:icon="@mipmap/ic_skin_{id}"
            android:enabled="{on}"
            android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.MAIN"/>
                <category android:name="android.intent.category.LAUNCHER"/>
            </intent-filter>
        </activity-alias>
'''
ADAPTIVE = '''<?xml version="1.0" encoding="utf-8"?>
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@drawable/ic_skin_{id}_bg"/>
    <foreground android:drawable="@drawable/ic_skin_{id}_fg"/>
    <monochrome android:drawable="@drawable/ic_skin_{id}_mono"/>
</adaptive-icon>
'''
LAYERS = '''<?xml version="1.0" encoding="utf-8"?>
<layer-list xmlns:android="http://schemas.android.com/apk/res/android">
    <item android:drawable="@drawable/ic_skin_{id}_bg"/>
    <item android:drawable="@drawable/ic_skin_{id}_fg"/>
</layer-list>
'''


def read(path):
    """The file's text with plain line ends, or None."""
    p = os.path.join(ROOT, path)
    return open(p, encoding='utf-8').read() if os.path.exists(p) else None


def write(path, text):
    """Keeps the line ends the file has (a Windows checkout has \\r\\n)."""
    p = os.path.join(ROOT, path)
    crlf = os.path.exists(p) and b'\r\n' in open(p, 'rb').read()
    with open(p, 'w', encoding='utf-8', newline='\r\n' if crlf else '\n') as f:
        f.write(text)


def between(path, start, end, body):
    """The file with what stands between the two marks replaced by body."""
    text = read(path)
    if text.count(start) != 1 or end not in text.split(start)[1]:
        sys.exit('%s: the marks around the skins are gone' % path)
    head, rest = text.split(start)
    return head + start + body + rest[rest.index(end):]


def skins():
    block = re.search(r'List<Skin> all = \[\n(.*?)\n  \];', read(DART), re.S).group(1)
    found = re.findall(r"Skin\('([a-z_]+)', '([^'\\]+)', '\$_pkg\.(\w+)'\),", block)
    if len(found) != block.count('Skin('):
        sys.exit('%s: a line of the list is not in the usual form' % DART)
    return found


def files():
    """Every generated file: path -> what it should hold."""
    all_ = skins()
    default = re.search(r"defaultSkin = Skin\('(\w+)'", read(DART)).group(1)
    out = {
        MANIFEST: between(
            MANIFEST, '<!-- Skins: written by tool/skins.py from lib/cover/skins.dart. -->\n', '        <!-- Skins end. -->',
            ''.join(ALIAS.format(alias=a, label=escape(n, {'"': '&quot;'}), id=i, on='true' if i == default else 'false')
                    for i, n, a in all_)),
        KOTLIN: between(KOTLIN, 'val ALIASES = linkedMapOf(\n', '    )\n',
                        ''.join('        "%s" to "$PKG.%s",\n' % (i, a) for i, _, a in all_)),
    }
    for i, _, _ in all_:
        for layer in ('bg', 'fg', 'mono'):
            if read('%s/drawable/ic_skin_%s_%s.xml' % (RES, i, layer)) is None:
                sys.exit('no drawing: %s/drawable/ic_skin_%s_%s.xml' % (RES, i, layer))
        out['%s/mipmap-anydpi-v26/ic_skin_%s.xml' % (RES, i)] = ADAPTIVE.format(id=i)
        out['%s/mipmap-anydpi/ic_skin_%s.xml' % (RES, i)] = LAYERS.format(id=i)
    return out


def main():
    what = sys.argv[1] if len(sys.argv) == 2 else ''
    if what not in ('gen', 'check'):
        print(__doc__)
        return 2
    stale = [p for p, text in files().items() if read(p) != text]
    if what == 'gen':
        for p in stale:
            write(p, files()[p])
        print('%d skins, %d files written' % (len(skins()), len(stale)))
        return 0
    for p in stale:
        print('out of date: ' + p)
    return 1 if stale else 0


if __name__ == '__main__':
    sys.exit(main())
