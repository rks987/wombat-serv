# Wombat4 Server Toolkit (`wombat-serv`) — Agent Handoff & Context

This repository (`/home/rks/sw/wombat-serv`) is the companion server, LiveView, PostgreSQL, and browser WebAssembly repository for core [Wombat4](../wombat) (`/home/rks/sw/wombat`).

---

## Architecture & Module Split (`%^secure` First)

`wombat-serv` separates its pure Topos LiveView/SQL core from thin capability shells so all BEAM LiveView workers and WASM apps pass `wombat_c -I wlib check --secure` with zero ambient `wombat.std.io`, zero `static` globals, and zero worker `runCmd`:

- **Pure `%^secure` Core (`%/include serv/core.wh`):**
  - `wlib/serv/vdom.wh`: Typed `VNode` (`DisjointUnion`), HTML escaping, tag/attribute-name validation (`isSafeHtmlTag`, `isSafeAttrName`, `isInlineEventAttr`), explicit `TrustedHtml` (`vTrustedHtml`) & `SafeUrl` (`validateSafeUrl` / `vHref`).
  - `wlib/serv/diff.wh`: Pure path-addressed `VPatch` diff/apply obeying `vdomApply(old, vdomDiff(old, new)) == new`.
  - `wlib/serv/pg_schema.wh`: Pure `PgTable`/`PgCol` DDL generator, `PgStmt` / `pgStmtSafe`, `PgFault`, total `Outcome` & `fails(PgFault)` row decoders, and BEAM `db_reply` JSON decoder (`pgDecodeReplyJson`).
  - `wlib/serv/live.wh`: Pure `LiveApp`/`LiveSession`, trust-separated `LiveEvent` (`.client` vs `.server`), `onClientEvent` / `onServerEvent` / `onPubSub` / `onTimer` / `onDbReply`, taint-tracked `liveParamUntrusted` / `liveQueryUntrusted` (returning `Untrusted`), trusted `liveSessionClaim`, `LiveMountResult` (`liveMounted`), and declarative `LiveEffect`s (`fxPgExec`, `fxPgQuery`, `fxPgTx`, `fxPgNotify`, `fxBroadcast`, `fxSchedule`, `fxSafeRedirect`).
  - Locked by `examples/serv_core_laws/{LAWS.wh, PROOF.w}` with `PolicyCap(io(∅), noStatic, noEvil, noExtern)`.
- **`%^secure` Transport Shell (`%/include serv/secure.wh`):**
  - `wlib/serv/transport.wh`: `PortCap`-scoped OTP Port loop (`liveServePort`, fuel-bounded `liveServePortBounded`), `LivePortProto` (`ProtocolSpec`), strict separation of untrusted `"params"` vs trusted `"session"`, and `makeWasmLiveHost` for Emscripten WASM bridges.
- **Opt-Out Standalone CLI Driver (`%/include serv.wh`):**
  - `wlib/serv/pg.wh`: Legacy standalone `runCmd` driver (`pgConn`, `pgExec`, `pgQueryOne`, `pgStream`, `pgTx`, `pgNotify`, `pgListenOnce`) kept outside `core.wh` / `secure.wh` for standalone CLI scripts like `tests/test_pg.w`.
- **Hardened BEAM/OTP Supervisor (`beam/wombat_live_server.exs`):**
  - Never passes `pg_dsn`/`pg_bin` into Wombat4 workers; executes `fxPgQuery`/`fxPgTx`/`fxPgExec`/`fxPgNotify` via persistent `WombatLive.PgWorker` (`DATABASE_URL` env, not argv) and streams `db_reply` back over the worker's OTP Port (hydrating both SSR `GET /` and WebSocket `/live/ws`).
  - HMAC-SHA256 signed `HttpOnly` session cookies (`wombat_session`), WebSocket `Origin` validation, 256 KiB WS frame / 512 KiB buffer limits, and rejection of `"__"`-prefixed client events/params.
- **Emscripten WebAssembly Target (`c_src/wombat_wasm_live.c`, `examples/counter_wasm.w`, `client/wasm_demo.html`):**
  - Compiles any pure `%^secure` `LiveApp` returning `makeWasmLiveHost(...)` via `emit-c --secure` + `emcc -DWOMBAT_NO_MAIN -DWOMBAT_EMBEDDED` into browser `.js`/`.wasm` driven by `WombatLive.connectWasm` in `client/wombat_live.js`.

---

## Common Commands

```bash
# Run full test suite (%^secure checks, lint, TLA+ Refines%, LAWS.wh, check-prop,
# emit-wi/check-wi, validate-opt, build-sep, BEAM WS + HMAC/Origin/Spoof guards,
# PostgreSQL 18 + zero-authority todos_pg_worker, and Emscripten WASM + Node.js)
make test

# Verify hardened %^secure LAWS.wh contracts
make verify-laws

# Serve live apps in browser (http://127.0.0.1:4000)
make serve-todos-pg      # %^secure zero-authority Wombat4 + BEAM/OTP + PostgreSQL 18
make serve-counter       # %^secure 2-tab BEAM PubSub counter
make serve-checkout      # %^secure TLA+-verified checkout
make serve-wasm-demo     # Pure %^secure Wombat4 LiveView running inside browser WebAssembly
```

## Key Conventions

- Always read `.agents/skills/wombat4/SKILL.md` and `.agents/skills/wombat4-secure/SKILL.md` before authoring `%^secure` Wombat4 code.
- Keep `wlib/serv/core.wh` 100% free of `wombat.std.io`, `static(...)`, `needs(...)`, and unannotated partial arrows (`PolicyCap(io(∅), noStatic, noEvil, noExtern)`).
- Never accept browser-supplied event names starting with `"__"` or trust URL query parameters for authentication/DB config.
- After editing `docs/serv.typ`, recompile `docs/serv.pdf` via `typst compile docs/serv.typ docs/serv.pdf` if `typst` is installed.
