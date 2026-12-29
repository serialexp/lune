#ifndef TABLE_FALLBACK_V1_H
#define TABLE_FALLBACK_V1_H

#include <stdint.h>

enum {
    TABLE_OK = 0, TABLE_KEY_NIL = 1, TABLE_KEY_NAN = 2,
    TABLE_BAD_ARGS = 3, TABLE_OOM = 4
};
enum { TABLE_READ = 0, TABLE_WRITE = 1 };
enum {
    TABLE_NIL = 0, TABLE_I64 = 1, TABLE_F64 = 2, TABLE_BOOL = 3,
    TABLE_STRING = 4, TABLE_HANDLE = 5
};

typedef struct { uint64_t bits, tag; } TableValue;
typedef struct {
    uint32_t target, action;
    TableValue key, value;
} TableOp;
typedef struct { TableValue value; uint64_t status; } TableObservation;
typedef struct {
    const TableOp *ops;
    TableObservation *observations;
    uint32_t count, tables;
} TableDynamicIn;

typedef struct {
    uint32_t rounds, width, slots, shared;
    uint32_t seed, fault;
} TableLifetimeIn;
typedef struct { uint64_t scratch, owned, shared; } TableLifetimeOut;

uint32_t table_dynamic_ops(const TableDynamicIn *in);
uint32_t table_lifetime_reclaim(const TableLifetimeIn *in, TableLifetimeOut *out);

#endif
