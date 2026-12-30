/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Entry points the JavaScript host calls (unkernel's js/core/kernel.ts) and
 * the thread switch.  Every kernel thread runs on its own Wasm stack: the
 * host import wasm_switch_to (JSPI) parks the current one and resumes or
 * starts the next.  __stack_pointer, the C shadow stack in linear memory,
 * is per thread too, so it is saved and restored around the switch.
 */

.functype wasm_init() -> ()
.functype wasm_thread_start(i64, i64) -> ()
.functype wasm_switch_to(i64, i64, i32, i32) -> (i64)
.import_module wasm_switch_to, unkernel
.import_name wasm_switch_to, wasm_switch_to

.globaltype __stack_pointer, i64

.section .text,"",@

/*
 * _start: called once by the host (a JSPI "promising" export) when linear
 * memory is sized.  Runs the boot thread on the boot stack (wasm_init.c).
 */
.globl _start
_start:
	.functype _start() -> ()
	i64.const wasm_boot_stack_top
	i64.load 0
	global.set __stack_pointer
	call wasm_init
	unreachable
	end_function

/*
 * ret_from_fork(prev, next): called by the host on a fresh Wasm stack when
 * a thread runs for the first time after machine_stack_attach() (or after
 * call_continuation(), which restarts the thread on a new stack).
 * next->machine.kstackptr (wasm_thread_start reads it) is its stack top.
 */
.globl ret_from_fork
ret_from_fork:
	.functype ret_from_fork(i64, i64) -> ()
	local.get 1
	i64.const wasm_kstackptr_offset
	i64.load 0
	i64.add
	i64.load 0
	global.set __stack_pointer
	local.get 0
	local.get 1
	call wasm_thread_start
	unreachable
	end_function

/*
 * thread_t wasm_arch_switch(prev, next, next_is_new, prev_dead)
 *
 * The host parks this stack and runs next.  When a thread later switches
 * back to prev, wasm_switch_to returns here with that thread; the Wasm
 * locals (and so prev's saved __stack_pointer) survived on the parked stack.
 */
.globl wasm_arch_switch
wasm_arch_switch:
	.functype wasm_arch_switch(i64, i64, i32, i32) -> (i64)
	.local i64, i64
	global.get __stack_pointer
	local.set 4
	local.get 0
	local.get 1
	local.get 2
	local.get 3
	call wasm_switch_to
	local.set 5
	local.get 4
	global.set __stack_pointer
	local.get 5
	end_function
