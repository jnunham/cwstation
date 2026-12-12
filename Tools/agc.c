#include <math.h>
void agc(const double *x, double *out, int n, double attack, double decay) {
    double env = 1e-3;
    for (int i = 0; i < n; i++) {
        double a = fabs(x[i]);
        env += (a > env ? attack : decay) * (a - env);
        double e = env > 0.001 ? env : 0.001;
        out[i] = x[i] * (0.3 / e);
    }
}
