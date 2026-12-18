#pragma once
#include <stdint.h>
#include <string.h>
#include "mbedtls/md.h"
#include "mbedtls/gcm.h"
#include "mbedtls/platform_util.h"

// HKDF-SHA256, one 32-byte output block. Salt is the two fresh challenges.
// Frame = counter (big endian) | ciphertext | GCM tag. Direction is in the nonce.
class SecureLink {
  uint8_t key[32]{};
  uint32_t sent = 0, received = 0;
  bool valid = false;
 public:
  void clear() {
    valid = false;
    sent = received = 0;
    mbedtls_platform_zeroize(key, sizeof key);
  }

  bool begin(const uint8_t secret[32], const uint8_t challenges[32]) {
    clear();
    const auto *md = mbedtls_md_info_from_type(MBEDTLS_MD_SHA256);
    const uint8_t info[] = "joyride-board-v1\x01";
    uint8_t prk[32];
    valid = md && mbedtls_md_hmac(md, challenges, 32, secret, 32, prk) == 0 &&
      mbedtls_md_hmac(md, prk, 32, info, sizeof(info)-1, key) == 0;
    mbedtls_platform_zeroize(prk, sizeof prk);
    return valid;
  }

  bool seal(const uint8_t *body, size_t len, uint8_t *frame, size_t capacity) {
    if (!valid || sent == UINT32_MAX || len > 492 || len + 20 > capacity) return false;
    uint8_t iv[12] = {2};
    ++sent;
    for (int i = 0; i < 4; ++i) frame[i] = iv[8+i] = sent >> (24 - 8*i);
    mbedtls_gcm_context gcm;
    mbedtls_gcm_init(&gcm);
    bool ok = mbedtls_gcm_setkey(&gcm, MBEDTLS_CIPHER_ID_AES, key, 256) == 0 &&
      mbedtls_gcm_crypt_and_tag(&gcm, MBEDTLS_GCM_ENCRYPT, len, iv, 12, nullptr, 0,
                                body, frame+4, 16, frame+4+len) == 0;
    mbedtls_gcm_free(&gcm);
    return ok;
  }

  bool open(const uint8_t *frame, size_t size, uint8_t *body, size_t capacity) {
    if (!valid || size <= 20 || size > 512 || size-20 > capacity) return false;
    uint8_t iv[12] = {1};
    memcpy(iv+8, frame, 4);
    uint32_t seq = 0;
    for (int i = 0; i < 4; ++i) seq = (seq << 8) | frame[i];
    if (seq <= received) return false;
    mbedtls_gcm_context gcm;
    mbedtls_gcm_init(&gcm);
    bool ok = mbedtls_gcm_setkey(&gcm, MBEDTLS_CIPHER_ID_AES, key, 256) == 0 &&
      mbedtls_gcm_auth_decrypt(&gcm, size-20, iv, 12, nullptr, 0, frame+size-16, 16,
                               frame+4, body) == 0;
    mbedtls_gcm_free(&gcm);
    if (ok) received = seq;
    return ok;
  }
};
