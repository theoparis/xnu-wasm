#!/usr/bin/env node
// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Host runtime for xnu-wasm.wasm (wasm64 + JSPI).
//! Files requested by the guest are fetched on demand from a remote IPSW
//! with `ipsw extract --remote --files --ranged` (HTTP Range requests), so
//! the full iOS IPSW is never downloaded.

import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const arg = (name, def = undefined) => {
    const i = process.argv.indexOf(name);
    return i >= 0 ? process.argv[i + 1] : def;
};
const flag = (name) => process.argv.includes(name);

let wasmPath = arg('--wasm') ? path.resolve(root, arg('--wasm')) : null;
if (!wasmPath) {
    // Prefer the wasm64 module when the engine supports memory64; otherwise
    // fall back to the wasm32 build (e.g. Bun does not enable memory64).
    const probe64 = new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0, 5, 5, 1, 128, 128, 4, 2, 1]);
    const mem64 = WebAssembly.validate(probe64);
    wasmPath = path.resolve(root, mem64 ? 'zig-out/bin/xnu-wasm.wasm' : 'zig-out/bin/xnu-wasm32.wasm');
}
const guestPath = arg('--guest');
const ipswUrl = arg('--ipsw');
const device = arg('--device', 'iPhone18,1');
const rootfs = path.resolve(root, arg('--rootfs', 'vendor/rootfs/24C101__iPhone18,1'));
const ipswBin = path.resolve(root, arg('--ipsw-bin', '../ipsw/ipsw-cli'));
const budget = BigInt(arg('--budget', '200000000'));

const stats = { fetches: 0, openCalls: 0 };
const escapes = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

function streamFromIpsw(guestAbs) {
    if (!ipswUrl) return false;
    const rel = guestAbs.replace(/^\/+/, '');
    const pattern = `^/${escapes(rel)}$`;
    const cmd = spawnSync(ipswBin, [
        'extract', '--remote', '--files', '--ranged',
        '--device', device, '--pattern', pattern,
        '-o', path.dirname(rootfs), ipswUrl,
    ], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
    stats.fetches++;
    if (cmd.status !== 0) {
        process.stderr.write(`ipsw ranged fetch failed (${guestAbs}): ${cmd.stderr}\n`);
        return false;
    }
    return true;
}

function resolvePath(guestAbs, doFetch = true) {
    const rel = guestAbs.replace(/^\/+/, '');
    const local = path.resolve(rootfs, rel);
    if (!local.startsWith(rootfs + path.sep) && local !== rootfs) return null;
    if (!fs.existsSync(local) && doFetch) streamFromIpsw(guestAbs);
    return local;
}

function statBuf(s) {
    // Packed 76-byte host stat consumed by kernel.zig's hostStatToDarwin.
    const b = Buffer.alloc(76);
    const w64 = (off, v) => b.writeBigUInt64LE(BigInt(v), off);
    const w32 = (off, v) => b.writeUInt32LE(v >>> 0, off);
    w64(0, Number(s.dev));
    w64(8, Number(s.ino));
    w32(16, s.mode);
    w32(20, s.nlink);
    w32(24, s.uid);
    w32(28, s.gid);
    w64(32, Number(s.rdev));
    w64(40, Math.floor(s.atimeMs / 1000));
    w64(48, Math.floor(s.mtimeMs / 1000));
    w64(56, Math.floor(s.ctimeMs / 1000));
    w64(64, s.size);
    return b;
}

// Darwin errno values for errors the host reports to the guest.
const DARWIN_ERRNO = {
    1: 1, // EPERM
    2: 2, // ENOENT
    9: 9, // EBADF
    11: 35, // EAGAIN
    12: 12, // ENOMEM
    13: 13, // EACCES
    14: 14, // EFAULT
    22: 22, // EINVAL
    29: 29, // ESPIPE
    38: 78, // ENOSYS
};
function darwinErrno(code) {
    // Node/Bun report `error.errno` as a negative value (e.g. -2 for ENOENT).
    const n = Math.abs(Number(code) || 2);
    return -(DARWIN_ERRNO[n] || n);
}

let memory;
let i64Mode = false;
function mem() { return Buffer.from(memory.buffer); }
// WASM/JS ABI: i32 values are always Numbers; i64 values are always BigInts.
// `usize`/`isize` follow the module's address width (i64 in wasm64).
function arg64(v) { return i64Mode ? BigInt(v) : Number(v); }
function retSize(v) { return i64Mode ? BigInt(v) : Number(v); }
function ret64(v) { return BigInt(v); }
function ret32(v) { return Number(v); }

function detectMemory64(bytes) {
    let i = 8;
    while (i + 2 <= bytes.length) {
        const id = bytes[i++];
        let size = 0, shift = 0;
        for (;;) {
            const b = bytes[i++];
            size |= (b & 0x7f) << shift;
            if ((b & 0x80) === 0) break;
            shift += 7;
        }
        if (id === 5) {
            // Memory section: count (u32), then per memory: flags (u32, LEB),
            // 0x01 = has maximum, 0x04 = memory64. Zig emits wasm32 memory as
            // plain flags=1 with no memory64 bit, wasm64 as flags=4|...
            const count = bytes[i];
            const flags = bytes[i + (count > 0 ? 1 : 0)];
            return (flags & 0x04) !== 0;
        }
        i += size;
    }
    return false;
}

const wasmBytes = fs.readFileSync(wasmPath);
i64Mode = detectMemory64(wasmBytes);

const imports = {
    xnu: {
        write(fd, ptr, len) {
            const b = mem();
            const slice = b.subarray(Number(ptr), Number(ptr) + Number(len));
            try { return retSize(fs.writeSync(Number(fd) <= 2 ? Number(fd) : 1, slice)); } catch (e) { return retSize(darwinErrno(e && e.errno || 5)); }
        },
        log(ptr, len) {
            const b = mem();
            process.stderr.write(b.subarray(Number(ptr), Number(ptr) + Number(len)));
        },
        open(pathPtr, pathLen, _flags, _mode) {
            stats.openCalls++;
            const b = mem();
            const guestPath = b.subarray(Number(pathPtr), Number(pathPtr) + Number(pathLen)).toString('utf8');
            const local = resolvePath(guestPath);
            if (!local) return ret32(-2);
            try { return ret32(fs.openSync(local, 'r')); } catch (e) { return ret32(darwinErrno(e && e.errno || 2)); }
        },
        read(fd, ptr, len) {
            const b = mem();
            const buf = Buffer.alloc(Number(len));
            let n;
            try { n = fs.readSync(Number(fd), buf, 0, buf.length, null); } catch (e) { return retSize(darwinErrno(e && e.errno || 9)); }
            buf.copy(b, Number(ptr), 0, n);
            return retSize(n);
        },
        lseek(fd, off, whence) {
            try { return ret64(fs.lseekSync(Number(fd), Number(off), Number(whence))); } catch (e) { return ret64(darwinErrno(e && e.errno || 29)); }
        },
        stat(pathPtr, pathLen, outPtr) {
            const b = mem();
            const guestPath = b.subarray(Number(pathPtr), Number(pathPtr) + Number(pathLen)).toString('utf8');
            const local = resolvePath(guestPath);
            if (!local) return ret32(-2);
            try {
                const s = statBuf(fs.statSync(local));
                s.copy(b, Number(outPtr));
                return ret32(0);
            } catch { return ret32(-2); }
        },
        fstat(fd, outPtr) {
            try {
                const s = statBuf(fs.fstatSync(Number(fd)));
                s.copy(mem(), Number(outPtr));
                return ret32(0);
            } catch { return ret32(-9); }
        },
        close(fd) {
            try { fs.closeSync(Number(fd)); return ret32(0); } catch { return ret32(-9); }
        },
        poll(fd, _timeout) {
            // Non-blocking readiness: stdin/tty is always reported ready so the
            // following blocking read can wait for input.
            return ret32(1);
        },
        termSize() {
            const cols = process.stdout.columns || 80;
            const rows = process.stdout.rows || 24;
            return ret32((cols & 0xffff) | ((rows & 0xffff) << 16));
        },
        clock() { return ret64(process.hrtime.bigint() / 1000n); },
        exit(code) {
            if (flag('--stats')) {
                process.stderr.write(`xnu: opens=${stats.openCalls} ranged_fetches=${stats.fetches}\n`);
            }
            process.exit(Number(code));
        },
    },
};

const mod = await WebAssembly.compile(wasmBytes);

const instance = await WebAssembly.instantiate(mod, imports);
memory = instance.exports.memory;
if (!memory || !memory.buffer) throw new Error('wasm module does not export memory');

const { xnu_init, xnu_load_guest, xnu_run, xnu_get_pc, xnu_get_x0, xnu_get_sp } = instance.exports;
xnu_init();

// Load the guest Mach-O (static aarch64 Mach-O by default, built by host/build-guest.sh).
const macho = guestPath ? fs.readFileSync(path.resolve(root, guestPath)) : null;
if (macho) {
    const addr = 32 * 1024 * 1024;
    mem().set(macho, addr);
    const rc = xnu_load_guest(arg64(addr), arg64(macho.length), arg64(0));
    if (rc !== 0) process.exit(1);
} else {
    process.stderr.write('xnu: no --guest Mach-O specified; use host/build-guest.sh\n');
    process.exit(1);
}

if (flag('--trace')) process.stderr.write(`initial pc=0x${Number(xnu_get_pc()).toString(16)} sp=0x${Number(xnu_get_sp()).toString(16)}\n`);
let ev;
let slices = 0;
const maxSlices = Number(arg('--slices', '10000'));
while ((ev = xnu_run(arg64(budget))) === 1 || ev === 1n) { // 1 = budget
    if (flag('--trace')) process.stderr.write(`slice ${slices} pc=0x${Number(xnu_get_pc()).toString(16)} sp=0x${Number(xnu_get_sp()).toString(16)}\n`);
    if (++slices > maxSlices) {
        process.stderr.write(`xnu: slice limit reached\n`);
        break;
    }
}
if (flag('--stats')) {
    process.stderr.write(`xnu: exit event=${ev} pc=0x${Number(xnu_get_pc()).toString(16)} x0=0x${Number(xnu_get_x0()).toString(16)} opens=${stats.openCalls} ranged_fetches=${stats.fetches}\n`);
}
process.exit(Number(ev) === 2 ? 0 : 1);
