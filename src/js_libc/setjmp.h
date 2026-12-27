#ifndef _REMOX_SETJMP_H
#define _REMOX_SETJMP_H
typedef int jmp_buf[32];
static inline int setjmp(jmp_buf env) { (void)env; return 0; }
static inline void longjmp(jmp_buf env, int val) { (void)env; (void)val; while (1) {} }
#endif
