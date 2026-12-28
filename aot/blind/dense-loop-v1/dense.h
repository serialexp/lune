#ifndef DENSE_H
#define DENSE_H
#include <stdint.h>
typedef struct { uint64_t bits, kind; } Value; /* 0 int, 1 binary64, 2 string, 3 nil, 4 boolean, 5 table, 6 function */
typedef struct { uint64_t n, passes; Value first, limit, step; int64_t probe; } Input;
typedef struct { uint64_t status, count, fp, sum, present, value; } Result;
void dense(const Input *in, Result *out, uint64_t *cells);
#endif
