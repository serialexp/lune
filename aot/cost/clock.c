#include "measure.h"

static void run_empty(unsigned n, void *unused) {
    (void)unused;
    control(n, 0);
}

int main(int argc, char **argv) {
    cpu_set_t mask;
    if (argc != 4 || sched_getaffinity(0, sizeof mask, &mask) || CPU_COUNT(&mask) != 1)
        return 2;
    int reverse = atoi(argv[1]), disabled = atoi(argv[2]);
    for (int i = 0; i < 2; ++i) control(4000000, i);
    for (int i = 0; i < 6; ++i) {
        int index = reverse ? 5-i : i;
        sample(1000000U << (2*(index/2)), index%2, disabled, atoi(argv[3]),
               index%2 ? run_chain : run_empty, NULL);
    }
}
