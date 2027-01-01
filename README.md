# wombat-serv — %^secure Wombat4 LiveView, BEAM/OTP, PostgreSQL & WebAssembly Stack

Companion repository to [wombat](../wombat) unifying **Wombat4 (`%^secure` mode)** (pure LiveView VDom/diffing, `Untrusted`/`Secret`/`ProtocolSpec`, `PortCap`, typed SQL schemas, `LAWS.wh` + `PolicyCap`, TLA+ `Unchanged%`/`Refines%`), **BEAM/OTP** (hardened HTTP/WebSocket supervision, HMAC-SHA256 sessions, PubSub, timers, persistent `fxPgQuery`/`fxPgTx` `db_reply`), **PostgreSQL** (`libpq` `PQexecParams`, ACID `BEGIN`/`ROLLBACK`, `LISTEN`/`NOTIFY`), and **Emscripten WebAssembly** (pure Wombat4 LiveViews running directly in the browser).

## Quickstart: Run Live Wombat4 Web Apps in Your Browser

Requires `../wombat/build/wombat_c` (`make bootstrap` in `../wombat`), `elixir`, `libpq` / PostgreSQL, and optionally Emscripten (`~/emsdk`) + `node` for the WebAssembly target (zero Python, zero Hex packages!):

```bash
# 1. Persistent Real-Time Todos (%^secure Zero-Authority Wombat4 + BEAM/OTP + PostgreSQL 18)
#    Worker holds ONLY PortCap (zero runCmd, zero /tmp, zero DB credentials).
#    Auto-initializes a local dev Postgres DB in build/pgdata (or set DATABASE_URL).
make serve-todos-pg

# 2. Live Counter (%^secure 2-tab BEAM PubSub sync, validated /?start=10 query mount)
make serve-counter

# 3. TLA+-Verified Checkout (%^secure HMAC session auth, timer spoof guard, double-click guard)
make serve-checkout

# 4. Pure Wombat4 in Browser WebAssembly (Emscripten -DWOMBAT_NO_MAIN -DWOMBAT_EMBEDDED)
#    Zero server round-trips — compiled Wombat4 runs in WASM and patches the DOM via VPatch!
make serve-wasm-demo
```

## Architecture

1. **Pure `%^secure` LiveView Core (`%/include serv/core.wh`)**
   - `wlib/serv/vdom.wh`: Typed, XSS-safe `VNode` (`DisjointUnion`), HTML escaping, tag & attribute-name validation, `TrustedHtml` (`vTrustedHtml`), and `SafeUrl` (`validateSafeUrl` / `vHref`).
   - `wlib/serv/diff.wh`: Pure path-addressed `VPatch` tree diff/apply obeying `vdomApply(old, vdomDiff(old, new)) == new`.
   - `wlib/serv/pg_schema.wh`: Pure `PgTable` DDL generator (`pgCreateTableSql`), parameterized `PgStmt`/`pgStmtSafe`, `PgFault`, total `Outcome` & `fails(PgFault)` row decoders, and BEAM `db_reply` JSON decoding.
   - `wlib/serv/live.wh`: Pure `LiveApp`/`LiveSession`, trust-separated `LiveEvent` (`.client` vs `.server`), `onClientEvent` / `onServerEvent` / `onPubSub` / `onTimer` / `onDbReply`, taint-tracked `liveParamUntrusted`/`liveQueryUntrusted` (`Untrusted`), trusted `liveSessionClaim`, `LiveMountResult`, and declarative `LiveEffect`s (`fxPgQuery`, `fxPgTx`, `fxPgExec`, `fxPgNotify`, `fxBroadcast`, `fxSchedule`, `fxSafeRedirect`).
   - Locked by `examples/serv_core_laws/` & `examples/checkout_laws/` under `verify-laws --secure` with `PolicyCap(io(∅), noStatic, noEvil, noExtern)`, `Unchanged%`, and stuttering refinement `Refines%`.
2. **`%^secure` `PortCap` Transport & Emscripten WASM Bridge (`%/include serv/secure.wh`)**
   - `wlib/serv/transport.wh`: Capability-scoped `liveServePort` & fuel-bounded `liveServePortBounded` using `PortCap` (`portReadUntrusted`, `portWriteLine`, testable offline with `simPortCap`), `LivePortProto` (`ProtocolSpec`), and `makeWasmLiveHost`.
   - `c_src/wombat_wasm_live.c`, `examples/counter_wasm.w`, `client/wasm_demo.html`, `client/wombat_live.js`: Compiles any pure `%^secure` `LiveApp` to `.wasm` via `emcc -DWOMBAT_NO_MAIN -DWOMBAT_EMBEDDED` and drives the exact same `VPatch` applier via `WombatLive.connectWasm`.
3. **Hardened BEAM/OTP Supervision & PostgreSQL 18 (`beam/wombat_live_server.exs`, `c_src/wombat_pg.c`)**
   - OTP `Supervisor` managing `PubSub`, `PgWorker` (DSN via `DATABASE_URL` env, supporting `query`, atomic `tx`, `notify`), `PgListener` (`poll()`-driven `LISTEN`/`NOTIFY`), `SSRWorker` (DB-hydrated via `fxPgQuery`/`fxPgTx` `db_reply`), `SessionSup` (`DynamicSupervisor`), and `Acceptor`.
   - Enforces WebSocket `Origin` validation, 256 KiB WS frame / 512 KiB buffer caps, HMAC-SHA256 signed `HttpOnly` `wombat_session` cookies, and strict isolation of untrusted browser params/events from server-side channels.
   - Opt-out standalone CLI Postgres helper (`wlib/serv/pg.wh`) remains available via `%/include serv.wh` for non-BEAM scripts like `tests/test_pg.w`.

## Running the Full Test Suite

```bash
make test
make verify-laws
```
