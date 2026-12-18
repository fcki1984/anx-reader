#!/usr/bin/env bash
# Check the actual release resource table. The emulator integration test runs
# with debug resources and cannot detect release-only resource shrinking.
set -euo pipefail
apk="${1:?Usage: check_android_media_resources.sh APK [aapt2]}"
table="$("${2:-aapt2}" dump resources "$apk")"
missing=()
for name in mipmap/ic_launcher drawable/audio_service_{skip_previous,pause,stop,skip_next,play_arrow}; do
  if ! grep -Eq "[[:space:]]${name}([[:space:]]|$)" <<<"$table"; then
    missing+=("$name")
  fi
done
if (( ${#missing[@]} )); then
  echo "::error::$(basename "$apk") missing Android media resources: ${missing[*]}" >&2
  exit 1
fi
echo "$(basename "$apk") media resources: PASS"
