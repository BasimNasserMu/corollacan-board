# LilyGO T-CAN485 listen-only firmware

ESP32 CAN controller in **listen-only** mode at 500 kbit/s: it never sends a frame, an ACK or an
error frame. Nothing in `src/main.cpp` calls `twai_transmit()`. Sending (auto-lock) is a separate
firmware, not this one.

## Build and flash over USB

```
cd firmware
python -m platformio run -t upload --upload-port COM7
```

Use a USB-A to USB-C cable. With C-to-C the board only powers up in one plug orientation.

## Ways in

| What | Where |
|---|---|
| SLCAN over USB (LiteDash) | CH9102 at 921600. `L` or `O` opens the stream, `C` closes it, `v` gives the version, `?` the stats JSON, `#` the dashboard JSON. `t/T/r/R` are refused. |
| SLCAN over TCP | port **3333** on either network. Same commands, read-only, and it can't change the bitrate. |
| Dashboard push | on port 3333, send `#1\r` and the board sends `#<same JSON as /api/state>\r` whenever a value changes (at most every 50 ms) and at least once a second; `#0\r` stops it. Up to 4 TCP clients. The iOS app uses this from firmware 1.6. |
| OBD bridge (1.7+) | off by default. When on, the board connects over classic Bluetooth to an ELM327 adapter (e.g. Vgate iCar2, PIN 1234) and relays it on TCP **35000**, like a Wi-Fi ELM327, one client at a time (a new one replaces the old). `GET /api/obd` shows state and scan results; `POST /api/obd` (admin) takes `on=0|1`, `mac=`, `name=`, `pin=`, `scan=1`. Requests for services 04, 08, 10, 11, 14, 27, 28, 2E, 2F, 31, 34-37, 3B, 3D and 85 are answered `BLOCKED` while the car moves. The CAN controller stays listen-only. |
| Dashboard | `http://192.168.4.1/` (board hotspot **CorollaCAN** / `corolla2021`), or `http://corollacan.local/` on your Wi-Fi |
| JSON | `/api/state` (dashboard data), `/api/stats` (CAN, serial, TCP and Wi-Fi counters) |
| Setup | `/setup`, admin login: two Wi-Fi networks (phone hotspot and home), admin password |
| Firmware update | `curl -u admin:PASS -F firmware=@firmware.bin http://corollacan.local/update` |
| Back to the previous firmware | `curl -u admin:PASS -X POST http://corollacan.local/rollback` |
| Settings as JSON (iOS app) | `GET /api/config` (no passwords) and `POST /api/config` with form fields `ssid`/`pass`, `ssid2`/`pass2`, `admin`, `led`, `ap` (`always`/`auto`/`off`). Only the fields sent change. Admin login. |
| Restart | `curl -u admin:PASS -X POST http://corollacan.local/api/reboot` |
| Status LED on/off | `/setup` checkbox, or `curl -X POST "http://corollacan.local/api/led?on=0"` (`on=1` back on, GET reads it). Saved across reboots, no login needed. |
| Board hotspot | `always` (default), `off` (no hotspot at all, not even at power-up; only accepted while the board is on Wi-Fi), or `auto`: off while the board is on one of your Wi-Fi networks for 30 s and nobody is on the hotspot; back after 30 s without Wi-Fi, and always for the first 60 s after power-up. Set on `/setup`, `POST /api/config ap=auto|off`, or `!ap=auto` / `!ap=off` over USB. Switching to auto or off over the hotspot must be confirmed within 2 min by a logged-in request over Wi-Fi (`POST /api/ap/confirm` at the board's Wi-Fi IP), else it goes back to always. Recovery: hold BOOT 5 s (LED blinks white 3 times) or send `!ap=always` over USB; `!ap` reports the state. |
| LiteDash local bridge (on the head unit) | `127.0.0.1:35001`, the same SLCAN lines LiteDash gets over USB (read-only) |

The admin password is `corolla2021` until you change it on `/setup`.

`/update` and `/rollback` are refused while the car is moving. "Parked" means the speed is 0, or
no speed frame for 5 s. A partial or corrupt upload is rejected and the old firmware keeps running.
There is no automatic rollback if a new firmware boots but misbehaves. Use `/rollback` for that,
or USB flashing as the last resort.

The built image is `.pio\build\tcan485\firmware.bin`. `/api/stats` shows the running slot (`partition`),
its build time (`build`) and what `/rollback` would boot (`fw_other`).

### Flash layout (1.6.1)

Up to 1.6 the board used the framework's `default.csv`: two 1.25 MB app slots. Firmware 1.7 adds
classic Bluetooth and is about 1.6 MB, so from 1.6.1 the board uses `min_spiffs.csv`: two 1.9 MB
slots, with nvs, otadata, app0 (0x10000) and coredump at the same places. Settings are kept.

1.6.1 moves a board over by itself after an OTA update, before Wi-Fi and CAN start:

1. If it runs from app1, it copies itself to app0 block by block (each block read back), lets
   `esp_ota_set_boot_partition` check the copy, and reboots into app0. LED blue.
2. From app0 it rewrites the partition table at 0x8000 (one 4 KB sector, read back; up to 3
   tries, else the old table is written back) and reboots. LED purple.

Only a power cut during step 2's sector write (well under a second) would need a USB flash to fix.
An unknown table, odd slots or any read error leaves the board unchanged. `/api/stats` reports
`layout` (`big`, `default`, `unknown`), `slot_kb` and, if it did not move, `layout_note`.
The two tables are `data/part_old.bin` and `data/part_new.bin` (from `gen_esp32part.py`). The
migration was run in Espressif's QEMU from both slots, with the settings area checked unchanged.

Releases: bump `FW_VERSION` in `src/main.cpp` and push to `main`. CI publishes `fw-<version>` with
`firmware.bin` and `SHA256SUMS.txt`, which the iOS app downloads, checks and installs.

## Pins (LilyGO schematic)

| Function | Pin |
|---|---|
| CAN TX / RX | 27 / 26 |
| CAN_SE (SN65HVD231 Rs) | 23, LOW = high-speed mode |
| ME2107_EN (5 V transceiver supply) | 16, HIGH = on |
| WS2812 LED | 4 |

The LED is blue when there is no traffic, green when frames are arriving, and red when CAN isn't
running. It shows orange while booting. When switched off it stays dark, including at boot.

The board has a **fixed 120 Ω termination (RY2)** across CAN-H/CAN-L.
