#!/usr/bin/env node
// tests/test_wasm_live.mjs -- End-to-End Node.js Verification of Emscripten-Compiled Wombat4 WASM LiveView
//
// Usage:
//   node tests/test_wasm_live.mjs <path/to/counter_wasm.js>

import assert from "node:assert/strict";
import path from "node:path";
import { createRequire } from "node:module";

const wasmJsPath = process.argv[2];
if (!wasmJsPath) {
  console.error("Usage: node tests/test_wasm_live.mjs <path/to/counter_wasm.js>");
  process.exit(2);
}

const require = createRequire(import.meta.url);
const WombatCounterWasm = require(path.resolve(wasmJsPath));

const mod = await WombatCounterWasm();

const callInit = (paramsObj) =>
  JSON.parse(mod.ccall("w_wasm_live_init", "string", ["string"], [JSON.stringify(paramsObj)]));

const callStep = (frameObj) =>
  JSON.parse(mod.ccall("w_wasm_live_step", "string", ["string"], [JSON.stringify(frameObj)]));

const callBody = () =>
  mod.ccall("w_wasm_live_body", "string", [], []);

// 1. Mount with validated start query param
const mounted = callInit({ start: "10", "__session:user": "spoofed" });
assert.equal(mounted.type, "mounted");
assert.equal(mounted.seq, 0);
assert.ok(mounted.body.includes("<strong>10</strong>"), `unexpected body: ${mounted.body}`);

// 2. Client inc -> minimal VPatch updating count to "11"
const r1 = callStep({ op: "event", name: "inc", params: {} });
assert.equal(r1.type, "patch");
assert.equal(r1.seq, 1);
assert.ok(r1.ops.some((op) => op.op === "text" && op.v === "11"), `expected count 11 patch: ${JSON.stringify(r1)}`);

// 3. Client dec -> back to "10"
const r2 = callStep({ op: "event", name: "dec", params: {} });
assert.equal(r2.type, "patch");
assert.equal(r2.seq, 2);
assert.ok(r2.ops.some((op) => op.op === "text" && op.v === "10"));

// 4. Toggle lock, then inc -> 0 DOM ops!
const rLock = callStep({ op: "event", name: "toggle_lock", params: {} });
assert.equal(rLock.type, "patch");
const rBlocked = callStep({ op: "event", name: "inc", params: {} });
assert.equal(rBlocked.type, "patch");
assert.deepEqual(rBlocked.ops, [], `locked inc should produce 0 ops, got: ${JSON.stringify(rBlocked.ops)}`);

// 5. Reserved internal event spoofing from client -> rejected!
const rSpoof = callStep({ op: "event", name: "__pubsub:counter:updated", params: { payload: "999" } });
assert.equal(rSpoof.type, "error");
assert.ok(rSpoof.msg.includes("reserved internal event name"));

// 6. Unlock & reset -> count returns to 0
const rUnlock = callStep({ op: "event", name: "toggle_lock", params: {} });
assert.equal(rUnlock.type, "patch");
const rReset = callStep({ op: "event", name: "reset", params: {} });
assert.equal(rReset.type, "patch");
assert.ok(callBody().includes("<strong>0</strong>"), `expected reset count 0 in body: ${callBody()}`);

console.log("[wasm-live] Emscripten %^secure Wombat4 LiveView WASM Mount + VPatch + Lock + SpoofGuard OK");
