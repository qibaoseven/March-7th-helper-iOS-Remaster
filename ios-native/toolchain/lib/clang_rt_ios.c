/* Minimal compiler-rt builtins needed by SciPy's C++ extension modules on
 * iOS arm64 (__divsc3 / __divdc3 complex division).  Algorithm follows
 * LLVM compiler-rt lib/builtins/divsc3.c and divdc3.c, using standard C
 * library math functions available in iOS libSystem. */
#include <math.h>
#include <stdint.h>

typedef struct { float real; float imag; } Fcomplex;
typedef struct { double real; double imag; } Dcomplex;

Fcomplex __divsc3(float a, float b, float c, float d) {
  int ilogbw = 0;
  float logbw = logbf(fmaxf(fabsf(c), fabsf(d)));
  if (isfinite(logbw)) {
    ilogbw = (int)logbw;
    c = scalbnf(c, -ilogbw);
    d = scalbnf(d, -ilogbw);
  }
  float denom = c * c + d * d;
  Fcomplex z;
  z.real = scalbnf((a * c + b * d) / denom, -ilogbw);
  z.imag = scalbnf((b * c - a * d) / denom, -ilogbw);
  if (isnan(z.real) && isnan(z.imag)) {
    if ((denom == 0.0f) && (!isnan(a) || !isnan(b))) {
      z.real = copysignf(INFINITY, c) * a;
      z.imag = copysignf(INFINITY, c) * b;
    } else if ((isinf(a) || isinf(b)) && isfinite(c) && isfinite(d)) {
      a = copysignf(isinf(a) ? 1.0f : 0.0f, a);
      b = copysignf(isinf(b) ? 1.0f : 0.0f, b);
      z.real = INFINITY * (a * c + b * d);
      z.imag = INFINITY * (b * c - a * d);
    } else if (isinf(logbw) && logbw > 0.0f && isfinite(a) && isfinite(b)) {
      c = copysignf(isinf(c) ? 1.0f : 0.0f, c);
      d = copysignf(isinf(d) ? 1.0f : 0.0f, d);
      z.real = 0.0f * (a * c + b * d);
      z.imag = 0.0f * (b * c - a * d);
    }
  }
  return z;
}

Dcomplex __divdc3(double a, double b, double c, double d) {
  int ilogbw = 0;
  double logbw = logb(fmax(fabs(c), fabs(d)));
  if (isfinite(logbw)) {
    ilogbw = (int)logbw;
    c = scalbn(c, -ilogbw);
    d = scalbn(d, -ilogbw);
  }
  double denom = c * c + d * d;
  Dcomplex z;
  z.real = scalbn((a * c + b * d) / denom, -ilogbw);
  z.imag = scalbn((b * c - a * d) / denom, -ilogbw);
  if (isnan(z.real) && isnan(z.imag)) {
    if ((denom == 0.0) && (!isnan(a) || !isnan(b))) {
      z.real = copysign(INFINITY, c) * a;
      z.imag = copysign(INFINITY, c) * b;
    } else if ((isinf(a) || isinf(b)) && isfinite(c) && isfinite(d)) {
      a = copysign(isinf(a) ? 1.0 : 0.0, a);
      b = copysign(isinf(b) ? 1.0 : 0.0, b);
      z.real = INFINITY * (a * c + b * d);
      z.imag = INFINITY * (b * c - a * d);
    } else if (isinf(logbw) && logbw > 0.0 && isfinite(a) && isfinite(b)) {
      c = copysign(isinf(c) ? 1.0 : 0.0, c);
      d = copysign(isinf(d) ? 1.0 : 0.0, d);
      z.real = 0.0 * (a * c + b * d);
      z.imag = 0.0 * (b * c - a * d);
    }
  }
  return z;
}

/* BLAS auxiliary routine missing from the iOS Accelerate framework.
 * Fortran ABI: DOUBLE PRECISION DCABS1(COMPLEX*16 Z), Z passed by pointer. */
double dcabs1_(const double *z) { return fabs(z[0]) + fabs(z[1]); }
