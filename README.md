# Home Server apps

Native apps for the homelab panel (`homelab-stack`), on Mac, iPhone and iPad. They do everything the web panel does, through its `/api/v1`.

| | Mac | iPhone / iPad |
|---|---|---|
| Minimum | macOS 14 | iOS / iPadOS 17 |
| Build | `./build-app.sh` (no Xcode needed) or Xcode | Xcode (`project.yml`) |
| Bundle ID | `com.hsnk.homeserver` | `com.hsnk.homeserver.ios` |
| Keys | Secure Enclave | Secure Enclave |
| Confirm it's you | Touch ID | Face ID / Touch ID |
| Cloud folder | any folder, synced in the background (menu bar) | Files › On My iPhone › Home Server › Cloud, synced while open |
| Notifications | every 20 s while running | every 20 s while open; iOS background refresh otherwise |

## Layout

```
Sources/
  Shared/     everything both apps use: API client, connection manager,
              Cloud sync, keys, and all screens
    Core/Platform.swift   the few Mac/iPhone differences (save/open dialogs,
                          clipboard, alerts, styles) behind one interface
  macOS/      app entry, menu-bar extra
  iOS/        app entry, background refresh
Resources/
  Assets.xcassets         app icon (Mac sizes + iOS 1024)
  macOS/                  Info.plist, entitlements (hardened runtime)
  iOS/                    Info.plist
project.yml               XcodeGen: both apps → HomeServer.xcodeproj
Package.swift             the Mac app with SwiftPM only (build-app.sh)
.github/workflows/build.yml   compiles both apps on every push
```

The Mac screens and the iPhone screens are the same SwiftUI views. Only Files has a separate iPhone layout (a list with swipe actions instead of a sidebar and table). The data code underneath is shared.

## Build

**Mac app, quickest:**

```sh
./build-app.sh install        # → /Applications/Home Server.app (ad-hoc signed)
```

**Both apps in Xcode:**

```sh
brew install xcodegen
xcodegen                      # makes HomeServer.xcodeproj (not committed)
open HomeServer.xcodeproj
```

Then, once per target, go to **Signing & Capabilities** and pick your team. A free Apple ID works for running on your own iPhone, but those builds expire after 7 days. Choose the **HomeServer-iOS** scheme and your iPhone, then Run. The first time, approve the developer on the phone under Settings › General › VPN & Device Management.

To keep your team ID out of the clicks, set `DEVELOPMENT_TEAM` in `project.yml`.

## Signing in

The first screen asks where the server is: Tailscale, the public portal and/or the backup cable. The app tries all of them and keeps the best one. Then pick one of:

- **Sign in with a passkey** (recommended). The server's own sign-in page opens in a secure system browser sheet, where your iCloud Keychain passkey works. After you approve "Pair this iPhone", the page hands the app a one-time ticket. The app redeems it with its new Secure Enclave keys. Neither your password nor the passkey ever reaches the app.
  - The ticket lasts 2 minutes and works once.
  - It is bound PKCE-style: only the app that opened the page holds the verifier needed to redeem it.
- **Username and password** (+ 2FA code). Same as before.

From outside (the public portal) the admin account signs in with its passkey only. That's the server's rule, and the app follows it.

## Server side

Needs homelab-stack **v3.9** or later, which adds `/app/pair` and ticket-based `/api/v1/auth/app/enroll`. Older servers still pair with a password.

## Security notes

- Two P-256 keys per device, made in the Secure Enclave, so they can't leave the device:
  - one signs token refreshes;
  - one needs Face ID / Touch ID every time it signs ("confirm it's you").
- Access tokens last 15 minutes and are held in memory only.
- No cookies; ephemeral URLSession.
- Self-signed certificates (backup cable) are trusted only after you pin their SHA-256 in Settings.
- Notifications come straight from your server. Nothing goes through Apple's push service.
