/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * The real-time clock: the host's monotonic clock (WASI), in nanoseconds,
 * so the timebase is 1/1.  The "decrementer" is a deadline the kernel
 * checks whenever it can take an interrupt (wasm_interrupts.c) and waits
 * for in machine_idle().  After osfmk/arm/rtclock.c.
 */
#include <mach/mach_types.h>
#include <mach/clock_types.h>
#include <kern/clock.h>
#include <kern/thread.h>
#include <kern/timer_queue.h>
#include <kern/timer_call.h>
#include <kern/misc_protos.h>
#include <machine/commpage.h>
#include <machine/machine_routines.h>
#include <wasm/cpu_data.h>
#include <wasm/cpu_data_internal.h>
#include <wasm/wasi.h>
#include <wasm/misc_protos.h>
#include <sys/kdebug.h>

static mach_timebase_info_data_t rtclock_timebase_const = { .numer = 1, .denom = 1 };

/* mach_absolute_time() at boot: the host clock does not start at 0. */
static uint64_t rtclock_base;
uint64_t wake_abstime;                  /* no sleep/wake: stays 0 (machdep.wake_abstime) */

void
rtclock_early_init(void)
{
	rtclock_base = wasm_clock_monotonic();
}

int
rtclock_init(void)
{
	cpu_data_t *cdp = getCpuDatap();

	clock_timebase_init();
	cdp->rtcPop = EndOfAllTime;
	timer_resync_deadlines();
	return 1;
}

uint64_t
mach_absolute_time(void)
{
	return wasm_clock_monotonic() - rtclock_base;
}

uint64_t
ml_get_timebase(void)
{
	return mach_absolute_time();
}

uint64_t
mach_approximate_time(void)
{
	return mach_absolute_time();
}

/* The host's wall clock at boot, for clock_initialize_calendar(). */
uint64_t
wasm_realtime_at_boot(void)
{
	uint64_t now = wasm_clock_realtime(), up = mach_absolute_time();
	return now > up ? now - up : now;
}

void
clock_get_system_microtime(clock_sec_t *secs, clock_usec_t *microsecs)
{
	absolutetime_to_microtime(mach_absolute_time(), secs, microsecs);
}

void
clock_get_system_nanotime(clock_sec_t *secs, clock_nsec_t *nanosecs)
{
	uint64_t abstime = mach_absolute_time();

	*secs = (clock_sec_t)(abstime / NSEC_PER_SEC);
	*nanosecs = (clock_nsec_t)(abstime % NSEC_PER_SEC);
}

void
clock_gettimeofday_set_commpage(uint64_t abstime, uint64_t sec, uint64_t frac,
    uint64_t scale, uint64_t tick_per_sec)
{
	commpage_set_timestamp(abstime, sec, frac, scale, tick_per_sec);
}

void
clock_timebase_info(mach_timebase_info_t info)
{
	*info = rtclock_timebase_const;
}

void
absolutetime_to_microtime(uint64_t abstime, clock_sec_t *secs, clock_usec_t *microsecs)
{
	*secs = (clock_sec_t)(abstime / NSEC_PER_SEC);
	*microsecs = (clock_usec_t)((abstime % NSEC_PER_SEC) / NSEC_PER_USEC);
}

void
absolutetime_to_nanoseconds(uint64_t abstime, uint64_t *result)
{
	*result = abstime;
}

void
nanoseconds_to_absolutetime(uint64_t nanosecs, uint64_t *result)
{
	*result = nanosecs;
}

void
nanotime_to_absolutetime(clock_sec_t secs, clock_nsec_t nanosecs, uint64_t *result)
{
	*result = (uint64_t)secs * NSEC_PER_SEC + nanosecs;
}

void
clock_interval_to_absolutetime_interval(uint32_t interval, uint32_t scale_factor,
    uint64_t *result)
{
	*result = (uint64_t)interval * scale_factor;
}

void
machine_delay_until(uint64_t interval, uint64_t deadline)
{
	(void)interval;
	while (mach_absolute_time() < deadline) {
		/* let the host run while we spin */
		wasm_yield();
	}
}

boolean_t
ml_delay_should_spin(uint64_t interval)
{
	return interval < 10 * NSEC_PER_USEC;
}

/*
 * The decrementer: program the next timer interrupt (setPop) and take it
 * when it is due (rtclock_intr, from wasm_take_interrupts()).
 */
int
setPop(uint64_t time)
{
	cpu_data_t *cdp = getCpuDatap();
	uint64_t now = mach_absolute_time();

	cdp->rtcPop = time;
	return time > now ? (int)MIN(time - now, (uint64_t)INT32_MAX) : 0;
}

boolean_t
SetIdlePop(void)
{
	return FALSE;
}

void
ClearIdlePop(boolean_t wfi)
{
	(void)wfi;
	getCpuDatap()->cpu_idle_pop = 0;
}

void
rtclock_intr(unsigned int is_user_context)
{
	cpu_data_t *cdp = getCpuDatap();

	(void)cdp;
	timer_intr(is_user_context, 0);
}

/* Nanoseconds until the next timer interrupt, -1 for none. */
int64_t
wasm_timer_wait_ns(void)
{
	uint64_t pop = getCpuDatap()->rtcPop, now = mach_absolute_time();

	if (pop == EndOfAllTime || pop == 0) {
		return -1;
	}
	return pop > now ? (int64_t)(pop - now) : 0;
}

bool
wasm_timer_due(void)
{
	uint64_t pop = getCpuDatap()->rtcPop;

	return pop != EndOfAllTime && pop != 0 && mach_absolute_time() >= pop;
}
