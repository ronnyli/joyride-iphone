#pragma once
#include "nvs.h"
#include "esp_random.h"

namespace Enrollment {
static nvs_handle_t store;
static uint8_t key[32], owner[7];
static bool pinned = false;

static bool setup() {
  if (nvs_open("joyride", NVS_READWRITE, &store) != ESP_OK) return false;
#if JOYRIDE_CLEAR_BONDS
  if (nvs_erase_all(store) != ESP_OK || nvs_commit(store) != ESP_OK) return false;
  Serial.println("Restore normal firmware to enroll");
  return false;
#endif
  size_t len = sizeof key;
  esp_err_t result = nvs_get_blob(store, "key", key, &len);
  if (result == ESP_ERR_NVS_NOT_FOUND) {
    // A new board has no command service until a trusted Mac provisions it.
    // The USB receiver is never serviced again after the key is committed.
    const uint32_t start = millis();
    while (uint32_t(millis() - start) < 180000) {
      Serial.println("Joyride awaiting setup");
      uint8_t data[68], digest[32];
      if (Serial.available() >= int(sizeof data) &&
          Serial.readBytes(data, sizeof data) == sizeof data && !memcmp(data, "JRY2", 4) &&
          mbedtls_md(mbedtls_md_info_from_type(MBEDTLS_MD_SHA256), data, 36, digest) == 0 &&
          !memcmp(data+36, digest, 32)) {
        if (nvs_set_blob(store, "key", data+4, 32) != ESP_OK || nvs_commit(store) != ESP_OK) return false;
        memcpy(key, data+4, 32);
        Serial.println("Joyride setup complete");
        return true;
      }
      delay(250);
    }
    return false;
  }
  if (result != ESP_OK || len != sizeof key) return false;
  len = sizeof owner;
  result = nvs_get_blob(store, "owner", owner, &len);
  if (result == ESP_ERR_NVS_NOT_FOUND) return true;
  pinned = result == ESP_OK && len == sizeof owner;
  return pinned;
}

static bool allowed(const NimBLEConnInfo &peer, bool bind = false) {
  if (!peer.isEncrypted() || !peer.isBonded()) return false;
  auto address = peer.getIdAddress();
  uint8_t id[7] = {address.getType()};
  memcpy(id+1, address.getVal(), 6);
  // A provisioned board accepts the first phone that proves it has the key, and
  // pins it. There is no deadline: the key, not a timer, is what gates access.
  if (pinned) return memcmp(owner, id, 7) == 0;
  if (bind) {
    if (nvs_set_blob(store, "owner", id, 7) != ESP_OK || nvs_commit(store) != ESP_OK) return false;
    memcpy(owner, id, 7);
    pinned = true;
  }
  return true;
}
}
