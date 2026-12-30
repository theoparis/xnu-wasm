/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * The platform expert of the wasm machine ("wasm,unkernel" at the root of
 * the device tree).  On a Mac a platform kext (AppleARMPE, ...) matches the
 * root; here the kernel carries this one, matched by gIOKernelConfigTables.
 * There are no buses or interrupt controllers to publish: the host's
 * devices (console, clock, disk image) are reached through imports.
 */
#include <IOKit/IOPlatformExpert.h>
#include <IOKit/IOLib.h>
#include <libkern/c++/OSString.h>

class IOWasmPlatformExpert : public IOPlatformExpert
{
	OSDeclareDefaultStructors(IOWasmPlatformExpert);

public:
	virtual IOService *probe(IOService *provider, SInt32 *score) APPLE_KEXT_OVERRIDE;
	virtual bool start(IOService *provider) APPLE_KEXT_OVERRIDE;
	virtual bool getMachineName(char *name, int maxLength) APPLE_KEXT_OVERRIDE;
	virtual bool getModelName(char *name, int maxLength) APPLE_KEXT_OVERRIDE;
};

OSDefineMetaClassAndStructors(IOWasmPlatformExpert, IOPlatformExpert);

IOService *
IOWasmPlatformExpert::probe(IOService *provider, SInt32 *score)
{
	(void)provider;
	*score = 10000;
	return this;
}

bool
IOWasmPlatformExpert::start(IOService *provider)
{
	if (!IOPlatformExpert::start(provider)) {
		return false;
	}
	setProperty("model", "wasm,unkernel");
	registerService();
	return true;
}

bool
IOWasmPlatformExpert::getMachineName(char *name, int maxLength)
{
	strlcpy(name, "wasm", maxLength);
	return true;
}

bool
IOWasmPlatformExpert::getModelName(char *name, int maxLength)
{
	strlcpy(name, "wasm,unkernel", maxLength);
	return true;
}
