/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * The physical map of the wasm machine.
 *
 * The kernel has no MMU: it runs as Wasm code on linear memory, and a
 * kernel virtual address is the physical address ("physical" means a
 * linear-memory address, page 0 never used).  So the kernel pmap holds no
 * tables.  A kernel mapping of page P at address V is the identity case,
 * V == ptoa(P): vm_kern.c hands kernel_memory_populate() exactly the page
 * behind each address (vm_page_claim_identity()).  The few other kernel
 * mappings (paging windows, vm_map_enter_upl() into the kernel map) are
 * aliases: the page behind V is claimed as storage, P's contents are
 * copied in, and copied back to P when the mapping goes away; while it
 * exists phystokv(P) is V, so the kernel's physical accesses see one copy.
 *
 * User pmaps are real page tables, walked by kwemu (the AArch64 EL0
 * emulator) like hardware: the RISC-V Sv48 format, 4 KiB pages, 4 levels,
 * physical address == linear address (kw_cpu.phys_base 0).  kwemu never
 * writes a PTE: an access with A clear, or a store with D clear, faults,
 * and wasm_pmap_fast_fault() sets the bit.  That is how references and
 * modifications are tracked (pp_attr).  pv lists record every user
 * mapping of a managed page for pmap_page_protect() and pmap_disconnect().
 *
 * Nesting (the shared region): pmap_nest() records the range; a fault in
 * it links the grand pmap's level-2 entry to the nested pmap's level-3
 * table, so both see the same leaves.  One CPU, so one lock for all.
 */
#include <mach/mach_types.h>
#include <mach/vm_param.h>
#include <mach/vm_prot.h>
#include <kern/kalloc.h>
#include <kern/ledger.h>
#include <kern/misc_protos.h>
#include <kern/simple_lock.h>
#include <kern/startup.h>
#include <kern/task.h>
#include <kern/thread.h>
#include <kern/zalloc.h>
#include <kern/zalloc_internal.h>
#include <vm/pmap.h>
#include <vm/vm_kern_xnu.h>
#include <vm/vm_map_xnu.h>
#include <vm/vm_page_internal.h>
#include <vm/vm_fault_xnu.h>
#include <machine/machine_routines.h>
#include <wasm/cpu_data_internal.h>
#include <wasm/misc_protos.h>
#include <wasm/kw_emu.h>
#include <machine/cpu_capabilities.h>

#define PT_LEVELS       4
#define PT_ENTRIES      512
#define PT_SHIFT(l)     (39 - 9 * (l))          /* level 0 is the root */
#define PT_INDEX(va, l) (((va) >> PT_SHIFT(l)) & (PT_ENTRIES - 1))
#define L2_SIZE         (1ULL << PT_SHIFT(2))   /* one level-3 table: 2 MiB */

#define WPTE_LEAF_MASK  (WPTE_R | WPTE_W | WPTE_X)
#define WPTE_IS_TABLE(e) (((e) & WPTE_V) && !((e) & WPTE_LEAF_MASK))
#define WPTE_SW_NESTED  WPTE_SW_COW             /* on a table entry: not ours */
#define WPTE_MAKE(pa)   ((((pa) >> 12) << WPTE_PPN_SHIFT))

/* pp_attr bits */
#define PP_REF          0x01
#define PP_MOD          0x02
#define PP_NOENCRYPT    0x04
#define PP_ALIASED      0x08

struct pv_entry {
	struct pv_entry *next;
	pmap_t          pmap;
	vm_map_offset_t va;
};

struct kalias {
	struct kalias   *next_va, *next_pn;
	vm_offset_t     va;
	ppnum_t         pn;
	vm_page_t       storage;        /* the page behind va */
};

struct pmap_nest {
	struct pmap_nest *next;
	pmap_t          subord;
	vm_map_offset_t start, end;
};

SECURITY_READ_ONLY_LATE(struct pmap) kernel_pmap_store;
SECURITY_READ_ONLY_LATE(const pmap_t) kernel_pmap = &kernel_pmap_store;

struct kw_cpu *wasm_kw_cpu;
static pmap_t wasm_active_pmap;

/* Physical memory: [0, mem_size); the VM gets [avail_start, avail_end). */
static pmap_paddr_t avail_start, avail_end, first_avail;
ppnum_t pmap_first_pnum = 0;                    /* atop(gDramBase): memory starts at 0 */
static ppnum_t pmap_npages;
static struct pv_entry **pv_head;
static uint8_t *pp_attr;
static unsigned int pmap_free_count;

static SIMPLE_LOCK_DECLARE(pmap_lock, 0);
static SIMPLE_LOCK_DECLARE(pmap_phys_lock, 0);

#define KALIAS_BUCKETS 256
static struct kalias *kalias_by_va[KALIAS_BUCKETS], *kalias_by_pn[KALIAS_BUCKETS];
static unsigned int kalias_count;

static ZONE_DEFINE_TYPE(pmap_zone, "pmap", struct pmap, ZC_NOENCRYPT);
static ZONE_DEFINE_TYPE(pv_zone, "pv_entry", struct pv_entry, ZC_NOENCRYPT);
static ZONE_DEFINE_TYPE(kalias_zone, "pmap kalias", struct kalias, ZC_NOENCRYPT);
static ZONE_DEFINE_TYPE(nest_zone, "pmap nest", struct pmap_nest, ZC_NOENCRYPT);

unsigned int pmap_query_page_info_retries;

static inline bool
pn_managed(ppnum_t pn)
{
	return pn != 0 && pn < pmap_npages && pv_head != NULL;
}

/*
 * Which managed pages the kernel maps (at their identity address): set by
 * pmap_enter(kernel_pmap), cleared by pmap_remove(kernel_pmap).  Lets
 * pmap_find_phys(kernel_pmap) tell populated kernel memory from a free
 * page that merely has the same address (zone_meta_populate() and others
 * rely on it).  Pages below vm_pages_first_pnum (the kernel, what
 * pmap_steal_memory() took) are always mapped.
 */
static uint64_t *kmapped;
extern ppnum_t vm_pages_first_pnum;

static inline void
kmapped_set(ppnum_t pn, bool on)
{
	if (pn >= pmap_npages) {
		return;
	}
	if (on) {
		os_atomic_or(&kmapped[pn / 64], 1ULL << (pn % 64), relaxed);
	} else {
		os_atomic_andnot(&kmapped[pn / 64], 1ULL << (pn % 64), relaxed);
	}
}

static inline bool
kmapped_test(ppnum_t pn)
{
	if (pn == 0 || pn >= pmap_npages) {
		return false;
	}
	if (vm_pages_first_pnum == 0 || pn < vm_pages_first_pnum) {
		return true;
	}
	return (os_atomic_load(&kmapped[pn / 64], relaxed) >> (pn % 64)) & 1;
}

static inline void
pmap_lock_all(void)
{
	simple_lock(&pmap_lock, LCK_GRP_NULL);
}

static inline void
pmap_unlock_all(void)
{
	simple_unlock(&pmap_lock);
}

static inline uint64_t *
pt_table(pmap_paddr_t pa)
{
	return (uint64_t *)(uintptr_t)pa;
}

static void
pmap_tlb_flush(pmap_t pmap, vm_map_offset_t start, vm_map_offset_t end)
{
	if (wasm_kw_cpu == NULL) {
		return;
	}
	if (pmap == wasm_active_pmap || pmap->type == PMAP_TYPE_NESTED) {
		kw_flush_tlb_range(wasm_kw_cpu, start, end);
	}
}

#pragma mark bootstrap

/*
 * The kernel image and its early allocations are at [0, first_avail).
 * Everything above is the VM's: pmap_steal_memory() takes pages from the
 * bottom (VA == PA, so the VM's virtual_space_start follows avail_start),
 * vm_page_bootstrap() the rest.
 */
void
pmap_bootstrap(vm_offset_t first_free)
{
	vm_size_t sz;

	kernel_pmap->root = 0;
	kernel_pmap->type = PMAP_TYPE_KERNEL;
	kernel_pmap->is_64bit = true;
	kernel_pmap->min = VM_MIN_KERNEL_ADDRESS;
	kernel_pmap->max = mem_size;
	os_ref_init_count_raw(&kernel_pmap->ref_count, NULL, 1);

	first_avail = round_page(first_free);
	pmap_npages = (ppnum_t)atop(mem_size);

	/* page tables of the pv heads and attributes: right above the kernel */
	sz = round_page(pmap_npages * sizeof(struct pv_entry *));
	pv_head = (struct pv_entry **)first_avail;
	bzero(pv_head, sz);
	first_avail += sz;
	sz = round_page(pmap_npages * sizeof(uint8_t));
	pp_attr = (uint8_t *)first_avail;
	bzero(pp_attr, sz);
	first_avail += sz;
	sz = round_page((pmap_npages + 63) / 64 * sizeof(uint64_t));
	kmapped = (uint64_t *)first_avail;
	bzero(kmapped, sz);
	first_avail += sz;

	avail_start = first_avail;
	avail_end = trunc_page(mem_size);
	pmap_free_count = (unsigned int)atop(avail_end - avail_start);
}

void
pmap_virtual_space(vm_offset_t *startp, vm_offset_t *endp)
{
	*startp = avail_start;
	*endp = avail_end;
}

boolean_t
pmap_virtual_region(unsigned int region_select, vm_map_offset_t *startp, vm_map_size_t *size)
{
	(void)region_select; (void)startp; (void)size;
	return FALSE;
}

uint_t
pmap_free_pages(void)
{
	return pmap_free_count;
}

uint_t
pmap_free_pages_span(void)
{
	return (uint_t)atop(avail_end - avail_start);
}

boolean_t
pmap_next_page_hi(ppnum_t *pnum, boolean_t might_free)
{
	(void)might_free;
	return pmap_next_page(pnum);
}

boolean_t
pmap_next_page(ppnum_t *pnum)
{
	if (avail_start >= avail_end) {
		return FALSE;
	}
	*pnum = (ppnum_t)atop(avail_start);
	avail_start += PAGE_SIZE;
	pmap_free_count--;
	return TRUE;
}

void
pmap_init(void)
{
}

boolean_t
pmap_valid_page(ppnum_t pn)
{
	return pn != 0 && pn < pmap_npages;
}

boolean_t
pmap_valid_address(pmap_paddr_t addr)
{
	return pmap_valid_page((ppnum_t)atop(addr));
}

boolean_t
pmap_bootloader_page(ppnum_t pn)
{
	(void)pn;
	return FALSE;
}

bool
pmap_is_page_restricted(ppnum_t pn)
{
	(void)pn;
	return false;
}

bool
pmap_in_ppl(void)
{
	return false;
}

#pragma mark kernel aliases

static inline unsigned int
kalias_hash(uint64_t key)
{
	return (unsigned int)((key ^ (key >> 8)) % KALIAS_BUCKETS);
}

static struct kalias *
kalias_find_va(vm_offset_t va)
{
	for (struct kalias *a = kalias_by_va[kalias_hash(atop(va))]; a; a = a->next_va) {
		if (a->va == trunc_page(va)) {
			return a;
		}
	}
	return NULL;
}

static struct kalias *
kalias_find_pn(ppnum_t pn)
{
	if (pn_managed(pn) && !(pp_attr[pn] & PP_ALIASED)) {
		return NULL;
	}
	for (struct kalias *a = kalias_by_pn[kalias_hash(pn)]; a; a = a->next_pn) {
		if (a->pn == pn) {
			return a;
		}
	}
	return NULL;
}

static void
kalias_unlink(struct kalias *a)
{
	struct kalias **pp;

	for (pp = &kalias_by_va[kalias_hash(atop(a->va))]; *pp != a; pp = &(*pp)->next_va) {
	}
	*pp = a->next_va;
	for (pp = &kalias_by_pn[kalias_hash(a->pn)]; *pp != a; pp = &(*pp)->next_pn) {
	}
	*pp = a->next_pn;
	if (pn_managed(a->pn)) {
		pp_attr[a->pn] &= ~PP_ALIASED;
	}
	kalias_count--;
}

/* Where the kernel reaches physical address pa. */
vm_map_address_t
phystokv(pmap_paddr_t pa)
{
	if (__improbable(kalias_count != 0)) {
		struct kalias *a = kalias_find_pn((ppnum_t)atop(pa));
		if (a) {
			return a->va + (pa & PAGE_MASK);
		}
	}
	return (vm_map_address_t)pa;
}

vm_map_address_t
phystokv_range(pmap_paddr_t pa, vm_size_t *max_len)
{
	vm_size_t left = PAGE_SIZE - (pa & PAGE_MASK);

	if (kalias_count != 0 && kalias_find_pn((ppnum_t)atop(pa))) {
		if (*max_len > left) {
			*max_len = left;
		}
	}
	return phystokv(pa);
}

pmap_paddr_t
kvtophys(vm_offset_t va)
{
	if (__improbable(kalias_count != 0)) {
		struct kalias *a = kalias_find_va(va);
		if (a) {
			return ptoa(a->pn) + (va & PAGE_MASK);
		}
	}
	if (va == 0 || va >= mem_size) {
		return 0;
	}
	return (pmap_paddr_t)va;
}

pmap_paddr_t
kvtophys_nofail(vm_offset_t va)
{
	pmap_paddr_t pa = kvtophys(va);

	if (pa == 0) {
		panic("kvtophys_nofail(%p)", (void *)va);
	}
	return pa;
}

vm_map_address_t
pmap_ptov(pmap_t pmap, ppnum_t pn)
{
	(void)pmap;
	return phystokv(ptoa(pn));
}

/*
 * pmap_enter(kernel_pmap, va, pn) with va != ptoa(pn): claim the page
 * behind va (vm_page_claim_identity() may relocate a user page, which
 * takes pmap_lock, so this runs unlocked) and copy pn in.
 */
static kern_return_t
kalias_enter(vm_offset_t va, ppnum_t pn, unsigned int options)
{
	struct kalias *a = kalias_find_va(va);
	vm_page_t storage;

	if (a != NULL) {
		if (a->pn == pn) {
			return KERN_SUCCESS;
		}
		panic("pmap: kernel address %p aliased to 0x%x, now 0x%x", (void *)va, a->pn, pn);
	}
	if (kalias_find_pn(pn)) {
		panic("pmap: page 0x%x mapped in the kernel twice (%p)", pn, (void *)va);
	}
	if (pn_managed(pn) && pv_head[pn] != NULL) {
		panic("pmap: kernel alias of page 0x%x that user space maps", pn);
	}
	a = zalloc_flags(kalias_zone, (options & PMAP_OPTIONS_NOWAIT) ? Z_NOWAIT : Z_WAITOK | Z_NOFAIL);
	if (a == NULL) {
		return KERN_RESOURCE_SHORTAGE;
	}
	storage = vm_page_claim_identity((ppnum_t)atop(va), VM_PAGE_NULL);
	memcpy((void *)trunc_page(va), (const void *)ptoa(pn), PAGE_SIZE);

	pmap_lock_all();
	a->va = trunc_page(va);
	a->pn = pn;
	a->storage = storage;
	a->next_va = kalias_by_va[kalias_hash(atop(a->va))];
	kalias_by_va[kalias_hash(atop(a->va))] = a;
	a->next_pn = kalias_by_pn[kalias_hash(pn)];
	kalias_by_pn[kalias_hash(pn)] = a;
	if (pn_managed(pn)) {
		pp_attr[pn] |= PP_ALIASED | PP_REF;
	}
	kalias_count++;
	pmap_unlock_all();
	return KERN_SUCCESS;
}

static void
kalias_remove(vm_offset_t start, vm_offset_t end)
{
	for (vm_offset_t va = trunc_page(start); va < end; va += PAGE_SIZE) {
		struct kalias *a;

		pmap_lock_all();
		a = kalias_find_va(va);
		if (a) {
			kalias_unlink(a);
		}
		pmap_unlock_all();
		if (a == NULL) {
			continue;
		}
		memcpy((void *)ptoa(a->pn), (const void *)a->va, PAGE_SIZE);
		if (pn_managed(a->pn)) {
			pp_attr[a->pn] |= PP_MOD;
		}
		vm_page_release(a->storage, VMP_RELEASE_NONE);
		zfree(kalias_zone, a);
	}
}

#pragma mark page tables

static pmap_paddr_t
pt_alloc(bool nowait)
{
	kern_return_t kr;
	vm_offset_t va;

	kr = kmem_alloc(kernel_map, &va, PAGE_SIZE,
	    KMA_ZERO | KMA_KOBJECT | KMA_PERMANENT | (nowait ? KMA_NOPAGEWAIT : KMA_NOFAIL),
	    VM_KERN_MEMORY_PTE);
	if (kr != KERN_SUCCESS) {
		return 0;
	}
	return (pmap_paddr_t)va;
}

/* Tables are KMA_PERMANENT kernel pages, recycled through this list. */
static pmap_paddr_t pt_free_list;

/* Locked. */
static void
pt_free(pmap_paddr_t pa)
{
	*(pmap_paddr_t *)pa = pt_free_list;
	pt_free_list = pa;
}

static pmap_paddr_t
pt_get(bool nowait)
{
	pmap_paddr_t pa;

	pmap_lock_all();
	pa = pt_free_list;
	if (pa) {
		pt_free_list = *(pmap_paddr_t *)pa;
	}
	pmap_unlock_all();
	if (pa) {
		bzero((void *)pa, PAGE_SIZE);
		return pa;
	}
	return pt_alloc(nowait);
}

/* True if va falls in a level-2 entry owned by a nested pmap.  Locked. */
static bool
pt_is_nested(pmap_t pmap, vm_map_offset_t va)
{
	pmap_paddr_t table = pmap->root;

	if (va >> 47) {
		return false;
	}
	for (int l = 0; l < 3; l++) {
		uint64_t e = pt_table(table)[PT_INDEX(va, l)];
		if (!WPTE_IS_TABLE(e)) {
			return false;
		}
		if (l == 2 && (e & WPTE_SW_NESTED)) {
			return true;
		}
		table = WPTE_PA(e);
	}
	return false;
}

/*
 * The level-3 entry for va, or NULL; *missing is the level whose table is
 * absent (to allocate one and retry).  Locked.
 */
static uint64_t *
pt_walk(pmap_t pmap, vm_map_offset_t va, int *missing)
{
	pmap_paddr_t table = pmap->root;

	if (va >> 47) {
		/* beyond Sv48's lower half: the index bits would alias a mapped page */
		if (missing) {
			*missing = 0;
		}
		return NULL;
	}
	for (int l = 0; l < PT_LEVELS - 1; l++) {
		uint64_t e = pt_table(table)[PT_INDEX(va, l)];
		if (!WPTE_IS_TABLE(e)) {
			if (missing) {
				*missing = l;
			}
			return NULL;
		}
		table = WPTE_PA(e);
	}
	return &pt_table(table)[PT_INDEX(va, PT_LEVELS - 1)];
}

/* Install a new table at level l for va.  Locked. */
static void
pt_link(pmap_t pmap, vm_map_offset_t va, int l, pmap_paddr_t newtable)
{
	pmap_paddr_t table = pmap->root;

	for (int i = 0; i < l; i++) {
		table = WPTE_PA(pt_table(table)[PT_INDEX(va, i)]);
	}
	pt_table(table)[PT_INDEX(va, l)] = WPTE_MAKE(newtable) | WPTE_V;
}

/* The leaf entry for va, allocating tables; NULL only with nowait. */
static uint64_t *
pt_walk_alloc(pmap_t pmap, vm_map_offset_t va, bool nowait)
{
	uint64_t *pte;
	int missing;

	for (;;) {
		pte = pt_walk(pmap, va, &missing);
		if (pte) {
			return pte;
		}
		pmap_unlock_all();
		pmap_paddr_t t = pt_get(nowait);
		pmap_lock_all();
		if (t == 0) {
			return NULL;
		}
		int again;
		if (pt_walk(pmap, va, &again) == NULL && again == missing) {
			pt_link(pmap, va, missing, t);
		} else {
			pt_free(t);
		}
	}
}

#pragma mark pv lists

static void
pv_add(ppnum_t pn, pmap_t pmap, vm_map_offset_t va, struct pv_entry **spare)
{
	struct pv_entry *pv = *spare;

	*spare = NULL;
	pv->pmap = pmap;
	pv->va = va;
	pv->next = pv_head[pn];
	pv_head[pn] = pv;
}

static struct pv_entry *
pv_remove(ppnum_t pn, pmap_t pmap, vm_map_offset_t va)
{
	for (struct pv_entry **pp = &pv_head[pn]; *pp; pp = &(*pp)->next) {
		struct pv_entry *pv = *pp;
		if (pv->pmap == pmap && pv->va == va) {
			*pp = pv->next;
			return pv;
		}
	}
	panic("pmap: no pv entry for page 0x%x at %p in pmap %p", pn, (void *)va, pmap);
}

/*
 * The commpage: one kernel page every 64-bit user pmap maps read-only at
 * _COMM_PAGE64_BASE_ADDRESS and _COMM_PAGE64_RO_ADDRESS (one page for both,
 * as arm64 without a PPL).  Its entries have no pv entry and stay until the
 * pmap goes; the VM reserves the range, so nothing else maps there.
 */
static pmap_paddr_t commpage_pa;
#define PTE_IS_COMMPAGE(e) (commpage_pa != 0 && WPTE_PA(e) == commpage_pa)

/* Clear one leaf: keep its ref/mod, drop its pv entry.  Locked. */
static struct pv_entry *
pte_clear(pmap_t pmap, vm_map_offset_t va, uint64_t *pte)
{
	uint64_t e = *pte;
	ppnum_t pn = (ppnum_t)atop(WPTE_PA(e));
	struct pv_entry *pv = NULL;

	*pte = 0;
	if (pn_managed(pn)) {
		if (e & WPTE_A) {
			pp_attr[pn] |= PP_REF;
		}
		if (e & WPTE_D) {
			pp_attr[pn] |= PP_MOD;
		}
		pv = pv_remove(pn, pmap, va);
	}
	if (e & WPTE_SW_WIRED) {
		pmap->wired_count--;
	}
	pmap->resident_count--;
	return pv;
}

#pragma mark pmaps

pmap_t
pmap_create_options(ledger_t ledger, vm_map_size_t size, unsigned int flags)
{
	pmap_t p;

	if (size != 0) {
		return PMAP_NULL;
	}
	p = zalloc_flags(pmap_zone, Z_WAITOK | Z_ZERO | Z_NOFAIL);
	p->root = pt_get(false);
	p->type = (flags & PMAP_CREATE_NESTED) ? PMAP_TYPE_NESTED : PMAP_TYPE_USER;
	p->is_64bit = (flags & PMAP_CREATE_64BIT) != 0;
	p->min = MACH_VM_MIN_ADDRESS;
	p->max = MACH_VM_MAX_ADDRESS;
	p->nest = NULL;
	os_ref_init_count_raw(&p->ref_count, NULL, 1);
	if (ledger) {
		ledger_reference(ledger);
	}
	p->ledger = ledger;
	return p;
}

void
pmap_reference(pmap_t pmap)
{
	if (pmap != PMAP_NULL && pmap != kernel_pmap) {
		os_ref_retain_raw(&pmap->ref_count, NULL);
	}
}

static void
pt_free_tree(pmap_paddr_t table, int level)
{
	if (level < PT_LEVELS - 1) {
		for (int i = 0; i < PT_ENTRIES; i++) {
			uint64_t e = pt_table(table)[i];
			if (WPTE_IS_TABLE(e) && !(e & WPTE_SW_NESTED)) {
				pt_free_tree(WPTE_PA(e), level + 1);
			}
		}
	}
	pmap_lock_all();
	pt_free(table);
	pmap_unlock_all();
}

void
pmap_destroy(pmap_t pmap)
{
	if (pmap == PMAP_NULL || pmap == kernel_pmap) {
		return;
	}
	if (os_ref_release_raw(&pmap->ref_count, NULL) != 0) {
		return;
	}
	if (pmap->resident_count != 0) {
		/* the VM removes every mapping first; clean up what is left */
		pmap_remove(pmap, 0, MACH_VM_MAX_ADDRESS);
	}
	if (wasm_active_pmap == pmap) {
		wasm_active_pmap = NULL;
		if (wasm_kw_cpu) {
			kw_set_pgd(wasm_kw_cpu, 0);
		}
	}
	pt_free_tree(pmap->root, 0);
	while (pmap->nest) {
		struct pmap_nest *n = pmap->nest;
		pmap->nest = n->next;
		pmap_destroy(n->subord);
		zfree(nest_zone, n);
	}
	if (pmap->ledger) {
		ledger_dereference(pmap->ledger);
	}
	zfree(pmap_zone, pmap);
}

void
pmap_require(pmap_t pmap)
{
	if (pmap != kernel_pmap) {
		zone_require(pmap_zone, pmap);
	}
}

void
pmap_set_nested(pmap_t pmap)
{
	pmap->type = PMAP_TYPE_NESTED;
}

/* The pmap kwemu walks: the current thread's task's. */
void
pmap_switch(pmap_t pmap, thread_t thread)
{
	(void)thread;
	if (pmap == kernel_pmap) {
		return;
	}
	if (pmap != wasm_active_pmap) {
		wasm_active_pmap = pmap;
		if (wasm_kw_cpu) {
			kw_set_pgd(wasm_kw_cpu, pmap ? pmap->root : 0);
		}
	}
}

void
pmap_switch_user(thread_t th, vm_map_t map)
{
	th->map = map;
	pmap_switch(map->pmap, th);
}

void
pmap_set_pmap(pmap_t pmap, thread_t thread)
{
	pmap_switch(pmap, thread);
}

pmap_t
wasm_pmap_active(void)
{
	return wasm_active_pmap;
}

#pragma mark mappings

static uint64_t
prot_to_pte(vm_prot_t prot)
{
	uint64_t e = WPTE_V | WPTE_U | WPTE_A;

	if (prot & (VM_PROT_READ | VM_PROT_EXECUTE | VM_PROT_WRITE)) {
		e |= WPTE_R;
	}
	if (prot & VM_PROT_WRITE) {
		e |= WPTE_W;
	}
	if (prot & VM_PROT_EXECUTE) {
		e |= WPTE_X;
	}
	return e;
}

kern_return_t
pmap_enter_options_addr(pmap_t pmap, vm_map_offset_t v, pmap_paddr_t pa,
    vm_prot_t prot, vm_prot_t fault_type, unsigned int flags, boolean_t wired,
    unsigned int options, void *arg, pmap_mapping_type_t mapping_type)
{
	ppnum_t pn = (ppnum_t)atop(pa);
	struct pv_entry *spare = NULL, *old_pv = NULL;
	uint64_t *pte, e, old;

	(void)flags; (void)arg; (void)mapping_type;
	v = trunc_page(v);

	if (pmap == kernel_pmap) {
		if (v == ptoa(pn)) {
			kmapped_set(pn, true);
			return KERN_SUCCESS;
		}
		return kalias_enter(v, pn, options);
	}
	if ((prot & (VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE)) == 0) {
		pmap_remove(pmap, v, v + PAGE_SIZE);
		return KERN_SUCCESS;
	}
	if (kalias_count != 0 && kalias_find_pn(pn)) {
		panic("pmap: user mapping of page 0x%x the kernel aliases", pn);
	}
	if (pn_managed(pn)) {
		spare = zalloc_flags(pv_zone, (options & PMAP_OPTIONS_NOWAIT) ? Z_NOWAIT : Z_WAITOK | Z_NOFAIL);
		if (spare == NULL) {
			return KERN_RESOURCE_SHORTAGE;
		}
	}

	e = WPTE_MAKE(ptoa(pn)) | prot_to_pte(prot);
	if (fault_type & VM_PROT_WRITE) {
		e |= WPTE_D;
	}
	if (wired) {
		e |= WPTE_SW_WIRED;
	}

	pmap_lock_all();
	if (pt_is_nested(pmap, v)) {
		/* Never mutate a subordinate (shared region) L3 table from a grand pmap:
		 * detach this 2 MiB slot into a private L3 table owned by pmap. */
		bool nowait = (options & PMAP_OPTIONS_NOWAIT) != 0;
		pmap_unlock_all();
		pmap_paddr_t t = pt_get(nowait);
		pmap_lock_all();
		if (t == 0) {
			pmap_unlock_all();
			if (spare) {
				zfree(pv_zone, spare);
			}
			return KERN_RESOURCE_SHORTAGE;
		}
		if (pt_is_nested(pmap, v)) {
			pt_link(pmap, v, 2, t);
			pmap_tlb_flush(pmap, v & ~(L2_SIZE - 1), (v & ~(L2_SIZE - 1)) + L2_SIZE);
		} else {
			pt_free(t);
		}
	}
	pte = pt_walk_alloc(pmap, v, (options & PMAP_OPTIONS_NOWAIT) != 0);
	if (pte == NULL) {
		pmap_unlock_all();
		if (spare) {
			zfree(pv_zone, spare);
		}
		return KERN_RESOURCE_SHORTAGE;
	}
	old = *pte;
	if ((old & WPTE_V) && WPTE_PA(old) == ptoa(pn)) {
		/* same page: new protection, keep its D bit and pv entry */
		e |= old & WPTE_D;
		if ((old & WPTE_SW_WIRED) && !wired) {
			pmap->wired_count--;
		} else if (!(old & WPTE_SW_WIRED) && wired) {
			pmap->wired_count++;
		}
		*pte = e;
	} else {
		if (old & WPTE_V) {
			old_pv = pte_clear(pmap, v, pte);
		}
		if (pn_managed(pn)) {
			pv_add(pn, pmap, v, &spare);
			pp_attr[pn] |= PP_REF | ((e & WPTE_D) ? PP_MOD : 0);
		}
		if (wired) {
			pmap->wired_count++;
		}
		pmap->resident_count++;
		*pte = e;
	}
	pmap_tlb_flush(pmap, v, v + PAGE_SIZE);
	pmap_unlock_all();

	if (spare) {
		zfree(pv_zone, spare);
	}
	if (old_pv) {
		zfree(pv_zone, old_pv);
	}
	return KERN_SUCCESS;
}

kern_return_t
pmap_enter_options(pmap_t pmap, vm_map_offset_t v, ppnum_t pn, vm_prot_t prot,
    vm_prot_t fault_type, unsigned int flags, boolean_t wired, unsigned int options,
    void *arg, pmap_mapping_type_t mapping_type)
{
	return pmap_enter_options_addr(pmap, v, ptoa(pn), prot, fault_type, flags,
	           wired, options, arg, mapping_type);
}

kern_return_t
pmap_enter(pmap_t pmap, vm_map_offset_t v, ppnum_t pn, vm_prot_t prot,
    vm_prot_t fault_type, unsigned int flags, boolean_t wired,
    pmap_mapping_type_t mapping_type)
{
	return pmap_enter_options(pmap, v, pn, prot, fault_type, flags, wired, 0,
	           NULL, mapping_type);
}

/* Free the pv entries a locked operation unlinked. */
static void
pv_free_list(struct pv_entry *list)
{
	while (list) {
		struct pv_entry *next = list->next;
		zfree(pv_zone, list);
		list = next;
	}
}

void
pmap_remove_options(pmap_t pmap, vm_map_offset_t s, vm_map_offset_t e, int options)
{
	struct pv_entry *freed = NULL;

	(void)options;
	if (pmap == kernel_pmap) {
		if (kalias_count != 0) {
			kalias_remove(s, e);
		}
		for (vm_map_offset_t va = trunc_page(s); va < e; va += PAGE_SIZE) {
			kmapped_set((ppnum_t)atop(va), false);
		}
		return;
	}
	pmap_lock_all();
	for (vm_map_offset_t va = trunc_page(s); va < e;) {
		if (pt_is_nested(pmap, va)) {
			va = (va + L2_SIZE) & ~(L2_SIZE - 1);
			continue;
		}
		int missing;
		uint64_t *pte = pt_walk(pmap, va, &missing);

		if (pte == NULL) {
			/* skip what the absent table would cover */
			vm_map_offset_t step = 1ULL << PT_SHIFT(missing);
			va = (va + step) & ~(step - 1);
			continue;
		}
		if ((*pte & WPTE_V) && !PTE_IS_COMMPAGE(*pte)) {
			struct pv_entry *pv = pte_clear(pmap, va, pte);
			if (pv) {
				pv->next = freed;
				freed = pv;
			}
		}
		va += PAGE_SIZE;
	}
	pmap_tlb_flush(pmap, trunc_page(s), round_page(e));
	pmap_unlock_all();
	pv_free_list(freed);
}

void
pmap_remove(pmap_t pmap, vm_map_offset_t s, vm_map_offset_t e)
{
	pmap_remove_options(pmap, s, e, 0);
}

void
pmap_protect_options(pmap_t pmap, vm_map_offset_t s, vm_map_offset_t e,
    vm_prot_t prot, unsigned int options, void *arg)
{
	(void)options; (void)arg;
	if (pmap == kernel_pmap) {
		return;
	}
	if ((prot & (VM_PROT_READ | VM_PROT_EXECUTE)) == 0) {
		pmap_remove(pmap, s, e);
		return;
	}
	pmap_lock_all();
	for (vm_map_offset_t va = trunc_page(s); va < e;) {
		if (pt_is_nested(pmap, va)) {
			va = (va + L2_SIZE) & ~(L2_SIZE - 1);
			continue;
		}
		int missing;
		uint64_t *pte = pt_walk(pmap, va, &missing);

		if (pte == NULL) {
			vm_map_offset_t step = 1ULL << PT_SHIFT(missing);
			va = (va + step) & ~(step - 1);
			continue;
		}
		if ((*pte & WPTE_V) && !PTE_IS_COMMPAGE(*pte)) {
			uint64_t ent = *pte;
			ppnum_t pn = (ppnum_t)atop(WPTE_PA(ent));

			if (!(prot & VM_PROT_WRITE)) {
				if ((ent & WPTE_D) && pn_managed(pn)) {
					pp_attr[pn] |= PP_MOD;
				}
				ent &= ~(WPTE_W | WPTE_D);
			}
			if (!(prot & VM_PROT_EXECUTE)) {
				ent &= ~WPTE_X;
			}
			*pte = ent;
		}
		va += PAGE_SIZE;
	}
	pmap_tlb_flush(pmap, trunc_page(s), round_page(e));
	pmap_unlock_all();
}

void
pmap_protect(pmap_t pmap, vm_map_offset_t s, vm_map_offset_t e, vm_prot_t prot)
{
	pmap_protect_options(pmap, s, e, prot, 0, NULL);
}

/*
 * Every user mapping of pn: remove them (prot NONE) or take write access
 * away.  Returns the page's ref/mod state.
 */
static unsigned int
pmap_page_protect_internal(ppnum_t pn, vm_prot_t prot)
{
	struct pv_entry *freed = NULL;
	unsigned int refmod;

	if (!pn_managed(pn)) {
		return 0;
	}
	pmap_lock_all();
	if ((prot & (VM_PROT_READ | VM_PROT_EXECUTE)) == 0) {
		while (pv_head[pn]) {
			struct pv_entry *pv = pv_head[pn];
			pmap_t pmap = pv->pmap;
			vm_map_offset_t va = pv->va;
			uint64_t *pte = pt_walk(pmap, va, NULL);

			if (pte == NULL || !(*pte & WPTE_V) || atop(WPTE_PA(*pte)) != pn) {
				panic("pmap: pv entry %p of page 0x%x has no mapping", pv, pn);
			}
			pv = pte_clear(pmap, va, pte);
			pv->next = freed;
			freed = pv;
			pmap_tlb_flush(pmap, va, va + PAGE_SIZE);
		}
	} else if (!(prot & VM_PROT_WRITE)) {
		for (struct pv_entry *pv = pv_head[pn]; pv; pv = pv->next) {
			uint64_t *pte = pt_walk(pv->pmap, pv->va, NULL);
			if (*pte & WPTE_D) {
				pp_attr[pn] |= PP_MOD;
			}
			*pte &= ~(WPTE_W | WPTE_D);
			pmap_tlb_flush(pv->pmap, pv->va, pv->va + PAGE_SIZE);
		}
	}
	refmod = ((pp_attr[pn] & PP_REF) ? VM_MEM_REFERENCED : 0) |
	    ((pp_attr[pn] & PP_MOD) ? VM_MEM_MODIFIED : 0);
	pmap_unlock_all();
	pv_free_list(freed);
	return refmod;
}

void
pmap_page_protect_options(ppnum_t pn, vm_prot_t prot, unsigned int options, void *arg)
{
	(void)options; (void)arg;
	if ((prot & VM_PROT_ALL) == VM_PROT_ALL) {
		return;
	}
	pmap_page_protect_internal(pn, prot);
}

void
pmap_page_protect(ppnum_t pn, vm_prot_t prot)
{
	pmap_page_protect_options(pn, prot, 0, NULL);
}

unsigned int
pmap_disconnect_options(ppnum_t pn, unsigned int options, void *arg)
{
	(void)options; (void)arg;
	return pmap_page_protect_internal(pn, VM_PROT_NONE);
}

unsigned int
pmap_disconnect(ppnum_t pn)
{
	return pmap_disconnect_options(pn, 0, NULL);
}

void
pmap_change_wiring(pmap_t pmap, vm_map_offset_t va, boolean_t wired)
{
	uint64_t *pte;

	if (pmap == kernel_pmap) {
		return;
	}
	pmap_lock_all();
	pte = pt_walk(pmap, va, NULL);
	if (pte && (*pte & WPTE_V)) {
		if (wired && !(*pte & WPTE_SW_WIRED)) {
			*pte |= WPTE_SW_WIRED;
			pmap->wired_count++;
		} else if (!wired && (*pte & WPTE_SW_WIRED)) {
			*pte &= ~WPTE_SW_WIRED;
			pmap->wired_count--;
		}
	}
	pmap_unlock_all();
}

ppnum_t
pmap_find_phys(pmap_t pmap, addr64_t va)
{
	uint64_t *pte;
	ppnum_t pn = 0;

	if (pmap == kernel_pmap) {
		pmap_paddr_t pa = kvtophys((vm_offset_t)va);

		if (pa != trunc_page(va) + (va & PAGE_MASK)) {
			return (ppnum_t)atop(pa);      /* an alias */
		}
		return kmapped_test((ppnum_t)atop(va)) ? (ppnum_t)atop(va) : 0;
	}
	pmap_lock_all();
	pte = pt_walk(pmap, va, NULL);
	if (pte && (*pte & WPTE_V)) {
		pn = (ppnum_t)atop(WPTE_PA(*pte));
	}
	pmap_unlock_all();
	return pn;
}

ppnum_t
pmap_find_phys_nofault(pmap_t pmap, addr64_t va)
{
	return pmap_find_phys(pmap, va);
}

pmap_paddr_t
pmap_find_pa(pmap_t pmap, addr64_t va)
{
	ppnum_t pn = pmap_find_phys(pmap, va);

	return pn ? ptoa(pn) | (va & PAGE_MASK) : 0;
}

pmap_paddr_t
pmap_find_pa_nofault(pmap_t pmap, addr64_t va)
{
	return pmap_find_pa(pmap, va);
}

vm_offset_t
pmap_extract(pmap_t pmap, vm_map_offset_t va)
{
	return (vm_offset_t)pmap_find_pa(pmap, va);
}

boolean_t
pmap_is_empty(pmap_t pmap, vm_map_offset_t start, vm_map_offset_t end)
{
	if (pmap == kernel_pmap) {
		return TRUE;
	}
	for (vm_map_offset_t va = start; va < end; va += PAGE_SIZE) {
		if (pmap_find_phys(pmap, va)) {
			return FALSE;
		}
	}
	return TRUE;
}

mach_vm_size_t
pmap_query_resident(pmap_t pmap, vm_map_offset_t s, vm_map_offset_t e,
    mach_vm_size_t *compressed_bytes_p)
{
	mach_vm_size_t n = 0;

	if (compressed_bytes_p) {
		*compressed_bytes_p = 0;
	}
	if (pmap == kernel_pmap) {
		return 0;
	}
	pmap_lock_all();
	for (vm_map_offset_t va = trunc_page(s); va < e;) {
		if (pt_is_nested(pmap, va)) {
			va = (va + L2_SIZE) & ~(L2_SIZE - 1);
			continue;
		}
		int missing;
		uint64_t *pte = pt_walk(pmap, va, &missing);

		if (pte == NULL) {
			vm_map_offset_t step = 1ULL << PT_SHIFT(missing);
			va = (va + step) & ~(step - 1);
			continue;
		}
		if (*pte & WPTE_V) {
			n += PAGE_SIZE;
		}
		va += PAGE_SIZE;
	}
	pmap_unlock_all();
	return n;
}

kern_return_t
pmap_query_page_info(pmap_t pmap, vm_map_offset_t va, int *disp)
{
	*disp = pmap_find_phys(pmap, va) ? PMAP_QUERY_PAGE_PRESENT : 0;
	return KERN_SUCCESS;
}

#pragma mark faults

/*
 * A user fault kwemu reported: an access to a valid page with A clear, or
 * a store with D clear and W set.  Set the bit and go on; anything else is
 * a real fault for vm_fault().  Also links nested tables.
 */
bool
wasm_pmap_fast_fault(pmap_t pmap, vm_map_offset_t va, vm_prot_t access)
{
	uint64_t *pte;
	bool done = false;

	pmap_lock_all();
	pte = pt_walk(pmap, va, NULL);
	if (pte && (*pte & WPTE_V)) {
		uint64_t e = *pte;
		ppnum_t pn = (ppnum_t)atop(WPTE_PA(e));

		if ((access & VM_PROT_WRITE) && (e & WPTE_W)) {
			e |= WPTE_D | WPTE_A;
			if (pn_managed(pn)) {
				pp_attr[pn] |= PP_MOD | PP_REF;
			}
			done = true;
		} else if (!(access & VM_PROT_WRITE) && !(e & WPTE_A) &&
		    (!(access & VM_PROT_EXECUTE) || (e & WPTE_X))) {
			e |= WPTE_A;
			if (pn_managed(pn)) {
				pp_attr[pn] |= PP_REF;
			}
			done = true;
		}
		if (done) {
			*pte = e;
			pmap_tlb_flush(pmap, va, va + PAGE_SIZE);
		}
	}
	pmap_unlock_all();
	return done;
}

/*
 * The kernel touching user memory (copyin/copyout), as kwemu would: the
 * physical address of va if the mapping allows the access, setting A
 * (and D for a store) like the fast-fault path.  False: vm_fault() first.
 */
bool
wasm_pmap_user_access(pmap_t pmap, vm_map_offset_t va, bool write, pmap_paddr_t *pap)
{
	uint64_t *pte;
	bool ok = false;

	pmap_lock_all();
	pte = pt_walk(pmap, va, NULL);
	if (pte && (*pte & WPTE_V) && (*pte & WPTE_U) && (*pte & WPTE_R) &&
	    (!write || (*pte & WPTE_W))) {
		uint64_t want = WPTE_A | (write ? WPTE_D : 0);
		ppnum_t pn = (ppnum_t)atop(WPTE_PA(*pte));

		if ((*pte & want) != want) {
			*pte |= want;
			if (pn_managed(pn)) {
				pp_attr[pn] |= PP_REF | (write ? PP_MOD : 0);
			}
			pmap_tlb_flush(pmap, va, va + PAGE_SIZE);
		}
		*pap = WPTE_PA(*pte) | (va & PAGE_MASK);
		ok = true;
	}
	pmap_unlock_all();
	return ok;
}

/*
 * A fault in a nested range of pmap: share the nested pmap's level-3 table
 * for the 2 MiB around va (creating it), then retry.
 */
bool
wasm_pmap_nest_fault(pmap_t pmap, vm_map_offset_t va)
{
	struct pmap_nest *n;
	bool linked = false;

	pmap_lock_all();
	for (n = pmap->nest; n; n = n->next) {
		if (va >= n->start && va < n->end) {
			break;
		}
	}
	if (n == NULL) {
		pmap_unlock_all();
		return false;
	}
	/* the nested pmap's leaf table for va (allocated if need be) */
	uint64_t *spte = pt_walk_alloc(n->subord, va, false);
	pmap_paddr_t stable = trunc_page((pmap_paddr_t)(uintptr_t)spte);
	int missing;

	if (pt_walk(pmap, va, &missing) == NULL) {
		while (missing < 2) {
			pmap_unlock_all();
			pmap_paddr_t t = pt_get(false);
			pmap_lock_all();
			int again;
			if (pt_walk(pmap, va, &again) == NULL && again == missing) {
				pt_link(pmap, va, missing, t);
			} else {
				pt_free(t);
			}
			if (pt_walk(pmap, va, &missing) != NULL) {
				break;
			}
		}
		if (pt_walk(pmap, va, &missing) == NULL && missing == 2) {
			pt_link(pmap, va, 2, stable);
			/* mark the link: the table belongs to the nested pmap */
			pmap_paddr_t t = pmap->root;
			for (int i = 0; i < 2; i++) {
				t = WPTE_PA(pt_table(t)[PT_INDEX(va, i)]);
			}
			pt_table(t)[PT_INDEX(va, 2)] |= WPTE_SW_NESTED;
			linked = true;
		}
	}
	if (linked) {
		pmap_tlb_flush(pmap, va & ~(L2_SIZE - 1), (va & ~(L2_SIZE - 1)) + L2_SIZE);
	}
	pmap_unlock_all();
	return linked;
}

kern_return_t
pmap_nest(pmap_t grand, pmap_t subord, addr64_t vstart, uint64_t size)
{
	struct pmap_nest *n;

	if ((vstart & (L2_SIZE - 1)) || (size & (L2_SIZE - 1))) {
		return KERN_INVALID_ARGUMENT;
	}
	n = zalloc_flags(nest_zone, Z_WAITOK | Z_NOFAIL);
	pmap_reference(subord);
	n->subord = subord;
	n->start = vstart;
	n->end = vstart + size;
	pmap_lock_all();
	n->next = grand->nest;
	grand->nest = n;
	pmap_unlock_all();
	return KERN_SUCCESS;
}

/* Drop grand's links to nested tables in [vaddr, vaddr + size). */
kern_return_t
pmap_unnest_options(pmap_t grand, addr64_t vaddr, uint64_t size, unsigned int option)
{
	(void)option;
	pmap_lock_all();
	for (vm_map_offset_t va = vaddr & ~(L2_SIZE - 1); va < vaddr + size; va += L2_SIZE) {
		pmap_paddr_t t = grand->root;
		int l;
		for (l = 0; l < 2; l++) {
			uint64_t e = pt_table(t)[PT_INDEX(va, l)];
			if (!WPTE_IS_TABLE(e)) {
				break;
			}
			t = WPTE_PA(e);
		}
		if (l == 2 && (pt_table(t)[PT_INDEX(va, 2)] & WPTE_SW_NESTED)) {
			pt_table(t)[PT_INDEX(va, 2)] = 0;
		}
	}
	/* faults in the range go to the grand pmap's own tables now */
	for (struct pmap_nest **pp = &grand->nest; *pp;) {
		struct pmap_nest *n = *pp;
		if (n->start >= vaddr && n->end <= vaddr + size) {
			*pp = n->next;
			pmap_unlock_all();
			pmap_destroy(n->subord);
			zfree(nest_zone, n);
			pmap_lock_all();
			continue;
		}
		pp = &n->next;
	}
	pmap_tlb_flush(grand, vaddr, vaddr + size);
	pmap_unlock_all();
	return KERN_SUCCESS;
}

kern_return_t
pmap_unnest(pmap_t grand, addr64_t vaddr, uint64_t size)
{
	return pmap_unnest_options(grand, vaddr, size, 0);
}

boolean_t
pmap_adjust_unnest_parameters(pmap_t p, vm_map_offset_t *s, vm_map_offset_t *e)
{
	(void)p;
	*s &= ~(L2_SIZE - 1);
	*e = (*e + L2_SIZE - 1) & ~(L2_SIZE - 1);
	return TRUE;
}

kern_return_t
pmap_fork_nest(pmap_t old_pmap, pmap_t new_pmap)
{
	for (struct pmap_nest *n = old_pmap->nest; n; n = n->next) {
		kern_return_t kr = pmap_nest(new_pmap, n->subord, n->start, n->end - n->start);
		if (kr != KERN_SUCCESS) {
			return kr;
		}
	}
	return KERN_SUCCESS;
}

uint64_t
pmap_shared_region_size_min(pmap_t pmap)
{
	(void)pmap;
	return L2_SIZE;
}

void
pmap_create_commpages(vm_map_address_t *kernel_data_addr, vm_map_address_t *kernel_text_addr,
    vm_map_address_t *kernel_ro_data_addr, vm_map_address_t *user_text_addr)
{
	vm_offset_t addr;

	if (kmem_alloc(kernel_map, &addr, PAGE_SIZE,
	    KMA_KOBJECT | KMA_PERMANENT | KMA_ZERO | KMA_NOFAIL,
	    VM_KERN_MEMORY_OSFMK) != KERN_SUCCESS) {
		panic("pmap: no commpage");
	}
	commpage_pa = kvtophys(addr);
	*kernel_data_addr = addr;
	*kernel_ro_data_addr = addr;
	/* no text page: its routines are arm64 assembly the kernel cannot carry */
	*kernel_text_addr = 0;
	*user_text_addr = 0;
}

static void
commpage_map(pmap_t pmap, vm_map_offset_t va)
{
	uint64_t *pte = pt_walk_alloc(pmap, va, false);

	*pte = WPTE_MAKE(commpage_pa) | WPTE_V | WPTE_R | WPTE_U | WPTE_A;
}

void
pmap_insert_commpage(pmap_t pmap)
{
	if (commpage_pa == 0 || pmap == kernel_pmap) {
		return;
	}
	pmap_lock_all();
	commpage_map(pmap, _COMM_PAGE64_BASE_ADDRESS);
	commpage_map(pmap, _COMM_PAGE64_RO_ADDRESS);
	pmap_tlb_flush(pmap, _COMM_PAGE64_RO_ADDRESS, _COMM_PAGE64_BASE_ADDRESS + PAGE_SIZE);
	pmap_unlock_all();
}

uint64_t
pmap_commpage_size_min(pmap_t pmap)
{
	(void)pmap;
	return L2_SIZE;
}

#pragma mark ref/mod

unsigned int
pmap_get_refmod(ppnum_t pn)
{
	unsigned int r = 0;

	if (!pn_managed(pn)) {
		return 0;
	}
	pmap_lock_all();
	for (struct pv_entry *pv = pv_head[pn]; pv; pv = pv->next) {
		uint64_t *pte = pt_walk(pv->pmap, pv->va, NULL);
		if (*pte & WPTE_A) {
			pp_attr[pn] |= PP_REF;
		}
		if (*pte & WPTE_D) {
			pp_attr[pn] |= PP_MOD;
		}
	}
	r = ((pp_attr[pn] & PP_REF) ? VM_MEM_REFERENCED : 0) |
	    ((pp_attr[pn] & PP_MOD) ? VM_MEM_MODIFIED : 0);
	pmap_unlock_all();
	return r;
}

void
pmap_clear_refmod_options(ppnum_t pn, unsigned int mask, unsigned int options, void *arg)
{
	uint64_t bits = 0;

	(void)options; (void)arg;
	if (!pn_managed(pn)) {
		return;
	}
	if (mask & VM_MEM_REFERENCED) {
		bits |= WPTE_A;
	}
	if (mask & VM_MEM_MODIFIED) {
		bits |= WPTE_D;
	}
	pmap_lock_all();
	for (struct pv_entry *pv = pv_head[pn]; pv; pv = pv->next) {
		uint64_t *pte = pt_walk(pv->pmap, pv->va, NULL);
		if (*pte & bits) {
			*pte &= ~bits;
			pmap_tlb_flush(pv->pmap, pv->va, pv->va + PAGE_SIZE);
		}
	}
	if (mask & VM_MEM_REFERENCED) {
		pp_attr[pn] &= ~PP_REF;
	}
	if (mask & VM_MEM_MODIFIED) {
		pp_attr[pn] &= ~PP_MOD;
	}
	pmap_unlock_all();
}

void
pmap_clear_refmod(ppnum_t pn, unsigned int mask)
{
	pmap_clear_refmod_options(pn, mask, 0, NULL);
}

bool
pmap_clear_refmod_range_options(pmap_t pmap, vm_map_address_t start,
    vm_map_address_t end, unsigned int mask, unsigned int options)
{
	(void)pmap; (void)start; (void)end; (void)mask; (void)options;
	return false;   /* not done: the caller clears page by page */
}

void
pmap_clear_modify(ppnum_t pn)
{
	pmap_clear_refmod(pn, VM_MEM_MODIFIED);
}

void
pmap_clear_reference(ppnum_t pn)
{
	pmap_clear_refmod(pn, VM_MEM_REFERENCED);
}

boolean_t
pmap_is_modified(ppnum_t pn)
{
	return (pmap_get_refmod(pn) & VM_MEM_MODIFIED) != 0;
}

boolean_t
pmap_is_referenced(ppnum_t pn)
{
	return (pmap_get_refmod(pn) & VM_MEM_REFERENCED) != 0;
}

void
pmap_set_modify(ppnum_t pn)
{
	if (pn_managed(pn)) {
		pp_attr[pn] |= PP_MOD;
	}
}

void
pmap_set_reference(ppnum_t pn)
{
	if (pn_managed(pn)) {
		pp_attr[pn] |= PP_REF;
	}
}

void
pmap_set_noencrypt(ppnum_t pn)
{
	if (pn_managed(pn)) {
		pp_attr[pn] |= PP_NOENCRYPT;
	}
}

void
pmap_clear_noencrypt(ppnum_t pn)
{
	if (pn_managed(pn)) {
		pp_attr[pn] &= ~PP_NOENCRYPT;
	}
}

boolean_t
pmap_is_noencrypt(ppnum_t pn)
{
	return pn_managed(pn) && (pp_attr[pn] & PP_NOENCRYPT);
}

void
pmap_lock_phys_page(ppnum_t pn)
{
	(void)pn;
	simple_lock(&pmap_phys_lock, LCK_GRP_NULL);
}

void
pmap_unlock_phys_page(ppnum_t pn)
{
	(void)pn;
	simple_unlock(&pmap_phys_lock);
}

/* A page about to be reused must have no mappings left. */
void
pmap_recycle_page(ppnum_t pn)
{
	if (pn_managed(pn)) {
		if (pv_head[pn] != NULL) {
			panic("pmap_recycle_page: page 0x%x still mapped", pn);
		}
		pp_attr[pn] &= ~(PP_REF | PP_MOD);
	}
}

#pragma mark page contents

void
pmap_zero_page(ppnum_t pn)
{
	bzero((void *)phystokv(ptoa(pn)), PAGE_SIZE);
}

void
pmap_zero_page_with_options(ppnum_t pn, int options)
{
	(void)options;
	pmap_zero_page(pn);
}

void
pmap_zero_part_page(ppnum_t pn, vm_offset_t offset, vm_size_t len)
{
	bzero((void *)(phystokv(ptoa(pn)) + offset), len);
}

void
pmap_copy_page(ppnum_t src, ppnum_t dst, int options)
{
	(void)options;
	memcpy((void *)phystokv(ptoa(dst)), (const void *)phystokv(ptoa(src)), PAGE_SIZE);
}

void
pmap_copy_part_page(ppnum_t src, vm_offset_t src_offset, ppnum_t dst,
    vm_offset_t dst_offset, vm_size_t len)
{
	memcpy((void *)(phystokv(ptoa(dst)) + dst_offset),
	    (const void *)(phystokv(ptoa(src)) + src_offset), len);
}

void
fillPage(ppnum_t pn, unsigned int fill)
{
	unsigned int *p = (unsigned int *)phystokv(ptoa(pn));

	for (size_t i = 0; i < PAGE_SIZE / sizeof(*p); i++) {
		p[i] = fill;
	}
}

/* Physical copies, page by page (a page may live at its kernel alias). */
void
bcopy_phys(addr64_t from, addr64_t to, vm_size_t nbytes)
{
	while (nbytes) {
		vm_size_t n = MIN(nbytes, PAGE_SIZE - (from & PAGE_MASK));
		n = MIN(n, PAGE_SIZE - (to & PAGE_MASK));
		memmove((void *)phystokv(to), (const void *)phystokv(from), n);
		from += n;
		to += n;
		nbytes -= n;
	}
}

void
bcopy_phys_with_options(addr64_t from, addr64_t to, vm_size_t nbytes, int options)
{
	(void)options;
	bcopy_phys(from, to, nbytes);
}

void
bzero_phys(addr64_t pa, vm_size_t length)
{
	while (length) {
		vm_size_t n = MIN(length, PAGE_SIZE - (pa & PAGE_MASK));
		bzero((void *)phystokv(pa), n);
		pa += n;
		length -= n;
	}
}

void
bzero_phys_nc(addr64_t pa, vm_size_t length)
{
	bzero_phys(pa, length);
}

unsigned int
ml_phys_read_word(vm_offset_t pa)
{
	return *(volatile unsigned int *)phystokv(pa);
}

unsigned long long
ml_phys_read_double_64(addr64_t pa)
{
	return *(volatile unsigned long long *)phystokv(pa);
}

void
ml_phys_write_word(vm_offset_t pa, unsigned int v)
{
	*(volatile unsigned int *)phystokv(pa) = v;
}

#pragma mark attributes and policy

unsigned int
pmap_cache_attributes(ppnum_t pn)
{
	(void)pn;
	return VM_WIMG_DEFAULT;
}

void
pmap_set_cache_attributes(ppnum_t pn, unsigned int cacheattr)
{
	(void)pn; (void)cacheattr;
}

void
pmap_batch_set_cache_attributes(const unified_page_list_t *list, unsigned int cacheattr)
{
	(void)list; (void)cacheattr;
}

kern_return_t
pmap_attribute_cache_sync(ppnum_t pn, vm_size_t size, vm_machine_attribute_t attribute,
    vm_machine_attribute_val_t *value)
{
	(void)pn; (void)size; (void)attribute; (void)value;
	return KERN_SUCCESS;
}

void
pmap_sync_page_data_phys(ppnum_t pn)
{
	(void)pn;
}

void
pmap_sync_page_attributes_phys(ppnum_t pn)
{
	(void)pn;
}

void
pmap_flush_context_init(pmap_flush_context *pfc)
{
	pfc->pfc_cpus = 0;
	pfc->pfc_invalid_global = 0;
}

void
pmap_flush(pmap_flush_context *pfc)
{
	(void)pfc;
}

void
pmap_advise_pagezero_range(pmap_t p, uint64_t a)
{
	(void)p; (void)a;
}

bool
pmap_has_prot_policy(pmap_t pmap, bool translated_allow_execute, vm_prot_t prot)
{
	(void)pmap; (void)translated_allow_execute; (void)prot;
	return false;
}

void
pmap_set_jit_entitled(pmap_t pmap)
{
	(void)pmap;
}

bool
pmap_get_jit_entitled(pmap_t pmap)
{
	(void)pmap;
	return false;
}

void
pmap_set_tpro(pmap_t pmap)
{
	(void)pmap;
}

bool
pmap_get_tpro(pmap_t pmap)
{
	(void)pmap;
	return false;
}

void
pmap_set_vm_map_cs_enforced(pmap_t pmap, bool new_value)
{
	(void)pmap; (void)new_value;
}

bool
pmap_get_vm_map_cs_enforced(pmap_t pmap)
{
	(void)pmap;
	return false;
}

void
pmap_disable_NX(pmap_t pmap)
{
	pmap->nx_enabled = false;
}

uint32_t
pmap_user_va_bits(pmap_t pmap)
{
	(void)pmap;
	return 47;
}

vm_map_offset_t
pmap_max_offset(boolean_t is64, unsigned int option)
{
	(void)option;
	return is64 ? MACH_VM_MAX_ADDRESS : VM_MAX_ADDRESS;
}

vm_map_offset_t
pmap_max_64bit_offset(unsigned int option)
{
	return pmap_max_offset(TRUE, option);
}

vm_map_offset_t
pmap_max_32bit_offset(unsigned int option)
{
	return pmap_max_offset(FALSE, option);
}

boolean_t
pmap_enforces_execute_only(pmap_t pmap)
{
	(void)pmap;
	return FALSE;
}

void
pmap_gc(void)
{
}

void
compute_pmap_gc_throttle(void *arg)
{
	(void)arg;
}

kern_return_t
pmap_dump_page_tables(pmap_t pmap, void *bufp, void *buf_end,
    unsigned int level_mask, size_t *bytes_copied)
{
	(void)pmap; (void)bufp; (void)buf_end; (void)level_mask;
	*bytes_copied = 0;
	return KERN_NOT_SUPPORTED;
}

/* The compressor's pages are kernel pages: VA == PA. */
void *
pmap_map_compressor_page(ppnum_t pn)
{
	return (void *)phystokv(ptoa(pn));
}

void
pmap_unmap_compressor_page(ppnum_t pn, void *kva)
{
	(void)pn; (void)kva;
}

/* Read-only zones: the kernel cannot protect its memory; plain writes. */
void
pmap_ro_zone_memcpy(zone_id_t zid, vm_offset_t va, vm_offset_t offset,
    vm_offset_t new_data, vm_size_t new_data_size)
{
	(void)zid;
	memcpy((void *)(va + offset), (const void *)new_data, new_data_size);
}

uint64_t
pmap_ro_zone_atomic_op(zone_id_t zid, vm_offset_t va, vm_offset_t offset,
    zro_atomic_op_t op, uint64_t value)
{
	(void)zid;
	return __zalloc_ro_mut_atomic(va + offset, op, value);
}

void
pmap_ro_zone_bzero(zone_id_t zid, vm_offset_t va, vm_offset_t offset, vm_size_t size)
{
	(void)zid;
	bzero((void *)(va + offset), size);
}

/* Static mappings (device memory, early tables): VA == PA. */
vm_map_address_t
pmap_map(vm_map_address_t va, vm_offset_t sa, vm_offset_t ea, vm_prot_t prot, unsigned int flags)
{
	(void)va; (void)ea; (void)prot; (void)flags;
	return sa;
}

vm_map_address_t
pmap_map_bd(vm_map_address_t va, vm_offset_t sa, vm_offset_t ea, vm_prot_t prot)
{
	return pmap_map(va, sa, ea, prot, 0);
}

vm_map_address_t
pmap_map_bd_with_options(vm_map_address_t va, vm_offset_t sa, vm_offset_t ea,
    vm_prot_t prot, int32_t options)
{
	(void)options;
	return pmap_map(va, sa, ea, prot, 0);
}

kern_return_t
pmap_map_block_addr(pmap_t pmap, addr64_t va, pmap_paddr_t pa, uint32_t size,
    vm_prot_t prot, int attr, unsigned int flags)
{
	(void)attr; (void)flags;
	for (uint32_t i = 0; i < size; i++) {
		kern_return_t kr = pmap_enter_options_addr(pmap, va + ptoa(i), pa + ptoa(i),
		    prot, VM_PROT_NONE, 0, FALSE, 0, NULL, PMAP_MAPPING_TYPE_INFER);
		if (kr != KERN_SUCCESS) {
			return kr;
		}
	}
	return KERN_SUCCESS;
}

kern_return_t
pmap_map_block(pmap_t pmap, addr64_t va, ppnum_t pa, uint32_t size, vm_prot_t prot,
    int attr, unsigned int flags)
{
	return pmap_map_block_addr(pmap, va, ptoa(pa), size, prot, attr, flags);
}

void
pmap_pin_kernel_pages(vm_offset_t kva, size_t nbytes)
{
	(void)kva; (void)nbytes;
}

void
pmap_unpin_kernel_pages(vm_offset_t kva, size_t nbytes)
{
	(void)kva; (void)nbytes;
}

/* kmem's static range: the image, VA == PA, never freed. */
void
ml_static_mfree(vm_offset_t vaddr, vm_size_t size)
{
	(void)vaddr; (void)size;
}

kern_return_t
ml_static_protect(vm_offset_t start, vm_size_t size, vm_prot_t new_prot)
{
	(void)start; (void)size; (void)new_prot;
	return KERN_SUCCESS;
}

vm_offset_t
ml_static_ptovirt(vm_offset_t pa)
{
	return pa;
}

vm_offset_t
ml_static_vtop(vm_offset_t va)
{
	return va;
}

vm_offset_t
ml_static_slide(vm_offset_t vaddr)
{
	return vaddr;
}

vm_offset_t
ml_static_unslide(vm_offset_t vaddr)
{
	return vaddr;
}

vm_offset_t
ml_vtophys(vm_offset_t va)
{
	return kvtophys(va);
}

boolean_t
ml_validate_nofault(vm_offset_t virtsrc, vm_size_t size)
{
	return virtsrc != 0 && virtsrc + size <= mem_size;
}
