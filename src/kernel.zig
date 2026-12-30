// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Wasm64 kernel entry for XNU/iOS guest execution.
//! Owns the physical page allocator, Sv48 address space, clean-room AArch64
//! CPU, Mach-O loader and Darwin syscall dispatch. Real XNU C objects
//! (compiled by vendor/src/xnu/build.zig) are linked into this module.

const std = @import("std");
const mmu = @import("mmu.zig");
const cpu_mod = @import("cpu.zig");
const sys = @import("xnu_syscalls.zig").SYS;
const builtin = @import("builtin");

pub const host = struct {
    pub extern "xnu" fn write(fd: u32, ptr: [*]const u8, len: usize) isize;
    pub extern "xnu" fn open(path: [*]const u8, len: usize, flags: u32, mode: u32) i32;
    pub extern "xnu" fn read(fd: i32, ptr: [*]u8, len: usize) isize;
    pub extern "xnu" fn lseek(fd: i32, off: i64, whence: i32) i64;
    pub extern "xnu" fn stat(path: [*]const u8, len: usize, out: [*]u8) i32;
    pub extern "xnu" fn fstat(fd: i32, out: [*]u8) i32;
    pub extern "xnu" fn close(fd: i32) i32;
    pub extern "xnu" fn clock() u64;
    pub extern "xnu" fn exit(code: u32) noreturn;
    pub extern "xnu" fn log(ptr: [*]const u8, len: usize) void;
    /// Non-blocking readiness check for a host fd: 1 = readable, 0 = not ready.
    pub extern "xnu" fn poll(fd: i32, timeout_ms: i32) i32;
    /// Terminal size packed as (cols & 0xffff) | ((rows & 0xffff) << 16).
    pub extern "xnu" fn termSize() u32;
};

/// Kernel symbols required by the real XNU C sources in vendor/build/xnu-c.o.
export fn xnu_wasm_panic(msg: [*:0]const u8, val: u64) noreturn {
    const len = std.mem.len(msg);
    host.log("xnu panic: ", 11);
    host.log(msg, len);
    host.log(" (val=", 6);
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{x}", .{val}) catch "?";
    host.log(s.ptr, s.len);
    host.log(")\n", 2);
    host.exit(1);
}

pub const RAM_BASE: u64 = 64 * 1024 * 1024;
pub const RAM_SIZE: u64 = if (builtin.cpu.arch == .wasm64) 1024 * 1024 * 1024 else 256 * 1024 * 1024;
pub const HEAP_SIZE: usize = 16 * 1024 * 1024;
pub const USER_BASE: u64 = 0x0001_0000_0000;
pub const USER_STACK: u64 = 0x0000_7fff_0000;
pub const USER_STACK_SIZE: u64 = 2 * 1024 * 1024;

var heap_bytes: [HEAP_SIZE]u8 align(4096) = undefined;
var phys: mmu.Allocator = undefined;
var m: mmu.Mmu = undefined;
var fba: std.heap.FixedBufferAllocator = undefined;
pub var heap: std.mem.Allocator = undefined;

extern fn OSKextParseVersionString(vers: [*:0]const u8) u64;
extern fn OSKextVersionGetString(version: u64, buffer: ?[*]u8, bufferLength: u32) c_int;

var osrelease_buf: [64]u8 = undefined;
/// Version string produced by real XNU `OSKextVersionGetString`.
/// The wasm32 fallback build (no XNU C objects) reports the literal version.
fn xnuOsrelease() []const u8 {
    if (builtin.cpu.arch == .wasm64) {
        const v = OSKextParseVersionString("27.3.1");
        const n = OSKextVersionGetString(v, &osrelease_buf, osrelease_buf.len);
        if (n <= 0) return "27.3.1";
        return osrelease_buf[0..@intCast(n)];
    }
    return "27.3.1";
}
var cpu: cpu_mod.Cpu = undefined;
var next_fd: i32 = 3;
var fds: [64]i32 = @splat(-1);
var anonymous: std.ArrayList(AnonMapping) = .empty;

/// Special host-fd values stored in `fds` slots.
const TTY_HOST_FD: i32 = -2; // /dev/tty, /dev/ttys000: reads host fd 0, writes host fd 1
const NULL_HOST_FD: i32 = -3; // placeholder (e.g. pipe ends): reads EOF, writes are discarded
var cwd_buf: [1024]u8 = undefined;
var cwd_len: usize = 1;
/// TSD base reported as TPIDRRO_EL0 by the clean-room kernel (one zeroed page).
const TSD_BASE: u64 = 0x0000_0000_8000_0000;
var tsd_base: u64 = 0;
var last_blocked: bool = false;

/// Reference counts for real host file descriptors shared by multiple guest
/// descriptors (after dup/dup2/fcntl(F_DUPFD)). The underlying host fd is
/// only closed when the last guest reference is closed.
const MAX_HOST_FD = 1024;
var host_fd_refs: [MAX_HOST_FD]u16 = @splat(0);

fn retainHostFd(h: i32) void {
    if (h >= 3 and h < MAX_HOST_FD) host_fd_refs[@intCast(h)] += 1;
}

fn releaseHostFd(h: i32) void {
    if (h >= 3) {
        if (h < MAX_HOST_FD) {
            if (host_fd_refs[@intCast(h)] > 0) {
                host_fd_refs[@intCast(h)] -= 1;
                if (host_fd_refs[@intCast(h)] == 0) _ = host.close(h);
            } else {
                _ = host.close(h);
            }
        } else {
            _ = host.close(h);
        }
    }
}

fn isValidHostFd(h: i32) bool {
    return h >= 0 or h == TTY_HOST_FD or h == NULL_HOST_FD;
}

fn hostFdForRead(h: i32) i32 {
    return if (h == TTY_HOST_FD) 0 else if (h == NULL_HOST_FD) -1 else h;
}

fn hostFdForWrite(h: i32) i32 {
    return if (h == TTY_HOST_FD) 1 else if (h == NULL_HOST_FD) -1 else h;
}

fn allocSpecialFd(h: i32) i32 {
    for (&fds, 0..) |*slot, i| {
        if (slot.* == -1) {
            slot.* = h;
            return @intCast(i);
        }
    }
    return -1;
}

const AnonMapping = struct {
    base: u64,
    len: u64,
    prot: u64,
};

fn protFlags(prot: u32) u64 {
    // vm_prot_t: VM_PROT_READ=1, WRITE=2, EXECUTE=4
    return (if ((prot & 1) != 0) mmu.pte_r else 0) |
        (if ((prot & 2) != 0) mmu.pte_w else 0) |
        (if ((prot & 4) != 0) mmu.pte_x else 0) | mmu.pte_u;
}

pub fn init() void {
    fba = std.heap.FixedBufferAllocator.init(&heap_bytes);
    heap = fba.allocator();
    phys = mmu.Allocator.init(heap, RAM_BASE, RAM_SIZE);
    m = mmu.Mmu.init(&phys);
    cpu = cpu_mod.Cpu.init(&m);
    fds = @splat(-1);
    fds[0] = 0;
    fds[1] = 1;
    fds[2] = 2;
    host_fd_refs = @splat(0);
    next_fd = 3;
    anonymous = .empty;
    // MAP_USER_VM_MIN..MAX = 0..2^48
    _ = mmu.page_size;
    if (phys.allocPages(1)) |pa| {
        if (m.mapPage(TSD_BASE, pa, mmu.pte_r | mmu.pte_w | mmu.pte_u)) |_| {
            tsd_base = TSD_BASE;
        } else |_| {}
    } else |_| {}
}

fn allocFd(host_fd: i32) i32 {
    for (&fds, 0..) |*slot, i| {
        if (slot.* == -1) {
            slot.* = host_fd;
            retainHostFd(host_fd);
            return @intCast(i);
        }
    }
    _ = host.close(host_fd);
    return -1;
}

fn cstrFromGuest(addr: u64, max: usize) ?[]const u8 {
    const p = m.hostPtr(addr, .read) catch return null;
    const slice: [*]const u8 = @ptrCast(p);
    for (0..max) |i| {
        if (slice[i] == 0) return slice[0..i];
    }
    return null;
}

fn copyGuestToHost(dst: [*]u8, guest_addr: u64, len: usize) usize {
    var done: usize = 0;
    while (done < len) {
        const off = guest_addr + done;
        const p = m.hostPtr(off, .read) catch break;
        dst[done] = p[0];
        done += 1;
    }
    return done;
}

fn copyHostToGuest(guest_addr: u64, src: [*]const u8, len: usize) usize {
    var done: usize = 0;
    while (done < len) {
        const p = m.hostPtr(guest_addr + done, .write) catch break;
        p[0] = src[done];
        done += 1;
    }
    return done;
}

fn writeGuest(guest_addr: u64, bytes: []const u8) !void {
    for (bytes, 0..) |b, i| {
        const p = try m.hostPtr(guest_addr + i, .write);
        p[0] = b;
    }
}

/// Darwin struct stat (XNU 12377, 64-bit ino_t), 144 bytes:
/// dev(i32)@0 mode(u16)@4 nlink(u16)@6 ino(u64)@8 uid(u32)@16 gid(u32)@20
/// rdev(i32)@24 atimespec@32 mtimespec@48 ctimespec@64 birthtimespec@80
/// size(i64)@96 blocks(i64)@104 blksize(i32)@112 flags@116 gen@120 lspare@124
/// qspare[2]@128..144
fn writeStat(guest_addr: u64, st: *const [152]u8) void {
    writeGuest(guest_addr, st) catch {};
}

fn hostStatToDarwin(out: *[152]u8, src: []const u8) void {
    // Host passes a packed 128-byte stat: dev(8) ino(8) mode(4) nlink(4)
    // uid(4) gid(4) rdev(8) size(8) atime(8) mtime(8) ctime(8) blksize(4)
    @memset(out, 0);
    const put64 = struct {
        fn f(buf: *[152]u8, off: usize, v: u64) void {
            for (0..8) |i| buf[off + i] = @truncate(v >> @intCast(8 * i));
        }
    }.f;
    const put32 = struct {
        fn f(buf: *[152]u8, off: usize, v: u32) void {
            for (0..4) |i| buf[off + i] = @truncate(v >> @intCast(8 * i));
        }
    }.f;
    const get64 = struct {
        fn f(buf: []const u8, off: usize) u64 {
            var v: u64 = 0;
            for (0..8) |i| v |= @as(u64, buf[off + i]) << @intCast(8 * i);
            return v;
        }
    }.f;
    const get32 = struct {
        fn f(buf: []const u8, off: usize) u32 {
            var v: u32 = 0;
            for (0..4) |i| v |= @as(u32, buf[off + i]) << @intCast(8 * i);
            return v;
        }
    }.f;
    if (src.len < 76) return;
    const mode: u16 = @truncate(get32(src, 16));
    const nlink: u16 = @truncate(get32(src, 20));
    put32(out, 0, get32(src, 0)); // st_dev (dev_t = i32)
    put32(out, 4, mode); // st_mode (u16 @4) + st_nlink (u16 @6)
    put32(out, 6, nlink);
    put64(out, 8, get64(src, 8)); // st_ino
    put32(out, 16, get32(src, 24)); // st_uid
    put32(out, 20, get32(src, 28)); // st_gid
    put32(out, 24, get32(src, 32)); // st_rdev
    put32(out, 28, 0);
    put64(out, 32, get64(src, 40)); // st_atimespec.tv_sec
    put64(out, 40, 0); // tv_nsec
    put64(out, 48, get64(src, 48)); // st_mtimespec.tv_sec
    put64(out, 56, 0);
    put64(out, 64, get64(src, 56)); // st_ctimespec.tv_sec
    put64(out, 72, 0);
    put64(out, 80, get64(src, 56)); // st_birthtimespec.tv_sec
    put64(out, 88, 0);
    put64(out, 96, get64(src, 64)); // st_size
    put64(out, 104, (get64(src, 64) + 511) / 512); // st_blocks
    put32(out, 112, 4096); // st_blksize
}

/// Hosts return negative Darwin errno values directly (e.g. -2 ENOENT,
/// -35 EAGAIN). Kept as a hook for any host-specific translation.
fn errnoToDarwin(e: i32) i32 {
    return e;
}

fn handleMachTrap(trap: i32) i64 {
    const a0 = cpu.x[0];
    const a1 = cpu.x[1];
    const a2 = cpu.x[2];
    const a3 = cpu.x[3];
    const a4 = cpu.x[4];
    const a5 = cpu.x[5];
    const page = mmu.page_size;
    const KERN_SUCCESS: i64 = 0;
    const KERN_FAILURE: i64 = 5;
    const vmAlloc = struct {
        fn run(len_in: u64, fixed_in: u64, prot: u64) ?u64 {
            const len = std.mem.alignForward(u64, len_in, mmu.page_size);
            if (len == 0) return 0;
            const base = if (fixed_in != 0) (fixed_in & ~(mmu.page_size - 1)) else blk: {
                var va: u64 = USER_BASE + 0x1000_0000;
                for (anonymous.items) |mp| {
                    if (va + len > mp.base and va < mp.base + mp.len) va = std.mem.alignForward(u64, mp.base + mp.len, mmu.page_size);
                }
                break :blk va;
            };
            var i: u64 = 0;
            while (i < len) : (i += mmu.page_size) {
                const pa = phys.allocPages(1) catch return null;
                m.mapPage(base + i, pa, protFlags(@truncate(prot))) catch return null;
            }
            if (fixed_in == 0) anonymous.append(heap, .{ .base = base, .len = len, .prot = protFlags(@truncate(prot)) }) catch {};
            return base;
        }
    };
    switch (trap) {
        -10, -15 => { // mach_vm_allocate_trap / mach_vm_map_trap
            const addr_ptr = a1;
            const requested: u64 = if (addr_ptr != 0) (readGuestU64(addr_ptr) catch 0) else 0;
            const len = if (trap == -10) a2 else a2;
            const prot = if (trap == -10) 3 else a5;
            var fixed = requested;
            if (trap == -10) {
                // flags in a3; VM_FLAGS_ANYWHERE not used to choose fixed
            } else {
                if ((a4 & 1) != 0) fixed = 0; // VM_FLAGS_ANYWHERE
            }
            const base = vmAlloc.run(len, fixed, prot) orelse return KERN_FAILURE;
            if (addr_ptr != 0) writeGuest(addr_ptr, &std.mem.toBytes(base)) catch {};
            return KERN_SUCCESS;
        },
        -12 => { // mach_vm_deallocate_trap
            const len = std.mem.alignForward(u64, a2, page);
            var p: u64 = 0;
            while (p < len) : (p += page) m.unmapPage((a1 & ~(page - 1)) + p);
            return KERN_SUCCESS;
        },
        -14 => { // mach_vm_protect_trap
            const len = std.mem.alignForward(u64, a2, page);
            const base = a1 & ~(page - 1);
            const flags = protFlags(@truncate(a4));
            var p: u64 = 0;
            while (p < len) : (p += page) _ = m.protectPage(base + p, flags);
            return KERN_SUCCESS;
        },
        -11 => { // mach_vm_purgable_control_trap
            if (a3 != 0) writeGuest(a3, &std.mem.toBytes(@as(i32, 0))) catch {};
            return KERN_SUCCESS;
        },
        -16 => { // mach_port_allocate_trap
            if (a2 != 0) writeGuest(a2, &std.mem.toBytes(@as(u32, 0x1000 + @as(u32, @truncate(a1))))) catch {};
            return KERN_SUCCESS;
        },
        -18, -19, -20, -21, -22, -23, -24, -25, -40, -41, -42, -43 => return KERN_SUCCESS,
        -26 => return 0x2000, // mach_reply_port
        -27 => return 0x103, // thread_self_trap
        -28 => return 0x101, // task_self_trap
        -29 => return 0x102, // host_self_trap
        -31, -47 => return KERN_FAILURE, // mach_msg_trap / mach_msg2_trap
        -33, -34, -35, -36, -37, -38, -39 => return KERN_SUCCESS, // semaphores
        -13, -44, -45, -46 => return KERN_SUCCESS,
        else => {
            host.log("xnu: unhandled mach trap ", 25);
            var buf: [96]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{d} pc={x} x0={x} x1={x} x2={x} x3={x}\n", .{ trap, cpu.pc, a0, a1, a2, a3 }) catch "";
            host.log(s.ptr, s.len);
            return KERN_FAILURE;
        },
    }
}

fn handleSyscall() bool {
    if ((cpu.x[16] >> 32) == 0xffff_ffff and cpu.x[16] != 0) {
        const trap: i32 = @bitCast(@as(u32, @truncate(cpu.x[16])));
        const kr = handleMachTrap(trap);
        cpu.x[0] = @bitCast(kr);
        return true;
    }
    const num: u32 = @truncate(if (cpu.x[16] != 0) cpu.x[16] else cpu.x[8]);
    const a0 = cpu.x[0];
    const a1 = cpu.x[1];
    const a2 = cpu.x[2];
    const a3 = cpu.x[3];
    const a4 = cpu.x[4];
    const a5 = cpu.x[5];
    var ret: i64 = -38; // ENOSYS
    var is_err = false;

    switch (num) {
        sys.exit => {
            host.exit(@truncate(a0));
        },
        sys.write => {
            const fd: u32 = @intCast(a0);
            if (fd < fds.len and isValidHostFd(fds[fd])) {
                const hfd = fds[fd];
                if (hfd == NULL_HOST_FD) {
                    ret = @intCast(a2);
                } else {
                    var buf: [4096]u8 = undefined;
                    var done: usize = 0;
                    const len: usize = @intCast(@min(a2, 1 << 24));
                    while (done < len) {
                        const chunk = @min(len - done, buf.len);
                        const got = copyGuestToHost(&buf, a1 + done, chunk);
                        if (got == 0) break;
                        const n = host.write(@intCast(hostFdForWrite(hfd)), &buf, got);
                        if (n < 0) {
                            ret = errnoToDarwin(@intCast(n));
                            is_err = true;
                            break;
                        }
                        done += @intCast(n);
                        if (n < got) break;
                    }
                    if (!is_err) ret = @intCast(done);
                }
            } else {
                ret = -9; // EBADF
                is_err = true;
            }
        },
        sys.read => {
            const fd: u32 = @intCast(a0);
            if (fd < fds.len and isValidHostFd(fds[fd])) {
                const hfd = fds[fd];
                if (hfd == NULL_HOST_FD) {
                    ret = 0;
                } else {
                    var buf: [4096]u8 = undefined;
                    var done: usize = 0;
                    const len: usize = @intCast(@min(a2, 1 << 24));
                    while (done < len) {
                        const chunk = @min(len - done, buf.len);
                        const n = host.read(hostFdForRead(hfd), &buf, chunk);
                        if (n == -35) {
                            // EAGAIN: no input available yet. Block the syscall by
                            // rewinding the PC so the host can run its event loop
                            // and retry when input arrives.
                            if (done == 0) return false;
                            break;
                        }
                        if (n < 0) {
                            ret = errnoToDarwin(@intCast(n));
                            is_err = true;
                            break;
                        }
                        if (n == 0) break;
                        const copied = copyHostToGuest(a1 + done, &buf, @intCast(n));
                        done += copied;
                        if (copied < n) break;
                        // Short read on a terminal: return what we have immediately.
                        if (hfd == TTY_HOST_FD or hfd == 0) break;
                    }
                    if (!is_err) ret = @intCast(done);
                }
            } else {
                ret = -9;
                is_err = true;
            }
        },
        sys.open => {
            if (cstrFromGuest(a0, 4096)) |path| {
                if (std.mem.eql(u8, path, "/dev/tty") or std.mem.eql(u8, path, "/dev/ttys000") or
                    std.mem.eql(u8, path, "/dev/tty0"))
                {
                    const gfd = allocSpecialFd(TTY_HOST_FD);
                    if (gfd >= 0) ret = gfd else {
                        ret = -24;
                        is_err = true;
                    }
                } else if (std.mem.eql(u8, path, "/dev/null")) {
                    const gfd = allocSpecialFd(NULL_HOST_FD);
                    if (gfd >= 0) ret = gfd else {
                        ret = -24;
                        is_err = true;
                    }
                } else {
                    const hfd = host.open(path.ptr, path.len, @truncate(a1), @truncate(a2));
                    if (hfd == -35) return false; // host is fetching asynchronously
                    if (hfd >= 0) {
                        const gfd = allocFd(hfd);
                        if (gfd >= 0) ret = gfd else {
                            ret = -24;
                            is_err = true;
                        }
                    } else {
                        ret = errnoToDarwin(hfd);
                        is_err = true;
                    }
                }
            } else {
                ret = -14; // EFAULT
                is_err = true;
            }
        },
        sys.sys_close => {
            const fd: u32 = @intCast(a0);
            if (fd < fds.len and isValidHostFd(fds[fd])) {
                releaseHostFd(fds[fd]);
                fds[fd] = -1;
                ret = 0;
            } else {
                ret = -9;
                is_err = true;
            }
        },
        sys.lseek => {
            const fd: u32 = @intCast(a0);
            if (fd < fds.len and isValidHostFd(fds[fd])) {
                const hfd = fds[fd];
                if (hfd <= 2 or hfd == TTY_HOST_FD or hfd == NULL_HOST_FD) {
                    ret = -29; // ESPIPE
                    is_err = true;
                } else {
                    ret = host.lseek(hfd, @bitCast(a1), @intCast(a2));
                    if (ret < 0) {
                        ret = errnoToDarwin(@intCast(ret));
                        is_err = true;
                    }
                }
            } else {
                ret = -9;
                is_err = true;
            }
        },
        sys.stat, sys.lstat => {
            if (cstrFromGuest(a0, 4096)) |path| {
                var raw: [128]u8 = undefined;
                const r = host.stat(path.ptr, path.len, &raw);
                if (r == -35) return false; // host is fetching asynchronously
                if (r == 0) {
                    var darwin: [152]u8 = undefined;
                    hostStatToDarwin(&darwin, &raw);
                    writeStat(a1, &darwin);
                    ret = 0;
                } else {
                    ret = errnoToDarwin(r);
                    is_err = true;
                }
            } else {
                ret = -14;
                is_err = true;
            }
        },
        sys.sys_fstat => {
            const fd: u32 = @intCast(a0);
            if (fd < fds.len and isValidHostFd(fds[fd])) {
                if (fds[fd] == TTY_HOST_FD or fds[fd] == NULL_HOST_FD) {
                    var darwin: [152]u8 = undefined;
                    @memset(&darwin, 0);
                    // character device / regular file
                    const mode: u16 = if (fds[fd] == TTY_HOST_FD) 0o20666 else 0o100666;
                    std.mem.writeInt(u16, darwin[4..6], mode, .little);
                    std.mem.writeInt(u16, darwin[6..8], 1, .little);
                    writeStat(a1, &darwin);
                    ret = 0;
                } else {
                    var raw: [128]u8 = undefined;
                    const r = host.fstat(fds[fd], &raw);
                    if (r == 0) {
                        var darwin: [152]u8 = undefined;
                        hostStatToDarwin(&darwin, &raw);
                        writeStat(a1, &darwin);
                        ret = 0;
                    } else {
                        ret = errnoToDarwin(r);
                        is_err = true;
                    }
                }
            } else {
                ret = -9;
                is_err = true;
            }
        },
        sys.getpid => ret = 1,
        sys.getppid => ret = 0,
        sys.getuid, sys.geteuid, sys.getgid, sys.getegid, sys.issetugid => ret = 0,
        sys.gettimeofday => {
            const ns = host.clock();
            const us: i64 = @intCast(ns / 1000);
            if (a0 != 0) {
                writeGuest(a0, &std.mem.toBytes(@as(i64, us))) catch {};
                writeGuest(a0 + 8, &std.mem.toBytes(@as(i64, 0))) catch {};
            }
            ret = 0;
        },
        sys.csrctl => {
            ret = ~@as(i64, 0); // all csr flags disabled
        },
        sys.proc_info => {
            ret = -1;
            is_err = true;
        },
        sys.sys_dup => {
            const fd: u32 = @intCast(a0);
            if (fd < fds.len and isValidHostFd(fds[fd])) {
                if (fds[fd] == TTY_HOST_FD or fds[fd] == NULL_HOST_FD) {
                    const gfd = allocSpecialFd(fds[fd]);
                    if (gfd >= 0) ret = gfd else {
                        ret = -24;
                        is_err = true;
                    }
                } else {
                    const gfd = allocFd(fds[fd]);
                    if (gfd >= 0) ret = gfd else {
                        ret = -24;
                        is_err = true;
                    }
                }
            } else {
                ret = -9;
                is_err = true;
            }
        },
        sys.sys_dup2 => {
            const from: u32 = @intCast(a0);
            const to: u32 = @intCast(a1);
            if (from < fds.len and isValidHostFd(fds[from]) and to < fds.len) {
                if (from != to) {
                    if (isValidHostFd(fds[to])) releaseHostFd(fds[to]);
                    fds[to] = fds[from];
                    retainHostFd(fds[to]);
                }
                ret = @intCast(to);
            } else {
                ret = -9;
                is_err = true;
            }
        },
        sys.sys_fcntl => {
            const fd: u32 = @intCast(a0);
            const cmd: u32 = @intCast(a1);
            if (fd >= fds.len or !isValidHostFd(fds[fd])) {
                ret = -9;
                is_err = true;
            } else switch (cmd) {
                0 => { // F_DUPFD: duplicate to lowest free fd >= arg
                    const minfd: u32 = @intCast(a2);
                    var gfd: i32 = -1;
                    var i: u32 = @min(minfd, fds.len);
                    while (i < fds.len) : (i += 1) {
                        if (fds[i] == -1) {
                            fds[i] = fds[fd];
                            retainHostFd(fds[i]);
                            gfd = @intCast(i);
                            break;
                        }
                    }
                    if (gfd >= 0) ret = gfd else {
                        ret = -24;
                        is_err = true;
                    }
                },
                1 => ret = 0, // F_GETFD
                2 => ret = 0, // F_SETFD
                3 => ret = 0x0002, // F_GETFL (O_RDWR)
                4 => ret = 0, // F_SETFL
                else => ret = 0,
            }
        },
        sys.ioctl => {
            const fd: u32 = @intCast(a0);
            const req: u32 = @intCast(a1);
            if (fd >= fds.len or !isValidHostFd(fds[fd])) {
                ret = -9;
                is_err = true;
            } else switch (req) {
                0x40087468, 0x80087467 => { // TIOCGWINSZ / TIOCSWINSZ
                    if (req == 0x40087468) {
                        const ts = host.termSize();
                        const cols: u16 = @truncate(ts & 0xffff);
                        const rows: u16 = @truncate((ts >> 16) & 0xffff);
                        if (a2 != 0) {
                            writeGuest(a2, &std.mem.toBytes(rows)) catch {};
                            writeGuest(a2 + 2, &std.mem.toBytes(cols)) catch {};
                            writeGuest(a2 + 4, &std.mem.toBytes(@as(u16, 0))) catch {};
                            writeGuest(a2 + 6, &std.mem.toBytes(@as(u16, 0))) catch {};
                        }
                    }
                    ret = 0;
                },
                0x40487413, 0x80487414, 0x80487415, 0x80487416 => { // TIOCGETA / TIOCSETA*
                    // struct termios (Darwin): c_iflag(8) c_oflag(8) c_cflag(8)
                    // c_lflag(8) c_cc[20] c_ispeed(8) c_ospeed(8)
                    if (req == 0x40487413 and a2 != 0) {
                        var tio: [72]u8 = @splat(0);
                        // c_iflag = ICRNL | IXON ; c_oflag = OPOST|ONLCR ; c_cflag = CS8|CREAD ; c_lflag = ISIG|ICANON|ECHO|ECHOE|ECHOK|IEXTEN
                        std.mem.writeInt(u64, tio[0..8], 0x0000_0300, .little);
                        std.mem.writeInt(u64, tio[8..16], 0x0000_0003, .little);
                        std.mem.writeInt(u64, tio[16..24], 0x0000_00b7, .little);
                        std.mem.writeInt(u64, tio[24..32], 0x0000_153f, .little);
                        // VMIN=16, VTIME=17 in c_cc
                        tio[32 + 16] = 1;
                        tio[32 + 17] = 0;
                        std.mem.writeInt(u64, tio[56..64], 9600, .little);
                        std.mem.writeInt(u64, tio[64..72], 9600, .little);
                        writeGuest(a2, &tio) catch {};
                    }
                    ret = 0;
                },
                0x40047477 => { // TIOCGPGRP
                    if (a2 != 0) writeGuest(a2, &std.mem.toBytes(@as(i32, 1))) catch {};
                    ret = 0;
                },
                0x80047476 => ret = 0, // TIOCSPGRP
                0x4004741a => { // TIOCGETD
                    if (a2 != 0) writeGuest(a2, &std.mem.toBytes(@as(i32, 0))) catch {};
                    ret = 0;
                },
                0x8004741b => ret = 0, // TIOCSETD
                0x4004667f => { // FIONREAD
                    if (a2 != 0) writeGuest(a2, &std.mem.toBytes(@as(i32, 0))) catch {};
                    ret = 0;
                },
                else => ret = 0,
            }
        },
        sys.statfs64 => {
            ret = -2;
            is_err = true;
        },
        sys.mmap => {
            const len = std.mem.alignForward(u64, a1, mmu.page_size);
            const prot: u32 = @truncate(a2);
            const flags: u32 = @truncate(a3);
            const MAP_ANON = 0x1000;
            const MAP_FIXED = 0x10;
            if ((flags & MAP_ANON) == 0) {
                ret = -38;
                is_err = true;
            } else {
                const base = if ((flags & MAP_FIXED) != 0 and a0 != 0)
                    (a0 & ~(mmu.page_size - 1))
                else blk: {
                    var va: u64 = USER_BASE + 0x1000_0000;
                    for (anonymous.items) |mp| {
                        if (va + len > mp.base and va < mp.base + mp.len) va = std.mem.alignForward(u64, mp.base + mp.len, mmu.page_size);
                    }
                    break :blk va;
                };
                var pa: u64 = 0;
                for (0..@as(usize, @intCast(len / mmu.page_size))) |i| {
                    pa = phys.allocPages(1) catch {
                        ret = -12;
                        is_err = true;
                        break;
                    };
                    m.mapPage(base + i * mmu.page_size, pa, protFlags(prot)) catch {
                        ret = -12;
                        is_err = true;
                        break;
                    };
                }
                if (!is_err) {
                    if ((flags & MAP_FIXED) == 0) anonymous.append(heap, .{ .base = base, .len = len, .prot = protFlags(prot) }) catch {};
                    ret = @bitCast(base);
                }
            }
        },
        sys.munmap => {
            const base = a0 & ~(mmu.page_size - 1);
            const len = std.mem.alignForward(u64, a1, mmu.page_size);
            var i: usize = 0;
            while (i < anonymous.items.len) {
                if (anonymous.items[i].base == base and anonymous.items[i].len == len) {
                    _ = anonymous.orderedRemove(i);
                    break;
                }
                i += 1;
            }
            for (0..@as(usize, @intCast(len / mmu.page_size))) |p| m.unmapPage(base + p * mmu.page_size);
            ret = 0;
        },
        sys.mprotect => {
            const len = std.mem.alignForward(u64, a1, mmu.page_size);
            const base = a0 & ~(mmu.page_size - 1);
            const flags = protFlags(@truncate(a2));
            var i: u64 = 0;
            while (i < len) : (i += mmu.page_size) {
                _ = m.protectPage(base + i, flags);
            }
            ret = 0;
        },
        sys.sysctl => {
            // name[] is an int array in guest memory; handle a few common OIDs.
            var name: [8]u32 = undefined;
            const nlen: usize = @min(a1, 8);
            for (0..nlen) |i| {
                name[i] = @truncate(readGuestU32(a0 + i * 4) catch 0);
            }
            const requested: usize = @intCast(a3);
            var reply: []const u8 = "";
            // kern.osrelease = (1, 2), kern.osversion = (1, 3), hw.machine = (6, 2)
            if (nlen >= 2 and name[0] == 1 and name[1] == 2) {
                reply = xnuOsrelease();
            } else if (nlen >= 2 and name[0] == 1 and name[1] == 3) {
                reply = "24C101";
            } else if (nlen >= 2 and name[0] == 6 and name[1] == 2) {
                reply = "iPhone18,1";
            } else if (nlen >= 2 and name[0] == 6 and name[1] == 26) {
                reply = "arm64e";
            }
            if (a3 != 0) {
                const oldlenp = a2;
                const avail = readGuestU64(oldlenp) catch 0;
                const need = reply.len + 1;
                writeGuest(oldlenp, &std.mem.toBytes(need)) catch {};
                if (a4 != 0 and avail >= need) {
                    writeGuest(a4, reply) catch {};
                    writeGuest(a4 + reply.len, &[_]u8{0}) catch {};
                    ret = 0;
                } else {
                    ret = -12; // ENOMEM
                    is_err = true;
                }
            } else {
                ret = 0;
            }
            _ = requested;
            _ = a5;
        },
        sys.getpgid, sys.getpgrp => ret = 1,
        sys.getrusage => {
            if (a1 != 0) {
                var ru: [144]u8 = @splat(0);
                writeGuest(a1, &ru) catch {};
            }
            ret = 0;
        },
        sys.pathconf => {
            // _PC_LINK_MAX=1, _PC_MAX_CANON=2, _PC_MAX_INPUT=3, _PC_NAME_MAX=4,
            // _PC_PATH_MAX=5, _PC_PIPE_BUF=6, _PC_CHOWN_RESTRICTED=7,
            // _PC_NO_TRUNC=8, _PC_VDISABLE=9
            ret = switch (a1) {
                4 => 255,
                5 => 1024,
                6 => 512,
                7, 8 => 1,
                else => 1024,
            };
        },
        sys.getrlimit => {
            // Darwin RLIMIT_*: 0 CPU, 1 FSIZE, 2 DATA, 3 STACK, 4 CORE, 5 RSS,
            // 6 MEMLOCK, 7 NPROC, 8 NOFILE
            const cur: u64 = switch (a0) {
                3 => 8 * 1024 * 1024,
                8 => 256,
                else => 1024 * 1024 * 1024,
            };
            const max: u64 = switch (a0) {
                8 => 1024,
                else => 1024 * 1024 * 1024,
            };
            if (a1 != 0) {
                writeGuest(a1, &std.mem.toBytes(cur)) catch {};
                writeGuest(a1 + 8, &std.mem.toBytes(max)) catch {};
            }
            ret = 0;
        },
        sys.setrlimit => ret = 0,
        sys.sigaction => {
            // Darwin struct sigaction: union __sigaction_u (8), sa_mask (4), sa_flags (4) = 16 bytes
            if (a2 != 0) {
                var old: [16]u8 = @splat(0);
                writeGuest(a2, &old) catch {};
            }
            ret = 0;
        },
        sys.sigprocmask => {
            if (a2 != 0) writeGuest(a2, &std.mem.toBytes(@as(u32, 0))) catch {};
            ret = 0;
        },
        sys.sigpending => {
            if (a0 != 0) writeGuest(a0, &std.mem.toBytes(@as(u32, 0))) catch {};
            ret = 0;
        },
        sys.sigaltstack => ret = 0,
        sys.kill => ret = 0,
        sys.pipe => {
            const rfd = allocSpecialFd(NULL_HOST_FD);
            const wfd = allocSpecialFd(NULL_HOST_FD);
            if (rfd >= 0 and wfd >= 0) {
                if (a0 != 0) {
                    writeGuest(a0, &std.mem.toBytes(@as(i32, rfd))) catch {};
                    writeGuest(a0 + 4, &std.mem.toBytes(@as(i32, wfd))) catch {};
                }
                ret = 0;
            } else {
                if (rfd >= 0) fds[@intCast(rfd)] = -1;
                if (wfd >= 0) fds[@intCast(wfd)] = -1;
                ret = -24;
                is_err = true;
            }
        },
        sys.select => {
            const nfds: u32 = @intCast(a0);
            var count: i32 = 0;
            if (a1 != 0) {
                var fd: u32 = 0;
                while (fd < nfds and fd < fds.len) : (fd += 1) {
                    const word_idx = fd / 32;
                    const bit: u32 = @as(u32, 1) << @intCast(fd % 32);
                    const word = readGuestU32(a1 + @as(u64, word_idx) * 4) catch 0;
                    if ((word & bit) == 0) continue;
                    if (!isValidHostFd(fds[fd])) continue;
                    var ready: i32 = 1;
                    const hfd = fds[fd];
                    if (hfd == TTY_HOST_FD or hfd == 0) {
                        ready = host.poll(if (hfd == TTY_HOST_FD) 0 else hfd, 0);
                    }
                    if (ready > 0) count += 1 else {
                        // clear the bit
                        writeGuest(a1 + @as(u64, word_idx) * 4, &std.mem.toBytes(word & ~bit)) catch {};
                    }
                }
            }
            const timeout_ptr = a4;
            if (count == 0 and timeout_ptr != 0) {
                const sec = readGuestU64(timeout_ptr) catch 0;
                const usec = readGuestU64(timeout_ptr + 8) catch 0;
                if (sec == 0 and usec == 0) {
                    ret = 0;
                } else {
                    // Wait for input cooperatively.
                    if (host.poll(0, 0) > 0) {
                        // mark fd 0 readable if selected
                        ret = 0;
                    } else return false;
                }
            } else if (count == 0) {
                if (host.poll(0, 0) <= 0) return false;
                ret = 0;
            } else {
                ret = count;
            }
        },
        sys.poll => {
            const nfds: usize = @intCast(@min(a1, 256));
            var count: i32 = 0;
            var need_wait = false;
            for (0..nfds) |i| {
                const entry = a0 + i * 8;
                const fd = readGuestU32(entry) catch 0;
                const events = readGuestU32(entry + 4) catch 0;
                var revents: u16 = 0;
                if (isValidHostFd(fds[fd])) {
                    const hfd = fds[fd];
                    var ready: i32 = 1;
                    if (hfd == TTY_HOST_FD or hfd == 0) {
                        ready = host.poll(if (hfd == TTY_HOST_FD) 0 else hfd, 0);
                    }
                    if (ready > 0) {
                        revents = @truncate(events & 0xffff);
                        if (revents == 0) revents = 1;
                        count += 1;
                    } else {
                        need_wait = true;
                    }
                } else {
                    revents = @truncate(events & 0xffff);
                    count += 1;
                }
                const rev32: u32 = revents;
                writeGuest(entry + 6, &std.mem.toBytes(@as(u16, @truncate(rev32)))) catch {};
            }
            const timeout: i32 = @bitCast(@as(u32, @truncate(a2)));
            if (count == 0) {
                if (timeout == 0) {
                    ret = 0;
                } else if (need_wait or timeout < 0) {
                    return false;
                } else {
                    ret = 0;
                }
            } else {
                ret = count;
            }
        },
        sys.access => {
            if (cstrFromGuest(a0, 4096)) |path| {
                var raw: [128]u8 = undefined;
                const r = host.stat(path.ptr, path.len, &raw);
                if (r == -35) return false;
                if (r == 0) ret = 0 else {
                    ret = -2;
                    is_err = true;
                }
            } else {
                ret = -14;
                is_err = true;
            }
        },
        sys.sys_chdir => {
            if (cstrFromGuest(a0, 4096)) |path| {
                const n = @min(path.len, cwd_buf.len);
                @memcpy(cwd_buf[0..n], path[0..n]);
                cwd_len = n;
                ret = 0;
            } else {
                ret = -14;
                is_err = true;
            }
        },
        sys.readlink => {
            if (cstrFromGuest(a0, 4096)) |path| {
                const n = @min(path.len, @as(usize, @intCast(a2)));
                writeGuest(a1, path[0..n]) catch {};
                ret = @intCast(n);
            } else {
                ret = -14;
                is_err = true;
            }
        },
        sys.umask => ret = 0o22,
        sys.getgroups => ret = 0,
        sys.setpgid => ret = 0,
        sys.getitimer => {
            if (a1 != 0) {
                var it: [32]u8 = @splat(0);
                writeGuest(a1, &it) catch {};
            }
            ret = 0;
        },
        sys.setitimer => ret = 0,
        sys.recvmsg => {
            ret = -35; // EAGAIN
            is_err = true;
        },
        else => {
            host.log("xnu: unhandled syscall ", 23);
            var buf: [128]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{d} pc={x} x0={x} x8={x} x16={x}\n", .{ num, cpu.pc, cpu.x[0], cpu.x[8], cpu.x[16] }) catch "";
            host.log(s.ptr, s.len);
            ret = -38;
            is_err = true;
        },
    }

    // Darwin syscall return: success in x0 with C=0; error as positive errno with C=1.
    if (is_err) {
        cpu.x[0] = @intCast(-ret);
        cpu.nzcv |= 1 << 29;
    } else {
        cpu.x[0] = @bitCast(ret);
        cpu.nzcv &= ~@as(u32, 1 << 29);
    }
    return true;
}

fn readGuestU32(addr: u64) !u32 {
    var v: u32 = 0;
    for (0..4) |i| {
        const p = try m.hostPtr(addr + i, .read);
        v |= @as(u32, p[0]) << @intCast(8 * i);
    }
    return v;
}
fn readGuestU64(addr: u64) !u64 {
    var v: u64 = 0;
    for (0..8) |i| {
        const p = try m.hostPtr(addr + i, .read);
        v |= @as(u64, p[0]) << @intCast(8 * i);
    }
    return v;
}

fn handleFault() bool {
    const f = cpu.ev_fault;
    const page = f.addr & ~(mmu.page_size - 1);
    // Anonymous zero-fill pages
    for (anonymous.items) |mp| {
        if (page >= mp.base and page < mp.base + mp.len) {
            const pa = phys.allocPages(1) catch return false;
            m.mapPage(page, pa, mp.prot) catch return false;
            return true;
        }
    }
    if (page >= USER_STACK and page < USER_STACK + USER_STACK_SIZE) {
        const pa = phys.allocPages(1) catch return false;
        m.mapPage(page, pa, mmu.pte_r | mmu.pte_w | mmu.pte_u) catch return false;
        return true;
    }
    return false;
}

/// Load a Mach-O 64-bit arm64 image into the guest address space.
/// Returns the entry PC (0 on failure).
pub fn loadMachO(data: []const u8, bias: u64) !u64 {
    if (data.len < 32) return error.InvalidMachO;
    const magic = std.mem.readInt(u32, data[0..4], .little);
    if (magic != 0xfeed_facf) return error.InvalidMachO;
    const cputype = std.mem.readInt(u32, data[4..8], .little);
    if (cputype != 0x0100_000c) return error.WrongArch; // CPU_TYPE_ARM64
    const ncmds = std.mem.readInt(u32, data[16..20], .little);
    const sizeofcmds = std.mem.readInt(u32, data[20..24], .little);
    if (32 + sizeofcmds > data.len) return error.InvalidMachO;

    var off: usize = 32;
    var entry: u64 = 0;
    var entry_off: u64 = 0;
    for (0..ncmds) |_| {
        if (off + 8 > data.len) return error.InvalidMachO;
        const cmd = std.mem.readInt(u32, data[off..][0..4], .little);
        const cmdsize = std.mem.readInt(u32, data[off + 4 ..][0..4], .little);
        if (cmdsize < 8 or off + cmdsize > data.len) return error.InvalidMachO;
        const c = data[off..][0..cmdsize];
        switch (cmd) {
            0x19 => { // LC_SEGMENT_64
                const segname = c[8..24];
                const vmaddr = std.mem.readInt(u64, c[24..32], .little);
                const vmsize = std.mem.readInt(u64, c[32..40], .little);
                const fileoff = std.mem.readInt(u64, c[40..48], .little);
                const filesize = std.mem.readInt(u64, c[48..56], .little);
                const maxprot = std.mem.readInt(u32, c[56..60], .little);
                const initprot = std.mem.readInt(u32, c[60..64], .little);
                if (initprot == 0 or std.mem.eql(u8, segname[0..8], "__PAGEZERO")) {
                    off += cmdsize;
                    continue;
                }
                const va = vmaddr +% bias;
                const flags = protFlags(initprot);
                var done: u64 = 0;
                while (done < vmsize) : (done += mmu.page_size) {
                    const pa = phys.allocPages(1) catch return error.OutOfMemory;
                    m.mapPage(va + done, pa, flags) catch return error.OutOfMemory;
                    const file_left = if (done < filesize) filesize - done else 0;
                    const n = @min(mmu.page_size, file_left);
                    if (n > 0) {
                        const src_off: usize = @intCast(fileoff + done);
                        if (src_off + n > data.len) return error.InvalidMachO;
                        const p = @as([*]u8, @ptrFromInt(@as(usize, @intCast(pa))));
                        @memcpy(p[0..n], data[src_off .. src_off + n]);
                    }
                }
                _ = maxprot;
            },
            0x8000_0028 => { // LC_MAIN
                entry_off = std.mem.readInt(u64, c[8..16], .little);
            },
            0x5 => { // LC_UNIXTHREAD
                // arm_thread_state64 begins after 8-byte header + 4-byte flavor + 4-byte count
                if (c.len >= 8 + 8 + 34 * 8) {
                    const state = c[16..];
                    for (0..29) |i| {
                        cpu.x[i] = std.mem.readInt(u64, state[i * 8 ..][0..8], .little);
                    }
                    const sp_off = 31 * 8;
                    const pc_off = 32 * 8;
                    const loaded_sp = std.mem.readInt(u64, state[sp_off..][0..8], .little) +% bias;
                    cpu.sp = if (loaded_sp == 0) USER_STACK + USER_STACK_SIZE - 16 else loaded_sp;
                    cpu.pc = std.mem.readInt(u64, state[pc_off..][0..8], .little) +% bias;
                }
            },
            else => {},
        }
        off += cmdsize;
    }
    if (entry_off != 0) {
        entry = USER_BASE +% entry_off;
        cpu.pc = entry;
    }
    if (entry_off != 0 or cpu.pc != 0) {
        // Darwin process initial stack: argc, argv[], NULL, envp[] (NULL).
        const stack_page = (USER_STACK + USER_STACK_SIZE - 4096) & ~(mmu.page_size - 1);
        m.mapPage(stack_page, phys.allocPages(1) catch return error.OutOfMemory, mmu.pte_r | mmu.pte_w | mmu.pte_u) catch return error.OutOfMemory;
        const sp = USER_STACK + USER_STACK_SIZE - 128;
        const argv0 = sp + 64;
        const argv = sp + 16;
        const envp = sp + 48;
        writeGuest(argv0, "/bin/zsh") catch {};
        writeGuest(argv + 0, &std.mem.toBytes(argv0)) catch {};
        writeGuest(argv + 8, &std.mem.toBytes(@as(u64, 0))) catch {};
        writeGuest(envp, &std.mem.toBytes(@as(u64, 0))) catch {};
        writeGuest(sp, &std.mem.toBytes(@as(u64, 1))) catch {};
        cpu.sp = sp;
        cpu.x[0] = 1; // argc
        cpu.x[1] = argv;
        cpu.x[2] = envp;
    } else {
        return error.NoEntryPoint;
    }
    return cpu.pc;
}

export fn xnu_init() void {
    init();
}

export fn xnu_load_guest(ptr: [*]const u8, len: usize, bias: usize) i32 {
    const data = ptr[0..len];
    _ = loadMachO(data, @intCast(bias)) catch |e| {
        host.log("xnu: Mach-O load failed: ", 23);
        const name = @errorName(e);
        host.log(name.ptr, name.len);
        host.log("\n", 1);
        return -1;
    };
    return 0;
}

/// Load a guest Mach-O by asking the host to open and read `path`
/// (used by hosts that cannot copy the image into this module's memory).
export fn xnu_load_guest_path(path: [*]const u8, path_len: usize) i32 {
    const hfd = host.open(path, path_len, 0, 0);
    if (hfd < 0) return -2;
    const image = heap.alloc(u8, 64 * 1024 * 1024) catch {
        _ = host.close(hfd);
        return -12;
    };
    var total: usize = 0;
    while (total < image.len) {
        const n = host.read(hfd, image.ptr + total, image.len - total);
        if (n < 0) {
            _ = host.close(hfd);
            return -5;
        }
        if (n == 0) break;
        total += @intCast(n);
    }
    _ = host.close(hfd);
    if (total == 0) return -22;
    _ = loadMachO(image[0..total], 0) catch return -1;
    return 0;
}

export fn xnu_run(budget: usize) u32 {
    last_blocked = false;
    var remaining: u64 = @intCast(budget);
    while (remaining > 0) {
        const ev = cpu.run(remaining);
        remaining = cpu.budget;
        switch (ev) {
            .syscall => {
                if (!handleSyscall()) {
                    // Blocking syscall: rewind to the SVC and yield to the host
                    // so it can run its event loop and retry once input arrives.
                    cpu.pc -= 4;
                    last_blocked = true;
                    return @backingInt(cpu_mod.Event.budget);
                }
                continue;
            },
            .fault => {
                if (!handleFault()) {
                    host.log("xnu: unhandled page fault ", 27);
                    var buf: [128]u8 = undefined;
                    const s = std.fmt.bufPrint(&buf, "{x} ({d}) insn={x} pc={x}\n", .{ cpu.ev_fault.addr, @backingInt(cpu.ev_fault.access), cpu.ev_insn, cpu.pc }) catch "";
                    host.log(s.ptr, s.len);
                    return @backingInt(cpu_mod.Event.fault);
                }
                continue;
            },
            .illegal => {
                const w = cpu.ev_insn;
                const rt: u5 = @truncate(w & 0x1f);
                switch (w & ~@as(u32, 0x1f)) {
                    0xd53bd060 => { // mrs xt, tpidrro_el0
                        cpu.setR(rt, tsd_base);
                        cpu.pc += 4;
                        continue;
                    },
                    0xd53be000 => { // mrs xt, cntfrq_el0
                        cpu.setR(rt, 1_000_000_000);
                        cpu.pc += 4;
                        continue;
                    },
                    0xd53be020, 0xd53be040, 0xd53be0a0, 0xd53be0c0 => { // counters
                        cpu.setR(rt, host.clock());
                        cpu.pc += 4;
                        continue;
                    },
                    else => {},
                }
                host.log("xnu: illegal instruction ", 26);
                var buf: [64]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "{x} at {x}\n", .{ cpu.ev_insn, cpu.pc }) catch "";
                host.log(s.ptr, s.len);
                return @backingInt(ev);
            },
            .breakpoint, .budget, .ok => return @backingInt(ev),
        }
    }
    return @backingInt(cpu_mod.Event.budget);
}

export fn xnu_is_blocked() u32 {
    return if (last_blocked) 1 else 0;
}

export fn xnu_get_pc() u64 {
    return cpu.pc;
}
export fn xnu_get_x0() u64 {
    return cpu.x[0];
}
export fn xnu_get_sp() u64 {
    return cpu.sp;
}
export fn xnu_debug_u64(va: u64) u64 {
    return m.lookup(va & ~(mmu.page_size - 1)) orelse 0;
}
export fn xnu_debug_x(n: u32) u64 {
    return cpu.r(@truncate(n));
}
export fn xnu_debug_read(va: u64) u8 {
    const p = m.hostPtr(va, .read) catch return 0;
    return p[0];
}
