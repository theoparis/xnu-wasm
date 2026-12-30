/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * pmap for the wasm kernel.
 *
 * The kernel runs without an MMU: a kernel virtual address is a linear
 * memory address and equals its physical address (phystokv/kvtophys are
 * the identity).  User address spaces are real: each user pmap owns RISC-V
 * Sv48 page tables (the format kwemu walks, see kw_emu.h), which the
 * kernel edits and kwemu reads.
 */
#ifndef _WASM_PMAP_H_
#define _WASM_PMAP_H_

#include <mach_assert.h>
#include <stdbool.h>
#include <mach/kern_return.h>
#include <mach/machine/vm_types.h>
#include <mach/vm_prot.h>
#include <mach/vm_statistics.h>
#include <mach/machine/vm_param.h>

#ifndef ASSEMBLER

typedef uint64_t pt_entry_t;    /* Sv48 PTE */
typedef uint64_t tt_entry_t;
typedef uint64_t pmap_paddr_t;

#define PT_ENTRY_NULL ((pt_entry_t *) 0)

#ifdef MACH_KERNEL_PRIVATE

#include <kern/kern_types.h>
#include <kern/queue.h>
#include <kern/locks.h>
#include <kern/ledger.h>

/* Sv48 PTE bits (kw_emu.h) */
#define WPTE_V          (1ULL << 0)
#define WPTE_R          (1ULL << 1)
#define WPTE_W          (1ULL << 2)
#define WPTE_X          (1ULL << 3)
#define WPTE_U          (1ULL << 4)
#define WPTE_G          (1ULL << 5)
#define WPTE_A          (1ULL << 6)
#define WPTE_D          (1ULL << 7)
#define WPTE_SW_WIRED   (1ULL << 8)
#define WPTE_SW_COW     (1ULL << 9)
#define WPTE_PPN_SHIFT  10
#define WPTE_PA(pte)    ((((pte) >> WPTE_PPN_SHIFT) & ((1ULL << 44) - 1)) << 12)

struct pmap {
	pmap_paddr_t            root;           /* Sv48 root table (0: kernel) */
	os_ref_atomic_t         ref_count;
	lck_ticket_t            lock;
	ledger_t                ledger;
	vm_map_address_t        min, max;
	unsigned int            type;
	bool                    is_64bit;
	bool                    nx_enabled;
	queue_chain_t           pmaps;
	struct pmap_nest        *nest;          /* nested ranges (shared region) */
	int64_t                 resident_count;
	int64_t                 wired_count;
};

extern bool    wasm_pmap_fast_fault(pmap_t pmap, vm_map_offset_t va, vm_prot_t access);
extern bool    wasm_pmap_nest_fault(pmap_t pmap, vm_map_offset_t va);
extern bool    wasm_pmap_user_access(pmap_t pmap, vm_map_offset_t va, bool write, pmap_paddr_t *pap);
extern pmap_t  wasm_pmap_active(void);
extern void    pmap_switch(pmap_t pmap, thread_t thread);

#define PMAP_TYPE_USER          0
#define PMAP_TYPE_KERNEL        1
#define PMAP_TYPE_COMMPAGE      2
#define PMAP_TYPE_NESTED        3

extern struct pmap kernel_pmap_store;

/* Start of the kernel heap: everything the kernel allocates is above it. */
#define KERNEL_PMAP_HEAP_RANGE_START VM_MIN_KERNEL_ADDRESS

#define PMAP_CONTEXT(pmap, thread)
#define PMAP_SWITCH_USER(th, new_map, my_cpu) pmap_switch_user((th), (new_map))
extern void pmap_switch_user(thread_t th, vm_map_t map);
extern void pmap_set_pmap(pmap_t pmap, thread_t thread);
extern void pmap_bootstrap(vm_offset_t);
extern void pmap_gc(void);

#define pmap_kernel() (kernel_pmap)
#define pmap_kernel_va(VA)      (((VA) >= VM_MIN_KERNEL_ADDRESS) && ((VA) <= VM_MAX_KERNEL_ADDRESS))

#define copyinmsg(from, to, cnt)        copyin(from, to, cnt)
#define copyoutmsg(from, to, cnt)       copyout(from, to, cnt)

#define MACRO_NOOP
#define pmap_copy(dst_pmap, src_pmap, dst_addr, len, src_addr) MACRO_NOOP
#define pmap_pageable(pmap, start, end, pageable) MACRO_NOOP

#define SUPERPAGE_NBASEPAGES 1

extern pmap_paddr_t kvtophys(vm_offset_t va);
extern pmap_paddr_t kvtophys_nofail(vm_offset_t va);
extern vm_map_address_t phystokv(pmap_paddr_t pa);
extern vm_map_address_t phystokv_range(pmap_paddr_t pa, vm_size_t *max_len);
extern vm_map_address_t pmap_map(vm_map_address_t va, vm_offset_t sa, vm_offset_t ea, vm_prot_t prot, unsigned int flags);
extern vm_map_address_t pmap_map_bd(vm_map_address_t va, vm_offset_t sa, vm_offset_t ea, vm_prot_t prot);
extern pmap_paddr_t pmap_find_pa(pmap_t map, addr64_t va);
extern ppnum_t pmap_find_phys(pmap_t map, addr64_t va);
extern pmap_paddr_t pmap_find_pa_nofault(pmap_t map, addr64_t va);
extern vm_map_address_t pmap_ptov(pmap_t, ppnum_t);
extern kern_return_t pmap_map_block(pmap_t pmap, addr64_t va, ppnum_t pa, uint32_t size, vm_prot_t prot, int attr, unsigned int flags);
extern kern_return_t pmap_map_block_addr(pmap_t pmap, addr64_t va, pmap_paddr_t pa, uint32_t size, vm_prot_t prot, int attr, unsigned int flags);
extern vm_map_address_t pmap_map_bd_with_options(vm_map_address_t va, vm_offset_t sa, vm_offset_t ea, vm_prot_t prot, int32_t options);
extern void pmap_pin_kernel_pages(vm_offset_t kva, size_t nbytes);
extern void pmap_unpin_kernel_pages(vm_offset_t kva, size_t nbytes);
#define PMAP_MAP_BD_DEVICE                    0x0
#define PMAP_MAP_BD_WCOMB                     0x1
#define PMAP_MAP_BD_POSTED                    0x2
#define PMAP_MAP_BD_POSTED_REORDERED          0x3
#define PMAP_MAP_BD_POSTED_COMBINED_REORDERED 0x4
#define PMAP_MAP_BD_MASK                      0x7
extern ppnum_t pmap_find_phys_nofault(pmap_t map, addr64_t va);
extern boolean_t pmap_valid_address(pmap_paddr_t addr);
extern boolean_t pmap_valid_page(ppnum_t pn);
extern boolean_t pmap_bootloader_page(ppnum_t pn);
extern boolean_t pmap_is_empty(pmap_t pmap, vm_map_offset_t start, vm_map_offset_t end);
extern void pmap_disable_NX(pmap_t pmap);
extern void pmap_set_nested(pmap_t pmap);
extern void pmap_insert_commpage(pmap_t pmap);
extern void pmap_create_commpages(vm_map_address_t *kernel_data_addr, vm_map_address_t *kernel_text_addr,
    vm_map_address_t *kernel_ro_data_addr, vm_map_address_t *user_text_addr);
extern vm_map_offset_t pmap_max_offset(boolean_t is64, unsigned int option);
extern vm_map_offset_t pmap_max_64bit_offset(unsigned int option);
extern vm_map_offset_t pmap_max_32bit_offset(unsigned int option);
boolean_t pmap_virtual_region(unsigned int region_select, vm_map_offset_t *startp, vm_map_size_t *size);
boolean_t pmap_enforces_execute_only(pmap_t pmap);
extern int copysafe(vm_map_address_t from, vm_map_address_t to, uint32_t cnt, int type, uint32_t *bytes_copied);

#define ARM_PMAP_MAX_OFFSET_DEFAULT     0x01
#define ARM_PMAP_MAX_OFFSET_MIN         0x02
#define ARM_PMAP_MAX_OFFSET_MAX         0x04
#define ARM_PMAP_MAX_OFFSET_DEVICE      0x08
#define ARM_PMAP_MAX_OFFSET_JUMBO       0x10
#define ARM_PMAP_MAX_OFFSET_EXTRA_JUMBO 0x20

static inline vm_offset_t
pmap_ro_zone_align(vm_offset_t value)
{
	return value;
}
extern void pmap_ro_zone_memcpy(zone_id_t zid, vm_offset_t va, vm_offset_t offset,
    vm_offset_t new_data, vm_size_t new_data_size);
extern uint64_t pmap_ro_zone_atomic_op(zone_id_t zid, vm_offset_t va, vm_offset_t offset,
    zro_atomic_op_t op, uint64_t value);
extern void pmap_ro_zone_bzero(zone_id_t zid, vm_offset_t va, vm_offset_t offset, vm_size_t size);

/* kwemu glue (wasm/pmap.c) */
extern struct kw_cpu *wasm_kw_cpu;

#endif /* MACH_KERNEL_PRIVATE */
#endif /* ASSEMBLER */
#endif /* _WASM_PMAP_H_ */
