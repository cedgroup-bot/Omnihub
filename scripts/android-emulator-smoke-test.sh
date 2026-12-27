#!/usr/bin/env bash
set -Eeuo pipefail

WORKSPACE="${GITHUB_WORKSPACE:-$(pwd)}"
ANDROID_DIR="$WORKSPACE/android"
APK="$ANDROID_DIR/app/build/outputs/apk/debug/app-debug.apk"
PACKAGE="com.omnihub.social"

echo "Workspace: $WORKSPACE"
test -d "$ANDROID_DIR" || { echo "::error::Android project directory missing: $ANDROID_DIR"; exit 1; }
test -s "$APK" || { echo "::error::Debug APK missing or empty: $APK"; find "$ANDROID_DIR" -type f -name '*.apk' -print || true; exit 1; }

echo "ADB device state:"
adb get-state
echo "Waiting for Android package manager..."
PACKAGE_READY=0
for attempt in $(seq 1 30); do
  if adb shell cmd package list packages >/dev/null 2>&1; then
    PACKAGE_READY=1
    echo "Android package manager is ready (attempt $attempt)."
    break
  fi
  echo "Package manager not ready (attempt $attempt/30); waiting 5 seconds..."
  sleep 5
done

if [[ "$PACKAGE_READY" -ne 1 ]]; then
  echo "::error::Android package manager did not become available."
  adb shell getprop || true
  adb logcat -d -t 3000 | grep -iE "system_server|PackageManager|FATAL EXCEPTION" | tail -n 160 || true
  exit 1
fi

echo "Installing APK: $APK"
adb install --no-streaming "$APK"
echo "Launching OmniHub..."
adb shell monkey -p "$PACKAGE" 1
sleep 8
PID="$(adb shell pidof "$PACKAGE" | tr -d '\r' || true)"
if [[ -z "$PID" ]]; then
  echo "::error::OmniHub did not remain running after launch."
  adb logcat -d -t 2000 | grep -A 30 -B 5 -E "FATAL EXCEPTION|Process: $PACKAGE" || true
  exit 1
fi

adb shell dumpsys package "$PACKAGE" | grep -F "$PACKAGE"
if adb logcat -d -t 2000 | grep -E "FATAL EXCEPTION|Process: $PACKAGE" | grep -q "FATAL EXCEPTION"; then
  echo "::error::OmniHub crashed during emulator launch."
  adb logcat -d -t 2000 | grep -A 30 -B 5 "FATAL EXCEPTION" || true
  exit 1
fi

echo "SUCCESS: OmniHub installed and launched on the Android emulator (API 34)."
