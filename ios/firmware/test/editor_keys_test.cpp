// Host test for the Joyride `editor_key` allowlist.
//
//   firmware/test/run.sh
//
// It includes the real header the firmware compiles and checks the actual
// mapping, not a copy of it. The expectations below are written as raw HID
// numbers on purpose: if a modifier bit or a usage in editor_keys.h changes,
// the build of this test is what notices.
//
// Build with ASan and UBSan so the bounded length check is proven rather than
// asserted in prose.

#include "../joyride-hands/editor_keys.h"

#include <cstdio>
#include <cstring>

static int failures = 0;
static int checks = 0;

#define CHECK(condition)                                                        \
  do {                                                                          \
    ++checks;                                                                   \
    if (!(condition)) {                                                         \
      ++failures;                                                               \
      std::printf("FAIL %s:%d  %s\n", __FILE__, __LINE__, #condition);          \
    }                                                                           \
  } while (0)

#define CHECK_KEY(keyName, expectModifiers, expectUsage)                     \
  do {                                                                          \
    ++checks;                                                                   \
    const EditorKey *found = findEditorKey(keyName);                            \
    if (found == nullptr) {                                                     \
      ++failures;                                                               \
      std::printf("FAIL %s:%d  findEditorKey(%s) refused an allowlisted key\n", \
                  __FILE__, __LINE__, keyName);                                 \
    } else if (found->modifiers != static_cast<uint8_t>(expectModifiers) ||     \
               found->usage != static_cast<uint8_t>(expectUsage) ||            \
               std::strcmp(found->name, keyName) != 0) {                        \
      ++failures;                                                               \
      std::printf("FAIL %s:%d  %s -> 0x%02X/0x%02X, expected 0x%02X/0x%02X\n",   \
                  __FILE__, __LINE__, keyName, found->modifiers, found->usage,  \
                  (unsigned)(expectModifiers), (unsigned)(expectUsage));        \
    }                                                                           \
  } while (0)

#define CHECK_REFUSED(name)                                                     \
  do {                                                                          \
    ++checks;                                                                   \
    if (findEditorKey(name) != nullptr) {                                       \
      ++failures;                                                               \
      std::printf("FAIL %s:%d  findEditorKey(%s) accepted a key outside the "   \
                  "allowlist\n", __FILE__, __LINE__, (name));                   \
    }                                                                           \
  } while (0)

// The whole contract. HID modifiers: 0x02 left shift, 0x04 left option,
// 0x08 left command. Usages: a 0x04, c 0x06, v 0x19, x 0x1B, z 0x1D,
// space 0x2C, backspace 0x2A, forward delete 0x4C, home 0x4A, end 0x4D,
// right 0x4F, left 0x50, down 0x51, up 0x52.
static void testAllowlist() {
  // Clipboard and history: `ctrl+` is Command on iOS.
  CHECK_KEY("ctrl+a", 0x08, 0x04);          // Command A
  CHECK_KEY("ctrl+z", 0x08, 0x1D);          // Command Z
  CHECK_KEY("ctrl+shift+z", 0x0A, 0x1D);    // Command Shift Z
  CHECK_KEY("ctrl+c", 0x08, 0x06);
  CHECK_KEY("ctrl+x", 0x08, 0x1B);
  CHECK_KEY("ctrl+v", 0x08, 0x19);

  // Editing keys: no modifier, one keycode.
  CHECK_KEY("BackSpace", 0x00, 0x2A);
  CHECK_KEY("Delete", 0x00, 0x4C);          // forward delete, not backspace
  CHECK_KEY("Home", 0x00, 0x4A);
  CHECK_KEY("End", 0x00, 0x4D);

  // Character motion, and the same motion extending a selection.
  CHECK_KEY("Left", 0x00, 0x50);
  CHECK_KEY("Right", 0x00, 0x4F);
  CHECK_KEY("Up", 0x00, 0x52);
  CHECK_KEY("Down", 0x00, 0x51);
  CHECK_KEY("shift+Left", 0x02, 0x50);
  CHECK_KEY("shift+Right", 0x02, 0x4F);
  CHECK_KEY("shift+Up", 0x02, 0x52);
  CHECK_KEY("shift+Down", 0x02, 0x51);
  CHECK_KEY("shift+Home", 0x02, 0x4A);
  CHECK_KEY("shift+End", 0x02, 0x4D);

  // Word motion: Joyride's `ctrl+` on an arrow is Option on iOS.
  CHECK_KEY("ctrl+Left", 0x04, 0x50);
  CHECK_KEY("ctrl+Right", 0x04, 0x4F);
  CHECK_KEY("ctrl+shift+Left", 0x06, 0x50);
  CHECK_KEY("ctrl+shift+Right", 0x06, 0x4F);

  // Document motion: `ctrl+Home/End` is Command+Up/Down on iOS.
  CHECK_KEY("ctrl+Home", 0x08, 0x52);
  CHECK_KEY("ctrl+End", 0x08, 0x51);
  CHECK_KEY("ctrl+shift+Home", 0x0A, 0x52);
  CHECK_KEY("ctrl+shift+End", 0x0A, 0x51);

}

// A table with a hole, a duplicate or a fat finger is a firmware bug even when
// every individual lookup still answers.
static void testTableShape() {
  CHECK(EDITOR_KEY_COUNT == 28);
  CHECK(EDITOR_KEY_COUNT == sizeof(EDITOR_KEYS) / sizeof(EDITOR_KEYS[0]));

  for (size_t i = 0; i < EDITOR_KEY_COUNT; ++i) {
    const EditorKey &key = EDITOR_KEYS[i];
    CHECK(editorKeyIsValid(key));
    CHECK(key.name != nullptr && key.name[0] != '\0');
    CHECK(std::strlen(key.name) <= EDITOR_KEY_MAX_NAME);
    // One keycode per report, so a chord can never be half-sent.
    CHECK(key.usage != 0);
    // Only the four defined modifier bits may appear.
    CHECK((key.modifiers & ~0x0E) == 0);
    // Control is never emitted: Command+A selects, Control+A moves to line start.
    CHECK((key.modifiers & 0x01) == 0);
    CHECK((key.modifiers & 0x10) == 0 && (key.modifiers & 0x20) == 0);
    CHECK((key.modifiers & 0x40) == 0 && (key.modifiers & 0x80) == 0);
    // No name may appear twice: the first match would silently win.
    for (size_t j = i + 1; j < EDITOR_KEY_COUNT; ++j) {
      CHECK(std::strcmp(key.name, EDITOR_KEYS[j].name) != 0);
    }
  }
}

static void testUnknownKeys() {
  // Keys a desktop client might want, that this contract does not carry.
  const char *unknown[] = {
    "ctrl+q", "ctrl+w", "ctrl+s", "ctrl+f", "ctrl+y", "ctrl+n", "ctrl+t",
    "Escape", "Return", "Enter", "Tab", "F1", "F9", "PageUp", "PageDown",
    "Insert", "ForwardDelete", "forward_delete", "Space", "space",
    "cmd+a", "command+a", "meta+a", "super+a", "control+a", "alt+Left",
    "option+Left", "ctrl+option+Left", "ctrl+Up", "ctrl+Down",
    "shift+space", "select_all", "undo", "redo", "copy", "cut", "paste", "back",
    "spotlight", "Spotlight", "cmd+space",
    "home", "end", "left", "right", "up", "down", "backspace", "delete",
  };
  for (const char *name : unknown) CHECK_REFUSED(name);
}

static void testAmbiguousAndInvalid() {
  // Case is part of the name: `ctrl+A` is not `ctrl+a`, and a lenient lookup is
  // how a firmware drift turns into the wrong keystroke.
  CHECK_REFUSED("CTRL+A");
  CHECK_REFUSED("Ctrl+A");
  CHECK_REFUSED("ctrl+Shift+z");
  CHECK_REFUSED("CTRL+SHIFT+Z");

  // Malformed chords.
  CHECK_REFUSED("ctrl+");       // no key
  CHECK_REFUSED("+a");          // no modifier
  CHECK_REFUSED("ctrl+a+");     // trailing separator
  CHECK_REFUSED("ctrl++a");     // doubled separator
  CHECK_REFUSED("ctrl+a+b");    // two keys, ambiguous
  CHECK_REFUSED("ctrl+ctrl+a"); // doubled modifier, ambiguous
  CHECK_REFUSED("shift+shift+Left");
  CHECK_REFUSED("++");
  CHECK_REFUSED("+");
  CHECK_REFUSED(" ");

  // Whitespace and padding are not trimmed: one name, exact bytes.
  CHECK_REFUSED("ctrl +a");
  CHECK_REFUSED("ctrl+ a");
  CHECK_REFUSED("ctrl+a ");
  CHECK_REFUSED(" ctrl+a");
  CHECK_REFUSED("ctrl+a\n");
  CHECK_REFUSED("\tLeft");
  CHECK_REFUSED("Left ");

  // Empty, null, and anything longer than the contract.
  CHECK_REFUSED("");
  CHECK(findEditorKey(nullptr) == nullptr);

  char exactlyMax[EDITOR_KEY_MAX_NAME + 2];
  std::memset(exactlyMax, 'x', EDITOR_KEY_MAX_NAME + 1);
  exactlyMax[EDITOR_KEY_MAX_NAME + 1] = '\0';
  CHECK(findEditorKey(exactlyMax) == nullptr);

  // A buffer with no terminator at all must not be read past the bound. It is
  // larger than the bound, so a correct implementation never runs off the end;
  // ASan turns a mistake here into a crash rather than a silent pass.
  char unterminated[128];
  std::memset(unterminated, 'y', sizeof(unterminated));
  CHECK(findEditorKey(unterminated) == nullptr);

  // The bound itself: a legitimate C string of exactly the maximum length.
  char longest[EDITOR_KEY_MAX_NAME + 1];
  std::memset(longest, 'x', EDITOR_KEY_MAX_NAME);
  longest[EDITOR_KEY_MAX_NAME] = '\0';
  CHECK(findEditorKey(longest) == nullptr);
}

int main() {
  testAllowlist();
  testTableShape();
  testUnknownKeys();
  testAmbiguousAndInvalid();

  if (failures == 0) {
    std::printf("editor_keys: %d checks passed\n", checks);
    return 0;
  }
  std::printf("editor_keys: %d of %d checks FAILED\n", failures, checks);
  return 1;
}
