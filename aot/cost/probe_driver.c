// Trusted, generated SysV probes only. One guarded page reused for every case.
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

typedef void (*probe_fn)(unsigned char *, uint64_t *, uint64_t);
extern probe_fn const probes[];
extern const uint64_t probe_count;

int main(void) {
    if (sysconf(_SC_PAGESIZE) != 4096 || probe_count != 256) return 2;
    if (fwrite(probes, sizeof *probes, probe_count, stdout) != probe_count) return 4;
    unsigned char *base = mmap(NULL, 3*4096, PROT_NONE, MAP_ANONYMOUS | MAP_PRIVATE, -1, 0);
    if (base == MAP_FAILED || mprotect(base+4096, 4096, PROT_READ | PROT_WRITE)) return 3;
    unsigned char *page = base + 4096;
    uint64_t state[9];
    const unsigned counts[] = {1, 2, 17};
    for (unsigned i = 0; i < probe_count; i++) {
        for (unsigned j = 0; j < sizeof counts / sizeof *counts; j++) {
            memset(page, 0xa5, 4096);
            for (unsigned k = 0; k < 9; k++) state[k] = 0x1020304050607081ULL + 2*k;
            probes[i](page, state, counts[j]);
            if (fwrite(state, sizeof state, 1, stdout) != 1 ||
                fwrite(page, 4096, 1, stdout) != 1) return 4;
        }
    }
    return fflush(stdout) || munmap(base, 3*4096);
}
