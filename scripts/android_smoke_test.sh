#!/usr/bin/env bash
set -euo pipefail

APK="${1:?Usage: android_smoke_test.sh <path-to-x86_64-apk> [--run-pdf-e2e|--tts-only]}"
RUN_PDF_E2E="${2:-}"
[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted ]] || {
  echo "Only run on a disposable GitHub-hosted emulator" >&2
  exit 1
}
ANDROID_SERIAL="$(adb get-serialno)"
[[ "$ANDROID_SERIAL" == emulator-* ]] || exit 1
export ANDROID_SERIAL
ls -lh "$APK"

# Suppress background ANR dialogs (such as Pixel Launcher during cold emulator boot).
adb shell settings put secure anr_show_background 0 || true
adb shell settings put global show_first_crash_dialog 0 || true

adb logcat -c
adb logcat -v threadtime -s flutter AndroidRuntime ActivityManager > android-session.txt &
LOG_PID=$!
trap 'kill "$LOG_PID" 2>/dev/null || true' EXIT
adb install "$APK"
FLAGS=$(adb shell dumpsys package com.anxcye.anx_reader | grep -E '^ *flags=|^ *pkgFlags=')
if grep -qw DEBUGGABLE <<< "$FLAGS"; then
  echo "Release APK is debuggable" >&2
  exit 1
fi
echo "Release APK check passed (DEBUGGABLE absent)"
# Inspect the installed merged manifest. Media-session notifications are
# exempt from Android 13's general notification permission.
manifest="$(adb shell dumpsys package com.anxcye.anx_reader)"
if [[ -n "${EXPECTED_BUILD:-}" ]]; then
  grep -Eq "versionCode=${EXPECTED_BUILD}([[:space:]]|$)" <<<"$manifest" || {
    echo "::error::Signed APK has the wrong build number"
    exit 1
  }
  echo "Android signed clean install: PASS versionCode=$EXPECTED_BUILD"
fi
for permission in WAKE_LOCK FOREGROUND_SERVICE FOREGROUND_SERVICE_MEDIA_PLAYBACK; do
  grep -qw "android.permission.$permission" <<<"$manifest" || {
    echo "::error::Missing installed permission $permission"
    exit 1
  }
done
if grep -qw android.permission.POST_NOTIFICATIONS <<<"$manifest"; then
  echo 'Installed APK declares POST_NOTIFICATIONS'
else
  echo 'Installed APK uses the media session notification exemption'
fi
adb shell am start -W -n com.anxcye.anx_reader/.MainActivity

export RUN_PDF_E2E
# Wait for Flutter engine, DB init, pdfrx warmup, and UI render while dismissing
# any emulator system ANR dialogs (e.g. "Pixel Launcher isn't responding").
python3 - <<'PY'
import os
import re
import subprocess
import time
import xml.etree.ElementTree as ET

APP_PKG = "com.anxcye.anx_reader"
BOUNDS_RE = re.compile(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]")


def adb(*args, check=False):
    return subprocess.run(
        ["adb", *args],
        capture_output=True,
        text=True,
        check=check,
    )


def dump_ui(dest_file):
    adb("shell", "uiautomator", "dump", "/sdcard/window_dump.xml")
    res = adb("pull", "/sdcard/window_dump.xml", dest_file)
    return res.returncode == 0 and os.path.exists(dest_file)


def parse_bounds(bounds_str):
    m = BOUNDS_RE.match(bounds_str or "")
    if not m:
        return None
    x1, y1, x2, y2 = map(int, m.groups())
    return ((x1 + x2) // 2, (y1 + y2) // 2)


def inspect_ui(xml_file):
    app_nodes = 0
    labeled_nodes = 0
    sample_labels = []
    anr_button = None
    skip_button = None

    if not os.path.exists(xml_file):
        return app_nodes, labeled_nodes, sample_labels, anr_button, skip_button

    tree = ET.parse(xml_file)
    for node in tree.iter("node"):
        pkg = node.attrib.get("package", "")
        rid = node.attrib.get("resource-id", "")
        text = node.attrib.get("text", "")
        desc = node.attrib.get("content-desc", "")
        label = desc or text

        if pkg == "android" and (
            rid in ("android:id/aerr_close", "android:id/aerr_wait")
            or text in ("Close app", "Wait")
        ):
            if anr_button is None or rid == "android:id/aerr_close":
                center = parse_bounds(node.attrib.get("bounds", ""))
                if center:
                    anr_button = (rid or text, center)

        if pkg == APP_PKG:
            app_nodes += 1
            if label:
                labeled_nodes += 1
                if len(sample_labels) < 12:
                    sample_labels.append(label)
                if skip_button is None and label.strip().lower() == "skip":
                    center = parse_bounds(node.attrib.get("bounds", ""))
                    if center:
                        skip_button = center

    return app_nodes, labeled_nodes, sample_labels, anr_button, skip_button


# Give initial boot + Flutter first frame a moment to settle.
time.sleep(10)

ready = False
skip_coords = None
for attempt in range(1, 8):
    dump_ui("android-ui-dump.xml")
    app_nodes, labeled_nodes, labels, anr_btn, skip_btn = inspect_ui("android-ui-dump.xml")
    print(
        f"[Attempt {attempt}] app_nodes={app_nodes}, labeled_nodes={labeled_nodes}, "
        f"anr_dialog={anr_btn}, labels={labels}"
    )

    if anr_btn is not None:
        name, (cx, cy) = anr_btn
        print(f"Dismissing system ANR dialog via {name} at ({cx}, {cy})...")
        adb("shell", "input", "tap", str(cx), str(cy))
        time.sleep(2)
        adb("shell", "am", "start", "-W", "-n", f"{APP_PKG}/.MainActivity")
        time.sleep(3)
        continue

    if app_nodes >= 2 and labeled_nodes >= 1:
        ready = True
        skip_coords = skip_btn
        break

    time.sleep(3)

# Capture launch screenshot (Onboarding or HomePage).
with open("android-launch-screenshot.png", "wb") as f:
    subprocess.run(["adb", "exec-out", "screencap", "-p"], stdout=f, check=True)

# If onboarding "Skip" is visible, tap it to verify entering HomePage / Bookshelf too.
if skip_coords is not None:
    cx, cy = skip_coords
    print(f"Tapping onboarding Skip button at ({cx}, {cy})...")
    adb("shell", "input", "tap", str(cx), str(cy))
    time.sleep(5)
    dump_ui("android-home-ui-dump.xml")
    h_nodes, h_labeled, h_labels, h_anr, _ = inspect_ui("android-home-ui-dump.xml")
    if h_anr is not None:
        _, (ax, ay) = h_anr
        adb("shell", "input", "tap", str(ax), str(ay))
        time.sleep(2)
        dump_ui("android-home-ui-dump.xml")
        h_nodes, h_labeled, h_labels, _, _ = inspect_ui("android-home-ui-dump.xml")
    print(f"[HomePage] app_nodes={h_nodes}, labeled_nodes={h_labeled}, labels={h_labels}")
    with open("android-home-screenshot.png", "wb") as f:
        subprocess.run(["adb", "exec-out", "screencap", "-p"], stdout=f, check=True)

def tap_tab(name, xml_path):
    for node in ET.parse(xml_path).iter('node'):
        label = node.get('content-desc') or node.get('text') or ''
        if label.startswith(name + '\nTab '):
            x, y = parse_bounds(node.get('bounds'))
            adb('shell', 'input', 'tap', str(x), str(y), check=True)
            return
    raise RuntimeError(f'{name} tab missing in {xml_path}')


# Keep the signed app on the empty dashboard beyond the reported 45–65s
# disconnect window. Verify it still handles input, not just that a PID exists.
if not ready or skip_coords is None:
    raise SystemExit("Expected the first start of a clean installation")
if not dump_ui("android-first-shelf.xml") or "Import books" not in open("android-first-shelf.xml").read():
    raise SystemExit("The new reader did not open its bookshelf")
print("Android signed clean install: PASS welcome and empty shelf")

if os.environ["RUN_PDF_E2E"] != "--tts-only":
    original = adb('shell', 'pidof', APP_PKG, check=True).stdout.strip()
    tap_tab('Statistics', 'android-home-ui-dump.xml' if skip_coords else 'android-ui-dump.xml')
    for index in range(7):
        time.sleep(10)
        assert adb('shell', 'pidof', APP_PKG, check=True).stdout.strip() == original
        if index in (0, 6):
            with open(f'android-statistics-{index}.png', 'wb') as screenshot:
                subprocess.run(['adb', 'exec-out', 'screencap', '-p'], check=True, stdout=screenshot, timeout=15)
    assert dump_ui('android-statistics.xml')
    assert 'NaN%' not in open('android-statistics.xml').read()
    assert any(label in open('android-statistics.xml').read() for label in ('days streak', 'Best streak'))
    tap_tab('Books', 'android-statistics.xml')
    time.sleep(2)
    assert dump_ui('android-returned.xml') and 'Import books' in open('android-returned.xml').read()
    print('Android release dashboard: PASS 70s empty statistics and return to books')

PY

PID="$(adb shell pidof com.anxcye.anx_reader | tr -d '\r' || true)"
echo "Running PID: ${PID}"

adb logcat -d > android-logcat.txt
if [ -n "$PID" ]; then
  adb logcat -d --pid="$PID" > android-app-logcat.txt || true
else
  touch android-app-logcat.txt
fi
adb shell dumpsys gfxinfo com.anxcye.anx_reader > android-gfxinfo.txt || true

echo "=== Key App Logcat Lines ==="
grep -E "flutter|Anx|pdfrx|Database|AudioService|AndroidRuntime|FATAL|Exception|Error" android-app-logcat.txt | tail -n 80 || true
echo "=== Activity Launch Lines ==="
grep -E "Displayed com\.anxcye\.anx_reader|Fully drawn com\.anxcye\.anx_reader|Splash Screen com\.anxcye\.anx_reader" android-logcat.txt | tail -n 20 || true

if [ -z "$PID" ]; then
  echo "::error::Anx Reader process exited or crashed during startup!"
  grep -E "AndroidRuntime|flutter|FATAL|com\.anxcye\.anx_reader" android-logcat.txt | tail -n 120 || true
  exit 1
fi

if grep -En "FATAL EXCEPTION|Unhandled Exception|PathNotFoundException|LateInitializationError|UnsatisfiedLinkError|pdfrxFlutterInitialize failed" android-app-logcat.txt; then
  echo "::error::Fatal startup or PDFium exception detected in app logcat!"
  exit 1
fi

if grep -A 5 "FATAL EXCEPTION" android-logcat.txt | grep -q "com.anxcye.anx_reader"; then
  echo "::error::AndroidRuntime FATAL EXCEPTION detected for com.anxcye.anx_reader!"
  grep -A 30 "FATAL EXCEPTION" android-logcat.txt | head -n 60
  exit 1
fi

python3 - <<'PY'
import os
import struct
import xml.etree.ElementTree as ET
import zlib

with open("android-launch-screenshot.png", "rb") as f:
    data = f.read()
assert data[:8] == b"\x89PNG\r\n\x1a\n", "Invalid PNG header"
pos = 8
width = height = 0
idat = bytearray()
while pos < len(data):
    length = struct.unpack(">I", data[pos:pos + 4])[0]
    ctype = data[pos + 4:pos + 8]
    chunk = data[pos + 8:pos + 8 + length]
    pos += 12 + length
    if ctype == b"IHDR":
        width, height = struct.unpack(">II", chunk[:8])
    elif ctype == b"IDAT":
        idat.extend(chunk)
    elif ctype == b"IEND":
        break

raw = zlib.decompress(bytes(idat))
stride = max(1, len(raw) // 50000)
unique_vals = len(set(raw[::stride]))
print(f"Launch screenshot: {width}x{height}, raw_bytes={len(raw)}, sampled_unique_bytes={unique_vals}")
if width == 0 or height == 0 or unique_vals < 16:
    raise SystemExit("ERROR: Screenshot appears blank or stuck on a flat splash screen!")

app_nodes = 0
labeled_nodes = 0
for dump_file in ("android-home-ui-dump.xml", "android-ui-dump.xml"):
    if not os.path.exists(dump_file):
        continue
    tree = ET.parse(dump_file)
    for node in tree.iter("node"):
        if node.attrib.get("package") == "com.anxcye.anx_reader":
            app_nodes += 1
            if node.attrib.get("content-desc") or node.attrib.get("text"):
                labeled_nodes += 1

logcat = open("android-logcat.txt", errors="ignore").read()
splash_exited = "Splash Screen com.anxcye.anx_reader EXITING" in logcat
fully_drawn = "Fully drawn com.anxcye.anx_reader/.MainActivity" in logcat

print(
    f"Verification: app_nodes={app_nodes}, labeled_nodes={labeled_nodes}, "
    f"splash_exited={splash_exited}, fully_drawn={fully_drawn}"
)
if labeled_nodes < 1 and not (splash_exited and fully_drawn):
    raise SystemExit(
        "ERROR: Flutter UI did not appear to leave splash screen "
        f"(labeled_nodes={labeled_nodes}, splash_exited={splash_exited}, fully_drawn={fully_drawn})!"
    )
PY

echo "Android emulator release APK smoke test PASSED!"

if [[ "${CHECK_CLOUD:-false}" == "true" ]]; then
  adb shell settings put secure immersive_mode_confirmations confirmed
  # Never capture the account dialog or authentication traffic in artifacts.
  kill "$LOG_PID"
  wait "$LOG_PID" || true
  trap - EXIT
  python3 -B scripts/android_cloud_test.py
  adb logcat -c
  adb logcat -v threadtime -s flutter AndroidRuntime ActivityManager >> android-session.txt &
  LOG_PID=$!
  trap 'kill "$LOG_PID" 2>/dev/null || true' EXIT
fi

if [[ "$RUN_PDF_E2E" == "--run-pdf-e2e" || "$RUN_PDF_E2E" == "--tts-only" ]]; then
  ONLY_TTS=false
  if [[ "$RUN_PDF_E2E" == "--tts-only" ]]; then ONLY_TTS=true; fi
  echo "=== Phase 2: Android integration tests ($RUN_PDF_E2E) ==="
  # Uninstall release APK first so debug-signed integration_test APK never hits
  # INSTALL_FAILED_UPDATE_INCOMPATIBLE when custom release keystore is enabled.
  adb uninstall com.anxcye.anx_reader || true
  # The first full-screen activity can trigger Android's one-time system
  # navigation tutorial, which consumes Back before the app sees it.
  adb shell settings put secure immersive_mode_confirmations confirmed
  DEVICE_ID="$(adb devices | awk '$2=="device" {print $1; exit}')"
  echo "Running integration_test/pdf_e2e_test.dart on device: ${DEVICE_ID:-emulator-5554}"
  # Flutter encodes all defines again into a single Gradle argument. Linux
  # rejects it past 128 KiB, so compress the HTML before passing it on.
  epub_fixture() {
    gzip -nc "$1" | base64 | tr -d '\r\n'
  }
  # Inspect the live stack only. The history below it includes old owners.
  check_narration_focus() {
    local expected="$1" dump stack attempt
    # Screen transitions and focus callbacks are asynchronous. Require the
    # actual owner to settle within three seconds, including on slow AVDs.
    for attempt in {0..12}; do
      if (( attempt > 0 )); then sleep 0.25; fi
      dump="$(adb shell dumpsys audio </dev/null)"
      if ! grep -qi 'Audio Focus stack entries' <<<"$dump"; then
        echo "::error::Android did not expose a readable audio focus stack"
        return 1
      fi
      stack="$(awk '
        /Audio Focus stack entries/ { reading=1; next }
        reading && /source:/ { print; next }
        reading && /[^[:space:]]/ { exit }
      ' <<<"$dump")"
      if [[ "$expected" == "held" ]]; then
        tail -n 1 <<<"$stack" | grep -qF 'com.anxcye.anx_reader' || continue
      elif grep -qF 'com.anxcye.anx_reader' <<<"$stack"; then
        continue
      fi
      echo "Android narration audio focus $expected: PASS (retries=$attempt)"
      return 0
    done
    echo "::error::Expected Android narration audio focus $expected, active entries: $(grep -c 'source:' <<<"$stack" || true)"
    return 1
  }
  control_narration() {
    # Global dispatch can go to the last app that produced audio. The long
    # EPUB fixture simulates speech, so address its real media session.
    local command="$1" sessions reply
    sessions="$(adb shell cmd media_session list-sessions </dev/null)"
    if ! grep -qF 'tag=media-session, package=com.anxcye.anx_reader' <<<"$sessions" ||
       [[ "$(grep -cF 'tag=media-session,' <<<"$sessions")" != 1 ]]; then
      echo "::error::No unique active Anx Reader media session for $command"
      return 1
    fi
    reply="$(printf '%s\nq\n' "$command" | adb shell -T cmd media_session monitor media-session 2>&1)"
    if [[ "$reply" != *"Monitoring session media-session"* ]] ||
       grep -Eqi 'error|failed to dispatch|invalid command' <<<"$reply"; then
      echo "::error::Could not send $command to Anx Reader media session"
      return 1
    fi
    echo "Android narration sent $command to Anx Reader media session"
  }
  # A backgrounded Flutter test no longer pumps frames. Fail with the actual
  # focused window instead of hanging until the workflow is cancelled.
  check_reader_window() {
    local stage="$1" focus attempt
    for attempt in 1 2 3; do
      focus="$(adb shell dumpsys window </dev/null | grep -E 'mCurrentFocus=|mFocusedApp=' || true)"
      if grep -Eq 'mCurrentFocus=.*com[.]anxcye[.]anx_reader/.*MainActivity' <<<"$focus"; then
        echo "Android reader foreground after $stage: $focus"
        return 0
      fi
      sleep 0.4
    done
    echo "::error::Reader lost foreground after $stage: $focus" >&2
    adb shell am force-stop com.anxcye.anx_reader </dev/null
    return 1
  }
  # The normal CI suite disables Android animation. Check the real keyboard
  # channel on disposable API 36/37 AVDs before restoring their prior settings.
  motion=false
  back_gesture=false
  sdk_int="$(adb shell getprop ro.build.version.sdk | tr -d '\r')"
  echo "Android integration scope: sdk=${sdk_int}, only_tts=${ONLY_TTS}"
  if [[ -n "${EXPECTED_SDK:-}" && "$sdk_int" != "$EXPECTED_SDK" ]]; then
    echo "::error::Requested API $EXPECTED_SDK but found $sdk_int" >&2
    exit 1
  fi
  if [[ "${GITHUB_ACTIONS:-}" == true && "$DEVICE_ID" == emulator-* ]] &&
      [[ "$sdk_int" =~ ^(36|37)$ ]]; then
    motion=true
    back_gesture=true
    ime_settings=(global:animator_duration_scale global:transition_animation_scale
                  global:window_animation_scale secure:show_ime_with_hard_keyboard)
    declare -A ime_before
    nav_mode_before="$(adb shell settings get secure navigation_mode | tr -d '\r' || true)"
    restore_ime_settings() {
      local setting namespace name old
      for setting in "${ime_settings[@]}"; do
        namespace="${setting%:*}"
        name="${setting#*:}"
        old="${ime_before[$setting]}"
        if [[ "$old" == null ]]; then
          adb shell settings delete "$namespace" "$name" </dev/null
        else
          adb shell settings put "$namespace" "$name" "$old" </dev/null
        fi
      done
      if [[ "$back_gesture" == true && "$nav_mode_before" != "2" ]]; then
        if [[ "$nav_mode_before" == "0" ]]; then
          adb shell cmd overlay enable-exclusive com.android.internal.systemui.navbar.threebutton </dev/null || true
        else
          adb shell cmd overlay disable com.android.internal.systemui.navbar.gestural </dev/null || true
        fi
      fi
    }
    for setting in "${ime_settings[@]}"; do
      ime_before[$setting]="$(adb shell settings get "${setting%:*}" "${setting#*:}" | tr -d '\r')"
    done
    trap 'kill "$LOG_PID" 2>/dev/null || true; restore_ime_settings' EXIT
    for setting in "${ime_settings[@]}"; do
      adb shell settings put "${setting%:*}" "${setting#*:}" 1
    done
    if [[ "$back_gesture" == true ]]; then
      adb shell cmd overlay enable-exclusive com.android.internal.systemui.navbar.gestural </dev/null || true
      sleep 1
      echo "API $sdk_int navigation_mode=$(adb shell settings get secure navigation_mode | tr -d '\r' || true)"
    fi
  fi
  # The AVD can stop delivering frames if an activity is dismissed. Bound
  # both sides of the pipe. Keep the last host action visible on failure.
  adb() {
    local rc
    timeout --kill-after=5s 45s adb "$@" && return 0
    rc=$?
    if (( rc == 124 || rc == 137 )); then
      echo "::error::Timed out on Android $sdk_int during adb ${1:-} ${2:-}" >&2
    fi
    return "$rc"
  }
  timeout --kill-after=20s 22m flutter test integration_test/pdf_e2e_test.dart -r expanded -d "${DEVICE_ID:-emulator-5554}" \
    --dart-define="TEST_MODEL_DOWNLOAD=${TEST_MODEL_DOWNLOAD:-false}" \
    --dart-define="TEST_READER_MOTION=$motion" \
    --dart-define="TEST_BACK_GESTURE=$back_gesture" \
    --dart-define="TEST_MARKDOWN_ADB=true" \
    --dart-define="TEST_ONLY_TTS=$ONLY_TTS" \
    --dart-define="TEST_TTS_BACKGROUND=true" \
    --dart-define="EPUB_MOTION_TEST=$(epub_fixture test/epub_motion_test.html)" \
    --dart-define="EPUB_CURL_TEST=$(epub_fixture test/epub_page_curl_test.html)" \
    --dart-define="EPUB_PASSAGE_TEST=$(epub_fixture test/epub_passage_test.html)" \
    --dart-define="EPUB_OUTLINE_TEST=$(epub_fixture test/epub_outline_test.html)" \
    --dart-define="EPUB_TOUCH_TEST=$(epub_fixture test/epub_touch_test.html)" \
    --dart-define="EPUB_FOCUS_TEST=$(epub_fixture test/epub_focus_test.html)" \
    --dart-define="EPUB_ANNOTATION_TEST=$(epub_fixture test/epub_annotation_translation_test.html)" \
    --dart-define="EPUB_NARRATION_TEST=$(epub_fixture test/epub_narration_test.html)" \
    --dart-define="EPUB_SENTENCE_TEST=$(epub_fixture test/epub_sentence_test.html)" | {
    directory_steps=""
    while IFS= read -r line; do
      printf '%s\n' "$line"
      if [[ "$motion" == true && "$line" == *ANX_PANEL_TYPE_IME* ]]; then
        adb shell input keyevent KEYCODE_X </dev/null
      elif [[ "$motion" == true && "$line" == *ANX_PANEL_HIDE_IME* ]]; then
        adb shell input keyevent KEYCODE_BACK </dev/null
      elif [[ "$motion" == true && "$line" == *ANX_PANEL_CLOSE_SHEET* ]]; then
        adb shell input keyevent KEYCODE_BACK </dev/null
      elif [[ "$back_gesture" == true && "$line" == *ANX_DIRECTORY_BEGIN* ]]; then
        directory_steps+=" begin"
        adb shell cmd overlay enable-exclusive com.android.internal.systemui.navbar.gestural </dev/null
        for setting in "${ime_settings[@]}"; do
          adb shell settings put "${setting%:*}" "${setting#*:}" 1 </dev/null
        done
      elif [[ "$back_gesture" == true && "$line" == *"Android reader: PASS fast, slow, cancel, scrim and next independent turn"* ]]; then
        directory_steps+=" pass"
      elif [[ "$back_gesture" == true && "$line" == *ANX_DIRECTORY_DONE* ]]; then
        directory_steps+=" done"
        restore_ime_settings
      elif [[ "$back_gesture" == true && "$line" =~ ANX_READER_SWIPE[[:space:]]+([0-9]+)[[:space:]]+([0-9]+)[[:space:]]+([0-9]+)[[:space:]]+([0-9]+) ]]; then
        adb shell input swipe "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}" 380 </dev/null
        directory_steps+=" page"
      elif [[ "$back_gesture" == true && "$line" =~ ANX_BACK_SWIPE[[:space:]]+([0-9]+)[[:space:]]+([0-9]+)[[:space:]]+([0-9]+)[[:space:]]+([0-9]+)[[:space:]]+([a-z]+) ]]; then
        x1="${BASH_REMATCH[1]}"
        y1="${BASH_REMATCH[2]}"
        x2="${BASH_REMATCH[3]}"
        y2="${BASH_REMATCH[4]}"
        stage="${BASH_REMATCH[5]}"
        echo "=== API $sdk_int top window before back ($stage) ==="
        adb shell dumpsys window </dev/null | grep -E 'mCurrentFocus=|mFocusedApp=|mNavBarControlTarget=|mInputMethodTarget=' | head -8 || true
        nav_mode="$(adb shell settings get secure navigation_mode </dev/null | tr -d '\r' || true)"
        if [[ "$nav_mode" != "2" ]]; then
          echo "::error::API $sdk_int navigation_mode=$nav_mode (expected gestural mode 2 for predictive back check)"
          exit 1
        fi
        case "$stage" in
          fast) swipe_ms=105 ;;
          slow) swipe_ms=760 ;;
          # Cross gesture slop before the system long-press timeout while
          # keeping the short drag below the release velocity of a fling.
          cancel|bookcancel) swipe_ms=600 ;;
          *) swipe_ms=240 ;;
        esac
        if [[ "$stage" =~ ^(fast|slow|cancel|bookcancel|bookexit)$ ]]; then
          adb exec-out screencap -p </dev/null > "android-directory-$stage-before.png"
        fi
        adb shell input swipe "$x1" "$y1" "$x2" "$y2" "$swipe_ms" </dev/null
        case "$stage" in fast|slow|cancel|bookcancel|bookexit) directory_steps+=" $stage" ;; esac
        echo "API $sdk_int sent real edge back swipe ($x1,$y1 -> $x2,$y2) for $stage"
        sleep 0.5
        adb logcat -d -s CoreBackPreview WindowOnBackDispatcher </dev/null | tail -8 || true
        if [[ "$stage" =~ ^(fast|slow|cancel|bookcancel|bookexit)$ ]]; then
          adb exec-out screencap -p </dev/null > "android-directory-$stage-after.png"
        fi
        check_reader_window "$stage"
      elif [[ "$motion" == true && "$line" == *"Missing native IME callback"* ]]; then
        adb logcat -d -s ImeTracker InputMethodManager InsetsController </dev/null | grep -E 'show\(|hide\(|onRequest|onFailed|onShown|onHidden|onCancelled' | tail -16 || true
      elif [[ "$motion" == true && "$line" == *ANX_PANEL_IME_DONE* ]]; then
        restore_ime_settings
      elif [[ "$line" == *ANX_TTS_RELEASED* ]]; then
        check_narration_focus released
      elif [[ "$line" == *ANX_TTS_LONG_LOCK* ]]; then
        adb shell input keyevent KEYCODE_SLEEP </dev/null
        sleep 2
        check_narration_focus held
        # The active NotificationRecord list excludes historical entries.
        notifications="$(adb shell dumpsys notification </dev/null | awk '
          /Notification List:/ { active=1; next }
          /Enqueued Notification List:|Snoozed notifications:|Ranking Config:/ { active=0 }
          active && /NotificationRecord.*pkg=com.anxcye.anx_reader / { print }
        ')"
        if [[ -z "$notifications" ]]; then
          echo "::error::Missing active narration notification on lock screen"
          exit 1
        fi
        echo 'Android narration notification listed while asleep'
      elif [[ "$line" == *ANX_TTS_LONG_PAUSE* ]]; then
        control_narration pause
      elif [[ "$line" == *ANX_TTS_LONG_PLAY* ]]; then
        control_narration play
      elif [[ "$line" == *ANX_TTS_LONG_WAKE* ]]; then
        adb shell input keyevent KEYCODE_WAKEUP </dev/null
        adb shell wm dismiss-keyguard </dev/null
        adb shell am start -W -a android.intent.action.MAIN -c android.intent.category.LAUNCHER \
          -n com.anxcye.anx_reader/.MainActivity </dev/null
      elif [[ "$line" == *ANX_TTS_EXPIRE* ]]; then
        adb shell input keyevent KEYCODE_SLEEP </dev/null
        sleep 2
        check_narration_focus held
        sleep 62
        check_narration_focus released
        adb shell input keyevent KEYCODE_WAKEUP </dev/null
        adb shell wm dismiss-keyguard </dev/null
        adb shell am start -W -a android.intent.action.MAIN -c android.intent.category.LAUNCHER \
          -n com.anxcye.anx_reader/.MainActivity </dev/null
      elif [[ "$line" == *ANX_TTS_HOME* || "$line" == *ANX_TTS_SLEEP* || "$line" == *ANX_VIEW_HOME* || "$line" == *ANX_READER_HOME* ]]; then
        if [[ "$line" != *ANX_TTS_SLEEP* ]]; then
          adb shell input keyevent KEYCODE_HOME </dev/null
        else
          adb shell input keyevent KEYCODE_SLEEP </dev/null
        fi
        if [[ "$line" == *ANX_TTS_* ]]; then
          sleep 2
          # Check Android independently of Flutter's playback flag and cursor.
          # Limit dumpsys to this app's audio service and log only the verdict.
          service="$(adb shell dumpsys activity services \
            com.anxcye.anx_reader/com.ryanheise.audioservice.AudioService </dev/null)"
          if ! grep -Eq 'isForeground=true|foregroundId=[1-9][0-9]*' <<<"$service"; then
            adb shell input keyevent KEYCODE_WAKEUP </dev/null
            echo "::error::Android narration service is not in the foreground"
            exit 1
          fi
          echo "Android narration foreground service: PASS"
          check_narration_focus held
          sleep 3
        else
          sleep 5
        fi
        adb shell input keyevent KEYCODE_WAKEUP </dev/null
        adb shell wm dismiss-keyguard </dev/null
        adb shell am start -W -a android.intent.action.MAIN -c android.intent.category.LAUNCHER \
          -n com.anxcye.anx_reader/.MainActivity </dev/null
      elif [[ "$line" == *ANX_SPREAD_LANDSCAPE* ]]; then
        adb shell wm user-rotation lock 1 </dev/null
      elif [[ "$line" == *ANX_SPREAD_PORTRAIT* ]]; then
        adb shell wm user-rotation lock 0 </dev/null
      elif [[ "$line" == *ANX_SPREAD_DONE* ]]; then
        adb shell wm user-rotation free </dev/null
      elif [[ "$line" == *ANX_FOOTNOTE_BACK* ]]; then
        adb shell dumpsys window windows </dev/null | grep -E 'mCurrentFocus=|mFocusedApp=|mInputMethodTarget=' || true
        adb shell dumpsys input_method </dev/null | grep -E 'mInputShown=|mIsInputViewShown=' || true
        adb exec-out screencap -p </dev/null > android-reader-before-back.png
        adb shell input keyevent KEYCODE_BACK </dev/null
        echo 'Android reader sent one system Back'
        sleep 1
        adb exec-out screencap -p </dev/null > android-reader-after-back.png
        adb logcat -d -t 300 -s CoreBackPreview WindowOnBackDispatcher InputDispatcher </dev/null | tail -15
        check_reader_window footnote
      elif [[ "$line" == *ANX_MARKDOWN_TYPE* ]]; then
        adb shell "input text '#'; input keyevent KEYCODE_SPACE; input text A" </dev/null
      elif [[ "$line" == *ANX_MARKDOWN_REPLACE_SOURCE* ]]; then
        adb shell "input text '##'; input keyevent KEYCODE_SPACE; input text B" </dev/null
      elif [[ "$line" == *ANX_MARKDOWN_REPLACE_FORMATTED* ]]; then
        adb shell input text C </dev/null
      elif [[ "$line" == *ANX_MARKDOWN_NEWLINE* ]]; then
        adb shell input keyevent KEYCODE_ENTER </dev/null
      elif [[ "$line" =~ ANX_VIEW_TAP[[:space:]]+([0-9]+)[[:space:]]+([0-9]+) ]]; then
        adb shell input tap "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" </dev/null
      elif [[ "$line" =~ ANX_MARKDOWN_SNAPSHOT[[:space:]]+([a-z-]+) ]]; then
        adb exec-out screencap -p </dev/null > "android-markdown-${BASH_REMATCH[1]}.png"
      elif [[ "$line" == *ANX_FOCUS_VISIBLE* ]]; then
        adb exec-out screencap -p </dev/null > android-focus-screenshot.png
      elif [[ "$line" == *ANX_STATISTICS_VISIBLE* ]]; then
        adb exec-out screencap -p </dev/null > android-statistics-populated.png
      elif [[ "$line" == *ANX_READING_SETTINGS_VISIBLE* ]]; then
        adb exec-out screencap -p </dev/null > android-reading-settings.png
      fi
    done
    if [[ "$back_gesture" == true ]]; then
      if [[ "$directory_steps" != " begin fast slow cancel page bookcancel bookexit pass done" ]]; then
        echo "::error::API $sdk_int incomplete directory checks:$directory_steps" >&2
        exit 1
      fi
      echo "API $sdk_int directory checks:$directory_steps"
    fi
  }
  if [[ "$ONLY_TTS" == true ]]; then
    echo "Android emulator narration integration test PASSED!"
    exit 0
  fi
  for screenshot in {chat,thought}-{formatted,source,formatted-sent,source-sent,edited-sent} interactive visualization; do
    test -s "android-markdown-$screenshot.png"
  done
  test -s android-statistics-populated.png
  test -s android-reading-settings.png
  test -s android-focus-screenshot.png
  echo "Android emulator PDF E2E integration test PASSED!"
  echo "Android emulator EPUB page turn test PASSED!"
  echo "Android emulator EPUB translation and single-passage focus tests PASSED!"
fi
