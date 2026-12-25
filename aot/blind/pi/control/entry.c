#include "pi.h"

double leibniz(uint32_t n) {
    double sum = 0.0;
    double sign = 1.0;
    for (uint32_t k = 0; k < n; ++k) {
        sum = sum + sign / (2.0 * (double)k + 1.0);
        sign = sign * -1.0;
    }
    return sum * 4.0;
}
