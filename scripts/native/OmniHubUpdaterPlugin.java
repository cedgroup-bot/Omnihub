package com.omnihub.social;

import android.app.DownloadManager;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.Signature;
import android.database.Cursor;
import android.net.Uri;
import android.os.Environment;
import android.provider.Settings;

import androidx.core.content.FileProvider;

import com.getcapacitor.Plugin;
import com.getcapacitor.PluginCall;
import com.getcapacitor.PluginMethod;
import com.getcapacitor.annotation.CapacitorPlugin;

import java.io.File;
import java.io.FileInputStream;
import java.security.MessageDigest;

@CapacitorPlugin(name = "OmniHubUpdater")
public class OmniHubUpdaterPlugin extends Plugin {
    private static final String TAG = "OmniHubUpdater";

    private DownloadManager manager() {
        return (DownloadManager) getContext().getSystemService(Context.DOWNLOAD_SERVICE);
    }

    private static final String PREFS = "omnihub_native_updater";
    private android.content.SharedPreferences updatePrefs() {
        return getContext().getSharedPreferences(PREFS, Context.MODE_PRIVATE);
    }

    // If the process dies between the pre-enqueue commit and DownloadManager.enqueue(),
    // no download ID exists to recover. Keep that uncertain window bounded: query by the
    // unique request title first, then retire only an orphaned enqueue intent after grace.
    private static final long ENQUEUE_RECOVERY_GRACE_MS = 30_000L;

    private void saveUpdate(String id, String url, String fileName, String version, String sha256, String phase) {
        android.content.SharedPreferences prefs = updatePrefs();
        android.content.SharedPreferences.Editor editor = prefs.edit()
            .putString("downloadId", id == null ? "" : id)
            .putString("url", url == null ? "" : url)
            .putString("fileName", fileName == null ? "" : fileName)
            .putString("version", version == null ? "" : version)
            .putString("sha256", sha256 == null ? "" : sha256)
            .putString("phase", phase == null ? "unknown" : phase);
        if (id == null || id.isEmpty()) {
            editor.putLong("enqueuedAt", System.currentTimeMillis());
        } else if (!prefs.contains("enqueuedAt")) {
            editor.putLong("enqueuedAt", System.currentTimeMillis());
        }
        if (!editor.commit()) throw new IllegalStateException("Could not persist the OmniHub update state.");
    }

    private void clearSavedUpdate() {
        updatePrefs().edit().clear().commit();
    }

    private synchronized com.getcapacitor.JSObject activeUpdateResult() throws Exception {
        android.content.SharedPreferences prefs = updatePrefs();
        String id = prefs.getString("downloadId", "");
        String fileName = prefs.getString("fileName", "");
        String title = "OmniHub update " + fileName;
        if (id == null) id = "";
        if (id.isEmpty() && !fileName.isEmpty()) {
            try (Cursor all = manager().query(new DownloadManager.Query())) {
                if (all != null) {
                    int titleColumn = all.getColumnIndex(DownloadManager.COLUMN_TITLE);
                    int idColumn = all.getColumnIndex(DownloadManager.COLUMN_ID);
                    while (all.moveToNext()) {
                        if (titleColumn >= 0 && idColumn >= 0 && title.equals(all.getString(titleColumn))) {
                            id = Long.toString(all.getLong(idColumn));
                            if (!updatePrefs().edit().putString("downloadId", id).commit()) {
                                throw new IllegalStateException("Could not persist the recovered DownloadManager ID.");
                            }
                            break;
                        }
                    }
                }
            }
            // A process can die after saving the enqueue intent but before enqueue()
            // actually creates a DownloadManager row. Without an expiry this orphan
            // blocks every future update forever. Never expire a row we did recover.
            if (id.isEmpty() && "enqueuing".equals(prefs.getString("phase", ""))) {
                long enqueuedAt = prefs.getLong("enqueuedAt", 0L);
                if (enqueuedAt <= 0L) {
                    enqueuedAt = System.currentTimeMillis();
                    if (!updatePrefs().edit().putLong("enqueuedAt", enqueuedAt).commit()) {
                        throw new IllegalStateException("Could not persist the enqueue recovery timestamp.");
                    }
                }
                if (System.currentTimeMillis() - enqueuedAt >= ENQUEUE_RECOVERY_GRACE_MS) {
                    clearSavedUpdate();
                    com.getcapacitor.JSObject expired = new com.getcapacitor.JSObject();
                    expired.put("active", false);
                    expired.put("recoveryExpired", true);
                    return expired;
                }
            }
        }
        com.getcapacitor.JSObject result = new com.getcapacitor.JSObject();
        if (fileName.isEmpty()) {
            result.put("active", false);
            return result;
        }
        String targetVersion = prefs.getString("version", "");
        if (targetVersion.matches("^[0-9]+\\.[0-9]+\\.[0-9]+$")) {
            try {
                int flags = android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.P
                    ? PackageManager.GET_SIGNING_CERTIFICATES : PackageManager.GET_SIGNATURES;
                PackageInfo installed = getContext().getPackageManager().getPackageInfo(getContext().getPackageName(), flags);
                String[] target = targetVersion.split("\\.");
                String[] current = installed.versionName.split("\\.");
                int comparison = 0;
                for (int i = 0; i < 3; i++) {
                    int a = Integer.parseInt(target[i]), b = Integer.parseInt(current[i]);
                    if (a != b) { comparison = a > b ? 1 : -1; break; }
                }
                if (comparison <= 0) {
                    clearSavedUpdate();
                    result.put("active", false);
                    result.put("installed", true);
                    result.put("installedVersion", installed.versionName);
                    return result;
                }
            } catch (Exception ignored) { }
        }
        result.put("active", true);
        result.put("downloadId", id);
        result.put("url", prefs.getString("url", ""));
        result.put("fileName", fileName);
        result.put("version", prefs.getString("version", ""));
        result.put("sha256", prefs.getString("sha256", ""));
        result.put("phase", prefs.getString("phase", "unknown"));
        if (!id.isEmpty()) {
            try (Cursor cursor = manager().query(new DownloadManager.Query().setFilterById(Long.parseLong(id)))) {
                if (cursor != null && cursor.moveToFirst()) {
                    int status = cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS));
                    int reason = cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_REASON));
                    result.put("status", status == DownloadManager.STATUS_SUCCESSFUL ? "successful" :
                        status == DownloadManager.STATUS_FAILED ? "failed" :
                        status == DownloadManager.STATUS_PAUSED ? "paused" :
                        status == DownloadManager.STATUS_RUNNING ? "running" :
                        status == DownloadManager.STATUS_PENDING ? "pending" : "unknown");
                    result.put("downloadedBytes", cursor.getLong(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR)));
                    result.put("totalBytes", cursor.getLong(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES)));
                    result.put("reasonCode", reason);
                    result.put("reason", status == DownloadManager.STATUS_PAUSED ? pausedReason(reason) :
                        status == DownloadManager.STATUS_FAILED ? "Download failed (reason " + reason + ")" : "");
                } else {
                    result.put("status", "missing");
                }
            }
        } else {
            result.put("status", "recovering");
        }
        return result;
    }

    @PluginMethod
    public void getActiveDownload(PluginCall call) {
        try {
            com.getcapacitor.JSObject result = activeUpdateResult();
            android.util.Log.i(TAG, "Recovered saved update; id=" + result.optString("downloadId", "") +
                "; status=" + result.optString("status", "none") +
                "; phase=" + result.optString("phase", "none") +
                "; bytes=" + result.optLong("downloadedBytes", 0));
            call.resolve(result);
        } catch (Exception e) {
            android.util.Log.e(TAG, "Could not recover the saved OmniHub update.", e);
            call.reject("Could not recover the saved OmniHub update.", e);
        }
    }

    @PluginMethod
    public void setUpdatePhase(PluginCall call) {
        String phase = call.getString("phase", "unknown");
        if (!phase.matches("^(downloading|verifying|verified|awaiting_permission|installer_launched|failed)$")) {
            call.reject("Invalid updater lifecycle phase."); return;
        }
        String savedId = updatePrefs().getString("downloadId", "");
        if (savedId == null || savedId.isEmpty() || !savedId.equals(Long.toString(readDownloadId(call)))) {
            call.reject("The requested download is not the active saved update."); return;
        }
        if (!updatePrefs().edit().putString("phase", phase).commit()) {
            call.reject("Could not persist the updater lifecycle phase."); return;
        }
        com.getcapacitor.JSObject result = new com.getcapacitor.JSObject();
        result.put("phase", phase);
        call.resolve(result);
    }

    @PluginMethod
    public void clearActiveDownload(PluginCall call) {
        String requestedId = call.getString("downloadId", "");
        String savedId = updatePrefs().getString("downloadId", "");
        if (requestedId != null && !requestedId.isEmpty() && !requestedId.equals(savedId)) {
            call.reject("The requested download is not the active saved update."); return;
        }
        clearSavedUpdate();
        com.getcapacitor.JSObject result = new com.getcapacitor.JSObject();
        result.put("cleared", true);
        call.resolve(result);
    }

    // Capacitor transports Java long values through JavaScript's JSON number
    // representation. Accept both numeric and decimal-string forms so a valid
    // DownloadManager ID is never silently replaced by PluginCall's -1 default.
    private long readDownloadId(PluginCall call) {
        Object raw = call.getData().opt("downloadId");
        if (raw == null) return -1L;
        try {
            long id = raw instanceof Number
                ? ((Number) raw).longValue()
                : Long.parseLong(String.valueOf(raw).trim());
            return id > 0L ? id : -1L;
        } catch (NumberFormatException e) {
            return -1L;
        }
    }


    private String signingCertificateSha256(PackageInfo info) throws Exception {
        Signature[] signatures;
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.P) {
            if (info.signingInfo == null) throw new Exception("APK signing information is missing.");
            signatures = info.signingInfo.getApkContentsSigners();
        } else {
            //noinspection deprecation
            signatures = info.signatures;
        }
        if (signatures == null || signatures.length != 1) {
            throw new Exception("OmniHub APK must have exactly one signing certificate.");
        }
        byte[] digest = MessageDigest.getInstance("SHA-256").digest(signatures[0].toByteArray());
        StringBuilder result = new StringBuilder();
        for (byte b : digest) result.append(String.format("%02x", b));
        return result.toString();
    }

    private String pausedReason(int reason) {
        switch (reason) {
            case DownloadManager.PAUSED_WAITING_TO_RETRY: return "Waiting to retry after a temporary network error";
            case DownloadManager.PAUSED_WAITING_FOR_NETWORK: return "Waiting for an internet connection";
            case DownloadManager.PAUSED_QUEUED_FOR_WIFI: return "Waiting for an allowed Wi-Fi connection";
            case DownloadManager.PAUSED_UNKNOWN: return "Download temporarily paused by Android";
            default: return "Download paused (reason " + reason + ")";
        }
    }

    private File downloadedFile(long id) throws Exception {
        DownloadManager.Query query = new DownloadManager.Query().setFilterById(id);
        try (Cursor cursor = manager().query(query)) {
            if (cursor == null || !cursor.moveToFirst()) throw new Exception("Download not found.");
            int status = cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS));
            if (status != DownloadManager.STATUS_SUCCESSFUL) throw new Exception("APK download is not complete.");
            String local = cursor.getString(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_LOCAL_URI));
            if (local == null) throw new Exception("Downloaded APK file is unavailable.");
            Uri uri = Uri.parse(local);
            if (!"file".equals(uri.getScheme())) throw new Exception("Unexpected APK storage location.");
            File file = new File(uri.getPath());
            if (!file.isFile() || file.length() == 0) throw new Exception("Downloaded APK file is empty.");
            return file;
        }
    }

    @PluginMethod
    public synchronized void startDownload(PluginCall call) {
        String url = call.getString("url");
        String fileName = call.getString("fileName", "OmniHub-update.apk");
        // DownloadManager accepts a caller-supplied destination name. Restrict it to a
        // single harmless filename so path separators and traversal segments cannot
        // escape the app-specific Download directory.
        if (fileName == null || !fileName.matches("^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$") ||
                ".".equals(fileName) || "..".equals(fileName)) {
            call.reject("Invalid update APK filename.");
            return;
        }
        if (url == null || !url.matches("^https://github\\.com/cedgroup-bot/Omnihub/releases/download/v[0-9]+\\.[0-9]+\\.[0-9]+/OmniHub-v[0-9]+\\.[0-9]+\\.[0-9]+\\.apk$")) {
            call.reject("Only official OmniHub release APKs can be downloaded.");
            return;
        }
        String version = call.getString("version", "");
        String sha256 = call.getString("sha256", "");
        if (!version.matches("^[0-9]+\\.[0-9]+\\.[0-9]+$") ||
                !sha256.matches("(?i)^sha256:[a-f0-9]{64}$")) {
            call.reject("Official update version or SHA-256 metadata is invalid.");
            return;
        }
        try {
            String savedId = updatePrefs().getString("downloadId", "");
            String savedFile = updatePrefs().getString("fileName", "");
            if (savedFile != null && !savedFile.isEmpty()) {
                com.getcapacitor.JSObject existing = activeUpdateResult();
                String existingId = existing.optString("downloadId", "");
                String existingStatus = existing.optString("status", "");
                if ("recovering".equals(existingStatus) || (existingId == null || existingId.isEmpty())) {
                    call.reject("An update is being recovered by Android. Relaunch the updater instead of starting another download.");
                    return;
                }
                if (!("failed".equals(existingStatus) || "missing".equals(existingStatus))) {
                    boolean sameRelease = version.equals(existing.optString("version", "")) &&
                        url.equals(existing.optString("url", "")) &&
                        sha256.equalsIgnoreCase(existing.optString("sha256", ""));
                    if (!sameRelease) {
                        call.reject("A different OmniHub update is already active. Resume or explicitly cancel that update first.");
                        return;
                    }
                    com.getcapacitor.JSObject reused = new com.getcapacitor.JSObject();
                    reused.put("downloadId", existingId);
                    reused.put("reused", true);
                    call.resolve(reused);
                    return;
                }
                clearSavedUpdate();
            }
            saveUpdate("", url, fileName, version, sha256, "enqueuing");
            DownloadManager.Request request = new DownloadManager.Request(Uri.parse(url));
            request.setTitle("OmniHub update " + fileName);
            request.setDescription("Downloading the official OmniHub update");
            request.setMimeType("application/vnd.android.package-archive");
            request.setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE);
            request.setAllowedOverMetered(true);
            request.setAllowedOverRoaming(false);
            request.setDestinationInExternalFilesDir(getContext(), Environment.DIRECTORY_DOWNLOADS, fileName);
            long id = manager().enqueue(request);
            saveUpdate(Long.toString(id), url, fileName, version, sha256, "downloading");
            android.util.Log.i(TAG, "Download enqueued; id=" + id);
            com.getcapacitor.JSObject result = new com.getcapacitor.JSObject();
            result.put("downloadId", Long.toString(id));
            call.resolve(result);
        } catch (Exception e) {
            call.reject("Could not start the APK download.", e);
        }
    }

    @PluginMethod
    public void getDownloadStatus(PluginCall call) {
        long id = readDownloadId(call);
        if (id < 0) { call.reject("Invalid download ID."); return; }
        try (Cursor cursor = manager().query(new DownloadManager.Query().setFilterById(id))) {
            if (cursor == null || !cursor.moveToFirst()) {
                com.getcapacitor.JSObject missing = new com.getcapacitor.JSObject();
                missing.put("status", "missing");
                missing.put("downloadedBytes", 0);
                missing.put("totalBytes", 0);
                missing.put("reason", "Android no longer has this DownloadManager transfer.");
                missing.put("reasonCode", 0);
                call.resolve(missing);
                return;
            }
            int status = cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS));
            long downloaded = cursor.getLong(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR));
            long total = cursor.getLong(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES));
            String state = status == DownloadManager.STATUS_SUCCESSFUL ? "successful" :
                status == DownloadManager.STATUS_FAILED ? "failed" :
                status == DownloadManager.STATUS_PAUSED ? "paused" :
                status == DownloadManager.STATUS_RUNNING ? "running" :
                status == DownloadManager.STATUS_PENDING ? "pending" : "unknown";
            int reasonCode = cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_REASON));
            if (status == DownloadManager.STATUS_SUCCESSFUL) {
                android.util.Log.i(TAG, "Download completed; id=" + id + "; bytes=" + downloaded);
            } else if (status == DownloadManager.STATUS_FAILED) {
                android.util.Log.e(TAG, "Download failed; id=" + id + "; reason=" + reasonCode);
            }
            String reason = status == DownloadManager.STATUS_PAUSED ? pausedReason(reasonCode) :
                status == DownloadManager.STATUS_FAILED ? "Download failed (reason " + reasonCode + ")" : "";
            android.util.Log.i(TAG, "Download status; id=" + id + "; state=" + state +
                "; bytes=" + downloaded + "/" + total);
            com.getcapacitor.JSObject result = new com.getcapacitor.JSObject();
            result.put("status", state);
            result.put("downloadedBytes", downloaded);
            result.put("totalBytes", total);
            result.put("reason", reason);
            result.put("reasonCode", reasonCode);
            call.resolve(result);
        } catch (Exception e) { call.reject("Could not read download status.", e); }
    }

    @PluginMethod
    public synchronized void cancelDownload(PluginCall call) {
        long id = readDownloadId(call);
        if (id < 0) { call.reject("Invalid download ID."); return; }
        try {
            int removed = manager().remove(id);
            if (removed == 0) { call.reject("Download not found or already removed."); return; }
            String savedId = updatePrefs().getString("downloadId", "");
            if (Long.toString(id).equals(savedId)) clearSavedUpdate();
            com.getcapacitor.JSObject result = new com.getcapacitor.JSObject();
            result.put("removed", true);
            call.resolve(result);
        } catch (Exception e) {
            call.reject("Could not cancel and remove the update download.", e);
        }
    }

    // One native verification path is shared by the explicit verify call and the
    // installer entry point. Never trust a JavaScript-only "verified" flag.
    private com.getcapacitor.JSObject verifyApk(long id, String rawHash,
            String expectedPackage, String expectedVersion) throws Exception {
        String expectedHash = rawHash == null ? "" : rawHash.replaceFirst("(?i)^sha256:", "").toLowerCase(java.util.Locale.ROOT);
        if (id < 0) throw new Exception("Invalid download ID.");
        if (!expectedHash.matches("^[a-f0-9]{64}$")) throw new Exception("The official release checksum is missing or invalid.");
        if (!"com.omnihub.social".equals(expectedPackage)) throw new Exception("Unexpected OmniHub package identity.");
        if (expectedVersion == null || !expectedVersion.matches("^[0-9]+\\.[0-9]+\\.[0-9]+$")) throw new Exception("The expected release version is missing or invalid.");

        File apk = downloadedFile(id);
        MessageDigest digest = MessageDigest.getInstance("SHA-256");
        try (FileInputStream input = new FileInputStream(apk)) {
            byte[] buffer = new byte[65536]; int count;
            while ((count = input.read(buffer)) != -1) digest.update(buffer, 0, count);
        }
        StringBuilder hash = new StringBuilder();
        for (byte b : digest.digest()) hash.append(String.format(java.util.Locale.ROOT, "%02x", b));
        if (!expectedHash.contentEquals(hash)) throw new Exception("APK checksum verification failed.");

        PackageManager pm = getContext().getPackageManager();
        int archiveFlags = android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.P
            ? PackageManager.GET_SIGNING_CERTIFICATES : PackageManager.GET_SIGNATURES;
        PackageInfo info = pm.getPackageArchiveInfo(apk.getAbsolutePath(), archiveFlags);
        if (info == null || !expectedPackage.equals(info.packageName)) throw new Exception("APK package identity verification failed.");
        if (!expectedVersion.equals(info.versionName)) throw new Exception("APK version verification failed.");

        PackageInfo installed = pm.getPackageInfo(expectedPackage, archiveFlags);
        String downloadedCert = signingCertificateSha256(info);
        String installedCert = signingCertificateSha256(installed);
        if (!MessageDigest.isEqual(downloadedCert.getBytes(java.nio.charset.StandardCharsets.US_ASCII),
                installedCert.getBytes(java.nio.charset.StandardCharsets.US_ASCII))) {
            throw new Exception("APK signing certificate does not match the installed OmniHub app. Installation was blocked to protect your existing app.");
        }
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.P) {
            if (info.getLongVersionCode() <= installed.getLongVersionCode()) throw new Exception("This update is not newer than the installed OmniHub version.");
        } else if (info.versionCode <= installed.versionCode) {
            throw new Exception("This update is not newer than the installed OmniHub version.");
        }

        com.getcapacitor.JSObject result = new com.getcapacitor.JSObject();
        result.put("verified", true);
        result.put("sha256", hash.toString());
        result.put("packageName", info.packageName);
        result.put("versionName", info.versionName);
        result.put("signingCertificateSha256", downloadedCert);
        android.util.Log.i(TAG, "APK verified; version=" + info.versionName + "; bytes=" + apk.length());
        return result;
    }

    @PluginMethod
    public void verifyDownload(PluginCall call) {
        try {
            com.getcapacitor.JSObject result = verifyApk(
                readDownloadId(call),
                call.getString("expectedSha256"),
                call.getString("expectedPackageName"),
                call.getString("expectedVersion")
            );
            call.resolve(result);
        } catch (Exception e) {
            call.reject("OmniHub update verification failed: " + e.getMessage(), e);
        }
    }

    @PluginMethod
    public void installApk(PluginCall call) {
        long id = readDownloadId(call);
        android.util.Log.i(TAG, "Installer request received; id=" + id);
        try {
            // Re-hash and re-check package, version, signing certificate and
            // monotonic versionCode at the native installation boundary.
            verifyApk(id, call.getString("expectedSha256"),
                call.getString("expectedPackageName"), call.getString("expectedVersion"));
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.O &&
                !getContext().getPackageManager().canRequestPackageInstalls()) {
                Intent settings = new Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:" + getContext().getPackageName()));
                settings.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                getContext().startActivity(settings);
                android.util.Log.w(TAG, "Install-source permission required; id=" + id);
                com.getcapacitor.JSObject result = new com.getcapacitor.JSObject();
                result.put("needsPermission", true);
                call.resolve(result);
                return;
            }
            File apk = downloadedFile(id);
            Uri contentUri = FileProvider.getUriForFile(getContext(), getContext().getPackageName() + ".fileprovider", apk);
            Intent intent = new Intent(Intent.ACTION_VIEW);
            intent.setDataAndType(contentUri, "application/vnd.android.package-archive");
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_GRANT_READ_URI_PERMISSION);
            getContext().startActivity(intent);
            if (Long.toString(id).equals(updatePrefs().getString("downloadId", ""))) {
                updatePrefs().edit().putString("phase", "installer_launched").commit();
            }
            android.util.Log.i(TAG, "Installer launch requested; version=" +
                call.getString("expectedVersion", "unknown") + "; id=" + id);
            com.getcapacitor.JSObject result = new com.getcapacitor.JSObject();
            result.put("needsPermission", false);
            call.resolve(result);
        } catch (Exception e) {
            android.util.Log.e(TAG, "Installer launch failed; id=" + id, e);
            call.reject("Could not open Android's installer. Check permission to install unknown apps for OmniHub.", e);
        }
    }
}
