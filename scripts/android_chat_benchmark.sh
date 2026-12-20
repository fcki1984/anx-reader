#!/usr/bin/env bash
# Called only by the disposable CI emulator, after the signed APK and PDF tests.
set -euo pipefail

[[ "${GITHUB_ACTIONS:-}" == true ]] || { echo "CI only"; exit 1; }
apk="${1:?expected the original signed x86_64 APK}"
test -s "$apk"
device="$(adb get-serialno)"
[[ "$device" == emulator-* ]] || { echo "Expected the CI emulator"; exit 1; }
export ANDROID_SERIAL="$device"
package=com.anxcye.anx_reader
remove_test_app() {
  if adb shell pm path "$package" | grep -q '^package:'; then
    adb uninstall "$package"
  fi
}
restore_release() {
  remove_test_app
  adb install "$apk"
}
# The preceding test may have left its debug package running. Do not rely on
# an in-place update or permit its process to serve the next driver connection.
remove_test_app
trap restore_release EXIT
adb shell input keyevent KEYCODE_WAKEUP
adb shell wm dismiss-keyguard
adb shell svc power stayon true
export FLUTTER_TEST_OUTPUTS_DIR=chat-android-debug
timeout --kill-after=30s 18m flutter drive --no-pub --debug -d "$device" --timeout=900 \
  --driver=test_driver/chat_baseline.dart --target=integration_test/chat_baseline.dart
