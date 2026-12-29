#ifndef CALL_CLOSURE_V1_H
#define CALL_CLOSURE_V1_H

#include <stdint.h>

enum {
    CLOSURE_OK = 0,
    CLOSURE_OVERFLOW = 1,
    CLOSURE_BAD_ARGS = 2,
    CLOSURE_OOM = 3,
    CLOSURE_CALL_ERR = 4
};

typedef struct {
    uint64_t steps;
    uint64_t m;
    int64_t seed;
    double factor;
    int64_t probe;
    uint32_t rounds;
    uint32_t flags;
} DispatchIn;

typedef struct {
    int64_t sum_acc;
    int64_t sum_limit;
    uint64_t total_hits;
    double sum_scale;
    int64_t probe_acc;
    double probe_scale;
    uint64_t probe_hits;
    uint64_t fault_step;
    uint8_t probe_present;
    uint8_t pad[7];
} DispatchOut;

typedef struct {
    uint64_t tail_steps;
    uint64_t n;
    int64_t seed;
    double factor;
    uint32_t mode;
    uint32_t pad;
} RecurseIn;

typedef struct {
    int64_t tail_sum;
    int64_t tail_peak;
    double tail_scale;
    int64_t tree_sum;
    int64_t tree_peak;
    double tree_scale;
} RecurseOut;

uint32_t closure_dispatch(const DispatchIn *in, DispatchOut *out);
uint32_t closure_recurse(const RecurseIn *in, RecurseOut *out);

#endif
