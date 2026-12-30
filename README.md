# Imposter Offline

A Flutter Android offline local-multiplayer social-deduction party game (3–20 players), inspired by [imposter.app](https://imposter.app/).

## Features
- **Cartoon UI & App Icon** — Chunky ink-outlined theme, custom detective mascot icon (legacy, round & Android adaptive mipmaps), pressable 3D buttons, player profile badge editor, and compact-screen responsive layouts.
- **Game Modes**
  - **Local Multiplayer** — Host-authoritative sessions over **Wi-Fi Direct** (primary) with automatic **Bluetooth Classic RFCOMM** fallback.
  - **Pass & Play (1 Phone)** — Full single-device party game flow.
- **imposter.app Gameplay Options**
  - Curated word bank with 1-word **imposter hints** (toggleable).
  - Multi-select categories (`Everyday`, `Places`, `Food`, `Movies`, `Sports`) + **Select All**.
  - **Custom Words** editor (mix your own secret words).
  - **Random Imposter mode** (0 imposters, normal, or all imposters).
  - Optional **time limit** & random **Starts First** clue player.
- **QR-Based Device Joining (v2)** — Signed QR invite carrying room code, host name, transport preference, port, and 128-bit room secret (backward compatible with v1).
- **Security & Reconnection**
  - HMAC-SHA256 envelope signing with constant-time verification and monotonic sequence replay protection.
  - Private role cards sent exclusively via unicast (`private_role`) to each owning device.
  - Secret ballots with aggregate progress counts (`received/total`).
  - Token-based mid-round reconnection restoring the player's seat and private role.

## Roadmap Status
| Phase | Deliverable | Status |
| --- | --- | --- |
| 1 | Flutter app and cartoon UI + app icon | Complete |
| 2 | Wi-Fi Direct host and discovery | Complete |
| 3 | Bluetooth RFCOMM fallback | Complete |
| 4 | QR-based device joining | Complete |
| 5 | Private role distribution and synchronized voting | Complete |
| 6 | Reconnection, security, and automated/UI tests (13/13 passed) | Complete |
| 7 | Production APK (via GitHub Actions CI) | Automated |

## Run & Build
```bash
flutter pub get
flutter test --reporter expanded
flutter build apk --release
```

Output APK: `build/app/outputs/flutter-apk/app-release.apk`

Or download the compiled APK artifact (`imposter-offline-release-apk`) from the **Actions** tab after each push to `main`.

> **Play Store signing:** Replace the debug signing config in `android/app/build.gradle.kts` with your release keystore before publishing.
