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


## Official Android updates

- OmniHub checks the official GitHub Releases endpoint for newer versions.
- When an update is available, the app opens the official OmniHub release page. The user downloads the APK and confirms installation through Android's system package installer.
- OmniHub does not request `REQUEST_INSTALL_PACKAGES`, download APKs into its private cache, or install packages itself.
- Keep the permanent release-signing keystore and passwords backed up securely. Every release must use the same signing identity so Android can update an existing installation without uninstalling it.
- The first signed release may require uninstalling an older debug APK because debug builds use a different signing key. Uninstalling can erase local demo data.
- The release workflow verifies APK integrity, package identity, version, signature, signing-certificate continuity, and an emulator upgrade before publishing.
