// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
// The XNU/wasm machine: WASI preview 1 for the console, clocks, idle wait and
// the initrd; JSPI for kernel threads (each a promising() call of
// ret_from_fork, switched by resolving the next one's promise).
//
//   const m = new Machine({ kernel, initrd, memMB, bootargs, write, exit });
//   m.input(bytes); await m.boot();
//
// The kernel module (build/ku/xnu.wasm) is real XNU linked with the
// clean-room AArch64 bridge.

export class Machine {
  constructor({
    kernel,
    initrd = null,
    memMB = 256,
    bootargs = "",
    write,
    exit,
    seed,
    log,
  }) {
    this.kernelBytes = kernel;
    this.initrd = initrd;
    this.memMB = memMB;
    // A root mounted from the host initrd is a ramdisk (XNU's bsd_rooted_ramdisk() checks rd=md0).
    if (initrd && !/(^|\s)rd=/.test(bootargs)) {
      bootargs = bootargs ? bootargs + " rd=md0" : "rd=md0";
    }
    this.bootargs = bootargs;
    this.write = write; // (fd, Uint8Array) console output
    this.onExit = exit || (() => {});
    this.log = log || (() => {});
    this.stdin = []; // queued Uint8Arrays
    this.stdinEOF = false;
    this.wakeIdle = null; // resolves a pending poll_oneoff
    this.seed = seed ? seed | 0 || 1 : (Math.random() * 2 ** 31) | 1;
    this.t0 = now();
    this.exited = false;
    this.inst = null;
    this.threads = new Map();
  }

  // console input: bytes typed by the user
  input(bytes) {
    if (this.exited) return;
    this.stdin.push(bytes);
    if (this.wakeIdle) this.wakeIdle();
  }

  endInput() {
    this.stdinEOF = true;
    if (this.wakeIdle) this.wakeIdle();
  }

  stop() {
    if (this.exited) return;
    this.exited = true;
    if (this.wakeIdle) this.wakeIdle();
    for (const wake of this.threads.values()) tick(() => wake(0n));
    this.threads.clear();
  }

  stdinBytes() {
    return this.stdin.reduce((n, b) => n + b.length, 0);
  }

  readStdin(max) {
    const out = new Uint8Array(Math.min(max, this.stdinBytes()));
    let o = 0;
    while (o < out.length) {
      const b = this.stdin[0],
        k = Math.min(b.length, out.length - o);
      out.set(b.subarray(0, k), o);
      o += k;
      if (k === b.length) this.stdin.shift();
      else this.stdin[0] = b.subarray(k);
    }
    return out;
  }

  async boot() {
    const mod =
      this.kernelBytes instanceof WebAssembly.Module
        ? this.kernelBytes
        : await WebAssembly.compile(this.kernelBytes);
    if (this.exited) return;
    const pages = this.memMB * 16;
    const memory = new WebAssembly.Memory({
      initial: BigInt(pages),
      maximum: BigInt(pages),
      address: "i64",
    });
    this.memory = memory;
    const u8 = () => new Uint8Array(memory.buffer),
      dv = () => new DataView(memory.buffer);
    const m = this;
    let initrdPos = 0;
    const rnd = () => {
      let s = m.seed;
      s ^= s << 13;
      s ^= s >>> 17;
      s ^= s << 5;
      m.seed = s;
      return s >>> 0;
    };
    const sleep = (ms) =>
      new Promise((r) => {
        const t = setTimeout(r, ms);
        m.wakeIdle = () => {
          clearTimeout(t);
          r();
        };
      }).then(() => {
        m.wakeIdle = null;
      });
    const yieldHost = () => new Promise((r) => tick(r));

    const wasi = {
      fd_write(fd, iovs, n, nw) {
        const v = dv();
        let t = 0;
        iovs = Number(iovs);
        for (let i = 0; i < n; i++) {
          const p = v.getUint32(iovs + 8 * i, true),
            l = v.getUint32(iovs + 8 * i + 4, true);
          if (l && !m.exited) m.write(fd === 2 ? 2 : 1, u8().slice(p, p + l));
          t += l;
        }
        v.setUint32(Number(nw), t, true);
        return 0;
      },
      fd_read(fd, iovs, n, nr) {
        const v = dv();
        iovs = Number(iovs);
        let t = 0;
        if (m.debug)
          m.log(`wasi fd_read fd=${fd} n=${n} stdin=${m.stdinBytes()}`);
        if (fd === 0 && !m.stdinBytes()) {
          if (m.stdinEOF) {
            v.setUint32(Number(nr), 0, true);
            return 0;
          }
          return 6; // EAGAIN
        }
        for (let i = 0; i < n; i++) {
          const p = v.getUint32(iovs + 8 * i, true),
            l = v.getUint32(iovs + 8 * i + 4, true);
          let src;
          if (fd === 4 && m.initrd) {
            src = m.initrd.subarray(initrdPos, initrdPos + l);
            initrdPos += src.length;
          } else if (fd === 0) src = m.readStdin(l);
          else src = new Uint8Array(0);
          u8().set(src, p);
          t += src.length;
          if (src.length < l) break;
        }
        v.setUint32(Number(nr), t, true);
        return 0;
      },
      fd_prestat_get(fd, buf) {
        if (fd !== 3 || !m.initrd) return 8;
        const v = dv();
        v.setUint8(Number(buf), 0);
        v.setUint32(Number(buf) + 4, 1, true);
        return 0;
      },
      fd_prestat_dir_name(fd, p) {
        u8()[Number(p)] = 47;
        return 0;
      },
      path_open(dir, df, p, l, of, rb, ri, ff, fdp) {
        const name = new TextDecoder().decode(
          u8().slice(Number(p), Number(p) + l),
        );
        if (dir !== 3 || name !== "initrd" || !m.initrd) return 44;
        initrdPos = 0;
        dv().setUint32(Number(fdp), 4, true);
        return 0;
      },
      fd_filestat_get(fd, buf) {
        if (fd !== 4 || !m.initrd) return 8;
        const v = dv(),
          b = Number(buf);
        u8().fill(0, b, b + 64);
        v.setUint8(b + 16, 4);
        v.setBigUint64(b + 32, BigInt(m.initrd.length), true);
        return 0;
      },
      fd_close() {
        return 0;
      },
      clock_time_get(id, prec, p) {
        const t = id === 0 ? BigInt(Date.now()) * 1000000n : now() - m.t0;
        dv().setBigUint64(Number(p), t, true);
        return 0;
      },
      // the idle wait: a clock timeout and/or stdin readability
      poll_oneoff: new WebAssembly.Suspending(async (inp, outp, n, nev) => {
        const v = dv();
        let ns = -1n,
          clockUd = null,
          stdinUd = null;
        for (let i = 0; i < n; i++) {
          const b = Number(inp) + 48 * i,
            tag = v.getUint8(b + 8);
          if (tag === 0) {
            const to = v.getBigUint64(b + 24, true);
            if (ns < 0n || to < ns) ns = to;
            clockUd = v.getBigUint64(b, true);
          } else if (tag === 1 && v.getUint32(b + 16, true) === 0)
            stdinUd = v.getBigUint64(b, true);
        }
        const ready = () =>
          stdinUd !== null && (m.stdinBytes() > 0 || m.stdinEOF);
        if (!ready() && ns !== 0n)
          await sleep(ns < 0n ? 60000 : Math.max(0, Number(ns / 1000000n)));
        else await yieldHost();
        if (m.exited) throw new ExitTrap(0);
        let k = 0;
        const ev = (ud, type, nbytes) => {
          const e = Number(outp) + 32 * k++;
          v.setBigUint64(e, ud, true);
          v.setUint16(e + 8, 0, true);
          v.setUint8(e + 10, type);
          v.setBigUint64(e + 16, BigInt(nbytes), true);
          v.setUint16(e + 24, m.stdinEOF && !m.stdinBytes() ? 1 : 0, true);
        };
        if (ready()) ev(stdinUd, 1, m.stdinBytes());
        else if (clockUd !== null) ev(clockUd, 0, 0);
        v.setUint32(Number(nev), k, true);
        return 0;
      }),
      sched_yield: new WebAssembly.Suspending(async () => {
        await yieldHost();
        if (m.exited) throw new ExitTrap(0);
        return 0;
      }),
      proc_exit(c) {
        m.exited = true;
        m.onExit(c);
        throw new ExitTrap(c);
      },
      random_get(p, n) {
        const b = u8();
        for (let i = 0; i < n; i++) b[Number(p) + i] = rnd() & 255;
        return 0;
      },
      args_sizes_get(pc, pb) {
        const v = dv();
        v.setUint32(Number(pc), 2, true);
        v.setUint32(
          Number(pb),
          4 + new TextEncoder().encode(m.bootargs).length + 1,
          true,
        );
        return 0;
      },
      args_get(pa, pb) {
        const v = dv(),
          b = u8();
        let q = Number(pb);
        v.setUint32(Number(pa), q, true);
        b.set(new TextEncoder().encode("xnu\0"), q);
        q += 4;
        v.setUint32(Number(pa) + 4, q, true);
        b.set(new TextEncoder().encode(m.bootargs + "\0"), q);
        return 0;
      },
      environ_sizes_get(pc, pb) {
        const v = dv();
        v.setUint32(Number(pc), 0, true);
        v.setUint32(Number(pb), 0, true);
        return 0;
      },
      environ_get() {
        return 0;
      },
    };

    // kernel threads
    const threads = this.threads;
    const unkernel = {
      wasm_switch_to: new WebAssembly.Suspending(
        async (prev, next, isNew, prevDead) => {
          if (m.exited) throw new ExitTrap(0);
          let wake;
          const p = new Promise((r) => (wake = r));
          if (!prevDead && prev) threads.set(prev, wake);
          if (isNew) {
            tick(() => {
              if (!m.exited) startThread(prev, next);
            });
          } else {
            const w = threads.get(next);
            threads.delete(next);
            if (!w) throw new Error("switch to unknown thread " + next);
            tick(() => w(prev));
          }
          if (prevDead) throw new DeadThread();
          const res = await p;
          if (m.exited) throw new ExitTrap(0);
          return res;
        },
      ),
    };

    const imports = { env: { memory }, wasi_snapshot_preview1: wasi, unkernel };
    // anything else the kernel imports: a stub that fails (ENOSYS)
    for (const imp of WebAssembly.Module.imports(mod)) {
      if (imp.kind !== "function") continue;
      imports[imp.module] ??= {};
      if (!(imp.name in imports[imp.module]))
        imports[imp.module][imp.name] = () => 52;
    }
    const inst = await WebAssembly.instantiate(mod, imports);
    if (this.exited) return;
    // Unredact pointers in kernel console output (doprnt_hide_pointers = FALSE).
    // wasm-ld exports a data symbol as an immutable global holding its address.
    try {
      const dh = inst.exports.doprnt_hide_pointers;
      if (dh !== undefined) {
        const a = Number(typeof dh.value === "bigint" ? dh.value : dh.value);
        if (a > 0) u8().fill(0, a, a + 4);
      }
    } catch {}
    this.inst = inst;
    const rff = WebAssembly.promising(inst.exports.ret_from_fork);
    const fail = (e) => {
      if (e instanceof DeadThread || e instanceof ExitTrap || m.exited) return;
      m.exited = true;
      const msg =
        e && e.stack && !String(e.stack).startsWith(String(e))
          ? `${e}\n${e.stack}`
          : (e && e.stack) || e;
      m.log(`xnu: trap: ${msg}`);
      m.onExit(3);
    };
    const startThread = (prev, next) => {
      rff(prev ?? 0n, next).catch(fail);
    };
    WebAssembly.promising(inst.exports._start)().catch(fail);
  }
}

class ExitTrap extends Error {
  constructor(code) {
    super("exit " + code);
    this.code = code;
  }
}

class DeadThread {}

// a macrotask: lets the host's event loop (input, timers) run in between
const tick =
  typeof setImmediate === "function"
    ? setImmediate
    : (() => {
        const ch = new MessageChannel(),
          q = [];
        ch.port1.onmessage = () => q.shift()();
        return (f) => {
          q.push(f);
          ch.port2.postMessage(0);
        };
      })();

function now() {
  if (typeof process !== "undefined" && process.hrtime)
    return process.hrtime.bigint();
  return BigInt(Math.round(performance.now() * 1e6));
}
