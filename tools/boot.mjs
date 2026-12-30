import fs from "node:fs";
import { Machine } from "/home/alarm/src/xnu-wasm/host/xnu_core.mjs";
const kernel = fs.readFileSync(
  process.env.KERNEL || "/home/alarm/src/xnu-wasm/zig-out/bin/xnu.wasm",
);
const initrdPath =
  process.env.INITRD || "/home/alarm/src/xnu-wasm/vendor/build/rootfs.cpio.zst";
const initrd = new Uint8Array(fs.readFileSync(initrdPath));
const m = new Machine({
  kernel,
  initrd,
  memMB: Number(process.env.MEM_MB || 256),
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
