#ifndef CROSS_CALL_LOOP_H
#define CROSS_CALL_LOOP_H

#include <stdint.h>

enum {
    LOOP_OK = 0,
    LOOP_BAD_ARGS = 1,
    LOOP_DIV_ZERO = 2,
    LOOP_CALLBACK_ERR = 3
};

enum {
    LOOP_INT_AFFINE = 0,
    LOOP_INT_RECURRENCE = 1,
    LOOP_INT_FLOORDIV = 2
};

enum {
    LOOP_DIV_INVARIANT = 0,
    LOOP_DIV_CONST7 = 1,
    LOOP_DIV_ARRAY = 2
};

enum {
    LOOP_FP_VECTOR_CLAMP = 0,
    LOOP_FP_ORDERED_SUM = 1,
    LOOP_FP_SELECT = 2
};

enum {
    LOOP_CALL_PURE_HOIST = 0,
    LOOP_CALL_STATEFUL_EFFECT = 1,
    LOOP_CALL_CALLBACK = 2
};

typedef struct {
    const int64_t *src;
    const int64_t *aux;
    int64_t *dst;
    int64_t mul;
    int64_t add;
    int64_t divisor;
    int64_t clamp_lo;
    int64_t clamp_hi;
    int64_t init_acc;
    uint32_t n;
    uint32_t passes;
    uint32_t mode;
    uint32_t div_kind;
} LoopIntIn;

typedef struct {
    uint64_t main_sum;
    uint64_t aux_sum;
    int64_t final_acc;
    uint32_t completed;
    uint32_t fault_pass;
} LoopIntOut;

typedef struct {
    const double *a;
    const double *b;
    const double *c;
    double *dst;
    double alpha;
    double beta;
    double lo;
    double hi;
    double init_sum;
    uint32_t n;
    uint32_t passes;
    uint32_t mode;
    uint32_t pad;
} LoopFpIn;

typedef struct {
    double ordered_sum;
    uint64_t bit_sum;
    uint64_t bit_xor;
    uint64_t count;
} LoopFpOut;

typedef struct {
    int64_t key;
    int64_t val;
    double weight;
    uint32_t tag;
    uint32_t flags;
} LoopRecord;

typedef struct {
    int64_t scale;
    int64_t bias;
    int64_t divisor;
    int64_t clamp_lo;
    int64_t clamp_hi;
    double gain;
} LoopParams;

typedef struct {
    int64_t acc;
    int64_t count;
    double wsum;
    uint64_t events;
} LoopState;

typedef uint32_t (*LoopCallback)(LoopRecord *rec, LoopParams *params, LoopState *state);

typedef struct {
    LoopRecord *recs;
    LoopParams *params;
    LoopState *state;
    LoopCallback callback;
    uint32_t n;
    uint32_t passes;
    uint32_t mode;
    uint32_t pad;
} LoopCallIn;

typedef struct {
    uint64_t digest;
    uint32_t completed;
    uint32_t fault_pass;
} LoopCallOut;

uint32_t loop_int_pipeline(const LoopIntIn *in, LoopIntOut *out);
uint32_t loop_fp_blend(const LoopFpIn *in, LoopFpOut *out);
uint32_t loop_cross_call(const LoopCallIn *in, LoopCallOut *out);

#endif
