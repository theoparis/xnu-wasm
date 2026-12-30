/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * WASI preview 1 calls behind the kernel's console, clocks, idle wait,
 * command line and initrd.  Mirrors unkernel's arch/wasm/kernel/wasi.c so
 * the same host (js/core/wasi.ts) serves both kernels.
 */
#include <wasm/wasi.h>
#include <string.h>

#define WASI_POLL_CLOCK         0x1
#define WASI_POLL_STDIN         0x2

/* Exported to the host (it sets bits and reads the word). */
volatile uint32_t wasm_host_irqs __attribute__((used, aligned(8)));

static struct {
	uint8_t bounce[512];
	struct wasi_iovec iov;
	uint32_t nbytes;
	uint64_t time;
} wasi_buf __attribute__((aligned(64)));

static struct wasi_subscription wasi_subs[2];
static struct wasi_event wasi_events[2];
static uint32_t wasi_nevents;
static bool wasi_stdin_gone;
static bool wasi_stdin_readable;

static uint64_t
wasi_clock(uint32_t id)
{
	if (wasi_clock_time_get(id, 1, wasi_ptr(&wasi_buf.time))) {
		return 0;
	}
	return *(volatile uint64_t *)&wasi_buf.time;
}

uint64_t
wasm_clock_monotonic(void)
{
	return wasi_clock(WASI_CLOCK_MONOTONIC);
}

uint64_t
wasm_clock_realtime(void)
{
	return wasi_clock(WASI_CLOCK_REALTIME);
}

static size_t
wasi_write(uint32_t fd, const uint8_t *buf, size_t count)
{
	size_t done = 0;

	while (done < count) {
		const uint8_t *p = buf + done;
		size_t n = count - done;

		if ((uintptr_t)p + n > 0xffffffffULL) {
			n = n < sizeof(wasi_buf.bounce) ? n : sizeof(wasi_buf.bounce);
			memcpy(wasi_buf.bounce, p, n);
			p = wasi_buf.bounce;
		}
		wasi_buf.iov.buf = wasi_ptr(p);
		wasi_buf.iov.buf_len = (uint32_t)n;
		if (wasi_fd_write(fd, wasi_ptr(&wasi_buf.iov), 1, wasi_ptr(&wasi_buf.nbytes))) {
			break;
		}
		if (!wasi_buf.nbytes) {
			break;
		}
		done += wasi_buf.nbytes;
	}
	return done;
}

size_t
wasm_console_write(const void *buf, size_t len)
{
	return wasi_write(1, buf, len);
}

void
wasm_halt(int code)
{
	wasi_proc_exit((uint32_t)code);
}

void
wasm_panic_exit(const char *msg)
{
	wasi_write(2, (const uint8_t *)msg, strlen(msg));
	wasi_write(2, (const uint8_t *)"\n", 1);
	wasi_proc_exit(WASI_EXIT_PANIC);
}

static unsigned int
wasi_poll(unsigned int n)
{
	unsigned int fired = 0;

	if (wasi_poll_oneoff(wasi_ptr(wasi_subs), wasi_ptr(wasi_events), n,
	    wasi_ptr(&wasi_nevents))) {
		for (unsigned int i = 0; i < n; i++) {
			if (wasi_subs[i].userdata == WASI_POLL_STDIN) {
				wasi_stdin_gone = true;
			}
		}
		return 0;
	}
	for (uint32_t i = 0; i < wasi_nevents && i < 2; i++) {
		struct wasi_event *ev = &wasi_events[i];
		if (ev->userdata == WASI_POLL_STDIN && ev->error) {
			wasi_stdin_gone = true;
			continue;
		}
		fired |= (unsigned int)ev->userdata;
	}
	if (fired & WASI_POLL_STDIN) {
		wasi_stdin_readable = true;
	}
	return fired;
}

static void
wasi_sub_stdin(struct wasi_subscription *s)
{
	memset(s, 0, sizeof(*s));
	s->userdata = WASI_POLL_STDIN;
	s->tag = WASI_EVENTTYPE_FD_READ;
	s->u.fd_readwrite.fd = 0;
}

static void
wasi_sub_clock(struct wasi_subscription *s, uint64_t timeout_ns)
{
	memset(s, 0, sizeof(*s));
	s->userdata = WASI_POLL_CLOCK;
	s->tag = WASI_EVENTTYPE_CLOCK;
	s->u.clock.id = WASI_CLOCK_MONOTONIC;
	s->u.clock.timeout = timeout_ns;
	s->u.clock.precision = 1;
}

static void
wasi_raise_console_irq(void)
{
	wasm_host_irqs |= 1U << WASM_IRQ_CONSOLE;
}

bool
wasm_console_readable(void)
{
	if (wasi_stdin_gone) {
		return false;
	}
	if (wasi_stdin_readable) {
		return true;
	}
	wasi_sub_stdin(&wasi_subs[0]);
	wasi_sub_clock(&wasi_subs[1], 0);
	return (wasi_poll(2) & WASI_POLL_STDIN) != 0;
}

size_t
wasm_console_read(void *buf, size_t count)
{
	int err;

	if (!count || !wasm_console_readable()) {
		return 0;
	}
	wasi_stdin_readable = false;
	wasi_buf.iov.buf = wasi_ptr(wasi_buf.bounce);
	wasi_buf.iov.buf_len = (uint32_t)(count < sizeof(wasi_buf.bounce) ? count : sizeof(wasi_buf.bounce));
	err = wasi_fd_read(0, wasi_ptr(&wasi_buf.iov), 1, wasi_ptr(&wasi_buf.nbytes));
	if (err == WASI_EAGAIN) {
		return 0;
	}
	if (err || !wasi_buf.nbytes) {
		wasi_stdin_gone = true;
		return 0;
	}
	memcpy(buf, wasi_buf.bounce, wasi_buf.nbytes);
	return wasi_buf.nbytes;
}

/*
 * Wait for console input, a host event (which wakes poll_oneoff early) or
 * the timeout (< 0: none).  This is where the host's event loop runs.
 */
void
wasm_idle(int64_t timeout_ns)
{
	unsigned int n = 0;

	if (!wasi_stdin_gone) {
		wasi_sub_stdin(&wasi_subs[n++]);
	}
	if (timeout_ns >= 0) {
		wasi_sub_clock(&wasi_subs[n++], (uint64_t)timeout_ns);
	} else if (!n) {
		wasi_sub_clock(&wasi_subs[n++], 60ULL * 1000000000ULL);
	}
	if (wasi_poll(n) & WASI_POLL_STDIN) {
		wasi_raise_console_irq();
	}
}

/* Let the host's event loop run while user code keeps the CPU busy. */
void
wasm_yield(void)
{
	wasi_sched_yield();
	if (wasm_console_readable()) {
		wasi_raise_console_irq();
	}
}

void
wasm_random(void *buf, size_t len)
{
	uint8_t *p = buf;

	while (len) {
		uint32_t n = len > 65536 ? 65536 : (uint32_t)len;
		if (wasi_random_get(wasi_ptr(p), n)) {
			break;
		}
		p += n;
		len -= n;
	}
}

/* The command line: the host's argv[1..], joined with spaces. */
static char wasi_argv_buf[4096];
static uint32_t wasi_argv[64];

size_t
wasm_cmdline(char *buf, size_t size)
{
	uint32_t argc = 0, argv_size = 0;
	uintptr_t lo = (uintptr_t)wasi_argv_buf, hi = lo + sizeof(wasi_argv_buf);
	size_t len = 0;

	if (!size) {
		return 0;
	}
	buf[0] = '\0';
	if (wasi_args_sizes_get(wasi_ptr(&argc), wasi_ptr(&argv_size))) {
		return 0;
	}
	if (argc > 64 || argv_size >= sizeof(wasi_argv_buf)) {
		return 0;
	}
	memset(wasi_argv_buf, 0, sizeof(wasi_argv_buf));
	if (wasi_args_get(wasi_ptr(wasi_argv), wasi_ptr(wasi_argv_buf))) {
		return 0;
	}
	for (uint32_t i = 1; i < argc; i++) {
		const char *a = (const char *)(uintptr_t)wasi_argv[i];
		if ((uintptr_t)a < lo || (uintptr_t)a >= hi) {
			continue;
		}
		size_t alen = strnlen(a, hi - (uintptr_t)a);
		if (len && len + 1 < size) {
			buf[len++] = ' ';
		}
		if (len + alen >= size) {
			alen = size - len - 1;
		}
		memcpy(buf + len, a, alen);
		len += alen;
		buf[len] = '\0';
	}
	return len;
}

/*
 * The initrd: the file "initrd" in a preopened directory.  alloc() gives
 * page-aligned memory for it; returns NULL (and *sizep 0) without one.
 */
static const char wasi_initrd_name[] = "initrd";
static struct wasi_prestat wasi_prestat;
static struct wasi_filestat wasi_filestat;
static uint32_t wasi_initrd_fd;

void *
wasm_load_initrd(uint64_t *sizep, void *(*alloc)(size_t))
{
	*sizep = 0;
	for (uint32_t dir = 3; dir < 3 + 64; dir++) {
		int err = wasi_fd_prestat_get(dir, wasi_ptr(&wasi_prestat));
		if (err == WASI_EBADF) {
			break;
		}
		if (err || wasi_prestat.tag != WASI_PREOPENTYPE_DIR) {
			continue;
		}
		err = wasi_path_open(dir, 1, wasi_ptr(wasi_initrd_name),
		    (uint32_t)strlen(wasi_initrd_name), 0,
		    WASI_RIGHT_FD_READ | (1ULL << 21), 0, 0, wasi_ptr(&wasi_initrd_fd));
		if (err) {
			continue;
		}
		if (wasi_fd_filestat_get(wasi_initrd_fd, wasi_ptr(&wasi_filestat)) ||
		    !wasi_filestat.size) {
			wasi_fd_close(wasi_initrd_fd);
			return NULL;
		}
		uint64_t size = wasi_filestat.size, done = 0;
		uint8_t *base = alloc((size_t)size);
		if (!base) {
			wasi_fd_close(wasi_initrd_fd);
			return NULL;
		}
		while (done < size) {
			uint64_t n = size - done;
			wasi_buf.iov.buf = wasi_ptr(base + done);
			wasi_buf.iov.buf_len = (uint32_t)(n > (1ULL << 30) ? (1ULL << 30) : n);
			if (wasi_fd_read(wasi_initrd_fd, wasi_ptr(&wasi_buf.iov), 1,
			    wasi_ptr(&wasi_buf.nbytes)) || !wasi_buf.nbytes) {
				break;
			}
			done += wasi_buf.nbytes;
		}
		wasi_fd_close(wasi_initrd_fd);
		if (done != size) {
			return NULL;
		}
		*sizep = done;
		return base;
	}
	return NULL;
}
