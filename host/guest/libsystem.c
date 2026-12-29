// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Minimal Darwin libSystem implementation for the zsh + ncurses guest.
//! Talks directly to the XNU BSD syscalls implemented by the wasm kernel;
//! linked statically into the guest Mach-O so no dyld is required.

#include "libsystem.h"

#define SYS_stat         188
#define SYS_fstat        189
#define SYS_lstat        190
#define SYS_uname        191
#define SYS_getrlimit    194
#define SYS_setrlimit    195

int errno;
int *__error(void) { return &errno; }

// ---- memory / string -------------------------------------------------------
void *memset(void *d, int c, size_t n) {
    unsigned char *p = d;
    while (n--) *p++ = (unsigned char)c;
    return d;
}
void bzero(void *d, size_t n) { memset(d, 0, n); }
void *memcpy(void *d, const void *s, size_t n) {
    unsigned char *p = d; const unsigned char *q = s;
    while (n--) *p++ = *q++;
    return d;
}
void *memmove(void *d, const void *s, size_t n) {
    unsigned char *p = d; const unsigned char *q = s;
    if (p < q) while (n--) *p++ = *q++;
    else if (p > q) while (n--) p[n] = q[n];
    return d;
}
void *memchr(const void *s, int c, size_t n) {
    const unsigned char *p = s;
    while (n--) if (*p == (unsigned char)c) return (void *)p; else p++;
    return NULL;
}
int memcmp(const void *a, const void *b, size_t n) {
    const unsigned char *x = a, *y = b;
    while (n--) { if (*x != *y) return (int)*x - (int)*y; x++; y++; }
    return 0;
}
void *memccpy(void *d, const void *s, int c, size_t n) {
    unsigned char *p = d; const unsigned char *q = s;
    while (n--) { *p = *q; if (*q == (unsigned char)c) return p + 1; p++; q++; }
    return NULL;
}
void memset_pattern16(void *d, const void *pat, size_t n) {
    unsigned char *p = d; const unsigned char *q = pat;
    while (n >= 16) { memcpy(p, q, 16); p += 16; n -= 16; }
    if (n) memcpy(p, q, n);
}
size_t strlen(const char *s) { size_t n = 0; while (s[n]) n++; return n; }
char *strcpy(char *d, const char *s) { char *o = d; while ((*d++ = *s++)); return o; }
char *strncpy(char *d, const char *s, size_t n) {
    char *o = d; while (n && (*d++ = *s++)) n--; while (n--) *d++ = 0; return o;
}
char *strcat(char *d, const char *s) { strcpy(d + strlen(d), s); return d; }
char *strncat(char *d, const char *s, size_t n) {
    char *o = d + strlen(d); while (n-- && *s) *o++ = *s++; *o = 0; return d;
}
int strcmp(const char *a, const char *b) {
    while (*a && *a == *b) { a++; b++; }
    return (unsigned char)*a - (unsigned char)*b;
}
int strncmp(const char *a, const char *b, size_t n) {
    while (n-- && *a && *a == *b) { a++; b++; }
    return n == (size_t)-1 ? 0 : (unsigned char)*a - (unsigned char)*b;
}
char *strchr(const char *s, int c) {
    while (*s) { if (*s == (char)c) return (char *)s; s++; }
    return c == 0 ? (char *)s : NULL;
}
char *strrchr(const char *s, int c) {
    const char *last = NULL;
    while (*s) { if (*s == (char)c) last = s; s++; }
    return (char *)(c == 0 ? s : last);
}
size_t strspn(const char *s, const char *acc) {
    size_t n = 0; while (s[n] && strchr(acc, s[n])) n++; return n;
}
char *strstr(const char *h, const char *n) {
    size_t l = strlen(n);
    for (; *h; h++) if (!strncmp(h, n, l)) return (char *)h;
    return NULL;
}
char *strdup(const char *s) {
    size_t l = strlen(s) + 1; char *p = malloc(l); if (p) memcpy(p, s, l); return p;
}
long strtol(const char *s, char **end, int base) {
    while (*s == ' ' || *s == '\t' || *s == '\n') s++;
    int sign = 1;
    if (*s == '-') { sign = -1; s++; } else if (*s == '+') s++;
    if (base == 0) base = (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) ? 16 : (s[0] == '0' ? 8 : 10);
    if (base == 16 && s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) s += 2;
    long v = 0;
    for (;; s++) {
        int d = *s >= '0' && *s <= '9' ? *s - '0' :
                *s >= 'a' && *s <= 'f' ? *s - 'a' + 10 :
                *s >= 'A' && *s <= 'F' ? *s - 'A' + 10 : -1;
        if (d < 0 || d >= base) break;
        v = v * base + d;
    }
    if (end) *end = (char *)s;
    return sign * v;
}
unsigned long strtoul(const char *s, char **end, int base) { return (unsigned long)strtol(s, end, base); }

// ---- heap (arena over mmap, free-list reuse) -------------------------------
typedef struct Block { size_t size; int free; struct Block *next; } Block;
static unsigned char *heap_cur;
static unsigned char *heap_end;
static Block *free_list;
static void *heap_sbrk(size_t size) {
    long p = SYS(SYS_mmap, 0, size, 3, 0x1000 | 0x2000, -1, 0);
    return p < 0 ? NULL : (void *)p;
}
void *malloc(size_t size) {
    if (!size) size = 16;
    size = (size + 15) & ~(size_t)15;
    Block **pp = &free_list;
    for (Block *b = free_list; b; pp = &b->next, b = b->next) {
        if (b->size >= size) {
            *pp = b->next;
            b->free = 0;
            b->next = NULL;
            return b + 1;
        }
    }
    if (!heap_cur || heap_cur + sizeof(Block) + size > heap_end) {
        size_t chunk = 32 * 1024 * 1024;
        if (chunk < sizeof(Block) + size) chunk = sizeof(Block) + size;
        void *p = heap_sbrk(chunk);
        if (!p) return NULL;
        heap_cur = (unsigned char *)p;
        heap_end = heap_cur + chunk;
    }
    Block *b = (Block *)heap_cur;
    heap_cur += sizeof(Block) + size;
    b->size = size;
    b->free = 0;
    b->next = NULL;
    return b + 1;
}
void *calloc(size_t n, size_t sz) {
    size_t t = n * sz; void *p = malloc(t); if (p) memset(p, 0, t); return p;
}
void *realloc(void *p, size_t sz) {
    if (!p) return malloc(sz);
    Block *b = ((Block *)p) - 1;
    if (b->size >= sz) return p;
    void *q = malloc(sz); if (q) { memcpy(q, p, b->size); free(p); }
    return q;
}
void free(void *p) {
    if (!p) return;
    Block *b = ((Block *)p) - 1;
    b->free = 1;
    b->next = free_list;
    free_list = b;
}

// ---- stdio (buffered on fd) ------------------------------------------------
typedef struct {
    int fd; int eof; int err; int owns;
} FILE;
static FILE _stdin = { 0 }, _stdout = { 1 }, _stderr = { 2 };
FILE *stdin = &_stdin, *stdout = &_stdout, *stderr = &_stderr;
FILE *__stdinp = &_stdin, *__stdoutp = &_stdout, *__stderrp = &_stderr;

int fileno(FILE *f) { return f->fd; }
int feof(FILE *f) { return f->eof; }
int ferror(FILE *f) { return f->err; }
void clearerr(FILE *f) { f->eof = 0; f->err = 0; }
int fflush(FILE *f) { (void)f; return 0; }
int fpurge(FILE *f) { f->eof = 0; f->err = 0; return 0; }
int fseek(FILE *f, long off, int wh) { return SYS(SYS_lseek, f->fd, off, wh) < 0 ? -1 : 0; }
long ftell(FILE *f) { return SYS(SYS_lseek, f->fd, 0, 1); }
FILE *fdopen(int fd, const char *mode) {
    (void)mode;
    FILE *f = malloc(sizeof(FILE)); if (!f) return NULL;
    f->fd = fd; f->eof = 0; f->err = 0; f->owns = 1; return f;
}
FILE *fopen(const char *path, const char *mode) {
    int flags = 0;
    if (mode[0] == 'r' && mode[1] == '+') flags = 2;
    else if (mode[0] == 'r') flags = 0;
    else if (mode[0] == 'w') flags = 0x200 | 0x400 | 0x20;
    else if (mode[0] == 'a') flags = 0x200 | 0x8 | 0x20;
    int fd = SYS(SYS_open, path, flags, 0o644);
    if (fd < 0) return NULL;
    FILE *f = fdopen(fd, mode); if (!f) SYS(SYS_close, fd); return f;
}
int fclose(FILE *f) {
    if (!f || f == stdin || f == stdout || f == stderr) return 0;
    int r = SYS(SYS_close, f->fd);
    if (f->owns) free(f);
    return r < 0 ? -1 : 0;
}
size_t fread(void *buf, size_t sz, size_t nm, FILE *f) {
    long n = SYS(SYS_read, f->fd, buf, sz * nm);
    if (n < 0) { f->err = 1; return 0; }
    if (n == 0) f->eof = 1;
    return (size_t)n / sz;
}
size_t fwrite(const void *buf, size_t sz, size_t nm, FILE *f) {
    long n = SYS(SYS_write, f->fd, buf, sz * nm);
    if (n < 0) { f->err = 1; return 0; }
    return (size_t)n / sz;
}
int fgetc(FILE *f) { unsigned char c; return fread(&c, 1, 1, f) ? c : -1; }
int getc(FILE *f) { return fgetc(f); }
int getchar(void) { return fgetc(stdin); }
char *fgets(char *s, int n, FILE *f) {
    int i = 0;
    while (i < n - 1) {
        int c = fgetc(f);
        if (c < 0) break;
        s[i++] = (char)c;
        if (c == '\n') break;
    }
    if (i == 0) return NULL;
    s[i] = 0; return s;
}
int fputc(int c, FILE *f) { unsigned char ch = (unsigned char)c; return fwrite(&ch, 1, 1, f) == 1 ? ch : -1; }
int putc(int c, FILE *f) { return fputc(c, f); }
int putchar(int c) { return fputc(c, stdout); }
int fputs(const char *s, FILE *f) { return fwrite(s, 1, strlen(s), f) == strlen(s) ? 0 : -1; }
int puts(const char *s) { return fputs(s, stdout) >= 0 ? fputc('\n', stdout) : -1; }
int setvbuf(FILE *f, char *b, int mode, size_t sz) { (void)f; (void)b; (void)mode; (void)sz; return 0; }

// ---- formatted output ------------------------------------------------------
static void fmtOut(FILE *f, const char *fmt, va_list ap) {
    // Minimal formatter: %s %d %u %x %p %c %% and width/padding
    for (; *fmt; fmt++) {
        if (*fmt != '%') { fputc(*fmt, f); continue; }
        fmt++;
        if (*fmt == '%') { fputc('%', f); continue; }
        int zero = 0, width = 0;
        if (*fmt == '0') { zero = 1; fmt++; }
        while (*fmt >= '0' && *fmt <= '9') { width = width * 10 + *fmt - '0'; fmt++; }
        long l = 0;
        if (*fmt == 'l') { l = 1; fmt++; }
        if (*fmt == 'h') { fmt++; }
        char buf[64]; const char *s = buf; int n = 0;
        switch (*fmt) {
            case 's': s = va_arg(ap, const char *); if (!s) s = "(null)"; break;
            case 'c': buf[0] = (char)va_arg(ap, int); buf[1] = 0; s = buf; break;
            case 'd': case 'i': {
                long long v = l ? va_arg(ap, long long) : va_arg(ap, int);
                int neg = v < 0; if (neg) v = -v;
                int i = 0; do { buf[i++] = '0' + (v % 10); v /= 10; } while (v);
                if (neg) buf[i++] = '-';
                buf[i] = 0; for (int j = 0; j < i; j++) n = (n << 8) | (unsigned char)buf[j];
                s = buf; break;
            }
            case 'u': case 'x': case 'X': case 'o': {
                unsigned long long v = l ? va_arg(ap, unsigned long long) : (unsigned int)va_arg(ap, unsigned int);
                int base = *fmt == 'x' || *fmt == 'X' ? 16 : (*fmt == 'o' ? 8 : 10);
                const char *dig = *fmt == 'X' ? "0123456789ABCDEF" : "0123456789abcdef";
                int i = 0; do { buf[i++] = dig[v % base]; v /= base; } while (v);
                buf[i] = 0; for (int j = 0; j < i; j++) buf[j] = buf[i - 1 - j];
                s = buf; break;
            }
            case 'p': {
                unsigned long long v = (unsigned long long)(uintptr_t)va_arg(ap, void *);
                int i = 0; buf[i++] = '0'; buf[i++] = 'x';
                do { buf[i++] = "0123456789abcdef"[v % 16]; v /= 16; } while (v);
                buf[i] = 0; for (int j = 2; j < i; j++) buf[j] = buf[i - 1 - j + 2];
                s = buf; break;
            }
            default: buf[0] = *fmt; buf[1] = 0; s = buf; break;
        }
        size_t len = strlen(s);
        for (int pad = (int)width - (int)len; pad > 0; pad--) fputc(zero ? '0' : ' ', f);
        fwrite(s, 1, len, f);
    }
}
int vfprintf(FILE *f, const char *fmt, va_list ap) { fmtOut(f, fmt, ap); return 0; }
int fprintf(FILE *f, const char *fmt, ...) { va_list ap; va_start(ap, fmt); fmtOut(f, fmt, ap); va_end(ap); return 0; }
int printf(const char *fmt, ...) { va_list ap; va_start(ap, fmt); fmtOut(stdout, fmt, ap); va_end(ap); return 0; }
int snprintf(char *buf, size_t n, const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    FILE *f = malloc(sizeof(FILE)); f->fd = -1; f->eof = 0; f->err = 0; f->owns = 0;
    // render via a memory stream
    size_t pos = 0;
    for (; *fmt && pos + 1 < n; fmt++) {
        if (*fmt != '%') { buf[pos++] = *fmt; continue; }
        fmt++;
        if (*fmt == '%') { buf[pos++] = '%'; continue; }
        int zero = 0, width = 0;
        if (*fmt == '0') { zero = 1; fmt++; }
        while (*fmt >= '0' && *fmt <= '9') { width = width * 10 + *fmt - '0'; fmt++; }
        int l = 0; if (*fmt == 'l') { l = 1; fmt++; } if (*fmt == 'h') fmt++;
        char tmp[64]; const char *s = tmp;
        switch (*fmt) {
            case 's': s = va_arg(ap, const char *); if (!s) s = "(null)"; break;
            case 'c': tmp[0] = (char)va_arg(ap, int); tmp[1] = 0; s = tmp; break;
            case 'd': case 'i': {
                long long v = l ? va_arg(ap, long long) : va_arg(ap, int);
                int neg = v < 0; if (neg) v = -v; int i = 0;
                do { tmp[i++] = '0' + (v % 10); v /= 10; } while (v);
                if (neg) tmp[i++] = '-'; tmp[i] = 0;
                for (int j = 0; j < i; j++) tmp[j] = tmp[i - 1 - j];
                s = tmp; break;
            }
            case 'u': case 'x': case 'X': case 'o': {
                unsigned long long v = l ? va_arg(ap, unsigned long long) : (unsigned int)va_arg(ap, unsigned int);
                int base = *fmt == 'x' || *fmt == 'X' ? 16 : (*fmt == 'o' ? 8 : 10);
                const char *dig = *fmt == 'X' ? "0123456789ABCDEF" : "0123456789abcdef";
                int i = 0; do { tmp[i++] = dig[v % base]; v /= base; } while (v);
                tmp[i] = 0; for (int j = 0; j < i; j++) tmp[j] = tmp[i - 1 - j];
                s = tmp; break;
            }
            case 'p': {
                unsigned long long v = (unsigned long long)(uintptr_t)va_arg(ap, void *);
                int i = 0; tmp[i++] = '0'; tmp[i++] = 'x';
                do { tmp[i++] = "0123456789abcdef"[v % 16]; v /= 16; } while (v);
                tmp[i] = 0; for (int j = 2; j < i; j++) tmp[j] = tmp[i - 1 - j + 2];
                s = tmp; break;
            }
            default: tmp[0] = *fmt; tmp[1] = 0; s = tmp; break;
        }
        size_t len = strlen(s);
        for (int pad = width - (int)len; pad > 0 && pos + 1 < n; pad--) buf[pos++] = zero ? '0' : ' ';
        while (len-- && pos + 1 < n) buf[pos++] = *s++;
    }
    buf[pos] = 0; free(f); va_end(ap); return (int)pos;
}
int sprintf(char *buf, const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    // snprintf with unbounded n
    int r = vsnprintf(buf, (size_t)-1, fmt, ap); va_end(ap); return r;
}
int vsnprintf(char *buf, size_t n, const char *fmt, va_list ap) {
    size_t pos = 0;
    for (; *fmt && pos + 1 < n; fmt++) {
        if (*fmt != '%') { buf[pos++] = *fmt; continue; }
        fmt++;
        if (*fmt == '%') { buf[pos++] = '%'; continue; }
        int width = 0; while (*fmt >= '0' && *fmt <= '9') { width = width * 10 + *fmt - '0'; fmt++; }
        if (*fmt == 'l' || *fmt == 'h') fmt++;
        const char *s = "";
        char tmp[64];
        switch (*fmt) {
            case 's': s = va_arg(ap, const char *); break;
            case 'd': case 'i': {
                int v = va_arg(ap, int); int i = 0; int neg = v < 0; if (neg) v = -v;
                do { tmp[i++] = '0' + v % 10; v /= 10; } while (v);
                if (neg) tmp[i++] = '-'; tmp[i] = 0;
                for (int j = 0; j < i; j++) tmp[j] = tmp[i - 1 - j]; s = tmp; break;
            }
            case 'u': case 'x': case 'X': {
                unsigned int v = va_arg(ap, unsigned int);
                int base = *fmt == 'u' ? 10 : 16; const char *d = *fmt == 'X' ? "0123456789ABCDEF" : "0123456789abcdef";
                int i = 0; do { tmp[i++] = d[v % base]; v /= base; } while (v);
                tmp[i] = 0; for (int j = 0; j < i; j++) tmp[j] = tmp[i - 1 - j]; s = tmp; break;
            }
            case 'c': tmp[0] = (char)va_arg(ap, int); tmp[1] = 0; s = tmp; break;
            default: tmp[0] = *fmt; tmp[1] = 0; s = tmp; break;
        }
        (void)width;
        while (*s && pos + 1 < n) buf[pos++] = *s++;
    }
    buf[pos] = 0; return (int)pos;
}

// ---- process / syscalls ----------------------------------------------------
static char *xnu_empty_environ[2] = { "TERM=xterm-256color", 0 };
char **environ = xnu_empty_environ;
void _exit(int code) { SYS(SYS_exit, code); __builtin_unreachable(); }
void exit(int code) { _exit(code); }
int getpid(void) { return (int)SYS(SYS_getpid); }
int getppid(void) { return (int)SYS(SYS_getppid); }
int getuid(void) { return (int)SYS(SYS_getuid); }
int geteuid(void) { return (int)SYS(SYS_geteuid); }
int getgid(void) { return (int)SYS(SYS_getgid); }
int getegid(void) { return (int)SYS(SYS_getegid); }
int getpgrp(void) { return (int)SYS(SYS_getpgid, 0); }
int setpgid(int pid, int pgid) { return (int)SYS(SYS_setpgid, pid, pgid); }
int fork(void) { return (int)SYS(SYS_fork); }
int execve(const char *p, char *const *a, char *const *e) { return (int)SYS(SYS_execve, p, a, e); }
int nice(int n) { return (int)SYS(SYS_nice, n); }
int umask(int m) { return (int)SYS(SYS_umask, m); }
int getgroups(int n, int *g) { return (int)SYS(SYS_getgroups, n, g); }
int setuid(int u) { return (int)SYS(SYS_setuid, u); }
int setgid(int g) { return (int)SYS(SYS_setgid, g); }
int seteuid(int u) { return (int)SYS(SYS_seteuid, u); }
int setegid(int g) { return (int)SYS(SYS_setegid, g); }
int setreuid(int r, int e) { return (int)SYS(SYS_setreuid, r, e); }
int setregid(int r, int e) { return (int)SYS(SYS_setregid, r, e); }
int issetugid(void) { return 0; }
int chdir(const char *p) { return (int)SYS(SYS_chdir, p); }
int fchdir(int fd) { return (int)SYS(SYS_fchdir, fd); }
int getcwd(char *b, size_t n) { if (n > 0) { strcpy(b, "/"); } return 0; }
int open(const char *p, int f, ...) { return (int)SYS(SYS_open, p, f, 0o644); }
int close(int fd) { return (int)SYS(SYS_close, fd); }
int read(int fd, void *b, size_t n) { return (int)SYS(SYS_read, fd, b, n); }
int write(int fd, const void *b, size_t n) { return (int)SYS(SYS_write, fd, b, n); }
long lseek(int fd, long o, int w) { return SYS(SYS_lseek, fd, o, w); }
int dup(int fd) { return (int)SYS(SYS_dup, fd); }
int dup2(int a, int b) { return (int)SYS(SYS_dup2, a, b); }
int fcntl(int fd, int cmd, ...) {
    va_list ap; va_start(ap, cmd);
    long arg = va_arg(ap, long);
    va_end(ap);
    return (int)SYS(SYS_fcntl, fd, cmd, arg);
}
int ioctl(int fd, unsigned long req, ...) {
    va_list ap; va_start(ap, req);
    void *arg = va_arg(ap, void *);
    va_end(ap);
    return (int)SYS(SYS_ioctl, fd, req, arg);
}
int pipe(int *f) { return (int)SYS(SYS_pipe, f); }
int access(const char *p, int m) { return (int)SYS(SYS_access, p, m); }
int link(const char *a, const char *b) { return (int)SYS(SYS_link, a, b); }
int unlink(const char *p) { return (int)SYS(SYS_unlink, p); }
int rename(const char *a, const char *b) { return (int)SYS(SYS_rename, a, b); }
int readlink(const char *p, char *b, size_t n) { return (int)SYS(SYS_readlink, p, b, n); }
int chmod(const char *p, int m) { return (int)SYS(SYS_chmod, p, m); }
int fchmod(int fd, int m) { return (int)SYS(SYS_fchmod, fd, m); }
int chown(const char *p, int u, int g) { return (int)SYS(SYS_chown, p, u, g); }
int fchown(int fd, int u, int g) { return (int)SYS(SYS_fchown, fd, u, g); }
int select(int n, void *r, void *w, void *e, void *t) { return (int)SYS(SYS_select, n, r, w, e, t); }
int kill(int p, int s) { return (int)SYS(SYS_kill, p, s); }
int killpg(int p, int s) { return (int)SYS(SYS_kill, -p, s); }
int sigaction(int s, const void *a, void *o) { return (int)SYS(SYS_sigaction, s, a, o); }
int sigprocmask(int h, const void *s, void *o) { return (int)SYS(SYS_sigprocmask, h, s, o); }
int sigsuspend(const void *m) { return (int)SYS(48, m); }
int gettimeofday(void *tv, void *tz) { return (int)SYS(SYS_gettimeofday, tv, tz); }
int clock_gettime(int c, void *ts) { return (int)SYS(SYS_clock_gettime, c, ts); }
int nanosleep(const void *r, void *rem) { return (int)SYS(SYS_nanosleep, r, rem); }
unsigned int sleep(unsigned int s) { struct { long tv_sec, tv_nsec; } t = { s, 0 }; SYS(SYS_nanosleep, &t, 0); return 0; }
int getrlimit(int r, void *l) { return (int)SYS(SYS_getrlimit, r, l); }
int setrlimit(int r, const void *l) { return (int)SYS(SYS_setrlimit, r, l); }
int getrusage(int w, void *u) { return (int)SYS(SYS_getrusage, w, u); }
int sysconf(int n) { return n == 8 ? 4096 : (n == 31 ? 1 : 1); }
int uname(void *b) { return (int)SYS(SYS_uname, b); }
int gethostname(char *b, size_t n) { const char *h = "xnu-wasm"; size_t l = strlen(h) + 1; if (l > n) l = n; memcpy(b, h, l); return 0; }
int getlogin(void) { return 0; }
int initgroups(const char *u, int g) { return 0; }
int endpwent(void) { return 0; }
int setpwent(void) { return 0; }
void *getpwent(void) { return NULL; }
void *getpwnam(const char *n) { (void)n; return NULL; }
void *getpwuid(int u) { (void)u; return NULL; }
void *getgrnam(const char *n) { (void)n; return NULL; }
void *getgrgid(int g) { (void)g; return NULL; }
int isatty(int fd) { return fd <= 2 ? 1 : 0; }
char *ttyname(int fd) { (void)fd; return "/dev/ttys000"; }
int tcgetattr(int fd, void *t) { (void)fd; (void)t; return 0; }
int tcsetattr(int fd, int a, const void *t) { (void)fd; (void)a; (void)t; return 0; }
int tcgetpgrp(int fd) { (void)fd; return getpgrp(); }
int tcsetpgrp(int fd, int p) { (void)fd; return setpgid(0, p); }
int getenv_len;
char *getenv(const char *n) {
    if (!environ) return NULL;
    size_t l = strlen(n);
    for (char **e = environ; *e; e++) if (!strncmp(*e, n, l) && (*e)[l] == '=') return *e + l + 1;
    return NULL;
}
int setenv(const char *n, const char *v, int o) { (void)n; (void)v; (void)o; return 0; }
int unsetenv(const char *n) { (void)n; return 0; }
char *__mktemp(char *t) { return t; }
char *mktemp(char *t) { return t; }
int mkstemp(char *t) { return open(t, 0x200 | 0x400 | 0x20, 0o600); }
void *open_memstream(char **b, size_t *s) { (void)b; (void)s; return NULL; }
char *realpath(const char *p, char *r) { if (!r) r = malloc(4096); if (r) strcpy(r, p); return r; }
int alarm(unsigned int s) { (void)s; return 0; }
double pow(double a, double b) { (void)b; return a; }
double fmod(double a, double b) { (void)b; return a; }
double strtod(const char *s, char **e) { return (double)strtol(s, e, 10); }
time_t time(time_t *t) { time_t n = 0; if (t) *t = n; return n; }
void localtime(void) {}
void mktime(void) {}
void strftime(void) {}
void strptime(void) {}
void tdelete(void) {}
void tfind(void) {}
void tsearch(void) {}
void twalk(void) {}
void qsort(void *base, size_t n, size_t sz, int (*cmp)(const void *, const void *)) {
    // simple insertion sort (sufficient for zsh small arrays)
    char *b = base;
    for (size_t i = 1; i < n; i++)
        for (size_t j = i; j > 0 && cmp(b + (j - 1) * sz, b + j * sz) > 0; j--)
            for (size_t k = 0; k < sz; k++) { char t = b[(j - 1) * sz + k]; b[(j - 1) * sz + k] = b[j * sz + k]; b[j * sz + k] = t; }
}
int rand(void) { static unsigned s = 1; s = s * 1103515245 + 12345; return (int)(s >> 16); }
void srand(unsigned s) {}
int setjmp(void *env) { (void)env; return 0; }
void longjmp(void *env, int v) { (void)env; (void)v; __builtin_unreachable(); }
int atoi(const char *s) { return (int)strtol(s, NULL, 10); }
speed_t cfgetospeed(const void *t) { (void)t; return 13; }
int closedir(void *d) { free(d); return 0; }
double difftime(time_t a, time_t b) { return (double)(a - b); }
FILE *fopen$DARWIN_EXTSN(const char *p, const char *m) { return fopen(p, m); }
int fstat(int fd, void *b) { return (int)SYS(SYS_fstat, fd, b); }
int lstat(const char *p, void *b) { return (int)SYS(SYS_lstat, p, b); }
void *opendir(const char *p) { (void)p; return NULL; }
void *readdir(void *d) { (void)d; return NULL; }
char *realpath$DARWIN_EXTSN(const char *p, char *r) { return realpath(p, r); }
int select$DARWIN_EXTSN(int n, void *r, void *w, void *e, void *t) { return select(n, r, w, e, t); }
void (*signal(int s, void (*h)(int)))(int) { (void)s; (void)h; return NULL; }
int stat(const char *p, void *b) { return (int)SYS(SYS_stat, p, b); }
int symlink(const char *a, const char *b) { (void)a; (void)b; return -1; }
void times(void *t) { if (t) memset(t, 0, 32); }
char *strerror(int e) { (void)e; return "Error"; }
int wait3(int *s, int o, void *r) { (void)s; (void)o; (void)r; return -1; }
int nl_langinfo(int i) { (void)i; return 0; }
int setlocale(int c, const char *l) { (void)c; (void)l; return 0; }
void *setjmp_glue;
// Fortify / runtime stubs
void *__memcpy_chk(void *d, const void *s, size_t n, size_t b) { (void)b; return memcpy(d, s, n); }
int __sprintf_chk(char *b, int f, size_t s, const char *fmt, ...) { (void)f; (void)s; va_list a; va_start(a, fmt); int r = vsnprintf(b, s, fmt, a); va_end(a); return r; }
char *__strcat_chk(char *d, const char *s, size_t b) { (void)b; return strcat(d, s); }
char *__strcpy_chk(char *d, const char *s, size_t b) { (void)b; return strcpy(d, s); }
char *__strncat_chk(char *d, const char *s, size_t n, size_t b) { (void)b; return strncat(d, s, n); }
char *__maskrune(void) { return NULL; }
int ___darwin_check_fd_set_overflow(int a, void *b, int c) { (void)a; (void)b; (void)c; return 0; }
int __darwin_check_fd_set_overflow(int a, const void *b, int c) { (void)a; (void)b; (void)c; return 0; }
int ____darwin_check_fd_set_overflow(int a, void *b, int c) { return ___darwin_check_fd_set_overflow(a, b, c); }
void *_DefaultRuneLocale;
int __mb_cur_max;
void *dyld_stub_binder __asm__("dyld_stub_binder");
void *__dyld_stub_binder;
char *_mktemp(char *t) { return t; }
char *___mktemp(char *t) { return t; }
int _tolower(int c) { return c; }
int __tolower(int c) { return c; }
int ___tolower(int c) { return c; }
int ____tolower(int c) { return c; }
int _toupper(int c) { return c; }
int __toupper(int c) { return c; }
int ___toupper(int c) { return c; }
int ____toupper(int c) { return c; }
