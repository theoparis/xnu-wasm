// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
// Darwin/arm64 process entry for static Mach-O guests.
//
// Real XNU sets up the initial user stack as:
//
//     sp -> argc (8 bytes)
//           argv[0], argv[1], ..., NULL
//           envp[0], envp[1], ..., NULL
//           apple strings...
//
// There is no register ABI for argc/argv: the entry point must read them
// from sp (this is what Apple's crt1 does). `_start` passes sp to C as
// `_start_c(long *p)` and hands off to `main(argc, argv, envp)` after
// initializing `environ`.

.text
.globl _start
.p2align 2
_start:
    mov x29, #0
    mov x30, #0
    mov x0, sp
    and sp, x0, #-16
    b __start_c
