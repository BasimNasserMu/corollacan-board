# CorollaCAN board

A listen-only CAN reader for a 2021 Toyota Corolla, built on a LilyGO T-CAN485 (ESP32), and the
iOS app that manages it.

| Folder | What |
|---|---|
| [`firmware/`](firmware/) | PlatformIO firmware: TWAI listen-only at 500 kbit/s (never transmits), SLCAN over USB and TCP, Wi-Fi dashboard, settings, OTA update and rollback. See [firmware/README.md](firmware/README.md). |
| [`ios/`](ios/) | SwiftUI app (iOS 17+): live dashboard, board settings (Wi-Fi networks, admin password, status LED), firmware update from GitHub releases or a `.bin` in Files, rollback and restart. |

## Builds

GitHub Actions builds both:

- **Firmware** (`.github/workflows/firmware.yml`, Ubuntu + PlatformIO). A tag `fw-<version>` publishes
  `firmware.bin` and `SHA256SUMS.txt` as a release.
- **iOS app** (`.github/workflows/ios.yml`, macOS + XcodeGen). It builds an unsigned `.ipa` to sideload
  (Sideloadly, AltStore). A tag `app-<version>` publishes it as a release.

## Connecting the app to the board

The app looks for the board at, in order: an address you typed in Settings, the last one that
worked, `corollacan.local`, the board's own hotspot `192.168.4.1` (Wi-Fi **CorollaCAN**, password
`corolla2021`), and the iPhone Personal Hotspot range `172.20.10.2-14`.

Settings and updates need the board's admin password (`corolla2021` until you change it). The app
keeps it in the iPhone Keychain. Updates are refused while the car is moving.
