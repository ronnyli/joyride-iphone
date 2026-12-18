#pragma once

#include <stdint.h>

// US keyboard layout. Both glyphs in a pair use the same HID usage.
inline uint8_t hidUsage(char c, bool *shift) {
  *shift = c >= 'A' && c <= 'Z';
  if (*shift) return 0x04 + c - 'A';
  if (c >= 'a' && c <= 'z') return 0x04 + c - 'a';
  if (c == ' ') return 0x2c;
  if (c == '\n') return 0x28;
  if (c == '\t') return 0x2b;

  struct Pair { char plain, shifted; uint8_t usage; };
  static const Pair keys[] = {
    {'1','!',0x1e}, {'2','@',0x1f}, {'3','#',0x20}, {'4','$',0x21}, {'5','%',0x22},
    {'6','^',0x23}, {'7','&',0x24}, {'8','*',0x25}, {'9','(',0x26}, {'0',')',0x27},
    {'-','_',0x2d}, {'=','+',0x2e}, {'[','{',0x2f}, {']','}',0x30}, {'\\','|',0x31},
    {';',':',0x33}, {'\'','"',0x34}, {0x60,'~',0x35}, {',','<',0x36}, {'.','>',0x37}, {'/','?',0x38}
  };
  for (const Pair &key : keys) {
    if (c == key.plain || c == key.shifted) {
      *shift = c == key.shifted;
      return key.usage;
    }
  }
  return 0;
}
