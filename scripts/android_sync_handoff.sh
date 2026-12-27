#!/usr/bin/env bash
# Debug target runs only on a dedicated, disposable Actions
# emulator. No device file is pulled or backed up via adb.
set -euo pipefail

[[ "${GITHUB_ACTIONS:-}" == true ]] || { echo "CI only"; exit 1; }
step="${1:?expected send or receive}"
[[ "$step" == send || "$step" == receive ]] || exit 1
device="$(adb get-serialno)"
[[ "$device" == emulator-* ]] || { echo "Expected the CI emulator"; exit 1; }
export ANDROID_SERIAL="$device"
export FLUTTER_TEST_OUTPUTS_DIR="handoff/driver-$step"
payload=""
if [[ "$step" == receive ]]; then
  # Compress the two JSON documents before Flutter re-encodes Dart defines
  # for Gradle. Linux has a 128 KiB per-argument limit.
  payload="$(python3 - <<'PY'
import base64, gzip, json, pathlib
def read(name):
    return json.loads(pathlib.Path(f'handoff/{name}.json').read_bytes())

data = {'local': read('android-local'), 'cloud': read('windows-cloud')}
encoded = base64.b64encode(gzip.compress(json.dumps(data).encode())).decode()
if len(encoded) > 80000:
    raise ValueError('Handoff too large for Gradle')
print(encoded)
PY
)"
fi

remove_test_app() {
  if adb shell pm path com.anxcye.anx_reader | grep -q '^package:'; then
    adb uninstall com.anxcye.anx_reader
  fi
}
remove_test_app
trap remove_test_app EXIT
adb shell input keyevent KEYCODE_WAKEUP
adb shell wm dismiss-keyguard
timeout --kill-after=30s 16m flutter drive --no-pub --debug -d "$device" --timeout=840 \
  --dart-define="HANDOFF_STEP=$step" --dart-define="HANDOFF_PAYLOAD=$payload" \
  --driver=test_driver/chat_baseline.dart --target=integration_test/sync_handoff.dart
python3 - "$step" "$FLUTTER_TEST_OUTPUTS_DIR" <<'PY'
import json, pathlib, sys
step, root = sys.argv[1:]
data = json.loads((pathlib.Path(root) / 'integration_response_data.json').read_bytes())
if data['step'] != step:
    raise ValueError('Wrong handoff stage')
if step == 'send':
    for name in ('cloud', 'local'):
        pathlib.Path(f'handoff/android-{name}.json').write_text(
            json.dumps(data[name], ensure_ascii=False), encoding='utf-8')
print(f'Android cloud record handoff {step}: PASS')
PY
