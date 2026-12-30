// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Native Zig implementation of the DriverKit interface generator used for
//! XNU's iokit/DriverKit/*.iig and TestServices/*.iig files. Parses clang's
//! JSON AST and emits the kernel-side headers and implementations.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const json = std.json;

const ANN_MACROS = [_][]const u8{
    "KERNEL",      "NATIVE", "LOCALONLY",    "LOCALHOST",    "LOCAL",  "REMOTE",
    "INVOKEREPLY", "REPLY",  "PORTMAKESEND", "PORTCOPYSEND", "TARGET", "SERIALIZABLE",
    "CONCRETE",
};
const ANN_FUNCS = [_][]const u8{ "TYPE", "EXTENDS", "QUEUENAME" };

fn isWordChar(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
        (ch >= '0' and ch <= '9') or ch == '_';
}

fn isWordBoundary(text: []const u8, idx: usize) bool {
    if (idx >= text.len) return false;
    const cur = isWordChar(text[idx]);
    if (idx == 0) return cur;
    return cur != isWordChar(text[idx - 1]);
}

fn matchWordAt(text: []const u8, idx: usize, word: []const u8) bool {
    if (idx + word.len > text.len) return false;
    if (!std.mem.eql(u8, text[idx .. idx + word.len], word)) return false;
    if (!isWordBoundary(text, idx)) return false;
    const after = idx + word.len;
    if (after < text.len and isWordChar(text[after])) return false;
    return true;
}

fn containsWord(text: []const u8, word: []const u8) bool {
    if (word.len == 0) return false;
    var i: usize = 0;
    while (i + word.len <= text.len) : (i += 1) {
        if (matchWordAt(text, i, word)) return true;
    }
    return false;
}

fn isSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
}

fn asciiLower(alloc: Allocator, s: []const u8) ![]const u8 {
    const out = try alloc.alloc(u8, s.len);
    for (s, 0..) |ch, i| {
        out[i] = if (ch >= 'A' and ch <= 'Z') ch + 32 else ch;
    }
    return out;
}

fn annotationsIn(alloc: Allocator, text: []const u8) !std.StringHashMap(void) {
    var anns: std.StringHashMap(void) = .empty;
    for (ANN_MACROS) |m| {
        if (containsWord(text, m)) {
            try anns.put(alloc, try asciiLower(alloc, m), {});
        }
    }
    for (ANN_FUNCS) |fname| {
        var i: usize = 0;
        while (i + fname.len <= text.len) : (i += 1) {
            if (!matchWordAt(text, i, fname)) continue;
            var j = i + fname.len;
            while (j < text.len and isSpace(text[j])) : (j += 1) {}
            if (j >= text.len or text[j] != '(') continue;
            j += 1;
            var k = j;
            var ok = true;
            while (k < text.len) : (k += 1) {
                if (text[k] == '(') {
                    ok = false;
                    break;
                }
                if (text[k] == ')') break;
            }
            if (!ok or k >= text.len) continue;
            const content = std.mem.trim(u8, text[j..k], " \t\r\n");
            const ann = try std.fmt.allocPrint(alloc, "{s}={s}", .{ try asciiLower(alloc, fname), content });
            try anns.put(alloc, ann, {});
            i = k;
        }
    }
    return anns;
}

fn stripAnnotations(alloc: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (isWordBoundary(text, i)) {
            var removed = false;
            for (ANN_FUNCS) |fname| {
                if (!matchWordAt(text, i, fname)) continue;
                var j = i + fname.len;
                while (j < text.len and isSpace(text[j])) : (j += 1) {}
                if (j >= text.len or text[j] != '(') continue;
                j += 1;
                var k = j;
                var ok = true;
                while (k < text.len) : (k += 1) {
                    if (text[k] == '(') {
                        ok = false;
                        break;
                    }
                    if (text[k] == ')') break;
                }
                if (!ok or k >= text.len) continue;
                i = k + 1;
                removed = true;
                break;
            }
            if (removed) continue;
            for (ANN_MACROS) |m| {
                if (matchWordAt(text, i, m)) {
                    i += m.len;
                    removed = true;
                    break;
                }
            }
            if (removed) continue;
        }
        try out.append(alloc, text[i]);
        i += 1;
    }
    // Collapse runs of spaces and tabs to a single space, then strip.
    var collapsed: std.ArrayList(u8) = .empty;
    var prev_space = false;
    for (out.items) |ch| {
        if (ch == ' ' or ch == '\t') {
            if (!prev_space) try collapsed.append(alloc, ' ');
            prev_space = true;
        } else {
            try collapsed.append(alloc, ch);
            prev_space = false;
        }
    }
    return std.mem.trim(u8, collapsed.items, " \t\r\n");
}

fn removeWords(alloc: Allocator, text: []const u8, words: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        var skipped = false;
        if (isWordBoundary(text, i)) {
            for (words) |w| {
                if (matchWordAt(text, i, w)) {
                    i += w.len;
                    skipped = true;
                    break;
                }
            }
        }
        if (skipped) continue;
        try out.append(alloc, text[i]);
        i += 1;
    }
    return std.mem.trim(u8, out.items, " \t\r\n");
}

fn mapTypePtrArray(alloc: Allocator, text: []const u8) ![]const u8 {
    // Rewrite "T * const name[N]" -> "T ** const name".
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (!std.mem.endsWith(u8, trimmed, "]")) return text;
    const lb = std.mem.lastIndexOfScalar(u8, trimmed, '[') orelse return text;
    const inside = std.mem.trim(u8, trimmed[lb + 1 .. trimmed.len - 1], " \t\r\n");
    if (inside.len == 0) return text;
    for (inside) |ch| {
        if (!isWordChar(ch)) return text;
    }
    var before = std.mem.trimEnd(u8, trimmed[0..lb], " \t\r\n");
    var name_end = before.len;
    while (name_end > 0 and isWordChar(before[name_end - 1])) name_end -= 1;
    if (name_end == before.len) return text;
    const name = before[name_end..];
    before = std.mem.trimEnd(u8, before[0..name_end], " \t\r\n");
    if (!std.mem.endsWith(u8, before, "const")) return text;
    before = std.mem.trimEnd(u8, before[0 .. before.len - 5], " \t\r\n");
    if (!std.mem.endsWith(u8, before, "*")) return text;
    before = std.mem.trimEnd(u8, before[0 .. before.len - 1], " \t\r\n");
    return std.fmt.allocPrint(alloc, "{s} ** const {s}", .{ before, name });
}

const Param = struct {
    name: []const u8,
    text: []const u8,
    nodefault: []const u8,
};

const Method = struct {
    name: []const u8,
    ret: []const u8,
    params: []const Param,
    is_static: bool,
    is_virtual: bool,
    pure: bool,
    is_const: bool,
    override: bool,
    anns: std.StringHashMap(void),

    fn paramDecl(self: *const Method, alloc: Allocator, defaults: bool) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.params, 0..) |p, i| {
            if (i != 0) try out.appendSlice(alloc, ", ");
            try out.appendSlice(alloc, if (defaults) p.text else p.nodefault);
        }
        return out.items;
    }
};

const Class = struct {
    name: []const u8,
    main: bool,
    base: ?[]const u8 = null,
    anns: std.StringHashMap(void),
    methods: std.ArrayList(Method) = .empty,
    begin: usize,
    end: usize,
    extends: ?[]const u8 = null,
};

fn getObj(v: json.Value, key: []const u8) ?json.Value {
    return switch (v) {
        .object => |o| o.get(key),
        else => null,
    };
}

fn getStr(v: json.Value, key: []const u8) ?[]const u8 {
    const f = getObj(v, key) orelse return null;
    return switch (f) {
        .string => |s| s,
        else => null,
    };
}

fn getBool(v: json.Value, key: []const u8) bool {
    const f = getObj(v, key) orelse return false;
    return switch (f) {
        .bool => |b| b,
        else => false,
    };
}

fn getInt(v: json.Value, key: []const u8) ?usize {
    const f = getObj(v, key) orelse return null;
    return switch (f) {
        .integer => |i| @intCast(i),
        else => null,
    };
}

fn getArray(v: json.Value, key: []const u8) ?[]const json.Value {
    const f = getObj(v, key) orelse return null;
    return switch (f) {
        .array => |a| a.items,
        else => null,
    };
}

const Collector = struct {
    alloc: Allocator,
    io: Io,
    main: []const u8,
    src: []const u8,
    files: std.StringHashMap([]const u8),
    cur_file: ?[]const u8 = null,
    cur_src: []const u8 = "",
    classes: std.ArrayList(Class) = .empty,

    fn source(self: *Collector, f: []const u8) ![]const u8 {
        if (self.files.get(f)) |s| return s;
        const s = Dir.cwd().readFileAlloc(self.io, f, self.alloc, .unlimited) catch "";
        try self.files.put(self.alloc, f, s);
        return s;
    }

    fn note(self: *Collector, loc: json.Value) void {
        if (loc != .object) return;
        if (loc.object.get("spellingLoc")) |x| self.note(x);
        if (loc.object.get("expansionLoc")) |x| self.note(x);
        if (getStr(loc, "file")) |f| self.cur_file = f;
    }

    fn track(self: *Collector, n: json.Value) void {
        if (getObj(n, "range")) |r| {
            if (getObj(r, "begin")) |b| self.note(b);
        }
        if (getObj(n, "loc")) |l| self.note(l);
    }

    fn text(self: *Collector, rng: json.Value) []const u8 {
        var b = getObj(rng, "begin") orelse return "";
        var e = getObj(rng, "end") orelse return "";
        if (getObj(b, "expansionLoc")) |x| b = x;
        if (getObj(e, "expansionLoc")) |x| e = x;
        const boff = getInt(b, "offset") orelse return "";
        const eoff = getInt(e, "offset") orelse return "";
        const tokl = getInt(e, "tokLen") orelse 0;
        if (boff > self.cur_src.len or eoff > self.cur_src.len) return "";
        const end = @min(self.cur_src.len, eoff + tokl);
        return self.cur_src[boff..end];
    }

    fn makeMethod(self: *Collector, m: json.Value) !Method {
        const rng = getObj(m, "range") orelse return error.BadAst;
        const full = self.text(rng);
        const name = getStr(m, "name") orelse "";
        const e = blk: {
            var ee = getObj(rng, "end") orelse return error.BadAst;
            if (getObj(ee, "expansionLoc")) |x| ee = x;
            break :blk ee;
        };
        const eoff = getInt(e, "offset") orelse 0;
        const tail_end = std.mem.indexOfScalarPos(u8, self.cur_src, @min(eoff, self.cur_src.len), ';') orelse eoff;
        const tail = self.cur_src[@min(eoff, self.cur_src.len)..@min(tail_end, self.cur_src.len)];
        const ann_text = try std.fmt.allocPrint(self.alloc, "{s} {s}", .{ full, tail });
        const anns = try annotationsIn(self.alloc, ann_text);

        var override = false;
        if (getArray(m, "inner")) |inner| {
            for (inner) |n| {
                if (std.mem.eql(u8, getStr(n, "kind") orelse "", "OverrideAttr")) override = true;
            }
        }

        // Find the method name followed by '(' for return-type text.
        var name_pos: ?usize = null;
        if (name.len > 0) {
            var i: usize = 0;
            while (i + name.len <= full.len) : (i += 1) {
                if (!std.mem.eql(u8, full[i .. i + name.len], name)) continue;
                const before_ok = if (i == 0) true else isWordChar(full[i - 1]) != isWordChar(full[0]);
                if (!before_ok) continue;
                var j = i + name.len;
                while (j < full.len and (full[j] == ' ' or full[j] == '\t')) : (j += 1) {}
                if (j < full.len and full[j] == '(') {
                    name_pos = i;
                    break;
                }
            }
        }
        const pre_raw = if (name_pos) |p| full[0..p] else full;
        const pre_stripped = try stripAnnotations(self.alloc, pre_raw);
        const is_static = containsWord(pre_stripped, "static");
        const ret = try removeWords(self.alloc, pre_stripped, &.{ "static", "virtual", "inline" });

        var params: std.ArrayList(Param) = .empty;
        if (getArray(m, "inner")) |inner| {
            for (inner) |p| {
                if (!std.mem.eql(u8, getStr(p, "kind") orelse "", "ParmVarDecl")) continue;
                const prng = getObj(p, "range") orelse continue;
                var ptxt = try stripAnnotations(self.alloc, self.text(prng));
                ptxt = try mapTypePtrArray(self.alloc, ptxt);
                const has_init = if (getObj(p, "init")) |iv| switch (iv) {
                    .null => false,
                    .bool => |b| b,
                    .string => |s| s.len > 0,
                    else => true,
                } else false;
                const nodef = if (has_init)
                    std.mem.trim(u8, if (std.mem.indexOfScalar(u8, ptxt, '=')) |eq| ptxt[0..eq] else ptxt, " \t\r\n")
                else
                    ptxt;
                try params.append(self.alloc, .{
                    .name = getStr(p, "name") orelse "",
                    .text = ptxt,
                    .nodefault = nodef,
                });
            }
        }

        const qt = getStr(getObj(m, "type") orelse json.Value.null, "qualType") orelse "";
        const qt_trim = std.mem.trimEnd(u8, qt, " \t\r\n");
        const is_const = std.mem.endsWith(u8, qt_trim, " const");

        return .{
            .name = name,
            .ret = ret,
            .params = params.items,
            .is_static = is_static,
            .is_virtual = getBool(m, "virtual"),
            .pure = getBool(m, "pure"),
            .is_const = is_const,
            .override = override,
            .anns = anns,
        };
    }

    fn makeClass(self: *Collector, n: json.Value) !Class {
        const name = getStr(n, "name") orelse "";
        const rng = getObj(n, "range") orelse return error.BadAst;
        var b = getObj(rng, "begin") orelse return error.BadAst;
        var e = getObj(rng, "end") orelse return error.BadAst;
        if (getObj(b, "expansionLoc")) |x| b = x;
        if (getObj(e, "expansionLoc")) |x| e = x;
        const begin = getInt(b, "offset") orelse 0;
        const end_off = getInt(e, "offset") orelse 0;
        const end = end_off + (getInt(e, "tokLen") orelse 0);
        const brace = std.mem.indexOfScalarPos(u8, self.cur_src, begin, '{') orelse begin;
        const head = self.cur_src[begin..brace];
        const anns = try annotationsIn(self.alloc, head);
        var extends: ?[]const u8 = null;
        var it = anns.iterator();
        while (it.next()) |kv| {
            if (std.mem.startsWith(u8, kv.key_ptr.*, "extends=")) {
                extends = kv.key_ptr.*["extends=".len..];
                break;
            }
        }
        var base: ?[]const u8 = null;
        if (getArray(n, "bases")) |bases| {
            for (bases) |bs| {
                if (getObj(bs, "type")) |t| {
                    if (getStr(t, "qualType")) |qt| base = qt;
                }
            }
        }
        var methods: std.ArrayList(Method) = .empty;
        if (getArray(n, "inner")) |inner| {
            for (inner) |m| {
                if (!std.mem.eql(u8, getStr(m, "kind") orelse "", "CXXMethodDecl")) continue;
                if (getBool(m, "isImplicit")) continue;
                try methods.append(self.alloc, try self.makeMethod(m));
            }
        }
        return .{
            .name = name,
            .main = std.mem.eql(u8, self.cur_file orelse "", self.main),
            .base = base,
            .anns = anns,
            .methods = methods,
            .begin = begin,
            .end = end,
            .extends = extends,
        };
    }

    fn walk(self: *Collector, n: json.Value, top: bool) !void {
        self.track(n);
        if (top and std.mem.eql(u8, getStr(n, "kind") orelse "", "CXXRecordDecl") and
            getBool(n, "completeDefinition") and std.mem.eql(u8, getStr(n, "tagUsed") orelse "", "class") and
            self.cur_file != null)
        {
            self.cur_src = try self.source(self.cur_file.?);
            const c = try self.makeClass(n);
            try self.classes.append(self.alloc, c);
            return;
        }
        const is_scope = std.mem.eql(u8, getStr(n, "kind") orelse "", "TranslationUnitDecl") or
            std.mem.eql(u8, getStr(n, "kind") orelse "", "LinkageSpecDecl");
        if (getArray(n, "inner")) |inner| {
            for (inner) |child| {
                try self.walk(child, top and is_scope);
            }
        }
    }
};

fn collectClasses(alloc: Allocator, io: Io, ast: json.Value, src: []const u8, main: []const u8) ![]Class {
    var col = Collector{
        .alloc = alloc,
        .io = io,
        .main = main,
        .src = src,
        .files = .empty,
    };
    try col.files.put(alloc, main, src);
    try col.walk(ast, true);
    return col.classes.items;
}

pub fn kernelDefinitions(alloc: Allocator, io: Io, dirs: []const []const u8) !std.StringHashMap(void) {
    var defs: std.StringHashMap(void) = .empty;
    var stack: std.ArrayList([]const u8) = .empty;
    for (dirs) |d| try stack.append(alloc, d);
    while (stack.items.len > 0) {
        const dir_path = stack.pop().?;
        var dir = Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            const path = try std.fs.path.join(alloc, &.{ dir_path, entry.name });
            switch (entry.kind) {
                .directory => try stack.append(alloc, path),
                .file => {
                    if (!std.mem.endsWith(u8, entry.name, ".cpp") and !std.mem.endsWith(u8, entry.name, ".c")) continue;
                    if (std.mem.endsWith(u8, entry.name, ".iig.cpp")) continue;
                    const content = Dir.cwd().readFileAlloc(io, path, alloc, .unlimited) catch continue;
                    var lines = std.mem.splitScalar(u8, content, '\n');
                    while (lines.next()) |line| {
                        if (line.len < 4) continue;
                        if (line[0] < 'A' or line[0] > 'Z') continue;
                        var i: usize = 0;
                        while (i < line.len and isWordChar(line[i])) : (i += 1) {}
                        const cls = line[0..i];
                        if (i + 2 > line.len or line[i] != ':' or line[i + 1] != ':') continue;
                        i += 2;
                        const mstart = i;
                        if (i < line.len and line[i] == '~') i += 1;
                        while (i < line.len and isWordChar(line[i])) : (i += 1) {}
                        if (i == mstart) continue;
                        const meth = line[mstart..i];
                        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
                        if (i >= line.len or line[i] != '(') continue;
                        const key = try std.fmt.allocPrint(alloc, "{s}::{s}", .{ cls, meth });
                        try defs.put(alloc, key, {});
                    }
                },
                else => {},
            }
        }
    }
    return defs;
}

fn parseCommandLine(alloc: Allocator, line: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var tok: std.ArrayList(u8) = .empty;
    var have = false;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        if (quote != 0) {
            if (ch == quote) {
                quote = 0;
            } else if (ch == '\\' and quote == '"' and i + 1 < line.len) {
                i += 1;
                try tok.append(alloc, line[i]);
            } else {
                try tok.append(alloc, ch);
            }
            have = true;
        } else if (ch == ' ' or ch == '\t') {
            if (have) {
                try out.append(alloc, try tok.toOwnedSlice(alloc));
                have = false;
            }
        } else if (ch == '"' or ch == '\'') {
            quote = ch;
            have = true;
        } else if (ch == '\\' and i + 1 < line.len) {
            i += 1;
            try tok.append(alloc, line[i]);
            have = true;
        } else {
            try tok.append(alloc, ch);
            have = true;
        }
    }
    if (have) try out.append(alloc, try tok.toOwnedSlice(alloc));
    return out.items;
}

fn runClang(alloc: Allocator, io: Io, defn: []const u8, zig_exe: ?[]const u8, clang: []const u8, cargs: []const []const u8) !json.Value {
    var base: std.ArrayList([]const u8) = .empty;
    if (zig_exe == null) try base.append(alloc, clang);
    try base.appendSlice(alloc, &.{
        "-x",              "c++",     "-std=gnu++2b",   "-D__IIG=1", "-fsyntax-only",
        "-Wno-everything", "-Xclang", "-ast-dump=json",
    });
    try base.appendSlice(alloc, cargs);
    try base.append(alloc, defn);

    var argv: std.ArrayList([]const u8) = .empty;
    if (zig_exe) |zig| {
        // Zig's cc driver requires an object output for -fsyntax-only in
        // development builds; ask it for the cc1 command line and run that.
        var probe: std.ArrayList([]const u8) = .empty;
        try probe.appendSlice(alloc, &.{ zig, "c++" });
        try probe.appendSlice(alloc, base.items);
        try probe.append(alloc, "-###");
        const pres = try std.process.run(alloc, io, .{ .argv = probe.items });
        var found: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, pres.stderr, '\n');
        while (lines.next()) |line| {
            if (std.mem.indexOf(u8, line, "\"-cc1\"") != null or std.mem.indexOf(u8, line, " -cc1 ") != null) {
                found = line;
                break;
            }
        }
        const cc1 = found orelse {
            std.debug.print("iig: could not discover zig cc1 command for {s}\n{s}\n", .{ defn, pres.stderr });
            return error.ClangFailed;
        };
        const parsed = try parseCommandLine(alloc, std.mem.trim(u8, cc1, " \t\r\n"));
        if (parsed.len == 0) return error.ClangFailed;
        try argv.appendSlice(alloc, parsed);
    } else {
        try argv.appendSlice(alloc, base.items);
    }
    const res = try std.process.run(alloc, io, .{ .argv = argv.items });
    if (!res.term.eql(.success)) {
        const err_tail = if (res.stderr.len > 3000) res.stderr[res.stderr.len - 3000 ..] else res.stderr;
        std.debug.print("iig: clang failed on {s}:\n{s}\n", .{ defn, err_tail });
        return error.ClangFailed;
    }
    return std.json.parseFromSliceLeaky(json.Value, alloc, res.stdout, .{});
}

fn isLocalOnlyName(name: []const u8) bool {
    return std.mem.eql(u8, name, "init") or std.mem.eql(u8, name, "free") or
        std.mem.eql(u8, name, "retain") or std.mem.eql(u8, name, "release");
}

fn isRpc(m: *const Method) bool {
    if (m.anns.contains("localonly")) return false;
    if (isLocalOnlyName(m.name)) return false;
    return true;
}

fn hasAnnPrefix(anns: *const std.StringHashMap(void), prefix: []const u8) bool {
    var it = anns.iterator();
    while (it.next()) |kv| {
        if (std.mem.startsWith(u8, kv.key_ptr.*, prefix)) return true;
    }
    return false;
}

fn msgid(cls: []const u8, meth: []const u8) u64 {
    var h: u64 = 0xCBF29CE484222325;
    var buf: [256]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{s}::{s}", .{ cls, meth }) catch return 0x8000000000000000;
    for (s) |ch| {
        h ^= ch;
        h *%= 0x100000001B3;
    }
    return h | 0x8000000000000000;
}

const Emitter = struct {
    alloc: Allocator,
    buf: std.ArrayList(u8) = .empty,

    fn add(self: *Emitter, s: []const u8) !void {
        try self.buf.appendSlice(self.alloc, s);
    }
    fn print(self: *Emitter, comptime fmt: []const u8, args: anytype) !void {
        try self.buf.print(self.alloc, fmt, args);
    }
};

fn methodsMacro(alloc: Allocator, lines: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (lines, 0..) |l, i| {
        if (i != 0) try out.appendSlice(alloc, " \\\n");
        try out.appendSlice(alloc, l);
    }
    return out.items;
}

fn replaceIigIncludes(alloc: Allocator, text: []const u8, framework: []const u8) ![]const u8 {
    const needle = try std.fmt.allocPrint(alloc, "<{s}/", .{framework});
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, text, pos, needle)) |start| {
        try out.appendSlice(alloc, text[pos..start]);
        const gt = std.mem.indexOfScalarPos(u8, text, start + needle.len, '>') orelse text.len;
        if (gt < text.len and std.mem.endsWith(u8, text[start..gt], ".iig")) {
            try out.appendSlice(alloc, text[start .. gt - 4]);
            try out.appendSlice(alloc, ".h>");
            pos = gt + 1;
        } else {
            try out.appendSlice(alloc, text[start .. gt + 1]);
            pos = gt + 1;
        }
    }
    try out.appendSlice(alloc, text[pos..]);
    return out.items;
}

fn extractImplBlocks(alloc: Allocator, src: []const u8) ![][]const u8 {
    var blocks: std.ArrayList([]const u8) = .empty;
    const start_tag = "@iig implementation\n";
    const end_tag = "@iig end";
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, src, pos, start_tag)) |s| {
        const body_start = s + start_tag.len;
        const e = std.mem.indexOfPos(u8, src, body_start, end_tag) orelse break;
        try blocks.append(alloc, src[body_start..e]);
        pos = e + end_tag.len;
    }
    return blocks.items;
}

pub const Job = struct {
    defn: []const u8,
    header: []const u8,
    impl: []const u8,
    guard_expr: ?[]const u8 = null,
};

pub fn generate(
    alloc: Allocator,
    io: Io,
    job: Job,
    zig_exe: ?[]const u8,
    clang: []const u8,
    cargs: []const []const u8,
    kdefs: *const std.StringHashMap(void),
    framework: []const u8,
) !void {
    const src = try Dir.cwd().readFileAlloc(io, job.defn, alloc, .unlimited);
    const ast = try runClang(alloc, io, job.defn, zig_exe, clang, cargs);
    const allc = try collectClasses(alloc, io, ast, src, job.defn);

    var byname: std.StringHashMap(usize) = .empty;
    for (allc, 0..) |c, i| {
        try byname.put(alloc, c.name, i);
    }
    // EXTENDS(X) classes add their methods to X.
    for (allc) |*c| {
        if (c.extends) |ext| {
            if (byname.get(ext)) |idx| {
                const target = &allc[idx];
                for (c.methods.items) |*m| {
                    if (isRpc(m)) try target.methods.append(alloc, m.*);
                }
            }
        }
    }

    const baseMethod = struct {
        fn hasInvokeReply(classes: []Class, name_map: *const std.StringHashMap(usize), c0: *Class, mname: []const u8) bool {
            var cur: ?*Class = c0;
            while (cur) |c| {
                for (c.methods.items) |*m| {
                    if (std.mem.eql(u8, m.name, mname) and m.anns.contains("invokereply")) return true;
                }
                if (c.base) |b| {
                    if (name_map.get(b)) |idx| {
                        cur = &classes[idx];
                        continue;
                    }
                }
                cur = null;
            }
            return false;
        }
    }.hasInvokeReply;

    var classes_main: std.ArrayList(*Class) = .empty;
    for (allc) |*c| {
        if (c.main) try classes_main.append(alloc, c);
    }
    // Sort by begin offset.
    std.sort.pdq(*Class, classes_main.items, {}, struct {
        fn less(_: void, a: *Class, b: *Class) bool {
            return a.begin < b.begin;
        }
    }.less);

    var out = Emitter{ .alloc = alloc };
    var impl_out = Emitter{ .alloc = alloc };
    var pos: usize = 0;

    for (classes_main.items) |c| {
        try out.add(src[pos..c.begin]);
        var end = c.end;
        if (end < src.len and src[end] == ';') end += 1;
        pos = end;
        if (std.mem.eql(u8, c.name, "OSMetaClassBase") or c.extends != null) continue;

        const kd = !c.anns.contains("native");
        var rpc: std.ArrayList(*Method) = .empty;
        for (c.methods.items) |*m| {
            if (isRpc(m)) try rpc.append(alloc, m);
        }

        var g = Emitter{ .alloc = alloc };
        for (rpc.items) |m| {
            try g.print("#define {s}_{s}_ID 0x{x:0>16}ULL\n", .{ c.name, m.name, msgid(c.name, m.name) });
            const args = try m.paramDecl(alloc, false);
            try g.print("#define {s}_{s}_Args {s}\n", .{ c.name, m.name, if (args.len > 0) args else "void" });
        }

        var meth: std.ArrayList([]const u8) = .empty;
        try meth.append(alloc, "public:");
        if (kd) {
            for (c.methods.items) |*m| {
                if (isRpc(m) or m.override or isLocalOnlyName(m.name)) continue;
                const q = if (m.is_static) "static " else if (m.is_virtual) "virtual " else "";
                const plist = try m.paramDecl(alloc, true);
                const line = try std.fmt.allocPrint(alloc, "{s}{s} {s}({s}){s};", .{
                    q, m.ret, m.name, plist, if (m.is_const) " const" else "",
                });
                try meth.append(alloc, line);
            }
        }
        for (rpc.items) |m| {
            const plist = try m.paramDecl(alloc, true);
            const nodef = try m.paramDecl(alloc, false);
            const irp = baseMethod(allc, &byname, c, m.name);
            const impl_params = if (irp)
                (if (nodef.len > 0) try std.fmt.allocPrint(alloc, "const IORPC rpc, {s}", .{nodef}) else "const IORPC rpc")
            else
                nodef;
            if (m.is_static) {
                try meth.append(alloc, try std.fmt.allocPrint(alloc, "static {s} {s}({s});", .{
                    m.ret, m.name, if (plist.len > 0) plist else "void",
                }));
                try meth.append(alloc, try std.fmt.allocPrint(alloc, "typedef {s} (*{s}_Handler)({s});", .{
                    m.ret, m.name, if (nodef.len > 0) nodef else "void",
                }));
                try meth.append(alloc, try std.fmt.allocPrint(alloc, "static {s} {s}_Impl({s});", .{
                    m.ret, m.name, if (impl_params.len > 0) impl_params else "void",
                }));
            } else {
                const extra = if (plist.len > 0)
                    try std.fmt.allocPrint(alloc, "{s}, OSDispatchMethod supermethod = NULL", .{plist})
                else
                    "OSDispatchMethod supermethod = NULL";
                try meth.append(alloc, try std.fmt.allocPrint(alloc, "{s} {s}({s}){s};", .{
                    m.ret, m.name, extra, if (m.is_const) " const" else "",
                }));
                if (m.anns.contains("reply")) {
                    try meth.append(alloc, try std.fmt.allocPrint(alloc, "kern_return_t {s}(const IORPC rpc{s});", .{
                        m.name, if (nodef.len > 0) try std.fmt.allocPrint(alloc, ", {s}", .{nodef}) else "",
                    }));
                }
                try meth.append(alloc, try std.fmt.allocPrint(alloc, "typedef {s} (*{s}_Handler)(OSMetaClassBase * target{s});", .{
                    m.ret, m.name, if (impl_params.len > 0) try std.fmt.allocPrint(alloc, ", {s}", .{impl_params}) else "",
                }));
                try meth.append(alloc, try std.fmt.allocPrint(alloc, "{s} {s}_Impl({s}){s};", .{
                    m.ret, m.name, impl_params, if (m.is_const) " const" else "",
                }));
            }
            if (hasAnnPrefix(&m.anns, "type=")) {
                try meth.append(alloc, try std.fmt.allocPrint(alloc, "kern_return_t CreateAction{s}(size_t referenceSize, OSAction ** action);", .{m.name}));
            }
            try meth.append(alloc, try std.fmt.allocPrint(alloc, "static kern_return_t {s}_Invoke(const IORPC rpc, OSMetaClassBase * target, {s}_Handler func);", .{ m.name, m.name }));
        }
        const meth_body = try methodsMacro(alloc, meth.items);
        try g.print("#define {s}_Methods \\\n{s}\n\n", .{ c.name, meth_body });

        const km = [_][]const u8{
            "public:",
            "virtual kern_return_t Dispatch(const IORPC rpc) APPLE_KEXT_OVERRIDE;",
            try std.fmt.allocPrint(alloc, "static kern_return_t _Dispatch({s} * self, const IORPC rpc);", .{c.name}),
        };
        const km_body = try methodsMacro(alloc, &km);
        try g.print("#define {s}_KernelMethods \\\n{s}\n", .{ c.name, km_body });

        if (!kd) {
            try g.add("\n");
            const base = c.base orelse "OSObject";
            var body: std.ArrayList([]const u8) = .empty;
            try body.append(alloc, try std.fmt.allocPrint(alloc, "struct {s}_IVars;", .{c.name}));
            try body.append(alloc, try std.fmt.allocPrint(alloc, "class {s} : public {s}", .{ c.name, base }));
            try body.append(alloc, "{");
            try body.append(alloc, try std.fmt.allocPrint(alloc, "\tOSDeclareDefaultStructorsWithDispatch({s});", .{c.name}));
            try body.append(alloc, try std.fmt.allocPrint(alloc, "\ttypedef {s} super;", .{base}));
            try body.append(alloc, "public:");
            try body.append(alloc, try std.fmt.allocPrint(alloc, "\tstruct {s}_IVars * ivars;", .{c.name}));
            for (c.methods.items) |*m| {
                if (isRpc(m)) continue;
                const q = if (m.is_static) "static " else if (m.is_virtual) "virtual " else "";
                const plist = try m.paramDecl(alloc, true);
                try body.append(alloc, try std.fmt.allocPrint(alloc, "\t{s}{s} {s}({s}){s}{s};", .{
                    q, m.ret, m.name, plist, if (m.is_const) " const" else "", if (m.override) " APPLE_KEXT_OVERRIDE" else "",
                }));
            }
            try body.append(alloc, "};");
            for (body.items, 0..) |line, i| {
                if (i != 0) try g.add("\n");
                try g.add(line);
            }
            try g.add("\n");
        }
        try out.add(g.buf.items);
        try out.add("\n");

        // Implementation section.
        if (!kd) {
            try impl_out.print("OSDefineMetaClassAndStructors({s}, {s});\n", .{ c.name, c.base orelse "OSObject" });
        }
        const dispatch_key = try std.fmt.allocPrint(alloc, "{s}::Dispatch", .{c.name});
        const dispatch_impl_key = try std.fmt.allocPrint(alloc, "{s}::_Dispatch", .{c.name});
        const meta_key = try std.fmt.allocPrint(alloc, "{s}::MetaClass::Dispatch", .{c.name});
        if (!kdefs.contains(dispatch_key)) {
            try impl_out.print("kern_return_t\n{s}::Dispatch(const IORPC rpc)\n{{\n\treturn _Dispatch(this, rpc);\n}}\n\n", .{c.name});
        }
        if (!kdefs.contains(dispatch_impl_key)) {
            try impl_out.print("kern_return_t\n{s}::_Dispatch({s} * self, const IORPC rpc)\n{{\n\t(void)self; (void)rpc;\n\treturn kIOReturnUnsupported;\n}}\n\n", .{ c.name, c.name });
        }
        if (!kdefs.contains(meta_key)) {
            try impl_out.print("kern_return_t\n{s}::MetaClass::Dispatch(const IORPC rpc)\n{{\n\treturn OSMetaClassBase::Dispatch(rpc);\n}}\n\n", .{c.name});
        }
        if (kd) {
            for (c.methods.items) |*m| {
                if (isRpc(m) or m.override or isLocalOnlyName(m.name) or m.is_static) continue;
                if (!m.is_virtual) continue;
                const key = try std.fmt.allocPrint(alloc, "{s}::{s}", .{ c.name, m.name });
                if (kdefs.contains(key)) continue;
                var unused: std.ArrayList(u8) = .empty;
                for (m.params) |p| {
                    if (p.name.len > 0) try unused.print(alloc, "\t(void){s};\n", .{p.name});
                }
                const ret = if (std.mem.eql(u8, m.ret, "void"))
                    ""
                else if (std.mem.eql(u8, m.ret, "kern_return_t") or std.mem.eql(u8, m.ret, "IOReturn"))
                    "\treturn kIOReturnUnsupported;\n"
                else
                    "\treturn {};\n";
                const nodef = try m.paramDecl(alloc, false);
                try impl_out.print("{s}\n{s}::{s}({s}){s}\n{{\n{s}{s}}}\n\n", .{
                    m.ret, c.name, m.name, nodef, if (m.is_const) " const" else "", unused.items, ret,
                });
            }
        }
        for (rpc.items) |m| {
            const irp = baseMethod(allc, &byname, c, m.name);
            const impl_key = try std.fmt.allocPrint(alloc, "{s}::{s}_Impl", .{ c.name, m.name });
            const has_impl = kdefs.contains(impl_key) and !irp;
            const nodef = try m.paramDecl(alloc, false);
            var unused: std.ArrayList(u8) = .empty;
            for (m.params) |p| {
                if (p.name.len > 0) try unused.print(alloc, "\t(void){s};\n", .{p.name});
            }
            const unsup = if (std.mem.eql(u8, m.ret, "void"))
                ""
            else if (std.mem.eql(u8, m.ret, "kern_return_t") or std.mem.eql(u8, m.ret, "IOReturn"))
                "\treturn kIOReturnUnsupported;\n"
            else
                "\treturn {};\n";

            const key = try std.fmt.allocPrint(alloc, "{s}::{s}", .{ c.name, m.name });
            if (!kdefs.contains(key)) {
                var argnames: std.ArrayList(u8) = .empty;
                for (m.params, 0..) |p, i| {
                    if (i != 0) try argnames.appendSlice(alloc, ", ");
                    try argnames.appendSlice(alloc, p.name);
                }
                const call = try std.fmt.allocPrint(alloc, "{s}_Impl({s})", .{ m.name, argnames.items });
                if (m.is_static) {
                    try impl_out.print("{s}\n{s}::{s}({s})\n{{\n", .{
                        m.ret, c.name, m.name, if (nodef.len > 0) nodef else "void",
                    });
                } else {
                    const prefix = if (nodef.len > 0) try std.fmt.allocPrint(alloc, "{s}, ", .{nodef}) else "";
                    try impl_out.print("{s}\n{s}::{s}({s}OSDispatchMethod supermethod){s}\n{{\n", .{
                        m.ret, c.name, m.name, prefix, if (m.is_const) " const" else "",
                    });
                    try unused.print(alloc, "\t(void)supermethod;\n", .{});
                }
                if (has_impl) {
                    if (std.mem.eql(u8, m.ret, "void")) {
                        try impl_out.print("\t{s};\n", .{call});
                    } else {
                        try impl_out.print("\treturn {s};\n", .{call});
                    }
                } else {
                    try impl_out.add(unused.items);
                    try impl_out.add(unsup);
                }
                try impl_out.add("}\n\n");

                if (m.anns.contains("reply") and !m.is_static) {
                    const rpc_prefix = if (nodef.len > 0) try std.fmt.allocPrint(alloc, ", {s}", .{nodef}) else "";
                    var pvoids: std.ArrayList(u8) = .empty;
                    for (m.params) |p| {
                        if (p.name.len > 0) try pvoids.print(alloc, "\t(void){s};\n", .{p.name});
                    }
                    try impl_out.print("kern_return_t\n{s}::{s}(const IORPC rpc{s})\n{{\n\t(void)rpc;\n{s}\treturn kIOReturnUnsupported;\n}}\n\n", .{
                        c.name, m.name, rpc_prefix, pvoids.items,
                    });
                }
            }
            if (hasAnnPrefix(&m.anns, "type=")) {
                const ck = try std.fmt.allocPrint(alloc, "{s}::CreateAction{s}", .{ c.name, m.name });
                if (!kdefs.contains(ck)) {
                    try impl_out.print("kern_return_t\n{s}::CreateAction{s}(size_t referenceSize, OSAction ** action)\n{{\n\treturn OSAction::Create(this, {s}_{s}_ID, {s}_{s}_ID, referenceSize, action);\n}}\n\n", .{
                        c.name, m.name, c.name, m.name, c.name, m.name,
                    });
                }
            }
            const ik = try std.fmt.allocPrint(alloc, "{s}::{s}_Invoke", .{ c.name, m.name });
            if (!kdefs.contains(ik)) {
                try impl_out.print("kern_return_t\n{s}::{s}_Invoke(const IORPC rpc, OSMetaClassBase * target, {s}_Handler func)\n{{\n\t(void)rpc; (void)target; (void)func;\n\treturn kIOReturnUnsupported;\n}}\n\n", .{
                    c.name, m.name, m.name,
                });
            }
        }
    }
    try out.add(src[pos..]);

    const h = try replaceIigIncludes(alloc, out.buf.items, framework);

    var hbuf: std.ArrayList(u8) = .empty;
    try hbuf.print(alloc, "/* generated by build.zig from {s}: do not edit */\n", .{std.fs.path.basename(job.defn)});
    try hbuf.appendSlice(alloc, h);
    try hbuf.append(alloc, '\n');
    if (std.fs.path.dirname(job.header)) |d| try Dir.cwd().createDirPath(io, d);
    try Dir.cwd().writeFile(io, .{ .sub_path = job.header, .data = hbuf.items });

    const impl_inc = try extractImplBlocks(alloc, src);
    var ibuf: std.ArrayList(u8) = .empty;
    try ibuf.print(alloc, "/* generated by build.zig from {s}: do not edit */\n", .{std.fs.path.basename(job.defn)});
    const hdir = std.fs.path.dirname(job.header) orelse "";
    const idir = std.fs.path.dirname(job.impl) orelse "";
    if (std.mem.eql(u8, hdir, idir)) {
        try ibuf.print(alloc, "#include \"{s}\"\n", .{std.fs.path.basename(job.header)});
    } else {
        try ibuf.print(alloc, "#include <{s}/{s}>\n", .{ framework, std.fs.path.basename(job.header) });
    }
    try ibuf.appendSlice(alloc, "#include <IOKit/IOReturn.h>\n");
    try ibuf.appendSlice(alloc, "#include <DriverKit/OSAction.h>\n");
    for (impl_inc) |blk| try ibuf.appendSlice(alloc, blk);
    if (job.guard_expr) |guard| try ibuf.print(alloc, "\n#if {s}\n", .{guard});
    try ibuf.appendSlice(alloc, "\n");
    var impl_body = impl_out.buf.items;
    if (std.mem.endsWith(u8, impl_body, "\n\n")) impl_body = impl_body[0 .. impl_body.len - 1];
    try ibuf.appendSlice(alloc, impl_body);
    if (job.guard_expr) |guard| try ibuf.print(alloc, "\n#endif /* {s} */\n", .{guard});
    if (std.fs.path.dirname(job.impl)) |d| try Dir.cwd().createDirPath(io, d);
    try Dir.cwd().writeFile(io, .{ .sub_path = job.impl, .data = ibuf.items });
}
