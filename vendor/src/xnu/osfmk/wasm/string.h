/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * String routines wasm/string.c provides (bulk-memory memory.copy and
 * memory.fill); the rest are subrs.c's portable C versions.
 */
#ifndef _WASM_STRING_H_
#define _WASM_STRING_H_

#define __arch_bcopy                    1
#define __arch_bzero                    1
#define __arch_memcpy                   1
#define __arch_memmove                  1
#define __arch_memset                   1

#endif /* _WASM_STRING_H_ */
