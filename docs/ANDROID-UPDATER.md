# OmniHub Android updater

## Current update flow

OmniHub checks the official GitHub Releases API for the newest release. When a newer
release is available, the app looks for the exact versioned asset
`OmniHub-v<VERSION>.apk`. The asset must have an Android APK or generic binary MIME
type, be larger than 1 MiB, and use the official
`github.com/cedgroup-bot/Omnihub/releases/download/` URL prefix.

The app then opens that direct APK download through the browser/Android download
handler. Android remains responsible for package verification and the user's
installation confirmation.

## Important limitations

- This is a direct-download handoff, not a native in-app APK download.
- Byte-level download progress is not currently displayed.
- OmniHub does not silently install APKs or bypass Android's installer confirmation.
- An update can preserve the installed app and its data only when the package ID and
  signing certificate match the installed application.

A native in-app downloader with progress reporting is a separate implementation
milestone and must be validated on real Android devices before being described as
available.
