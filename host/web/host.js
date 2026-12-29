// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Browser host for xnu-wasm.wasm (wasm64 / memory64 with JSPI-free
//! cooperative blocking).
//!
//! The guest is a real aarch64 Mach-O zsh built against ncurses. Terminal
//! I/O is wired to xterm.js (when loaded) or a plain fallback input line.
//! Guest file accesses are served from the dev server's `/ipsw-file`
//! endpoint, which resolves local rootfs files or streams them on demand
//! from the remote IPSW with `ipsw extract --remote --files --ranged`
//! (HTTP Range requests, never downloading the whole IPSW).

const statusEl = document.getElementById('status');
const fallbackOut = document.getElementById('out');
const fallbackInput = document.getElementById('input');

const dec = new TextDecoder();
const enc = new TextEncoder();

let memory;
let i64Mode = true;
function mem() { return new Uint8Array(memory.buffer); }
// WASM/JS ABI: i32 values are Numbers, i64 values are BigInts; usize/isize
// follow the module's address width.
function arg64(v) { return i64Mode ? BigInt(v) : Number(v); }
function ret64(v) { return BigInt(v); }
function ret32(v) { return Number(v); }
function retSize(v) { return i64Mode ? BigInt(v) : Number(v); }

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
            const count = bytes[i];
            const flags = bytes[i + (count > 0 ? 1 : 0)];
            return (flags & 0x04) !== 0;
        }
        i += size;
    }
    return false;
}

// ---- terminal -------------------------------------------------------------
// Input bytes are queued by the terminal and consumed by guest reads.
const inputQueue = [];
let inputWaiters = [];

function pushInput(text) {
    const bytes = enc.encode(text);
    for (const b of bytes) inputQueue.push(b);
    notifyInput();
}

function notifyInput() {
    const w = inputWaiters;
    inputWaiters = [];
    for (const fn of w) fn();
}

function waitForInput() {
    if (inputQueue.length > 0) return Promise.resolve();
    return new Promise((resolve) => {
        let done = false;
        const finish = () => { if (!done) { done = true; resolve(); } };
        inputWaiters.push(finish);
        setTimeout(finish, 50); // also wake on timers so the guest can make progress
    });
}

let term = null;
let termCols = 80;
let termRows = 24;

function termWrite(text) {
    if (term) term.write(text);
    else if (fallbackOut) fallbackOut.textContent += text;
}

function setupTerminal() {
    if (typeof window.Terminal === 'function') {
        term = new window.Terminal({
            cols: 80,
            rows: 24,
            convertEol: false,
            cursorBlink: true,
            allowProposedApi: true,
        });
        term.open(document.getElementById('terminal'));
        term.onData((data) => pushInput(data));
        term.onResize(({ cols, rows }) => { termCols = cols; termRows = rows; });
        termCols = term.cols;
        termRows = term.rows;
        if (typeof window.FitAddon === 'function') {
            const fit = new window.FitAddon.FitAddon();
            term.loadAddon(fit);
            fit.fit();
            window.addEventListener('resize', () => fit.fit());
            termCols = term.cols;
            termRows = term.rows;
        }
    } else {
        if (fallbackInput) {
            fallbackInput.addEventListener('keydown', (e) => {
                if (e.key === 'Enter') {
                    pushInput(fallbackInput.value + '\n');
                    fallbackInput.value = '';
                } else if (e.key.length === 1) {
                    pushInput(e.key);
                } else if (e.key === 'Backspace') {
                    pushInput('\x7f');
                }
            });
        }
    }
}

// ---- file host -----------------------------------------------------------
const handles = new Map();
const pathCache = new Map(); // guest path -> { path, data, loading }
let nextHandle = 10;
let stats = { opens: 0, fetches: 0 };

async function fetchGuestFile(guestPath) {
    const res = await fetch(`/ipsw-file?path=${encodeURIComponent(guestPath)}`);
    if (!res.ok) return { ok: false, data: null };
    stats.fetches++;
    return { ok: true, data: new Uint8Array(await res.arrayBuffer()) };
}

function getPathEntry(p) {
    let e = pathCache.get(p);
    if (!e) {
        e = { path: p, data: null, loading: true, missing: false };
        pathCache.set(p, e);
        fetchGuestFile(p).then((r) => {
            e.loading = false;
            if (!r.ok) e.missing = true;
            e.data = r.data;
        });
    }
    return e;
}

function statBuf(size, isDir) {
    const b = new Uint8Array(76);
    const dv = new DataView(b.buffer);
    dv.setBigUint64(0, 0n, true);
    dv.setBigUint64(8, 1n, true);
    dv.setUint32(16, isDir ? 0o040755 : 0o100644, true);
    dv.setUint32(20, 1, true);
    dv.setUint32(24, 0, true);
    dv.setUint32(28, 0, true);
    dv.setBigUint64(64, BigInt(size), true);
    return b;
}

const imports = {
    xnu: {
        write(fd, ptr, len) {
            const bytes = mem().subarray(Number(ptr), Number(ptr) + Number(len));
            termWrite(dec.decode(bytes));
            return retSize(bytes.length);
        },
        log(ptr, len) {
            const bytes = mem().subarray(Number(ptr), Number(ptr) + Number(len));
            termWrite('\r\n' + dec.decode(bytes));
        },
        open(pathPtr, pathLen, _flags, _mode) {
            stats.opens++;
            const p = dec.decode(mem().subarray(Number(pathPtr), Number(pathPtr) + Number(pathLen)));
            const e = getPathEntry(p);
            if (e.loading) return ret32(-35); // still fetching; kernel blocks & retries
            if (!e.data) return ret32(-2); // ENOENT
            const gfd = nextHandle++;
            handles.set(gfd, { entry: e, pos: 0 });
            return ret32(gfd);
        },
        read(fd, ptr, len) {
            fd = Number(fd);
            len = Number(len);
            if (fd === 0 || fd === 1 || fd === 2) {
                if (inputQueue.length === 0) return retSize(-35); // EAGAIN: block
                const n = Math.min(len, inputQueue.length);
                const out = mem();
                for (let i = 0; i < n; i++) out[Number(ptr) + i] = inputQueue.shift();
                return retSize(n);
            }
            const h = handles.get(fd);
            if (!h) return retSize(-9);
            const data = h.entry.data;
            if (!data) return retSize(h.entry.loading ? -35 : -2);
            const n = Math.min(len, data.length - h.pos);
            if (n <= 0) return retSize(0);
            mem().set(data.subarray(h.pos, h.pos + n), Number(ptr));
            h.pos += n;
            return retSize(n);
        },
        lseek(fd, off, whence) {
            if (Number(fd) <= 2) return ret64(-29); // ESPIPE
            const h = handles.get(Number(fd));
            if (!h || !h.entry.data) return ret64(-6);
            let pos = Number(off);
            if (Number(whence) === 1) pos += h.pos;
            else if (Number(whence) === 2) pos += h.entry.data.length;
            if (pos < 0) return ret64(-22);
            h.pos = pos;
            return ret64(pos);
        },
        stat(pathPtr, pathLen, outPtr) {
            const p = dec.decode(mem().subarray(Number(pathPtr), Number(pathPtr) + Number(pathLen)));
            const e = getPathEntry(p);
            if (e.loading) return ret32(-35);
            if (!e.data) return ret32(-2);
            mem().set(statBuf(e.data.length, false), Number(outPtr));
            return ret32(0);
        },
        fstat(fd, outPtr) {
            const h = handles.get(Number(fd));
            const size = h && h.entry.data ? h.entry.data.length : 0;
            mem().set(statBuf(size, false), Number(outPtr));
            return ret32(0);
        },
        close(fd) {
            if (Number(fd) > 2) handles.delete(Number(fd));
            return ret32(0);
        },
        poll(fd, _timeout) {
            const f = Number(fd);
            if (f === 0 || f === 1 || f === 2) return ret32(inputQueue.length > 0 ? 1 : 0);
            const h = handles.get(f);
            if (!h) return ret32(0);
            return ret32(h.entry.data ? 1 : 0);
        },
        termSize() {
            return ret32((termCols & 0xffff) | ((termRows & 0xffff) << 16));
        },
        clock() {
            return ret64(BigInt(Math.floor(performance.now() * 1000)));
        },
        exit(code) {
            statusEl.textContent = `xnu-wasm exited (${Number(code)}) — opens=${stats.opens} fetches=${stats.fetches}`;
            if (Number(code) !== 0) statusEl.className = 'err';
            throw new Error(`xnu exit ${Number(code)}`);
        },
    },
};

async function main() {
    setupTerminal();
    statusEl.textContent = 'loading xnu-wasm.wasm…';
    const wasmRes = await fetch('/xnu-wasm.wasm');
    const wasmBytes = await wasmRes.arrayBuffer();
    i64Mode = detectMemory64(new Uint8Array(wasmBytes));

    let exp, memoryObj;
    try {
        const mod = await WebAssembly.compile(wasmBytes);
        const inst = await WebAssembly.instantiate(mod, imports);
        exp = inst.exports;
        memoryObj = exp.memory;
    } catch (e) {
        statusEl.textContent = 'failed to instantiate xnu-wasm.wasm';
        statusEl.className = 'err';
        termWrite(`\r\n${e && e.stack ? e.stack : e}\r\n`);
        return;
    }
    memory = memoryObj;
    if (!memory) {
        statusEl.textContent = 'module did not export memory';
        statusEl.className = 'err';
        return;
    }
    statusEl.textContent = 'xnu-wasm: kernel module loaded (wasm64)';
    exp.xnu_init();

    const guestRes = await fetch('/guest.macho');
    if (!guestRes.ok) {
        statusEl.textContent = 'guest.macho not found';
        statusEl.className = 'err';
        return;
    }
    const guest = new Uint8Array(await guestRes.arrayBuffer());
    const guestAddr = 32 * 1024 * 1024;
    mem().set(guest, guestAddr);
    const rc = exp.xnu_load_guest(arg64(guestAddr), arg64(guest.length), arg64(0));
    if (rc !== 0) {
        statusEl.textContent = `xnu_load_guest failed (${rc})`;
        statusEl.className = 'err';
        return;
    }

    try {
        const budget = i64Mode ? 20_000_000n : 20_000_000;
        for (;;) {
            const ev = exp.xnu_run(budget);
            if (ev !== 1n && ev !== 1) break;
            const blocked = exp.xnu_is_blocked ? exp.xnu_is_blocked() : 0;
            if (blocked) {
                // Waiting on terminal input or an asynchronous file fetch.
                await waitForInput();
            } else {
                // Let the event loop breathe periodically.
                await new Promise((r) => setTimeout(r, 0));
            }
        }
        statusEl.textContent = `xnu-wasm: guest finished — opens=${stats.opens} fetches=${stats.fetches}`;
    } catch (e) {
        if (e && e.message && e.message.startsWith('xnu exit')) return;
        termWrite(`\r\n${e && e.stack ? e.stack : e}\r\n`);
    }
}

main();
