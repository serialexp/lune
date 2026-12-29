#ifndef RECORD_SHAPE_H
#define RECORD_SHAPE_H
#include <stdint.h>

typedef struct {
    uint64_t n;
    int64_t seed;
    double factor;
    int64_t probe;
    uint32_t passes;
    uint32_t flags;
} RetainedIn;

typedef struct {
    int64_t sum_id;
    int64_t sum_weight;
    int64_t sum_bonus;
    uint64_t bonus_count;
    uint64_t active_count;
    double sum_scale;
    int64_t probe_id;
    int64_t probe_weight;
    double probe_scale;
    int64_t probe_bonus;
    uint8_t probe_present;
    uint8_t probe_active;
    uint8_t probe_bonus_present;
    uint8_t pad[5];
} RetainedOut;

typedef struct {
    uint64_t n;
    int64_t seed;
    double factor;
    uint32_t mode;
    uint32_t pad;
} ChurnIn;

typedef struct {
    int64_t sum_int;
    uint64_t bonus_count;
    uint64_t active_count;
    double sum_scale;
    double last_scale;
} ChurnOut;

enum {
    RECORD_OK = 0,
    RECORD_OVERFLOW = 1,
    RECORD_BAD_ARGS = 2,
    RECORD_OOM = 3
};

uint32_t record_retained(const RetainedIn *in, RetainedOut *out);
uint32_t record_churn(const ChurnIn *in, ChurnOut *out);
#endif
