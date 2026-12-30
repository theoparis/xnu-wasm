/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * The AppleMobileFileIntegrity interface without AMFI: wasm has no code
 * signatures, trust caches or entitlements.  Every entitlement query says
 * "not entitled"; root (uid 0) is what grants privilege here, as on any
 * BSD.  AMFI.kext registers the real table on a Mac.
 */
#include <libkern/libkern.h>
#include <libkern/amfi/amfi.h>
#include <kern/startup.h>
#include <mach/kern_return.h>

static kern_return_t
wasm_amfi_adjust(void *ent, struct cs_blob *blob, const CEContext_t *ctx)
{
	(void)ent; (void)blob; (void)ctx;
	return KERN_SUCCESS;
}

static kern_return_t
wasm_amfi_adjust_monitor(void *ent, const CEQueryContext_t ctx, const void *sig,
    const char *identity, const uint32_t flags)
{
	(void)ent; (void)ctx; (void)sig; (void)identity; (void)flags;
	return KERN_SUCCESS;
}

static kern_return_t
wasm_amfi_adjust_nomonitor(void *ent, struct cs_blob *blob)
{
	(void)ent; (void)blob;
	return KERN_SUCCESS;
}

static kern_return_t
wasm_amfi_bool(const void *ent, const char *name)
{
	(void)ent; (void)name;
	return KERN_DENIED;
}

static kern_return_t
wasm_amfi_bool_proc(const proc_t p, const char *name)
{
	(void)p; (void)name;
	return KERN_DENIED;
}

static kern_return_t
wasm_amfi_string(const void *ent, const char *name, const char *value)
{
	(void)ent; (void)name; (void)value;
	return KERN_DENIED;
}

static kern_return_t
wasm_amfi_string_proc(const proc_t p, const char *name, const char *value)
{
	(void)p; (void)name; (void)value;
	return KERN_DENIED;
}

static kern_return_t
wasm_amfi_copy(const void *ent, const char *name, void **obj)
{
	(void)ent; (void)name;
	*obj = NULL;
	return KERN_DENIED;
}

static kern_return_t
wasm_amfi_copy_proc(const proc_t p, const char *name, void **obj)
{
	(void)p; (void)name;
	*obj = NULL;
	return KERN_DENIED;
}

static void
wasm_amfi_invalidate(void *ent)
{
	(void)ent;
}

static void *
wasm_amfi_asdict(void *ent)
{
	(void)ent;
	return NULL;
}

static CEError_t
wasm_amfi_query(void *ent, uint8_t cdhash[CS_CDHASH_LEN], CEQuery_t query, size_t len)
{
	(void)ent; (void)cdhash; (void)query; (void)len;
	return kCENoError == NULL ? (CEError_t)(uintptr_t)1 : NULL;
}

static bool
wasm_amfi_blob(void *ent, const CS_GenericBlob **blob)
{
	(void)ent;
	*blob = NULL;
	return false;
}

static bool
wasm_amfi_xml(void *ent, CS_GenericBlob **blob)
{
	(void)ent;
	*blob = NULL;
	return false;
}

static bool
wasm_amfi_bytes(const uint8_t **p, size_t *len)
{
	*p = NULL;
	*len = 0;
	return false;
}

static void *
wasm_amfi_ctx_object(CEQueryContext_t ctx)
{
	(void)ctx;
	return NULL;
}

static bool
wasm_amfi_no_proc(const proc_t p)
{
	(void)p;
	return false;
}

static bool
wasm_amfi_no_blob(struct cs_blob *b)
{
	(void)b;
	return false;
}

static const amfi_t wasm_amfi = {
	.OSEntitlements_invalidate = wasm_amfi_invalidate,
	.OSEntitlements_asdict = wasm_amfi_asdict,
	.OSEntitlements_query = wasm_amfi_query,
	.OSEntitlements_get_transmuted = wasm_amfi_blob,
	.OSEntitlements_get_xml = wasm_amfi_xml,
	.get_legacy_profile_exemptions = wasm_amfi_bytes,
	.get_udid = wasm_amfi_bytes,
	.query_context_to_object = wasm_amfi_ctx_object,
	/* TrustCache: version 0, no functions (kern_trustcache.c checks) */
	.OSEntitlements = {
		.version = OSENTITLEMENTS_INTERFACE_VERSION,
		.adjustContext = wasm_amfi_adjust,
		.adjustContextWithMonitor = wasm_amfi_adjust_monitor,
		.adjustContextWithoutMonitor = wasm_amfi_adjust_nomonitor,
		.queryEntitlementBoolean = wasm_amfi_bool,
		.queryEntitlementBooleanWithProc = wasm_amfi_bool_proc,
		.queryEntitlementString = wasm_amfi_string,
		.queryEntitlementStringWithProc = wasm_amfi_string_proc,
		.copyEntitlementAsOSObject = wasm_amfi_copy,
		.copyEntitlementAsOSObjectWithProc = wasm_amfi_copy_proc,
	},
	.has_mte_soft_mode = wasm_amfi_no_proc,
	.has_mte_opt_out = wasm_amfi_no_blob,
	.has_mte_inheritance_opt_out = wasm_amfi_no_blob,
	.has_mte_data_tagging_opt_out = wasm_amfi_no_blob,
	.has_mte_alias_restriction_opt_in = wasm_amfi_no_blob,
};

__startup_func
static void
wasm_amfi_register(void)
{
	amfi_interface_register(&wasm_amfi);
}
STARTUP(EARLY_BOOT, STARTUP_RANK_MIDDLE, wasm_amfi_register);
