#ifndef _REMOX_STDLIB_H
#define _REMOX_STDLIB_H
#include <stddef.h>
#include <stdint.h>

void *malloc(size_t size);
void *calloc(size_t nmemb, size_t size);
void *realloc(void *ptr, size_t size);
void free(void *ptr);
size_t malloc_usable_size(void *ptr);
void abort(void) __attribute__((noreturn));
void exit(int status) __attribute__((noreturn));
int abs(int x);
long labs(long x);
long long llabs(long long x);
long strtol(const char *nptr, char **endptr, int base);
unsigned long strtoul(const char *nptr, char **endptr, int base);
double strtod(const char *nptr, char **endptr);
int atoi(const char *nptr);
double atof(const char *nptr);
int rand(void);
void srand(unsigned int seed);
#define RAND_MAX 32767
void qsort(void *base, size_t nmemb, size_t size, int (*compar)(const void *, const void *));
void *bsearch(const void *key, const void *base, size_t nmemb, size_t size, int (*compar)(const void *, const void *));
char *getenv(const char *name);

#define alloca(sz) __builtin_alloca(sz)
#define EXIT_SUCCESS 0
#define EXIT_FAILURE 1
#endif
