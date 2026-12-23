#include "codec.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "check failed: %s\n", #x); exit(1); } } while (0)
#define MOD 1000000007ULL
static uint32_t state;
static uint32_t next(void) {
    state ^= state << 13;
    state ^= state >> 17;
    state ^= state << 5;
    return state;
}

// Independent oracle: byte arithmetic, never one contestant function as
// the expected result of another.
static void pack(uint8_t *w, const uint32_t *v, size_t n) {
    w[0] = n >> 8;
    w[1] = n;
    for (size_t i = 0; i < n; ++i)
        for (int j = 0; j < 4; ++j)
            w[2 + 4*i + j] = v[i] >> (24 - 8*j);
}

static size_t span, page;
static uint8_t *guarded(void) {
    uint8_t *base = mmap(NULL, span + 2*page, PROT_NONE,
                         MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(base != MAP_FAILED);
    CHECK(!mprotect(base + page, span, PROT_READ | PROT_WRITE));
    return base + page;
}
static void release(uint8_t *p) { CHECK(!munmap(p - page, span + 2*page)); }

static uint32_t expected[65536];
static uint8_t bytes[2 + 4*65536];
static void verify(void) {
    page = sysconf(_SC_PAGESIZE);
    span = (sizeof bytes / page + 1) * page;
    uint8_t *a = guarded(), *b = guarded(), *c = guarded();
    const uint32_t edges[] = {0, 1, 0x7fffffff, 0x80000000, 0xffffffff, 0x01020304};
    for (size_t test = 0; test < 80; ++test) {
        size_t n = test < 34 ? test : test == 34 ? 65535 : test < 44 ? 10 : next() % 65536;
        size_t len = 2 + 4*n;
        for (size_t i = 0; i < n; ++i)
            expected[i] = test < 35 && i < 6 ? edges[i] : next();
        pack(bytes, expected, n);
        for (int side = 0; side < 3; ++side) {
            size_t off = side == 0 ? 0 : side == 1 ? span-len : 1;
            uint8_t *wire = a + off, *out = c + off;
            uint32_t *v = (void *)(b + (side == 0 ? 0 : side == 1 ? span-4*n : 4));
            memcpy(wire, bytes, len);
            memset(v, 0xad, 4*n);
            CHECK(decode(wire, len, v, n) == 1);
            CHECK(!memcmp(v, expected, 4*n) && !memcmp(wire, bytes, len));
            memset(out, 0xcd, len);
            CHECK(encode(v, n, out, len) == 1);
            CHECK(!memcmp(out, bytes, len) && !memcmp(v, expected, 4*n));
        }
    }
    for (size_t len = 0; len <= 43; ++len) {
        if (len == 42) continue;
        uint8_t *wire = a + span - len;
        memset(wire, 0, len);
        if (len >= 2) wire[1] = 10;
        uint32_t *v = (void *)b;
        memset(v, 0xaa, 40);
        memcpy(bytes, wire, len);
        CHECK(decode(wire, len, v, 10) == 0);
        CHECK(!memcmp(wire, bytes, len));
        for (int i = 0; i < 40; ++i) CHECK(b[i] == 0xaa);
        memset(wire, 0xbb, len);
        CHECK(encode(v, 10, wire, len) == 0);
        for (int i = 0; i < 40; ++i) CHECK(b[i] == 0xaa);
        for (size_t i = 0; i < len; ++i) CHECK(wire[i] == 0xbb);
    }
    pack(a, expected, 10);
    memset(b, 0xaa, span);
    CHECK(decode(a, 42, (void *)b, 11) == 0);
    CHECK(decode(a, 42, (void *)b, 0) == 0);
    CHECK(decode(a, 42, (void *)b, 9) == 0);
    a[1] = 9;
    CHECK(decode(a, 42, (void *)b, 10) == 0);
    CHECK(encode(expected, 65536, b, sizeof bytes) == 0);
    CHECK(encode(expected, 65536, b, 2) == 0);
    for (size_t i = 0; i < span; ++i) CHECK(b[i] == 0xaa);
    for (size_t i = 0; i < 2048; ++i) {
        size_t off = i % 3 == 0 ? span-42 : i % 3;
        uint32_t *v = (void *)(b + (i % 3 == 0 ? span-40 : 4*off));
        uint32_t left = next() | 1U;
        if (i % 2) --left;
        if (!left) left = 256;
        uint64_t sum = next() % MOD;
        for (int j = 0; j < 10; ++j) expected[j] = next();
        pack(a + off, expected, 10);
        expected[0] = (expected[0] & 0xffffff) | (left << 24);
        pack(bytes, expected, 10);
        uint64_t want = (sum + expected[0]) % MOD;
        memset(c + off, 0xcd, 42);
        memset(v, 0xad, 40);
        CHECK(round_trip(a + off, v, c + off, left, &sum) == 1);
        CHECK(sum == want && !memcmp(v, expected, 40));
        CHECK(!memcmp(a + off, bytes, 42) && !memcmp(c + off, bytes, 42));
    }
    release(a); release(b); release(c);
}

static uint64_t now(void) {
    struct timespec t;
    CHECK(!clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t));
    return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}
static uint64_t batch(int mode, unsigned count) {
    _Alignas(64) uint8_t wire[42], out[42];
    _Alignas(64) uint32_t values[10];
    for (int i = 0; i < 10; ++i) values[i] = expected[i] = i+1;
    pack(wire, expected, 10);
    memset(out, 0, 42);
    uint64_t sum = 0;
    if (mode == 0) memset(values, 0, 40);
    uint64_t start = now();
    switch (mode) {
    case 0:
        for (unsigned i = count; i; --i) CHECK(decode(wire, 42, values, 10) == 1);
        break;
    case 1:
        for (unsigned i = count; i; --i) CHECK(encode(values, 10, out, 42) == 1);
        break;
    case 2:
        for (unsigned i = count; i; --i) CHECK(round_trip(wire, values, out, i, &sum) == 1);
        break;
    }
    uint64_t elapsed = now() - start;
    if (mode == 2) {
        CHECK(sum == (count == 50000 ? 981878781 : 20553769));
        expected[0] |= 1U << 24;
    }
    pack(bytes, expected, 10);
    CHECK(!memcmp(wire, bytes, 42) && !memcmp(values, expected, 40));
    if (mode != 0) CHECK(!memcmp(out, bytes, 42));
    return elapsed;
}
int main(int argc, char **argv) {
    const struct rlimit no_children = {0, 0};
    CHECK(!setrlimit(RLIMIT_NPROC, &no_children));
    CHECK(argc == 2);
    state = strtoul(argv[1], NULL, 10);
    CHECK(state);
    verify();
    for (unsigned n = 50000; n <= 1000000; n *= 20)
        for (int rep = 0; rep < 14; ++rep)
            for (int i = 0; i < 3; ++i) {
                int mode = (i + rep) % 3;
                uint64_t elapsed = batch(mode, n);
                if (rep) printf("%u %d %lu\n", n, mode, elapsed);
            }
    return 0;
}
