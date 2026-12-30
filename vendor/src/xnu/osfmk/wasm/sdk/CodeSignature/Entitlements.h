/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Stand-in for the SDK's CodeSignature/Entitlements.h: the entitlement
 * names XNU checks (the public com.apple.developer.web-browser-engine ones).
 */
#ifndef _WASM_SDK_CODESIGNATURE_ENTITLEMENTS_H_
#define _WASM_SDK_CODESIGNATURE_ENTITLEMENTS_H_

#define kCSWebBrowserHostEntitlement            "com.apple.developer.web-browser-engine.host"
#define kCSWebBrowserGPUEntitlement             "com.apple.developer.web-browser-engine.rendering"
#define kCSWebBrowserNetworkEntitlement         "com.apple.developer.web-browser-engine.networking"
#define kCSWebBrowserWebContentEntitlement      "com.apple.developer.web-browser-engine.webcontent"

#endif /* _WASM_SDK_CODESIGNATURE_ENTITLEMENTS_H_ */
