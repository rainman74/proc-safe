#!/usr/bin/env bash
# Standalone test for the proc-safe native child-observation binding on Linux.
# Usage:
#   ./test-tool-call.sh /path/to/proc-safe-native.node
#   PROC_SAFE_BIN=/path/to/proc-safe-native.node ./test-tool-call.sh
# Exit 0 and "All tool calls working" on success.

set -u

SCRIPT_PATH="$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")"
SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_PATH")" && pwd)"
BIN="${1:-${PROC_SAFE_BIN:-}}"

if [ -z "$BIN" ]; then
  for candidate in "$SCRIPT_DIR"/proc-safe-native*.node "$SCRIPT_DIR"/packages/linux-arm64-gnu/proc-safe-native.node; do
    [ -f "$candidate" ] && BIN="$candidate" && break
  done
fi

if [ -z "$BIN" ] || [ ! -f "$BIN" ]; then
  echo "ERROR: proc-safe native binary not found. Pass it as argument 1 or set PROC_SAFE_BIN."
  exit 2
fi

command -v node >/dev/null 2>&1 || { echo "ERROR: node not found"; exit 2; }


echo "== proc-safe test-tool-call =="
echo "host: $(uname -m) $(uname -r)  node: $(node -v)"
echo "binary: $(basename "$BIN")"
SHA="$(sha256sum "$BIN" | awk '{print $1}')"
echo "sha256: $SHA"
echo

TMP="$(mktemp -d "${TMPDIR:-/tmp}/proc-safe-test.XXXXXX")" || { echo "ERROR: mktemp"; exit 2; }
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/suite.mjs" <<'NODE'
import { createRequire } from "node:module";
import { spawn } from "node:child_process";
import { readFileSync, readdirSync } from "node:fs";
import { Worker } from "node:worker_threads";

const require = createRequire(import.meta.url);
const native = require(process.env.PROC_SAFE_BIN);
const results = [];
const add = (name, ok, detail = "") => results.push({ name, ok, detail });
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const self = process.pid;

const children = () => {
  const out = [];
  for (const name of readdirSync("/proc")) {
    if (!/^[0-9]+$/u.test(name)) continue;
    try {
      const stat = readFileSync(`/proc/${name}/stat`, "utf8");
      const rest = stat.slice(stat.lastIndexOf(")") + 2).split(" ");
      if (Number(rest[1]) === self) out.push({ pid: Number(name), state: rest[0] });
    } catch {}
  }
  return out;
};
const inspect = (pid) => {
  try { return { ok: true, value: native.inspectChildWaitState(pid) }; }
  catch (error) { return { ok: false, code: error?.code ?? "error" }; }
};
const aggregate = () => {
  try { return { ok: true, value: native.inspectChildWaitState() }; }
  catch (error) { return { ok: false, code: error?.code ?? "error" }; }
};

const hasCapability = typeof native.childObservationSupported === "function";
const supported = hasCapability ? native.childObservationSupported() : true;
add("child observation supported", supported === true, hasCapability ? String(supported) : "not exposed");
native.becomeChildSubreaper();

const idle = aggregate();
add("idle aggregate", idle.ok && idle.value.kind === "none", JSON.stringify(idle));

const sh = spawn("/bin/sh", ["-c", "sleep 30 & echo $!"], { stdio: ["ignore", "pipe", "ignore"] });
let out = "";
sh.stdout.setEncoding("utf8");
sh.stdout.on("data", (chunk) => { out += chunk; });
await new Promise((resolve) => sh.once("exit", resolve));
const pid = Number(out.trim());
add("tool-call descendant spawned", Number.isInteger(pid) && pid > 0, `pid=${pid}`);

await sleep(100);
const running = inspect(pid);
add("inspect running descendant", running.ok && running.value?.kind === "running", JSON.stringify(running));

try { process.kill(pid, "SIGKILL"); } catch {}

let drained = false;
let loops = 0;
let lastError = null;
for (; loops < 300; loops += 1) {
  for (const child of children()) {
    const state = inspect(child.pid);
    if (!state.ok) continue;
    if (state.value.kind === "exited") {
      try { native.reapChild(child.pid); } catch {}
    }
  }
  const agg = aggregate();
  if (!agg.ok) {
    if (agg.code !== "incomplete") { lastError = agg; break; }
    await sleep(20);
    continue;
  }
  if (agg.value.kind === "none") { drained = true; break; }
  await sleep(20);
}
add("drain with incomplete tolerance", drained, `loops=${loops}${lastError ? " err=" + lastError.code : ""}`);
add("no descendants left", children().length === 0, `count=${children().length}`);
add("no zombies among children", children().filter((c) => c.state === "Z").length === 0);

const worker = new Worker(new URL("./worker.mjs", import.meta.url), {
  workerData: { bin: process.env.PROC_SAFE_BIN },
});
const workerResult = await new Promise((resolve) => {
  worker.once("message", resolve);
  worker.once("error", (error) => resolve({ ok: false, code: String(error) }));
  setTimeout(() => resolve({ ok: false, code: "timeout" }), 10000);
});
await worker.terminate();
add("worker_threads child observation", workerResult.ok === true, JSON.stringify(workerResult));

for (const r of results) {
  console.log(`${r.ok ? "PASS" : "FAIL"}  ${r.name}${r.detail ? "  (" + r.detail + ")" : ""}`);
}
process.exit(results.every((r) => r.ok) ? 0 : 1);
NODE

cat > "$TMP/worker.mjs" <<'WORKER'
import { createRequire } from "node:module";
import { parentPort, workerData } from "node:worker_threads";
import { spawn } from "node:child_process";

const require = createRequire(import.meta.url);
const native = require(workerData.bin);
const child = spawn(process.execPath, ["-e", "setTimeout(() => {}, 3000)"], { stdio: "ignore" });
await new Promise((resolve) => setTimeout(resolve, 300));
let result;
try { result = { ok: true, value: native.inspectChildWaitState(child.pid) }; }
catch (error) { result = { ok: false, code: error?.code ?? "error" }; }
child.kill("SIGKILL");
parentPort.postMessage(result);
WORKER

echo "-- simulated tool calls --"
PROC_SAFE_BIN="$BIN" node "$TMP/suite.mjs"
NODE_RC=$?

echo
echo "== summary =="
echo "  simulated tool calls: see PASS/FAIL above"
if [ "$NODE_RC" -eq 0 ]; then
  echo "All tool calls working"
  exit 0
fi
echo "tool calls failed"
exit 1