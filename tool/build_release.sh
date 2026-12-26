#!/usr/bin/env bash
# Builds the release APK so that a casual look inside it shows nothing of
# what the app is (plan finding D2/D3):
#  - the telling texts are regenerated with a fresh key (tool/texts.py);
#  - Dart names are obfuscated, and their symbols kept outside the APK
#    (--obfuscate --split-debug-info): keep build/symbols/<version> with
#    the release, or crash reports can't be read;
#  - the build runs from a neutral path, because one file (Flutter's
#    plugin registrant) goes in under its full path on the build machine.
#    On Windows a free drive letter is mapped to the project (subst); else
#    a link in /tmp. Set BUILD_DIR to choose.
#
# It starts without the native libraries an earlier build left behind, and
# fails if the APK holds one that is not expected (tool/apk_libs.py).
#
# Usage: tool/build_release.sh [extra flutter build args, e.g. --split-per-abi]
# Output: build/app/outputs/flutter-apk/app-release.apk (or per ABI)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="$(sed -n 's/^version: *//p' "$ROOT/pubspec.yaml")"

python "$ROOT/tool/texts.py" gen >/dev/null

MAPPED=""
cleanup() {
  if [ -n "$MAPPED" ]; then
    if [ -n "${WINDIR:-}" ]; then MSYS2_ARG_CONV_EXCL='*' subst.exe "$MAPPED" /d >/dev/null 2>&1 || true
    else rm -f "$MAPPED"; fi
  fi
}
trap cleanup EXIT

if [ -n "${BUILD_DIR:-}" ]; then
  DIR="$BUILD_DIR"
elif [ -n "${WINDIR:-}" ]; then
  for L in P Q R S T U V W Y Z; do
    if [ ! -e "/$(echo $L | tr A-Z a-z)/" ] && MSYS2_ARG_CONV_EXCL='*' subst.exe "$L:" "$(cygpath -w "$ROOT")" >/dev/null 2>&1; then
      MAPPED="$L:"
      DIR="/$(echo $L | tr A-Z a-z)"
      break
    fi
  done
  [ -n "$MAPPED" ] || { echo "no free drive letter for a neutral build path"; exit 1; }
else
  DIR="/tmp/b$$"
  ln -s "$ROOT" "$DIR"
  MAPPED="$DIR"
fi

cd "$DIR"
# Flutter fills this folder for packages that bring native libraries, but
# does not empty it when such a package is gone.
rm -rf build/native_assets/android
touch build/.release_start 2>/dev/null || { mkdir -p build; touch build/.release_start; }
flutter build apk --release --obfuscate --split-debug-info="build/symbols/$VERSION" "$@"

# The APKs just built (one, or one per ABI).
APKS=()
while IFS= read -r f; do APKS+=("$f"); done < <(find build/app/outputs/flutter-apk -name '*-release.apk' -newer build/.release_start)
[ ${#APKS[@]} -gt 0 ] || { echo "no APK was built"; exit 1; }
python tool/apk_libs.py "${APKS[@]}"
