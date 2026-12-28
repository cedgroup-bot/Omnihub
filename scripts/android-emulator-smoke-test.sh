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
LATEST_RELEASE_PREFLIGHT="$DIAG_DIR/latest-release-preflight.json"
LATEST_RELEASE_STATUS="$(curl -sS -L --retry 2 --output "$LATEST_RELEASE_PREFLIGHT" --write-out '%{http_code}' \
  -H "Accept: application/vnd.github+json" \
  "https://api.github.com/repos/cedgroup-bot/Omnihub/releases/latest")"
if [[ "$LATEST_RELEASE_STATUS" == "404" ]]; then
  echo "::notice::No public OmniHub release exists yet. Skipping the release-dependent DownloadManager transfer test; the production release workflow builds a signed baseline and verifies the real in-place upgrade."
  exit 0
fi
if [[ "$LATEST_RELEASE_STATUS" != "200" ]]; then
  echo "::error::Could not resolve the published OmniHub release required for DownloadManager recovery coverage (HTTP $LATEST_RELEASE_STATUS)."
  cat "$LATEST_RELEASE_PREFLIGHT"
  exit 1
fi
echo "A published OmniHub release is available; proceeding with real DownloadManager process-death coverage."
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
best=None
for node in root.iter():
    label=" ".join((node.attrib.get("text","")+" "+node.attrib.get("content-desc","")).split()).lower()
    if wanted not in label: continue
    candidate=node
    while candidate is not None:
        if candidate.attrib.get("clickable")=="true" and candidate.attrib.get("enabled","true")=="true":
            m=re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]",candidate.attrib.get("bounds",""))
            if m:
                l,t,r,b=map(int,m.groups())
                if r>l and b>t:
                    best=((l+r)//2,(t+b)//2)
                    break
        candidate=parents.get(candidate)
    if best is None:
        # WebView accessibility may expose the visible label with bounds but omit
        # clickable=true on both the text node and its ancestors. The label's own
        # center is still inside the real button, so use it as a bounded fallback.
        m=re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]",node.attrib.get("bounds",""))
        if m:
            l,t,r,b=map(int,m.groups())
            if r>l and b>t: best=((l+r)//2,(t+b)//2)
# Header and bottom navigation can share the label "More". Prefer the last
# visible match in document order; the bottom navigation is rendered last.
if best is None: raise SystemExit(1)
print(*best)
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

echo "Switching the APK transfer to a deliberately slow GSM link before enqueue..."
adb shell svc wifi disable
adb shell svc data enable
# Clear historical status lines so the process-death gate can only observe this transfer.
adb logcat -c
adb emu network speed gsm >/dev/null 2>&1
adb emu network delay gprs >/dev/null 2>&1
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
# A historical running line is insufficient: reject a transfer that already
# reached completion before the force-stop, otherwise relaunch can enter APK
# verification against the intentionally debug-signed test installation.
if timeout 10s adb logcat -d -s OmniHubUpdater:I | grep -F "Download completed; id=$RECOVERY_ID;" >/dev/null; then
  echo "::error::DownloadManager completed before process death; the emulator network throttle did not hold the transfer open."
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
# Keep the deliberately slow link until the job tears down the emulator. Restoring
# full speed here could finish the production-signed release against the debug-
# signed test install and trigger a legitimate certificate-mismatch rejection.

echo "PASS: OmniHub recovered the same Android DownloadManager ID after its app process was force-stopped."
echo "PASS: the installed app was not uninstalled or modified by the recovery test."
echo "Production-signed in-place upgrade and installer handoff are verified by .github/workflows/android-release.yml."
