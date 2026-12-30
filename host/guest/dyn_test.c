// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! First mini-dyld smoke test: load dylibs extracted from the dyld shared
//! cache (mapped at their cache VM addresses), resolve symbols through their
//! export tries / re-exports, and call into real libSystem code from our
//! static guest.

#include "libsystem.h"

int printf(const char *fmt, ...);
void exit(int code);
void _exit(int code);

// Darwin mmap via raw syscall (SYS_mmap = 197)
#define PROT_RWX 7
#define MAP_PRIVATE 0x2
#define MAP_FIXED 0x10
#define MAP_ANON 0x1000

// The extracted dylibs are slid by this amount when exported (away from the
// shared-region range 0x180000000..0x300000000 that XNU reserves in every task).
#define DSC_SLIDE 0x180000000ULL

#define LC_SEGMENT_64 0x19
#define LC_ID_DYLIB 0x0d
#define LC_LOAD_DYLIB 0x0c
#define LC_LAZY_LOAD_DYLIB 0x20
#define LC_LOAD_WEAK_DYLIB 0x80000018
#define LC_REEXPORT_DYLIB 0x8000001f
#define LC_LOAD_UPWARD_DYLIB 0x80000023
#define LC_DYLD_EXPORTS_TRIE 0x80000033

#define EXPORT_SYMBOL_FLAGS_KIND_MASK 0x03
#define EXPORT_SYMBOL_FLAGS_KIND_ABSOLUTE 0x02
#define EXPORT_SYMBOL_FLAGS_REEXPORT 0x08
#define EXPORT_SYMBOL_FLAGS_STUB_AND_RESOLVER 0x10

typedef unsigned char u8;
typedef unsigned int u32;
typedef unsigned long long u64;

typedef struct {
    u32 magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, reserved;
} MachHeader64;

typedef struct {
    u32 cmd, cmdsize;
    char segname[16];
    u64 vmaddr, vmsize, fileoff, filesize;
    u32 maxprot, initprot, nsects, flags;
} SegCmd64;
#ifndef LC_SEGMENT_64
#define LC_SEGMENT_64 0x19
#endif

typedef struct {
    u32 cmd, cmdsize, dataoff, datasize;
} LinkEditDataCmd;

typedef struct {
    char *name;
    u64 addr;
    u32 flags;
    u32 ordinal;
    char *import_name;
} Export;

typedef struct {
    char *path;
    u32 cmd;
} Dep;

typedef struct Dylib {
    const char *path;
    char *id;
    u64 base;
    Export *exports;
    int nexports, expcap;
    Dep *deps;
    int ndeps;
    int state; // 0 unloaded, 1 loading, -1 missing, 2 loaded
    u64 text_base;
} Dylib;

#define MAX_LIBS 256
static Dylib libs[MAX_LIBS];
static int nlibs;

// page-range coverage so dylibs sharing 4K/16K pages don't unmap each other
typedef struct { u64 start, end; } Range;
static Range mapped[256];
static int nmapped;

static void *xstrdup(const char *s) {
    size_t n = strlen(s) + 1;
    char *p = malloc(n);
    if (p) memcpy(p, s, n);
    return p;
}

static u8 *read_file(const char *path, size_t *out_len) {
    int fd = open(path, 0);
    if (fd < 0) return 0;
    size_t cap = 1 << 20, len = 0;
    u8 *buf = malloc(cap);
    if (!buf) { close(fd); return 0; }
    for (;;) {
        if (len == cap) {
            cap *= 2;
            u8 *nb = malloc(cap);
            if (!nb) break;
            memcpy(nb, buf, len);
            free(buf);
            buf = nb;
        }
        int n = read(fd, buf + len, cap - len);
        if (n <= 0) break;
        len += (size_t)n;
    }
    close(fd);
    *out_len = len;
    return buf;
}

static int range_add(u64 a, u64 b) {
    // merge/cut: called with page-aligned [a,b) after ensuring it's unmapped
    int i = 0;
    for (; i < nmapped; i++) if (mapped[i].start > a) break;
    if (nmapped >= (int)(sizeof(mapped)/sizeof(mapped[0]))) return -1;
    for (int j = nmapped; j > i; j--) mapped[j] = mapped[j-1];
    nmapped++;
    mapped[i].start = a;
    mapped[i].end = b;
    // merge neighbors
    for (int j = 0; j + 1 < nmapped; ) {
        if (mapped[j].end >= mapped[j+1].start) {
            if (mapped[j+1].end > mapped[j].end) mapped[j].end = mapped[j+1].end;
            for (int k = j + 1; k + 1 < nmapped; k++) mapped[k] = mapped[k+1];
            nmapped--;
        } else j++;
    }
    return 0;
}

static int map_one(u64 start, u64 end) {
    long r = SYS(SYS_mmap, start, end - start, 3 /* PROT_READ|PROT_WRITE */,
                 MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
    if (r < 0) {
        printf("dyn: mmap %llx-%llx failed errno=%d\n",
               (u64)start, (u64)end, errno);
        return -1;
    }
    if ((u64)r != start) {
        printf("dyn: mmap returned %llx want %llx\n", (u64)r, (u64)start);
        return -1;
    }
    return range_add(start, end);
}

static int map_range(u64 start, u64 end) {
    // mmap each page range not already covered by an earlier dylib
    Range snap[256];
    int n = nmapped;
    for (int i = 0; i < n; i++) snap[i] = mapped[i];
    u64 cur = start;
    for (int i = 0; i < n && cur < end; i++) {
        if (snap[i].end <= cur) continue;
        if (snap[i].start >= end) break;
        if (cur < snap[i].start) {
            u64 ge = snap[i].start < end ? snap[i].start : end;
            if (map_one(cur, ge) != 0) return -1;
            cur = ge;
        }
        if (snap[i].end > cur) cur = snap[i].end;
    }
    if (cur < end) {
        if (map_one(cur, end) != 0) return -1;
    }
    return 0;
}

static u64 uleb(const u8 **pp, const u8 *end) {
    const u8 *p = *pp;
    u64 v = 0; int shift = 0;
    while (p < end) {
        u8 b = *p++;
        v |= (u64)(b & 0x7f) << shift;
        if (!(b & 0x80)) break;
        shift += 7;
        if (shift > 63) break;
    }
    *pp = p;
    return v;
}

static int add_export(Dylib *d, const char *name, u64 addr, u32 flags, u32 ordinal, const char *import_name) {
    if (d->nexports == d->expcap) {
        int nc = d->expcap ? d->expcap * 2 : 64;
        Export *ne = malloc(sizeof(Export) * (size_t)nc);
        if (!ne) return -1;
        if (d->exports) {
            memcpy(ne, d->exports, sizeof(Export) * (size_t)d->nexports);
            free(d->exports);
        }
        d->exports = ne; d->expcap = nc;
    }
    Export *e = &d->exports[d->nexports++];
    e->name = xstrdup(name);
    e->addr = addr; e->flags = flags; e->ordinal = ordinal;
    e->import_name = import_name ? xstrdup(import_name) : 0;
    return 0;
}

static void parse_trie_node(Dylib *d, const u8 *trie, size_t tsize, size_t off,
                            char *prefix, int plen) {
    if (off >= tsize || plen > 400) return;
    const u8 *p = trie + off;
    const u8 *end = trie + tsize;
    u64 tsize_here = uleb(&p, end);
    const u8 *term = p + tsize_here;
    if (term > end) return;
    if (tsize_here) {
        const u8 *q = p;
        u64 flags = uleb(&q, term);
        if (flags & EXPORT_SYMBOL_FLAGS_REEXPORT) {
            u64 ord = uleb(&q, term);
            const char *imp = (const char *)q;
            if (q < term && !*imp) imp = 0;
            add_export(d, prefix, 0, (u32)flags, (u32)ord, imp);
        } else if (flags & EXPORT_SYMBOL_FLAGS_STUB_AND_RESOLVER) {
            u64 addr = uleb(&q, term);
            (void)uleb(&q, term);
            add_export(d, prefix, addr, (u32)flags, 0, 0);
        } else {
            u64 addr = uleb(&q, term);
            add_export(d, prefix, addr, (u32)flags, 0, 0);
        }
    }
    p = term;
    if (p >= end) return;
    u8 nchild = *p++;
    for (int i = 0; i < nchild && p < end; i++) {
        const char *edge = (const char *)p;
        size_t elen = strlen(edge);
        p += elen + 1;
        u64 child = uleb(&p, end);
        if (plen + (int)elen < 512) {
            memcpy(prefix + plen, edge, elen + 1);
            parse_trie_node(d, trie, tsize, (size_t)child, prefix, plen + (int)elen);
        }
    }
}

static Dylib *find_lib(const char *path) {
    for (int i = 0; i < nlibs; i++)
        if (!strcmp(libs[i].path, path)) return &libs[i];
    return 0;
}

static Dylib *add_lib(const char *path) {
    Dylib *d = find_lib(path);
    if (d) return d;
    if (nlibs >= MAX_LIBS) return 0;
    d = &libs[nlibs++];
    memset(d, 0, sizeof(*d));
    d->path = xstrdup(path);
    return d;
}

static int load_file(Dylib *d);

static void parse_macho(Dylib *d, u8 *buf, size_t len) {
    MachHeader64 *mh = (MachHeader64 *)buf;
    if (mh->magic != 0xfeedfacf) {
        printf("dyn: %s bad magic %x\n", d->path, mh->magic);
        return;
    }
    u8 *p = buf + sizeof(MachHeader64);
    u8 *lend = p + mh->sizeofcmds;
    for (u32 i = 0; i < mh->ncmds && p + 8 <= lend; i++) {
        u32 cmd = *(u32 *)p, size = *(u32 *)(p + 4);
        if (size < 8 || p + size > lend) break;
        if (cmd == LC_SEGMENT_64) {
            SegCmd64 *sc = (SegCmd64 *)p;
            const char *name = sc->segname;
            if (!strcmp(name, "__TEXT") && !d->base) {
                d->base = sc->vmaddr + DSC_SLIDE;
                d->text_base = sc->vmaddr + DSC_SLIDE;
            }
            if (strcmp(name, "__PAGEZERO") && strcmp(name, "__LINKEDIT") && sc->vmsize &&
                sc->vmsize <= (16ULL << 20)) {
                u64 vma = sc->vmaddr + DSC_SLIDE;
                u64 start = vma & ~0xfffULL;
                u64 end = (vma + sc->vmsize + 0xfffULL) & ~0xfffULL;
                if (map_range(start, end) != 0) { d->state = -1; return; }
                if (sc->filesize && sc->fileoff + sc->filesize <= len) {
                    memcpy((void *)vma, buf + sc->fileoff, (size_t)sc->filesize);
                }
                u64 zs = vma + sc->filesize;
                u64 ze = vma + sc->vmsize;
                if (ze > zs) memset((void *)zs, 0, (size_t)(ze - zs));
                int prot = (int)(sc->initprot & 7);
                if (prot == 0) prot = 3;
                long mr = SYS(SYS_mprotect, start, end - start, prot);
                if (mr < 0) {
                    printf("dyn: mprotect %llx-%llx prot=%d failed errno=%d\n",
                           (u64)start, (u64)end, prot, errno);
                    d->state = -1;
                    return;
                }
            }
        } else if (cmd == LC_ID_DYLIB) {
            u32 no = *(u32 *)(p + 8);
            d->id = xstrdup((char *)(p + no));
        } else if (cmd == LC_LOAD_DYLIB || cmd == LC_LAZY_LOAD_DYLIB ||
                   cmd == LC_LOAD_WEAK_DYLIB || cmd == LC_REEXPORT_DYLIB ||
                   cmd == LC_LOAD_UPWARD_DYLIB) {
            u32 no = *(u32 *)(p + 8);
            const char *depname = (char *)(p + no);
            Dep *nd = malloc(sizeof(Dep) * (size_t)(d->ndeps + 1));
            if (nd) {
                if (d->deps) { memcpy(nd, d->deps, sizeof(Dep) * (size_t)d->ndeps); free(d->deps); }
                d->deps = nd;
                d->deps[d->ndeps].path = xstrdup(depname);
                d->deps[d->ndeps].cmd = cmd;
                d->ndeps++;
            }
        } else if (cmd == LC_DYLD_EXPORTS_TRIE) {
            LinkEditDataCmd *lc = (LinkEditDataCmd *)p;
            if (lc->dataoff + lc->datasize <= len && lc->datasize) {
                char prefix[512];
                prefix[0] = 0;
                parse_trie_node(d, buf + lc->dataoff, lc->datasize, 0, prefix, 0);
            }
        }
        p += size;
    }
}

static int load_file(Dylib *d) {
    if (d->state == 2) return 1;
    if (d->state < 0) return 0;
    if (d->state == 1) return 0;
    d->state = 1;
    printf("dyn: loading %s\n", d->path);
    size_t len = 0;
    u8 *buf = read_file(d->path, &len);
    if (!buf || !len) { d->state = -1; return 0; }
    parse_macho(d, buf, len);
    free(buf);
    if (d->state == -1) return 0;
    d->state = 2;
    printf("dyn: %s base=%llx exports=%d deps=%d\n",
           d->path, (u64)d->base, d->nexports, d->ndeps);
    // Eagerly map dependencies: code in this image may address GOT slots or
    // data living in another cache image's segments (shared GOT chunks).
    for (int i = 0; i < d->ndeps; i++) {
        Dylib *dep = add_lib(d->deps[i].path);
        if (dep && dep->state == 0) load_file(dep);
    }
    return 1;
}

static u64 resolve(Dylib *d, const char *name, int depth);

static u64 resolve_dep(Dylib *d, u32 ord, const char *name, int depth) {
    if (ord == 0) return 0;
    if (ord > (u32)d->ndeps) return 0;
    Dylib *dep = add_lib(d->deps[ord - 1].path);
    if (!dep) return 0;
    return resolve(dep, name, depth + 1);
}

static u64 resolve(Dylib *d, const char *name, int depth) {
    if (!d || depth > 24) return 0;
    if (!load_file(d)) return 0;
    for (int i = 0; i < d->nexports; i++) {
        Export *e = &d->exports[i];
        if (strcmp(e->name, name)) continue;
        if (e->flags & EXPORT_SYMBOL_FLAGS_REEXPORT) {
            const char *in = (e->import_name && e->import_name[0]) ? e->import_name : name;
            return resolve_dep(d, e->ordinal, in, depth);
        }
        if ((e->flags & EXPORT_SYMBOL_FLAGS_KIND_MASK) == EXPORT_SYMBOL_FLAGS_KIND_ABSOLUTE)
            return e->addr;
        return d->base + e->addr;
    }
    // LC_REEXPORT_DYLIB means all symbols of that dylib are re-exported.
    for (int i = 0; i < d->ndeps; i++) {
        if (d->deps[i].cmd != LC_REEXPORT_DYLIB) continue;
        Dylib *dep = add_lib(d->deps[i].path);
        if (!dep || !load_file(dep)) continue;
        u64 r = resolve(dep, name, depth + 1);
        if (r) return r;
    }
    return 0;
}

static u64 resolve_in_path(const char *path, const char *name) {
    Dylib *d = add_lib(path);
    if (!d) return 0;
    return resolve(d, name, 0);
}

// Map a page blob emitted by xnu-dsc-helper (gotpages.bin: coalesced GOT
// chunks; stubs.bin: shared __TEXT_STUBS code) at its slid cache address.
// Layout: magic u32, page count u32, then {va u64, 4096 bytes} repeated.
static void load_pages(const char *path, u32 magic, int prot) {
    size_t len = 0;
    u8 *buf = read_file(path, &len);
    if (!buf || len < 8) { printf("dyn: no %s\n", path); return; }
    u32 m = *(u32 *)buf;
    u32 n = *(u32 *)(buf + 4);
    if (m != magic) {
        printf("dyn: %s bad magic %x\n", path, m);
        free(buf);
        return;
    }
    size_t off = 8;
    u32 done = 0;
    for (; done < n; done++) {
        if (off + 8 + 4096 > len) break;
        u64 va = *(u64 *)(buf + off);
        const u8 *pg = buf + off + 8;
        u64 dst = va + DSC_SLIDE;
        long r = SYS(SYS_mmap, dst, 4096, 3, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
        if (r < 0) {
            printf("dyn: %s page mmap %llx failed errno=%d\n", path, (u64)dst, errno);
            break;
        }
        memcpy((void *)dst, pg, 4096);
        SYS(SYS_mprotect, dst, 4096, prot);
        off += 8 + 4096;
    }
    free(buf);
    printf("dyn: %s: %u/%u pages mapped\n", path, done, n);
}

typedef struct {
    void *mh;
    int *argc;
    char ***argv;
    char ***envp;
    char **progname;
} ProgramVars;

extern char **environ;

// Find the first initializer listed in the image's __init_offsets section.
// The section holds offsets relative to the image's __TEXT vmaddr.
static u64 find_init_offsets(Dylib *d) {
    MachHeader64 *mh = (MachHeader64 *)(uintptr_t)d->base;
    if (!mh || mh->magic != 0xfeedfacf) return 0;
    u8 *p = (u8 *)mh + sizeof(MachHeader64);
    u8 *end = p + mh->sizeofcmds;
    for (u32 i = 0; i < mh->ncmds && p + 8 <= end; i++) {
        u32 cmd = *(u32 *)p, size = *(u32 *)(p + 4);
        if (size < 8 || p + size > end) break;
        if (cmd == LC_SEGMENT_64) {
            SegCmd64 *sc = (SegCmd64 *)p;
            u8 *sp = (u8 *)(sc + 1);
            for (u32 j = 0; j < sc->nsects; j++, sp += 80) {
                const char *sname = (const char *)sp;
                if (!strcmp(sname, "__init_offsets")) {
                    u64 addr = *(u64 *)(sp + 32);
                    u32 sz = *(u32 *)(sp + 40);
                    if (sz >= 4) {
                        u32 off = *(u32 *)(uintptr_t)(addr + DSC_SLIDE);
                        return d->base + off;
                    }
                }
            }
        }
        p += size;
    }
    return 0;
}

int main(int argc, char **argv, char **envp) {
    (void)argc; (void)argv; (void)envp;
    int con = open("/dev/console", 2);
    if (con >= 0) {
        dup2(con, 0); dup2(con, 1); dup2(con, 2);
        if (con > 2) close(con);
    }
    load_pages("/usr/lib/gotpages.bin", 0x50544758, 3);
    load_pages("/usr/lib/stubs.bin", 0x42545358, 5);
    printf("dyn_test: start (real libSystem from dyld shared cache)\n");
    printf("dyn_test: loading libSystem.B.dylib...\n");
    Dylib *ls = add_lib("/usr/lib/libSystem.B.dylib");
    if (!ls || !load_file(ls)) {
        printf("dyn_test: FAILED to load libSystem.B.dylib\n");
        return 1;
    }

    u64 write_fn = resolve(ls, "_write", 0);
    printf("dyn_test: _write = %llx\n", write_fn);
    if (write_fn) {
        typedef long (*wfn_t)(int, const void *, size_t);
        wfn_t wfn = (wfn_t)write_fn;
        long r = wfn(1, "dyn_test: hello via real libsystem_kernel _write!\n", 50);
        printf("dyn_test: write returned %ld\n", r);
    } else {
        printf("dyn_test: _write not resolved\n");
    }

    u64 getpid_fn = resolve(ls, "_getpid", 0);
    printf("dyn_test: _getpid = %llx\n", getpid_fn);
    if (getpid_fn) {
        typedef int (*pfn_t)(void);
        pfn_t pfn = (pfn_t)getpid_fn;
        printf("dyn_test: getpid via libSystem = %d\n", pfn());
    } else {
        printf("dyn_test: _getpid not resolved\n");
    }

    u64 memset_fn = resolve(ls, "__platform_memset", 0);
    printf("dyn_test: __platform_memset = %llx\n", memset_fn);
    if (memset_fn) {
        typedef void *(*mfn_t)(void *, int, size_t);
        mfn_t mfn = (mfn_t)memset_fn;
        unsigned char buf[32];
        for (int i = 0; i < 32; i++) buf[i] = 0xaa;
        void *r = mfn(buf + 3, 0x5c, 17);
        int ok = (r == buf + 3) && buf[2] == 0xaa && buf[3] == 0x5c && buf[19] == 0x5c && buf[20] == 0xaa;
        printf("dyn_test: platform_memset -> %s\n", ok ? "OK" : "WRONG");
    } else {
        printf("dyn_test: __platform_memset not resolved\n");
    }
    // Darwin's dyld runs each image's __init_offsets initializers before
    // main. libSystem.B's initializer (libSystem_initializer) initializes
    // libkernel, libplatform (TSD/TPIDRRO_EL0), pthread, libc, malloc, dyld,
    // dispatch, xpc, trace, etc., in that order.
    int p_argc = argc;
    char **p_argv = argv;
    char **p_envp = environ;
    char *p_prog = (argv && argv[0]) ? argv[0] : (char *)"dyn_test";
    ProgramVars pv = { (void *)0x100000000ULL, &p_argc, &p_argv, &p_envp, &p_prog };
    static char *apple[] = { (char *)"executable_path=/sbin/launchd", 0 };
    u64 init_fn = find_init_offsets(ls);
    printf("dyn_test: libSystem initializer = %llx\n", init_fn);
    if (init_fn) {
        typedef void (*libsys_init_t)(int, const char **, const char **, const char **, const ProgramVars *);
        ((libsys_init_t)init_fn)(argc, (const char **)argv, (const char **)environ,
                                  (const char **)apple, &pv);
        printf("dyn_test: libSystem initializer returned\n");
    } else {
        printf("dyn_test: no __init_offsets in libSystem.B\n");
    }

    u64 snprintf_fn = resolve(ls, "_snprintf", 0);
    printf("dyn_test: _snprintf = %llx\n", snprintf_fn);
    if (snprintf_fn) {
        typedef int (*sfn_t)(char *, size_t, const char *, ...);
        sfn_t sfn = (sfn_t)snprintf_fn;
        char sb[96];
        sb[0] = 0;
        int n = sfn(sb, sizeof sb, "real snprintf: %d %s %x", 42, "ok", 0xbeef);
        printf("dyn_test: snprintf returned %d, buf=[%s]\n", n, sb);
    } else {
        printf("dyn_test: _snprintf not resolved\n");
    }

    u64 printf_fn = resolve(ls, "_printf", 0);
    printf("dyn_test: _printf = %llx\n", printf_fn);
    if (printf_fn) {
        typedef int (*pfn_t)(const char *, ...);
        int n = ((pfn_t)printf_fn)("dyn_test: hello via real libSystem printf! %d\n", 12345);
        printf("dyn_test: real printf returned %d\n", n);
    } else {
        printf("dyn_test: _printf not resolved\n");
    }
    printf("dyn_test: done\n");
    return 0;
}
