#ifndef DENSE_ALLOC_H
#define DENSE_ALLOC_H
#include <stdint.h>
typedef struct {
    uint64_t *words;
    uint64_t count;
    uint64_t private_words[2];
} Dense;
enum { OK = 0, OVERFLOW = 1, OOM = 2 };
uint32_t alloc_dense(Dense *empty, uint64_t count);
uint32_t grow_dense(Dense *live, uint64_t new_count);
uint32_t free_dense(Dense *live);
#endif
