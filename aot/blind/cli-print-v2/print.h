#ifndef MAHINA_PRINT_H
#define MAHINA_PRINT_H
#include <stdint.h>
/* LP64 SysV. kind: 0 i64 bits, 1 binary64 bits, 2 raw string, 3 nil,
   4 false, 5 true, 6 end print, 7 diagnostic (last event only). */
typedef struct { uint64_t kind, bits; const unsigned char *data; } Event;
typedef int64_t (*Sink)(int fd, const unsigned char *src, uint64_t len);
int run_print(const Event *events, uint64_t count, uint64_t line_buffered, Sink write_some);
/* Only the static process uses this immutable linker-supplied descriptor.
   cli_start is the actual Linux entry, not called as a C function. */
typedef struct { const Event *events; uint64_t count; } Program;
extern const Program program;
void cli_start(void) __attribute__((noreturn));
#endif
