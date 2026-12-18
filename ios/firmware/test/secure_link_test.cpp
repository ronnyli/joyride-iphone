#include "../joyride-hands/secure_link.h"
#include <cassert>
#include <cstdio>

int main() {
    uint8_t key[32], challenges[32], sealed[25], body[64];
    for (int i = 0; i < 32; ++i) {
        key[i] = i;
        challenges[i] = i+32;
    }
    SecureLink link;
    assert(link.begin(key, challenges));
    assert(link.seal((const uint8_t*)"board",5,sealed,sizeof sealed));
    const uint8_t proof[] = {0x00,0x00,0x00,0x01,0x39,0xbe,0xe1,0xc2,0xf2,0x5d,0x9b,0x33,0x48,0xb7,0xfd,0x14,0xec,0x6f,0x5c,0xb6,0xfb,0x91,0xca,0xa1,0xdd};
    uint8_t request[] = {0x00,0x00,0x00,0x01,0x99,0x35,0x85,0xdb,0x97,0x3b,0x43,0x39,0x6b,0x9d,0x2f,0x4a,0xf5,0xe7,0xd6,0xf5,0xe2};
    assert(!memcmp(proof, sealed, sizeof proof));
    request[4] ^= 1;
    assert(!link.open(request, sizeof request, body, sizeof body));
    request[4] ^= 1;
    assert(link.open(request, sizeof request, body, sizeof body) && body[0] == 1);
    assert(!link.open(request, sizeof request, body, sizeof body));
    challenges[0]++;
    assert(link.begin(key, challenges));
    assert(!link.open(request, sizeof request, body, sizeof body));
    link.clear();
    assert(!link.seal(body, 1, sealed, sizeof sealed));
    puts("Board authentication vectors and rejection checks passed");
    assert(!link.open(sealed,sizeof sealed,body,sizeof body));
}
