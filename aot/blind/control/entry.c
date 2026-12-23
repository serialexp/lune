// Non-blind correctness control. Never include this file in a model packet.
#include "codec.h"
#include <string.h>
int decode(const uint8_t *w, size_t len, uint32_t *v, size_t n) {
    if (len < 2 || n != (size_t)w[0]*256+w[1] || len != 2+4*n) return 0;
    for (size_t i = 0; i < n; ++i) {
        uint32_t x = 0;
        for (size_t j = 0; j < 4; ++j) x = x*256 + w[2+4*i+j];
        v[i] = x;
    }
    return 1;
}
int encode(const uint32_t *v, size_t n, uint8_t *w, size_t len) {
    if (n > 65535 || len != 2+4*n) return 0;
    w[0] = n / 256;
    w[1] = n % 256;
    for (size_t i = 0; i < n; ++i)
        for (size_t j = 0; j < 4; ++j) w[2+4*i+j] = v[i] >> (24-8*j);
    return 1;
}
int round_trip(uint8_t *w, uint32_t *v, uint8_t *out, uint32_t left, uint64_t *sum) {
    w[2] = left;
    if (!decode(w,42,v,10) || !encode(v,10,out,42) || memcmp(w,out,42)) return 0;
    *sum = (*sum + v[0]) % 1000000007;
    return 1;
}
