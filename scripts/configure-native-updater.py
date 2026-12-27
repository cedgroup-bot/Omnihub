#!/usr/bin/env python3
"""Configure OmniHub's explicit, user-confirmed native APK update flow."""
from pathlib import Path
import shutil

root = Path("android/app/src/main")
manifest = root / "AndroidManifest.xml"
if not manifest.is_file():
    raise SystemExit("Android manifest not found; run Capacitor add before this check.")

xml = manifest.read_text()
permission = '    <uses-permission android:name="android.permission.REQUEST_INSTALL_PACKAGES" />'
if "android.permission.REQUEST_INSTALL_PACKAGES" not in xml:
    xml = xml.replace("<application", permission + "\\n    <application", 1)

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
    xml = xml.replace("</application>", provider + "    </application>", 1)
manifest.write_text(xml)

res = Path("android/app/src/main/res/xml")
res.mkdir(parents=True, exist_ok=True)
(res / "omnihub_file_paths.xml").write_text("""<?xml version="1.0" encoding="utf-8"?>
<paths xmlns:android="http://schemas.android.com/apk/res/android">
    <external-files-path name="omnihub_downloads" path="Download/" />
</paths>
""")

source = Path("scripts/native/OmniHubUpdaterPlugin.java")
if not source.is_file():
    raise SystemExit("Native updater plugin source is missing.")
java_dir = root / "java/com/omnihub/social"
java_dir.mkdir(parents=True, exist_ok=True)
shutil.copyfile(source, java_dir / "OmniHubUpdaterPlugin.java")

activity = java_dir / "MainActivity.java"
if not activity.is_file():
    matches = list(root.rglob("MainActivity.java"))
    if len(matches) != 1:
        raise SystemExit("Could not uniquely locate Capacitor MainActivity.java.")
    activity = matches[0]
activity_text = activity.read_text()
if "OmniHubUpdaterPlugin.class" not in activity_text:
    marker = "public class MainActivity extends BridgeActivity {"
    if marker not in activity_text:
        raise SystemExit("Capacitor MainActivity class declaration changed; refusing unsafe patch.")
    activity_text = activity_text.replace(marker,
        marker + "\\n    @Override\\n"
        "    public void onCreate(android.os.Bundle savedInstanceState) {\\n"
        "        registerPlugin(OmniHubUpdaterPlugin.class);\\n"
        "        super.onCreate(savedInstanceState);\\n"
        "    }")
    activity.write_text(activity_text)

print("Native updater configured: DownloadManager progress, SHA-256/package/version verification, and Android installer handoff.")
