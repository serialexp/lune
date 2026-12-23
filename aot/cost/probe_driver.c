// Trusted, generated SysV probes only. One guarded region reused for every case.
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

typedef void (*probe_fn)(unsigned char *, uint64_t *, uint64_t);
extern probe_fn const probes[];
extern const uint64_t probe_count;

#ifdef INTERACTIONS
#define REGION 8192
#else
#define REGION 4096
#define EXPECTED_COUNT 256
#endif
#define MAPPING (REGION + 2*4096)

struct input {
    probe_fn fn;
    unsigned char *page;
    uint64_t state[9];
};

static void reset(struct input *input) {
#ifdef INTERACTIONS
    for (unsigned i = 0; i < REGION; i++) input->page[i] = (unsigned char)(i + (i >> 8));
    for (unsigned i = 0; i < 32; i++) input->page[128+i] = 15 - i%16;
#else
    memset(input->page, 0xa5, REGION);
#endif
    for (unsigned k = 0; k < 9; k++) input->state[k] = 0x1020304050607081ULL + 2*k;
}

static void run_probe(unsigned n, void *ctx) {
    struct input *input = ctx;
    input->fn(input->page, input->state, n);
}

static int output(struct input *input) {
    return fwrite(input->state, sizeof input->state, 1, stdout) != 1 ||
           fwrite(input->page, REGION, 1, stdout) != 1;
}

#ifdef TIMED
#include "measure.h"

static int number(const char *s, int limit) {
    char *end;
    long n = strtol(s, &end, 10);
    if (!*s || *end || n < 0 || n >= limit) exit(2);
    return (int)n;
}

static int timed(char **args, struct input *input) {
    cpu_set_t mask;
    if (sched_getaffinity(0, sizeof mask, &mask) || CPU_COUNT(&mask) != 1) return 2;
    int index = number(args[0], probe_count);
    int disabled = number(args[1], 2);
    int sibling = strcmp(args[2], "-1") ? number(args[2], CPU_SETSIZE) : -1;
    if (sibling >= 0 && CPU_ISSET(sibling, &mask)) return 2;
    input->fn = probes[index];
    control(4000000, 1);
    reset(input);
    run_probe(1000000, input);
    sample(4000000, 1, disabled, sibling, run_chain, NULL);
    reset(input);
    sample(1000001, 0, disabled, sibling, run_probe, input);
    printf("%d %p %p\n", index, (void *)input->fn, (void *)input->page);
    return output(input);
}
#endif

int main(int argc, char **argv) {
    if (sysconf(_SC_PAGESIZE) != 4096 || probe_count != EXPECTED_COUNT) return 2;
    unsigned char *base = mmap(NULL, MAPPING, PROT_NONE, MAP_ANONYMOUS | MAP_PRIVATE, -1, 0);
    if (base == MAP_FAILED || mprotect(base+4096, REGION, PROT_READ | PROT_WRITE)) return 3;
    struct input input = {.page = base + 4096};
#ifdef TIMED
    if (argc == 4) return timed(argv+1, &input) || fflush(stdout) || munmap(base, MAPPING);
#else
    (void)argv;
#endif
    if (argc != 1) return 2;
    if (fwrite(probes, sizeof *probes, probe_count, stdout) != probe_count) return 4;
    const unsigned counts[] = {1, 2, 17};
    for (unsigned i = 0; i < probe_count; i++) {
        for (unsigned j = 0; j < sizeof counts / sizeof *counts; j++) {
            input.fn = probes[i];
            reset(&input);
            run_probe(counts[j], &input);
            if (output(&input)) return 4;
        }
    }
    return fflush(stdout) || munmap(base, MAPPING);
}
