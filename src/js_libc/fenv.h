#ifndef _REMOX_FENV_H
#define _REMOX_FENV_H
#define FE_TONEAREST  0
#define FE_UPWARD     1
#define FE_DOWNWARD   2
#define FE_TOWARDZERO 3
static inline int fesetround(int r) { (void)r; return 0; }
static inline int fegetround(void) { return FE_TONEAREST; }
#endif
