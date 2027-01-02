#set document(title: "Wombat4 Server Toolkit (wombat-serv): Pure LiveView, BEAM/OTP & PostgreSQL")
#set page(margin: (x: 2.1cm, y: 2.1cm), numbering: "1")
#set text(
  font: ("Libertinus Serif", "STIX Two Text", "Symbola", "Noto Sans Symbols 2", "Noto Sans Math"),
  size: 10.5pt,
)
#show raw: set text(
  font: ("DejaVu Sans Mono", "Noto Sans Mono", "Symbola", "Noto Sans Symbols 2", "Noto Sans Math"),
)
#show raw.where(block: true): it => block(
  fill: luma(246),
  stroke: 0.5pt + luma(215),
  inset: 8pt,
  radius: 4pt,
  width: 100%,
  text(size: 8.8pt, it),
)
#set heading(numbering: "1.1")

#align(center)[
  #text(size: 18pt, weight: "bold")[Wombat4 Server Toolkit (`wombat-serv`)]
  #v(0.3em)
  #text(size: 10.5pt, style: "italic", fill: luma(80))[
    Pure Wombat4 LiveView, BEAM/OTP Supervision & Real-Time PostgreSQL Integration
  ]
]
#v(0.6em)

= Architecture & Division of Labor

Rather than rewriting battle-tested database and telecom infrastructure from scratch, `wombat-serv` (companion repository to core `wombat`, compiled via `-I wlib` with zero Python and zero external Hex dependencies) combines three engines whose core semantics align almost one-to-one:

#text(size: 9.2pt)[
#table(
  columns: (1.05fr, 0.85fr, 1.85fr, 1.05fr),
  inset: 5pt,
  align: left,
  table.header([*Layer*], [*Engine*], [*Wombat4 Abstraction*], [*Files*]),
  [*Reactive Web UI & Domain Logic*],
  [Native *Wombat4* (C99 compiled)],
  [Pure `LiveApp` state machine (`mount`/`handleEvent`/`render`), `+`/`~` multi-clause dispatch, XSS-safe `VNode` `DisjointUnion`, path-addressed `VPatch` diffing, TLA+ `check-tla`],
  [`wlib/serv/vdom.wh`, `diff.wh`, `live.wh`, `transport.wh`, `client/wombat_live.js`],
  [*Massive Client Concurrency & Fault Recovery*],
  [*BEAM / OTP* (Elixir stdlib)],
  [OTP `Supervisor` + `DynamicSupervisor` isolating each client WebSocket + native Wombat4 OTP `Port`; `PubSub` fanout; `Process.send_after` timers],
  [`beam/wombat_live_server.exs`],
  [*Durable Storage, ACID & PubSub*],
  [*PostgreSQL* (`libpq`)],
  [Typed `PgTable` DDL schemas, parameterized `$1, $2` queries (`PQexecParams`), `~>` failure on 0 rows (no `NULL`), `ActionStream(PgRow)` cursors, ACID `pgTx` rollback, `LISTEN`/`NOTIFY`],
  [`c_src/wombat_pg.c`, `wlib/serv/pg.wh`],
)
]

This separation preserves Wombat4's foundational purity boundary: core `wombat` stays completely free of `-lpq` and web dependencies, all LiveView state transitions and DOM diffing remain pure and deterministically replayable inside the small Topos, and every external side effect (SQL writes, PubSub broadcasts, timers, redirects) crosses an explicit declarative boundary.

= Pure Wombat4 LiveView Core (`wlib/serv/`)

Including `%/include serv.wh` (with `-I wlib` passed to `../wombat/build/wombat_c`) brings in the complete pure LiveView and PostgreSQL toolkit with zero operator overrides against strict `wombat.wh`.

== Typed, XSS-Safe Virtual DOM (`wlib/serv/vdom.wh`)

HTML trees are represented by the tagged sum type `VNode`:

```wombat
`VAttr = < : `name : String; `val : String; >;
`VElemData = < : `tag : String; `key : String; `attrs : List(VAttr); `children : List(Any); >;
`VNode = DisjointUnion(.vText -> String, .vElem -> VElemData, .vRawHtml -> String);
```

- *XSS safety by construction:* `VNode.vText(s)` (`vText`) is unconditionally HTML-escaped (`&`, `<`, `>`, `"`, `'`) during SSR (`vdomRenderHtml`) and inserted via `document.createTextNode` on the client. Unescaped markup requires an explicit `VNode.vRawHtml(s)` boundary.
- *LiveView event attributes:* `wClick("inc")`, `wSubmit("add")`, `wChange("edit")`, `wKey("k")`, and `wVal("id", idS)` attach `data-w-*` attributes recognized by `client/wombat_live.js`.
- *Ergonomic builders & SSR:* Standard HTML constructors (`hMain`, `hSection`, `hDiv`, `hH1`, `hP`, `hForm`, `hInput`, `hButton`, `hUl`, `hLi`, `hSpan`, `hStrong`, `hSmall`, `hCode`) and `vKeyed` compose cleanly. `vdomRenderHtml` respects HTML5 void elements (`input`, `br`, `hr`, `img`, `meta`, `link`, ...), and `vnodeToJson` serializes subtrees for wire patches via `wombat.std.json`.

== Path-Addressed Tree Diffing (`wlib/serv/diff.wh`)

`vdomDiff` computes minimal path-addressed patches (`List(VPatch)`) between an old and new `VNode`:

```wombat
`VPatch = DisjointUnion(
  .pReplace -> VNodeAt,        # replace node at path
  .pSetText -> VTextAt,        # update text node content in place
  .pSetAttr -> VAttrChange,    # add or update attribute
  .pRemoveAttr -> VAttrRemove, # remove stale attribute
  .pInsertChild -> VInsertChild,
  .pRemoveChild -> VRemoveChild,
  .pMoveChild -> VMoveChild    # reorder keyed child (fromIdx -> toIdx)
);
```

- *Single-pass $O(N)$ diff & keyed child reconciliation:* `vdomDiff` walks old and new trees in one pass (skipping `Map` allocation on attribute-free elements and avoiding redundant top-down `vnodeEq` traversals). When sibling elements carry unique `VElemData.key` values (`vKeyed`), `vdomDiff` performs keyed reconciliation (emitting minimal `pRemoveChild`, `pMoveChild`, and `pInsertChild` ops — e.g., 1 patch for prepending, head-deleting, or moving an item to the front of a list) while `client/wombat_live.js` applies `"move"` via `moveBefore` (preserving DOM focus/state) with atomic `insertBefore` fallback.
- *Round-trip invariant:* Both `vdomDiff` and `vdomApply` are implemented purely (using private `local` accumulators promoted automatically from `~>>` to pure `=>>` by Local Effect Encapsulation) and satisfy the fundamental law verified across unkeyed and keyed transforms in `tests/test_live.w`:
  $ forall "old", "new" : "VNode". quad "vnodeEq"("vdomApply"("old", "vdomDiff"("old", "new")), "new") = "Bool.true" $

== Pure State Machine, `+`/`~` Dispatch & Declarative Effects (`wlib/serv/live.wh`)

Every LiveView application is packaged as a small `Structure`:

```wombat
`LiveApp = < : `title : String; `mount : Any; `handleEvent : Any; `render : Any; >;
```

- *Idiomatically Wombat4 event routing:* `onEvent(name, fn)` creates a partial closure matching `ev.name = name`. Independent handlers compose via Wombat4's commutative combine `+` (statically/dynamically requiring agreement on overlapping inputs) with an ordered fallback `~ liveNoOp`:
  ```wombat
  `counterHandle = (onInc + onDec + onToggleLock + onReset + onPubSubSync) ~ liveNoOp;
  ```
- *Declarative `LiveEffect`s:* Instead of mutating sockets or databases inside `handleEvent`, handlers return `(nextState, effects)` where each effect is a `LiveEffect` variant:
  - `fxBroadcast(topic, event, payload)` — fan out across live BEAM sessions,
  - `fxSchedule(delayMs, event)` — schedule a delayed self-event via BEAM `Process.send_after`,
  - `fxRedirect(url)` — client navigation,
  - `fxSql(sql, args)` / `fxPgExec(sql, params)` — parameterized PostgreSQL execution,
  - `fxPgNotify(channel, payload)` — real PostgreSQL `pg_notify($1, $2)` broadcast.
- *Deterministic replay & SSR:* `liveMount`, `liveStep`, `liveRenderPage` (full HTML5 document with base CSS + `/wombat_live.js`), `liveStepJson`, and `liveRunScript` allow testing entire multi-step user journeys (including double-click attacks) purely without opening a socket.

== Stdio OTP `Port` Worker & Browser Shim (`transport.wh`, `wombat_live.js`)

Calling `liveServeStdio(MyLiveApp)` turns any `LiveApp` into a compiled native C99 executable speaking newline-delimited JSON over stdin/stdout (`readStdinLine` / `writeStdout`):

#text(size: 8.6pt)[
#table(
  columns: (0.45fr, 1.35fr, 1.45fr),
  inset: 4.5pt,
  table.header([*Op*], [*Request (BEAM $arrow$ Wombat4)*], [*Response (Wombat4 $arrow$ BEAM)*]),
  [`mount`], [`{"op": "mount", "params": {...}}`], [`{"type": "mounted", "seq": 0, "html": "...", "body": "..."}`],
  [`event`], [`{"op": "event", "name": "inc", "params": {...}}`], [`{"type": "patch", "seq": 1, "ops": [...], "effects": [...]}`],
  [`info`], [`{"op": "info", "topic": "...", "event": "...", "payload": "..."}`], [`{"type": "patch", "seq": 2, "ops": [...], "effects": [...]}`],
  [`ping` / `quit`], [`{"op": "ping"}` / `{"op": "quit"}`], [`{"type": "pong"}` / `{"type": "bye"}` + clean exit],
)
]

On the browser side, `client/wombat_live.js` (~120 lines of zero-dependency vanilla JS) connects to `/live/ws` (forwarding `location.search` query parameters), captures delegated `click`, `submit` (`FormData`), and `input` events on `data-w-*` attributes, sends JSON event frames, and applies incoming `VPatch` arrays directly to `#wombat-live-root`.

= BEAM/OTP Supervision & WebSocket Server (`beam/wombat_live_server.exs`)

`beam/wombat_live_server.exs` runs directly on standard Elixir/OTP (verified on Elixir 1.20 / OTP 27 with built-in `JSON`, zero Hex packages) using a high-concurrency `:one_for_one` OTP supervision tree:

```
WombatLive.Supervisor (:one_for_one)
 ├── WombatLive.PubSub            (Partitioned Registry OR distributed OTP `:pg` across BEAM nodes)
 ├── WombatLive.ClusterConnector  (optional peer auto-connect for `--cluster-peers`)
 ├── WombatLive.WorkerShard / NIF (N multiplexed %^secure OS workers OR Zero-Pipe pinned-thread NIF)
 ├── WombatLive.PgConn / PgPool   (:primary + optional :replica read/write split w/ PQprepare & coalescing)
 ├── WombatLive.PgListener        (optional GenServer + `wombat_pg --listen` poll() Port)
 ├── WombatLive.SessionSup        (DynamicSupervisor w/ max_children 503 backpressure)
 └── WombatLive.Acceptor          (A concurrent `:gen_tcp.accept` tasks, backlog=1024)
```

- *Multiplexed worker pool, Zero-Pipe NIF, hibernation & recycling:* `wlib/serv/transport.wh` maintains a `Map(String, LiveSession)` keyed by `"sid"` (`mount`/`event`/`info`/`render`/`close`/`stats`), routed lock-free via `:erlang.phash2(sid, N)` across either `N` persistent Wombat4 OS workers (`--worker`) or `N` pinned-thread in-process BEAM NIF shards (`--worker-nif`, `c_src/wombat_nif_live.c` + `makeMuxLiveHost`, preserving 100% thread-local Perceus slab reuse with non-blocking `enif_send` replies and zero OS pipes). Idle sessions evict their worker state & hibernate their BEAM GenServer (`--ws-hibernate-ms`), waking transparently with a `resync` frame; OS workers can also recycle automatically when `VmRSS` exceeds `--worker-max-rss-mb`.
- *Multi-node BEAM `:pg` clustering & read/write PostgreSQL split:* Launching distributed BEAM nodes (`--sname`/`--name`, `--pubsub-backend pg`, `--cluster-peers`) enables transparent cross-node LiveView & `/live/relay` PubSub via OTP `:pg` process groups. `WombatLive.PgPool` executes WebSocket DB effects asynchronously off the `Session` process, splits read-only `fxPgQuery` reloads onto an optional `--pg-read-dsn` `:replica` pool (with single-flight coalescing preventing $N$-way DB storms), keeps writes/transactions/batches strictly ordered on `:primary`, caches prepared statements (`PQprepare`/`PQexecPrepared`, or `--pg-no-prepare` for legacy PgBouncer pools), and pairs with `deploy/pgbouncer.ini`.
- *HTTP/1.1 keep-alive, gzip, hybrid WASM relay, Prometheus `/metrics` & edge proxies:* Serves `GET /` (pooled SSR), `GET /wombat_live.js` (pre-gzipped `:zlib.gzip/1`, `ETag` / `304`, HTTP/1.1 keep-alive), `GET /health`, `GET /stats`, `GET /metrics` (lock-free `:counters` Prometheus exposition with worker step latency histogram buckets, RSS, queue depth, PG wait/coalescing stats, and cluster node count), `GET /live/ws` (zero-decode fast path on `"effects":[]`, `Origin` checks, `:crypto.exor/2` unmasking, Ping/Pong idle reaping, token-bucket rate limiting, HMAC-SHA256 cookies, `?resync=1` reconnect), and `GET /live/relay` (hybrid WASM PubSub relay using 0 Wombat worker sessions), paired with `deploy/{Caddyfile,nginx.conf,pgbouncer.ini}`.

= PostgreSQL Integration (`c_src/wombat_pg.c`, `wlib/serv/pg.wh`)

== Zero-UB C99 `libpq` Driver (`c_src/wombat_pg.c`)

Compiled to `build/wombat_pg` with `-std=c99 -O2 -Wall -Wextra -Werror -lpq` (32 KB native binary, zero external JSON libraries), `wombat_pg` supports three modes:

1. *Persistent OTP `Port` (`--dsn ...`):* Keeps a live `PGconn *` open, executing parameterized `query` (`PQexecParams`), atomic `tx` (`BEGIN` / `COMMIT` with guaranteed `ROLLBACK` on any error), `notify` (`SELECT pg_notify($1, $2)`), and `listen_once`.
2. *Continuous `LISTEN` daemon (`--dsn ... --listen ch1,ch2`):* Validates every channel name strictly against `[a-zA-Z_][a-zA-Z0-9_]*`, runs `LISTEN`, and sleeps in `poll(PQsocket(conn), STDIN_FILENO)` with zero CPU burn, immediately streaming `{"type":"notify","channel":...,"payload":...}` lines to BEAM's `WombatLive.PgListener` (and exiting cleanly on stdin EOF).
3. *One-shot CLI (`--dsn ... --req-file in.json --out-file out.json`):* Allows standalone Wombat4 binaries to run parameterized `libpq` queries without shell escaping or argv length limits.

== Wombat4 PostgreSQL Library (`wlib/serv/pg.wh`)

- *Typed table schemas & DDL:* `PgTable` and `PgCol` (`pgColSerialPk`, `pgColText`, `pgColUniqueText`, `pgColInt`, `pgColCheckInt`, `pgColBool`) generate `CREATE TABLE IF NOT EXISTS ...` SQL via `pgCreateTableSql` (automatically promoted to pure `=>>`).
- *SQL-injection-proof parameterized queries:* `pgStmt(sql, params)` binds all values out-of-band via `PQexecParams` (`$1, $2, ...`), verified in `tests/test_pg.w` with the hostile payload `"O'Reilly'; DROP TABLE accounts; --"`.
- *Failure instead of `NULL`:* `pgQueryOne : (PgConn * PgStmt) ~> PgRow` fails cleanly (narrows to `Empty`) when zero rows match, composing naturally with `~` fallback. `pgRowStr`, `pgRowInt`, and `pgRowBool` similarly fail on SQL `NULL` or parse errors.
- *Lazy `ActionStream(PgRow)` cursors:* `pgStream(conn, stmt)` returns an `ActionStream(PgRow)` consumed directly with #raw("for `row in pgStream(conn, stmt) do ... od").
- *ACID `pgTx` mapped to Wombat4 `~>`:* #raw("pgTx(conn, { PgTx`tx ~> ... })") stages statements via `txAdd`. If any Wombat4 guard inside the `~>` block fails, nothing is committed; if Postgres rejects any statement (e.g. a `CHECK (balance >= 0)` or `UNIQUE` violation), `wombat_pg` executes `ROLLBACK` and `pgTx` fails cleanly so a surrounding `~` branch handles it.

= Formal Verification (`%^secure`, `verify-laws`, `check-tla`) & WebAssembly

Because `wlib/serv/core.wh` (`vdom`, `diff`, `pg_schema`, `live`) is 100% pure, zero-`static`, and zero-I/O, it integrates natively with Wombat4's Opt-In Secure Mode (`%^secure` / `--secure`):

- *Hardened `LAWS.wh` / `PROOF.w` contracts:* `examples/serv_core_laws/` and `examples/checkout_laws/` pass `wombat_c -I wlib verify-laws --secure`, locking down `PolicyCap(io(∅), noStatic, noEvil, noExtern)`, `omega` conservation/monotonicity laws, separation symmetry (`Disjoint%`), `Unchanged%` frame conditions, safety (`CheckoutNoDoubleCharge%`, `CheckoutAuthGuard%`), liveness (`CheckoutSettles%`), and stuttering refinement (`CheckoutRefinesAbs%`: concrete UI state machine refines `AbsCheckoutSpec`), alongside `check-prop` fuzzing, `wombat-wi-v2` SHA-256 manifests (`emit-wi`/`check-wi`), and `-O0` vs `-O2` `validate-opt --secure`.
- *Zero-authority BEAM workers (`PortCap` + `fxPgQuery`/`fxPgTx`):* All live workers (`counter_worker.w`, `checkout_worker.w`, `todos_pg_worker.w`) include `%/include serv/secure.wh` + `%^secure` and hold only `PortCap` (`liveServePort`). Database reads/transactions flow through BEAM's persistent `WombatLive.PgWorker` (`db_reply`) with zero worker `runCmd` or `/tmp` files, while untrusted browser inputs (`Untrusted` -> `validate*`), HMAC-SHA256 `HttpOnly` sessions, WebSocket `Origin`/size guards, and `.client` vs `.server` event separation enforce trust boundaries end to end.
- *Client-side WebAssembly (`emcc -DWOMBAT_NO_MAIN -DWOMBAT_EMBEDDED`):* `examples/counter_wasm.w` + `c_src/wombat_wasm_live.c` compile pure `%^secure` LiveViews directly into browser `.wasm` driven by `WombatLive.connectWasm` in `client/wombat_live.js` (`make serve-wasm-demo`).

`make test` (`tests/run_tests.sh`) runs the full automated zero-Python verification suite covering `--secure` static checks (positive & negative), 0-warning linting, `check-tla`, `verify-laws --secure`, `check-prop`, `emit-wi`/`check-wi`, `validate-opt --secure`, `build-sep`, deterministic `simPortCap` & `Secret`/`ProtocolSpec`/`Saga` tests, live BEAM/OTP WebSocket + HMAC/Origin/spoof-guard tests, ephemeral PostgreSQL 18 `libpq` + zero-authority `LISTEN`/`NOTIFY` + `psql` push tests, and Emscripten WASM + Node.js execution.

#pagebreak()
#set heading(numbering: none)
= Appendix A: Future Plans & Path to Production

The three pillars above establish a complete, formally verified, end-to-end working stack. Taking `wombat-serv` from prototype to high-throughput production service centers on five focused upgrades.

== A.1 Zero-Fork Persistent DB Reads & Connection Pooling

*Current limitation:* Declarative writes (`fxPgExec` / `fxPgNotify`) already flow through BEAM's persistent `WombatLive.PgWorker` `libpq` `Port`, but reads inside `examples/todos_pg_worker.w` (`loadTodos` via `wlib/serv/pg.wh`) still invoke `wombat_pg` via `runCmd` with temporary JSON files on every `mount` and `NOTIFY`.

*Planned upgrade:*
1. *Declarative `fxPgQuery` request/reply effect:* Extend `LiveEffect` with `fxPgQuery(reqId, sql, params)` (and `mount` async-load or synchronous worker callback over the existing stdio `Port`), so the Wombat4 worker never calls `runCmd` during live request handling. BEAM executes the query on a persistent `libpq` connection and delivers the resulting rows back as `{"op":"db_reply","reqId":...,"rows":[...]}` on the same `Port`.
2. *Supervised `PgPool`:* Replace the single `WombatLive.PgWorker` with a small supervised pool of $N$ persistent `wombat_pg` `Port`s (checkout/checkin via an OTP `GenServer` queue), enabling concurrent SQL execution across thousands of WebSocket sessions with sub-millisecond latency and zero fork/exec overhead.
3. *Prepared statements & binary pooling:* Support `PQprepare` / `PQexecPrepared` inside `c_src/wombat_pg.c` keyed by query name for hot OLTP paths, plus optional streaming cursors (`DECLARE ... CURSOR` / `FETCH N`) for multi-million-row exports.

== A.2 Multi-Route `LiveRouter`, Sessions, Authentication & Live Navigation

*Current limitation:* `beam/wombat_live_server.exs` mounts a single `LiveApp` at `/`.

*Planned upgrade:*
1. *Declarative Wombat4 `LiveRouter`:* Define routes in Wombat4 as a typed table mapping URL patterns (`/`, `/todos`, `/orders/:id`, `/api/health`) to `LiveApp` modules or stateless JSON HTTP handlers, with typed path-parameter extraction (`id : Nat`) and 404/405 fallback via `~`.
2. *Signed `HttpOnly` sessions & CSRF protection:* Issue HMAC-SHA256 signed session cookies in BEAM (`:crypto.mac(:hmac, :sha256, secret, payload)`), verify origin + CSRF tokens on WebSocket upgrade and `POST` routes, and pass verified `session` claims (e.g. `user_id`, roles) into Wombat4's `mount` `params` where TLA+-verified auth guards enforce access control.
3. *SPA-style live navigation (`pushState`):* Extend `fxRedirect` with `fxPushPatch(url)` / `fxLiveNavigate(url)` so switching between routes reuses the open WebSocket, swaps the active `LiveApp` state, updates `history.pushState`, and patches `#wombat-live-root` without a full page reload.

== A.3 Client Resilience, Form Ergonomics & Keyed DOM Reconciliation

*Current limitation:* `client/wombat_live.js` connects once without automatic reconnect, and `wlib/serv/diff.wh` currently replaces keyed elements on index mismatch rather than emitting DOM move instructions.

*Planned upgrade:*
1. *Automatic WebSocket reconnect & resync:* Add exponential backoff reconnection in `client/wombat_live.js` with a connection-status hook (`data-w-status`), automatically re-mounting on reconnect and syncing the full DOM snapshot so transient network drops or OTP worker restarts recover seamlessly without losing the user's page.
2. *Form input focus & state preservation:* Preserve active element focus, caret selection, and unsaved input text while patching surrounding DOM nodes, and add `data-w-debounce` / `data-w-throttle` attributes for live search inputs and clear-on-submit form handling.
3. *Keyed child reconciliation (`VPatch.pMoveChild`):* Upgrade `vdomDiff` in `wlib/serv/diff.wh` to match children sharing a non-empty `key` (via longest-increasing-subsequence / keyed map matching) and emit minimal `pMoveChild` / `pInsertChild` / `pRemoveChild` ops while preserving the strict `vdomApply(old, vdomDiff(old, new)) == new` round-trip law.

== A.4 Production BEAM/OTP Shell (Bandit, HTTP/2, TLS & Fault-Injection Tests)

*Current limitation:* `beam/wombat_live_server.exs` uses a compact hand-rolled `:gen_tcp` HTTP/1.1 + RFC 6455 parser so the repo runs 100% offline with zero Hex dependencies.

*Planned upgrade:*
1. *Optional Mix/Bandit production shell:* Keep `beam/wombat_live_server.exs` as the zero-dependency dev/test server, and add an optional `beam_prod/` Mix project built on *Bandit* + *WebSock* providing HTTP/2, TLS 1.3 (`:ssl`), graceful draining, WebSocket ping/pong keepalives, max-frame-size limits, and Prometheus/Telemetry metrics — driving the *exact same* compiled Wombat4 worker binaries with zero changes to Wombat4 application code.
2. *Fault-injection & chaos tests:* Add automated tests in `tests/run_tests.sh` that `kill -9` a live `SSRWorker`, `PgWorker`, `PgListener`, or client Wombat4 `Port` mid-session and verify that OTP restarts the supervisor child cleanly while unaffected WebSocket clients continue uninterrupted.
3. *Optional Dirty-CPU NIF fast path:* For ultra-low-latency pure Wombat4 kernels (e.g. high-frequency VDom diffing or `wombat-sciw` calculations invoked from web routes), expose an optional Erlang Dirty-CPU NIF wrapper around compiled zero-UB C99 Wombat4 functions while keeping stateful sessions isolated in Ports.

== A.5 Schema Migrations, `LAWS.wh` Contracts & Repository Polish

1. *Declarative schema diffing & migrations (`pgDiffSchema`):* Compare a Wombat4 `List(PgTable)` target schema against PostgreSQL's `information_schema` catalog to generate reviewed `ALTER TABLE` migration SQL (and fail safely on destructive column drops unless explicitly acknowledged), plus typed row-decoder generation from `Structure` definitions.
2. *Law-guarded server contracts (`LAWS.wh` / `PROOF.w`):* Add `wombat_c verify-laws` suites for server apps (e.g. `examples/checkout_laws/{LAWS.wh, PROOF.w}`) locking down non-negotiable business invariants (no double charge, conservation of ledger balances, auth guards, settlement liveness) against accidental weakening during refactoring.
3. *Companion-repo polish:* Add `.gitignore` (ignoring `build/` and local `pgdata/`), an `AGENTS.md` handoff guide mirroring `wombat` and `wombat-sciw`, and CI workflows running `make test` against ephemeral PostgreSQL on both Linux and macOS.
