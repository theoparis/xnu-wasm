// SPDX-License-Identifier: APSL-2.0
// Copyright (C) 2026 xnu-wasm contributors
//! Browser host for xnu.wasm using Machine from host/xnu_core.mjs
//! (WASI preview 1 + JSPI kernel threads + memory64).
//!
//! Terminal I/O is wired to xterm.js (when loaded) or a plain fallback
//! input line. Supports restarting the VM and booting with a user-uploaded
//! .cpio.zst rootfs archive.

import { Machine } from "/xnu_core.mjs";

const dotEl = document.getElementById("dot");
const statusEl = document.getElementById("status");
const rootfsInfoEl = document.getElementById("rootfs-info");
const termWrapEl = document.getElementById("term-wrap");
const fallbackOut = document.getElementById("out");
const fallbackInput = document.getElementById("input");
const btnRestart = document.getElementById("btn-restart");
const btnUpload = document.getElementById("btn-upload");
const btnResetRootfs = document.getElementById("btn-reset-rootfs");
const rootfsFileInput = document.getElementById("rootfs-file");
const dropOverlay = document.getElementById("drop-overlay");

const enc = new TextEncoder();

let term = null;
let fitAddon = null;
let machine = null;
let kernelMod = null;
let defaultInitrd = null;
let activeInitrd = { bytes: null, label: "none", isCustom: false };
let bootSeq = 0;
const pendingInput = [];

const params = new URLSearchParams(location.search);
const memMB = Number(params.get("memMB") || 1024);
const bootargs = params.get("bootargs") || "";

function formatBytes(n) {
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KiB`;
  return `${(n / (1024 * 1024)).toFixed(2)} MiB`;
}

function setStatus(text, state = "ok") {
  statusEl.textContent = text;
  statusEl.className = state === "ok" ? "" : state;
  dotEl.className = state;
}

function updateRootfsInfo() {
  if (activeInitrd.bytes) {
    const size = formatBytes(activeInitrd.bytes.length);
    const label = `rootfs: ${activeInitrd.label} (${size})`;
    rootfsInfoEl.textContent = label;
    rootfsInfoEl.title = label;
  } else {
    rootfsInfoEl.textContent = "rootfs: none";
    rootfsInfoEl.title = "No initrd loaded";
  }
  btnResetRootfs.hidden = !activeInitrd.isCustom;
}

function termWrite(text) {
  if (term) term.write(text);
  else if (fallbackOut) {
    fallbackOut.textContent += text;
    fallbackOut.scrollTop = fallbackOut.scrollHeight;
  }
}

function termReset() {
  if (term) term.reset();
  else if (fallbackOut) fallbackOut.textContent = "";
}

function pushInput(text) {
  const bytes = enc.encode(text);
  if (machine && !machine.exited) machine.input(bytes);
  else pendingInput.push(bytes);
}

function setupTerminal() {
  if (typeof window.Terminal === "function") {
    term = new window.Terminal({
      scrollback: 5000,
      cols: 80,
      rows: 24,
      convertEol: true,
      cursorBlink: true,
      allowProposedApi: true,
      theme: { background: "#0f1115" },
    });
    term.open(document.getElementById("terminal"));
    term.onData((data) => pushInput(data));
    if (typeof window.FitAddon === "function") {
      fitAddon = new window.FitAddon.FitAddon();
      term.loadAddon(fitAddon);
      fitAddon.fit();
      window.addEventListener("resize", () => fitAddon.fit());
    }
  } else {
    termWrapEl.classList.add("fallback-mode");
    if (fallbackInput) {
      fallbackInput.addEventListener("keydown", (e) => {
        if (e.key === "Enter") {
          pushInput(fallbackInput.value + "\n");
          fallbackInput.value = "";
        } else if (e.key.length === 1) {
          pushInput(e.key);
        } else if (e.key === "Backspace") {
          pushInput("\x7f");
        }
      });
    }
  }
}

function isZstd(bytes) {
  return (
    bytes.length >= 4 &&
    bytes[0] === 0x28 &&
    bytes[1] === 0xb5 &&
    bytes[2] === 0x2f &&
    bytes[3] === 0xfd
  );
}

async function bootMachine(banner = "") {
  if (!kernelMod) return;
  const id = ++bootSeq;

  if (machine) {
    machine.stop();
    machine = null;
  }
  pendingInput.length = 0;
  termReset();
  if (fitAddon) fitAddon.fit();
  if (banner) termWrite(banner);

  const dec = new TextDecoder();
  const m = new Machine({
    kernel: kernelMod,
    initrd: activeInitrd.bytes,
    memMB,
    bootargs,
    write: (_fd, bytes) => {
      if (id !== bootSeq) return;
      termWrite(dec.decode(bytes, { stream: true }));
    },
    exit: (code) => {
      if (id !== bootSeq) return;
      setStatus(`exited (${code})`, code === 0 ? "warn" : "err");
    },
    log: (s) => {
      if (id !== bootSeq) return;
      termWrite(`\r\n${s}\r\n`);
    },
  });
  machine = m;

  setStatus(
    activeInitrd.bytes ? `booting (${activeInitrd.label})…` : "booting…",
    "warn",
  );

  try {
    await m.boot();
    if (id !== bootSeq) {
      m.stop();
      return;
    }
    for (const bytes of pendingInput.splice(0)) m.input(bytes);
    if (!m.exited) setStatus("running", "ok");
    if (term) term.focus();
  } catch (e) {
    if (id !== bootSeq) return;
    setStatus("boot failed", "err");
    const msg =
      e && e.stack && !String(e.stack).startsWith(String(e))
        ? `${e}\n${e.stack}`
        : (e && e.stack) || e;
    termWrite(`\r\n${msg}\r\n`);
  }
}

async function loadRootfsFile(file) {
  if (!file) return;
  if (file.size === 0) {
    setStatus(`empty file: ${file.name}`, "err");
    return;
  }
  setStatus(`reading ${file.name}…`, "warn");
  const bytes = new Uint8Array(await file.arrayBuffer());
  let banner = "";
  if (!isZstd(bytes)) {
    banner = `[host] warning: ${file.name} does not start with zstd magic (28 b5 2f fd)\r\n`;
  }
  activeInitrd = { bytes, label: file.name, isCustom: true };
  updateRootfsInfo();
  if (kernelMod) {
    await bootMachine(banner);
  }
}

function setupControls() {
  btnRestart.addEventListener("click", () => {
    bootMachine();
  });

  btnUpload.addEventListener("click", () => {
    rootfsFileInput.click();
  });

  rootfsFileInput.addEventListener("change", () => {
    const file = rootfsFileInput.files && rootfsFileInput.files[0];
    rootfsFileInput.value = "";
    if (file) loadRootfsFile(file);
  });

  btnResetRootfs.addEventListener("click", () => {
    activeInitrd = defaultInitrd
      ? { bytes: defaultInitrd.bytes, label: defaultInitrd.name, isCustom: false }
      : { bytes: null, label: "none", isCustom: false };
    updateRootfsInfo();
    bootMachine();
  });

  let dragDepth = 0;
  window.addEventListener("dragenter", (e) => {
    if (!e.dataTransfer || !e.dataTransfer.types.includes("Files")) return;
    e.preventDefault();
    dragDepth++;
    dropOverlay.classList.add("active");
  });
  window.addEventListener("dragover", (e) => {
    if (!e.dataTransfer || !e.dataTransfer.types.includes("Files")) return;
    e.preventDefault();
    e.dataTransfer.dropEffect = "copy";
  });
  window.addEventListener("dragleave", () => {
    dragDepth = Math.max(0, dragDepth - 1);
    if (dragDepth === 0) dropOverlay.classList.remove("active");
  });
  window.addEventListener("drop", (e) => {
    e.preventDefault();
    dragDepth = 0;
    dropOverlay.classList.remove("active");
    const file = e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files[0];
    if (file) loadRootfsFile(file);
  });
}

async function main() {
  setupTerminal();
  setupControls();
  setStatus("loading xnu.wasm…", "warn");

  try {
    const [wasmRes, initrdRes] = await Promise.all([
      fetch("/xnu.wasm"),
      fetch("/initrd"),
    ]);
    if (!wasmRes.ok) {
      setStatus(`failed to load /xnu.wasm (${wasmRes.status})`, "err");
      if (wasmRes.status === 404) {
        termWrite("[host] xnu.wasm is missing — run `zig build xnu` and refresh.\r\n");
      }
      return;
    }

    const [wasmBytes, initrdBuf] = await Promise.all([
      wasmRes.arrayBuffer(),
      initrdRes.ok ? initrdRes.arrayBuffer() : Promise.resolve(null),
    ]);

    setStatus("compiling xnu.wasm…", "warn");
    kernelMod = await WebAssembly.compile(wasmBytes);

    let initBanner = "";
    if (initrdBuf) {
      const name = initrdRes.headers.get("x-initrd-name") || "rootfs.cpio.zst";
      defaultInitrd = { bytes: new Uint8Array(initrdBuf), name };
    } else if (initrdRes.status === 404) {
      initBanner =
        "[host] no default initrd found — run `zig build initrd` or upload a .cpio.zst file.\r\n";
    }
    if (!activeInitrd.isCustom) {
      activeInitrd = defaultInitrd
        ? { bytes: defaultInitrd.bytes, label: defaultInitrd.name, isCustom: false }
        : { bytes: null, label: "none", isCustom: false };
    }
    updateRootfsInfo();
    btnRestart.disabled = false;

    await bootMachine(initBanner);
  } catch (e) {
    setStatus("failed to load xnu.wasm", "err");
    termWrite(`\r\n${e && e.stack ? e.stack : e}\r\n`);
  }
}

main();
