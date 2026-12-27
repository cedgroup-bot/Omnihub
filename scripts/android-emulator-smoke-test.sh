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

echo "SUCCESS: OmniHub installed, launched, and remained in the foreground on Android API 34."
