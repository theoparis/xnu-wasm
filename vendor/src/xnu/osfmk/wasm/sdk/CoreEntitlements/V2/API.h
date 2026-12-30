/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Stand-in for the SDK's CoreEntitlements V2 interface (not open source).
 * The wasm kernel registers no AMFI and so no CoreEntitlements
 * implementation: these are the types XNU's headers name, built on the
 * open-source V1 headers in EXTERNAL_HEADERS.
 */
#ifndef _WASM_SDK_COREENTITLEMENTS_V2_API_H_
#define _WASM_SDK_COREENTITLEMENTS_V2_API_H_

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifndef CORE_ENTITLEMENTS_I_KNOW_WHAT_IM_DOING
#define CORE_ENTITLEMENTS_I_KNOW_WHAT_IM_DOING
#endif
#include <CoreEntitlements/CoreEntitlements.h>

typedef enum {
	kCEReturnSuccess = 0,
	kCEReturnError,
	kCEReturnInvalidArgument,
	kCEReturnNotFound,
	kCEReturnTypeMismatch,
} CEReturn_t;

typedef struct CEContext *CEContext_t;

typedef struct {
	const uint8_t *data;
	size_t length;
} CEBuffer_t;

typedef struct {
	uint32_t type;
	CEBuffer_t buffer;
	int64_t integer;
	bool boolean;
} CEElement_t;

#endif /* _WASM_SDK_COREENTITLEMENTS_V2_API_H_ */
