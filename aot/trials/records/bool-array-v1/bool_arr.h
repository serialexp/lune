#ifndef BOOL_ARR_H
#define BOOL_ARR_H

#include <stdint.h>

enum {
    BA_ABSENT = 0,
    BA_FALSE  = 1,
    BA_TRUE   = 2,
};

enum {
    BA_OK       = 0,
    BA_BAD_ARGS = 1,
    BA_OOM      = 2,
};

enum {
    BA_OP_READ   = 0,
    BA_OP_WRITE  = 1,
    BA_OP_BORDER = 2,
};

enum {
    BA_CHURN_VARY_SIZE   = 1u << 0,
    BA_CHURN_CLEAR_HOLES = 1u << 1,
    BA_CHURN_OOM_PROBE   = 1u << 2,
};

typedef struct {
    uint32_t start;
    uint32_t stop;
    uint32_t val;
    uint32_t pad;
} BaFillCmd;

typedef struct {
    int64_t  index;
    uint32_t val;
    uint32_t pad;
} BaPatch;

typedef struct {
    const BaFillCmd *fills;
    const BaPatch   *patches;
    const int64_t   *queries;
    uint32_t n;
    uint32_t fill_count;
    uint32_t patch_count;
    uint32_t query_count;
} BaBulkIn;

typedef struct {
    uint64_t border;
    uint64_t true_count;
    uint64_t false_count;
    uint64_t query_digest;
    uint64_t writes;
} BaBulkOut;

typedef struct {
    uint32_t start;
    uint32_t stop;
    uint32_t step;
    uint32_t val;
    uint32_t cond_idx;
    uint32_t pad;
} BaSweep;

typedef struct {
    const BaSweep *sweeps;
    const int64_t *queries;
    uint32_t n;
    uint32_t sweep_count;
    uint32_t query_count;
    uint32_t init_val;
} BaStrideIn;

typedef struct {
    uint64_t border;
    uint64_t true_count;
    uint64_t false_count;
    uint64_t spot_digest;
    uint64_t writes;
} BaStrideOut;

typedef struct {
    int64_t  index;
    uint32_t target;
    uint32_t action;
    uint32_t val;
    uint32_t pad;
} BaDynOp;

typedef struct {
    uint64_t value;
    uint32_t status;
    uint32_t pad;
} BaDynObs;

typedef struct {
    const BaDynOp *ops;
    BaDynObs      *obs;
    uint32_t seqs;
    uint32_t count;
} BaDynIn;

typedef struct {
    uint32_t rounds;
    uint32_t max_n;
    uint32_t strides;
    uint32_t seed;
    uint32_t flags;
    uint32_t pad;
} BaChurnIn;

typedef struct {
    uint64_t digest;
    uint64_t border_sum;
    uint64_t true_sum;
    uint64_t false_sum;
    uint64_t completed_rounds;
} BaChurnOut;

uint32_t ba_bulk_fill(const BaBulkIn *in, BaBulkOut *out);
uint32_t ba_strided_sweep(const BaStrideIn *in, BaStrideOut *out);
uint32_t ba_dynamic_ops(const BaDynIn *in);
uint32_t ba_round_churn(const BaChurnIn *in, BaChurnOut *out);

#endif
