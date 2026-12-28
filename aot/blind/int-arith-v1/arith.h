#ifndef ARITH_H
#define ARITH_H
#include <stdint.h>
typedef struct { uint64_t bits; uint32_t kind, status; } Number;
enum Op { ADD, SUB, MUL, NEG, DIV, FLOOR_DIV, MOD, FLOOR };
enum Kind { NONNUMBER, INTEGER, BINARY64 };
enum Status { OK, ZERO_DIVISOR, TYPE_ERROR, BAD_ARGUMENT };
Number arithmetic(uint32_t op, Number x, Number y);
#endif
