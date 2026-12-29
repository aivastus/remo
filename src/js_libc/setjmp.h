#ifndef _REMOX_SETJMP_H
#define _REMOX_SETJMP_H
typedef int jmp_buf[32];
int remox_setjmp(int *env);
void remox_longjmp(int *env, int val) __attribute__((noreturn));
#ifdef REMOX_QUAKE_BUILD
#define setjmp(env) remox_setjmp(env)
#define longjmp(env, val) remox_longjmp(env, val)
#else
static inline int setjmp(jmp_buf env) { (void)env; return 0; }
static inline void longjmp(jmp_buf env, int val) { (void)env; (void)val; while (1) {} }
#endif
#endif
