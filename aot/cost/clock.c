// Linux x86-64: one fresh perf group per batch (RESET doesn't reset times).
#define _GNU_SOURCE
#include <errno.h>
#include <linux/perf_event.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

static unsigned long now(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t)) abort();
    return t.tv_sec * 1000000000UL + t.tv_nsec;
}

static int event(unsigned config, int leader) {
    struct perf_event_attr a = {
        .size = sizeof(a), .type = PERF_TYPE_HARDWARE, .config = config,
        .disabled = leader < 0, .exclude_kernel = 1, .exclude_hv = 1,
        .read_format = PERF_FORMAT_GROUP | PERF_FORMAT_TOTAL_TIME_ENABLED |
                       PERF_FORMAT_TOTAL_TIME_RUNNING,
    };
    return syscall(SYS_perf_event_open, &a, 0, -1, leader, PERF_FLAG_FD_CLOEXEC);
}

#define LOOP(body) __asm__ volatile (".p2align 6\n1:\n" body \
    "dec %0\njnz 1b" : "+&r"(left), "+r"(sum) :: "cc", "memory")

__attribute__((noipa)) static unsigned long control(unsigned n, int chain) {
    unsigned left = n;
    unsigned long sum = 0;
    if (chain) {
        LOOP(".rept 16\nadd $1, %1\n.endr\n");
    } else {
        LOOP("");
    }
    if (left || sum != (chain ? 16UL*n : 0)) abort();
    return sum;
}

// Scheduler task runtime is reported in ns. Sample outside the perf group.
static long sibling_runtime(int sibling) {
    FILE *f = fopen("/proc/schedstat", "r");
    if (!f) return -1;
    char line[4096];
    int cpu;
    long runtime = -1;
    while (fgets(line, sizeof line, f)) {
        if (sscanf(line, "cpu%d", &cpu) != 1 || cpu != sibling) continue;
        if (sscanf(line, "cpu%*d %*s %*s %*s %*s %*s %*s %ld", &runtime) != 1) runtime = -1;
        break;
    }
    fclose(f);
    return runtime;
}

static void sample(unsigned n, int chain, int disabled, int sibling) {
    long first = sibling_runtime(sibling);
    int leader = -1, member = -1, error = disabled ? ENOSYS : 0;
    struct { unsigned long nr, enabled, running, cycles, instructions; } counts = {0};
    if (!disabled) {
        leader = event(PERF_COUNT_HW_CPU_CYCLES, -1);
        if (leader < 0 || (member = event(PERF_COUNT_HW_INSTRUCTIONS, leader)) < 0 ||
            ioctl(leader, PERF_EVENT_IOC_ENABLE, PERF_IOC_FLAG_GROUP)) error = errno;
    }
    int before = sched_getcpu();
    unsigned long start = now();
    control(n, chain);
    unsigned long elapsed = now() - start;
    int after = sched_getcpu();
    if (!error) {
        if (ioctl(leader, PERF_EVENT_IOC_DISABLE, PERF_IOC_FLAG_GROUP)) error = errno;
        else if (read(leader, &counts, sizeof counts) != sizeof counts || counts.nr != 2)
            error = EIO;
    }
    if (member >= 0) close(member);
    if (leader >= 0) close(leader);
    long last = sibling_runtime(sibling);
    printf("%u %d %d %d %lu %lu %lu %lu %lu %d %ld\n", n, chain, before, after,
           elapsed, counts.enabled, counts.running, counts.cycles, counts.instructions, error,
           first > 0 && last >= first ? last - first : -1);
}

int main(int argc, char **argv) {
    cpu_set_t mask;
    if (argc != 4 || sched_getaffinity(0, sizeof mask, &mask) || CPU_COUNT(&mask) != 1)
        return 2;
    int reverse = atoi(argv[1]), disabled = atoi(argv[2]);
    for (int i = 0; i < 2; ++i) control(4000000, i);
    for (int i = 0; i < 6; ++i) {
        int index = reverse ? 5-i : i;
        sample(1000000U << (2*(index/2)), index%2, disabled, atoi(argv[3]));
    }
}
