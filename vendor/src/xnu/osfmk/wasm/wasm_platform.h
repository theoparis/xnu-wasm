/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Platform definitions for the wasm kernel, included before every source
 * file (the build passes -include wasm/wasm_platform.h).  On arm64 and
 * x86_64 these come from proc_reg.h and the SDK's AppleFeatures headers.
 */
#ifndef _WASM_WASM_PLATFORM_H_
#define _WASM_WASM_PLATFORM_H_

#ifndef __wasm__
#error wasm only
#endif

#define CONFIG_THREAD_GROUPS            0

/* Apple clang's spellings of the nullability qualifiers. */
#define __nonnull                       _Nonnull
#define __nullable                      _Nullable
#define __null_unspecified              _Null_unspecified


/* No call-frame introspection in wasm: callers are reported as unknown. */
#define __builtin_return_address(n)     ((void *)0)

#define MAX_CPUS                        1
#define MAX_CPU_CLUSTERS                1
#define MAX_CPU_CLUSTER_PHY_ID          0
#define MAX_PSETS                       MAX_CPU_CLUSTERS

/*
 * Apple clang's XNU type builtins (kalloc_type).  Without them every type
 * is summarized as "pointers and data": allocations go to typed zones, none
 * is treated as data-only or a pointer array, and no signature is emitted.
 */
#if !__has_builtin(__builtin_xnu_type_summary)
/*
 * Upstream clang lacks Apple's type-layout builtins.  C code gets
 * "pointers and data" (a conservative kalloc_type heap choice); C++ can
 * at least tell plain data from pointers for its static checks.
 */
#ifdef __cplusplus
template <typename __T>
constexpr unsigned long
__wasm_type_summary(void)
{
	return (__is_pointer(__T) || __is_member_pointer(__T)) ? (1UL << 1) : (1UL << 2);
}
#define __builtin_xnu_type_summary(...)         (__wasm_type_summary<__VA_ARGS__>())
#else
#define __builtin_xnu_type_summary(...)         ((1UL << 1) | (1UL << 2))
#endif

#endif
#if !__has_builtin(__builtin_xnu_type_signature)
#define __builtin_xnu_type_signature(...)       ""
#endif
#if !__has_builtin(__builtin_xnu_types_compatible)
#define __builtin_xnu_types_compatible(...)     1
#endif

#endif /* _WASM_WASM_PLATFORM_H_ */
