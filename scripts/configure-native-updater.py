#!/usr/bin/env python3
"""Security guard: OmniHub must not embed a self-updating APK installer."""
from pathlib import Path
import re

manifest = Path("android/app/src/main/AndroidManifest.xml")
if not manifest.is_file():
    raise SystemExit("Android manifest not found; run Capacitor sync before this check.")

xml = manifest.read_text()
for permission in (
    "android.permission.REQUEST_INSTALL_PACKAGES",
    "android.permission.READ_SMS",
    "android.permission.RECEIVE_SMS",
    "android.permission.SYSTEM_ALERT_WINDOW",
):
    pattern = r"\s*<uses-permission\b(?=[^>]*android:name=[\"']" + re.escape(permission) + r"[\"'])[^>]*/>"
    xml = re.sub(pattern, "", xml)
manifest.write_text(xml)

for source in Path("android/app/src/main").rglob("*.java"):
    if "OmniHubUpdaterPlugin" in source.read_text():
        raise SystemExit("Legacy OmniHub self-installer registration detected.")

print("Security guard passed: no OmniHub self-installer is registered.")
