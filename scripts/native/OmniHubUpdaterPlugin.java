package com.omnihub.social;

import android.app.DownloadManager;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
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
    private DownloadManager manager() {
        return (DownloadManager) getContext().getSystemService(Context.DOWNLOAD_SERVICE);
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
    public void startDownload(PluginCall call) {
        String url = call.getString("url");
        String fileName = call.getString("fileName", "OmniHub-update.apk");
        if (url == null || !url.matches("^https://github\\.com/cedgroup-bot/Omnihub/releases/download/v[0-9]+\\.[0-9]+\\.[0-9]+/OmniHub-v[0-9]+\\.[0-9]+\\.[0-9]+\\.apk$")) {
            call.reject("Only official OmniHub release APKs can be downloaded.");
            return;
        }
        try {
            DownloadManager.Request request = new DownloadManager.Request(Uri.parse(url));
            request.setTitle("OmniHub update");
            request.setDescription("Downloading the official OmniHub update");
            request.setMimeType("application/vnd.android.package-archive");
            request.setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE);
            request.setAllowedOverMetered(true);
            request.setAllowedOverRoaming(false);
            request.setDestinationInExternalFilesDir(getContext(), Environment.DIRECTORY_DOWNLOADS, fileName);
            long id = manager().enqueue(request);
            com.getcapacitor.JSObject result = new com.getcapacitor.JSObject();
            result.put("downloadId", id);
            call.resolve(result);
        } catch (Exception e) {
            call.reject("Could not start the APK download.", e);
        }
    }

    @PluginMethod
    public void getDownloadStatus(PluginCall call) {
        long id = call.getLong("downloadId", -1L);
        if (id < 0) { call.reject("Invalid download ID."); return; }
        try (Cursor cursor = manager().query(new DownloadManager.Query().setFilterById(id))) {
            if (cursor == null || !cursor.moveToFirst()) { call.reject("Download not found."); return; }
            int status = cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_STATUS));
            long downloaded = cursor.getLong(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_BYTES_DOWNLOADED_SO_FAR));
            long total = cursor.getLong(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_TOTAL_SIZE_BYTES));
            String state = status == DownloadManager.STATUS_SUCCESSFUL ? "successful" :
                status == DownloadManager.STATUS_FAILED ? "failed" :
                status == DownloadManager.STATUS_PAUSED ? "paused" : "running";
            String reason = "";
            if (status == DownloadManager.STATUS_FAILED || status == DownloadManager.STATUS_PAUSED) {
                int code = cursor.getInt(cursor.getColumnIndexOrThrow(DownloadManager.COLUMN_REASON));
                reason = "DownloadManager status " + code;
            }
            com.getcapacitor.JSObject result = new com.getcapacitor.JSObject();
            result.put("status", state);
            result.put("downloadedBytes", downloaded);
            result.put("totalBytes", total);
            result.put("reason", reason);
            call.resolve(result);
        } catch (Exception e) { call.reject("Could not read download status.", e); }
    }

    @PluginMethod
    public void verifyDownload(PluginCall call) {
        long id = call.getLong("downloadId", -1L);
        String expectedHash = call.getString("expectedSha256", "").replace("sha256:", "").toLowerCase();
        String expectedPackage = call.getString("expectedPackageName", "com.omnihub.social");
        String expectedVersion = call.getString("expectedVersion", "");
        try {
            if (!expectedHash.matches("^[a-f0-9]{64}$")) throw new Exception("The official release checksum is missing or invalid.");
            File apk = downloadedFile(id);
            MessageDigest digest = MessageDigest.getInstance("SHA-256");
            try (FileInputStream input = new FileInputStream(apk)) {
                byte[] buffer = new byte[65536]; int count;
                while ((count = input.read(buffer)) != -1) digest.update(buffer, 0, count);
            }
            StringBuilder hash = new StringBuilder();
            for (byte b : digest.digest()) hash.append(String.format("%02x", b));
            if (!expectedHash.contentEquals(hash)) throw new Exception("APK checksum verification failed.");
            PackageManager pm = getContext().getPackageManager();
            PackageInfo info = pm.getPackageArchiveInfo(apk.getAbsolutePath(), PackageManager.GET_SIGNING_CERTIFICATES);
            if (info == null || !expectedPackage.equals(info.packageName)) throw new Exception("APK package identity verification failed.");
            if (expectedVersion.isEmpty() || !expectedVersion.equals(info.versionName)) throw new Exception("APK version verification failed.");
            com.getcapacitor.JSObject result = new com.getcapacitor.JSObject();
            result.put("verified", true); result.put("sha256", hash.toString());
            result.put("packageName", info.packageName); result.put("versionName", info.versionName);
            call.resolve(result);
        } catch (Exception e) { call.reject("OmniHub update verification failed: " + e.getMessage(), e); }
    }

    @PluginMethod
    public void installApk(PluginCall call) {
        long id = call.getLong("downloadId", -1L);
        try {
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.O &&
                !getContext().getPackageManager().canRequestPackageInstalls()) {
                Intent settings = new Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:" + getContext().getPackageName()));
                settings.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                getContext().startActivity(settings);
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
            com.getcapacitor.JSObject result = new com.getcapacitor.JSObject();
            result.put("needsPermission", false);
            call.resolve(result);
        } catch (Exception e) {
            call.reject("Could not open Android's installer. Check permission to install unknown apps for OmniHub.", e);
        }
    }
}
