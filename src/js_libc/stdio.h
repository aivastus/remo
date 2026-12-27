#ifndef _REMOX_STDIO_H
#define _REMOX_STDIO_H
#include <stddef.h>
#include <stdarg.h>

typedef struct { int fd; } FILE;
extern FILE *stdout;
extern FILE *stderr;
extern FILE *stdin;

#define EOF (-1)

int printf(const char *fmt, ...);
int fprintf(FILE *stream, const char *fmt, ...);
int sprintf(char *str, const char *fmt, ...);
int snprintf(char *str, size_t size, const char *fmt, ...);
int vsnprintf(char *str, size_t size, const char *fmt, va_list ap);
int fputs(const char *s, FILE *stream);
int fputc(int c, FILE *stream);
int putchar(int c);
int puts(const char *s);
size_t fwrite(const void *ptr, size_t size, size_t nmemb, FILE *stream);
int fflush(FILE *stream);
int sscanf(const char *str, const char *fmt, ...);
#endif
