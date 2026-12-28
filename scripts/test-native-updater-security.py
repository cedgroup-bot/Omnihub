#!/usr/bin/env python3
"""Static regression checks for the native APK installer trust boundary."""
from pathlib import Path
import re

java = Path("scripts/native/OmniHubUpdaterPlugin.java").read_text()
js = Path("src/main.js").read_text()
smoke = Path("scripts/android-emulator-smoke-test.sh").read_text()
workflow = Path(".github/workflows/android-debug.yml").read_text()
release_workflow = Path(".github/workflows/android-release.yml").read_text()
release_smoke = Path("scripts/android-release-upgrade-test.sh").read_text()

def require(condition, message):
    if not condition:
        raise SystemExit("FAIL: " + message)
    print("PASS: " + message)

# Bound the method using the next class-level closing brace; this also ensures
# the assertion is against installApk rather than verifyDownload.
start = java.find("public void installApk(PluginCall call)")
require(start >= 0, "native installApk method exists")
body_start = java.find("{", start)
depth, end = 0, None
for i in range(body_start, len(java)):
    if java[i] == "{":
        depth += 1
    elif java[i] == "}":
        depth -= 1
        if depth == 0:
            end = i
            break
require(end is not None, "native installApk method has balanced braces")
install_body = java[body_start:end + 1]

guard = install_body.find("verifyApk(id, call.getString(\"expectedSha256\")")
handoff = install_body.find("FileProvider.getUriForFile")
require(guard >= 0 and handoff > guard,
        "installApk performs native checksum/package/version/signature verification before installer handoff")
require("expectedPackageName" in install_body and "expectedVersion" in install_body,
        "native install boundary requires expected package and version")
require("expectedSha256" in install_body,
        "native install boundary requires expected SHA-256")
require("signingCertificateSha256" in java and "getLongVersionCode()" in java,
        "verification checks installed signing identity and monotonic versionCode")

cancel_start = java.find("public synchronized void cancelDownload(PluginCall call)")
require(cancel_start >= 0 and "manager().remove(id)" in java[cancel_start:],
        "native cancelDownload removes failed or timed-out DownloadManager jobs")
require("private static final String PREFS = \"omnihub_native_updater\"" in java and
        "getSharedPreferences(PREFS, Context.MODE_PRIVATE)" in java and
        ".commit()" in java,
        "native updater metadata is synchronously persisted outside WebView memory")
require("getActiveDownload(PluginCall call)" in java and
        "activeUpdateResult()" in java and
        "COLUMN_TITLE" in java and
        "putString(\"downloadId\", id)" in java,
        "native recovery reconnects a persisted ID or discovers an enqueue interrupted before ID persistence")
require("setUpdatePhase(PluginCall call)" in java and
        "clearActiveDownload(PluginCall call)" in java and
        "installer_launched" in java,
        "native updater exposes persisted lifecycle and metadata-only cleanup APIs")
require("saveUpdate(\"\", url, fileName, version, sha256, \"enqueuing\")" in java and
        "saveUpdate(Long.toString(id), url, fileName, version, sha256, \"downloading\")" in java,
        "native metadata is committed before enqueue and updated with the returned DownloadManager ID")
require("An update is being recovered by Android" in java and
        "reused.put(\"reused\", true)" in java and
        "boolean sameRelease" in java and
        "A different OmniHub update is already active" in java,
        "native enqueue prevents duplicates and only reuses a transfer for the exact same release")

require("ENQUEUE_RECOVERY_GRACE_MS = 30_000L" in java and
        'prefs.getLong("enqueuedAt", 0L)' in java and
        'putLong("enqueuedAt", enqueuedAt)' in java and
        "recoveryExpired" in java and
        "Could not persist the recovered DownloadManager ID." in java,
        "orphaned pre-enqueue intent expires safely while a discovered transfer ID is synchronously persisted")
require("public synchronized void startDownload(PluginCall call)" in java and
        "public synchronized void cancelDownload(PluginCall call)" in java and
        "private synchronized com.getcapacitor.JSObject activeUpdateResult()" in java,
        "enqueue, recovery and cancellation are serialized to prevent concurrent duplicate state transitions")
require("comparison <= 0" in java and
        "result.put(\"installed\", true)" in java,
        "native startup reconciles saved update metadata against the installed app version")
require("readDownloadId(PluginCall call)" in java and
        "raw instanceof Number" in java and
        "Long.toString(id)" in java,
        "native bridge preserves DownloadManager IDs as decimal strings and accepts numeric/string input")
require('call.getLong("downloadId"' not in java and
        java.count("readDownloadId(call)") == 5,
        "all four native download-ID entry points use the same bridge-safe parser")

require('missing.put("status", "missing")' in java and
        'missing.put("reason", "Android no longer has this DownloadManager transfer.")' in java,
        "a removed DownloadManager row resolves as a recoverable missing state instead of a rejected bridge call")
require("attempt<35" in js and "bounded native enqueue-recovery grace period" in js,
        "startup recovery waits through the bounded enqueue window and exits cleanly when an orphaned intent expires")
require("const downloadId=String(started?.downloadId??'');" in js and
        "^[1-9][0-9]*$" in js,
        "JavaScript validates and preserves the native download ID before polling")
require("OmniHubUpdater.getActiveDownload()" in js and
        "async function recoverSavedUpdate()" in js and
        "continueSavedUpdate(saved,release)" in js,
        "JavaScript recovers the native saved download automatically after app relaunch")
require("deadline=Date.now()+15*60*1000" not in js and
        "OmniHubUpdater.cancelDownload({downloadId:activeDownloadId})" not in js,
        "download timeout and generic errors never delete a valid native transfer")
require("OmniHubUpdater.setUpdatePhase({downloadId,phase})" in js and
        "Your downloaded APK is preserved" in js,
        "JavaScript persists updater lifecycle phases and preserves completed APKs for installer retry")

require("const setPhase=phase=>OmniHubUpdater.setUpdatePhase({downloadId,phase});" in js and
        "try{await setPhase('failed');}catch(phaseError)" in js,
        "lifecycle persistence failures stop installer progression while failed-phase persistence errors remain safely reported")
require("document.visibilityState==='hidden'" in js and
        "document.addEventListener('visibilitychange',onVisible)" in js,
        "backgrounded WebView waits for foreground recovery without timing out the Android transfer")

start_download_start = java.find("public synchronized void startDownload(PluginCall call)")
start_download = java[start_download_start:java.find("@PluginMethod", start_download_start + 1)]
require("Invalid update APK filename." in start_download and
        "fileName.matches(\"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$\")" in start_download,
        "download destination filename rejects path separators and traversal input")

calls = re.findall(r"OmniHubUpdater\.installApk\(\{([^}]*)\}\)", js)
require(len(calls) == 2, "both normal and permission-retry installer paths are present")
require(all("expectedSha256:sha256" in call and
            "expectedPackageName:'com.omnihub.social'" in call and
            "expectedVersion:version" in call for call in calls),
        "both JavaScript installer paths pass all native verification inputs")
require("Installation could not be opened" in js and
        "Your downloaded APK is preserved" in js and
        "continueSavedUpdate(update,release)" in js,
        "installer failures offer retry against the preserved completed APK")
require("await setPhase('awaiting_permission')" in js and
        "await setPhase('installer_launched')" in js,
        "permission and installer handoff lifecycle phases are persisted")
require("Android still reports that install permission is disabled." in js and
        "openModal('Allow OmniHub to install updates'" in js and
        "continueInstall,'Continue'" in js,
        "permission retry keeps the Continue prompt available until Android grants install permission")
require("data-action=\"modal-cancel\"" in js and
        "function openModal(title,body,fn,ok,cancel)" in js and
        "cancelPendingUpdate" in js and
        "Update cancelled. Your installed app was not changed." in js,
        "cancelling the install-permission prompt removes the pending download and clears the update overlay")
require("OmniHubUpdater.cancelDownload({downloadId})" in js and
        "Update cancelled. Your installed app was not changed." in js,
        "only explicit user cancellation removes the active DownloadManager job")

require('private static final String TAG = "OmniHubUpdater"' in java and
        "Download enqueued; id=" in java and
        "Download completed; id=" in java and
        "APK verified; version=" in java and
        "Installer launch requested; version=" in java and
        "Installer launch failed; id=" in java,
        "native updater exposes diagnostic checkpoints for download, verification and installer handoff")

require("uiautomator dump" in smoke and
        "download & install" in smoke and
        'tap_accessibility_label "More"' in smoke and
        'tap_accessibility_label "Check for updates"' in smoke and
        "RECOVERY_ID_AFTER" in smoke and
        'adb shell am force-stop "$PACKAGE"' in smoke,
        "debug emulator drives the real updater UI and verifies DownloadManager recovery after force-stopping the app")

require('LATEST_RELEASE_STATUS" == "404"' in smoke and
        "No public OmniHub release exists yet" in smoke and
        "production release workflow builds a signed baseline" in smoke,
        "debug updater integration skips cleanly before the first public release instead of failing on a missing release asset")

require("BASE_VERSION=" not in smoke and "OmniHub-previous.apk" not in smoke and
        "INSTALLER_FOREGROUND=1" not in smoke,
        "production-signed in-place upgrade and installer handoff are owned by the release workflow, not duplicated against a hard-coded old release")

require("WebView accessibility may expose the visible label" in smoke and
        "clickable=true on both the text node and its ancestors" in smoke and
        "if r>l and b>t:" in smoke and
        "print((l+r)//2,(t+b)//2)" in smoke and
        'node.attrib.get("bounds","")' in smoke and
        'adb pull /sdcard/omnihub-nav-window.xml "$hierarchy"' in smoke and
        'uiautomator-${wanted// /-}-dump.txt' in smoke and
        'adb pull /sdcard/omnihub-recovery-window.xml "$RECOVERY_UI"' in smoke and
        'uiautomator-update-cta-dump.txt' in smoke,
        "navigation taps preserve WebView accessibility dump evidence and use bounded label bounds when clickable ancestor metadata is absent")


require('adb shell am force-stop "$PACKAGE"' in smoke and
        'adb shell am start -W -n "$LAUNCHER"' in smoke and
        "Recovered saved update; id=$RECOVERY_ID" in smoke and
        "RECOVERY_ID_AFTER" in smoke and
        'run-as "$PACKAGE" cat shared_prefs/omnihub_native_updater.xml' in smoke,
        "emulator test kills OmniHub during a real DownloadManager transfer and verifies the same ID after relaunch")
require("VITE_APP_VERSION=1.0.8" in workflow and
        "versionCode 108" in workflow and
        'versionName \\"1.0.8\\"' in workflow,
        "recovery emulator package and web versions both match the older baseline before signed-upgrade coverage")
require('adb install --no-streaming -r "$NEW_APK"' in release_smoke and
        "Applying new APK over existing installation" in release_smoke and
        'grep -F "versionName=$EXPECTED_VERSION"' in release_smoke and
        "Previous installation confirmed" in release_smoke,
        "production release validation installs the new signed APK over an existing installation and verifies the upgraded version without uninstalling")
require("target: default" in workflow and "target: google_apis" not in workflow and
        "host-runner-state.txt" in workflow and "emu-crash-*" in workflow,
        "debug emulator matches the stable release system image and persists host crashpad diagnostics")

require("emulator-options: -no-window -gpu software" in workflow and
        "swiftshader_indirect" not in workflow and
        'coredumpctl info "$CRASH_PID" --no-pager' in workflow and
        "qemu-system-x86_64-headless" in workflow,
        "debug CI uses the supported software renderer and captures QEMU core details after emulator SIGSEGV")


require('id: previous' in release_workflow and
        'if [ "$STATUS" = "404" ]' in release_workflow and
        "first_release=true" in release_workflow and
        "Prepare published upgrade baseline" in release_workflow,
        "release pipeline supports a clean first-release bootstrap without requiring a previously published APK")
require("Build production-signed first-release upgrade baseline" in release_workflow and
        "OMNIHUB_KEYSTORE_PATH" in release_workflow and
        'VITE_APP_VERSION="$BASELINE_VERSION" npm run build' in release_workflow and
        'cp android/app/build/outputs/apk/release/app-release.apk "$RUNNER_TEMP/OmniHub-previous.apk"' in release_workflow,
        "first release creates a lower-version APK signed with the permanent production key for real in-place upgrade coverage")
require('VITE_APP_VERSION="$CURRENT_VERSION" npm run build' in release_workflow and
        "Restoring and rebuilding the actual release APK" in release_workflow and
        "Compare signing certificate with upgrade baseline" in release_workflow and
        'New APK signing certificate does not match the upgrade baseline' in release_workflow,
        "first-release baseline build restores the requested production APK and retains strict signing-certificate equality")

print("Native updater security regression checks passed.")
