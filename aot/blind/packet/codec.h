#ifndef CODEC_H
#define CODEC_H
#include <stddef.h>
#include <stdint.h>

int decode(const uint8_t *wire, size_t bytes, uint32_t *values, size_t count);
int encode(const uint32_t *values, size_t count, uint8_t *wire, size_t bytes);
int round_trip(uint8_t *wire, uint32_t *values, uint8_t *out,
               uint32_t left, uint64_t *checksum);
#endif
