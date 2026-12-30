import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { Machine } from "../host/xnu_core.mjs";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const kernel = fs.readFileSync(
  process.env.KERNEL || path.join(root, "zig-out/bin/xnu.wasm"),
);
const initrdPath =
  process.env.INITRD || path.join(root, "vendor/build/rootfs.cpio.zst");
const initrd = new Uint8Array(fs.readFileSync(initrdPath));
const m = new Machine({
  kernel,
  initrd,
  memMB: Number(process.env.MEM_MB || 1024),
  bootargs: process.env.BOOTARGS || "",
  write: (fd, b) => fs.writeSync(1, b),
  exit: (c) => {
    fs.writeSync(2, Buffer.from(`\n[exit ${c}]\n`));
    process.exit(0);
  },
  log: (s) => fs.writeSync(2, s + "\n"),
});
setTimeout(
  () => {
    process.stderr.write("[timeout]\n");
    process.exit(0);
  },
  Number(process.env.TIMEOUT_MS || 15000),
);
if (process.stdin.isTTY) {
  process.stdin.setRawMode(true);
}
(async () => {
  for await (const chunk of Bun.stdin.stream()) {
    m.input(chunk);
  }
})();

await m.boot();
