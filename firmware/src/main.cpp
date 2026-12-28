// LilyGO T-CAN485: listen-only CAN tap for the 2021 Corolla.
//
// * CAN: ESP32 TWAI in TWAI_MODE_LISTEN_ONLY at 500 kbit/s. The controller never drives the
//   bus: it sends no frames, no ACK bits and no error frames. This file never calls
//   twai_transmit(); keep it that way (transmit belongs in a separate, explicit firmware).
// * USB (CH9102, 921600 baud): SLCAN / Lawicel text protocol. Send "O\r" or "L\r" to start the
//   frame stream, "C\r" to stop. Transmit commands (t/T/r/R) are refused with BELL.
// * Wi-Fi: its own access point "CorollaCAN" (http://192.168.4.1/) and, once set up on /setup,
//   also a client of your phone hotspot (http://corollacan.local/). Both serve:
//     /            the same dashboard page as tools/web_dash.py
//     /api/state   its JSON;  /api/stats  CAN, serial, Wi-Fi and TCP counters
//     /setup       hotspot name/password and the admin password (admin login)
//     /update      POST a firmware .bin (admin login, refused unless the car is parked)
//     /rollback    POST: boot the previous firmware (admin login, parked only)
//     /api/config  GET/POST the settings as JSON/form fields (admin login; used by the iOS app)
//     /api/led     GET, or POST ?on=0|1: status LED switch;  /api/reboot  POST (admin login)
//   TCP 35000: OBD bridge (off by default). The board connects to a classic-Bluetooth ELM327 adapter
//             (e.g. Vgate iCar2) and relays bytes both ways, like a Wi-Fi ELM327. Requests that
//             write or reset (04, 08, 10, 11, 14, 27, 28, 2E, 2F, 31, 34-37, 3B, 3D, 85) are refused
//             while the car moves. The CAN controller itself stays listen-only.
//     /api/obd     GET status and scan results; POST on=0|1, mac=, name=, pin=, scan=1 (admin login)
//   Flash layout: 1.6.1 moves a board from default.csv (two 1.25 MB app slots) to min_spiffs.csv
//             (two 1.9 MB slots) by itself, so 1.7+ (Bluetooth) fits and still updates over Wi-Fi.
//   TCP 3333: the same SLCAN protocol as USB (read-only: t/T/r/R refused, no bitrate change).
//             Non-standard "#1\r": the board then pushes "#<dashboard JSON>\r" whenever a value
//             changes (at most every 50 ms) and at least once a second; "#0\r" stops it.
//
// Pins from LilyGO's pin_config.h and schematic (T-CAN485, arduino-esp32-libs_v3.0.1):
//   CAN TX 27, CAN RX 26, CAN_SE 23 (SN65HVD231 Rs: LOW = high-speed mode),
//   ME2107_EN 16 (5 V boost for the CAN/RS485 transceivers, HIGH = on), WS2812 LED 4.

#include <Arduino.h>
#include <memory>
#include <ArduinoJson.h>
#include <BluetoothSerial.h>
#include <ESPmDNS.h>
#include <Preferences.h>
#include <Update.h>
#include <WebServer.h>
#include <WiFi.h>

#include "driver/twai.h"
#include "esp_coexist.h"
#include "esp_flash.h"
#include "esp_ota_ops.h"
#include "esp_partition.h"
#include "freertos/ringbuf.h"

// ---- settings ------------------------------------------------------------------------------
static const char *AP_SSID = "CorollaCAN";
static const char *AP_PASS = "corolla2021";       // WPA2, at least 8 characters
static const char *ADMIN_USER = "admin";
static const char *ADMIN_DEFAULT = "corolla2021";  // until changed on /setup
static const char *HOSTNAME = "corollacan";        // corollacan.local
static const uint16_t TCP_PORT = 3333;
static const int TCP_MAX = 4;
static const uint32_t SERIAL_BAUD = 921600;
static const char *FW_VERSION = "tcan485-lo 1.8.2";

static Preferences PREFS;  // NVS namespace "cfg": sta_ssid, sta_pass, sta2_ssid, sta2_pass, admin, led, ap_mode (ap_auto: 1.4)
static void led_set(bool on);
static bool LED_ON = true;  // the status LED can be switched off (saved; /setup or POST /api/led?on=0)
static String STA_SSID, STA_PASS, STA2_SSID, STA2_PASS, ADMIN_PASS;
static int STA_TRY = 0;  // which saved network we are trying: 0 or 1

static const gpio_num_t PIN_CAN_TX = GPIO_NUM_27;
static const gpio_num_t PIN_CAN_RX = GPIO_NUM_26;
static const int PIN_CAN_SE = 23;
static const int PIN_BOOST_EN = 16;
static const int PIN_LED = 4;
static const int PIN_BOOT = 0;  // BOOT button: hold 5 s = hotspot back to "always on"

// ---- frame store for the dashboard ---------------------------------------------------------
struct Slot {
  uint16_t id;
  uint16_t stale_ms;  // same stale times as car_live.py STALE
  uint8_t d[8];
  uint8_t len;
  uint32_t t_ms;  // 0 = never seen
};

static Slot SLOTS[] = {
    {0x0B4, 1000}, {0x1C4, 1000}, {0x2C1, 1000}, {0x226, 1000}, {0x025, 1000}, {0x361, 1500},
    {0x1D0, 1000}, {0x3BC, 3000}, {0x620, 3000}, {0x610, 3000}, {0x2D8, 3000}, {0x622, 3000},
    {0x614, 3000}, {0x2F3, 3000}, {0x2F9, 3000}, {0x621, 3000}, {0x3B7, 3000}, {0x3BB, 3000},
    {0x611, 3000}, {0x380, 3000}, {0x3B0, 3000}, {0x3C3, 3000}, {0x63B, 3000},
};
static const int NSLOTS = sizeof(SLOTS) / sizeof(SLOTS[0]);
static portMUX_TYPE MUX = portMUX_INITIALIZER_UNLOCKED;

// lock events (port of locks_live.note_event), written by the CAN task
struct LockEvent {
  uint32_t t_ms;
  bool unlock;
  const char *source;
};
static LockEvent LAST_LOCK = {0, false, nullptr};
static uint8_t SEEN_LOCK[8];
static uint8_t SEEN_LOCK_LEN = 0;
static uint32_t SEEN_LOCK_T = 0;

// counters
static volatile uint32_t FRAMES = 0, SERIAL_DROPS = 0, NET_DROPS = 0;
static volatile bool SLCAN_OPEN = false, SLCAN_TS = false;
static volatile int NET_OPEN = 0;  // TCP clients with the stream open
static uint32_t FPS = 0;
static uint32_t BITRATE = 500000;
static RingbufHandle_t NET_RB = nullptr;  // SLCAN lines for the TCP clients
static const char *LAYOUT = "?";  // flash layout: "big" (min_spiffs), "default" or "unknown"
static String LAYOUT_NOTE;         // why the layout migration did not happen

// dashboard push ("#1" on TCP): loop() builds the JSON, net_task sends it
static volatile int NET_PUSH = 0;        // TCP clients that asked for it
static const size_t PUSH_MAX = 3072;
static char PUSH_BUF[PUSH_MAX];          // "#{...}\r", guarded by PUSH_LOCK
static size_t PUSH_LEN = 0;
static volatile uint32_t PUSH_SEQ = 0;   // bumped on every new PUSH_BUF
static SemaphoreHandle_t PUSH_LOCK = nullptr;

// ---- SLCAN output (CAN task) ---------------------------------------------------------------
static const char HEX_[] = "0123456789ABCDEF";

static int format_line(const twai_message_t &m, bool ts, char *buf) {
  int n = 0;
  bool ext = m.extd, rtr = m.rtr;
  buf[n++] = ext ? (rtr ? 'R' : 'T') : (rtr ? 'r' : 't');
  if (ext) {
    for (int s = 28; s >= 0; s -= 4) buf[n++] = HEX_[(m.identifier >> s) & 0xF];
  } else {
    for (int s = 8; s >= 0; s -= 4) buf[n++] = HEX_[(m.identifier >> s) & 0xF];
  }
  uint8_t len = m.data_length_code > 8 ? 8 : m.data_length_code;
  buf[n++] = HEX_[len];
  if (!rtr)
    for (int i = 0; i < len; i++) {
      buf[n++] = HEX_[m.data[i] >> 4];
      buf[n++] = HEX_[m.data[i] & 0xF];
    }
  if (ts) {
    uint16_t t = millis() % 60000;
    for (int s = 12; s >= 0; s -= 4) buf[n++] = HEX_[(t >> s) & 0xF];
  }
  buf[n++] = '\r';
  return n;
}

static void slcan_send(const twai_message_t &m) {
  char buf[40];
  // never block the CAN task on a slow reader: drop the line and count it
  if (SLCAN_OPEN) {
    int n = format_line(m, SLCAN_TS, buf);
    if (Serial.availableForWrite() >= n)
      Serial.write((const uint8_t *)buf, n);
    else
      SERIAL_DROPS++;
  }
  if (NET_OPEN > 0 && NET_RB) {
    int n = format_line(m, false, buf);
    if (xRingbufferSend(NET_RB, buf, n, 0) != pdTRUE) NET_DROPS++;
  }
}

static bool bitv(const uint8_t *d, uint8_t len, int byte, int b) { return len > byte && ((d[byte] >> b) & 1); }

static void note_lock_event(const uint8_t *d, uint8_t len, uint32_t t) {
  if (!bitv(d, len, 1, 7)) {
    SEEN_LOCK_LEN = 0;
    return;
  }
  if (len == SEEN_LOCK_LEN && memcmp(d, SEEN_LOCK, len) == 0 && t - SEEN_LOCK_T < 1500) return;
  memcpy(SEEN_LOCK, d, len);
  SEEN_LOCK_LEN = len;
  SEEN_LOCK_T = t;
  const char *src = (len > 2 && (d[2] & 0x7F) == 0x78) ? "auto-lock"
                    : bitv(d, len, 2, 4)                 ? "passenger button"
                                                         : "driver button";
  portENTER_CRITICAL(&MUX);
  LAST_LOCK = {t ? t : 1, (bool)bitv(d, len, 2, 7), src};
  portEXIT_CRITICAL(&MUX);
}

static void can_task(void *) {
  twai_message_t m;
  for (;;) {
    if (twai_receive(&m, pdMS_TO_TICKS(100)) != ESP_OK) continue;
    FRAMES++;
    uint32_t now = millis();
    if (!m.extd && !m.rtr) {
      for (int i = 0; i < NSLOTS; i++) {
        if (SLOTS[i].id != m.identifier) continue;
        uint8_t len = m.data_length_code > 8 ? 8 : m.data_length_code;
        portENTER_CRITICAL(&MUX);
        memcpy(SLOTS[i].d, m.data, len);
        SLOTS[i].len = len;
        SLOTS[i].t_ms = now ? now : 1;
        portEXIT_CRITICAL(&MUX);
        if (m.identifier == 0x621) note_lock_event(m.data, len, now);
        break;
      }
    }
    if (SLCAN_OPEN || NET_OPEN > 0) slcan_send(m);
  }
}

// Transceiver gating. The SN65HVD231 drives the bus from its D pin (our TX, GPIO27) whenever it is
// powered and Rs (CAN_SE) is LOW. Before the TWAI controller owns GPIO27 that pin is not held
// recessive, so the transceiver is kept in sleep (Rs HIGH) with TX driven HIGH until listen-only
// CAN runs, and put back to sleep before every restart and around a bitrate change.
static void can_quiet() {
  pinMode(PIN_CAN_SE, OUTPUT);
  digitalWrite(PIN_CAN_SE, HIGH);  // HVD231 sleep: driver off
  gpio_reset_pin(PIN_CAN_TX);
  pinMode(PIN_CAN_TX, OUTPUT);
  digitalWrite(PIN_CAN_TX, HIGH);  // recessive
}

static void can_live() {
  digitalWrite(PIN_CAN_SE, LOW);  // high-speed mode; the controller is listen-only
}

// every restart goes through here: quiet the transceiver first, then cut its 5 V
static void safe_restart() {
  twai_stop();
  twai_driver_uninstall();
  can_quiet();
  digitalWrite(PIN_BOOST_EN, LOW);
  delay(20);
  ESP.restart();
}

static bool can_start(uint32_t bitrate) {
  twai_general_config_t g = TWAI_GENERAL_CONFIG_DEFAULT(PIN_CAN_TX, PIN_CAN_RX, TWAI_MODE_LISTEN_ONLY);
  g.rx_queue_len = 512;
  g.tx_queue_len = 0;  // no transmit queue at all
  twai_timing_config_t t;
  switch (bitrate) {
    case 125000: t = TWAI_TIMING_CONFIG_125KBITS(); break;
    case 250000: t = TWAI_TIMING_CONFIG_250KBITS(); break;
    case 1000000: t = TWAI_TIMING_CONFIG_1MBITS(); break;
    default: t = TWAI_TIMING_CONFIG_500KBITS(); bitrate = 500000; break;
  }
  twai_filter_config_t f = TWAI_FILTER_CONFIG_ACCEPT_ALL();
  if (twai_driver_install(&g, &t, &f) != ESP_OK) return false;
  if (twai_start() != ESP_OK) return false;
  BITRATE = bitrate;
  can_live();
  return true;
}

static void can_restart(uint32_t bitrate) {
  twai_stop();
  twai_driver_uninstall();
  can_quiet();
  can_start(bitrate);
}

// ---- SLCAN commands (USB in loop, TCP in net_task) -----------------------------------------
static String build_stats();
static String build_state();

static bool ap_serial(const char *arg, Print &out);

static const uint32_t SLCAN_RATES[] = {10000, 20000, 50000, 100000, 125000, 250000, 500000, 800000, 1000000};

// One command line from one session. usb = the USB port (may change bitrate); TCP sessions are
// read-only observers and may only open/close their own stream.
static void slcan_command(const char *c, Print &out, bool usb, bool &open) {
  switch (c[0]) {
    case 'O':  // open; the controller is listen-only either way
    case 'L': open = true; out.print("\r"); break;
    case 'C': open = false; out.print("\r"); break;
    case 'S': {
      int i = c[1] - '0';
      uint32_t r = (i >= 0 && i <= 8) ? SLCAN_RATES[i] : 0;
      bool ok = r == 125000 || r == 250000 || r == 500000 || r == 1000000;
      if (ok && r == BITRATE) out.print("\r");  // already at that rate
      else if (!ok || !usb || open || NET_OPEN > 0) out.print("\a");
      else {
        can_restart(r);
        out.print("\r");
      }
      break;
    }
    case 'Z':
      if (usb) SLCAN_TS = c[1] == '1';
      out.print("\r");
      break;
    case 'V': out.print("V1013\r"); break;
    case 'v': out.printf("v%s\r", FW_VERSION); break;
    case 'N': out.print("NLG01\r"); break;
    case 'F': out.print("F00\r"); break;
    case 'M':
    case 'm':
    case 'X':
    case 'W': out.print("\r"); break;  // accepted and ignored (we always accept every ID)
    case '?': out.printf("%s\r", build_stats().c_str()); break;  // non-standard: counters as JSON
    case '#':  // non-standard: dashboard JSON once ("#1"/"#0" push is TCP only, see net_task)
      if (c[1]) out.print("\a");
      else out.printf("%s\r", build_state().c_str());
      break;
    case '!':  // non-standard, USB only: "!ap" status, "!ap=always|auto|off", "!obd", "!obd=off|on"
      if (usb && ap_serial(c + 1, out)) break;
      out.print("\a");
      break;
    case 't': case 'T': case 'r': case 'R':  // transmit: refused, this firmware is listen-only
    default: out.print("\a"); break;
  }
}

struct LineIn {
  char buf[32];
  int n = 0;
  // feed one char; returns true when buf holds a complete command line
  bool feed(char ch) {
    if (ch == '\r' || ch == '\n') {
      bool full = n > 0;
      buf[n] = 0;
      n = 0;
      return full;
    }
    if (n < (int)sizeof(buf) - 1) buf[n++] = ch;
    return false;
  }
};

static void poll_serial() {
  static LineIn in;
  bool open = SLCAN_OPEN;
  while (Serial.available())
    if (in.feed(Serial.read())) {
      slcan_command(in.buf, Serial, true, open);
      SLCAN_OPEN = open;
    }
}

// ---- TCP SLCAN server (net_task, core 0) ---------------------------------------------------
static WiFiServer TCP(TCP_PORT);

struct NetSession {
  WiFiClient c;
  LineIn in;
  bool open = false;
  bool push = false;
  uint32_t sent = 0;  // last PUSH_SEQ sent to this client
};

static char PUSH_OUT[PUSH_MAX];  // net_task's copy of PUSH_BUF

// "#1" / "#0": start/stop the dashboard push for this client. Returns false for other lines.
static bool push_command(NetSession &s) {
  const char *c = s.in.buf;
  if (c[0] != '#' || (c[1] != '0' && c[1] != '1') || c[2]) return false;
  s.push = c[1] == '1';
  s.sent = PUSH_SEQ - 1;  // send the current state right away
  s.c.print("\r");
  return true;
}
static NetSession SESS[TCP_MAX];
static volatile int TCP_CLIENTS = 0;

static void net_task(void *) {
  TCP.begin();
  TCP.setNoDelay(true);
  for (;;) {
    // new clients
    if (TCP.hasClient()) {
      WiFiClient nc = TCP.available();
      int slot = -1;
      for (int i = 0; i < TCP_MAX; i++)
        if (!SESS[i].c.connected()) { slot = i; break; }
      if (slot < 0) {
        nc.print("busy\r");
        nc.stop();
      } else {
        SESS[slot].c = nc;
        SESS[slot].c.setNoDelay(true);
        SESS[slot].open = false;
        SESS[slot].push = false;
        SESS[slot].in.n = 0;
      }
    }
    // commands
    int clients = 0, open = 0, push = 0;
    for (auto &s : SESS) {
      if (!s.c.connected()) {
        s.open = false;
        s.push = false;
        continue;
      }
      clients++;
      while (s.c.available())
        if (s.in.feed(s.c.read()) && !push_command(s)) slcan_command(s.in.buf, s.c, false, s.open);
      if (s.open) open++;
      if (s.push) push++;
    }
    TCP_CLIENTS = clients;
    NET_OPEN = open;
    NET_PUSH = push;
    // dashboard push: the newest state to every client that has not had it yet
    if (push > 0) {
      uint32_t seq = PUSH_SEQ;
      size_t n = 0;
      bool copied = false;
      for (auto &s : SESS) {
        if (!s.push || s.sent == seq || !s.c.connected()) continue;
        if (!copied) {
          xSemaphoreTake(PUSH_LOCK, portMAX_DELAY);
          seq = PUSH_SEQ;
          n = PUSH_LEN;
          memcpy(PUSH_OUT, PUSH_BUF, n);
          xSemaphoreGive(PUSH_LOCK);
          copied = true;
        }
        if (n) s.c.write((const uint8_t *)PUSH_OUT, n);
        s.sent = seq;
      }
    }
    // stream: everything queued goes to every open client
    if (open > 0) {
      size_t n = 0;
      void *item = xRingbufferReceiveUpTo(NET_RB, &n, pdMS_TO_TICKS(10), 4096);
      if (item) {
        for (auto &s : SESS)
          if (s.open && s.c.connected()) s.c.write((const uint8_t *)item, n);
        vRingbufferReturnItem(NET_RB, item);
      }
    } else {
      // nobody listening: drop whatever is left so a new client starts fresh
      size_t n = 0;
      void *item = xRingbufferReceiveUpTo(NET_RB, &n, 0, 32768);
      if (item) vRingbufferReturnItem(NET_RB, item);
      vTaskDelay(pdMS_TO_TICKS(10));
    }
  }
}

// ---- dashboard JSON (port of web_dash.snapshot) --------------------------------------------
struct F {
  uint8_t d[8];
  uint8_t len;
  uint32_t t;
  bool ok;
  uint8_t operator[](int i) const { return i < len ? d[i] : 0; }
  bool b(int byte, int bt) const { return bitv(d, len, byte, bt); }
};

static F get(uint16_t id, uint32_t now) {
  F f = {};
  for (int i = 0; i < NSLOTS; i++) {
    if (SLOTS[i].id != id) continue;
    portENTER_CRITICAL(&MUX);
    memcpy(f.d, SLOTS[i].d, 8);
    f.len = SLOTS[i].len;
    f.t = SLOTS[i].t_ms;
    portEXIT_CRITICAL(&MUX);
    f.ok = f.t && f.len && now - f.t <= SLOTS[i].stale_ms;
    break;
  }
  return f;
}

// Big-endian DBC signal (@0): start = MSB bit number, as in the .dbc file (car_live.motorola)
static bool motorola(const F &f, int start, int length, bool sgn, long &out) {
  uint32_t v = 0;
  int pos = start;
  for (int k = 0; k < length; k++) {
    int byte = pos / 8, b = pos % 8;
    if (byte >= f.len) return false;
    v = (v << 1) | ((f.d[byte] >> b) & 1);
    pos = b == 0 ? pos + 15 : pos - 1;
  }
  long r = (long)v;
  if (sgn && length < 32 && (v >> (length - 1))) r -= (1L << length);
  out = r;
  return true;
}

static double round1(double x) { return round(x * 10.0) / 10.0; }

static String build_state() {
  uint32_t now = millis();
  JsonDocument s;
  s["ok"] = true;
  char src[64];
  snprintf(src, sizeof(src), "live LilyGO T-CAN485 %luk listen-only", (unsigned long)(BITRATE / 1000));
  s["source"] = src;
  s["t"] = round(now / 10.0) / 100.0;
  long v;

  F spd = get(0x0B4, now), rpm = get(0x1C4, now), gas = get(0x2C1, now), brk = get(0x226, now),
    st = get(0x025, now), ect = get(0x3BB, now), odo = get(0x611, now), ig = get(0x63B, now);
  JsonObject dr = s["drive"].to<JsonObject>();
  if (spd.ok && motorola(spd, 47, 16, false, v)) dr["speed"] = round1(v * 0.01); else dr["speed"] = nullptr;
  if (rpm.ok && motorola(rpm, 7, 16, true, v)) dr["rpm"] = (long)round(v * 0.78125); else dr["rpm"] = nullptr;
  if (ect.ok && ect.len > 2) dr["coolant"] = round1(ect[2] * 0.5 - 1.0); else dr["coolant"] = nullptr;
  if (odo.ok && odo.len >= 8 && motorola(odo, 39, 32, false, v)) dr["odometer"] = (uint32_t)v; else dr["odometer"] = nullptr;
  if (ig.ok && ig.len >= 8 && motorola(ig, 55, 16, false, v)) dr["ig_on_s"] = round1(v * 0.1); else dr["ig_on_s"] = nullptr;
  if (gas.ok && motorola(gas, 55, 8, false, v)) dr["gas"] = v * 0.5; else dr["gas"] = nullptr;
  if (brk.ok) dr["brake"] = brk.b(4, 5); else dr["brake"] = nullptr;
  if (brk.ok && brk.len >= 2) dr["brake_pressure"] = ((brk[0] & 0x0F) << 8) | brk[1]; else dr["brake_pressure"] = nullptr;
  if (st.ok && motorola(st, 3, 12, true, v)) dr["steer"] = v * 1.5; else dr["steer"] = nullptr;  // + = left

  F clu = get(0x361, now);
  if (clu.ok) {
    JsonObject c = s["cruise"].to<JsonObject>();
    c["main"] = clu.b(0, 2);
    c["engaged"] = clu.b(0, 1);
    if (clu.len > 5 && clu[5]) c["set_speed"] = clu[5]; else c["set_speed"] = nullptr;
    JsonArray btn = c["buttons"].to<JsonArray>();
    if (clu.b(0, 5)) btn.add("+RES");
    if (clu.b(0, 4)) btn.add("-SET");
    if (clu.b(0, 3)) btn.add("CANCEL");
  } else {
    s["cruise"] = nullptr;
  }

  F esp = get(0x3B7, now);
  if (esp.ok) {
    s["esp"]["trc_off"] = esp.b(1, 5);
    s["esp"]["vsc_off"] = esp.b(1, 4);
  } else {
    s["esp"] = nullptr;
  }

  F g1d0 = get(0x1D0, now), g3bc = get(0x3BC, now), body = get(0x620, now);
  long mode;
  if (g3bc.ok && motorola(g3bc, 13, 6, false, mode) && mode == 2) {
    s["gear"]["pos"] = "M";
    long step;
    if (motorola(g3bc, 39, 4, false, step) && step) s["gear"]["step"] = step; else s["gear"]["step"] = nullptr;
  } else if (g1d0.ok) {
    const char *p = nullptr;
    if (g1d0.len > 2) switch (g1d0[2]) {
        case 0x09: p = "P"; break;
        case 0x02: p = "R"; break;
        case 0x0C: p = "N"; break;
        case 0x10: p = "D"; break;
      }
    if (p) s["gear"]["pos"] = p; else s["gear"]["pos"] = nullptr;
    s["gear"]["step"] = nullptr;
  } else {
    s["gear"] = nullptr;
  }
  if (body.ok) s["handbrake"] = body.b(7, 4); else s["handbrake"] = nullptr;

  F sw = get(0x2D8, now), lamps = get(0x622, now), bl = get(0x614, now);
  JsonObject li = s["lights"].to<JsonObject>();
  const char *swn = nullptr;
  if (sw.ok && sw.len > 1) switch (sw[1]) {
      case 0x01: swn = "OFF"; break;
      case 0x08: swn = "PARKING"; break;
      case 0x10: swn = "HEADLIGHTS"; break;
    }
  if (swn) li["switch"] = swn; else li["switch"] = nullptr;
  if (sw.ok && sw.b(2, 4)) li["stalk"] = "HIGH";
  else if (sw.ok && sw.b(2, 5)) li["stalk"] = "FLASH";
  else li["stalk"] = nullptr;
  if (lamps.ok) {
    li["tail"] = lamps.b(2, 3);
    li["parking"] = lamps.b(3, 4);
    li["low"] = lamps.b(3, 5);
    li["high"] = lamps.b(3, 6);
    li["fog_front"] = lamps.b(3, 3);
    li["fog_rear"] = lamps.b(3, 2);
  } else {
    for (const char *k : {"tail", "parking", "low", "high", "fog_front", "fog_rear"}) li[k] = nullptr;
  }
  if (bl.ok) {
    int turn = bl.len > 3 ? (bl[3] >> 4) & 3 : -1;
    li["turn"] = turn == 1 ? "left" : turn == 2 ? "right" : "none";  // stalk position, not the flash
    li["hazard"] = bl.b(3, 3);
  } else {
    li["turn"] = nullptr;
    li["hazard"] = nullptr;
  }
  if (body.ok) li["dimmed"] = body.b(4, 6); else li["dimmed"] = nullptr;

  F ws = get(0x2F3, now), wm = get(0x2F9, now);
  JsonObject wi = s["wipers"].to<JsonObject>();
  const char *wsn = nullptr;
  if (ws.ok && ws.len > 2) switch (ws[2]) {
      case 0x01: wsn = "OFF"; break;
      case 0x20: wsn = "LOW"; break;
      case 0x02: wsn = "MED"; break;
      case 0x04: wsn = "HIGH"; break;
      case 0x10: wsn = "SINGLE"; break;
    }
  if (wsn) wi["stalk"] = wsn; else wi["stalk"] = nullptr;
  if (ws.ok) wi["washer"] = ws.b(1, 3); else wi["washer"] = nullptr;
  if (wm.ok) {
    wi["motor"] = (wm[0] >> 5) & 3;
    wi["pump"] = wm.b(0, 4);
  } else {
    wi["motor"] = nullptr;
    wi["pump"] = nullptr;
  }

  if (body.ok) {
    JsonObject d = s["doors"].to<JsonObject>();
    d["fl"] = body.b(5, 5);
    d["fr"] = body.b(5, 4);
    d["rl"] = body.b(5, 2);
    d["rr"] = body.b(5, 3);
    d["trunk"] = body.b(5, 0);
  } else {
    s["doors"] = nullptr;
  }

  F ev = get(0x621, now);
  LockEvent le;
  portENTER_CRITICAL(&MUX);
  le = LAST_LOCK;
  portEXIT_CRITICAL(&MUX);
  if (le.t_ms) {
    s["locks"]["state"] = le.unlock ? "unlocked" : "locked";
    s["locks"]["source"] = le.source;
    s["locks"]["ago"] = (now - le.t_ms) / 1000;
  } else if (ev.ok) {
    s["locks"]["state"] = "unknown";
    s["locks"]["source"] = nullptr;
    s["locks"]["ago"] = nullptr;
  } else {
    s["locks"] = nullptr;
  }

  F pbelt = get(0x610, now);
  if (body.ok) s["belts"]["driver"] = !body.b(7, 6); else s["belts"]["driver"] = nullptr;
  if (pbelt.ok) s["belts"]["passenger"] = !pbelt.b(4, 3); else s["belts"]["passenger"] = nullptr;

  F ac = get(0x380, now), ac2 = get(0x3B0, now), defog = get(0x3C3, now);
  JsonObject cl = s["climate"].to<JsonObject>();
  if (ac2.ok && ac2.len > 3) cl["outside_temp"] = (int)ac2[3] - 48; else cl["outside_temp"] = nullptr;
  if (ac.ok) cl["ac"] = ac.b(0, 7);
  else if (ac2.ok) cl["ac"] = ac2.b(5, 3);
  else cl["ac"] = nullptr;
  if (ac.ok) cl["blower"] = ac.b(1, 7); else cl["blower"] = nullptr;
  if (defog.ok) cl["rear_demist"] = defog.b(0, 7); else cl["rear_demist"] = nullptr;

  String out;
  serializeJson(s, out);
  return out;
}

// loop(): rebuild the dashboard JSON every 50 ms while someone wants the push; publish it when
// anything but the "t" clock changed, or once a second as a heartbeat.
static void state_push() {
  static uint32_t last_build = 0, last_pub = 0;
  static String prev;
  if (NET_PUSH <= 0) {
    prev = "";
    return;
  }
  uint32_t now = millis();
  if (now - last_build < 50) return;
  last_build = now;
  String js = build_state();
  // compare without the "t" value, which changes every time
  String key = js;
  int a = key.indexOf(",\"t\":");
  if (a >= 0) {
    int b = key.indexOf(',', a + 5);
    key.remove(a, (b < 0 ? key.length() : b) - a);
  }
  if (key == prev && now - last_pub < 1000) return;
  if (js.length() + 2 > PUSH_MAX) return;  // cannot happen with today's fields
  prev = key;
  last_pub = now;
  xSemaphoreTake(PUSH_LOCK, portMAX_DELAY);
  PUSH_BUF[0] = '#';
  memcpy(PUSH_BUF + 1, js.c_str(), js.length());
  PUSH_BUF[js.length() + 1] = '\r';
  PUSH_LEN = js.length() + 2;
  PUSH_SEQ = PUSH_SEQ + 1;
  xSemaphoreGive(PUSH_LOCK);
}

static void ap_stats(JsonObject o);
static const char *obd_state_str();

static String build_stats() {
  twai_status_info_t st = {};
  twai_get_status_info(&st);
  JsonDocument s;
  s["fw"] = FW_VERSION;
  {
    const esp_partition_t *run = esp_ota_get_running_partition();
    s["layout"] = LAYOUT;
    if (LAYOUT_NOTE.length()) s["layout_note"] = LAYOUT_NOTE;
    if (run) s["slot_kb"] = run->size / 1024;
  }
  s["uptime_s"] = millis() / 1000;
  s["bitrate"] = BITRATE;
  s["mode"] = "listen-only";
  s["state"] = st.state == TWAI_STATE_RUNNING ? "running" : st.state == TWAI_STATE_BUS_OFF ? "bus-off" : "stopped";
  s["frames"] = FRAMES;
  s["fps"] = FPS;
  s["rx_queued"] = st.msgs_to_rx;
  s["rx_missed"] = st.rx_missed_count;
  s["rx_overrun"] = st.rx_overrun_count;
  s["bus_errors"] = st.bus_error_count;
  s["slcan_open"] = (bool)SLCAN_OPEN;
  s["serial_drops"] = SERIAL_DROPS;
  s["tcp_clients"] = TCP_CLIENTS;
  s["tcp_open"] = NET_OPEN;
  s["tcp_push"] = NET_PUSH;
  s["obd"] = obd_state_str();
  s["heap_free"] = ESP.getFreeHeap();
  s["heap_min"] = ESP.getMinFreeHeap();
  s["heap_block"] = ESP.getMaxAllocHeap();
  s["tcp_drops"] = NET_DROPS;
  s["ap_clients"] = WiFi.softAPgetStationNum();
  ap_stats(s["ap"].to<JsonObject>());
  JsonObject sta = s["wifi_client"].to<JsonObject>();
  sta["connected"] = WiFi.isConnected();
  if (WiFi.isConnected()) {
    sta["ssid"] = WiFi.SSID();
    sta["ip"] = WiFi.localIP().toString();
    sta["rssi"] = WiFi.RSSI();
  }
  const esp_partition_t *run = esp_ota_get_running_partition();
  s["partition"] = run ? run->label : "?";
  s["led"] = LED_ON;
  s["build"] = __DATE__ " " __TIME__;
  s["mac"] = WiFi.macAddress();
  s["ap_ip"] = WiFi.softAPIP().toString();
  s["admin_default"] = ADMIN_PASS == ADMIN_DEFAULT;
  // the other OTA slot: what /rollback would boot (null if it holds no valid firmware)
  const esp_partition_t *other = esp_ota_get_next_update_partition(nullptr);
  esp_app_desc_t od;
  if (other && esp_ota_get_partition_description(other, &od) == ESP_OK) {
    JsonObject o = s["fw_other"].to<JsonObject>();
    o["partition"] = other->label;
    o["built"] = String(od.date) + " " + od.time;
  } else {
    s["fw_other"] = nullptr;
  }
  String out;
  serializeJson(s, out);
  return out;
}

// ---- web -----------------------------------------------------------------------------------
extern const char DASH_START[] asm("_binary_data_dashboard_html_start");
extern const char DASH_END[] asm("_binary_data_dashboard_html_end");
static WebServer web(80);

static void send_json(const String &body) {
  web.sendHeader("Cache-Control", "no-store");
  web.sendHeader("Access-Control-Allow-Origin", "*");
  web.send(200, "application/json", body);
}

static void ap_confirm_if_via_sta();

static bool admin() {
  if (web.authenticate(ADMIN_USER, ADMIN_PASS.c_str())) {
    ap_confirm_if_via_sta();
    return true;
  }
  web.requestAuthentication(BASIC_AUTH, "CorollaCAN admin");
  return false;
}

// Parked = speed 0 on the bus, or no speed frame for 5 s (car off / not connected).
static bool parked(String &why) {
  uint32_t now = millis();
  F spd = get(0x0B4, now);
  long v;
  if (spd.t && now - spd.t < 5000 && motorola(spd, 47, 16, false, v) && v > 0) {
    why = "car is moving (" + String(v * 0.01, 1) + " km/h): park first";
    return false;
  }
  return true;
}

static String html_escape(const String &s) {
  String o;
  for (char c : s) {
    if (c == '&') o += "&amp;";
    else if (c == '<') o += "&lt;";
    else if (c == '>') o += "&gt;";
    else if (c == '"') o += "&quot;";
    else o += c;
  }
  return o;
}

static uint32_t STA_SINCE = 0;  // when the current attempt started

static void sta_begin(int which) {
  const String &ssid = which ? STA2_SSID : STA_SSID;
  const String &pass = which ? STA2_PASS : STA_PASS;
  STA_TRY = which;
  STA_SINCE = millis();
  WiFi.disconnect(false, false);
  if (ssid.length()) WiFi.begin(ssid.c_str(), pass.c_str());
}

static void sta_connect() { sta_begin(STA_SSID.length() ? 0 : 1); }

// loop(): not connected for 20 s -> try the other saved network (phone hotspot <-> home Wi-Fi)
static void sta_watch() {
  if (WiFi.isConnected()) {
    STA_SINCE = millis();
    return;
  }
  if (millis() - STA_SINCE < 20000) return;
  bool has0 = STA_SSID.length(), has1 = STA2_SSID.length();
  if (!has0 && !has1) return;
  sta_begin(has0 && has1 ? 1 - STA_TRY : (has0 ? 0 : 1));
}

// ---- board hotspot (AP): "always" on, "auto" = off while the board is on your Wi-Fi, or "off" --
// Auto's lock-out guards: AP on for the first 60 s after every boot, back after 30 s without a
// Wi-Fi connection, and on while any device is connected to it. Off has none of those: it never
// comes on by itself, so it is only accepted while the board is on Wi-Fi.
// Switching to auto or off must be confirmed within 2 min by a logged-in request that arrives
// over the Wi-Fi network (proving the board is reachable without its hotspot), else it goes back
// to always on. Recovery without Wi-Fi: hold BOOT 5 s, or send "!ap=always" on USB.
static const uint32_t AP_BOOT_GRACE = 60000, AP_OFF_AFTER = 30000, AP_BACK_AFTER = 30000, AP_CONFIRM = 120000;
enum ApMode : uint8_t { AP_ALWAYS = 0, AP_AUTO = 1, AP_OFF = 2 };
static uint8_t AP_MODE = AP_ALWAYS;  // saved setting
static bool AP_UP = true;      // hotspot running right now
static uint32_t AP_PENDING = 0;  // millis() when auto was chosen and is not confirmed yet (0 = none)
static uint32_t STA_UP_SINCE = 0, STA_DOWN_SINCE = 0;

static void ap_up(bool on) {
  if (on == AP_UP) return;
  AP_UP = on;
  if (on) WiFi.softAP(AP_SSID, AP_PASS, 6, 0, 4);  // back to AP+STA
  else WiFi.softAPdisconnect(true);               // STA only
}

static const char *ap_mode_name(uint8_t m) { return m == AP_AUTO ? "auto" : m == AP_OFF ? "off" : "always"; }

// "always" | "auto" | "off" -> mode; -1 if not one of them
static int ap_mode_parse(const String &s) {
  return s == "always" ? AP_ALWAYS : s == "auto" ? AP_AUTO : s == "off" ? AP_OFF : -1;
}

static void ap_set_mode(uint8_t m, bool confirm_needed) {
  AP_MODE = m;
  AP_PENDING = m != AP_ALWAYS && confirm_needed ? (millis() ? millis() : 1) : 0;
  PREFS.putUChar("ap_mode", m);
  if (m == AP_ALWAYS) ap_up(true);
}

// true if the current web request came in over the Wi-Fi client link (not the hotspot)
static bool via_sta() {
  return WiFi.isConnected() && web.client().localIP() == WiFi.localIP();
}

static void ap_confirm_if_via_sta() {
  if (AP_PENDING && via_sta()) AP_PENDING = 0;
}

static void ap_watch() {
  uint32_t now = millis();
  bool conn = WiFi.isConnected();
  if (conn) {
    if (!STA_UP_SINCE) STA_UP_SINCE = now ? now : 1;
    STA_DOWN_SINCE = 0;
  } else {
    if (!STA_DOWN_SINCE) STA_DOWN_SINCE = now ? now : 1;
    STA_UP_SINCE = 0;
  }
  if (AP_PENDING && now - AP_PENDING > AP_CONFIRM) ap_set_mode(AP_ALWAYS, false);  // never confirmed: undo
  bool want = true;
  if (AP_MODE == AP_OFF && !AP_PENDING) want = false;
  else if (AP_MODE == AP_AUTO && !AP_PENDING && now > AP_BOOT_GRACE) {
    if (AP_UP) want = !(conn && now - STA_UP_SINCE >= AP_OFF_AFTER && WiFi.softAPgetStationNum() == 0);
    else want = !conn && now - STA_DOWN_SINCE >= AP_BACK_AFTER;
  }
  ap_up(want);
}

static void boot_button_watch() {
  static uint32_t down_since = 0;
  if (digitalRead(PIN_BOOT) != LOW) {
    down_since = 0;
    return;
  }
  uint32_t now = millis();
  if (!down_since) down_since = now ? now : 1;
  if (now - down_since < 5000 || down_since == 1) return;
  down_since = 1;  // fire once per press
  ap_set_mode(AP_ALWAYS, false);
  for (int i = 0; i < 3; i++) {  // white blinks, even with the LED switched off
    neopixelWrite(PIN_LED, 20, 20, 20);
    delay(150);
    neopixelWrite(PIN_LED, 0, 0, 0);
    delay(150);
  }
}

static void ap_stats(JsonObject o) {
  o["mode"] = ap_mode_name(AP_MODE);
  o["on"] = AP_UP;
  if (AP_PENDING) o["confirm_s"] = (AP_CONFIRM - (millis() - AP_PENDING)) / 1000;
  else o["confirm_s"] = nullptr;
  o["via_sta"] = false;  // filled per request by /api/stats
}

static bool obd_serial(const String &a, Print &out);

static bool ap_serial(const char *arg, Print &out) {
  String a(arg);
  if (a.startsWith("obd")) return obd_serial(a, out);
  if (a.startsWith("ap=")) {
    int m = ap_mode_parse(a.substring(3));
    if (m < 0) return false;
    ap_set_mode(m, false);  // set by cable: no Wi-Fi confirm needed
  } else if (a != "ap") {
    return false;
  }
  out.printf("ap mode=%s on=%d\r", ap_mode_name(AP_MODE), AP_UP ? 1 : 0);
  return true;
}

static void page_setup() {
  if (!admin()) return;
  String msg;
  if (web.method() == HTTP_POST) {
    String ssid = web.arg("ssid"), pass = web.arg("pass"), ssid2 = web.arg("ssid2"), pass2 = web.arg("pass2"),
           np = web.arg("admin");
    if (np.length() && np.length() < 8) {
      msg = "Admin password must be at least 8 characters. Nothing saved.";
    } else {
      // an empty password field keeps the saved one, unless the network name changed
      if (!(ssid == STA_SSID && pass.isEmpty())) STA_PASS = pass;
      if (!(ssid2 == STA2_SSID && pass2.isEmpty())) STA2_PASS = pass2;
      STA_SSID = ssid;
      STA2_SSID = ssid2;
      PREFS.putString("sta_ssid", STA_SSID);
      PREFS.putString("sta_pass", STA_PASS);
      PREFS.putString("sta2_ssid", STA2_SSID);
      PREFS.putString("sta2_pass", STA2_PASS);
      if (np.length()) {
        ADMIN_PASS = np;
        PREFS.putString("admin", ADMIN_PASS);
      }
      led_set(web.hasArg("led"));
      int m = ap_mode_parse(web.arg("ap"));
      String apmsg;
      if (m == AP_OFF && !WiFi.isConnected()) apmsg = " Hotspot NOT turned off: the board isn't on Wi-Fi.";
      else if (m >= 0 && m != AP_MODE) {
        bool sta = via_sta();
        ap_set_mode(m, !sta);
        if (m != AP_ALWAYS && !sta) apmsg = " Open this page over your Wi-Fi within 2 min to confirm the hotspot setting.";
      }
      sta_connect();
      msg = ((STA_SSID.length() || STA2_SSID.length()) ? String("Saved. Joining ...") : String("Saved. Wi-Fi client off.")) + apmsg;
    }
  }
  String p =
      "<!doctype html><meta name=viewport content='width=device-width'><title>CorollaCAN setup</title>"
      "<style>body{font:16px system-ui;margin:16px;max-width:420px;background:#111;color:#eee}"
      "input{width:100%;padding:8px;margin:4px 0 12px;box-sizing:border-box}button{padding:10px 18px}"
      "small{color:#999}</style><h2>CorollaCAN setup</h2>";
  if (msg.length()) p += "<p><b>" + msg + "</b></p>";
  p += "<p>Wi-Fi client: " + (WiFi.isConnected() ? "connected to " + html_escape(WiFi.SSID()) + ", " +
       WiFi.localIP().toString() + " (corollacan.local)" : String("not connected")) + "</p>";
  p += "<form method=post><label>Network 1: phone hotspot name<input name=ssid value=\"" + html_escape(STA_SSID) +
       "\"></label><label>Password <small>(empty = keep the saved one)</small>"
       "<input name=pass type=password></label><label>Network 2: home Wi-Fi name <small>(optional)</small>"
       "<input name=ssid2 value=\"" + html_escape(STA2_SSID) + "\"></label><label>Password <small>(empty = keep)"
       "</small><input name=pass2 type=password></label><label>New admin password <small>(optional, 8+ chars; "
       "used for this page and firmware updates)</small><input name=admin type=password></label>"
       "<label><input type=checkbox name=led style='width:auto'" + String(LED_ON ? " checked" : "") +
       "> Status LED on</label><br><br><label>Board hotspot<select name=ap style='width:100%;padding:8px;margin:4px 0 12px'>"
       "<option value=always" + String(AP_MODE == AP_ALWAYS ? " selected" : "") + ">Always on</option><option value=auto" +
       String(AP_MODE == AP_AUTO ? " selected" : "") + ">Auto: off while on your Wi-Fi</option><option value=off" +
       String(AP_MODE == AP_OFF ? " selected" : "") + ">Off</option></select></label>"
       "<small>Auto comes back after 30 s without Wi-Fi and for 60 s after every start. Off never comes back "
       "by itself. Hold BOOT 5 s to force it on.</small>"
       "<br><br><button>Save</button></form><p><small>" + String(FW_VERSION) + " &middot; " +
       html_escape(esp_ota_get_running_partition()->label) + "</small></p>";
  web.sendHeader("Cache-Control", "no-store");
  web.send(200, "text/html; charset=utf-8", p);
}

// OTA: curl -u admin:PASS -F firmware=@firmware.bin http://corollacan.local/update
static String OTA_ERROR;
static bool OTA_ALLOWED = false;

static void ota_upload() {
  HTTPUpload &u = web.upload();
  if (u.status == UPLOAD_FILE_START) {
    OTA_ERROR = "";
    OTA_ALLOWED = false;
    String why;
    if (!web.authenticate(ADMIN_USER, ADMIN_PASS.c_str())) OTA_ERROR = "401";
    else if (!parked(why)) OTA_ERROR = why;
    else if (!Update.begin(UPDATE_SIZE_UNKNOWN)) OTA_ERROR = String("begin failed: ") + Update.errorString();
    else OTA_ALLOWED = true;
  } else if (u.status == UPLOAD_FILE_WRITE && OTA_ALLOWED) {
    if (Update.write(u.buf, u.currentSize) != u.currentSize) {
      OTA_ERROR = String("write failed: ") + Update.errorString();
      Update.abort();
      OTA_ALLOWED = false;
    }
  } else if (u.status == UPLOAD_FILE_END && OTA_ALLOWED) {
    // end(true) checks the image; a bad or partial upload never becomes the boot firmware
    if (!Update.end(true)) OTA_ERROR = String("image rejected: ") + Update.errorString();
  } else if (u.status == UPLOAD_FILE_ABORTED) {
    if (OTA_ALLOWED) Update.abort();
    OTA_ERROR = "upload aborted";
  }
}

static void ota_done() {
  if (OTA_ERROR == "401") {
    web.requestAuthentication(BASIC_AUTH, "CorollaCAN admin");
    return;
  }
  if (OTA_ERROR.length()) {
    web.send(409, "text/plain", "update refused: " + OTA_ERROR + "\n");
    return;
  }
  if (!OTA_ALLOWED) {
    web.send(400, "text/plain", "no firmware file in the request (use -F firmware=@firmware.bin)\n");
    return;
  }
  web.send(200, "text/plain", "update OK, rebooting into the new firmware\n");
  delay(300);
  safe_restart();
}

static void rollback() {
  if (!admin()) return;
  String why;
  if (!parked(why)) {
    web.send(409, "text/plain", "rollback refused: " + why + "\n");
    return;
  }
  const esp_partition_t *other = esp_ota_get_next_update_partition(nullptr);
  esp_app_desc_t d;
  if (!other || esp_ota_get_partition_description(other, &d) != ESP_OK) {
    web.send(409, "text/plain", "no previous firmware in the other slot\n");
    return;
  }
  if (esp_ota_set_boot_partition(other) != ESP_OK) {
    web.send(500, "text/plain", "could not select the other slot\n");
    return;
  }
  web.send(200, "text/plain", String("rolling back to ") + other->label + " (built " + d.date + " " + d.time + "), rebooting\n");
  delay(300);
  safe_restart();
}

// GET /api/config: the settings without passwords.
static void api_config_get() {
  if (!admin()) return;
  JsonDocument d;
  d["ssid1"] = STA_SSID;
  d["ssid2"] = STA2_SSID;
  d["led"] = LED_ON;
  d["hostname"] = HOSTNAME;
  d["ap_ssid"] = AP_SSID;
  d["admin_default"] = ADMIN_PASS == ADMIN_DEFAULT;
  d["ap_mode"] = ap_mode_name(AP_MODE);
  String out;
  serializeJson(d, out);
  send_json(out);
}

static void json_reply(int code, bool ok, const String &msg) {
  JsonDocument d;
  d["ok"] = ok;
  d["message"] = msg;
  String out;
  serializeJson(d, out);
  web.sendHeader("Cache-Control", "no-store");
  web.send(code, "application/json", out);
}

// POST /api/config (form fields): only the fields sent change.
//   ssid/pass, ssid2/pass2: a network; empty or missing pass keeps the saved one unless the name changed
//   admin: new admin password (8+ chars);  led: 0|1
//   ap: always|auto (auto must then be confirmed over Wi-Fi within 2 min: see ap_watch)
static void api_config_post() {
  if (!admin()) return;
  if (web.hasArg("admin") && web.arg("admin").length() < 8) {
    json_reply(400, false, "Admin password must be at least 8 characters. Nothing saved.");
    return;
  }
  int ap_mode = web.hasArg("ap") ? ap_mode_parse(web.arg("ap")) : -2;
  if (ap_mode == -1) {
    json_reply(400, false, "ap must be always, auto or off. Nothing saved.");
    return;
  }
  if (ap_mode == AP_OFF && !WiFi.isConnected()) {
    json_reply(409, false, "The board isn't on any Wi-Fi network: turning its hotspot off would lock you out. Nothing saved.");
    return;
  }
  bool wifi = false;
  if (web.hasArg("ssid")) {
    String n = web.arg("ssid"), pw = web.arg("pass");
    if (pw.length()) STA_PASS = pw;
    else if (n != STA_SSID) STA_PASS = "";
    STA_SSID = n;
    wifi = true;
  }
  if (web.hasArg("ssid2")) {
    String n = web.arg("ssid2"), pw = web.arg("pass2");
    if (pw.length()) STA2_PASS = pw;
    else if (n != STA2_SSID) STA2_PASS = "";
    STA2_SSID = n;
    wifi = true;
  }
  if (wifi) {
    PREFS.putString("sta_ssid", STA_SSID);
    PREFS.putString("sta_pass", STA_PASS);
    PREFS.putString("sta2_ssid", STA2_SSID);
    PREFS.putString("sta2_pass", STA2_PASS);
  }
  if (web.hasArg("admin")) {
    ADMIN_PASS = web.arg("admin");
    PREFS.putString("admin", ADMIN_PASS);
  }
  if (web.hasArg("led")) led_set(web.arg("led") == "1");
  String note;
  if (ap_mode >= 0 && ap_mode != AP_MODE) {
    bool sta = via_sta();
    ap_set_mode(ap_mode, !sta);
    if (ap_mode != AP_ALWAYS)
      note = String(" Hotspot: ") + ap_mode_name(ap_mode) + (sta ? "." : ", confirm over Wi-Fi within 2 min or it stays on.");
  }
  json_reply(200, true, (wifi ? "Saved. Rejoining Wi-Fi." : "Saved.") + note);
  // reply first: rejoining can drop the connection this request came in on
  if (wifi) {
    delay(100);
    sta_connect();
  }
}

static void api_reboot() {
  if (!admin()) return;
  json_reply(200, true, "Rebooting.");
  delay(300);
  safe_restart();
}

// ---- OBD bridge: classic Bluetooth ELM327 <-> TCP 35000 ---------------------------------------
// obd_task (core 1) owns the Bluetooth stack and the TCP port; the web handlers only set fields
// under OBD_LOCK and raise flags. Bluetooth starts only while the bridge is switched on.
static const uint16_t OBD_PORT = 35000;
static BluetoothSerial BT;
static WiFiServer OBD_TCP(OBD_PORT);
static SemaphoreHandle_t OBD_LOCK = nullptr;
static bool OBD_ON = false;                // NVS obd_en (1.7.1-1.7.2 used obd_on; ignored)
static String OBD_MAC, OBD_NAME, OBD_PIN;  // NVS obd_mac, obd_name, obd_pin (default 1234)
static volatile bool OBD_SCAN_REQ = false, OBD_RECONNECT = false;
enum ObdState : uint8_t { OBD_OFF, OBD_STARTING, OBD_NO_ADAPTER, OBD_CONNECTING, OBD_CONNECTED, OBD_SCANNING };
static volatile uint8_t OBD_STATE = OBD_OFF;
static volatile bool OBD_HAS_CLIENT = false;
static volatile uint32_t OBD_TX = 0, OBD_RX = 0, OBD_BLOCKED = 0;
static volatile uint32_t OBD_HEAP_AFTER = 0;  // free heap right after Bluetooth started
static String OBD_ERROR;  // under OBD_LOCK
struct ObdFound {
  char mac[18];
  char name[32];
  int8_t rssi;
};
static const int OBD_FOUND_MAX = 12;
static ObdFound OBD_FOUND[OBD_FOUND_MAX];  // under OBD_LOCK
static int OBD_NFOUND = 0;
static uint32_t OBD_SCAN_T = 0;

// Guard: Bluetooth shares the radio and RAM with Wi-Fi. NVS obd_trial is set while Bluetooth is
// starting and cleared once it has run 60 s with Wi-Fi still working. A restart in between (crash)
// or Wi-Fi lost in that minute switches the bridge off, so the board can't end up unreachable.
static const uint32_t OBD_TRIAL_MS = 60000;
// RAM: classic-only Bluetooth (this build). Start it only with this much free
// heap, and stop it again if less than OBD_HEAP_FLOOR is left afterwards (Wi-Fi needs it).
static const uint32_t OBD_HEAP_NEED = 60000, OBD_HEAP_FLOOR = 32000, OBD_BLOCK_FLOOR = 10000;
static const uint32_t OBD_BOOT_WAIT_MS = 20000;  // let Wi-Fi come up first

static bool wifi_in_use() {
  return WiFi.status() == WL_CONNECTED || WiFi.softAPgetStationNum() > 0;
}

static void obd_disable(const char *why) {
  xSemaphoreTake(OBD_LOCK, portMAX_DELAY);
  OBD_ON = false;
  OBD_ERROR = why;
  xSemaphoreGive(OBD_LOCK);
  PREFS.putBool("obd_en", false);
  PREFS.putBool("obd_trial", false);
}

// USB: "!obd" status, "!obd=off", "!obd=on"
static bool obd_serial(const String &a, Print &out) {
  if (a == "obd=off") obd_disable("switched off over USB");
  else if (a == "obd=on") {
    xSemaphoreTake(OBD_LOCK, portMAX_DELAY);
    OBD_ON = true;
    OBD_ERROR = "";
    xSemaphoreGive(OBD_LOCK);
    PREFS.putBool("obd_en", true);
  } else if (a != "obd") return false;
  xSemaphoreTake(OBD_LOCK, portMAX_DELAY);
  String err = OBD_ERROR;
  xSemaphoreGive(OBD_LOCK);
  out.printf("obd on=%d state=%s heap=%u min=%u block=%u after_bt=%u err=%s\r", OBD_ON ? 1 : 0, obd_state_str(),
             (unsigned)ESP.getFreeHeap(), (unsigned)ESP.getMinFreeHeap(), (unsigned)ESP.getMaxAllocHeap(),
             (unsigned)OBD_HEAP_AFTER, err.c_str());
  return true;
}

static const char *obd_state_name(uint8_t s) {
  switch (s) {
    case OBD_STARTING: return "starting";
    case OBD_NO_ADAPTER: return "no_adapter";
    case OBD_CONNECTING: return "connecting";
    case OBD_CONNECTED: return "connected";
    case OBD_SCANNING: return "scanning";
    default: return "off";
  }
}

static void obd_error(const String &e) {
  xSemaphoreTake(OBD_LOCK, portMAX_DELAY);
  OBD_ERROR = e;
  xSemaphoreGive(OBD_LOCK);
}

// OBD/UDS services that change something in an ECU (clear codes, resets, sessions, writes,
// routines, downloads). Reads (01-0A except 04/08, 09, 19, 1A, 21, 22, 3E...) pass.
static bool obd_writes(const char *line) {
  char hex[4] = {0};
  int n = 0;
  for (const char *c = line; *c && n < 2; c++) {
    if (*c == ' ') continue;
    if (!isxdigit((unsigned char)*c)) return false;  // AT/ST commands and anything else
    hex[n++] = *c;
  }
  if (n < 2) return false;
  // the first byte must be followed only by hex: "ATZ" has non-hex after "A"
  for (const char *c = line; *c; c++)
    if (*c != ' ' && !isxdigit((unsigned char)*c)) return false;
  int sid = strtol(hex, nullptr, 16);
  switch (sid) {
    case 0x04: case 0x08: case 0x10: case 0x11: case 0x14: case 0x27: case 0x28: case 0x2E:
    case 0x2F: case 0x31: case 0x34: case 0x35: case 0x36: case 0x37: case 0x3B: case 0x3D:
    case 0x85:
      return true;
    default:
      return false;
  }
}

static void obd_task(void *) {
  OBD_TCP.begin();
  OBD_TCP.setNoDelay(true);
  WiFiClient client;
  bool bt_up = false;
  uint32_t last_try = 0;
  uint32_t trial_since = 0;  // Bluetooth start time while the guard is armed
  bool wifi_before = false;
  char line[96];
  int ln = 0;
  uint8_t buf[256];
  for (;;) {
    xSemaphoreTake(OBD_LOCK, portMAX_DELAY);
    bool on = OBD_ON;
    String mac = OBD_MAC, pin = OBD_PIN;
    xSemaphoreGive(OBD_LOCK);

    // TCP: one client; a new one replaces the old (an app reconnecting must not be locked out)
    if (OBD_TCP.hasClient()) {
      WiFiClient nc = OBD_TCP.available();
      if (client.connected()) client.stop();
      client = nc;
      client.setNoDelay(true);
      ln = 0;
    }
    if (!on) {
      if (client.connected()) client.stop();
      if (bt_up) {
        BT.disconnect();
        BT.end();
        bt_up = false;
      }
      OBD_STATE = OBD_OFF;
      OBD_HAS_CLIENT = false;
      vTaskDelay(pdMS_TO_TICKS(200));
      continue;
    }
    if (!bt_up) {
      OBD_STATE = OBD_STARTING;
      if (millis() < OBD_BOOT_WAIT_MS) {
        vTaskDelay(pdMS_TO_TICKS(200));
        continue;
      }
      wifi_before = wifi_in_use();
      if (ESP.getFreeHeap() < OBD_HEAP_NEED) {
        char why[96];
        snprintf(why, sizeof(why), "not enough free memory for Bluetooth (%u KB free, needs %u KB)",
                 (unsigned)(ESP.getFreeHeap() / 1024), (unsigned)(OBD_HEAP_NEED / 1024));
        obd_disable(why);
        continue;
      }
      PREFS.putBool("obd_trial", true);
      if (!BT.begin("BusTap", true, true)) {  // master, BLE off
        obd_disable("Bluetooth did not start");
        BT.end();
        continue;
      }
      esp_coex_preference_set(ESP_COEX_PREFER_WIFI);  // keep the board reachable
      { const char *pc = pin.length() ? pin.c_str() : "1234"; BT.setPin(pc, strlen(pc)); }
      bt_up = true;
      last_try = 0;
      trial_since = millis();
      OBD_HEAP_AFTER = ESP.getFreeHeap();
    }
    if (ESP.getFreeHeap() < OBD_HEAP_FLOOR || ESP.getMaxAllocHeap() < OBD_BLOCK_FLOOR) {
      char why[96];
      snprintf(why, sizeof(why), "switched off: only %u KB RAM left with Bluetooth on",
               (unsigned)(ESP.getFreeHeap() / 1024));
      obd_disable(why);  // the !on branch above stops Bluetooth and frees its memory
      continue;
    }
    if (trial_since && millis() - trial_since > OBD_TRIAL_MS) {
      trial_since = 0;
      if (wifi_before && !wifi_in_use()) {
        obd_disable("switched off: Wi-Fi dropped after Bluetooth started");
        continue;
      }
      PREFS.putBool("obd_trial", false);
    }
    if (OBD_SCAN_REQ) {
      OBD_STATE = OBD_SCANNING;
      if (BT.connected()) BT.disconnect();
      BTScanResults *r = BT.discover(8000);
      xSemaphoreTake(OBD_LOCK, portMAX_DELAY);
      OBD_NFOUND = 0;
      for (int i = 0; r && i < r->getCount() && OBD_NFOUND < OBD_FOUND_MAX; i++) {
        BTAdvertisedDevice *d = r->getDevice(i);
        ObdFound &f = OBD_FOUND[OBD_NFOUND++];
        snprintf(f.mac, sizeof(f.mac), "%s", d->getAddress().toString().c_str());
        snprintf(f.name, sizeof(f.name), "%s", d->haveName() ? d->getName().c_str() : "");
        f.rssi = d->haveRSSI() ? d->getRSSI() : 0;
      }
      OBD_SCAN_T = millis();
      xSemaphoreGive(OBD_LOCK);
      OBD_SCAN_REQ = false;
      last_try = 0;
    }
    if (OBD_RECONNECT) {
      OBD_RECONNECT = false;
      if (BT.connected()) BT.disconnect();
      { const char *pc = pin.length() ? pin.c_str() : "1234"; BT.setPin(pc, strlen(pc)); }
      last_try = 0;
    }
    if (!BT.connected()) {
      if (!mac.length()) {
        OBD_STATE = OBD_NO_ADAPTER;
      } else if (!last_try || millis() - last_try > 10000) {
        OBD_STATE = OBD_CONNECTING;
        BTAddress addr(mac);
        bool ok = BT.connect(addr);
        last_try = millis();
        if (ok) obd_error("");
        else obd_error("adapter did not answer (is it in the OBD port, car on?)");
      }
    }
    bool bt_ok = BT.connected();
    if (bt_ok) OBD_STATE = OBD_CONNECTED;
    else if (OBD_STATE == OBD_CONNECTED) OBD_STATE = OBD_CONNECTING;
    OBD_HAS_CLIENT = client.connected();

    // client -> adapter, a line at a time so writes can be refused while moving
    while (client.connected() && client.available()) {
      char c = client.read();
      if (c == '\n') continue;
      if (c != '\r') {
        if (ln < (int)sizeof(line) - 1) line[ln++] = c;
        continue;
      }
      line[ln] = 0;
      ln = 0;
      String why;
      if (obd_writes(line) && !parked(why)) {
        OBD_BLOCKED++;
        client.print("BLOCKED: car is moving\r\r>");
        continue;
      }
      if (!bt_ok) {
        client.print("NO ADAPTER\r\r>");
        continue;
      }
      BT.write((const uint8_t *)line, strlen(line));
      BT.write('\r');
      OBD_TX++;
    }
    // adapter -> client
    int n;
    while (bt_ok && (n = BT.available()) > 0) {
      n = BT.readBytes(buf, n > (int)sizeof(buf) ? sizeof(buf) : n);
      if (n <= 0) break;
      OBD_RX += n;
      if (client.connected()) client.write(buf, n);
    }
    vTaskDelay(pdMS_TO_TICKS(2));
  }
}

static const char *obd_state_str() { return obd_state_name(OBD_STATE); }

static void obd_json(JsonObject o) {
  o["on"] = OBD_ON;
  o["state"] = obd_state_name(OBD_STATE);
  o["port"] = OBD_PORT;
  o["client"] = (bool)OBD_HAS_CLIENT;
  o["tx"] = OBD_TX;
  o["rx_bytes"] = OBD_RX;
  o["blocked"] = OBD_BLOCKED;
  o["heap_free"] = ESP.getFreeHeap();
  o["heap_after_bt"] = OBD_HEAP_AFTER;
  xSemaphoreTake(OBD_LOCK, portMAX_DELAY);
  o["mac"] = OBD_MAC;
  o["name"] = OBD_NAME;
  o["pin"] = OBD_PIN;
  if (OBD_ERROR.length()) o["error"] = OBD_ERROR; else o["error"] = nullptr;
  if (OBD_SCAN_T) o["scan_age_s"] = (millis() - OBD_SCAN_T) / 1000; else o["scan_age_s"] = nullptr;
  JsonArray f = o["found"].to<JsonArray>();
  for (int i = 0; i < OBD_NFOUND; i++) {
    JsonObject d = f.add<JsonObject>();
    d["mac"] = OBD_FOUND[i].mac;
    d["name"] = OBD_FOUND[i].name;
    d["rssi"] = OBD_FOUND[i].rssi;
  }
  xSemaphoreGive(OBD_LOCK);
}

static void api_obd_get() {
  JsonDocument d;
  obd_json(d.to<JsonObject>());
  String out;
  serializeJson(d, out);
  send_json(out);
}

// POST /api/obd: on=0|1, mac=AA:BB:CC:DD:EE:FF (empty forgets it), name=, pin=, scan=1
static void api_obd_post() {
  if (!admin()) return;
  bool changed = false;
  xSemaphoreTake(OBD_LOCK, portMAX_DELAY);
  if (web.hasArg("mac")) {
    String m = web.arg("mac");
    m.trim();
    m.toLowerCase();
    bool ok = m.length() == 0 || m.length() == 17;
    for (int i = 0; ok && i < (int)m.length(); i++)
      ok = (i % 3 == 2) ? m[i] == ':' : isxdigit((unsigned char)m[i]);
    if (!ok) {
      xSemaphoreGive(OBD_LOCK);
      web.send(400, "text/plain", "mac must look like aa:bb:cc:dd:ee:ff\n");
      return;
    }
    if (m != OBD_MAC) { OBD_MAC = m; PREFS.putString("obd_mac", m); changed = true; }
  }
  if (web.hasArg("name")) {
    String n = web.arg("name").substring(0, 31);
    OBD_NAME = n;
    PREFS.putString("obd_name", n);
  }
  if (web.hasArg("pin")) {
    String p = web.arg("pin").substring(0, 16);
    if (p != OBD_PIN) { OBD_PIN = p; PREFS.putString("obd_pin", p); changed = true; }
  }
  if (web.hasArg("on")) {
    OBD_ON = web.arg("on") == "1";
    PREFS.putBool("obd_en", OBD_ON);
  }
  xSemaphoreGive(OBD_LOCK);
  if (changed) OBD_RECONNECT = true;
  if (web.arg("scan") == "1") {
    if (!OBD_ON) {
      web.send(409, "text/plain", "switch the OBD bridge on first\n");
      return;
    }
    OBD_SCAN_REQ = true;
  }
  api_obd_get();
}

static void web_setup() {
  web.on("/setup", HTTP_GET, page_setup);
  web.on("/setup", HTTP_POST, page_setup);
  web.on("/update", HTTP_POST, ota_done, ota_upload);
  web.on("/rollback", HTTP_POST, rollback);
  web.on("/api/config", HTTP_GET, api_config_get);
  web.on("/api/config", HTTP_POST, api_config_post);
  web.on("/api/reboot", HTTP_POST, api_reboot);
  web.on("/api/obd", HTTP_GET, api_obd_get);
  web.on("/api/obd", HTTP_POST, api_obd_post);
  // POST /api/ap/confirm: any logged-in request over Wi-Fi confirms auto; this one just says so
  web.on("/api/ap/confirm", HTTP_POST, [] {
    if (!admin()) return;
    if (AP_PENDING) json_reply(409, false, "This request came through the board's hotspot, not your Wi-Fi.");
    else json_reply(200, true, AP_MODE == AP_ALWAYS ? "Hotspot is always on." : String("Confirmed: hotspot ") + ap_mode_name(AP_MODE) + ".");
  });
  web.on("/", HTTP_GET, [] {
    web.sendHeader("Cache-Control", "no-store");
    // embed_txtfiles appends a NUL terminator; don't send it
    web.send_P(200, "text/html; charset=utf-8", DASH_START, DASH_END - DASH_START - 1);
  });
  web.on("/index.html", HTTP_GET, [] { web.sendHeader("Location", "/"); web.send(302); });
  web.on("/api/state", HTTP_GET, [] { send_json(build_state()); });
  web.on("/api/stats", HTTP_GET, [] {
    String s = build_stats();
    if (via_sta()) s.replace("\"via_sta\":false", "\"via_sta\":true");
    send_json(s);
  });
  // LED switch: GET /api/led -> {"led":true}; POST /api/led?on=0|1 (no login: it only turns a light on/off)
  web.on("/api/led", HTTP_GET, [] { send_json(String("{\"led\":") + (LED_ON ? "true" : "false") + "}"); });
  web.on("/api/led", HTTP_POST, [] {
    String on = web.arg("on");
    if (on != "0" && on != "1") {
      web.send(400, "text/plain", "use on=0 or on=1\n");
      return;
    }
    led_set(on == "1");
    send_json(String("{\"led\":") + (LED_ON ? "true" : "false") + "}");
  });
  web.onNotFound([] { web.send(404, "text/plain", "not found"); });
  web.begin();
}

// ---- status LED ----------------------------------------------------------------------------
static uint8_t LED_RGB[3] = {0, 0, 0};  // the colour the status wants, shown only while LED_ON

static void led(uint8_t r, uint8_t g, uint8_t b) {
  LED_RGB[0] = r, LED_RGB[1] = g, LED_RGB[2] = b;
  if (LED_ON) neopixelWrite(PIN_LED, r, g, b);
  else neopixelWrite(PIN_LED, 0, 0, 0);
}

static void led_set(bool on) {
  LED_ON = on;
  PREFS.putBool("led", on);
  led(LED_RGB[0], LED_RGB[1], LED_RGB[2]);
}

static void led_update() {
  static uint32_t last_frames = 0, last = 0;
  uint32_t now = millis();
  if (now - last < 1000) return;
  uint32_t f = FRAMES;
  FPS = (f - last_frames) * 1000 / (now - last);
  last_frames = f;
  last = now;
  twai_status_info_t st = {};
  twai_get_status_info(&st);
  if (st.state != TWAI_STATE_RUNNING) led(16, 0, 0);  // red: CAN not running
  else if (FPS > 0) led(0, 12, 0);  // green: frames arriving
  else led(0, 0, 16);  // blue: no traffic
}

// ---- flash layout migration --------------------------------------------------------------------
// Firmware 1.7 (Bluetooth OBD bridge) is ~1.6 MB: too big for the default 1.25 MB OTA slots.
// min_spiffs.csv keeps nvs, otadata, app0 at 0x10000 and coredump where they are and only grows
// both app slots (spiffs shrinks; this firmware has no file system). Done over OTA in two boots:
//   1. running from app1: copy this image to app0, verify, boot app0 (old table, nothing at risk)
//   2. running from app0: write the new table (one 4 KB sector, verified, old one put back if the
//      write cannot be verified) and reboot. Only a power cut during that one sector write (~50 ms)
//      would leave the board needing a USB flash.
// Anything unexpected (unknown table, odd slots, read errors) leaves the board as it is.
extern const uint8_t PART_OLD[] asm("_binary_data_part_old_bin_start");
extern const uint8_t PART_NEW[] asm("_binary_data_part_new_bin_start");
static const uint32_t PT_ADDR = 0x8000, PT_LEN = 0xC00, PT_SECTOR = 0x1000, APP0_ADDR = 0x10000;

// buffers come from the heap and go back right away: Bluetooth needs every KB later
static bool pt_equals(const uint8_t *want) {
  std::unique_ptr<uint8_t[]> cur(new (std::nothrow) uint8_t[PT_LEN]);
  if (!cur || esp_flash_read(esp_flash_default_chip, cur.get(), PT_ADDR, PT_LEN) != ESP_OK) return false;
  return memcmp(cur.get(), want, PT_LEN) == 0;
}

// esp_flash aborts on writes to the partition table (CONFIG_SPI_FLASH_DANGEROUS_WRITE_ABORTS).
// The check is the OS hook region_protected: run one call with a copy of the hooks without it.
static esp_err_t pt_write(const uint8_t *table) {
  // the tables live in flash, which cannot be read while the flash is being written: copy to RAM
  std::unique_ptr<uint32_t[]> ram(new (std::nothrow) uint32_t[PT_LEN / 4]);
  if (!ram) return ESP_ERR_NO_MEM;
  memcpy(ram.get(), table, PT_LEN);
  esp_flash_t *chip = esp_flash_default_chip;
  const esp_flash_os_functions_t *saved = chip->os_func;
  static esp_flash_os_functions_t open_fn;
  open_fn = *saved;
  open_fn.region_protected = nullptr;
  chip->os_func = &open_fn;
  esp_err_t e = esp_flash_erase_region(chip, PT_ADDR, PT_SECTOR);
  if (e == ESP_OK) e = esp_flash_write(chip, ram.get(), PT_ADDR, PT_LEN);
  chip->os_func = saved;
  return e;
}

static void layout_migrate() {
  if (pt_equals(PART_NEW)) { LAYOUT = "big"; return; }
  if (!pt_equals(PART_OLD)) { LAYOUT = "unknown"; LAYOUT_NOTE = "partition table not recognised"; return; }
  LAYOUT = "default";
  const esp_partition_t *run = esp_ota_get_running_partition();
  const esp_partition_t *app0 =
    esp_partition_find_first(ESP_PARTITION_TYPE_APP, ESP_PARTITION_SUBTYPE_APP_OTA_0, nullptr);
  if (!run || !app0 || app0->address != APP0_ADDR) { LAYOUT_NOTE = "unexpected slots"; return; }

  if (run->address != APP0_ADDR) {
    // step 1: copy the running image into app0, block by block, checking each block
    if (run->size != app0->size) { LAYOUT_NOTE = "slot sizes differ"; return; }
    led(0, 0, 16);
    const uint32_t BLK = 4096;
    std::unique_ptr<uint8_t[]> ab(new (std::nothrow) uint8_t[2 * BLK]);
    if (!ab) { LAYOUT_NOTE = "no memory for the copy"; return; }
    uint8_t *a = ab.get(), *b = ab.get() + BLK;
    if (esp_partition_erase_range(app0, 0, app0->size) != ESP_OK) { LAYOUT_NOTE = "erase failed"; return; }
    for (uint32_t off = 0; off < run->size; off += BLK) {
      if (esp_partition_read(run, off, a, BLK) != ESP_OK) { LAYOUT_NOTE = "read failed"; return; }
      bool blank = true;
      for (uint32_t i = 0; i < BLK; i++) if (a[i] != 0xFF) { blank = false; break; }
      if (!blank) {
        if (esp_partition_write(app0, off, a, BLK) != ESP_OK ||
            esp_partition_read(app0, off, b, BLK) != ESP_OK || memcmp(a, b, BLK)) {
          LAYOUT_NOTE = "copy failed";
          return;
        }
      }
      if ((off & 0xFFFF) == 0) delay(1);
    }
    // esp_ota_set_boot_partition checks the whole image before switching
    if (esp_ota_set_boot_partition(app0) != ESP_OK) { LAYOUT_NOTE = "copy did not verify"; return; }
    Serial.println("layout: copied to app0, rebooting");
    delay(50);
    safe_restart();
  }

  // step 2: running from app0 with the old table. Keep this boot (else the bootloader would roll
  // back to app1 after the reboot), then swap the table.
  esp_ota_mark_app_valid_cancel_rollback();
  led(16, 0, 16);
  for (int tries = 0; tries < 3; tries++) {
    if (pt_write(PART_NEW) == ESP_OK && pt_equals(PART_NEW)) {
      Serial.println("layout: new partition table written, rebooting");
      delay(50);
      safe_restart();
    }
  }
  // could not write the new one: put the old one back so the next boot is the same as before
  for (int tries = 0; tries < 5 && !pt_equals(PART_OLD); tries++) pt_write(PART_OLD);
  LAYOUT_NOTE = "table write failed, kept the old one";
}

void setup() {
  Serial.setTxBufferSize(8192);
  Serial.setRxBufferSize(256);
  Serial.begin(SERIAL_BAUD);

  // transceiver asleep with TX recessive before it gets power; can_start() wakes it once the
  // controller is running listen-only
  can_quiet();
  pinMode(PIN_BOOST_EN, OUTPUT);
  digitalWrite(PIN_BOOST_EN, HIGH);  // 5 V for the CAN transceiver
  PREFS.begin("cfg", false);
  LED_ON = PREFS.getBool("led", true);
  led(16, 8, 0);  // orange: booting
  delay(20);
  layout_migrate();  // before Wi-Fi and CAN start: nothing else is using the flash yet

  STA_SSID = PREFS.getString("sta_ssid", "");
  STA_PASS = PREFS.getString("sta_pass", "");
  STA2_SSID = PREFS.getString("sta2_ssid", "");
  STA2_PASS = PREFS.getString("sta2_pass", "");
  ADMIN_PASS = PREFS.getString("admin", ADMIN_DEFAULT);
  OBD_LOCK = xSemaphoreCreateMutex();
  OBD_ON = PREFS.getBool("obd_en", false);
  OBD_MAC = PREFS.getString("obd_mac", "");
  OBD_NAME = PREFS.getString("obd_name", "");
  OBD_PIN = PREFS.getString("obd_pin", "1234");
  if (PREFS.getBool("obd_trial", false)) {
    // the last start of Bluetooth did not survive its first minute
    PREFS.putBool("obd_trial", false);
    if (OBD_ON) {
      OBD_ON = false;
      PREFS.putBool("obd_en", false);
      OBD_ERROR = "switched off: the board restarted while Bluetooth was starting";
    }
  }
  AP_MODE = PREFS.getUChar("ap_mode", PREFS.getBool("ap_auto", false) ? AP_AUTO : AP_ALWAYS);
  if (AP_MODE > AP_OFF) AP_MODE = AP_ALWAYS;
  pinMode(PIN_BOOT, INPUT_PULLUP);

  NET_RB = xRingbufferCreate(16384, RINGBUF_TYPE_BYTEBUF);
  PUSH_LOCK = xSemaphoreCreateMutex();
  if (!can_start(500000)) led(16, 0, 0);
  xTaskCreatePinnedToCore(can_task, "can", 4096, nullptr, 5, nullptr, 1);

  WiFi.persistent(false);  // our own NVS keys hold the settings
  WiFi.setHostname(HOSTNAME);
  if (AP_MODE == AP_OFF) {  // off: no hotspot even at boot (BOOT 5 s / "!ap=always" bring it back)
    WiFi.mode(WIFI_STA);
    AP_UP = false;
  } else {
    WiFi.mode(WIFI_AP_STA);
    WiFi.softAP(AP_SSID, AP_PASS, 6, 0, 4);
  }
  sta_connect();
  MDNS.begin(HOSTNAME);
  MDNS.addService("http", "tcp", 80);
  MDNS.addService("slcan", "tcp", TCP_PORT);
  web_setup();
  xTaskCreatePinnedToCore(net_task, "net", 6144, nullptr, 2, nullptr, 0);
  MDNS.addService("obd", "tcp", OBD_PORT);
  xTaskCreatePinnedToCore(obd_task, "obd", 8192, nullptr, 1, nullptr, 1);

  // this firmware booted fine: keep it (matters only if the bootloader has rollback enabled)
  esp_ota_mark_app_valid_cancel_rollback();
}

void loop() {
  poll_serial();
  web.handleClient();
  state_push();
  sta_watch();
  ap_watch();
  boot_button_watch();
  led_update();
  delay(1);
}
