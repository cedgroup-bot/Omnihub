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
TAP_PID=""
TAP_LOG_FILE="$DIAG_DIR/updater-tap.txt"
UI_HIERARCHY="$DIAG_DIR/updater-ui-hierarchy.xml"
CURRENT_STAGE="initialization"

collect_failure_diagnostics() {
  status=$?
  if [[ "$status" -ne 0 ]]; then
    {
      echo "exit_code=$status"
      echo "failed_stage=$CURRENT_STAGE"
      date -Is
      echo "=== host memory ==="
      free -h || true
      echo "=== emulator / adb processes ==="
      ps -eo pid,ppid,stat,rss,etime,args | grep -E '[e]mulator|[q]emu|[a]db|[n]etsimd' || true
      echo "=== KVM ==="
      ls -l /dev/kvm 2>&1 || true
      echo "=== host OOM / emulator evidence ==="
      (sudo dmesg -T 2>/dev/null || dmesg -T 2>/dev/null || true) | grep -iE 'out of memory|oom-kill|killed process|memory cgroup|qemu|emulator' | tail -n 100 || true
      echo "=== emulator crashpad inventory ==="
      find /tmp/android-runner -maxdepth 4 -printf '%y %p %s bytes\n' 2>/dev/null | head -n 500 || true
    } > "$DIAG_DIR/host-state.txt"

    if timeout 5s adb get-state >/dev/null 2>&1; then
      timeout 10s adb exec-out screencap -p > "$DIAG_DIR/failure-screen.png" 2>/dev/null || true
      timeout 10s adb shell dumpsys activity activities > "$DIAG_DIR/activity-state.txt" 2>&1 || true
      timeout 10s adb shell dumpsys download > "$DIAG_DIR/download-manager.txt" 2>&1 || true
      timeout 10s adb shell dumpsys package "$PACKAGE" > "$DIAG_DIR/package-state.txt" 2>&1 || true
      timeout 10s adb shell cmd appops get "$PACKAGE" REQUEST_INSTALL_PACKAGES > "$DIAG_DIR/install-source-appop.txt" 2>&1 || true
      timeout 10s adb logcat -d -b all -t 8000 > "$DIAG_DIR/failure-logcat.txt" 2>&1 || true
      timeout 12s adb shell uiautomator dump --compressed /sdcard/omnihub-failure-window.xml > "$DIAG_DIR/uiautomator-dump.txt" 2>&1 || true
      timeout 5s adb exec-out cat /sdcard/omnihub-failure-window.xml > "$DIAG_DIR/failure-ui-hierarchy.xml" 2>/dev/null || true
    else
      echo "ADB device unavailable during failure capture." > "$DIAG_DIR/adb-disconnected.txt"
    fi

    shopt -s nullglob
    for crash_db in /tmp/android-runner/emu-crash-*; do
      cp -a "$crash_db" "$DIAG_DIR/" 2>/dev/null || true
    done

    echo "::group::Android emulator failure diagnostics"
    cat "$DIAG_DIR/host-state.txt" 2>/dev/null || true
    tail -n 180 "$LIVE_LOG_FILE" 2>/dev/null || true
    if [[ -f "$DIAG_DIR/failure-logcat.txt" ]]; then
      grep -iE -A 20 -B 6 "$PACKAGE|OmniHubUpdater|FATAL EXCEPTION|AndroidRuntime|chromium|Capacitor|crash_dump|tombstone|ActivityTaskManager|DownloadManager|PackageInstaller" "$DIAG_DIR/failure-logcat.txt" | tail -n 260 || true
    fi
    echo "::endgroup::"
  fi
  if [[ -n "$TAP_PID" ]]; then
    kill "$TAP_PID" 2>/dev/null || true
    wait "$TAP_PID" 2>/dev/null || true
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

CURRENT_STAGE="wait_for_android_device"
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
  timeout 10s adb logcat -d -t 3000 | tail -n 250 || true
  exit 1
fi

# Continuously capture Android logs so a disappearing emulator leaves evidence.
adb logcat -c || true
adb logcat -b all -v threadtime > "$LIVE_LOG_FILE" 2>&1 &
LOGCAT_PID=$!
CURRENT_STAGE="install_debug_apk"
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



# Exercise native updater process-death recovery with a real Android DownloadManager transfer.
# The debug app is deliberately built with the previous release's displayed version so
# the current published APK is offered. The app is uninstalled below before signed-upgrade
# coverage, because the debug signing key cannot update the production-signed package.
CURRENT_STAGE="downloadmanager_process_death_recovery"
echo "Opening OmniHub's real update-check screen before throttling the transfer..."
# Do not rely on the asynchronous startup check: it intentionally stays silent
# when the network request fails or no newer release exists. Drive the same
# visible More -> Check for updates path a user uses, while Wi-Fi is still on.
tap_accessibility_label() {
  local wanted="$1" hierarchy="$2" coords=""
  local dump_log="$DIAG_DIR/uiautomator-${wanted// /-}-dump.txt"
  for attempt in $(seq 1 4); do
    if timeout --kill-after=2s 15s adb shell uiautomator dump --compressed /sdcard/omnihub-nav-window.xml > "$dump_log" 2>&1 &&
       timeout --kill-after=2s 8s adb pull /sdcard/omnihub-nav-window.xml "$hierarchy" >> "$dump_log" 2>&1; then
      coords="$(python3 - "$hierarchy" "$wanted" <<'PY'
import re, sys, xml.etree.ElementTree as ET
try: root=ET.parse(sys.argv[1]).getroot()
except Exception: raise SystemExit(1)
wanted=" ".join(sys.argv[2].split()).lower()
parents={child:node for node in root.iter() for child in node}
for node in root.iter():
    label=" ".join((node.attrib.get("text","")+" "+node.attrib.get("content-desc","")).split()).lower()
    if wanted not in label: continue
    candidate=node
    while candidate is not None:
        if candidate.attrib.get("clickable")=="true" and candidate.attrib.get("enabled","true")=="true":
            m=re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]",candidate.attrib.get("bounds",""))
            if m:
                l,t,r,b=map(int,m.groups())
                if r>l and b>t: print((l+r)//2,(t+b)//2); raise SystemExit(0)
        candidate=parents.get(candidate)
    # WebView accessibility may expose the visible label with bounds but omit
    # clickable=true on both the text node and its ancestors. The label's own
    # center is still inside the real button, so use it as a bounded fallback.
    m=re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]",node.attrib.get("bounds",""))
    if m:
        l,t,r,b=map(int,m.groups())
        if r>l and b>t:
            print((l+r)//2,(t+b)//2)
            raise SystemExit(0)
raise SystemExit(1)
PY
)" || true
    fi
    if [[ -n "$coords" ]]; then
      read -r x y <<< "$coords"
      echo "Tapping '$wanted' at $x,$y"
      adb shell input tap "$x" "$y"
      return 0
    fi
    sleep 2
  done
  echo "::error::Could not find accessible control containing '$wanted'."
  echo "Accessibility dump diagnostics:"
  cat "$dump_log" 2>/dev/null || true
  echo "Captured hierarchy:"
  cat "$hierarchy" 2>/dev/null || true
  return 1
}

NAV_UI="$DIAG_DIR/updater-navigation.xml"
tap_accessibility_label "More" "$NAV_UI"
tap_accessibility_label "Check for updates" "$NAV_UI"

RECOVERY_UI="$DIAG_DIR/recovery-ui.xml"
RECOVERY_DUMP_LOG="$DIAG_DIR/uiautomator-update-cta-dump.txt"
RECOVERY_COORDS=""
for attempt in $(seq 1 6); do
  if timeout --kill-after=2s 15s adb shell uiautomator dump --compressed /sdcard/omnihub-recovery-window.xml > "$RECOVERY_DUMP_LOG" 2>&1 &&
     timeout --kill-after=2s 8s adb pull /sdcard/omnihub-recovery-window.xml "$RECOVERY_UI" >> "$RECOVERY_DUMP_LOG" 2>&1; then
    RECOVERY_COORDS="$(python3 - "$RECOVERY_UI" <<'PY'
import re, sys, xml.etree.ElementTree as ET
try: root=ET.parse(sys.argv[1]).getroot()
except Exception: raise SystemExit(1)
parents={child:node for node in root.iter() for child in node}
for node in root.iter():
    labels={" ".join(node.attrib.get(k,"").split()).strip().lower() for k in ("text","content-desc")}
    if not labels.intersection({"download & install","download and install"}): continue
    candidate=node
    while candidate is not None:
        if candidate.attrib.get("clickable")=="true" and candidate.attrib.get("enabled","true")=="true":
            m=re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]",candidate.attrib.get("bounds",""))
            if m:
                l,t,r,b=map(int,m.groups()); print((l+r)//2,(t+b)//2); raise SystemExit(0)
        candidate=parents.get(candidate)
    m=re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]",node.attrib.get("bounds",""))
    if m:
        l,t,r,b=map(int,m.groups()); print((l+r)//2,(t+b)//2); raise SystemExit(0)
raise SystemExit(1)
PY
)" || true
  fi
  [[ -n "$RECOVERY_COORDS" ]] && break
  sleep 2
done
if [[ -z "$RECOVERY_COORDS" ]]; then
  echo "::error::Explicit update check did not expose the real Download & install CTA. The screen below distinguishes no newer release from a failed update check."
  echo "Accessibility dump diagnostics:"
  cat "$RECOVERY_DUMP_LOG" 2>/dev/null || true
  echo "Captured hierarchy:"
  cat "$RECOVERY_UI" 2>/dev/null || true
  exit 1
fi

echo "Switching the APK transfer to throttled cellular data (Wi-Fi bypasses emulator cellular speed limits)..."
adb shell svc wifi disable
adb shell svc data enable
adb emu network speed umts >/dev/null 2>&1
read -r recovery_x recovery_y <<< "$RECOVERY_COORDS"
echo "Tapping actual update CTA at $recovery_x,$recovery_y"
adb shell input tap "$recovery_x" "$recovery_y"

RECOVERY_PREFS=""
RECOVERY_ID=""
for attempt in $(seq 1 90); do
  RECOVERY_PREFS="$(timeout 5s adb shell run-as "$PACKAGE" cat shared_prefs/omnihub_native_updater.xml 2>/dev/null | tr -d '\r' || true)"
  RECOVERY_ID="$(printf '%s' "$RECOVERY_PREFS" | sed -n 's/.*name="downloadId"[^>]*>\([^<]*\)<.*/\1/p' | head -n 1)"
  if [[ "$RECOVERY_ID" =~ ^[1-9][0-9]*$ ]]; then
    echo "Native updater persisted DownloadManager ID $RECOVERY_ID."
    break
  fi
  sleep 1
done
if [[ ! "$RECOVERY_ID" =~ ^[1-9][0-9]*$ ]]; then
  echo "::error::Native updater did not persist its DownloadManager ID before the process-death test."
  printf '%s\n' "$RECOVERY_PREFS"
  exit 1
fi

# Wait until the native bridge has observed a real running transfer with bytes,
# then kill only the app process. DownloadManager is an Android system service.
TRANSFER_RUNNING=0
for attempt in $(seq 1 120); do
  timeout 5s adb logcat -d -s OmniHubUpdater:I | grep -E "Download status; id=$RECOVERY_ID; state=(running|paused); bytes=[1-9][0-9]*/" >/dev/null && {
    TRANSFER_RUNNING=1
    break
  }
  sleep 1
done
if [[ "$TRANSFER_RUNNING" -ne 1 ]]; then
  echo "::error::Could not observe real DownloadManager bytes for persisted ID $RECOVERY_ID before killing OmniHub."
  timeout 10s adb logcat -d -s OmniHubUpdater:I | tail -n 120 || true
  exit 1
fi

echo "Force-stopping OmniHub while DownloadManager ID $RECOVERY_ID is active..."
adb shell am force-stop "$PACKAGE"
sleep 3
if adb shell pidof "$PACKAGE" >/dev/null 2>&1; then
  echo "::error::OmniHub process remained alive after force-stop."
  exit 1
fi

echo "Relaunching OmniHub and verifying native state recovery..."
adb shell am start -W -n "$LAUNCHER"
RECOVERED=0
for attempt in $(seq 1 45); do
  timeout 5s adb logcat -d -s OmniHubUpdater:I | grep -F "Recovered saved update; id=$RECOVERY_ID;" >/dev/null && {
    RECOVERED=1
    break
  }
  sleep 1
done
if [[ "$RECOVERED" -ne 1 ]]; then
  echo "::error::Relaunched OmniHub did not recover the exact persisted DownloadManager ID $RECOVERY_ID."
  timeout 10s adb logcat -d -s OmniHubUpdater:I | tail -n 180 || true
  exit 1
fi

RECOVERY_PREFS_AFTER="$(timeout 5s adb shell run-as "$PACKAGE" cat shared_prefs/omnihub_native_updater.xml 2>/dev/null | tr -d '\r' || true)"
RECOVERY_ID_AFTER="$(printf '%s' "$RECOVERY_PREFS_AFTER" | sed -n 's/.*name="downloadId"[^>]*>\([^<]*\)<.*/\1/p' | head -n 1)"
if [[ "$RECOVERY_ID_AFTER" != "$RECOVERY_ID" ]]; then
  echo "::error::DownloadManager ID changed across process death: before=$RECOVERY_ID after=$RECOVERY_ID_AFTER"
  exit 1
fi
timeout 12s adb logcat -d -s OmniHubUpdater:I | grep -E "Download status; id=$RECOVERY_ID; state=(running|paused|successful); bytes=" | tail -n 5 || true
echo "PASS: app process was killed during a real DownloadManager transfer and relaunched with the same persisted ID."
adb shell svc wifi enable >/dev/null 2>&1 || true
adb shell svc data enable >/dev/null 2>&1 || true
adb emu network speed full >/dev/null 2>&1 || true

# Exercise the real signed-release updater, not the debug-signed APK.
# Install the fixed previous signed release; resolve the update target dynamically
# from the current GitHub latest-release metadata so the smoke test does not stale.
BASE_VERSION="1.0.8"
BASE_APK="/tmp/OmniHub-v$BASE_VERSION.apk"
BASE_URL="https://github.com/cedgroup-bot/Omnihub/releases/download/v$BASE_VERSION/OmniHub-v$BASE_VERSION.apk"
BASE_SHA256="c5574d2d09b7d2d6fcb7391ff3887cc12e5024587db86763d2939e83d8ff16ba"
LATEST_RELEASE_API="https://api.github.com/repos/cedgroup-bot/Omnihub/releases/latest"
LATEST_RELEASE_JSON="$DIAG_DIR/latest-release.json"

CURRENT_STAGE="resolve_latest_release_metadata"
curl --fail --location --retry 3 --retry-all-errors \
  -H "Accept: application/vnd.github+json" \
  "$LATEST_RELEASE_API" --output "$LATEST_RELEASE_JSON"

read -r UPDATE_VERSION UPDATE_SHA256 UPDATE_SIZE <<< "$(python3 - "$LATEST_RELEASE_JSON" "$BASE_VERSION" <<'PY'
import json
import re
import sys

release = json.load(open(sys.argv[1], encoding="utf-8"))
base = tuple(map(int, sys.argv[2].split(".")))
version = str(release.get("tag_name", "")).removeprefix("v")
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
    raise SystemExit("Latest GitHub release has an invalid version tag.")
if tuple(map(int, version.split("."))) <= base:
    raise SystemExit("Latest GitHub release is not newer than the installed baseline.")
asset = next((item for item in release.get("assets", []) if item.get("name") == f"OmniHub-v{version}.apk"), None)
if not asset:
    raise SystemExit("Latest GitHub release does not contain its matching OmniHub APK.")
digest = str(asset.get("digest", ""))
if not re.fullmatch(r"sha256:[a-fA-F0-9]{64}", digest):
    raise SystemExit("Latest GitHub release does not publish a SHA-256 APK digest.")
size = int(asset.get("size", 0))
if size <= 0:
    raise SystemExit("Latest GitHub release APK has an invalid size.")
print(version, digest.split(":", 1)[1].lower(), size)
PY
)"
if [[ -z "$UPDATE_VERSION" || -z "$UPDATE_SHA256" || ! "$UPDATE_SIZE" =~ ^[0-9]+$ ]]; then
  echo "::error::Could not resolve the latest official APK version, digest and size."
  exit 1
fi
echo "Updater target resolved from GitHub: v$UPDATE_VERSION, $UPDATE_SIZE bytes, SHA-256 $UPDATE_SHA256"

CURRENT_STAGE="download_previous_release"
echo "Downloading previous official release for signed upgrade coverage..."
curl --fail --location --retry 3 --retry-all-errors "$BASE_URL" --output "$BASE_APK"
echo "$BASE_SHA256  $BASE_APK" | sha256sum --check -

CURRENT_STAGE="install_previous_signed_release"
echo "Replacing debug install with official v1.0.8 release..."
adb uninstall "$PACKAGE"
adb install --no-streaming "$BASE_APK"
CURRENT_STAGE="grant_install_source_permission"
adb shell appops set "$PACKAGE" REQUEST_INSTALL_PACKAGES allow
APP_INSTALL_OP="$(adb shell appops get "$PACKAGE" REQUEST_INSTALL_PACKAGES 2>&1 | tr -d '\r')"
echo "Install-source app-op after grant: $APP_INSTALL_OP"
if ! printf '%s\n' "$APP_INSTALL_OP" | grep -Eqi 'REQUEST_INSTALL_PACKAGES:.*allow|allow'; then
  echo "::error::Android did not grant REQUEST_INSTALL_PACKAGES for the signed OmniHub installation."
  exit 1
fi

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
if ! printf '%s\n' "$SIGNED_START" | grep -q '^Status: ok$'; then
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

# v1.0.8 automatically checks GitHub after launch. The published v1.0.9
# release should open the actual update modal; no debug/test build is used.
CURRENT_STAGE="wait_for_signed_release_update_dialog"
echo "Waiting for the signed-release automatic update check..."
sleep 12

# Use Android accessibility bounds to hit the real action. Previous hard-coded
# screen percentages missed this button on the captured 1080x1920 update dialog.
# If Android does not expose the button, fail with evidence instead of guessing.
CURRENT_STAGE="locate_download_install_button"
echo "Waiting for the signed-release Download & install button in Android's UI hierarchy..."
BUTTON_COORDS=""
for attempt in $(seq 1 20); do
  if ! timeout 5s adb get-state >/dev/null 2>&1; then
    echo "::error::Android emulator disconnected before the updater button could be located."
    exit 1
  fi
  if timeout --kill-after=2s 12s adb shell uiautomator dump --compressed /sdcard/omnihub-update-window.xml > "$DIAG_DIR/uiautomator-dump.txt" 2>&1; then
    if timeout 5s adb exec-out cat /sdcard/omnihub-update-window.xml > "$UI_HIERARCHY" 2>/dev/null; then
      BUTTON_COORDS="$(python3 - "$UI_HIERARCHY" <<'PY'
import re
import sys
import xml.etree.ElementTree as ET

try:
    root = ET.parse(sys.argv[1]).getroot()
except Exception:
    raise SystemExit(2)

parents = {child: node for node in root.iter() for child in node}
nodes = list(root.iter())
targets = {"download & install", "download and install"}
bounds_pattern = re.compile(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]")

def normalized(value):
    return " ".join((value or "").split()).strip().lower()

# Derive the display area from the hierarchy itself. Do not accept a clickable
# WebView/dialog ancestor whose center would land outside the actual CTA.
screen_right = 0
screen_bottom = 0
for item in nodes:
    match = bounds_pattern.fullmatch(item.attrib.get("bounds", ""))
    if match:
        _, _, right, bottom = map(int, match.groups())
        screen_right = max(screen_right, right)
        screen_bottom = max(screen_bottom, bottom)
screen_area = screen_right * screen_bottom
if screen_area <= 0:
    raise SystemExit(3)

def usable_bounds(item):
    match = bounds_pattern.fullmatch(item.attrib.get("bounds", ""))
    if not match:
        return None
    left, top, right, bottom = map(int, match.groups())
    width = right - left
    height = bottom - top
    area = width * height
    if width <= 0 or height <= 0:
        return None
    if area < screen_area * 0.00001 or area > screen_area * 0.30:
        return None
    return left, top, right, bottom

for node in nodes:
    labels = {
        normalized(node.attrib.get("text")),
        normalized(node.attrib.get("content-desc")),
    }
    if not labels.intersection(targets):
        continue

    # Prefer the nearest clickable ancestor with a plausible button-sized area.
    candidate = node
    selected = None
    while candidate is not None:
        if candidate.attrib.get("clickable") == "true" and candidate.attrib.get("enabled", "true") == "true":
            if usable_bounds(candidate) is not None:
                selected = candidate
                break
        candidate = parents.get(candidate)

    # WebView accessibility sometimes marks the text child non-clickable while
    # still reporting its exact on-screen bounds. Its center remains inside the CTA.
    if selected is None and usable_bounds(node) is not None:
        selected = node

    if selected is not None:
        left, top, right, bottom = usable_bounds(selected)
        print((left + right) // 2, (top + bottom) // 2)
        raise SystemExit(0)
raise SystemExit(1)
PY
)" || true
      if [[ -n "$BUTTON_COORDS" ]]; then
        break
      fi
    fi
  fi
  echo "Update CTA is not exposed yet by accessibility (attempt $attempt/20); retrying..."
  sleep 2
done

if [[ -z "$BUTTON_COORDS" ]]; then
  echo "::error::Android accessibility could not locate a clickable Download & install button. Refusing to tap guessed coordinates."
  cat "$DIAG_DIR/uiautomator-dump.txt" 2>/dev/null || true
  if timeout 5s adb get-state >/dev/null 2>&1; then
    timeout 10s adb exec-out screencap -p > "$DIAG_DIR/updater-dialog-no-accessible-cta.png" 2>/dev/null || true
  fi
  exit 1
fi

read -r tap_x tap_y <<< "$BUTTON_COORDS"
if [[ ! "$tap_x" =~ ^[0-9]+$ || ! "$tap_y" =~ ^[0-9]+$ ]]; then
  echo "::error::Accessibility returned invalid updater button bounds: $BUTTON_COORDS"
  exit 1
fi

timeout 10s adb exec-out screencap -p > "$DIAG_DIR/updater-dialog-before-tap.png" 2>/dev/null || true
echo "Located actual Download & install accessibility node; tapping its bounds center at $tap_x,$tap_y."
CURRENT_STAGE="dispatch_download_install_button"
: > "$TAP_LOG_FILE"
timeout --signal=TERM --kill-after=2s 20s adb shell input tap "$tap_x" "$tap_y" > "$TAP_LOG_FILE" 2>&1 &
TAP_PID=$!
echo "Updater tap dispatched through detached ADB client (host PID $TAP_PID)."

CURRENT_STAGE="wait_for_download_verification_and_installer"
echo "Waiting for the v$UPDATE_VERSION APK download, digest match, and Android installer handoff..."
DOWNLOAD_DIR="/sdcard/Android/data/$PACKAGE/files/Download"
DOWNLOAD_FILE_SEEN=0
DOWNLOAD_COMPLETED=0
APK_VERIFIED=0
INSTALLER_FOREGROUND=0
PREVIOUS_REMOTE_SIZE=""
REMOTE_APK=""
REMOTE_SIZE=""
LOCAL_UPDATE_APK="$DIAG_DIR/OmniHub-update-v$UPDATE_VERSION.apk"

for attempt in $(seq 1 150); do
  if ! timeout 5s adb get-state >/dev/null 2>&1; then
    echo "::error::Android emulator disconnected while the native updater was running."
    echo "The updater stage at disconnection was: $CURRENT_STAGE"
    echo "Native checkpoints before disconnection: download_file_seen=$DOWNLOAD_FILE_SEEN downloaded_digest_match=$DOWNLOAD_COMPLETED verified_by_installer_foreground=$APK_VERIFIED installer_foreground=$INSTALLER_FOREGROUND"
    exit 1
  fi

  REMOTE_APK="$(timeout --kill-after=2s 8s adb shell "find '$DOWNLOAD_DIR' -maxdepth 1 -type f -name 'OmniHub-update-v$UPDATE_VERSION-*.apk' -print" 2>/dev/null | tr -d '\r' | tail -n 1 || true)"
  if [[ -n "$REMOTE_APK" ]]; then
    DOWNLOAD_FILE_SEEN=1
    REMOTE_SIZE="$(timeout --kill-after=2s 6s adb shell stat -c %s "$REMOTE_APK" 2>/dev/null | tr -d '\r' || true)"
    if [[ "$REMOTE_SIZE" == "$UPDATE_SIZE" && "$REMOTE_SIZE" == "$PREVIOUS_REMOTE_SIZE" ]]; then
      rm -f "$LOCAL_UPDATE_APK"
      if timeout --kill-after=2s 20s adb pull "$REMOTE_APK" "$LOCAL_UPDATE_APK" >/dev/null 2>&1; then
        if printf '%s  %s\n' "$UPDATE_SHA256" "$LOCAL_UPDATE_APK" | sha256sum --check --status; then
          DOWNLOAD_COMPLETED=1
          echo "Downloaded APK matches the published v$UPDATE_VERSION SHA-256 digest and exact asset size."
        fi
      fi
    fi
    PREVIOUS_REMOTE_SIZE="$REMOTE_SIZE"
  fi

  RESUMED="$(timeout --kill-after=2s 8s adb shell dumpsys activity activities 2>/dev/null | grep -E 'mResumedActivity|topResumedActivity' | head -n 2 | tr -d '\r' || true)"
  if printf '%s\n' "$RESUMED" | grep -Eqi 'packageinstaller'; then
    INSTALLER_FOREGROUND=1
    # The published v1.0.8 native plugin verifies the APK before startActivity().
    # A foreground installer plus a matching published digest proves the old
    # app completed its native verification gate before opening Android Installer.
    if [[ "$DOWNLOAD_COMPLETED" -eq 1 ]]; then
      APK_VERIFIED=1
      echo "Android package installer is foregrounded after the published APK digest matched."
      printf '%s\n' "$RESUMED"
      break
    fi
  fi

  if (( attempt % 10 == 0 )); then
    echo "Updater checkpoint $attempt/150: file_seen=$DOWNLOAD_FILE_SEEN digest_match=$DOWNLOAD_COMPLETED verified_by_installer_gate=$APK_VERIFIED installer_foreground=$INSTALLER_FOREGROUND remote_size=$REMOTE_SIZE/$UPDATE_SIZE"
    printf '%s\n' "$RESUMED" | tail -n 2
  fi
  sleep 1
done

if [[ "$INSTALLER_FOREGROUND" -ne 1 || "$DOWNLOAD_COMPLETED" -ne 1 ]]; then
  echo "::error::Updater did not complete a digest-matched download and open Android's package installer within 150 seconds."
  echo "Evidence: file_seen=$DOWNLOAD_FILE_SEEN digest_match=$DOWNLOAD_COMPLETED installer_foreground=$INSTALLER_FOREGROUND"
  echo "Expected release: v$UPDATE_VERSION, $UPDATE_SIZE bytes, SHA-256 $UPDATE_SHA256"
  echo "Downloaded APK path: $REMOTE_APK"
  echo "Download directory:"
  timeout 8s adb shell ls -la "$DOWNLOAD_DIR" 2>&1 | tail -n 80 || true
  echo "Detached ADB tap output:"
  cat "$TAP_LOG_FILE" 2>/dev/null || true
  timeout 10s adb logcat -d -t 8000 | grep -iE -A 24 -B 8 "$PACKAGE|DownloadManager|PackageInstaller|FATAL EXCEPTION|AndroidRuntime" | tail -n 350 || true
  adb shell dumpsys activity activities | tail -n 200 || true
  exit 1
fi

if [[ "$DOWNLOAD_FILE_SEEN" -ne 1 || "$APK_VERIFIED" -ne 1 || "$INSTALLER_FOREGROUND" -ne 1 ]]; then
  echo "::error::Installer foreground or expected updater evidence is incomplete."
  echo "Evidence: file_seen=$DOWNLOAD_FILE_SEEN digest_match=$DOWNLOAD_COMPLETED verified=$APK_VERIFIED installer_foreground=$INSTALLER_FOREGROUND"
  exit 1
fi

if [[ -n "$TAP_PID" ]]; then
  kill "$TAP_PID" 2>/dev/null || true
  wait "$TAP_PID" 2>/dev/null || true
  TAP_PID=""
fi

# Do not confirm installation in CI; verify the old install remains intact.
INSTALLED_VERSION="$(timeout --kill-after=2s 8s adb shell dumpsys package "$PACKAGE" | sed -n 's/.*versionName=//p' | head -n 1 | tr -d '\r')"
if [[ "$INSTALLED_VERSION" != "$BASE_VERSION" ]]; then
  echo "::error::Unexpected installed version before user confirmation: $INSTALLED_VERSION (expected $BASE_VERSION)"
  exit 1
fi

echo "SUCCESS: signed v$BASE_VERSION downloaded and verified v$UPDATE_VERSION, then opened Android's installer. User confirmation was intentionally not automated."
echo "SUCCESS: OmniHub installed, launched, and remained in the foreground on Android API 34."

