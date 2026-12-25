#include <stdint.h>
// SysV signature, not a request for C. Use this exact Zig declaration:
// export fn certify(a: f64, d: u32, b: u32, n: u32, out: *[256]u64) u32
uint32_t certify(double a, uint32_t d, uint32_t b, uint32_t n, uint64_t *out);
