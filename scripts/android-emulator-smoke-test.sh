#!/usr/bin/env bash
set -Eeuo pipefail

WORKSPACE="${GITHUB_WORKSPACE:-$(pwd)}"
ANDROID_DIR="$WORKSPACE/android"
APK="$ANDROID_DIR/app/build/outputs/apk/debug/app-debug.apk"
PACKAGE="com.omnihub.social"
DIAG_DIR="$WORKSPACE/omnihub-emulator-diagnostics"
LOG_FILE="$DIAG_DIR/launch-logcat.txt"
LIVE_LOG_FILE="$DIAG_DIR/live-logcat.txt"
mkdir -p "$DIAG_DIR"
LOGCAT_PID=""

collect_failure_diagnostics() {
  status=$?
  if [[ "$status" -ne 0 ]]; then
    {
      echo "exit_code=$status"
      date -Is
      echo "=== host memory ==="
      free -h || true
      echo "=== emulator / adb processes ==="
      ps -eo pid,ppid,stat,rss,etime,args | grep -E '[e]mulator|[q]emu|[a]db' || true
      echo "=== KVM ==="
      ls -l /dev/kvm 2>&1 || true
      echo "=== host OOM evidence ==="
      (sudo dmesg -T 2>/dev/null || dmesg -T 2>/dev/null || true) | grep -iE 'out of memory|oom-kill|killed process|memory cgroup' | tail -n 60 || true
    } > "$DIAG_DIR/host-state.txt"
    if timeout 5s adb get-state >/dev/null 2>&1; then
      timeout 10s adb exec-out screencap -p > "$DIAG_DIR/failure-screen.png" 2>/dev/null || true
      timeout 10s adb shell dumpsys activity activities > "$DIAG_DIR/activity-state.txt" 2>&1 || true
      timeout 10s adb logcat -d -b all -t 6000 > "$DIAG_DIR/failure-logcat.txt" 2>&1 || true
    else
      echo "ADB device unavailable during failure capture." > "$DIAG_DIR/adb-disconnected.txt"
    fi
    echo "::group::Android emulator failure diagnostics"
    cat "$DIAG_DIR/host-state.txt" 2>/dev/null || true
    tail -n 180 "$LIVE_LOG_FILE" 2>/dev/null || true
    echo "::endgroup::"
  fi
  if [[ -n "$LOGCAT_PID" ]]; then
    kill "$LOGCAT_PID" 2>/dev/null || true
    wait "$LOGCAT_PID" 2>/dev/null || true
  fi
}
trap collect_failure_diagnostics EXIT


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

# Capture Android logs continuously so a disappearing emulator leaves evidence.
adb logcat -c || true
adb logcat -b all -v threadtime > "$LIVE_LOG_FILE" 2>&1 &
LOGCAT_PID=$!
echo "Installing debug APK..."
adb install --no-streaming -r "$APK"

echo "Resolving OmniHub launcher activity..."
LAUNCHER="$(adb shell cmd package resolve-activity --brief "$PACKAGE" 2>/dev/null | tr -d '\r' | grep -F "$PACKAGE/" | tail -n 1 || true)"
if [[ -z "$LAUNCHER" ]]; then
  echo "::error::Android could not resolve a launcher activity for $PACKAGE."
  adb shell dumpsys package "$PACKAGE" | tail -n 180 || true
  timeout 10s adb logcat -d -t 2500 | tail -n 250 || true
  exit 1
fi
echo "Resolved launcher: $LAUNCHER"

# Explicit Activity Manager launch avoids Monkey's instrumentation/meminfo
# timeout path, which can fail independently of the application process.
echo "Launching OmniHub with Activity Manager..."
START_OUTPUT="$(adb shell am start -W -n "$LAUNCHER" 2>&1 | tr -d '\r')" || {
  echo "::error::Activity Manager failed to launch OmniHub."
  printf '%s\n' "$START_OUTPUT"
  timeout 10s adb logcat -d -t 3000 | tail -n 300 || true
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

timeout 10s adb logcat -d -t 5000 > "$LOG_FILE" || true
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

echo "Resolving signed-release launcher activity..."
SIGNED_LAUNCHER="$(timeout 15s adb shell cmd package resolve-activity --brief "$PACKAGE" 2>/dev/null | tr -d '\r' | grep -F "$PACKAGE/" | tail -n 1 || true)"
if [[ -z "$SIGNED_LAUNCHER" ]]; then
  echo "::error::Android could not resolve the signed v1.0.8 launcher activity."
  exit 1
fi
echo "Launching signed v1.0.8 through Activity Manager: $SIGNED_LAUNCHER"
SIGNED_START="$(timeout 20s adb shell am start -W -n "$SIGNED_LAUNCHER" 2>&1 | tr -d '\r')" || {
  echo "::error::Signed v1.0.8 Activity Manager launch failed."
  printf '%s\n' "$SIGNED_START"
  exit 1
}
printf '%s\n' "$SIGNED_START"
if ! printf '%s\n' "$SIGNED_START" | grep -q '^Status: ok

screen_size="$(adb shell wm size | sed -n 's/.*: *\([0-9]*\)x\([0-9]*\).*/\1 \2/p' | tail -n 1)"
read -r screen_w screen_h <<< "$screen_size"
if [[ -z "${screen_w:-}" || -z "${screen_h:-}" || "$screen_w" -lt 600 || "$screen_h" -lt 1000 ]]; then
  echo "::error::Unexpected emulator screen size: ${screen_size:-unknown}"
  exit 1
fi

# The update prompt is a centered CSS modal. Keep the tap synchronous and
# bounded so an orphaned adb shell cannot hide emulator transport failures.
screen_size="$(timeout 10s adb shell wm size | sed -n 's/.*: *\\([0-9]*\\)x\\([0-9]*\\).*/\\1 \\2/p' | tail -n 1)"
read -r screen_w screen_h <<< "$screen_size"
if [[ -z "$screen_w" || -z "$screen_h" || "$screen_w" -lt 600 || "$screen_h" -lt 1000 ]]; then
  echo "::error::Unexpected emulator screen size: $screen_size"
  exit 1
fi
tap_x=$((screen_w * 80 / 100))
tap_y=$((screen_h * 70 / 100))
echo "Tapping update dialog primary action at $tap_x,$tap_y on $screen_w x $screen_h..."
timeout 15s adb shell input tap "$tap_x" "$tap_y"

echo "Waiting for Android's real package installer handoff..."
INSTALLER_READY=0
for attempt in $(seq 1 120); do
  if ! timeout 5s adb get-state >/dev/null 2>&1; then
    echo "::error::Android emulator disconnected while the updater was running."
    echo "The failure is an emulator/device loss, not a 150-second updater timeout."
    exit 1
  fi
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
  timeout 10s adb logcat -d -t 6000 | grep -iE -A 30 -B 8 "$PACKAGE|DownloadManager|PackageInstaller|FATAL EXCEPTION|AndroidRuntime" | tail -n 350 || true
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

; then
  echo "::error::Android did not confirm the signed v1.0.8 activity launch."
  exit 1
fi

echo "Waiting for signed v1.0.8 to remain in the foreground..."
SIGNED_READY=0
for attempt in $(seq 1 20); do
  SIGNED_PID="$(timeout 8s adb shell pidof "$PACKAGE" 2>/dev/null | tr -d '\r' || true)"
  SIGNED_RESUMED="$(timeout 8s adb shell dumpsys activity activities 2>/dev/null | grep -E 'mResumedActivity|topResumedActivity' | grep -F "$PACKAGE" | head -n 1 || true)"
  if [[ -n "$SIGNED_PID" && -n "$SIGNED_RESUMED" ]]; then
    SIGNED_READY=1
    echo "Signed v1.0.8 is foregrounded (PID $SIGNED_PID; attempt $attempt)."
    break
  fi
  if ! timeout 5s adb get-state >/dev/null 2>&1; then
    echo "::error::Android emulator disconnected while signed v1.0.8 was starting."
    exit 1
  fi
  sleep 1
done
if [[ "$SIGNED_READY" -ne 1 ]]; then
  echo "::error::Signed v1.0.8 did not remain in the foreground."
  exit 1
fi

# v1.0.8 automatically checks GitHub shortly after launch. The published
# v1.0.9 release should therefore open the real update confirmation modal.
# UIAutomator text lookup is intentionally avoided for the opaque WebView.
echo "Waiting for the signed-release automatic update check..."
sleep 8
timeout 10s adb exec-out screencap -p > "$DIAG_DIR/signed-update-prompt.png"

screen_size="$(adb shell wm size | sed -n 's/.*: *\([0-9]*\)x\([0-9]*\).*/\1 \2/p' | tail -n 1)"
read -r screen_w screen_h <<< "$screen_size"
if [[ -z "${screen_w:-}" || -z "${screen_h:-}" || "$screen_w" -lt 600 || "$screen_h" -lt 1000 ]]; then
  echo "::error::Unexpected emulator screen size: ${screen_size:-unknown}"
  exit 1
fi

# The auto-update modal's primary action is bottom-right. Launch the tap
# asynchronously: adb shell input can remain blocked while the WebView/native
# bridge transitions into DownloadManager, but that must not stall the test
# before we can observe Android's installer handoff.
# The dialog is centered; tap the primary action in the modal footer, not
# the bottom navigation/backdrop area (which only dismisses the dialog).
tap_x=$((screen_w * 78 / 100))
tap_y=$((screen_h * 76 / 100))
tap_log="/tmp/omnihub-update-tap.log"
tap_status="/tmp/omnihub-update-tap.status"
rm -f "$tap_log" "$tap_status"
echo "Activating the automatic Download & install prompt at ${tap_x},${tap_y}..."
(
  adb shell input tap "$tap_x" "$tap_y" >"$tap_log" 2>&1
  echo "$?" >"$tap_status"
) </dev/null >/dev/null 2>&1 &
TAP_PID=$!

for attempt in $(seq 1 12); do
  [[ -f "$tap_status" ]] && { echo "Update prompt tap command completed."; break; }
  if ! timeout 5s adb get-state >/dev/null 2>&1; then
    echo "::error::Android emulator disconnected while activating the update prompt."
    echo "Tap output:"
    cat "$tap_log" 2>/dev/null || true
    echo "Tap process status: $(cat "$tap_status" 2>/dev/null || echo still-running)"
    exit 1
  fi
  sleep 1
done
if [[ ! -f "$tap_status" ]]; then
  echo "::warning::ADB tap has not returned yet; continuing to observe the real installer handoff."
fi

echo "Waiting for Android's real package installer handoff..."
INSTALLER_READY=0
for attempt in $(seq 1 150); do
  if ! timeout 5s adb get-state >/dev/null 2>&1; then
    echo "::error::Android emulator disconnected while the updater was running."
    echo "The failure is an emulator/device loss, not a 150-second updater timeout."
    exit 1
  fi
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
  timeout 10s adb logcat -d -t 6000 | grep -iE -A 30 -B 8 "$PACKAGE|DownloadManager|PackageInstaller|FATAL EXCEPTION|AndroidRuntime" | tail -n 350 || true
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

