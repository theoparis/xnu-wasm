/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * The kernel's services from the JavaScript host: a WASI preview 1 subset
 * (console, clocks, idle, command line, initrd, exit) and the "unkernel"
 * module (thread switch, interrupt word).  The host is unkernel's
 * js/core (kernel.ts, wasi.ts); pointers in WASI calls are 32-bit, so
 * everything passed to them lives below 4 GiB (all of the kernel does).
 */
#ifndef _WASM_WASI_H_
#define _WASM_WASI_H_

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#define __wasi_import(name) \
	__attribute__((import_module("wasi_snapshot_preview1"), import_name(#name)))

#define WASI_ESUCCESS           0
#define WASI_EAGAIN             6
#define WASI_EBADF              8
#define WASI_EINVAL             28
#define WASI_ENOENT             44

#define WASI_CLOCK_REALTIME     0
#define WASI_CLOCK_MONOTONIC    1

#define WASI_EVENTTYPE_CLOCK    0
#define WASI_EVENTTYPE_FD_READ  1

#define WASI_PREOPENTYPE_DIR    0
#define WASI_RIGHT_FD_READ      (1ULL << 1)

/* The host's exit codes (wasi.ts): 253 is a panic, its message on fd 2. */
#define WASI_EXIT_PANIC         253

struct wasi_iovec {
	uint32_t buf;
	uint32_t buf_len;
};

struct wasi_subscription {
	uint64_t userdata;
	uint8_t tag;
	union {
		struct {
			uint32_t id;
			uint64_t timeout;
			uint64_t precision;
			uint16_t flags;
		} clock;
		struct {
			uint32_t fd;
		} fd_readwrite;
	} u;
};

struct wasi_event {
	uint64_t userdata;
	uint16_t error;
	uint8_t type;
	struct {
		uint64_t nbytes;
		uint16_t flags;
	} fd_readwrite;
};

struct wasi_prestat {
	uint8_t tag;
	uint32_t dir_name_len;
};

struct wasi_filestat {
	uint64_t dev;
	uint64_t ino;
	uint8_t filetype;
	uint64_t nlink;
	uint64_t size;
	uint64_t atim;
	uint64_t mtim;
	uint64_t ctim;
};

_Static_assert(sizeof(struct wasi_subscription) == 48, "wasi_subscription");
_Static_assert(sizeof(struct wasi_event) == 32, "wasi_event");
_Static_assert(sizeof(struct wasi_filestat) == 64, "wasi_filestat");

int wasi_args_sizes_get(uint32_t argc, uint32_t argv_buf_size) __wasi_import(args_sizes_get);
int wasi_args_get(uint32_t argv, uint32_t argv_buf) __wasi_import(args_get);
int wasi_clock_time_get(uint32_t id, uint64_t precision, uint32_t time) __wasi_import(clock_time_get);
int wasi_random_get(uint32_t buf, uint32_t buf_len) __wasi_import(random_get);
int wasi_fd_write(uint32_t fd, uint32_t iovs, uint32_t iovs_len, uint32_t nwritten) __wasi_import(fd_write);
int wasi_fd_read(uint32_t fd, uint32_t iovs, uint32_t iovs_len, uint32_t nread) __wasi_import(fd_read);
int wasi_fd_close(uint32_t fd) __wasi_import(fd_close);
int wasi_fd_filestat_get(uint32_t fd, uint32_t buf) __wasi_import(fd_filestat_get);
int wasi_fd_prestat_get(uint32_t fd, uint32_t buf) __wasi_import(fd_prestat_get);
int wasi_fd_prestat_dir_name(uint32_t fd, uint32_t path, uint32_t path_len) __wasi_import(fd_prestat_dir_name);
int wasi_path_open(uint32_t fd, uint32_t dirflags, uint32_t path, uint32_t path_len,
    uint32_t oflags, uint64_t rights_base, uint64_t rights_inheriting,
    uint32_t fdflags, uint32_t opened_fd) __wasi_import(path_open);
int wasi_poll_oneoff(uint32_t in, uint32_t out, uint32_t nsubscriptions,
    uint32_t nevents) __wasi_import(poll_oneoff);
int wasi_sched_yield(void) __wasi_import(sched_yield);
void wasi_proc_exit(uint32_t rval) __wasi_import(proc_exit) __attribute__((noreturn));

#define wasi_ptr(p)     ((uint32_t)(uintptr_t)(p))

/*
 * Host interrupt bits in wasm_host_irqs (unkernel's kernel.ts): the host
 * sets them and wakes an idle kernel; kwemu stops guest code when the word
 * becomes non-zero.
 */
#define WASM_IRQ_TIMER          0       /* not used by the host */
#define WASM_IRQ_CONSOLE        1       /* console input pending */
#define WASM_IRQ_NET            2       /* network frames queued */
#define WASM_IRQ_BLOCK          3       /* block completions */
#define WASM_IRQ_SYNC           4       /* write back all file systems */
extern volatile uint32_t wasm_host_irqs;

/* wasi.c */
extern uint64_t wasm_clock_monotonic(void);
extern uint64_t wasm_clock_realtime(void);
extern size_t   wasm_console_write(const void *buf, size_t len);
extern size_t   wasm_console_read(void *buf, size_t len);
extern bool     wasm_console_readable(void);
extern void     wasm_idle(int64_t timeout_ns);
extern void     wasm_yield(void);
extern void     wasm_random(void *buf, size_t len);
extern void     wasm_panic_exit(const char *msg) __attribute__((noreturn));
extern void     wasm_halt(int code) __attribute__((noreturn));
extern size_t   wasm_cmdline(char *buf, size_t size);
extern void    *wasm_load_initrd(uint64_t *sizep, void *(*alloc)(size_t));
extern void    *wasm_boot_initrd(uint64_t *sizep);

#endif /* _WASM_WASI_H_ */
