#ifndef _REMOX_ASSERT_H
#define _REMOX_ASSERT_H
void remox_assert_fail(const char *expr, const char *file, int line);
#ifdef NDEBUG
#define assert(e) ((void)0)
#else
#define assert(e) ((e) ? (void)0 : remox_assert_fail(#e, __FILE__, __LINE__))
#endif
#endif
