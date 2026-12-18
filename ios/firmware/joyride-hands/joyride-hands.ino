// Joyride Bluetooth mouse and keyboard. Provision on a trusted Mac before use.
#include <NimBLEDevice.h>
#include <NimBLEHIDDevice.h>   // not pulled in by NimBLEDevice.h
#include <ArduinoJson.h>
#include <atomic>
#include "keyboard.h"
#include "editor_keys.h"
#if CONFIG_PM_ENABLE
#include "esp_pm.h"
#endif

#ifndef JOYRIDE_CLEAR_BONDS
#define JOYRIDE_CLEAR_BONDS 0    // build with -DJOYRIDE_CLEAR_BONDS=1 to wipe stale bonds once
#endif

// ── HID report descriptor: mouse and keyboard       ─────────────────────────
static const uint8_t HID_REPORT_MAP[] = {
  // ── Report 1: absolute pointer (AssistiveTouch mouse) ─────────────────────
  // iOS has no usable third-party absolute-touch digitizer: the primitive that
  // actually moves the cursor is a mouse, mapped to screen fractions by
  // AssistiveTouch. See docs/PRIOR-ART.md.
  0x05, 0x01,        // Usage Page (Generic Desktop)
  0x09, 0x02,        // Usage (Mouse)
  0xA1, 0x01,        // Collection (Application)
  0x85, 0x01,        //   Report ID (1)
  0x09, 0x01,        //   Usage (Pointer)
  0xA1, 0x00,        //   Collection (Physical)
  0x05, 0x09,        //     Usage Page (Button)
  0x19, 0x01, 0x29, 0x03,               //     Buttons 1..3
  0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x03, 0x81, 0x02,
  0x95, 0x05, 0x81, 0x03,               //     padding
  0x05, 0x01,        //     Usage Page (Generic Desktop)
  0x09, 0x30, 0x09, 0x31,               //     X, Y
  0x15, 0x00, 0x26, 0xFF, 0x7F,         //     Logical 0..32767
  0x75, 0x10, 0x95, 0x02, 0x81, 0x02,
  0x09, 0x38,        //     Wheel
  0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06,
  0xC0, 0xC0,

  // ── Report 4: relative pointer ────────────────────────────────────────────
  // The wireless path in the reference implementation (docs/bluetooth-hid.md)
  // is relative-only: iOS maps absolute X/Y to screen fractions over USB and is
  // documented not to over BLE. Keep both, and let the caller choose.
  0x05, 0x01, 0x09, 0x02, 0xA1, 0x01,   // Mouse, Application
  0x85, 0x04,                           //   Report ID (4)
  0x09, 0x01, 0xA1, 0x00,               //   Pointer, Physical
  0x05, 0x09, 0x19, 0x01, 0x29, 0x03,   //     Buttons 1..3
  0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x03, 0x81, 0x02,
  0x95, 0x05, 0x81, 0x03,               //     padding
  0x05, 0x01, 0x09, 0x30, 0x09, 0x31,   //     X, Y
  0x15, 0x81, 0x25, 0x7F,               //     Logical -127..127
  0x75, 0x08, 0x95, 0x02, 0x81, 0x06,   //     Input (Data,Var,Rel)
  0x09, 0x38, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06,
  0xC0, 0xC0,

  // ── Report 2: keyboard ────────────────────────────────────────────────────
  // Without this collection iOS accepts the pairing but discards every
  // keystroke: the descriptor is the contract, and it only described a digitizer.
  0x05, 0x01,        // Usage Page (Generic Desktop)
  0x09, 0x06,        // Usage (Keyboard)
  0xA1, 0x01,        // Collection (Application)
  0x85, 0x02,        //   Report ID (2)
  0x05, 0x07,        //   Usage Page (Keyboard/Keypad)
  0x19, 0xE0,        //   Usage Minimum (Left Control)
  0x29, 0xE7,        //   Usage Maximum (Right GUI)
  0x15, 0x00,        //   Logical Minimum (0)
  0x25, 0x01,        //   Logical Maximum (1)
  0x75, 0x01,        //   Report Size (1)
  0x95, 0x08,        //   Report Count (8)  -> 8 modifier bits
  0x81, 0x02,        //   Input (Data, Variable, Absolute)
  0x75, 0x08,        //   Report Size (8)
  0x95, 0x01,        //   Report Count (1)  -> reserved byte
  0x81, 0x03,        //   Input (Constant)
  0x05, 0x08,        //   Usage Page (LEDs)
  0x19, 0x01,        //   Usage Minimum (Num Lock)
  0x29, 0x05,        //   Usage Maximum (Kana)
  0x75, 0x01, 0x95, 0x05, 0x91, 0x02,     //   Output (LEDs)
  0x75, 0x03, 0x95, 0x01, 0x91, 0x03,     //   Output (padding)
  0x05, 0x07,        //   Usage Page (Keyboard/Keypad)
  0x19, 0x00, 0x2A, 0xFF, 0x00,           //   Usage 0..255
  0x15, 0x00, 0x26, 0xFF, 0x00,           //   Logical 0..255
  0x75, 0x08, 0x95, 0x06, 0x81, 0x00,     //   6 keycodes
  0xC0
};

static NimBLECharacteristic *cmdChar = nullptr;
static NimBLECharacteristic *stateChar = nullptr;
static NimBLECharacteristic *inputPointer = nullptr;
static NimBLECharacteristic *inputRel = nullptr;
static NimBLECharacteristic *inputKeyboard = nullptr;

#include "secure_link.h"
#include "enrollment.h"
#include <mutex>

static std::mutex linkLock;
static SecureLink linkCipher;
static std::atomic<uint16_t> client{BLE_HS_CONN_HANDLE_NONE};
static std::atomic<bool> authorized{false};
static std::atomic<uint32_t> connectedAt{0};
static std::atomic<uint32_t> generation{1}, heartbeat{0};
static std::atomic<bool> armed{false};
static uint32_t executing = 0; // owned by loop()
static uint16_t destination = BLE_HS_CONN_HANDLE_NONE;

static void disarm() {
  armed = false;
  ++generation;
}

static bool live(uint16_t host, uint32_t stamp) {
  return host != BLE_HS_CONN_HANDLE_NONE && client == host && authorized && armed &&
         generation == stamp && uint32_t(millis() - heartbeat.load()) < 2500;
}

static bool permitted(uint16_t host) {
  return live(host, executing);
}

static bool sendState(const char *msg, uint16_t host, uint32_t stamp) {
  size_t size = strlen(msg);
  uint8_t data[128];
  {
    std::lock_guard<std::mutex> guard(linkLock);
    if (!authorized || client != host || generation != stamp ||
        !linkCipher.seal((const uint8_t*)msg, size, data, sizeof data)) return false;
  }
  return stateChar->notify(data, size+20, host);
}

static bool physicalRequest(const char *msg, uint16_t host) {
  if (client != host || !authorized) return false;
  if (!strcmp(msg, "{\"t\":\"end\"}")) disarm();
  return sendState(msg, host, generation);
}

#include "face.h"

static char SERVICE_UUID[] = "6C690001-4C69-4C69-8C69-000000000001";
static char CMD_UUID[]     = "6C690002-4C69-4C69-8C69-000000000001";
static char STATE_UUID[]   = "6C690003-4C69-4C69-8C69-000000000001";

static void ack(const char *what, bool ok = true, uint32_t id = 0, const char *reason = nullptr) {
  JsonDocument doc;
  doc["t"] = "ack";
  doc["of"] = what;
  doc["ok"] = ok;
  if (id) doc["id"] = id;
  if (reason) doc["reason"] = reason;
  char buf[96];
  size_t n = serializeJson(doc, buf, sizeof(buf));
  if (n < sizeof buf) sendState(buf, destination, executing);
  Serial.printf("ack %s ok=%d\n", what, ok);
}

// ── input reports ───────────────────────────────────────────────────────────
#define POINTER_FULL 32767

// The last absolute target may be a duplicate even though relative motion
// has since moved the cursor. iOS ignores a duplicate absolute report.
static bool usedRelativeMotion = false;
static uint16_t px = POINTER_FULL / 2, py = POINTER_FULL / 2;
// Only loop() mutates the hold. A disconnect can recycle a BLE handle
// before the loop wakes, so invalidate that connection's queued work too.
static std::atomic<uint32_t> pointerEpoch{0};
struct PointerHold {
  std::atomic<uint16_t> host{BLE_HS_CONN_HANDLE_NONE};
  uint32_t token = 0;
  uint32_t lastActivity = 0;
  uint32_t epoch = 0;
  bool releasing = false;
  bool active() const { return host != BLE_HS_CONN_HANDLE_NONE; }
  uint8_t buttons() const { return active() ? 1 : 0; }
};
static PointerHold held;

static std::atomic<uint16_t> keyboardHost{BLE_HS_CONN_HANDLE_NONE};
static std::atomic<uint16_t> pointerHost{BLE_HS_CONN_HANDLE_NONE};
static std::atomic<uint16_t> positionHost{BLE_HS_CONN_HANDLE_NONE};

static bool hasPointer(uint16_t host) {
  return host != BLE_HS_CONN_HANDLE_NONE && pointerHost.load() == host && positionHost.load() == host;
}

static bool moveTo(uint16_t x, uint16_t y, uint16_t host) {
  if (!permitted(host) || positionHost.load() != host) return false;
  uint8_t report[6] = {held.buttons(), (uint8_t)x, (uint8_t)(x >> 8), (uint8_t)y, (uint8_t)(y >> 8), 0};
  if (!inputPointer->notify(report, sizeof(report), host)) return false;
  px = x;
  py = y;
  return true;
}

static bool relReport(uint8_t buttons, int8_t dx, int8_t dy, uint16_t host) {
  if (!permitted(host) || pointerHost.load() != host) return false;
  uint8_t report[4] = {buttons, (uint8_t)dx, (uint8_t)dy, 0};
  return inputRel->notify(report, sizeof(report), host);
}

static bool release() {
  if (!held.active()) return true;
  // A second subscriber can take over pointerHost during a drag.
  // Send the lift to the original connection, retrying on the next loop.
  bool current = held.epoch == pointerEpoch.load();
  uint8_t report[4] = {};
  held.releasing = current && !inputRel->notify(report, sizeof(report), held.host.load());
  if (!held.releasing) held.host = BLE_HS_CONN_HANDLE_NONE;
  return current && !held.releasing;
}

static bool press(uint16_t host, uint32_t token) {
  if (held.active() || !hasPointer(host)) return false;
  held.epoch = pointerEpoch.load();
  held.host = host;
  held.token = token;
  held.lastActivity = millis();
  if (relReport(1, 0, 0, host)) return true;
  release();
  return false;
}

static void servicePointer() {
  if (held.active() && (!permitted(held.host) || held.releasing || !hasPointer(held.host) || held.epoch != pointerEpoch.load() ||
                        uint32_t(millis() - held.lastActivity) >= 8000)) release();
}

static bool startPointer(uint16_t x, uint16_t y, uint16_t host, uint32_t token, int settle) {
  uint32_t epoch = pointerEpoch.load();
  if (held.active() || !hasPointer(host)) return false;
  if (usedRelativeMotion) {
    if (!moveTo(x ^ 128, y, host)) return false; // re-anchor a few points away, button up
    delay(18);
    if (pointerEpoch.load() != epoch || !hasPointer(host)) return false;
  }
  if (!moveTo(x, y, host)) return false;
  usedRelativeMotion = false;
  delay(settle);
  return pointerEpoch.load() == epoch && press(host, token);
}

// iOS takes positioning from report 1 and button changes from report 4.
// Keep both on the same subscribed connection for the duration of the gesture.
static bool clickAt(uint16_t x, uint16_t y, uint16_t host, int ms = 250, bool twice = false) {
  uint32_t epoch = pointerEpoch.load();
  if (!startPointer(x, y, host, 0, 150)) return false;
  for (int t=0; t<ms && permitted(host); t+=10) delay(min(10, ms-t));
  if (!release()) return false;
  if (!twice) return true;
  delay(90);
  if (pointerEpoch.load() != epoch || !press(host, 0)) return false;
  delay(ms);
  return release();
}

// Default to portrait when the command omits the display size.
struct DisplayPoints {
  int width = 393;
  int height = 852;
};

static bool glideTo(uint16_t x2, uint16_t y2, int ms, DisplayPoints display = {}) {
  if (!held.active() || held.releasing) return false;
  // Switching to the absolute mouse mid-press ends contact on iOS. Keep
  // both the button and all motion on the relative mouse until release.
  int dx = (int(x2) - px) * display.width / POINTER_FULL;
  int dy = (int(y2) - py) * display.height / POINTER_FULL;
  int steps = max(1, ms / 12);
  int distance = max(abs(dx), abs(dy));
  if (distance > 0) {
    // Approximate AssistiveTouch acceleration. On the test iPhone slow
    // drags needed 1.5 counts per point, fast swipes about 1 at 18 pt/tick.
    int extra = constrain((18 * steps - distance) / 3, 0, distance / 2);
    dx += dx * extra / distance;
    dy += dy * extra / distance;
    steps = max(steps, (distance + extra + 126) / 127);
  }
  usedRelativeMotion = true;
  for (int i = 1; i <= steps; i++) {
    delay(i * ms / steps - (i - 1) * ms / steps);
    int sx = dx * i / steps - dx * (i - 1) / steps;
    int sy = dy * i / steps - dy * (i - 1) / steps;
    if (held.epoch != pointerEpoch.load() || !hasPointer(held.host) ||
        !relReport(1, sx, sy, held.host)) {
      release();
      return false;
    }
  }
  px = x2;
  py = y2;
  held.lastActivity = millis();
  return true;
}

static bool dragPointer(const uint16_t path[][2], int count, int ms, int before, int after, uint16_t host, DisplayPoints display = {}) {
  if (!startPointer(path[0][0], path[0][1], host, 0, 60)) return false;
  for (int t=0; t<before && permitted(host); t+=10) delay(min(10, before-t));
  for (int i = 1; i < count; ++i) {
    int segment = ms * i / (count - 1) - ms * (i - 1) / (count - 1);
    if (!glideTo(path[i][0], path[i][1], segment, display)) return false;
  }
  for (int t=0; t<after && permitted(host); t+=10) delay(min(10, after-t));
  return release();
}

static bool swipePointer(uint16_t x1, uint16_t y1, uint16_t x2, uint16_t y2, int ms, uint16_t host, DisplayPoints display = {}) {
  const uint16_t path[][2] = {{x1, y1}, {x2, y2}};
  return ms >= 80 && ms <= 3000 && dragPointer(path, 2, ms, 40, 40, host, display);
}

static void forgetHost(std::atomic<uint16_t> &slot, uint16_t handle) {
  slot.compare_exchange_strong(handle, BLE_HS_CONN_HANDLE_NONE);
}

static void disconnectInput(uint16_t host) {
  uint16_t owner = held.host.load();
  if (owner == host || (owner == BLE_HS_CONN_HANDLE_NONE && pointerHost.load() == host)) ++pointerEpoch;
  forgetHost(keyboardHost, host);
  forgetHost(pointerHost, host);
  forgetHost(positionHost, host);
}

class SubscriptionCallbacks : public NimBLECharacteristicCallbacks {
 public:
  explicit SubscriptionCallbacks(std::atomic<uint16_t> &host) : host(host) {}
 private:
  std::atomic<uint16_t> &host;
  void onSubscribe(NimBLECharacteristic *, NimBLEConnInfo &peer, uint16_t flags) override {
    // Bonded HID subscriptions can be restored before the connect callback.
    // Only the authenticated client handle can use a restored subscription.
    if (client != BLE_HS_CONN_HANDLE_NONE && client != peer.getConnHandle()) return;
    if (flags & 1) host = peer.getConnHandle();
    else forgetHost(host, peer.getConnHandle());
  }
};

static bool pressMouseButton(uint16_t host, uint8_t mask) {
  if (!permitted(host) || pointerHost.load() != host || held.active()) return false;
  uint8_t report[4] = {mask, 0, 0, 0};
  bool pressed = inputRel->notify(report, sizeof(report), host);
  delay(90);
  if (pointerHost.load() != host) return false;
  report[0] = 0;
  bool released = inputRel->notify(report, sizeof(report), host);
  return pressed && released;
}

// Move over the requested pane before sending wheel reports. A native table
// can interpret a held mouse button as row selection instead of scrolling.
static bool scrollAt(int x, int y, int ticks, uint16_t host) {
  if (!permitted(host) || pointerHost.load() != host || held.active() ||
      x < 0 || x > 10000 || y < 0 || y > 10000 || ticks == 0 || ticks < -8 || ticks > 8) return false;
  if (!moveTo((uint32_t)x * POINTER_FULL / 10000, (uint32_t)y * POINTER_FULL / 10000, host)) return false;
  delay(150);
  uint8_t report[4] = {0, 0, 0, (uint8_t)(ticks > 0 ? 1 : -1)};
  for (int i = 0; i < abs(ticks); ++i) {
    if (!permitted(host) || pointerHost.load() != host || !inputRel->notify(report, sizeof(report), host)) return false;
    delay(40);
  }
  return true;
}

// The keyboard subscription must belong to the same phone as the command.
static bool typeAscii(const char *s, size_t len, uint16_t host) {
  if (!permitted(host) || keyboardHost.load() != host) return false;
  // Reject the whole value before emitting the first keystroke.
  bool shift = false;
  for (size_t i = 0; i < len; ++i) {
    if (!hidUsage(s[i], &shift)) return false;
  }
  for (size_t i = 0; i < len; ++i) {
    uint8_t usage = hidUsage(s[i], &shift);
    uint8_t r[8] = {0};
    r[0] = shift ? 0x02 : 0x00;      // modifiers: left shift
    r[2] = usage;                    // first keycode slot
    if (!permitted(host) || keyboardHost.load() != host) return false;
    bool pressed = inputKeyboard->notify(r, sizeof(r), host);
    delay(10);
    memset(r, 0, sizeof(r));
    bool released = inputKeyboard->notify(r, sizeof(r), host);
    if (!pressed || !released) return false;
    delay(10);
  }
  return true;
}

// One allowlisted chord, pressed and released inside the same command so the
// phone can never be left with a key down. The release is attempted even when
// the press failed, and retried once: keyboard reports are level-based, so a
// lost release is a stuck modifier, not a lost keystroke.
static bool editorKeyTap(const EditorKey &key, uint16_t host) {
  if (!permitted(host) || keyboardHost != host) return false;
  uint8_t report[8] = {key.modifiers, 0, key.usage};
  bool pressed = inputKeyboard->notify(report, sizeof(report), host);
  delay(40);
  memset(report, 0, sizeof(report));
  bool released = inputKeyboard->notify(report, sizeof(report), host);
  if (!released) {
    delay(20);
    released = inputKeyboard->notify(report, sizeof(report), host);
  }
  return pressed && released;
}

// ── command handling ────────────────────────────────────────────────────────
// Commands are queued, not executed inside the BLE callback. Running HID
// notifications from onWrite means sending reports while the NimBLE task is
// handling that write: the move would sometimes get through and the button
// report would vanish, so taps moved the cursor and never clicked. The loop
// task does the HID work instead.
// FreeRTOS copies each record before onWrite returns. No String storage is
// shared across the BLE host and loop tasks.
struct Command {
  uint32_t epoch;
  uint16_t sender;
  uint16_t length;
  uint8_t bytes[512];
};
static QueueHandle_t commands;

class CmdCallbacks : public NimBLECharacteristicCallbacks {
  void onWrite(NimBLECharacteristic *c, NimBLEConnInfo &info) override {
    const uint16_t h = info.getConnHandle();
    if (client != h || !Enrollment::allowed(info)) return;
    const auto value = c->getValue();
    const uint8_t *raw = (const uint8_t*)value.data();
    // A fresh challenge makes every packet from a previous app instance invalid.
    if (value.size() == 17 && raw[0] == 0x4a) {
      if (armed) return;
      uint8_t salt[32], reply[41];
      memcpy(salt, raw+1, 16);
      esp_fill_random(salt+16, 16);
      memcpy(reply, salt+16, 16);
      {
        std::lock_guard<std::mutex> guard(linkLock);
        disarm();
        authorized = false;
        if (!linkCipher.begin(Enrollment::key, salt) ||
            !linkCipher.seal((const uint8_t*)"board", 5, reply+16, 25)) return;
      }
      stateChar->notify(reply, sizeof reply, h);
      return;
    }
    // NimBLE serializes attribute callbacks. Keep the large receive buffers off its stack.
    static uint8_t body[493];
    {
      std::lock_guard<std::mutex> guard(linkLock);
      if (!linkCipher.open(raw, value.size(), body, sizeof(body)-1)) return;
    }
    const size_t n = value.size()-20;
    body[n] = 0;
    if (body[0] == 1 && n == 1 && !authorized && Enrollment::allowed(info, true)) {
      authorized = true;
      sendState("{\"t\":\"ready\"}", h, generation);
      return;
    }
    if (!authorized) return;
    switch (body[0]) {
      case 2:
        if (n != 1) return;
        disarm();
        heartbeat = millis();
        armed = true;
        return;
      case 3: disarm(); return;
      case 4:
        if (live(h, generation)) heartbeat = millis();
        return;
      case 5: Face::setMode((const char*)body+1, h); return;
      case 6: break;
      default: return;
    }
    static Command cmd;
    cmd.epoch = generation;
    if (!live(h, cmd.epoch) || n <= 1 || n-1 > sizeof(cmd.bytes)) return;
    cmd.sender = h;
    cmd.length = n-1;
    memcpy(cmd.bytes, body+1, cmd.length);
    xQueueSend(commands, &cmd, 0);
  }
};

static bool inRange(JsonVariantConst value, int low, int high) {
  return value.is<int>() && value.as<int>() >= low && value.as<int>() <= high;
}

static bool point(JsonVariantConst x, JsonVariantConst y, uint16_t out[2]) {
  if (!inRange(x, 0, 10000) || !inRange(y, 0, 10000)) return false;
  out[0] = x.as<int>() * POINTER_FULL / 10000;
  out[1] = y.as<int>() * POINTER_FULL / 10000;
  return true;
}

static void runCommand(const uint8_t *bytes, size_t length, uint16_t sender) {
    JsonDocument doc;
    if (deserializeJson(doc, bytes, length) != DeserializationError::Ok) {
      ack("parse", false);
      return;
    }
    const char *t = doc["t"] | "";
    if (strcmp(t, "ping") == 0) { ack("ping"); return; }
    if (strcmp(t, "pointer_status") == 0) {
      bool ready = hasPointer(sender);
      ack(t, ready, doc["id"] | 0U, ready ? nullptr : "pointer_unavailable");
      return;
    }
    uint32_t id = doc["id"] | 0U;
    uint32_t token = doc["hold"] | 0U;
    uint16_t xy[2], end[2];
    DisplayPoints display;
    if (inRange(doc["w"], 1, 4096) && inRange(doc["h"], 1, 4096)) {
      display = {doc["w"].as<int>(), doc["h"].as<int>()};
    }
    bool up = strcmp(t, "pointer_up") == 0;
    if (up || strcmp(t, "pointer_move") == 0) {
      if (!token || !doc["hold"].is<uint32_t>() ||
          (held.active() && (sender != held.host || token != held.token))) {
        ack(t, false, id, "hold_mismatch");
      } else if (up) {
        ack(t, release(), id);
      } else if (!held.active()) {
        ack(t, false, id, "hold_expired");
      } else if (!point(doc["x"], doc["y"], xy) || !inRange(doc["ms"], 40, 2000)) {
        release();
        ack(t, false, id);
      } else {
        ack(t, glideTo(xy[0], xy[1], doc["ms"], display), id);
      }
      return;
    }
    if (held.active()) {
      ack(t, false, id, "pointer_held");
      return;
    }
    bool tap = strcmp(t, "tap") == 0;
    bool twice = strcmp(t, "double_tap") == 0;
    bool longPress = strcmp(t, "long_press") == 0;
    bool down = strcmp(t, "pointer_down") == 0;
    bool swipe = strcmp(t, "swipe") == 0;
    bool drag = strcmp(t, "drag") == 0;
    if ((tap || twice || longPress || down || swipe || drag || !strcmp(t, "scroll")) && !hasPointer(sender)) {
      ack(t, false, id, "pointer_unavailable");
      return;
    }
    if (tap || twice || longPress || down) {
      if (!point(doc["x"], doc["y"], xy)) {
        ack(t, false, id);
      } else if (down) {
        ack(t, token && doc["hold"].is<uint32_t>() && startPointer(xy[0], xy[1], sender, token, 150), id);
      } else if (longPress) {
        ack(t, inRange(doc["ms"], 450, 3000) && clickAt(xy[0], xy[1], sender, doc["ms"]), id);
      } else {
        ack(t, clickAt(xy[0], xy[1], sender, twice ? 70 : 250, twice), id);
      }
      return;
    }
    if (swipe) {
      bool valid = point(doc["x1"], doc["y1"], xy) && point(doc["x2"], doc["y2"], end) &&
                   (!doc["ms"].is<JsonVariantConst>() || inRange(doc["ms"], 80, 3000));
      ack(t, valid && swipePointer(xy[0], xy[1], end[0], end[1], doc["ms"] | 250, sender, display), id);
      return;
    }
    if (drag) {
      JsonArrayConst path = doc["path"].as<JsonArrayConst>();
      uint16_t points[8][2];
      bool valid = path.size() >= 2 && path.size() <= 8 && inRange(doc["ms"], 80, 3000) &&
                   inRange(doc["before"], 0, 1500) && inRange(doc["after"], 0, 1500);
      for (size_t i = 0; valid && i < path.size(); ++i) {
        JsonArrayConst pair = path[i].as<JsonArrayConst>();
        valid = pair.size() == 2 && point(pair[0], pair[1], points[i]);
      }
      ack(t, valid && dragPointer(points, path.size(), doc["ms"], doc["before"], doc["after"], sender, display), id);
      return;
    }
    if (strcmp(t, "scroll") == 0) {
      bool valid = doc["x"].is<int>() && doc["y"].is<int>() && doc["ticks"].is<int>();
      ack("scroll", valid && scrollAt(doc["x"], doc["y"], doc["ticks"], sender), doc["id"] | 0U);
      return;
    }
    if (strcmp(t, "button_two") == 0) {
      ack(t, pressMouseButton(sender, 0x02), doc["id"] | 0U);
      return;
    }
    if (strcmp(t, "type") == 0) {
      JsonString text = doc["s"].as<JsonString>();
      bool ok = !text.isNull() && typeAscii(text.c_str(), text.size(), sender);
      ack("type", ok, doc["id"] | 0U);
      return;
    }
    if (strcmp(t, "editor_key") == 0) {
      // The allowlist is the whole contract: no parsing, no passthrough.
      JsonString text = doc["s"].as<JsonString>();
      const char *name = text.isNull() ? nullptr : text.c_str();
      // An embedded NUL would let one name masquerade as another.
      if (name != nullptr && strlen(name) != text.size()) name = nullptr;
      const EditorKey *key = name == nullptr ? nullptr : findEditorKey(name);
      if (key == nullptr) {
        ack(t, false, id, (text.isNull() || name == nullptr) ? "invalid_key" : "unsupported_key");
        return;
      }
      // Same rule as `type`: the keyboard subscription must belong to the phone
      // that sent this command.
      if (sender == BLE_HS_CONN_HANDLE_NONE || keyboardHost.load() != sender) {
        ack(t, false, id, "keyboard_unavailable");
        return;
      }
      ack(t, editorKeyTap(*key, sender), id);
      return;
    }
    ack("unknown", false);
}

class ServerCallbacks : public NimBLEServerCallbacks {
  void onConnect(NimBLEServer *s, NimBLEConnInfo &info) override {
    if (client != BLE_HS_CONN_HANDLE_NONE) {
      s->disconnect(info.getConnHandle());
      return;
    }
    connectedAt = millis();
    client = info.getConnHandle();
    Serial.println("Bluetooth connected");
  }
  void onAuthenticationComplete(NimBLEConnInfo &info) override {
    if (client == info.getConnHandle() && !Enrollment::allowed(info)) {
      disarm();
      authorized = false;
      NimBLEDevice::getServer()->disconnect(info.getConnHandle());
    }
  }
  void onDisconnect(NimBLEServer *, NimBLEConnInfo &info, int) override {
    if (client != info.getConnHandle()) return;
    disarm();
    authorized = false;
    client = BLE_HS_CONN_HANDLE_NONE;
    {
      std::lock_guard<std::mutex> guard(linkLock);
      linkCipher.clear();
    }
    Face::disconnected(info.getConnHandle());
    disconnectInput(info.getConnHandle());
    NimBLEDevice::startAdvertising();
  }
};

void setup() {
  Serial.begin(115200);
  delay(300);
  Serial.println("\njoyride-hands: BLE HID + cmd service");

#if CONFIG_PM_ENABLE
  esp_pm_config_t pm{};
  pm.max_freq_mhz = 80;
  pm.min_freq_mhz = 40;
  pm.light_sleep_enable = false;
  ESP_ERROR_CHECK(esp_pm_configure(&pm));
#else
  setCpuFrequencyMhz(80);
#endif
  NimBLEDevice::init("Joyride Hands");
#if JOYRIDE_CLEAR_BONDS
  NimBLEDevice::deleteAllBonds();
#endif
  if (!Enrollment::setup()) { Serial.println("Provisioning required"); return; }

#if CONFIG_PM_ENABLE
  pm.light_sleep_enable = true;
  ESP_ERROR_CHECK(esp_pm_configure(&pm));
#endif
  // Use the board's factory Bluetooth address. A generated address can
  // change after a reboot and leave iOS reconnecting to the old identity.
  if (!NimBLEDevice::setOwnAddrType(BLE_OWN_ADDR_PUBLIC) ||
      NimBLEDevice::getAddress().getType() != BLE_ADDR_PUBLIC ||
      NimBLEDevice::getAddress().isNull()) {
    Serial.println("Factory Bluetooth identity unavailable");
    return;
  }
  Serial.println("Factory Bluetooth identity ready");

  commands = xQueueCreate(6, sizeof(Command));
  if (!commands) { Serial.println("command queue allocation failed"); return; }

  NimBLEDevice::setSecurityAuth(true, false, true);
  NimBLEDevice::setSecurityIOCap(BLE_HS_IO_NO_INPUT_OUTPUT);
  NimBLEServer *server = NimBLEDevice::createServer();
  server->setCallbacks(new ServerCallbacks());

  NimBLEHIDDevice *hid = new NimBLEHIDDevice(server);
  inputPointer = hid->getInputReport(1);
  inputRel = hid->getInputReport(4);
  inputKeyboard  = hid->getInputReport(2);
  inputKeyboard->setCallbacks(new SubscriptionCallbacks(keyboardHost));
  inputRel->setCallbacks(new SubscriptionCallbacks(pointerHost));
  inputPointer->setCallbacks(new SubscriptionCallbacks(positionHost));
  hid->setReportMap((uint8_t *)HID_REPORT_MAP, sizeof(HID_REPORT_MAP));
  hid->setPnp(0x02, 0x1234, 0x5678, 0x0100);

  NimBLEService *svc = server->createService(SERVICE_UUID);
  cmdChar = svc->createCharacteristic(CMD_UUID,
      NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_ENC);
  cmdChar->setCallbacks(new CmdCallbacks());
  stateChar = svc->createCharacteristic(STATE_UUID, NIMBLE_PROPERTY::NOTIFY);
  // The HID service is the one that iOS must see, so start it explicitly by
  // handle as well as starting the server: 2.x made startServices() a no-op and
  // in practice 0x1812 was the one service that did not come up with server->start().
  NimBLEService *hidSvc = hid->getReportMap()->getService();
  if (hidSvc) { hidSvc->start(); }
  svc->start();
  server->start();
  Serial.printf("hid service started: %d\n", hidSvc ? 1 : 0);
  // ask the server what it thinks it has, by known UUIDs
  const char *probe[] = {"0000180a-0000-1000-8000-00805f9b34fb",
                         "0000180f-0000-1000-8000-00805f9b34fb",
                         "00001812-0000-1000-8000-00805f9b34fb",
                         SERVICE_UUID};
  for (const char *u : probe) {
    NimBLEService *found = server->getServiceByUUID(u);
    Serial.printf("  device has %s : %s\n", u, found ? "yes" : "NO");
  }

  NimBLEAdvertising *adv = NimBLEDevice::getAdvertising();

  // Build the advertisement explicitly. The flags matter more than anything else
  // here: without "LE General Discoverable + BR/EDR not supported" (0x06), Apple
  // treats the device as classic-capable and does not list it as a BLE peripheral
  // in Settings > Bluetooth, however good the rest of the packet is.
  NimBLEAdvertisementData advData;
  advData.setFlags(0x06);
  advData.setName("Joyride Hands");
  advData.addServiceUUID(NimBLEUUID((uint16_t)0x1812));
  advData.setAppearance(0x03C1);       // HID Keyboard, in the advertisement proper
  adv->setAdvertisementData(advData);
  Serial.printf("adv built: flags 0x06, name, 0x1812, appearance 0x03C1 (%d bytes)\n",
                (int)advData.getPayload().size());
  // Advertise the HID service as well as our own: iOS only offers a device as a
  // keyboard/pointer if it can see 0x1812 in the advertisement. Appearance makes
  // it show up under "Other Devices" rather than as an unknown peripheral.
  // Advertise HID *only*. Name + appearance + two 128-bit UUIDs overflow the
  // 31-byte ADV packet, and iOS's settings list does not fall back to the scan
  // response — so the short packet wins. The private service is matched from
  // the scan response, so the app finds the board without the name.
  // The private service goes in the scan response: it is 128-bit (18 bytes) and
  // would overflow the ADV packet, but CoreBluetooth matches service UUIDs from
  // the scan response too - so the Settings list stays clean *and* the app can
  // still find the board by service UUID.
  NimBLEAdvertisementData scanResp;
  scanResp.addServiceUUID(svc->getUUID());
  adv->setScanResponseData(scanResp);
  adv->enableScanResponse(true);
  adv->setMinInterval(244);
  adv->setMaxInterval(244);
  adv->start();
  xTaskCreate(Face::run, "joyride-face", 6144, nullptr, 1, nullptr);
  Serial.println("advertising as 'Joyride Hands'");
}

void loop() {
  if (!commands) { delay(1000); return; }
  Command cmd;
  servicePointer();
  if (xQueueReceive(commands, &cmd, pdMS_TO_TICKS(50)) == pdTRUE && live(cmd.sender, cmd.epoch)) {
    executing = cmd.epoch;
    destination = cmd.sender;
    runCommand(cmd.bytes, cmd.length, cmd.sender);
  }
  if (armed && uint32_t(millis() - heartbeat.load()) >= 2500) disarm();
  static uint32_t last = 0;
  if (millis() - last > 5000) {
    last = millis();
    NimBLEAdvertising *adv = NimBLEDevice::getAdvertising();
    uint8_t n = NimBLEDevice::getServer()->getConnectedCount();
    auto *server = NimBLEDevice::getServer();
    const uint16_t phone = pointerHost.load();
    const uint16_t activeClient = client.load();
    const bool ready = phone == activeClient && hasPointer(phone);
    // A stalled connection must not occupy the only slot indefinitely.
    // Give iOS time to finish pairing. Never recycle an active call.
    if (activeClient != BLE_HS_CONN_HANDLE_NONE && !ready && !armed &&
        uint32_t(millis() - connectedAt.load()) >= 20000 && client == activeClient) {
      Serial.println("Pointer missing, reconnecting");
      server->disconnect(activeClient);
      return;
    }
    static uint16_t requested = BLE_HS_CONN_HANDLE_NONE;
    static uint32_t epoch = 0;
    uint16_t interval = 0, latency = 0;
    if (ready) {
      auto peer = server->getPeerInfoByHandle(phone);
      interval = peer.getConnInterval();
      latency = peer.getConnLatency();
      if (requested != phone || epoch != pointerEpoch.load()) {
        // 15 ms when moving. Allow the peripheral to skip idle events.
        requested = phone;
        epoch = pointerEpoch.load();
        server->updateConnParams(phone, 12, 12, 8, 400);
      }
      if (adv->isAdvertising()) adv->stop();
    } else if (!adv->isAdvertising() && n == 0) {
      adv->start();
    }
    Serial.printf("verified %d active %d | ", (int)authorized.load(), (int)armed.load());
    Serial.printf("up %lus | connected %d | advertising %d | display %d | touch %d | cpu %u MHz | pointer %d | interval %u latency %u\n",
                  millis() / 1000, n, adv->isAdvertising() ? 1 : 0, (int)Face::lit.load(),
                  Face::lastFingers.load(), (unsigned)getCpuFrequencyMhz(), (int)ready, interval, latency);
  }
}
