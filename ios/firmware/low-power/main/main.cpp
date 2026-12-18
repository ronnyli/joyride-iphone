#include <Arduino.h>

// Arduino 3.3.12 releases BLE memory before setup unless a library claims it.
// esp-nimble-cpp initializes the controller directly in ESP-IDF builds.
extern "C" bool bleInUse() { return true; }

#include "joyride-hands.ino"
