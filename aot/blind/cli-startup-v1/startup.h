#ifndef MAHINA_STARTUP_H
#define MAHINA_STARTUP_H
#include <stdint.h>
typedef int64_t (*Sink)(int fd, const unsigned char *bytes, uint64_t len);
int validate_argv(uint64_t argc, const char *const *argv, Sink write_err);
/* Linux process entry, not a C-callable function. */
void cli_start(void);
#endif
