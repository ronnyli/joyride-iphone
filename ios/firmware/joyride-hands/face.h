#pragma once
#include <Adafruit_GC9A01A.h>
#include <Wire.h>
#include "driver/gpio.h"
#include "character.h"
#include "hold.h"
#include "display.h"

// Waveshare ESP32-S3-Touch-LCD-1.28, GC9A01A display and CST816S touch.
namespace Face {
enum Mode { Offline, Idle, Starting, Approve, OpenApp, Listening, Thinking, Acting, Microphone, Retry };
struct Pose { const char *mode; const char *label; bool active; };
static constexpr Pose poses[] = {
  {"offline", "Open Joyride", false}, {"idle", "Hold to talk", false},
  {"starting", "Connecting", true}, {"approve", "Approve share", true},
  {"open", "Open Joyride", true}, {"listening", "Listening", true},
  {"thinking", "Thinking", true}, {"acting", "Working", true},
  {"mic", "Check mic", true}, {"retry", "Try again", false}
};
static Adafruit_GC9A01A lcd(&SPI, 8, 9, 14);
static constexpr uint32_t offline = UINT32_MAX;
static std::atomic<uint32_t> state{offline};
static std::atomic<int> lastFingers{-1};
static std::atomic<uint32_t> holdCount{0};
static constexpr uint16_t paper = 0x0000;
static std::atomic<bool> lit{false};
static std::atomic<bool> preview{false};
static void setMode(const char *name, uint16_t host) {
  for (size_t i = 1; i < sizeof(poses)/sizeof(poses[0]); ++i) {
    if (!strcmp(name, poses[i].mode)) { state = (uint32_t(host) << 8) | i; return; }
  }
}
static void disconnected(uint16_t host) {
  uint32_t previous = state.load();
  while (previous != offline && previous >> 8 == host &&
         !state.compare_exchange_weak(previous, offline)) {}
}
static int fingers() {
  Wire.beginTransmission(0x15);
  Wire.write(0x02);
  if (Wire.endTransmission(false) || Wire.requestFrom(uint8_t(0x15), uint8_t(1)) != 1) return -1;
  return Wire.read() & 15;
}
// One static frame, drawn from the generated header. The mark never animates, so
// the panel is only repainted when the image moves or the panel wakes.
static void sprite(int lift) {
  lcd.startWrite();
  lcd.setAddrWindow(60, 47-lift, faceWidth, faceHeight);
  for (int y = 0; y < faceHeight; ++y) {
    uint16_t row[faceWidth];
    memcpy(row, facePixels + y * faceWidth, sizeof row);
    lcd.writePixels(row, faceWidth);
  }
  lcd.endWrite();
}
static void ring(int count) {
  for (int i = 0; i < 24; ++i) {
    float angle = (i-6)*PI/12;
    lcd.fillCircle(120 + lroundf(109*cosf(angle)), 120 + lroundf(109*sinf(angle)), 3,
                   i < count ? 0xFFFF : paper);
  }
}
static void caption(const char *label) {
  lcd.fillRect(42, 178, 156, 16, paper);
  lcd.setTextColor(0xFFFF);
  lcd.setCursor(120 - int(strlen(label))*6, 178);
  lcd.print(label);
}
static void backlight(bool on) {
  digitalWrite(2, on ? HIGH : LOW);
  lit = on;
  Serial.printf("panel %s\n", on ? "on" : "off");
}
// The panel needs a hardware reset and a complete repaint after sleeping.
// Only this task touches the LCD while it is waking. Touch sampling never
// waits for the controller's reset delays.
static std::atomic<bool> panelReady{false};
static void restorePanel(void *) {
  for (;;) {
    ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
    lcd.begin(40000000);
    lcd.fillScreen(paper);
    lcd.setTextSize(2);
    lcd.setTextColor(0xFFFF);
    panelReady = true;
  }
}
static void run(void *) {
  pinMode(2, OUTPUT);
  backlight(false);
  ESP_ERROR_CHECK(gpio_sleep_sel_dis(GPIO_NUM_2));
  SPI.begin(10, 12, 11, 9);
  TaskHandle_t restorer = nullptr;
  if (xTaskCreate(restorePanel, "joyride-panel", 4096, nullptr, 1, &restorer) != pdPASS) {
    Serial.println("panel task allocation failed");
    vTaskDelete(nullptr);
    return;
  }
#if CONFIG_PM_ENABLE
  esp_pm_lock_handle_t panelAwake;
  ESP_ERROR_CHECK(esp_pm_lock_create(ESP_PM_NO_LIGHT_SLEEP, 0, "panel", &panelAwake));
#endif
  Wire.begin(6, 7, 400000);
  Wire.setTimeOut(15);
  pinMode(13, OUTPUT); digitalWrite(13, LOW); delay(5); digitalWrite(13, HIGH); delay(60);
  // Keep touch registers readable between IRQs during a stationary press.
  Wire.beginTransmission(0x15); Wire.write(0xFE); Wire.write(1); Wire.endTransmission();
  ConversationHold hold;
  DisplayWindow display;
  int previousRing = -1, previousLift = -1;
  const char *previousLabel = nullptr;
  uint32_t previousState = offline;
  bool touching = false;
  while (true) {
    uint32_t current = state.load();
    Mode mode = current == offline ? Offline : Mode(current & 255);
    uint32_t now = millis();
    int contacts = fingers();
    lastFingers = contacts;
    if (contacts > 0 && !touching) Serial.println(lit.load() ? "touch lit" : "touch dark");
    touching = contacts > 0;
    Mode previous = previousState == offline ? Offline : Mode(previousState & 255);
    bool sessionChange = (previousState >> 8) != (current >> 8) || poses[mode].active != poses[previous].active;
    if (sessionChange) hold.reset();
    previousState = current;
    if (hold.sample(contacts, now) && current != offline && state.load() == current) {
      const char *msg = poses[mode].active ? "{\"t\":\"end\"}" : "{\"t\":\"start\"}";
      bool sent = physicalRequest(msg, current >> 8);
      ++holdCount;
      Serial.printf("face hold %s sent=%d\n", poses[mode].active ? "end" : "start", sent);
    }
    bool prompt = mode == Approve || mode == OpenApp || mode == Microphone || mode == Retry;
    bool activity = preview.exchange(false) || contacts > 0 || sessionChange || (mode != previous && prompt);
    auto action = display.update(now, activity, panelReady.load());
    if (action == DisplayWindow::Sleep) {
      backlight(false);
      lcd.sendCommand(GC9A01A_DISPOFF);
      lcd.sendCommand(GC9A01A_SLPIN);
      panelReady = false;
#if CONFIG_PM_ENABLE
      ESP_ERROR_CHECK(esp_pm_lock_release(panelAwake));
#endif
    } else if (action == DisplayWindow::Wake) {
#if CONFIG_PM_ENABLE
      ESP_ERROR_CHECK(esp_pm_lock_acquire(panelAwake));
#endif
      xTaskNotifyGive(restorer);
    }
    if (action != DisplayWindow::Show && action != DisplayWindow::Draw) {
      delay(contacts > 0 || action == DisplayWindow::Wake ? 20 : 32);
      continue;
    }
    if (action == DisplayWindow::Show) {
      previousRing = previousLift = -1;
      previousLabel = nullptr;
    }
    int lift = hold.touching() ? 6 : 0;
    if (lift != previousLift) {
      if (previousLift >= 0) lcd.fillRect(60, lift ? 47 + faceHeight - lift : 47 - previousLift, faceWidth, 6, paper);
      sprite(lift);
      previousLift = lift;
    }
    int progress = mode == Offline ? 0 : hold.progress;
    if (progress != previousRing) { ring(progress); previousRing = progress; }
    const char *label = poses[mode].label;
    if (hold.touching() && mode != Offline) label = poses[mode].active ? "Hold to end" : "Hold to talk";
    if (label != previousLabel) { caption(label); previousLabel = label; }
    if (action == DisplayWindow::Show) {
      backlight(true);
    }
    delay(20);
  }
}
}
