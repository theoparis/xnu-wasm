/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 *
 * Boot arguments of the wasm kernel.  The host passes no device tree;
 * wasm_start() (osfmk/wasm/start.c) fills this from the size of linear
 * memory and the WASI command line.
 */
#ifndef _PEXPERT_WASM_BOOT_H_
#define _PEXPERT_WASM_BOOT_H_

#ifdef KERNEL
#include <kern/kern_types.h>
#endif
#include <pexpert/wasm/protos.h>

#define BOOT_LINE_LENGTH 1024

struct Boot_Video {
	unsigned long   v_baseAddr;     /* Base address of video memory */
	unsigned long   v_display;      /* Display Code (if Applicable */
	unsigned long   v_rowBytes;     /* Number of bytes per pixel row */
	unsigned long   v_width;        /* Width */
	unsigned long   v_height;       /* Height */
	unsigned long   v_depth;        /* Pixel Depth and other parameters */
};

#define kBootVideoDepthMask             (0xFF)
#define kBootVideoDepthDepthShift       (0)
#define kBootVideoDepthRotateShift      (8)
#define kBootVideoDepthScaleShift       (16)
#define kBootVideoDepthBootRotateShift  (24)

#define kBootFlagsDarkBoot              (1ULL << 0)

typedef struct Boot_Video       Boot_Video;

#define kBootArgsRevision               1
#define kBootArgsVersion1               1
#define kBootArgsVersion2               2

typedef struct boot_args {
	uint16_t                Revision;
	uint16_t                Version;
	uint64_t                virtBase;       /* 0: kernel VA == PA */
	uint64_t                physBase;       /* 0 */
	uint64_t                memSize;        /* bytes of linear memory */
	uint64_t                topOfKernelData; /* end of the kernel image + early allocations */
	Boot_Video              Video;
	uint32_t                machineType;
	void                    *deviceTreeP;   /* NULL */
	uint32_t                deviceTreeLength;
	char                    CommandLine[BOOT_LINE_LENGTH];
	uint64_t                bootFlags;
	uint64_t                memSizeActual;
} boot_args;

#endif /* _PEXPERT_WASM_BOOT_H_ */
