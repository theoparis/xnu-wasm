// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! XNU arm64 syscall helper: 7-register BSD syscall ABI (x8 = number, svc #0x80).

#ifndef XNU_WASM_LIBSYSTEM_H
#define XNU_WASM_LIBSYSTEM_H

#include <stddef.h>
#include <stdint.h>
#include <stdarg.h>

typedef long time_t;
typedef unsigned long speed_t;
void *malloc(size_t);
void *calloc(size_t, size_t);
void *realloc(void *, size_t);
void free(void *);
char *strcpy(char *, const char *);
size_t strlen(const char *);
int strncmp(const char *, const char *, size_t);
void *memcpy(void *, const void *, size_t);

extern int errno;
static inline long xnu_svc(long n, long a0, long a1, long a2,
                           long a3, long a4, long a5) {
    // Darwin/arm64 passes the syscall number in x16.
    register long x16 __asm__("x16") = n;
    register long x0 __asm__("x0") = a0;
    register long x1 __asm__("x1") = a1;
    register long x2 __asm__("x2") = a2;
    register long x3 __asm__("x3") = a3;
    register long x4 __asm__("x4") = a4;
    register long x5 __asm__("x5") = a5;
    unsigned long nzcv;
    // The kernel writes x0 (result) and x1 (second result / 0) on return, and
    // may clobber the other argument registers; tell the compiler so it does
    // not keep live values in x1..x5 across the svc.
    __asm__ volatile("svc #0x80\n\tmrs %1, nzcv"
                     : "+r"(x0), "=r"(nzcv), "+r"(x16), "+r"(x1), "+r"(x2), "+r"(x3), "+r"(x4), "+r"(x5)
                     :
                     : "memory", "cc");
    // Darwin syscall convention: C flag (bit 29 of NZCV) set means x0 holds errno.
    if ((nzcv & (1UL << 29)) != 0) {
        errno = (int)x0;
        return -1;
    }
    return x0;
}

#define SYS_PAD0(N, ...) xnu_svc(N, 0, 0, 0, 0, 0, 0)
#define SYS_PAD1(N, a0, ...) xnu_svc(N, (long)(a0), 0, 0, 0, 0, 0)
#define SYS_PAD2(N, a0, a1, ...) xnu_svc(N, (long)(a0), (long)(a1), 0, 0, 0, 0)
#define SYS_PAD3(N, a0, a1, a2, ...) xnu_svc(N, (long)(a0), (long)(a1), (long)(a2), 0, 0, 0)
#define SYS_PAD4(N, a0, a1, a2, a3, ...) xnu_svc(N, (long)(a0), (long)(a1), (long)(a2), (long)(a3), 0, 0)
#define SYS_PAD5(N, a0, a1, a2, a3, a4, ...) xnu_svc(N, (long)(a0), (long)(a1), (long)(a2), (long)(a3), (long)(a4), 0)
#define SYS_PAD6(N, a0, a1, a2, a3, a4, a5, ...) xnu_svc(N, (long)(a0), (long)(a1), (long)(a2), (long)(a3), (long)(a4), (long)(a5))
#define SYS_GET(_1,_2,_3,_4,_5,_6,_7,NAME,...) NAME
#define SYS(N, ...) SYS_GET(_, ##__VA_ARGS__, SYS_PAD6, SYS_PAD5, SYS_PAD4, SYS_PAD3, SYS_PAD2, SYS_PAD1, SYS_PAD0)(N, ##__VA_ARGS__)

#define SYS_exit           1
#define SYS_fork           2
#define SYS_read           3
#define SYS_write          4
#define SYS_open           5
#define SYS_close          6
#define SYS_wait4          7
#define SYS_setsid       147
#define SYS_link           9
#define SYS_unlink        10
#define SYS_chdir         12
#define SYS_fchdir        13
#define SYS_chmod         15
#define SYS_chown         16
#define SYS_getpid        20
#define SYS_setuid        23
#define SYS_getuid        24
#define SYS_setgid        25
#define SYS_getgid        26
#define SYS_geteuid       27
#define SYS_getegid       28
#define SYS_execve        59
#define SYS_access        33
#define SYS_kill          37
#define SYS_getppid       39
#define SYS_dup           41
#define SYS_pipe          42
#define SYS_sigaction     46
#define SYS_sigprocmask   48
#define SYS_sigaltstack   53
#define SYS_ioctl         54
#define SYS_readlink      58
#define SYS_umask         60
#define SYS_munmap        73
#define SYS_mprotect      74
#define SYS_setpgid       82
#define SYS_setitimer     83
#define SYS_nanosleep     85
#define SYS_getitimer     86
#define SYS_dup2          90
#define SYS_fcntl         92
#define SYS_select        93
#define SYS_getgroups     79
#define SYS_setreuid     126
#define SYS_setregid     127
#define SYS_rename       128
#define SYS_getpgid      151
#define SYS_gettimeofday 116
#define SYS_getrusage    117
#define SYS_fchown       123
#define SYS_fchmod       124
#define SYS_mmap         197
#define SYS_lseek        199
#define SYS_sysctl       202
#define SYS_issetugid    327
#define SYS_nice         123
#define SYS_proc_info    336
#define SYS_clock_gettime 345
#define SYS_csrctl       483
#define SYS_seteuid      183
#define SYS_setegid      182

#endif
