/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Machine-dependent task fields (the arm64 set without PAC and MTE).
 */
#define TASK_ADDITIONS_UEXC uint64_t uexc[4];

#define MACHINE_TASK \
	void * task_debug; \
	TASK_ADDITIONS_UEXC \
	bool uses_1ghz_timebase;
