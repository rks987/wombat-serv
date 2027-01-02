# Wombat4 Server Toolkit (`wombat-serv`) — Agent Handoff & Context

This repository (`/home/rks/sw/wombat-serv`) is the companion server, LiveView, PostgreSQL, and browser WebAssembly repository for core [Wombat4](../wombat) (`/home/rks/sw/wombat`).

---

## Architecture & Module Split (`%^secure` First)

`wombat-serv` separates its pure Topos LiveView/SQL core from thin capability shells so all BEAM LiveView workers and WASM apps pass `wombat_c -I wlib check --secure` with zero ambient `wombat.std.io`, zero `static` globals, and zero worker `runCmd`:

- **Pure `%^secure` Core (`%/include serv/core.wh`):**
  - `wlib/serv/vdom.wh`: Typed `VNode` (`DisjointUnion`), HTML escaping, tag/attribute-name validation (`isSafeHtmlTag`, `isSafeAttrName`, `isInlineEventAttr`), explicit `TrustedHtml` (`vTrustedHtml`) & `SafeUrl` (`validateSafeUrl` / `vHref`).
  - `wlib/serv/diff.wh`: Single-pass $O(N)$ path-addressed `VPatch` diff/apply with keyed child reconciliation (`VPatch.pMoveChild` / `"move"`) obeying `vdomApply(old, vdomDiff(old, new)) == new`.
  - `wlib/serv/pg_schema.wh`: Pure `PgTable`/`PgCol` DDL generator, `PgStmt` / `pgStmtSafe`, `PgFault`, total `Outcome` & `fails(PgFault)` row decoders, and BEAM `db_reply` JSON decoder (`pgDecodeReplyJson`).
  - `wlib/serv/live.wh`: Pure `LiveApp`/`LiveSession`, trust-separated `LiveEvent` (`.client` vs `.server`), `onClientEvent` / `onServerEvent` / `onPubSub` / `onPubSubEvent` / `onTimer` / `onDbReply`, taint-tracked `liveParamUntrusted` / `liveQueryUntrusted` (returning `Untrusted`), trusted `liveSessionClaim`, `LiveMountResult` (`liveMounted`), and declarative `LiveEffect`s (`fxPgExec`, `fxPgQuery`, `fxPgTx`, `fxPgNotify`, `fxBroadcast`, `fxSubscribe`, `fxUnsubscribe`, `fxSchedule`, `fxSafeRedirect`).
  - Locked by `examples/serv_core_laws/{LAWS.wh, PROOF.w}` with `PolicyCap(io(∅), noStatic, noEvil, noExtern)`.
- **`%^secure` Transport Shell (`%/include serv/secure.wh`):**
  - `wlib/serv/transport.wh`: `PortCap`-scoped multiplexed OTP Port loop (`liveServePort`, fuel-bounded `liveServePortBounded`) managing `Map(String, LiveSession)` keyed by `"sid"` (`mount`/`event`/`info`/`render`/`close`/`stats`), `LivePortProto` (`ProtocolSpec`), strict separation of untrusted `"params"` vs trusted `"session"`, `makeWasmLiveHost` for Emscripten WASM bridges, and `makeMuxLiveHost` for zero-pipe BEAM NIF shards.
- **Opt-Out Standalone CLI Driver (`%/include serv.wh`):**
  - `wlib/serv/pg.wh`: Legacy standalone `runCmd` driver (`pgConn`, `pgExec`, `pgQueryOne`, `pgStream`, `pgTx`, `pgNotify`, `pgListenOnce`) kept outside `core.wh` / `secure.wh` for standalone CLI scripts like `tests/test_pg.w`.
- **High-Concurrency Multi-Node Hardened BEAM/OTP Supervisor (`beam/wombat_live_server.exs`, `c_src/wombat_pg.c`, `c_src/wombat_nif_live.c`, `deploy/`):**
  - Hash-sharded `WombatLive.WorkerPool` supporting BOTH OS-Port multiplexed `%^secure` workers (`--worker`) AND optional Zero-Pipe Pinned-Thread BEAM NIF shards (`--worker-nif`, `c_src/wombat_nif_live.c`, 100% thread-local slab reuse + async `enif_send`), serving both WS sessions and stateless SSR `GET /` with RSS tracking & optional rolling worker recycling.
  - Dual-mode topic-scoped `PubSub` (`Registry` single-node or distributed OTP `:pg` process groups via `--pubsub-backend pg --cluster-peers ...`) and `WombatLive.PgPool` (`:primary` + optional `--pg-read-dsn` `:replica` read/write split of persistent `wombat_pg` `libpq` ports with `PQprepare` statement caching, `--pg-no-prepare` PgBouncer option, `statement_timeout`, async ordered batches, and single-flight coalescing of concurrent read-only `fxPgQuery` calls; `DATABASE_URL` passed via env, never argv, never sent to Wombat workers).
  - Lock-free `:counters` Prometheus `GET /metrics` endpoint (latency histograms, worker/PG/cluster/rate-limit gauges & counters), zero-decode fast path on empty-effects frames, idle session hibernation/eviction (`--ws-hibernate-ms`) with `resync` wake-up, HTTP/1.1 keep-alive + pre-gzipped static `/wombat_live.js` (`ETag`/`304`), `/live/relay` hybrid WASM PubSub endpoint (0 worker sessions), native `:crypto.exor/2` WS unmasking, Ping/Pong idle reaping, `max_children` 503 backpressure, per-session token-bucket rate limiting, `/stats` endpoint, HMAC-SHA256 signed `HttpOnly` `wombat_session` cookies, WebSocket `Origin` validation, 256 KiB WS frame / 512 KiB buffer limits, rejection of `"__"`-prefixed client events/params, and `deploy/{Caddyfile,nginx.conf,pgbouncer.ini}` production templates.
- **Emscripten WebAssembly Target (`c_src/wombat_wasm_live.c`, `examples/counter_wasm.w`, `client/wasm_demo.html`):**
  - Compiles any pure `%^secure` `LiveApp` returning `makeWasmLiveHost(...)` via `emit-c --secure` + `emcc -Oz -DWOMBAT_NO_MAIN -DWOMBAT_EMBEDDED` into browser `.js`/`.wasm` (served gzipped via `beam/wasm_demo_server.exs`) driven by `WombatLive.connectWasm` or `WombatLive.connectHybrid` in `client/wombat_live.js`.

---

## Common Commands

```bash
# Run full test suite (%^secure checks, lint, TLA+ Refines%, LAWS.wh, check-prop,
# emit-wi/check-wi, validate-opt, build-sep, BEAM WS + HMAC/Origin/Spoof guards,
# PostgreSQL 18 + zero-authority todos_pg_worker, and Emscripten WASM + Node.js)
make test

# Verify hardened %^secure LAWS.wh contracts
make verify-laws

# Run concurrent WebSocket load benchmarks
make bench-scale         # 500 simultaneous WS clients across 4 OS workers
make bench-nif           # 2000 simultaneous WS clients across 4 Zero-Pipe BEAM NIF shards
make bench-relay         # 2000 simultaneous Hybrid WASM Relay clients (0 worker sessions)

# Serve live apps in browser (http://127.0.0.1:4000)
make serve-todos-pg      # %^secure zero-authority Wombat4 + BEAM/OTP + PostgreSQL 18
make serve-counter       # %^secure 2-tab BEAM PubSub counter (OS Port pool)
make serve-counter-nif   # %^secure 2-tab BEAM PubSub counter (Zero-Pipe BEAM NIF)
make serve-checkout      # %^secure TLA+-verified checkout
make serve-wasm-demo     # Pure %^secure Wombat4 LiveView running inside browser WebAssembly
```

## Key Conventions

- Always read `.agents/skills/wombat4/SKILL.md` and `.agents/skills/wombat4-secure/SKILL.md` before authoring `%^secure` Wombat4 code.
- Keep `wlib/serv/core.wh` 100% free of `wombat.std.io`, `static(...)`, `needs(...)`, and unannotated partial arrows (`PolicyCap(io(∅), noStatic, noEvil, noExtern)`).
- Never accept browser-supplied event names starting with `"__"` or trust URL query parameters for authentication/DB config.
- After editing `docs/serv.typ`, recompile `docs/serv.pdf` via `typst compile docs/serv.typ docs/serv.pdf` if `typst` is installed.
