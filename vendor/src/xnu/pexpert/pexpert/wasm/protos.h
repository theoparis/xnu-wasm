/*
 * Copyright (c) 2026 xnu-unkernel contributors
 * SPDX-License-Identifier: APSL-2.0
 */
#ifndef _PEXPERT_WASM_PROTOS_H
#define _PEXPERT_WASM_PROTOS_H

#ifdef __cplusplus
extern "C" {
#endif

#ifdef  PEXPERT_KERNEL_PRIVATE
extern void console_write_unbuffered(char);
#endif
int serial_init(void);
int serial_getc(void);
void serial_putc(char);
#ifdef PRIVATE
void serial_putc_options(char, bool);
#endif

#ifdef __cplusplus
}
#endif

#endif /* _PEXPERT_WASM_PROTOS_H */
