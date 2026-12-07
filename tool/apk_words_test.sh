#!/usr/bin/env bash
# Fails if the app file says what the app is: words such as "vault",
# "decoy", "duress", "recovery code" as plain text (UTF-8 or UTF-16, any
# case) in any file inside the APK, or in a file name. See tool/apk_words.py
# for the words and the allow-list, with the reason for each entry.
#
# Usage: tool/apk_words_test.sh [path/to/app.apk]
#   With no path, builds the release APK first (tool/build_release.sh).
#
# This is a casual look (what `strings` or a text search shows), not an
# analysis: the app decodes its texts to show them, and anyone who runs or
# studies its code can read them.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APK="${1:-}"
if [ -z "$APK" ]; then
  bash "$ROOT/tool/build_release.sh"
  APK="$ROOT/build/app/outputs/flutter-apk/app-release.apk"
fi
python "$ROOT/tool/texts.py" check
python "$ROOT/tool/apk_words.py" "$APK"
