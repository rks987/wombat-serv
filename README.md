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
make serve-counter-nif   # Zero-pipe pinned-thread BEAM NIF transport (no OS worker processes!)

# 3. TLA+-Verified Checkout (%^secure HMAC session auth, timer spoof guard, double-click guard)
make serve-checkout

# 4. Pure Wombat4 in Browser WebAssembly (Emscripten -DWOMBAT_NO_MAIN -DWOMBAT_EMBEDDED)
#    Zero server round-trips — compiled Wombat4 runs in WASM and patches the DOM via VPatch!
make serve-wasm-demo
```

## Architecture

1. **Pure `%^secure` LiveView Core (`%/include serv/core.wh`)**
   - `wlib/serv/vdom.wh`: Typed, XSS-safe `VNode` (`DisjointUnion`), HTML escaping, tag & attribute-name validation, `TrustedHtml` (`vTrustedHtml`), and `SafeUrl` (`validateSafeUrl` / `vHref`).
   - `wlib/serv/diff.wh`: Single-pass $O(N)$ path-addressed `VPatch` tree diff/apply with keyed child reconciliation (`VPatch.pMoveChild` / `op: "move"` using `VElemData.key`) obeying `vdomApply(old, vdomDiff(old, new)) == new`.
   - `wlib/serv/pg_schema.wh`: Pure `PgTable` DDL generator (`pgCreateTableSql`), parameterized `PgStmt`/`pgStmtSafe`, `PgFault`, total `Outcome` & `fails(PgFault)` row decoders, and BEAM `db_reply` JSON decoding.
   - `wlib/serv/live.wh`: Pure `LiveApp`/`LiveSession`, trust-separated `LiveEvent` (`.client` vs `.server`), `onClientEvent` / `onServerEvent` / `onPubSub` / `onPubSubEvent` / `onTimer` / `onDbReply`, taint-tracked `liveParamUntrusted`/`liveQueryUntrusted` (`Untrusted`), trusted `liveSessionClaim`, `LiveMountResult`, and declarative `LiveEffect`s (`fxPgQuery`, `fxPgTx`, `fxPgExec`, `fxPgNotify`, `fxBroadcast`, `fxSubscribe`, `fxUnsubscribe`, `fxSchedule`, `fxSafeRedirect`).
   - Locked by `examples/serv_core_laws/` & `examples/checkout_laws/` under `verify-laws --secure` with `PolicyCap(io(∅), noStatic, noEvil, noExtern)`, `Unchanged%`, and stuttering refinement `Refines%`.
2. **`%^secure` Multiplexed `PortCap` Transport & Emscripten WASM Bridge (`%/include serv/secure.wh`)**
   - `wlib/serv/transport.wh`: Capability-scoped `liveServePort` & fuel-bounded `liveServePortBounded` using `PortCap` (`portReadUntrusted`, `portWriteLine`, testable offline with `simPortCap`), multiplexing `Map(String, LiveSession)` keyed by `"sid"` (`mount`/`event`/`info`/`render`/`close`/`stats`), `LivePortProto` (`ProtocolSpec`), `makeWasmLiveHost`, and `makeMuxLiveHost`.
   - `c_src/wombat_nif_live.c`, `examples/counter_nif.w`: Optional zero-pipe pinned-thread BEAM NIF (`--worker-nif build/counter_nif.so`) embedding `%^secure` Wombat4 directly inside BEAM with thread-local Perceus slab reuse and non-blocking `enif_send` replies.
   - `c_src/wombat_wasm_live.c`, `examples/counter_wasm.w`, `client/wasm_demo.html`, `client/wombat_live.js`: Compiles any pure `%^secure` `LiveApp` to size-optimized `.wasm` via `emcc -Oz -DWOMBAT_NO_MAIN -DWOMBAT_EMBEDDED` (served gzipped at ~245 KB via `beam/wasm_demo_server.exs`) and drives `VPatch` (`moveBefore` + fallback, auto-reconnect `resync`) via `WombatLive.connectWasm` or hybrid `WombatLive.connectHybrid` + BEAM `/live/relay` (0 server worker RAM).
3. **High-Concurrency Multi-Node BEAM/OTP Supervision, Edge & PostgreSQL 18 (`beam/wombat_live_server.exs`, `c_src/wombat_pg.c`, `deploy/`)**
   - OTP `Supervisor` managing `WorkerPool` (hash-sharded pool of `N` multiplexed Wombat4 OS workers OR zero-pipe `NifBridge` pinned threads serving both WS sessions and stateless SSR, with `VmRSS` tracking & optional rolling recycling `--worker-max-rss-mb`), dual-mode `PubSub` (partitioned `Registry` single-node OR distributed OTP `:pg` process groups across multi-node BEAM clusters via `--pubsub-backend pg --cluster-peers ...`), `PgPool` (`:primary` + optional `--pg-read-dsn` `:replica` read/write split of persistent `wombat_pg` `libpq` ports with `PQprepare` statement caching, `--pg-no-prepare` for legacy PgBouncer pools, `statement_timeout`, async ordered batches, and single-flight coalescing of concurrent read-only `fxPgQuery` reloads), `PgListener` (`poll()`-driven `LISTEN`/`NOTIFY`), `SessionSup` (`DynamicSupervisor` with `max_children` 503 cap), and pooled `Acceptor`s.
   - Lock-free `:counters`-backed Prometheus `GET /metrics` endpoint (active connections, worker sessions/queue depth/RSS, step duration histogram buckets, PG primary/replica pool wait & coalescing stats, cluster node count, rate-limited & 503 counters), zero-decode fast path on empty-effects frames, idle session hibernation/eviction (`--ws-hibernate-ms`) with transparent `resync` wake-up, HTTP/1.1 keep-alive + pre-gzipped static `/wombat_live.js` (`ETag`/`304`), `/live/relay` hybrid WASM endpoint, `:crypto.exor/2` WS unmasking, Ping/Pong idle reaping, per-session token-bucket rate limiting, HMAC-SHA256 `wombat_session` cookies, WebSocket `Origin` validation, and production templates (`deploy/Caddyfile`, `deploy/nginx.conf`, `deploy/pgbouncer.ini`).
   - Opt-out standalone CLI Postgres helper (`wlib/serv/pg.wh`) remains available via `%/include serv.wh` for non-BEAM scripts like `tests/test_pg.w`.

## Running the Full Test Suite & Concurrency Benchmarks

```bash
make test
make verify-laws
make bench-scale         # 500 simultaneous WS clients on 4 multiplexed Wombat4 OS workers
make bench-scale CLIENTS=2000 WORKERS=4
make bench-nif           # 2000 simultaneous WS clients on 4 Zero-Pipe BEAM NIF shards
make bench-relay         # 2000 simultaneous Hybrid WASM Relay clients (0 worker sessions!)
```
