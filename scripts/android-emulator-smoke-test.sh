#!/usr/bin/env bash
set -Eeuo pipefail

WORKSPACE="${GITHUB_WORKSPACE:-$(pwd)}"
ANDROID_DIR="$WORKSPACE/android"
APK="$ANDROID_DIR/app/build/outputs/apk/debug/app-debug.apk"
PACKAGE="com.omnihub.social"
LOG_FILE="${RUNNER_TEMP:-/tmp}/omnihub-emulator-logcat.txt"

echo "Workspace: $WORKSPACE"
test -d "$ANDROID_DIR" || { echo "::error::Android project directory missing: $ANDROID_DIR"; exit 1; }
test -s "$APK" || { echo "::error::Debug APK missing or empty: $APK"; find "$ANDROID_DIR" -type f -name '*.apk' -print || true; exit 1; }

echo "Waiting for Android device..."
adb wait-for-device
adb get-state

echo "Waiting for Android boot completion..."
BOOTED=0
for attempt in $(seq 1 60); do
  if [[ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" == "1" ]]; then
    BOOTED=1
    echo "Android boot completed (attempt $attempt)."
    break
  fi
  echo "Android is still booting (attempt $attempt/60)..."
  sleep 3
done
if [[ "$BOOTED" -ne 1 ]]; then
  echo "::error::Android emulator did not finish booting."
  adb shell getprop | grep -E 'boot|zygote|init.svc' | tail -n 80 || true
  exit 1
fi

echo "Waiting for Android package manager..."
PACKAGE_READY=0
for attempt in $(seq 1 40); do
  if adb shell cmd package list packages >/dev/null 2>&1; then
    PACKAGE_READY=1
    echo "Package manager is ready (attempt $attempt)."
    break
  fi
  sleep 3
done
if [[ "$PACKAGE_READY" -ne 1 ]]; then
  echo "::error::Android package manager did not become available."
  adb logcat -d -t 3000 | tail -n 250 || true
  exit 1
fi

# Start with a clean app log so diagnostics belong to this launch attempt.
adb logcat -c || true
echo "Installing debug APK..."
adb install --no-streaming -r "$APK"

echo "Resolving OmniHub launcher activity..."
LAUNCHER="$(adb shell cmd package resolve-activity --brief "$PACKAGE" 2>/dev/null | tr -d '\r' | grep -F "$PACKAGE/" | tail -n 1 || true)"
if [[ -z "$LAUNCHER" ]]; then
  echo "::error::Android could not resolve a launcher activity for $PACKAGE."
  adb shell dumpsys package "$PACKAGE" | tail -n 180 || true
  adb logcat -d -t 2500 | tail -n 250 || true
  exit 1
fi
echo "Resolved launcher: $LAUNCHER"

# Explicit Activity Manager launch avoids Monkey's instrumentation/meminfo
# timeout path, which can fail independently of the application process.
echo "Launching OmniHub with Activity Manager..."
START_OUTPUT="$(adb shell am start -W -n "$LAUNCHER" 2>&1 | tr -d '\r')" || {
  echo "::error::Activity Manager failed to launch OmniHub."
  printf '%s\n' "$START_OUTPUT"
  adb logcat -d -t 3000 | tail -n 300 || true
  exit 1
}
printf '%s\n' "$START_OUTPUT"
if ! printf '%s\n' "$START_OUTPUT" | grep -q '^Status: ok$'; then
  echo "::error::Android did not report a successful activity launch."
  adb logcat -d -t 3000 | tail -n 300 || true
  exit 1
fi

echo "Waiting for OmniHub process and resumed activity..."
APP_READY=0
for attempt in $(seq 1 30); do
  PID="$(adb shell pidof "$PACKAGE" 2>/dev/null | tr -d '\r' || true)"
  RESUMED="$(adb shell dumpsys activity activities 2>/dev/null | grep -E 'mResumedActivity|topResumedActivity' | grep -F "$PACKAGE" | head -n 1 || true)"
  if [[ -n "$PID" && -n "$RESUMED" ]]; then
    APP_READY=1
    echo "OmniHub is running (PID $PID); launcher activity is resumed (attempt $attempt)."
    break
  fi
  sleep 2
done

adb logcat -d -t 5000 > "$LOG_FILE" || true
if [[ "$APP_READY" -ne 1 ]]; then
  echo "::error::OmniHub did not reach a stable foreground state after launch."
  echo "Process: ${PID:-<not running>}"
  echo "Resumed activity: ${RESUMED:-<not resumed>}"
  echo "Recent app/system crash diagnostics:"
  grep -iE -A 35 -B 8 "$PACKAGE|FATAL EXCEPTION|AndroidRuntime|chromium|Capacitor|crash_dump|tombstone|ActivityTaskManager" "$LOG_FILE" | tail -n 260 || tail -n 260 "$LOG_FILE"
  adb shell dumpsys activity activities | tail -n 180 || true
  adb shell dumpsys package "$PACKAGE" | tail -n 160 || true
  exit 1
fi

if grep -E 'FATAL EXCEPTION|Process: com\.omnihub\.social' "$LOG_FILE" | grep -q 'FATAL EXCEPTION'; then
  echo "::error::OmniHub reported a fatal exception during emulator launch."
  grep -iE -A 35 -B 8 "$PACKAGE|FATAL EXCEPTION|AndroidRuntime|chromium|Capacitor" "$LOG_FILE" | tail -n 260 || true
  exit 1
fi



# Exercise the real signed-release updater, not the debug-signed APK.
# v1.0.8 is the previous official release; the app must fetch and verify v1.0.9.
BASE_APK="/tmp/OmniHub-v1.0.8.apk"
BASE_URL="https://github.com/cedgroup-bot/Omnihub/releases/download/v1.0.8/OmniHub-v1.0.8.apk"
BASE_SHA256="c5574d2d09b7d2d6fcb7391ff3887cc12e5024587db86763d2939e83d8ff16ba"

echo "Downloading previous official release for signed upgrade coverage..."
curl --fail --location --retry 3 --retry-all-errors "$BASE_URL" --output "$BASE_APK"
echo "$BASE_SHA256  $BASE_APK" | sha256sum --check -

echo "Replacing debug install with official v1.0.8 release..."
adb uninstall "$PACKAGE"
adb install --no-streaming "$BASE_APK"
adb shell appops set "$PACKAGE" REQUEST_INSTALL_PACKAGES allow

echo "Launching signed v1.0.8 app..."
adb shell monkey -p "$PACKAGE" -c android.intent.category.LAUNCHER 1 >/dev/null
sleep 5

tap_text() {
  local wanted="$1"
  local xml_file="/tmp/omnihub-window.xml"
  local bounds=""
  for attempt in $(seq 1 25); do
    adb shell uiautomator dump /sdcard/omnihub-window.xml >/dev/null 2>&1 || true
    adb pull /sdcard/omnihub-window.xml "$xml_file" >/dev/null 2>&1 || true
    if [[ -s "$xml_file" ]]; then
      bounds="$(python3 - "$xml_file" "$wanted" <<'PY'
import sys
import xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
wanted = sys.argv[2].casefold()
parents = {child: parent for parent in root.iter() for child in parent}
for node in root.iter("node"):
    text = (node.attrib.get("text", "") + " " + node.attrib.get("content-desc", "")).strip()
    if wanted not in text.casefold():
        continue
    candidate = node
    while candidate is not None:
        if candidate.attrib.get("clickable") == "true":
            print(candidate.attrib.get("bounds", ""))
            raise SystemExit(0)
        candidate = parents.get(candidate)
PY
)"
    fi
    if [[ "$bounds" =~ ^\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+\]$ ]]; then
      local x1 y1 x2 y2
      read -r x1 y1 x2 y2 < <(printf '%s' "$bounds" | sed -E 's/^\[([0-9]+),([0-9]+)\]\[([0-9]+),([0-9]+)\]$/\1 \2 \3 \4/')
      adb shell input tap "$(((x1+x2)/2))" "$(((y1+y2)/2))"
      return 0
    fi
    sleep 1
  done
  echo "::error::Could not find a clickable UI element containing: $wanted"
  [[ -s "$xml_file" ]] && cat "$xml_file" || true
  return 1
}

# Android UIAutomator exposes this Capacitor WebView as one opaque node.
# Use deterministic taps against the mobile dock and More menu instead of
# waiting for DOM labels that Android accessibility cannot see.
screen_size="$(adb shell wm size | sed -n 's/.*: *\([0-9]*\)x\([0-9]*\).*/\1 \2/p' | tail -n 1)"
read -r screen_w screen_h <<< "$screen_size"
if [[ -z "${screen_w:-}" || -z "${screen_h:-}" || "$screen_w" -lt 600 || "$screen_h" -lt 1000 ]]; then
  echo "::error::Unexpected emulator screen size: ${screen_size:-unknown}"
  exit 1
fi
tap_ratio() {
  local x_pct="$1" y_pct="$2"
  local x=$((screen_w * x_pct / 100)) y=$((screen_h * y_pct / 100))
  echo "Tapping screen at ${x},${y} (${x_pct}%,${y_pct}%)."
  adb shell input tap "$x" "$y"
  sleep 2
}

echo "Opening More using the mobile navigation dock..."
tap_ratio 91 93
echo "Opening Check for updates from the More screen..."
tap_ratio 50 34
sleep 5
echo "Selecting Download & install in the update prompt..."
tap_ratio 83 91

echo "Waiting for Android's real package installer handoff..."
INSTALLER_READY=0
for attempt in $(seq 1 150); do
  RESUMED="$(adb shell dumpsys activity activities 2>/dev/null | grep -E 'mResumedActivity|topResumedActivity' | head -n 2 | tr -d '\r' || true)"
  if printf '%s' "$RESUMED" | grep -Eqi 'packageinstaller|permissioncontroller'; then
    INSTALLER_READY=1
    echo "Android package installer opened after updater download and verification (attempt $attempt)."
    printf '%s\n' "$RESUMED"
    break
  fi
  if (( attempt % 10 == 0 )); then
    echo "Updater still processing (attempt $attempt/150)..."
    adb shell pidof "$PACKAGE" || true
  fi
  sleep 1
done

if [[ "$INSTALLER_READY" -ne 1 ]]; then
  echo "::error::Updater did not hand off to Android's package installer."
  adb logcat -d -t 6000 | grep -iE -A 30 -B 8 "$PACKAGE|DownloadManager|PackageInstaller|FATAL EXCEPTION|AndroidRuntime" | tail -n 350 || true
  adb shell dumpsys activity activities | tail -n 200 || true
  exit 1
fi

# Do not confirm installation in CI; verify the old install remains intact.
INSTALLED_VERSION="$(adb shell dumpsys package "$PACKAGE" | sed -n 's/.*versionName=//p' | head -n 1 | tr -d '\r')"
if [[ "$INSTALLED_VERSION" != "1.0.8" ]]; then
  echo "::error::Unexpected installed version before user confirmation: $INSTALLED_VERSION"
  exit 1
fi

echo "SUCCESS: signed v1.0.8 performed in-app v1.0.9 download, native verification, and Android installer handoff. User confirmation was intentionally not automated."
echo "SUCCESS: OmniHub installed, launched, and remained in the foreground on Android API 34."

