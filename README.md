# OmniHub

A fresh social + messaging app prototype built for Android with Vite and Capacitor.

## Current preview features
- Premium dark UI and mobile bottom navigation
- Social feed with local likes and reposts
- Profiles accessible from names and avatars, including repost history
- Telegram-inspired Chats area: private chat, groups, broadcast channels, filters, message composer
- Create a chat/group/channel; local demo messages persist on the device
- Notifications and menu with profile, privacy/policy, about, logout placeholder
- No login or account creation screens

## Run locally
```bash
npm install
npm run dev
```

## Build Android debug APK
The GitHub Actions workflow `.github/workflows/android-debug.yml` builds an installable debug APK on pushes to `main` or manual workflow dispatch. Download it from the workflow run's **Artifacts** section as `OmniHub-debug-apk`.

## Important prototype limitations
This is an installable UI/demo build. Real multi-device messaging, user accounts, media uploads, push notifications, and voice/video calls need production backend services, authentication, storage, realtime transport, and WebRTC signaling. Calls are currently UI placeholders. Local demo interactions are stored in browser/app local storage.


## Self-hosted Android updates (no app store)

- Create a permanent Android release-signing keystore once and keep a secure backup. Never commit the keystore or passwords to this repository.
- Add these GitHub Actions repository secrets: `OMNIHUB_KEYSTORE_BASE64` (base64-encoded `.jks` file), `OMNIHUB_STORE_PASSWORD`, `OMNIHUB_KEY_ALIAS`, and `OMNIHUB_KEY_PASSWORD`.
- Create and push a version tag such as `v1.0.1`. The **Publish OmniHub Android Release** workflow builds a signed APK and attaches it to a GitHub Release.
- Installed apps check the public latest-release endpoint and offer the release page when a newer version is available. Android still asks the user to confirm installation; the app cannot silently install APKs.
- Keep using the exact same keystore for every future release. If the signing key changes, Android will reject an in-place update and users would need to uninstall first (which can erase local app data).

The existing debug APK workflow remains available for preview/testing. Debug APKs are not the recommended distribution channel for upgrade installs because their signing identity may differ between CI runs.
