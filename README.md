# wombat-serv — Pure Wombat4 LiveView, BEAM/OTP & PostgreSQL Stack

Companion repository to [wombat](../wombat) unifying **Wombat4** (pure LiveView VDom/diffing, typed SQL schemas, `ActionStream` cursors, `~>` ACID transactions, TLA+ model checking), **BEAM/OTP** (client sockets, supervision, PubSub, timers), and **PostgreSQL** (`libpq` `PQexecParams`, ACID `BEGIN`/`ROLLBACK`, `LISTEN`/`NOTIFY`).

## Quickstart: Run Live Wombat4 Web Apps in Your Browser

Requires `../wombat/build/wombat_c` (`make bootstrap` in `../wombat`), `elixir`, and `libpq` / PostgreSQL (zero Python, zero Hex packages!):

```bash
# 1. Persistent Real-Time Todos (Wombat4 + BEAM/OTP + PostgreSQL LISTEN/NOTIFY)
#    Auto-initializes a local dev Postgres DB in build/pgdata (or set DATABASE_URL).
#    Open two tabs at http://127.0.0.1:4000 — edits (and external `psql` NOTIFYs!)
#    sync live across all tabs and survive reloads!
make serve-todos-pg

# 2. Live Counter (2-tab BEAM PubSub sync, /?start=10 query mount)
make serve-counter

# 3. TLA+-Verified Checkout (auth guard, double-click guard, BEAM fxSchedule timer)
make serve-checkout
```

## Architecture (All 3 Pillars Implemented)

1. **Pure LiveView Core & TLA+ Verification (`wlib/serv/`)**
   - `wlib/serv/vdom.wh`: Typed, XSS-safe `VNode` (`DisjointUnion`), HTML escaping, SSR renderer `vdomRenderHtml`, event attributes (`wClick`, `wSubmit`, `wChange`, `wVal`).
   - `wlib/serv/diff.wh`: Path-addressed `VPatch` tree diff/apply obeying `vdomApply(old, vdomDiff(old, new)) == new` + JSON wire codec.
   - `wlib/serv/live.wh` & `wlib/serv/transport.wh`: Transport-independent `LiveApp`/`LiveSession`, `+`/`~` multi-clause event handlers (`onEvent`), declarative `LiveEffect`s, and stdio OTP `Port` loop (`liveServeStdio`).
   - `client/wombat_live.js`: ~120-line zero-dependency vanilla JS WebSocket + `VPatch` applier.
   - `examples/live_tla.w`: Mini-TLC (`check-tla`) verification of `CtrBoundSafe%`, `CheckoutNoDoubleCharge%`, `CheckoutAuthGuard%`, and `CheckoutSettles%`.
2. **PostgreSQL `libpq` Integration (`c_src/wombat_pg.c`, `wlib/serv/pg.wh`)**
   - `c_src/wombat_pg.c`: Zero-UB C99 `libpq` OTP `Port` & CLI driver (`PQexecParams`, `BEGIN`/`COMMIT`/`ROLLBACK`, `poll()`-driven `LISTEN`/`NOTIFY`).
   - `wlib/serv/pg.wh`: Typed `PgTable` schema & DDL generator (`pgCreateTableSql`), parameterized `PgStmt`, `pgQueryOne` (`~>` failure on 0 rows), `pgStream` (`ActionStream(PgRow)`), ACID `pgTx` (rollback on Wombat `~>` failure or Postgres constraint violation), `pgNotify`/`pgListenOnce`, and declarative LiveView effects (`fxPgExec`, `fxPgNotify`).
3. **BEAM/OTP HTTP + RFC 6455 WebSocket + Supervision Server (`beam/wombat_live_server.exs`)**
   - OTP `Supervisor` managing `WombatLive.PubSub`, `WombatLive.PgWorker`, `WombatLive.PgListener` (streaming Postgres `LISTEN/NOTIFY` to all browser tabs), `WombatLive.SSRWorker`, `WombatLive.SessionSup` (`DynamicSupervisor`), and `WombatLive.Acceptor`.

## Running the Full Test Suite

```bash
make test
```
