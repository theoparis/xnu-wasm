/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Traps on wasm: the kernel has no exception vectors, so a trap is
 * a wasm `unreachable` (the host reports it with a stack trace).
 */
#ifndef _WASM_TRAP_H_
#define _WASM_TRAP_H_

#define T_PF_PROT               0x1             /* protection violation */
#define T_PF_WRITE              0x2             /* write access */
#define T_PF_USER               0x4             /* from user state */

#if !defined(ASSEMBLER)

#define ml_recoverable_trap(code)  __builtin_trap()
#define ml_fatal_trap(code)        ({ __builtin_trap(); __builtin_unreachable(); })

#if defined(XNU_KERNEL_PRIVATE)
__attribute__((cold, always_inline))
static inline void
ml_bound_chk_soft_trap(unsigned char code)
{
	(void)code;
	__builtin_trap();
}
#endif /* XNU_KERNEL_PRIVATE */

#endif /* !ASSEMBLER */
#endif /* _WASM_TRAP_H_ */
