#ifndef NUMBER_H
#define NUMBER_H
#include <stdint.h>
#include <stddef.h>
typedef struct { uint64_t bits, kind; } Result;
Result parse_number(const unsigned char *s, size_t length, unsigned base);
#endif
