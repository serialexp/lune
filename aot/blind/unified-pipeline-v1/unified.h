#ifndef UNIFIED_PIPELINE_V1_H
#define UNIFIED_PIPELINE_V1_H

#include <stdint.h>

enum {
    UP_OK = 0,
    UP_BAD_ARGS = 1,
    UP_OOM = 2,
    UP_KEY_NIL = 3,
    UP_KEY_NAN = 4,
    UP_DIV_ZERO = 5,
    UP_DEPTH_LIMIT = 6,
    UP_BAD_HANDLER = 7
};

enum {
    UP_NIL = 0,
    UP_I64 = 1,
    UP_F64 = 2,
    UP_BOOL = 3,
    UP_STR = 4
};

typedef struct {
    uint64_t bits;
    uint64_t tag;
} UpVal;

enum {
    UP_REC_CREATE = 0,
    UP_REC_SET_I64 = 1,
    UP_REC_SET_F64 = 2,
    UP_REC_CLEAR = 3,
    UP_REC_APPLY = 4
};

typedef struct {
    uint32_t kind;
    uint32_t id;
    uint32_t field;
    uint32_t aux;
    int64_t ival;
    double fval;
} UpRecOp;

typedef struct {
    const UpRecOp *ops;
    uint32_t count;
    uint32_t max_recs;
    uint32_t cells;
    uint32_t rounds;
} UpRecordIn;

typedef struct {
    uint64_t present_hash;
    uint64_t absent_count;
    uint64_t alias_hits;
    uint64_t cell_digest;
    uint32_t live_recs;
    uint32_t completed;
} UpRecordOut;

enum {
    UP_TBL_READ = 0,
    UP_TBL_WRITE = 1,
    UP_TBL_BORDER = 2
};

typedef struct {
    uint32_t target;
    uint32_t action;
    UpVal key;
    UpVal value;
} UpTblOp;

typedef struct {
    UpVal value;
    uint64_t status;
} UpTblObs;

typedef struct {
    const UpTblOp *ops;
    UpTblObs *obs;
    uint32_t count;
    uint32_t tables;
} UpTableIn;

enum {
    UP_ARR_STENCIL = 0,
    UP_ARR_ORDERED_RED = 1,
    UP_ARR_BACKWARD_DIFF = 2
};

typedef struct {
    const double *src;
    const double *aux;
    double *dst;
    uint32_t n;
    uint32_t passes;
    uint32_t mode;
    uint32_t pad;
    double alpha;
    double beta;
    double gamma;
    double lo;
    double hi;
    double init_acc;
} UpArrayIn;

typedef struct {
    double ordered_acc;
    uint64_t bit_sum;
    uint64_t bit_xor;
    uint64_t count;
} UpArrayOut;

enum {
    UP_NUM_POW_EXACT = 0,
    UP_NUM_POW_FRAC = 1,
    UP_NUM_INT_EDGES = 2
};

typedef struct {
    const double *xs;
    const double *ys;
    const int64_t *ia;
    const int64_t *ib;
    double *dst_f;
    int64_t *dst_i;
    uint32_t n;
    uint32_t mode;
} UpNumericIn;

typedef struct {
    uint64_t hash_f;
    uint64_t hash_i;
    uint64_t exact_int_count;
    uint32_t completed;
    uint32_t pad;
} UpNumericOut;

typedef struct {
    uint32_t rounds;
    uint32_t n;
    uint32_t depth_limit;
    uint32_t req_depth;
    uint32_t seed;
    uint32_t fault;
} UpComposedIn;

typedef struct {
    uint64_t digest_a;
    uint64_t digest_b;
    uint64_t digest_c;
    uint64_t digest_d;
    uint64_t border_sum;
    uint64_t rec_fold;
} UpComposedOut;

uint32_t up_record_store(const UpRecordIn *in, UpRecordOut *out);
uint32_t up_table_sparse(const UpTableIn *in);
uint32_t up_array_stencil(const UpArrayIn *in, UpArrayOut *out);
uint32_t up_numeric_edges(const UpNumericIn *in, UpNumericOut *out);
uint32_t up_composed_session(const UpComposedIn *in, UpComposedOut *out);

#endif
