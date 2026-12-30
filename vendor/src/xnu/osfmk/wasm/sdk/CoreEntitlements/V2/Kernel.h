/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Stand-in for the SDK's CoreEntitlements V2 kernel interface: the table
 * of functions AMFI registers.  The wasm kernel never registers one.
 */
#ifndef _WASM_SDK_COREENTITLEMENTS_V2_KERNEL_H_
#define _WASM_SDK_COREENTITLEMENTS_V2_KERNEL_H_

#include <CoreEntitlements/V2/API.h>

typedef struct CEKernelAPI {
	uint32_t version;
	CEReturn_t (*contextValueForKey)(CEContext_t ctx, const char *key, CEElement_t *value);
	CEReturn_t (*elementMatchBool)(const CEElement_t *element, bool value);
	CEReturn_t (*elementGetCEBuffer)(const CEElement_t *element, CEBuffer_t *buffer);
	CEReturn_t (*contextInitWithTypeLegacy)(void *env, CEContext_t *ctx, const void *legacy);
	CEReturn_t (*contextGetLegacyContext)(CEContext_t ctx, CEQueryContext_t *legacy);
	CEReturn_t (*contextCheckAcceleration)(CEContext_t ctx);
	CEReturn_t (*contextEvaluateAcceleration)(CEContext_t ctx, size_t *length);
	CEReturn_t (*contextAccelerate)(CEContext_t ctx);
} CEKernelAPI_t;

#endif /* _WASM_SDK_COREENTITLEMENTS_V2_KERNEL_H_ */
