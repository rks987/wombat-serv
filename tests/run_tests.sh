#!/usr/bin/env bash
# tests/run_tests.sh -- Zero-Python Native Test Suite for wombat-serv (Pure LiveView Core)

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

WOMBAT_DIR="${WOMBAT_DIR:-$ROOT/../wombat}"
BIN="$WOMBAT_DIR/build/wombat_c"
CORE_WLIB="$WOMBAT_DIR/wlib"
CORE_RT="$WOMBAT_DIR/runtime"
SERV_WLIB="$ROOT/wlib"

if [ ! -x "$BIN" ]; then
  echo "ERROR: $BIN not found. Run 'make bootstrap' in $WOMBAT_DIR first." >&2
  exit 1
fi

TMPD="$(mktemp -d /tmp/wombat_serv_test_XXXXXX)"
PGDATA_TMP=""
cleanup() {
  if [ -n "$PGDATA_TMP" ] && [ -f "$PGDATA_TMP/postmaster.pid" ]; then
    pg_ctl -D "$PGDATA_TMP" stop -m fast >/dev/null 2>&1 || true
  fi
  rm -rf "$TMPD"
}
trap cleanup EXIT

PASS=0
FAIL=0

ok() {
  PASS=$((PASS + 1))
  printf "  [PASS] %s\n" "$1"
}

fail() {
  FAIL=$((FAIL + 1))
  printf "  [FAIL] %s\n" "$1" >&2
  if [ -n "${2:-}" ]; then
    printf "         %s\n" "$2" >&2
  fi
}

assert_contains() {
  local label="$1" haystack="$2" needle="$3"
  if printf "%s" "$haystack" | grep -qF -- "$needle"; then
    ok "$label"
  else
    fail "$label" "expected substring: $needle"
  fi
}

echo "=== 1. Static Check (Topos Types, Memory, Totality, Effect Promotion) ==="
for f in tests/test_live.w tests/test_pg.w examples/counter_live.w examples/checkout_live.w examples/live_tla.w examples/counter_worker.w examples/checkout_worker.w examples/todos_pg_worker.w; do
  if out="$("$BIN" -I "$SERV_WLIB" check "$CORE_WLIB" "$f" 2>&1)"; then
    ok "check $f"
  else
    fail "check $f" "$out"
  fi
done

# Verify Local Effect Encapsulation promotes VDom/Diff/LiveView/Pg DDL functions to pure `=>>`
chk_out="$("$BIN" -I "$SERV_WLIB" check "$CORE_WLIB" tests/test_live.w 2>&1)"
assert_contains "local effect encapsulation promotes vdomRenderHtml" "$chk_out" "vdomRenderHtml"
assert_contains "local effect encapsulation promotes vdomDiff" "$chk_out" "vdomDiff"
assert_contains "local effect encapsulation promotes vdomApply" "$chk_out" "vdomApply"
assert_contains "local effect encapsulation promotes pgCreateTableSql" "$chk_out" "pgCreateTableSql"

echo "=== 2. Precedence & Bracketing Linter (0 warnings) ==="
for f in tests/test_live.w tests/test_pg.w examples/counter_live.w examples/checkout_live.w examples/live_tla.w examples/counter_worker.w examples/checkout_worker.w examples/todos_pg_worker.w; do
  if out="$("$BIN" -I "$SERV_WLIB" lint "$CORE_WLIB" "$f" 2>&1)"; then
    ok "lint $f (0 warnings)"
  else
    fail "lint $f" "$out"
  fi
done

echo "=== 3. Mini-TLC TLA+ Temporal Model Checking ==="
tla_out="$("$BIN" -I "$SERV_WLIB" check-tla "$CORE_WLIB" examples/live_tla.w 2>&1)"
assert_contains "check-tla CtrBoundSafe% OK" "$tla_out" "CtrBoundSafe%"
assert_contains "check-tla CheckoutNoDoubleCharge% OK" "$tla_out" "CheckoutNoDoubleCharge%"
assert_contains "check-tla CheckoutAuthGuard% OK" "$tla_out" "CheckoutAuthGuard%"
assert_contains "check-tla CheckoutSettles% OK" "$tla_out" "CheckoutSettles%"

echo "=== 4. Native C99 Compilation & Execution ==="
for pair in \
  "tests/test_live.w:[wombat-serv] ALL LIVEVIEW TESTS PASSED" \
  "examples/counter_live.w:[counter_live] OK" \
  "examples/checkout_live.w:[checkout_live] OK"
do
  f="${pair%%:*}"
  expect="${pair#*:}"
  bname="$(basename "$f" .w)"
  if out="$("$BIN" -I "$SERV_WLIB" build-c "$CORE_WLIB" "$CORE_RT" "$f" "$TMPD/$bname" 2>&1)"; then
    if run_out="$("$TMPD/$bname" 2>&1)"; then
      assert_contains "native run $f" "$run_out" "$expect"
    else
      fail "native run $f" "$run_out"
    fi
  else
    fail "build-c $f" "$out"
  fi
done

echo "=== 5. Live BEAM/OTP HTTP + RFC 6455 WebSocket + PubSub + Timer Tests ==="
if "$BIN" -I "$SERV_WLIB" build-c "$CORE_WLIB" "$CORE_RT" examples/counter_worker.w "$TMPD/counter_worker" >/dev/null 2>&1 \
   && "$BIN" -I "$SERV_WLIB" build-c "$CORE_WLIB" "$CORE_RT" examples/checkout_worker.w "$TMPD/checkout_worker" >/dev/null 2>&1; then
  ok "build-c counter_worker & checkout_worker OTP Port binaries"
  if ws_out="$(elixir tests/test_beam_ws.exs "$TMPD/counter_worker" "$TMPD/checkout_worker" 2>&1)"; then
    assert_contains "live BEAM/OTP Counter SSR + QueryMount + 2-Tab PubSub" "$ws_out" "Counter SSR + QueryMount + 2-Tab PubSub + Lock OK"
    assert_contains "live BEAM/OTP Checkout AuthGuard + DoubleClick + fxSchedule" "$ws_out" "Checkout AuthGuard + DoubleClick + BEAM fxSchedule Auto-Settle OK"
    assert_contains "all live BEAM/OTP WebSocket tests passed" "$ws_out" "[beam-ws] ALL LIVE SERVER TESTS PASSED"
  else
    fail "live BEAM/OTP WebSocket test" "$ws_out"
  fi
else
  fail "build-c OTP Port worker binaries"
fi

echo "=== 6. Live PostgreSQL 18 (libpq) + BEAM/OTP Full-Stack Integration ==="
if cc -std=c99 -O2 -Wall -Wextra -Werror c_src/wombat_pg.c -lpq -o "$TMPD/wombat_pg" 2>&1; then
  ok "compile c_src/wombat_pg.c (-Werror -lpq)"
else
  fail "compile c_src/wombat_pg.c"
fi

if command -v initdb >/dev/null 2>&1 && command -v pg_ctl >/dev/null 2>&1; then
  PGDATA_TMP="$TMPD/pgdata"
  PGSOCK_TMP="$TMPD/pgsock"
  mkdir -p "$PGSOCK_TMP"
  if initdb -D "$PGDATA_TMP" --auth=trust --no-locale --encoding=UTF8 >"$TMPD/initdb.log" 2>&1 \
     && pg_ctl -D "$PGDATA_TMP" -l "$TMPD/pg.log" -o "-k $PGSOCK_TMP -h ''" start >"$TMPD/pgctl.log" 2>&1; then
    ok "ephemeral PostgreSQL 18 cluster started cleanly"
    PG_DSN="host=$PGSOCK_TMP dbname=postgres"

    if "$BIN" -I "$SERV_WLIB" build-c "$CORE_WLIB" "$CORE_RT" tests/test_pg.w "$TMPD/test_pg" >/dev/null 2>&1; then
      if pg_out="$("$TMPD/test_pg" "$TMPD/wombat_pg" "$PG_DSN" 2>&1)"; then
        assert_contains "Wombat4 test_pg (DDL, SQLi-safe PQexecParams, ActionStream, pgTx rollback, LISTEN/NOTIFY)" "$pg_out" "[test_pg] ALL POSTGRESQL 18 INTEGRATION CHECKS PASSED"
      else
        fail "run test_pg" "$pg_out"
      fi
    else
      fail "build-c tests/test_pg.w"
    fi

    if "$BIN" -I "$SERV_WLIB" build-c "$CORE_WLIB" "$CORE_RT" examples/todos_pg_worker.w "$TMPD/todos_pg_worker" >/dev/null 2>&1; then
      if full_out="$(elixir tests/test_pg_live_ws.exs "$TMPD/todos_pg_worker" "$TMPD/wombat_pg" "$PG_DSN" 2>&1)"; then
        assert_contains "Full-Stack Wombat4 + BEAM/OTP + PostgreSQL 18 LISTEN/NOTIFY + psql live push" "$full_out" "[pg-live-ws] Full-Stack Wombat4 + BEAM/OTP + PostgreSQL 18 LISTEN/NOTIFY OK"
      else
        fail "test_pg_live_ws.exs" "$full_out"
      fi
    else
      fail "build-c examples/todos_pg_worker.w"
    fi
  else
    fail "start ephemeral PostgreSQL 18 cluster" "$(cat "$TMPD/pg.log" 2>/dev/null || true)"
  fi
fi

echo ""
echo "========================================"
echo "wombat-serv Test Summary: $PASS passed, $FAIL failed (ZERO Python)"
echo "========================================"
[ "$FAIL" -eq 0 ]
