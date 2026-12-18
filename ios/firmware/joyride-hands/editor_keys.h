#pragma once

#include <stdint.h>
#include <stddef.h>
#include <string.h>

// ── The Joyride `editor_key` contract ───────────────────────────────────────
//
// `kernel/runtime/skydive/commands.mjs` decodes an editor chord into one of a
// fixed set of canonical names: `cmd` becomes `ctrl+`, `option` becomes `ctrl+`
// on arrows, and the platform-specific names are already the general ones
// (`BackSpace`, `Delete`, `Home`, `End`, `Left`…). This header is the only place
// that translates those names into an iOS HID keyboard report.
//
// Three rules, and they are the whole contract:
//   1. Exact match only. There is no parser and no passthrough: a name that is
//      not in the table below is refused.
//   2. One name is one chord: a modifier mask and a single keycode. A report
//      never carries two keycodes, so nothing can be "half" sent.
//   3. `ctrl+` is iOS Command. Joyride says `ctrl+` because that is what the
//      desktop wire format calls the platform modifier; on a phone the same
//      intent is Command, and Control+arrow is Mission Control, which would be a
//      destructive mistake. The Control modifier is therefore never emitted.
//
// In the table below the names are exactly the strings the iOS client in
// `ios/Joyride/Hands/HandsInput.swift` will send, which are exactly the strings
// `commands.mjs` can produce. `test/editor_keys_test.cpp` pins the whole table.

// HID modifier bits, matching the keyboard report descriptor in joyride-hands.ino
// (usage 0xE0…0xE7 become bit 0…7 of report byte 0).
#define EDITOR_MOD_NONE    0x00
#define EDITOR_MOD_SHIFT   0x02  // Left Shift
#define EDITOR_MOD_OPTION  0x04  // Left Alt / Option
#define EDITOR_MOD_COMMAND 0x08  // Left GUI / Command

// HID keyboard/keypad usages.
#define EDITOR_USAGE_A         0x04
#define EDITOR_USAGE_C         0x06
#define EDITOR_USAGE_V         0x19
#define EDITOR_USAGE_X         0x1B
#define EDITOR_USAGE_Z         0x1D
#define EDITOR_USAGE_SPACE     0x2C
#define EDITOR_USAGE_BACKSPACE 0x2A
#define EDITOR_USAGE_DELETE    0x4C  // forward delete
#define EDITOR_USAGE_HOME      0x4A
#define EDITOR_USAGE_END       0x4D
#define EDITOR_USAGE_LEFT      0x50
#define EDITOR_USAGE_RIGHT     0x4F
#define EDITOR_USAGE_UP        0x52
#define EDITOR_USAGE_DOWN      0x51

struct EditorKey {
  const char *name;   // canonical Joyride name
  uint8_t modifiers;  // EDITOR_MOD_* bits
  uint8_t usage;      // one HID keycode
};

// The longest canonical name is "ctrl+shift+Right" (16). Anything longer is not
// this contract, and is refused without reading further.
#define EDITOR_KEY_MAX_NAME 24

static const EditorKey EDITOR_KEYS[] = {
  // Clipboard and history.
  {"ctrl+a",           EDITOR_MOD_COMMAND,                     EDITOR_USAGE_A},
  {"ctrl+z",           EDITOR_MOD_COMMAND,                     EDITOR_USAGE_Z},
  {"ctrl+shift+z",     EDITOR_MOD_COMMAND | EDITOR_MOD_SHIFT,  EDITOR_USAGE_Z},
  {"ctrl+c",           EDITOR_MOD_COMMAND,                     EDITOR_USAGE_C},
  {"ctrl+x",           EDITOR_MOD_COMMAND,                     EDITOR_USAGE_X},
  {"ctrl+v",           EDITOR_MOD_COMMAND,                     EDITOR_USAGE_V},

  // Editing keys.
  {"BackSpace",        EDITOR_MOD_NONE,                        EDITOR_USAGE_BACKSPACE},
  {"Delete",           EDITOR_MOD_NONE,                        EDITOR_USAGE_DELETE},
  {"Home",             EDITOR_MOD_NONE,                        EDITOR_USAGE_HOME},
  {"End",              EDITOR_MOD_NONE,                        EDITOR_USAGE_END},

  // Character motion.
  {"Left",             EDITOR_MOD_NONE,                        EDITOR_USAGE_LEFT},
  {"Right",            EDITOR_MOD_NONE,                        EDITOR_USAGE_RIGHT},
  {"Up",               EDITOR_MOD_NONE,                        EDITOR_USAGE_UP},
  {"Down",             EDITOR_MOD_NONE,                        EDITOR_USAGE_DOWN},
  {"shift+Left",       EDITOR_MOD_SHIFT,                       EDITOR_USAGE_LEFT},
  {"shift+Right",      EDITOR_MOD_SHIFT,                       EDITOR_USAGE_RIGHT},
  {"shift+Up",         EDITOR_MOD_SHIFT,                       EDITOR_USAGE_UP},
  {"shift+Down",       EDITOR_MOD_SHIFT,                       EDITOR_USAGE_DOWN},
  {"shift+Home",       EDITOR_MOD_SHIFT,                       EDITOR_USAGE_HOME},
  {"shift+End",        EDITOR_MOD_SHIFT,                       EDITOR_USAGE_END},

  // Word motion: Joyride's option arrow arrives as `ctrl+` on an arrow.
  {"ctrl+Left",        EDITOR_MOD_OPTION,                      EDITOR_USAGE_LEFT},
  {"ctrl+Right",       EDITOR_MOD_OPTION,                      EDITOR_USAGE_RIGHT},
  {"ctrl+shift+Left",  EDITOR_MOD_OPTION | EDITOR_MOD_SHIFT,   EDITOR_USAGE_LEFT},
  {"ctrl+shift+Right", EDITOR_MOD_OPTION | EDITOR_MOD_SHIFT,   EDITOR_USAGE_RIGHT},

  // Document motion: Joyride's command arrow arrives as `ctrl+Home/End`.
  {"ctrl+Home",        EDITOR_MOD_COMMAND,                     EDITOR_USAGE_UP},
  {"ctrl+End",         EDITOR_MOD_COMMAND,                     EDITOR_USAGE_DOWN},
  {"ctrl+shift+Home",  EDITOR_MOD_COMMAND | EDITOR_MOD_SHIFT,  EDITOR_USAGE_UP},
  {"ctrl+shift+End",   EDITOR_MOD_COMMAND | EDITOR_MOD_SHIFT,  EDITOR_USAGE_DOWN},

};

static const size_t EDITOR_KEY_COUNT = sizeof(EDITOR_KEYS) / sizeof(EDITOR_KEYS[0]);

// Returns the one chord `name` is allowed to become, or nullptr. Never guesses:
// an unknown, ambiguous, differently-cased or over-long name is refused.
static const EditorKey *findEditorKey(const char *name) {
  if (name == nullptr) return nullptr;
  size_t length = 0;
  while (length <= EDITOR_KEY_MAX_NAME && name[length] != '\0') ++length;
  if (length == 0 || length > EDITOR_KEY_MAX_NAME) return nullptr;
  for (size_t i = 0; i < EDITOR_KEY_COUNT; ++i) {
    if (strcmp(name, EDITOR_KEYS[i].name) == 0) return &EDITOR_KEYS[i];
  }
  return nullptr;
}

// Reports are a modifier byte and one keycode slot, so a chord with two keys or
// a modifier bit outside the defined four can never be built. Kept here so the
// table is checked where it is defined rather than only on the device.
static inline bool editorKeyIsValid(const EditorKey &key) {
  const uint8_t allowed = EDITOR_MOD_SHIFT | EDITOR_MOD_OPTION | EDITOR_MOD_COMMAND;
  return key.name != nullptr && key.name[0] != '\0' && key.usage != 0 && (key.modifiers & ~allowed) == 0;
}
