/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Stand-in for the SDK's libTrustCache interface, which is not open
 * source.  The wasm kernel loads no trust caches: these are only the types
 * XNU's headers name.
 */
#ifndef _WASM_SDK_TRUSTCACHE_API_H_
#define _WASM_SDK_TRUSTCACHE_API_H_

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#define kTCEntryHashSize 20
#define kUUIDSize 16

typedef enum {
	kTCTypeInvalid = 0,
	kTCTypeStatic,
	kTCTypeEngineering,
	kTCTypeLegacy,
	kTCTypeDTRS,
	kTCTypeLTRS,
	kTCTypePersonalizedDiskImage,
	kTCTypeDeveloperDiskImage,
	kTCTypeLTRSDevelopment,
	kTCTypeCryptex1BootOS,
	kTCTypeCryptex1BootApp,
	kTCTypeCryptex1Generic,
	kTCTypeTotal
} TCType_t_;
typedef uint32_t TCType_t;

typedef enum {
	kTCQueryTypeStatic = 0,
	kTCQueryTypeLoadable,
	kTCQueryTypeAll,
	kTCQueryTypeTotal
} TCQueryType_t_;
typedef uint32_t TCQueryType_t;

typedef enum {
	kTCCapabilityNone = 0,
} TCCapabilities_t_;
typedef uint32_t TCCapabilities_t;

typedef enum {
	kTCReturnSuccess = 0,
	kTCReturnError,
	kTCReturnNotFound,
	kTCReturnDuplicate,
	kTCReturnInvalid,
} TCReturnError_t;

typedef struct {
	uint8_t component;
	uint8_t error;
	uint16_t uniqueError;
	uint32_t _reserved;
} TCReturn_t;

typedef struct TrustCache {
	struct TrustCache *next;
	struct TrustCache *prev;
	const void *module;
	size_t moduleSize;
} TrustCache_t;

typedef struct TrustCacheQueryToken {
	const TrustCache_t *trustCache;
	const void *trustCacheEntry;
} TrustCacheQueryToken_t;

typedef struct TrustCacheRuntime {
	const void *image4RT;
	bool allowSecondStaticTC;
	bool allowEngineeringTC;
	bool allowLegacyTC;
	TrustCache_t *staticTCList;
	TrustCache_t *engineeringTCList;
	TrustCache_t *loadableTCList;
} TrustCacheRuntime_t;

typedef struct TrustCacheMutableRuntime {
	TrustCache_t *trustCacheList;
} TrustCacheMutableRuntime_t;

/* Per-type policy: the entitlement value a loader needs (none here). */
typedef struct {
	const char *entitlementValue;
} TCTypeConfig_t;

static const TCTypeConfig_t TCTypeConfig[kTCTypeTotal] = {};

static inline void
trustCacheInitializeRuntime(TrustCacheRuntime_t *rt, TrustCacheMutableRuntime_t *mrt,
    bool allowSecondStaticTC, bool allowEngineeringTC, bool allowLegacyTC, const void *image4RT)
{
	*rt = (TrustCacheRuntime_t){
		.image4RT = image4RT,
		.allowSecondStaticTC = allowSecondStaticTC,
		.allowEngineeringTC = allowEngineeringTC,
		.allowLegacyTC = allowLegacyTC,
	};
	mrt->trustCacheList = NULL;
}

#endif /* _WASM_SDK_TRUSTCACHE_API_H_ */
