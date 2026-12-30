/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Copies between the kernel and user space.  The kernel cannot address
 * user memory (it lives behind kwemu's page tables), so each user page is
 * translated in software: walk the task's pmap, fault the page in with
 * vm_fault() if the mapping is missing or too weak, then copy from or to
 * its physical address, which the kernel can reach directly.  A thread of
 * the kernel task "copies in" kernel addresses (as on arm64).
 * After osfmk/arm64/copyio.c.
 */
#include <mach/mach_types.h>
#include <mach/vm_param.h>
#include <kern/misc_protos.h>
#include <kern/thread.h>
#include <kern/task.h>
#include <vm/pmap.h>
#include <vm/vm_map_xnu.h>
#include <vm/vm_fault_xnu.h>
#include <sys/errno.h>
#include <wasm/misc_protos.h>

#undef copyin
#undef copyout

extern const int copysize_limit_panic;

static inline bool
copy_is_kernel(vm_map_t map)
{
	return map->pmap == kernel_pmap;
}

static int
copy_validate(vm_map_t map, user_addr_t uaddr, vm_size_t nbytes)
{
	user_addr_t last;

	if (__improbable(nbytes > (vm_size_t)copysize_limit_panic)) {
		return EINVAL;
	}
	if (__improbable(uaddr < vm_map_min(map) ||
	    os_add_overflow(uaddr, nbytes, &last) || last > vm_map_max(map))) {
		return EFAULT;
	}
	return 0;
}

/*
 * The kernel address of user byte uaddr for an access of the page, after
 * a fault if need be; 0 when the access is not allowed.
 */
static uintptr_t
copy_user_page(vm_map_t map, user_addr_t uaddr, bool write)
{
	pmap_paddr_t pa;
	pmap_t pmap = map->pmap;

	for (int tries = 0; tries < 3; tries++) {
		if (wasm_pmap_user_access(pmap, uaddr, write, &pa)) {
			return (uintptr_t)phystokv(pa);
		}
		if (wasm_pmap_nest_fault(pmap, uaddr)) {
			continue;
		}
		kern_return_t kr = vm_fault(map, trunc_page(uaddr),
		    write ? (VM_PROT_READ | VM_PROT_WRITE) : VM_PROT_READ,
		    FALSE, VM_KERN_MEMORY_NONE, THREAD_ABORTSAFE, NULL, 0);
		if (kr != KERN_SUCCESS) {
			return 0;
		}
	}
	return 0;
}

/* Copy nbytes between kernel buffer kaddr and user address uaddr. */
static int
copyio(vm_map_t map, user_addr_t uaddr, void *kaddr, vm_size_t nbytes, bool out)
{
	char *k = kaddr;

	while (nbytes) {
		vm_size_t n = MIN(nbytes, PAGE_SIZE - (uaddr & PAGE_MASK));
		uintptr_t p = copy_user_page(map, uaddr, out);

		if (p == 0) {
			return EFAULT;
		}
		if (out) {
			memcpy((void *)p, k, n);
		} else {
			memcpy(k, (const void *)p, n);
		}
		uaddr += n;
		k += n;
		nbytes -= n;
	}
	return 0;
}

int
copyin(const user_addr_t user_addr, void *kernel_addr, vm_size_t nbytes)
{
	vm_map_t map = current_thread()->map;
	int err;

	if (nbytes == 0) {
		return 0;
	}
	if ((err = copy_validate(map, user_addr, nbytes))) {
		return err;
	}
	if (copy_is_kernel(map)) {
		memmove(kernel_addr, (const void *)(uintptr_t)user_addr, nbytes);
		return 0;
	}
	return copyio(map, user_addr, kernel_addr, nbytes, false);
}

int
copyout(const void *kernel_addr, user_addr_t user_addr, vm_size_t nbytes)
{
	vm_map_t map = current_thread()->map;
	int err;

	if (nbytes == 0) {
		return 0;
	}
	if ((err = copy_validate(map, user_addr, nbytes))) {
		return err;
	}
	if (copy_is_kernel(map)) {
		memmove((void *)(uintptr_t)user_addr, kernel_addr, nbytes);
		return 0;
	}
	return copyio(map, user_addr, (void *)(uintptr_t)kernel_addr, nbytes, true);
}

int
copyin_kern(const user_addr_t user_addr, char *kernel_addr, vm_size_t nbytes)
{
	memmove(kernel_addr, (const void *)(uintptr_t)user_addr, nbytes);
	return 0;
}

int
copyout_kern(const char *kernel_addr, user_addr_t user_addr, vm_size_t nbytes)
{
	memmove((void *)(uintptr_t)user_addr, kernel_addr, nbytes);
	return 0;
}

int
copyinstr(const user_addr_t user_addr, char *kernel_addr, vm_size_t nbytes,
    vm_size_t *lencopied)
{
	vm_map_t map = current_thread()->map;
	user_addr_t u = user_addr;
	vm_size_t done = 0;

	*lencopied = 0;
	if (nbytes == 0) {
		return ENAMETOOLONG;
	}
	if (u < vm_map_min(map) || u >= vm_map_max(map)) {
		return EFAULT;
	}
	while (done < nbytes) {
		vm_size_t n = MIN(nbytes - done, PAGE_SIZE - (u & PAGE_MASK));
		const char *p;

		if (copy_is_kernel(map)) {
			p = (const char *)(uintptr_t)u;
		} else {
			if (u >= vm_map_max(map)) {
				return EFAULT;
			}
			p = (const char *)copy_user_page(map, u, false);
			if (p == NULL) {
				return EFAULT;
			}
		}
		for (vm_size_t i = 0; i < n; i++) {
			kernel_addr[done++] = p[i];
			if (p[i] == '\0') {
				*lencopied = done;
				return 0;
			}
		}
		u += n;
	}
	*lencopied = done;
	return ENAMETOOLONG;
}

int
copyoutstr_prevalidate(const void *kaddr, user_addr_t uaddr, size_t len)
{
	(void)kaddr; (void)uaddr; (void)len;
	return 0;
}

/*
 * Atomic user accesses (naturally aligned, so within one page): one
 * CPU and no guest code runs while the kernel does, so a plain access is
 * atomic with respect to user space.
 */
static int
copy_atomic_ptr(user_addr_t uaddr, vm_size_t size, bool write, void **pp)
{
	vm_map_t map = current_thread()->map;
	int err;

	if (uaddr & (size - 1)) {
		return EINVAL;
	}
	if ((err = copy_validate(map, uaddr, size))) {
		return err;
	}
	if (copy_is_kernel(map)) {
		*pp = (void *)(uintptr_t)uaddr;
		return 0;
	}
	*pp = (void *)copy_user_page(map, uaddr, write);
	return *pp ? 0 : EFAULT;
}

int
copyin_atomic32(const user_addr_t user_addr, uint32_t *kernel_addr)
{
	void *p;
	int err = copy_atomic_ptr(user_addr, 4, false, &p);

	if (err == 0) {
		*kernel_addr = __atomic_load_n((uint32_t *)p, __ATOMIC_SEQ_CST);
	}
	return err;
}

int
copyin_atomic32_wait_if_equals(const user_addr_t user_addr, uint32_t value)
{
	uint32_t v;
	int err = copyin_atomic32(user_addr, &v);

	if (err) {
		return err;
	}
	return v == value ? 0 : ESTALE;
}

int
copyin_atomic64(const user_addr_t user_addr, uint64_t *kernel_addr)
{
	void *p;
	int err = copy_atomic_ptr(user_addr, 8, false, &p);

	if (err == 0) {
		*kernel_addr = __atomic_load_n((uint64_t *)p, __ATOMIC_SEQ_CST);
	}
	return err;
}

int
copyout_atomic32(uint32_t value, user_addr_t user_addr)
{
	void *p;
	int err = copy_atomic_ptr(user_addr, 4, true, &p);

	if (err == 0) {
		__atomic_store_n((uint32_t *)p, value, __ATOMIC_SEQ_CST);
	}
	return err;
}

int
copyout_atomic64(uint64_t value, user_addr_t user_addr)
{
	void *p;
	int err = copy_atomic_ptr(user_addr, 8, true, &p);

	if (err == 0) {
		__atomic_store_n((uint64_t *)p, value, __ATOMIC_SEQ_CST);
	}
	return err;
}

int
copyinframe(vm_address_t frame_addr, char *kernel_addr, boolean_t is64bit)
{
	return copyin(frame_addr, kernel_addr, is64bit ? 16 : 8);
}

/*
 * copypv: physical or kernel-virtual source and sink (cppvPsrc,
 * cppvPsnk), or a user address on the other side (cppvKmap clear).
 */
kern_return_t
copypv(addr64_t source, addr64_t sink, unsigned int size, int which)
{
	vm_map_t map = current_thread()->map;

	if ((which & (cppvPsrc | cppvPsnk)) == 0) {
		panic("copypv: no physical side");
	}
	while (size) {
		unsigned int n = size;
		void *src, *dst;

		if (which & cppvPsrc) {
			n = (unsigned int)MIN(n, PAGE_SIZE - (source & PAGE_MASK));
			src = (void *)phystokv(source);
		} else {
			src = (void *)(uintptr_t)source;
		}
		if (which & cppvPsnk) {
			n = (unsigned int)MIN(n, PAGE_SIZE - (sink & PAGE_MASK));
			dst = (void *)phystokv(sink);
		} else {
			dst = (void *)(uintptr_t)sink;
		}
		if (!(which & cppvPsrc) && !(which & cppvKmap)) {
			if (copyio(map, source, dst, n, false)) {
				return KERN_FAILURE;
			}
		} else if (!(which & cppvPsnk) && !(which & cppvKmap)) {
			if (copyio(map, sink, src, n, true)) {
				return KERN_FAILURE;
			}
		} else {
			memmove(dst, src, n);
		}
		source += n;
		sink += n;
		size -= n;
	}
	return KERN_SUCCESS;
}

/* ml_ user-memory helpers some callers use */
int
copyin_word(const user_addr_t user_addr, uint64_t *kernel_addr, vm_size_t nbytes)
{
	if (nbytes == 4) {
		uint32_t v;
		int err = copyin(user_addr, &v, 4);
		*kernel_addr = v;
		return err;
	}
	return copyin(user_addr, kernel_addr, 8);
}
