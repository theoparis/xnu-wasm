/* SPDX-License-Identifier: APSL-2.0 */
#ifdef  KERNEL_PRIVATE
#ifndef _WASM_CPU_NUMBER_H_
#define _WASM_CPU_NUMBER_H_
#include <sys/cdefs.h>
__BEGIN_DECLS
extern int      cpu_number(void);
extern int      cpu_cluster_id(void);
__END_DECLS
#endif
#endif
