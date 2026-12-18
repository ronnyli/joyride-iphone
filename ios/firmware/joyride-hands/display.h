#pragma once
#include <stdint.h>

// Panel transitions are nonblocking so touch samples continue throughout wake.
class DisplayWindow {
 public:
  enum Action { Sleep, Wake, Show, Draw, Wait };
  Action update(uint32_t now, bool activity, bool ready) {
    if (phase == Boot) {
      phase = Waking;
      lastActivity = now;
      return Wake;
    }
    if (activity) lastActivity = now;
    const bool wanted = now - lastActivity < 8000;
    if (phase == On && !wanted) {
      phase = Off;
      changed = now;
      return Sleep;
    }
    if (phase == Off && wanted && now - changed >= 120) {
      phase = Waking;
      changed = now;
      return Wake;
    }
    if (phase == Waking && ready) {
      phase = On;
      return Show;
    }
    return phase == On ? Draw : Wait;
  }
 private:
  enum { Boot, On, Off, Waking } phase = Boot;
  uint32_t lastActivity = 0, changed = 0;
};
