#pragma once
#include <stdint.h>

// Arm only after release. An unreadable sample or a new phone connection
// cancels a hold; a finger already on the glass must lift before trying again.
class ConversationHold {
 public:
  void reset() { armed = false; down = false; progress = 0; }
  bool sample(int fingers, uint32_t now) {
    if (fingers < 0 || fingers > 1 || (down && now - previous > 180)) {
      reset();
      return false;
    }
    previous = now;
    if (!fingers) { armed = true; down = false; progress = 0; return false; }
    if (!armed) return false;
    if (!down) { down = true; start = now; }
    uint32_t elapsed = now - start;
    progress = elapsed >= 1000 ? 24 : elapsed * 24 / 1000;
    if (elapsed < 1000) return false;
    armed = false;
    return true;
  }
  bool touching() const { return down; }
  uint8_t progress = 0;
 private:
  bool armed = false, down = false;
  uint32_t start = 0, previous = 0;
};
