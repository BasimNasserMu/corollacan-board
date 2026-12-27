# CorollaCAN board

A listen-only CAN reader for a 2021 Toyota Corolla, built on a LilyGO T-CAN485 (ESP32), and the
iOS app, **BusTap**, that manages it.

| Folder | What |
|---|---|
| [`firmware/`](firmware/) | PlatformIO firmware: TWAI listen-only at 500 kbit/s (never transmits), SLCAN over USB and TCP, Wi-Fi dashboard, settings, OTA update and rollback. See [firmware/README.md](firmware/README.md). |
| [`ios/`](ios/) | BusTap, a SwiftUI app (iOS 17+): live dashboard, board settings (Wi-Fi networks, admin password, status LED), firmware update from GitHub releases or a `.bin` in Files, rollback and restart. |

## Builds

GitHub Actions builds both:

- **Firmware** (`.github/workflows/firmware.yml`, Ubuntu + PlatformIO). When `FW_VERSION` in
  `firmware/src/main.cpp` has no release yet, a push to `main` publishes `fw-<version>` with
  `firmware.bin` and `SHA256SUMS.txt`. The app's Firmware tab installs it over Wi-Fi.
- **iOS app** (`.github/workflows/ios.yml`, macOS + XcodeGen). It builds an unsigned `.ipa` (build number =
  run number). When `MARKETING_VERSION` in `ios/project.yml` has no release yet, a push to `main`
  publishes `app-<version>` with the `.ipa` and `SHA256SUMS.txt`. The app's Settings > App update
  downloads it and opens it in the signing app (Dokkan).

Version bumps are how releases happen: change the version, push.

## Connecting the app to the board

The app looks for the board at, in order: an address you typed in Settings, the last one that
worked, `corollacan.local`, the board's own hotspot `192.168.4.1` (Wi-Fi **CorollaCAN**, password
`corolla2021`), and the iPhone Personal Hotspot range `172.20.10.2-14`.

Settings and updates need the board's admin password (`corolla2021` until you change it). The app
keeps it in the iPhone Keychain. Updates are refused while the car is moving.
