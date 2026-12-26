#!/usr/bin/env bash
# Sourced by the phone test scripts.
#
# `flutter test` reinstalls the app and uninstalls it when the run ends,
# which erases the app's private data on the phone. Test runs never leave a
# vault behind, so a vault found there belongs to the phone's owner: refuse
# to run rather than erase it. Nothing outside the app's own private storage
# (photos, downloads, other apps) is ever touched by the tests.
#
# Override, only when that vault is disposable: ALLOW_APP_DATA_RESET=1
phone_guard() {
  local adb="$1" device="$2" pkg="$3"
  if [ "${ALLOW_APP_DATA_RESET:-0}" = "1" ]; then return 0; fi
  if ! "$adb" -s "$device" shell pm list packages 2>/dev/null | tr -d '\r' | grep -qx "package:$pkg"; then
    return 0 # not installed: nothing to lose
  fi
  local listing
  listing="$("$adb" -s "$device" shell run-as "$pkg" ls -a files 2>&1 | tr -d '\r')"
  if printf '%s\n' "$listing" | grep -qiE "not debuggable|unknown package|run-as:"; then
    echo "STOP: the app on this phone is not a debug build, so its data can't be checked."
    echo "Running tests would replace it and erase whatever it holds. Nothing was changed."
    return 1
  fi
  if printf '%s\n' "$listing" | grep -qx "thumbnails.cache"; then
    echo "STOP: the app on this phone holds a vault. Running tests would erase it."
    echo "Nothing was changed. Move that data out first, or set ALLOW_APP_DATA_RESET=1 if it is disposable."
    return 1
  fi
  return 0
}

# Turns the screen off and waits until the recorder hears the volume keys.
# With the screen on it isn't listening (unless told to always), and it only
# starts when Android's screen-off message reaches it: 1.2 s after the power
# key on an idle emulator, later on a busy one. A key pressed before that is
# lost, so a fixed sleep made the tests fail now and then.
screen_off_listening() {
  local adb="$1" device="$2" pkg="$3"
  "$adb" -s "$device" shell input keyevent KEYCODE_SLEEP
  for _ in $(seq 1 60); do
    "$adb" -s "$device" shell dumpsys media_session 2>/dev/null | tr -d '\r' |
      awk -v p="package=$pkg" '$1 ~ /^package=/{mine=($1==p)} mine && $1=="active=true"{f=1} END{exit !f}' && return 0
    sleep 0.5
  done
  echo "script: 30 s after the screen went off the recorder still isn't listening"
  return 1
}

# The cover gallery asks for photo and video access the first time it
# opens; Android's prompt over the app would stop a scripted run (what is
# on screen, a start delivered to the app under it). Grant it after each
# install, as tool/device_test.sh does for flutter test runs.
grant_media() {
  local adb="$1" device="$2" pkg="$3" p
  for p in READ_MEDIA_IMAGES READ_MEDIA_VIDEO READ_EXTERNAL_STORAGE; do
    "$adb" -s "$device" shell pm grant "$pkg" "android.permission.$p" >/dev/null 2>&1 || true
  done
}
