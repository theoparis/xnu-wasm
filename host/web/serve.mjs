#!/usr/bin/env bun
// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Dev server for the browser demo. Serves the wasm64 kernel module, the
//! guest Mach-O and the web UI, and resolves guest file requests on demand:
//! local files under vendor/rootfs are served directly; anything else is
//! streamed from the remote IPSW with `ipsw extract --remote --files --ranged`
//! (HTTP Range requests, never downloading the whole IPSW).

import fs from "node:fs";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const root = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "../..",
);
const port = Number(process.env.PORT || 8087);
const ipswUrl = process.env.IPSW_URL || "";
const device = process.env.IPSW_DEVICE || "iPhone18,1";
const ipswBin = path.resolve(root, process.env.IPSW_BIN || "../ipsw/ipsw-cli");
const rootfs = path.resolve(
  root,
  process.env.ROOTFS_DIR || "vendor/rootfs/24C101__iPhone18,1",
);

const escapes = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

function localForGuest(guestPath) {
  const rel = guestPath.replace(/^\/+/, "");
  const local = path.resolve(rootfs, rel);
  if (!local.startsWith(rootfs + path.sep) && local !== rootfs) return null;
  return local;
}

function streamFromIpsw(guestPath, local) {
  if (!ipswUrl) return false;
  const rel = guestPath.replace(/^\/+/, "");
  const pattern = `^/${escapes(rel)}$`;
  const r = spawnSync(
    ipswBin,
    [
      "extract",
      "--remote",
      "--files",
      "--ranged",
      "--device",
      device,
      "--pattern",
      pattern,
      "-o",
      path.dirname(rootfs),
      ipswUrl,
    ],
    { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
  );
  if (r.status !== 0) {
    console.error(`ipsw ranged fetch failed for ${guestPath}: ${r.stderr}`);
    return false;
  }
  return fs.existsSync(local);
}

const kernelFile = path.resolve(
  root,
  process.env.KERNEL || "zig-out/bin/xnu.wasm",
);
const initrdFile = path.resolve(
  root,
  process.env.INITRD || "vendor/build/rootfs.cpio.zst",
);
const guestMachoFile = path.resolve(
  root,
  process.env.GUEST_MACHO || "vendor/build/zsh.macho",
);

const mime = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".mjs": "text/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".wasm": "application/wasm",
};

Bun.serve({
  port,
  hostname: "0.0.0.0",
  async fetch(req) {
    const url = new URL(req.url);
    if (url.pathname === "/ipsw-file") {
      const guestPath = url.searchParams.get("path") || "";
      const local = localForGuest(guestPath);
      if (!local) return new Response("bad path", { status: 400 });
      if (!fs.existsSync(local)) {
        if (!streamFromIpsw(guestPath, local)) {
          return new Response("not found", { status: 404 });
        }
      }
      return new Response(Bun.file(local));
    }
    if (url.pathname === "/xnu.wasm") {
      if (!fs.existsSync(kernelFile)) {
        return new Response("xnu.wasm not found; run `zig build xnu`", {
          status: 404,
          headers: { "content-type": "text/plain; charset=utf-8" },
        });
      }
      const f = Bun.file(kernelFile);
      return new Response(f, {
        headers: {
          "content-type": "application/wasm",
          "content-length": String(f.size),
          "cache-control": "no-store",
        },
      });
    }
    if (url.pathname === "/xnu_core.mjs") {
      return new Response(
        Bun.file(path.join(root, "host/xnu_core.mjs")),
        { headers: { "content-type": "text/javascript; charset=utf-8" } },
      );
    }
    if (url.pathname === "/initrd") {
      if (!fs.existsSync(initrdFile)) {
        return new Response("initrd not found; run `zig build initrd`", {
          status: 404,
          headers: { "content-type": "text/plain; charset=utf-8" },
        });
      }
      const f = Bun.file(initrdFile);
      return new Response(f, {
        headers: {
          "content-type": "application/zstd",
          "content-length": String(f.size),
          "x-initrd-name": path.basename(initrdFile),
          "cache-control": "no-store",
        },
      });
    }
    if (url.pathname === "/guest.macho") {
      if (!fs.existsSync(guestMachoFile)) {
        return new Response("guest.macho not found", { status: 404 });
      }
      return new Response(Bun.file(guestMachoFile));
    }
    let p = url.pathname === "/" ? "/index.html" : url.pathname;
    const file = path.resolve(root, "host/web", "." + p);
    if (!file.startsWith(path.join(root, "host/web"))) {
      return new Response("not found", { status: 404 });
    }
    if (!fs.existsSync(file)) return new Response("not found", { status: 404 });
    return new Response(Bun.file(file), {
      headers: {
        "content-type": mime[path.extname(file)] || "application/octet-stream",
      },
    });
  },
});

console.log(`xnu-wasm browser demo: http://localhost:${port}/`);
console.log(
  `kernel: ${path.relative(root, kernelFile)}${fs.existsSync(kernelFile) ? "" : " (missing; run zig build xnu)"}`,
);
console.log(
  `initrd: ${path.relative(root, initrdFile)}${fs.existsSync(initrdFile) ? ` (${(fs.statSync(initrdFile).size / (1024 * 1024)).toFixed(2)} MiB)` : " (missing; run zig build initrd)"}`,
);
console.log(
  `IPSW streaming: ${ipswUrl ? ipswUrl : "(disabled; set IPSW_URL)"}`,
);
