/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Virtual memory parameters of the wasm kernel.
 *
 * User space is Darwin/arm64 with 4 KiB pages (kwemu's Sv48 tables) and
 * arm64's MacOSX address-space limit.  The kernel runs in wasm linear
 * memory without an MMU: kernel virtual addresses are linear addresses,
 * equal to physical ones, and lie below 4 GiB.
 */
#ifndef _MACH_WASM_VM_PARAM_H_
#define _MACH_WASM_VM_PARAM_H_

#if !defined (KERNEL) && !defined (__ASSEMBLER__)
#include <mach/vm_page_size.h>
#endif

#define BYTE_SIZE       8       /* byte size in bits */

#if defined (KERNEL)
#ifndef __ASSEMBLER__
#define PAGE_SHIFT_CONST        12
#define PAGE_SHIFT              PAGE_SHIFT_CONST
#define PAGE_SIZE               (1 << PAGE_SHIFT)
#define PAGE_MASK               (PAGE_SIZE-1)
#define VM_PAGE_SIZE            PAGE_SIZE
#define machine_ptob(x)         ((x) << PAGE_SHIFT)
#define TEST_PAGE_SIZE_16K      0
#define TEST_PAGE_SIZE_4K       1
#endif
#else
#define PAGE_SHIFT              vm_page_shift
#define PAGE_SIZE               vm_page_size
#define PAGE_MASK               vm_page_mask
#define VM_PAGE_SIZE            vm_page_size
#define machine_ptob(x)         ((x) << PAGE_SHIFT)
#endif

#define PAGE_MAX_SHIFT          14
#define PAGE_MAX_SIZE           (1 << PAGE_MAX_SHIFT)
#define PAGE_MAX_MASK           (PAGE_MAX_SIZE-1)
#define PAGE_MIN_SHIFT          12
#define PAGE_MIN_SIZE           (1 << PAGE_MIN_SHIFT)
#define PAGE_MIN_MASK           (PAGE_MIN_SIZE-1)

#define VM_MAX_PAGE_ADDRESS     MACH_VM_MAX_ADDRESS

#ifndef __ASSEMBLER__

#ifdef  MACH_KERNEL_PRIVATE
#define VM32_SUPPORT            1
#define VM32_MIN_ADDRESS        ((vm32_offset_t) 0)
#define VM32_MAX_ADDRESS        ((vm32_offset_t) (VM_MAX_ADDRESS & 0xFFFFFFFF))
#endif

#define VM_MIN_ADDRESS          ((vm_address_t) 0x0000000000000000ULL)
#define VM_MAX_ADDRESS          ((vm_address_t) 0x00000000F0000000ULL)
#define MACH_VM_MIN_ADDRESS_RAW 0x0ULL
#define MACH_VM_MAX_ADDRESS_RAW 0x00007FFFFE000000ULL
#if XNU_KERNEL_PRIVATE
#define VM_LARGE_FILE_THRESHOLD (1ULL << 30)
#define MACH_VM_JUMBO_ADDRESS   ((mach_vm_offset_t) 0x0000000FC0000000ULL)
#endif
#define MACH_VM_MIN_ADDRESS     ((mach_vm_offset_t) MACH_VM_MIN_ADDRESS_RAW)
#define MACH_VM_MAX_ADDRESS     ((mach_vm_offset_t) MACH_VM_MAX_ADDRESS_RAW)
#define MACH_VM_MIN_GPU_CARVEOUT_ADDRESS_RAW 0x0000001000000000ULL
#define MACH_VM_MAX_GPU_CARVEOUT_ADDRESS_RAW 0x0000007000000000ULL
#define MACH_VM_MIN_GPU_CARVEOUT_ADDRESS     ((mach_vm_offset_t) MACH_VM_MIN_GPU_CARVEOUT_ADDRESS_RAW)
#define MACH_VM_MAX_GPU_CARVEOUT_ADDRESS     ((mach_vm_offset_t) MACH_VM_MAX_GPU_CARVEOUT_ADDRESS_RAW)

#define VM_MAP_MIN_ADDRESS      VM_MIN_ADDRESS
#define VM_MAP_MAX_ADDRESS      VM_MAX_ADDRESS

#ifdef  KERNEL

#define TiB(x)                  ((0ULL + (x)) << 40)
#define GiB(x)                  ((0ULL + (x)) << 30)
#define KALLOC_MINSIZE          16
#define KALLOC_LOG2_MINALIGN    4

/* The whole linear memory, but page 0 (NULL). */
#define VM_KERNEL_POINTER_SIGNIFICANT_BITS  32
#define VM_MIN_KERNEL_ADDRESS   ((vm_address_t) 0x0000000000001000ULL)
#define VM_MAX_KERNEL_ADDRESS   ((vm_address_t) 0x00000000ffffffffULL)
#define VM_MIN_KERNEL_AND_KEXT_ADDRESS  VM_MIN_KERNEL_ADDRESS

#define VM_USER_STRIP_TBI(_v)           (_v)
#define _VM_KERNEL_STRIP_PTR(_v)        (_v)
#define VM_KERNEL_STRIP_PTR(_va)        ((uintptr_t)(_va))
#define VM_KERNEL_STRIP_UPTR(_va)       (VM_KERNEL_STRIP_PTR(_va))
#define VM_KERNEL_ADDRESS(_va)  \
	((VM_KERNEL_STRIP_PTR(_va) >= VM_MIN_KERNEL_ADDRESS) && \
	 (VM_KERNEL_STRIP_PTR(_va) <= VM_MAX_KERNEL_ADDRESS))
#define VM_USER_STRIP_PTR(_v)           (_v)
#define ML_ADDRPERM(addr, slide)        ((addr) + (slide))

#ifdef  MACH_KERNEL_PRIVATE
extern unsigned long            gVirtBase, gPhysBase, gPhysSize;
#define isphysmem(a)            (((vm_address_t)(a) - gPhysBase) < gPhysSize)
#define physmap_enclosed(a)     isphysmem(a)
#include <stdint.h>
extern uint64_t                 gDramBase, gDramSize;
#define is_dram_addr(addr)      (((uint64_t)(addr) - gDramBase) < gDramSize)
#endif

#ifdef  XNU_KERNEL_PRIVATE
/* A kernel stack is a wasm shadow stack (C locals that need an address). */
#define KERNEL_STACK_SIZE       (4*4096)
#endif

#define INTSTACK_SIZE           (4*4096)

#ifdef  MACH_KERNEL_PRIVATE
#define VM_KERNEL_LINK_ADDRESS  ((vm_address_t) 0)
#endif

#endif  /* KERNEL */
#endif  /* !__ASSEMBLER__ */

#define SWI_SYSCALL     0x80

#endif  /* _MACH_WASM_VM_PARAM_H_ */
