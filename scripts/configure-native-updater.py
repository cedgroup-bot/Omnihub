#!/usr/bin/env python3
from pathlib import Path
import re

root = Path("android/app/src/main")
java_root = root / "java"
main_activity = next(java_root.rglob("MainActivity.java"), None)
if main_activity is None:
    raise SystemExit("Capacitor MainActivity.java not found")
source = main_activity.read_text()
package_match = re.search(r"^\s*package\s+([A-Za-z_][\w.]*)\s*;", source, re.M)
if not package_match:
    raise SystemExit("Could not determine Android package name")
package_name = package_match.group(1)
if "OmniHubUpdaterPlugin.class" not in source:
    marker = "extends BridgeActivity {"
    if marker not in source:
        raise SystemExit("Could not safely register OmniHubUpdaterPlugin: BridgeActivity declaration not found")
    source = source.replace(
        marker,
        """extends BridgeActivity {
    @Override
    public void onCreate(android.os.Bundle savedInstanceState) {
        registerPlugin(OmniHubUpdaterPlugin.class);
        super.onCreate(savedInstanceState);
    }
""",
        1,
    )
    main_activity.write_text(source)
if source.count("registerPlugin(OmniHubUpdaterPlugin.class);") != 1:
    raise SystemExit("OmniHubUpdaterPlugin registration is missing or duplicated")

package_dir = main_activity.parent
plugin = package_dir / "OmniHubUpdaterPlugin.java"
plugin.write_text("""package __PACKAGE_NAME__;

import android.content.Intent;
import android.net.Uri;
import android.os.Build;
import android.provider.Settings;
import androidx.core.content.FileProvider;
import com.getcapacitor.Plugin;
import com.getcapacitor.PluginCall;
import com.getcapacitor.PluginMethod;
import com.getcapacitor.annotation.CapacitorPlugin;
import com.getcapacitor.JSObject;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

@CapacitorPlugin(name = "OmniHubUpdater")
public class OmniHubUpdaterPlugin extends Plugin {
    private final ExecutorService executor = Executors.newSingleThreadExecutor();

    @PluginMethod
    public void downloadAndInstall(PluginCall call) {
        String url = call.getString("url");
            if (url == null || !url.startsWith("https://")) {
            call.reject("A secure HTTPS APK URL is required.");
            return;
        }
        executor.execute(() -> {
            HttpURLConnection connection = null;
            try {
                File folder = new File(getContext().getCacheDir(), "updates");
                if (!folder.exists() && !folder.mkdirs()) throw new Exception("Could not create update folder.");
                File apk = new File(folder, "OmniHub-update.apk");
                connection = (HttpURLConnection) new URL(url).openConnection();
                connection.setConnectTimeout(20000);
                connection.setReadTimeout(60000);
                connection.setInstanceFollowRedirects(true);
                connection.setRequestProperty("Accept", "application/vnd.android.package-archive");
                connection.connect();
                int status = connection.getResponseCode();
                if (status < 200 || status >= 300) throw new Exception("Download failed (HTTP " + status + ").");
                if (connection.getContentLengthLong() > 100L * 1024L * 1024L) throw new Exception("APK is larger than the 100 MB safety limit.");
                try (InputStream in = connection.getInputStream(); FileOutputStream out = new FileOutputStream(apk)) {
                    byte[] buffer = new byte[8192];
                    int count;
                    long total = 0;
                    long expected = connection.getContentLengthLong();
                    JSObject initial = new JSObject(); initial.put("percent", 0); initial.put("indeterminate", expected <= 0); initial.put("status", "Downloading update"); notifyListeners("downloadProgress", initial);
                    while ((count = in.read(buffer)) != -1) {
                        total += count;
                        if (total > 100L * 1024L * 1024L) throw new Exception("APK exceeded the 100 MB safety limit.");
                        out.write(buffer, 0, count);
                        JSObject progress = new JSObject(); progress.put("downloadedBytes", total); progress.put("totalBytes", expected); progress.put("indeterminate", expected <= 0); progress.put("percent", expected > 0 ? Math.min(99, (int)(total * 100L / expected)) : 0); progress.put("status", "Downloading update"); notifyListeners("downloadProgress", progress);
                    }
                    out.getFD().sync();
                }
                verifyUpdateApk(apk);
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !getContext().getPackageManager().canRequestPackageInstalls()) {
                    Intent settings = new Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                        Uri.parse("package:" + getContext().getPackageName()));
                    settings.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                    getContext().startActivity(settings);
                    JSObject result = new JSObject();
                    result.put("needsPermission", true);
                    call.resolve(result);
                    return;
                }
                launchInstaller(apk);
                JSObject result = new JSObject();
                result.put("needsPermission", false);
                call.resolve(result);
            } catch (Exception e) {
                call.reject("Could not prepare the OmniHub update: " + e.getMessage(), e);
            } finally {
                if (connection != null) connection.disconnect();
            }
        });
    }
    @PluginMethod
    public void installDownloadedUpdate(PluginCall call) {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !getContext().getPackageManager().canRequestPackageInstalls()) {
                JSObject result = new JSObject();
                result.put("needsPermission", true);
                call.resolve(result);
                return;
            }
            File apk = new File(new File(getContext().getCacheDir(), "updates"), "OmniHub-update.apk");
            if (!apk.isFile() || apk.length() < 1024) throw new Exception("The downloaded update is no longer available. Please download it again.");
            verifyUpdateApk(apk);
            launchInstaller(apk);
            JSObject result = new JSObject();
            result.put("needsPermission", false);
            call.resolve(result);
        } catch (Exception e) {
            call.reject("Could not continue the OmniHub update: " + e.getMessage(), e);
        }
    }

    private void verifyUpdateApk(File apk) throws Exception {
        if (!apk.isFile() || apk.length() < 1024) throw new Exception("Downloaded APK is incomplete.");
        try (InputStream check = new java.io.FileInputStream(apk)) {
            if (check.read() != 0x50 || check.read() != 0x4b) throw new Exception("Downloaded file is not a valid APK archive.");
        }
        android.content.pm.PackageManager pm = getContext().getPackageManager();
        android.content.pm.PackageInfo candidate = pm.getPackageArchiveInfo(apk.getAbsolutePath(), 0);
        if (candidate == null || candidate.applicationInfo == null) throw new Exception("Android could not read the downloaded APK package.");
        if (!getContext().getPackageName().equals(candidate.packageName)) {
            throw new Exception("This APK is not an OmniHub update. Your installed app was not changed.");
        }
        android.content.pm.PackageInfo installed = pm.getPackageInfo(getContext().getPackageName(), 0);
        long candidateVersion = Build.VERSION.SDK_INT >= 28 ? candidate.getLongVersionCode() : candidate.versionCode;
        long installedVersion = Build.VERSION.SDK_INT >= 28 ? installed.getLongVersionCode() : installed.versionCode;
        if (candidateVersion <= installedVersion) {
            throw new Exception("The downloaded OmniHub APK is not newer than your installed version.");
        }
    }

    private void launchInstaller(File apk) throws Exception {
        Uri contentUri = FileProvider.getUriForFile(getContext(),
            getContext().getPackageName() + ".fileprovider", apk);
        Intent install = new Intent(Intent.ACTION_VIEW);
        install.setDataAndType(contentUri, "application/vnd.android.package-archive");
        install.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK);
        getContext().startActivity(install);
    }
}
""".replace("__PACKAGE_NAME__", package_name))

manifest = root / "AndroidManifest.xml"
xml = manifest.read_text()
permission = '<uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES" />'
if permission not in xml:
    xml = xml.replace("<application", permission + "\n    <application", 1)
provider = """        <provider
            android:name="androidx.core.content.FileProvider"
            android:authorities="${applicationId}.fileprovider"
            android:exported="false"
            android:grantUriPermissions="true">
            <meta-data
                android:name="android.support.FILE_PROVIDER_PATHS"
                android:resource="@xml/omnihub_file_paths" />
        </provider>
"""
if "androidx.core.content.FileProvider" not in xml:
    xml = xml.replace("</application>", provider + "    </application>")
manifest.write_text(xml)

xml_dir = root / "res" / "xml"
xml_dir.mkdir(parents=True, exist_ok=True)
(xml_dir / "omnihub_file_paths.xml").write_text("""<?xml version="1.0" encoding="utf-8"?>
<paths xmlns:android="http://schemas.android.com/apk/res/android">
    <cache-path name="updates" path="updates/" />
</paths>
""")
print("Configured OmniHub native APK updater.")
