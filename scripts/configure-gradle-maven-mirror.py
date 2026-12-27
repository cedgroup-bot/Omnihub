#!/usr/bin/env python3
"""Put a Maven Central mirror before Maven Central in the generated Android Gradle project."""
from pathlib import Path
import re
import sys

ANDROID = Path("android")
MIRROR_URL = "https://maven-central-asia.storage-download.googleapis.com/maven2/"
MIRROR_LINE = f'maven {{ url = uri("{MIRROR_URL}") }}'
REPOSITORY_CALL = re.compile(r"(?m)^(?P<indent>[ \t]*)mavenCentral\(\)[ \t]*$")


def main() -> int:
    if not ANDROID.is_dir():
        print("ERROR: generated android/ project does not exist", file=sys.stderr)
        return 1

    gradle_files = sorted(
        path
        for pattern in ("*.gradle", "*.gradle.kts")
        for path in ANDROID.rglob(pattern)
        if not any(part in {".gradle", "build"} for part in path.relative_to(ANDROID).parts)
    )
    if not gradle_files:
        print("ERROR: no generated Gradle settings/build files found", file=sys.stderr)
        return 1

    central_calls = 0
    changed_files = 0
    for path in gradle_files:
        original = path.read_text(encoding="utf-8")
        matches = list(REPOSITORY_CALL.finditer(original))
        central_calls += len(matches)
        if not matches or MIRROR_URL in original:
            continue

        updated = REPOSITORY_CALL.sub(
            lambda match: f'{match.group("indent")}{MIRROR_LINE}\n{match.group("indent")}mavenCentral()',
            original,
        )
        if updated != original:
            path.write_text(updated, encoding="utf-8")
            changed_files += 1
            print(f"Configured Maven Central mirror before mavenCentral(): {path}")

    if central_calls == 0:
        print("ERROR: no mavenCentral() repository declarations found; refusing an unverified build", file=sys.stderr)
        return 1

    mirror_files = [path for path in gradle_files if MIRROR_URL in path.read_text(encoding="utf-8")]
    if not mirror_files:
        print("ERROR: Maven Central mirror was not configured", file=sys.stderr)
        return 1

    print(f"Found {central_calls} mavenCentral() declarations; mirror is configured in {len(mirror_files)} Gradle file(s).")
    print(f"Updated {changed_files} Gradle file(s). Google Maven and the original Maven Central fallback remain configured.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
