// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Static aarch64 Mach-O guest exercising XNU syscalls and streamed iOS files.

#include <stdint.h>

#define SYS_write        4
#define SYS_open         5
#define SYS_close        6
#define SYS_read         3
#define SYS_stat         188
#define SYS_getpid       20
#define SYS_gettimeofday 116
#define SYS_mmap         197
#define SYS_exit         1
#define SYS_sysctl       202

static long syscall6(long n, long a0, long a1, long a2, long a3, long a4, long a5) {
    register long x8 __asm__("x8") = n;
    register long x0 __asm__("x0") = a0;
    register long x1 __asm__("x1") = a1;
    register long x2 __asm__("x2") = a2;
    register long x3 __asm__("x3") = a3;
    register long x4 __asm__("x4") = a4;
    register long x5 __asm__("x5") = a5;
    __asm__ volatile("svc #0x80" : "+r"(x0), "+r"(x8)
                     : "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5)
                     : "memory", "cc");
    return x0;
}

static void puts(const char *s, unsigned long len) {
    syscall6(SYS_write, 1, (long)s, len, 0, 0, 0);
}

static long write_hex(unsigned long v) {
    char buf[20];
    const char *hex = "0123456789abcdef";
    int i = 18;
    buf[i--] = '\n';
    if (v == 0) buf[i--] = '0';
    while (v) { buf[i--] = hex[v & 15]; v >>= 4; }
    return syscall6(SYS_write, 1, (long)&buf[i + 1], (unsigned long)(18 - i), 0, 0, 0);
}

void _start(void) {
    puts("xnu-wasm: aarch64 Mach-O guest started\n", 39);

    long pid = syscall6(SYS_getpid, 0, 0, 0, 0, 0, 0);
    puts("pid=", 4);
    write_hex((unsigned long)pid);

    // sysctl kern.osrelease (1, 2)
    int name[2] = { 1, 2 };
    char osrelease[32];
    unsigned long len = sizeof(osrelease);
    long rc = syscall6(SYS_sysctl, (long)name, 2, (long)&len, (long)osrelease, 0, 0);
    if (rc == 0) {
        puts("kern.osrelease=", 15);
        unsigned long n = 0;
        while (n < len && osrelease[n]) n++;
        puts(osrelease, n);
        puts("\n", 1);
    }

    // Open an iOS 27 file from the IPSW (streamed on demand by the host).
    const char *path = "/System/Library/CoreServices/SystemVersion.plist";
    long fd = syscall6(SYS_open, (long)path, 0, 0, 0, 0, 0);
    if (fd >= 0) {
        puts("opened streamed iOS file: ", 26);
        puts(path, 48);
        puts("\n", 1);
        char buf[256];
        long n = syscall6(SYS_read, fd, (long)buf, sizeof(buf), 0, 0, 0);
        puts("read bytes: ", 12);
        write_hex((unsigned long)n);
        if (n > 0) syscall6(SYS_write, 1, (long)buf, (unsigned long)n, 0, 0, 0);
        syscall6(SYS_close, fd, 0, 0, 0, 0, 0);
    } else {
        puts("open failed: errno=", 19);
        write_hex((unsigned long)fd);
    }

    // Anonymous mmap + write/read (exercises demand zero-fill faults).
    long mem = syscall6(SYS_mmap, 0, 4096, 3, 0x1000, -1, 0);
    if (mem >= 0) {
        *(volatile uint64_t *)mem = 0x123456789abcdef0ULL;
        unsigned long got = *(volatile uint64_t *)mem;
        puts("mmap roundtrip: ", 16);
        write_hex(got);
    }

    puts("xnu-wasm: guest done\n", 21);
    syscall6(SYS_exit, 0, 0, 0, 0, 0, 0);
    __builtin_unreachable();
}
