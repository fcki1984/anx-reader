#!/usr/bin/env bash
set -euo pipefail

APK="${1:?Usage: android_smoke_test.sh <path-to-x86_64-apk>}"
ls -lh "$APK"

adb logcat -c
adb install -r "$APK"
adb shell am start -W -n com.anxcye.anx_reader/.MainActivity

# Allow Flutter engine, DB creation, pdfrx warmup, and HomePage render.
sleep 20

PID="$(adb shell pidof com.anxcye.anx_reader | tr -d '\r' || true)"
echo "Running PID: ${PID}"

adb exec-out screencap -p > android-launch-screenshot.png
adb logcat -d > android-logcat.txt
if [ -n "$PID" ]; then
  adb logcat -d --pid="$PID" > android-app-logcat.txt || true
else
  touch android-app-logcat.txt
fi
adb shell dumpsys gfxinfo com.anxcye.anx_reader > android-gfxinfo.txt || true

# First uiautomator dump triggers Flutter's lazy semantics tree; second dump reads it.
adb shell uiautomator dump /sdcard/window_dump.xml >/dev/null 2>&1 || true
sleep 2
adb shell uiautomator dump /sdcard/window_dump.xml || true
adb pull /sdcard/window_dump.xml android-ui-dump.xml || true

echo "=== Key App Logcat Lines ==="
grep -E "flutter|Anx|pdfrx|Database|AudioService|AndroidRuntime|FATAL|Exception|Error" android-app-logcat.txt | tail -n 80 || true
echo "=== GfxInfo Summary ==="
grep -E "Total frames rendered|Janky frames|50th percentile|90th percentile" android-gfxinfo.txt || true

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
import re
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

frames_rendered = 0
if os.path.exists("android-gfxinfo.txt"):
    gfx = open("android-gfxinfo.txt", errors="ignore").read()
    m = re.search(r"Total frames rendered:\s*(\d+)", gfx)
    if m:
        frames_rendered = int(m.group(1))

app_nodes = 0
labeled_nodes = 0
sample_labels = []
if os.path.exists("android-ui-dump.xml"):
    tree = ET.parse("android-ui-dump.xml")
    for node in tree.iter("node"):
        if node.attrib.get("package") == "com.anxcye.anx_reader":
            app_nodes += 1
            label = node.attrib.get("content-desc") or node.attrib.get("text") or ""
            if label:
                labeled_nodes += 1
                if len(sample_labels) < 12:
                    sample_labels.append(label)

print(f"GfxInfo frames_rendered={frames_rendered}, UI dump app_nodes={app_nodes}, labeled_nodes={labeled_nodes}")
if sample_labels:
    print(f"Sample UI labels: {sample_labels}")

if frames_rendered < 2 and labeled_nodes < 1:
    raise SystemExit(
        f"ERROR: Flutter UI did not appear to leave splash screen (frames_rendered={frames_rendered}, labeled_nodes={labeled_nodes})!"
    )
PY

echo "Android emulator smoke test PASSED!"
