/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * wasm code cannot be patched, so a static if reads its key.
 */
#ifndef _MACHINE_STATIC_IF_H
#error "do not include this file directly, use <machine/static_if.h>"
#else

#define STATIC_IF_DYNAMIC       1
#define STATIC_IF_RELATIVE      0
#define STATIC_IF_INSN_SIZE     0

typedef long static_if_offset_t;

struct static_if_entry {
	static_if_offset_t      sie_base;
	static_if_offset_t      sie_target;
	unsigned long           sie_link;
};

#define __static_if_key_enabled(n) \
	(*(volatile int16_t *)&n##_jump_key.key.sik_enable_count >= 0)

#define static_if(n)            __static_if_key_enabled(n)
#define probable_static_if(n)   __probable(__static_if_key_enabled(n))
#define improbable_static_if(n) __improbable(__static_if_key_enabled(n))

#endif /* _MACHINE_STATIC_IF_H */
