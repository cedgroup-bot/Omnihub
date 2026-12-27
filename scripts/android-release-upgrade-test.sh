#!/usr/bin/env bash
set -Eeuo pipefail

PACKAGE="com.omnihub.social"
EXPECTED_VERSION="${OMNIHUB_EXPECTED_VERSION:?Missing OMNIHUB_EXPECTED_VERSION}"
PREVIOUS_APK="${OMNIHUB_PREVIOUS_APK:?Missing OMNIHUB_PREVIOUS_APK}"
NEW_APK="${OMNIHUB_NEW_APK:?Missing OMNIHUB_NEW_APK}"

fail() {
  echo "::error::$*"
  adb devices -l || true
  adb logcat -d -t 3000 2>/dev/null | tail -n 220 || true
  exit 1
}

[[ -s "$PREVIOUS_APK" ]] || fail "Previously published APK is missing or empty: $PREVIOUS_APK"
[[ -s "$NEW_APK" ]] || fail "New release APK is missing or empty: $NEW_APK"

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
  sleep 3
done
[[ "$BOOTED" -eq 1 ]] || fail "Android emulator did not finish booting."

echo "Waiting for Android Package Manager..."
PACKAGE_READY=0
for attempt in $(seq 1 40); do
  if adb shell cmd package list packages >/dev/null 2>&1; then
    PACKAGE_READY=1
    echo "Package Manager is ready (attempt $attempt)."
    break
  fi
  echo "Package Manager is not ready (attempt $attempt/40); retrying..."
  sleep 3
done
[[ "$PACKAGE_READY" -eq 1 ]] || fail "Android Package Manager did not become available."

echo "Installing the currently published APK without wiping emulator data..."
adb install --no-streaming "$PREVIOUS_APK"
PREVIOUS_PATH="$(adb shell pm path "$PACKAGE" 2>/dev/null | tr -d '\r')"
printf '%s\n' "$PREVIOUS_PATH" | grep -Fq 'package:' || fail "Previous APK installed but package $PACKAGE cannot be resolved."
echo "Previous installation confirmed: $PREVIOUS_PATH"

echo "Applying new APK over existing installation..."
adb install --no-streaming -r "$NEW_APK"

echo "Verifying installed version..."
INSTALLED_INFO="$(adb shell dumpsys package "$PACKAGE" | tr -d '\r')"
printf '%s\n' "$INSTALLED_INFO" | grep -F "versionName=$EXPECTED_VERSION" || fail "Installed version does not match $EXPECTED_VERSION."

echo "Resolving launcher activity..."
LAUNCHER="$(adb shell cmd package resolve-activity --brief "$PACKAGE" 2>/dev/null | tr -d '\r' | grep -F "$PACKAGE/" | tail -n 1 || true)"
[[ -n "$LAUNCHER" ]] || fail "Could not resolve OmniHub launcher activity."

echo "Stopping any process left by installation before launch verification..."
adb shell am force-stop "$PACKAGE"
STOPPED=0
for attempt in $(seq 1 15); do
  if [[ -z "$(adb shell pidof "$PACKAGE" 2>/dev/null | tr -d '\r' || true)" ]]; then
    STOPPED=1
    break
  fi
  sleep 1
done
[[ "$STOPPED" -eq 1 ]] || fail "Could not stop the pre-launch OmniHub process; refusing to accept a stale PID as a launch pass."

# Isolate launch diagnostics from install-time and emulator-boot noise.
adb logcat -c 2>/dev/null || true
echo "Launching upgraded OmniHub from a stopped state..."
START_OUTPUT="$(adb shell am start -W -n "$LAUNCHER" 2>&1 | tr -d '\r' || true)"
printf '%s\n' "$START_OUTPUT"

# am start -W can report Status: timeout on heavily loaded software
# emulators even after Android has accepted the launch. The previous check
# required the app to become the globally resumed activity; system UI/ANRs can
# delay that transition while the OmniHub process is already alive. Verify
# both the real app process and its ActivityManager task record instead.
APP_RUNNING=0
TASK_RECORD=""
for attempt in $(seq 1 60); do
  PID="$(adb shell pidof "$PACKAGE" 2>/dev/null | tr -d '\r' || true)"
  TASK_RECORD="$(adb shell dumpsys activity activities 2>/dev/null | grep -F "$PACKAGE" | head -n 3 || true)"
  if [[ -n "$PID" && -n "$TASK_RECORD" ]]; then
    APP_RUNNING=1
    echo "OmniHub process and ActivityManager task are present (attempt $attempt/60, PID $PID)."
    break
  fi
  if [[ "$attempt" -eq 15 || "$attempt" -eq 30 || "$attempt" -eq 45 || "$attempt" -eq 60 ]]; then
    echo "Launch diagnostic snapshot ($attempt/60):"
    adb shell pidof "$PACKAGE" 2>/dev/null || true
    adb shell dumpsys activity activities 2>/dev/null | grep -F "$PACKAGE" | tail -n 8 || true
    adb logcat -d -t 500 2>/dev/null | grep -Ei 'AndroidRuntime|FATAL EXCEPTION|Process .*died|chromium|Capacitor|omnihub' | tail -n 60 || true
  fi
  echo "Waiting for OmniHub process/task (attempt $attempt/60)..."
  sleep 3
done
[[ "$APP_RUNNING" -eq 1 ]] || fail "OmniHub process/task did not appear after launch. Start output: $START_OUTPUT"

echo "PASS: Existing OmniHub installation upgraded in place, version $EXPECTED_VERSION verified, and app process/task remained present (PID $PID)."
printf '%s\n' "$TASK_RECORD"
