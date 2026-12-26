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
