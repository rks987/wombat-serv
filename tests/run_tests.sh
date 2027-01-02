#!/usr/bin/env bash
# tests/run_tests.sh -- Zero-Python Native Test Suite for wombat-serv (%^secure + BEAM/OTP + PostgreSQL 18 + WASM)

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

WOMBAT_DIR="${WOMBAT_DIR:-$ROOT/../wombat}"
BIN="$WOMBAT_DIR/build/wombat_c"
CORE_WLIB="$WOMBAT_DIR/wlib"
CORE_RT="$WOMBAT_DIR/runtime"
SERV_WLIB="$ROOT/wlib"
EMSDK="${EMSDK:-$HOME/emsdk}"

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

echo "=== 1. Static Check (%^secure Mode, Topos Types, Memory, Totality, Effect Promotion) ==="
for f in wlib/serv/core.wh wlib/serv/secure.wh tests/test_secure_live.w examples/counter_worker.w examples/checkout_worker.w examples/todos_pg_worker.w examples/secure_auth_live.w examples/counter_wasm.w examples/counter_nif.w; do
  if out="$("$BIN" -I "$SERV_WLIB" check --secure "$CORE_WLIB" "$f" 2>&1)"; then
    assert_contains "check --secure $f" "$out" "secure-mode"
  else
    fail "check --secure $f" "$out"
  fi
done

for f in tests/test_live.w tests/test_pg.w examples/counter_live.w examples/checkout_live.w examples/live_tla.w; do
  if out="$("$BIN" -I "$SERV_WLIB" check "$CORE_WLIB" "$f" 2>&1)"; then
    ok "check $f"
  else
    fail "check $f" "$out"
  fi
done

# Verify Local Effect Encapsulation promotes VDom/Diff/LiveView/Pg DDL functions to pure `=>>`
chk_out="$("$BIN" -I "$SERV_WLIB" check --secure "$CORE_WLIB" wlib/serv/core.wh 2>&1)"
assert_contains "local effect encapsulation promotes vdomRenderHtml" "$chk_out" "vdomRenderHtml"
assert_contains "local effect encapsulation promotes vdomDiff" "$chk_out" "vdomDiff"
assert_contains "local effect encapsulation promotes vdomApply" "$chk_out" "vdomApply"
assert_contains "local effect encapsulation promotes pgCreateTableSql" "$chk_out" "pgCreateTableSql"

# Negative %^secure checks against wombat-serv code
cat > "$TMPD/neg_serv_ambient.w" <<EOF
%/include serv/secure.wh
%^secure
%/include $CORE_WLIB/std/io.wh
\`g = static(Nat, 0);
\`bad = { Unit _ ~>>[' io(∅) ] Unit : print("leak"); unit };
unit
EOF
if out="$("$BIN" -I "$SERV_WLIB" check --secure "$CORE_WLIB" "$TMPD/neg_serv_ambient.w" 2>&1)"; then
  fail "negative --secure rejects ambient io & static" "unexpectedly succeeded"
else
  assert_contains "negative --secure rejects static global" "$out" "ambient mutable 'static'"
  assert_contains "negative --secure rejects ambient print" "$out" "ambient OS/IO call 'print'"
fi

cat > "$TMPD/neg_serv_taint.w" <<EOF
%/include serv/secure.wh
%^secure
\`badSink = { FsRead\`fs * LiveEvent\`ev ~>>[' needs(fs) ] Outcome :
  \`u = liveParamUntrusted(ev, "path", "");
  fsReadText(fs, u)
};
unit
EOF
if out="$("$BIN" -I "$SERV_WLIB" check --secure "$CORE_WLIB" "$TMPD/neg_serv_taint.w" 2>&1)"; then
  fail "negative --secure rejects Untrusted liveParamUntrusted flowing to fsReadText" "unexpectedly succeeded"
else
  assert_contains "negative --secure rejects raw Untrusted LiveEvent param at sink" "$out" "Untrusted value flows directly to sensitive sink"
fi

cat > "$TMPD/neg_serv_gtc.w" <<EOF
%/include serv/secure.wh
%^secure
\`badGtc = { PortCap\`port * Nat\`x ~>>[' needs(port) ] Nat :
  ({ : portWriteLine(port, "committed"); x = 1; 1 } ~
   { : 2 })(unit)
};
unit
EOF
if out="$("$BIN" -I "$SERV_WLIB" check --secure "$CORE_WLIB" "$TMPD/neg_serv_gtc.w" 2>&1)"; then
  fail "negative --secure rejects Guard-Then-Commit violation on PortCap" "unexpectedly succeeded"
else
  assert_contains "negative --secure enforces Guard-Then-Commit on PortCap" "$out" "Guard-Then-Commit violation"
fi

echo "=== 2. Precedence & Bracketing Linter (0 warnings) ==="
for f in wlib/serv/core.wh wlib/serv/secure.wh tests/test_live.w tests/test_secure_live.w tests/test_pg.w examples/counter_live.w examples/checkout_live.w examples/live_tla.w examples/counter_worker.w examples/checkout_worker.w examples/todos_pg_worker.w examples/secure_auth_live.w examples/counter_wasm.w examples/counter_nif.w; do
  if out="$("$BIN" -I "$SERV_WLIB" lint "$CORE_WLIB" "$f" 2>&1)"; then
    ok "lint $f (0 warnings)"
  else
    fail "lint $f" "$out"
  fi
done

echo "=== 3. TLA+ Refinement, Hardened LAWS.wh, check-prop & wombat-wi-v2 Manifests ==="
tla_out="$("$BIN" -I "$SERV_WLIB" check-tla "$CORE_WLIB" examples/live_tla.w 2>&1)"
assert_contains "check-tla CtrBoundSafe% OK" "$tla_out" "CtrBoundSafe%"
assert_contains "check-tla CheckoutNoDoubleCharge% OK" "$tla_out" "CheckoutNoDoubleCharge%"
assert_contains "check-tla CheckoutAuthGuard% OK" "$tla_out" "CheckoutAuthGuard%"
assert_contains "check-tla CheckoutSettles% OK" "$tla_out" "CheckoutSettles%"
assert_contains "check-tla CheckoutRefinesAbs% stutter-refines AbsCheckoutSpec" "$tla_out" "stutter-refines AbsCheckoutSpec"

if out="$("$BIN" -I "$SERV_WLIB" verify-laws --secure "$CORE_WLIB" examples/checkout_laws 2>&1)"; then
  assert_contains "verify-laws --secure examples/checkout_laws (7/7 laws, 0 holes)" "$out" "OK (7/7 laws verified, 0 \$TBS holes)"
else
  fail "verify-laws --secure examples/checkout_laws" "$out"
fi

if out="$("$BIN" -I "$SERV_WLIB" verify-laws --secure "$CORE_WLIB" examples/serv_core_laws 2>&1)"; then
  assert_contains "verify-laws --secure examples/serv_core_laws (4/4 laws, PolicyCap io(∅))" "$out" "OK (4/4 laws verified, 0 \$TBS holes)"
else
  fail "verify-laws --secure examples/serv_core_laws" "$out"
fi

if out="$("$BIN" -I "$SERV_WLIB" check-prop "$CORE_WLIB" examples/checkout_laws/PROOF.w 40 2>&1)"; then
  assert_contains "check-prop examples/checkout_laws/PROOF.w" "$out" "[fuzz] OK"
else
  fail "check-prop examples/checkout_laws/PROOF.w" "$out"
fi

if out="$("$BIN" -I "$SERV_WLIB" emit-wi --secure "$CORE_WLIB" wlib/serv/core.wh "$TMPD/core.wi" 2>&1)"; then
  assert_contains "emit-wi --secure generates wombat-wi-v2 SHA-256 manifest" "$(cat "$TMPD/core.wi")" '"format":"wombat-wi-v2"'
  assert_contains "core.wi securityManifest records secureMode=true & usesStatic=false" "$(cat "$TMPD/core.wi")" '"usesStatic":false'
  if chk_wi="$("$BIN" -I "$SERV_WLIB" check-wi "$CORE_WLIB" "$TMPD/core.wi" 2>&1)"; then
    assert_contains "check-wi verifies core.wi FRESH" "$chk_wi" "FRESH"
  else
    fail "check-wi core.wi" "$chk_wi"
  fi
else
  fail "emit-wi --secure wlib/serv/core.wh" "$out"
fi

echo "=== 4. Native C99 Execution, -O0/-O2 validate-opt & build-sep ==="
for pair in \
  "tests/test_live.w:normal:[wombat-serv] ALL LIVEVIEW TESTS PASSED" \
  "tests/test_secure_live.w:secure:[test_secure_live] ALL %^secure LIVEVIEW & PORTCAP CHECKS PASSED" \
  "examples/counter_live.w:normal:[counter_live] OK" \
  "examples/checkout_live.w:normal:[checkout_live] OK" \
  "examples/secure_auth_live.w:secure:[secure_auth_live] OK"
do
  f="${pair%%:*}"
  rest="${pair#*:}"
  mode="${rest%%:*}"
  expect="${rest#*:}"
  bname="$(basename "$f" .w)"
  sec_flag=""
  if [ "$mode" = "secure" ]; then sec_flag="--secure"; fi
  if out="$("$BIN" -I "$SERV_WLIB" build-c $sec_flag "$CORE_WLIB" "$CORE_RT" "$f" "$TMPD/$bname" 2>&1)"; then
    if run_out="$("$TMPD/$bname" 2>&1)"; then
      assert_contains "native run $f ($mode)" "$run_out" "$expect"
    else
      fail "native run $f" "$run_out"
    fi
  else
    fail "build-c $f" "$out"
  fi
done

if out="$("$BIN" -I "$SERV_WLIB" validate-opt --secure "$CORE_WLIB" "$CORE_RT" tests/test_secure_live.w 2>&1)"; then
  assert_contains "validate-opt --secure tests/test_secure_live.w (-O0 == -O2 bit-for-bit)" "$out" "[validate-opt] OK:"
else
  fail "validate-opt --secure tests/test_secure_live.w" "$out"
fi

if sep_out="$("$BIN" -I "$SERV_WLIB" build-sep --secure "$CORE_WLIB" "$CORE_RT" tests/test_secure_live.w "$TMPD/test_sec_sep" "$TMPD/sep_cache" 2>&1)"; then
  if sep_run="$("$TMPD/test_sec_sep" 2>&1)"; then
    assert_contains "build-sep --secure tests/test_secure_live.w executes cleanly" "$sep_run" "ALL %^secure LIVEVIEW & PORTCAP CHECKS PASSED"
  else
    fail "run build-sep binary" "$sep_run"
  fi
else
  fail "build-sep --secure tests/test_secure_live.w" "$sep_out"
fi

echo "=== 5. Live %^secure BEAM/OTP HTTP + RFC 6455 WebSocket + HMAC + Spoof Guards ==="
if "$BIN" -I "$SERV_WLIB" build-c --secure "$CORE_WLIB" "$CORE_RT" examples/counter_worker.w "$TMPD/counter_worker" >/dev/null 2>&1 \
   && "$BIN" -I "$SERV_WLIB" build-c --secure "$CORE_WLIB" "$CORE_RT" examples/checkout_worker.w "$TMPD/checkout_worker" >/dev/null 2>&1; then
  ok "build-c --secure counter_worker & checkout_worker PortCap binaries"
  if ws_out="$(elixir tests/test_beam_ws.exs "$TMPD/counter_worker" "$TMPD/checkout_worker" 2>&1)"; then
    assert_contains "BEAM/OTP Counter SSR + ETag/304 + MuxPool + Topic-Scoped PubSub + Origin/Spoof Guard" "$ws_out" "MuxPool + Topic-Scoped PubSub"
    assert_contains "BEAM/OTP Checkout HMAC Session + SpoofGuard + DoubleClick + fxSchedule" "$ws_out" "HMAC Session + SpoofGuard + DoubleClick + BEAM fxSchedule Auto-Settle OK"
    assert_contains "BEAM/OTP Phase 1 Guardrails (RateLimit + MaxSessions 503 + WS Ping/Idle Reaper)" "$ws_out" "RateLimit + MaxSessions 503 + WS Ping/Idle Reaper"
    assert_contains "BEAM/OTP Phase 2 (Keep-Alive + Gzip + Resync + Idle Hibernation + Hybrid WASM Relay)" "$ws_out" "Phase 2 (Keep-Alive + Gzip + Resync + Idle Hibernation + Hybrid WASM Relay) OK"
    assert_contains "all live BEAM/OTP WebSocket security tests passed" "$ws_out" "[beam-ws] ALL LIVE SERVER TESTS PASSED"
  else
    fail "live BEAM/OTP WebSocket test" "$ws_out"
  fi
  if bench_out="$(elixir tests/bench_scale.exs "$TMPD/counter_worker" 200 4 3 50 2>&1)"; then
    assert_contains "Phase 1 Concurrency Benchmark (200 simultaneous WS clients / 4 OS workers, 0 leaks)" "$bench_out" "CONCURRENCY BENCHMARK PASSED (port)"
  else
    fail "Phase 1 concurrency benchmark" "$bench_out"
  fi
else
  fail "build-c --secure OTP Port worker binaries"
fi

echo "=== 5b. Phase 3: Zero-Pipe BEAM NIF, 2-Node Distributed :pg Cluster & Prometheus /metrics ==="
ERL_INC="$(erl -noshell -eval 'io:format("~s/erts-~s/include", [code:root_dir(), erlang:system_info(version)]), halt().' 2>/dev/null || true)"
if [ -n "$ERL_INC" ] && [ -f "$ERL_INC/erl_nif.h" ]; then
  if "$BIN" -I "$SERV_WLIB" emit-c --secure "$CORE_WLIB" examples/counter_nif.w "$TMPD/counter_nif.c" >/dev/null 2>&1 \
     && cc -std=c99 -O2 -fPIC -shared -pthread -Wall -Wextra -Werror \
          -DWOMBAT_NO_MAIN -I"$CORE_RT" -I"$ERL_INC" \
          "$TMPD/counter_nif.c" c_src/wombat_nif_live.c "$CORE_RT/wombat_rt.c" \
          -lm -o "$TMPD/counter_nif.so" 2>&1; then
    ok "compile Zero-Pipe Pinned-Thread BEAM NIF counter_nif.so (-Werror -fPIC -shared)"
    if cl_out="$(elixir tests/test_cluster_pg.exs "$TMPD/counter_nif.so" "$TMPD/counter_worker" 2>&1)"; then
      assert_contains "2-Node Distributed BEAM (:pg) + Zero-Pipe NIF + Cross-Node LiveView/Relay + Prometheus /metrics" "$cl_out" "Prometheus /metrics OK"
    else
      fail "2-node distributed BEAM cluster test" "$cl_out"
    fi
    if nif_bench="$(elixir tests/bench_scale.exs --nif "$TMPD/counter_nif.so" 200 4 3 50 2>&1)"; then
      assert_contains "Phase 3 Zero-Pipe NIF Concurrency Benchmark (200 simultaneous WS clients / 4 NIF shards, 0 leaks)" "$nif_bench" "CONCURRENCY BENCHMARK PASSED (nif)"
    else
      fail "Phase 3 NIF concurrency benchmark" "$nif_bench"
    fi
  else
    fail "compile counter_nif.so"
  fi
else
  echo "  [SKIP] erl_nif.h not found (skipping Zero-Pipe NIF + cluster test)"
fi

echo "=== 6. Live PostgreSQL 18 (libpq) + Zero-Authority %^secure BEAM/OTP Integration ==="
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

    if "$BIN" -I "$SERV_WLIB" build-c --secure "$CORE_WLIB" "$CORE_RT" examples/todos_pg_worker.w "$TMPD/todos_pg_worker" >/dev/null 2>&1; then
      if full_out="$(elixir tests/test_pg_live_ws.exs "$TMPD/todos_pg_worker" "$TMPD/wombat_pg" "$PG_DSN" 2>&1)"; then
        assert_contains "Full-Stack %^secure Zero-Authority Wombat4 + BEAM/OTP + PostgreSQL 18 LISTEN/NOTIFY + Read/Write Split" "$full_out" "Read/Write Split OK"
      else
        fail "test_pg_live_ws.exs" "$full_out"
      fi
    else
      fail "build-c --secure examples/todos_pg_worker.w"
    fi
  else
    fail "start ephemeral PostgreSQL 18 cluster" "$(cat "$TMPD/pg.log" 2>/dev/null || true)"
  fi
fi

echo "=== 7. Emscripten C99 -> WebAssembly (%^secure Browser LiveView) ==="
EMCC_BIN="$(command -v emcc 2>/dev/null || true)"
if [ -z "$EMCC_BIN" ] && [ -x "$EMSDK/upstream/emscripten/emcc" ]; then
  # shellcheck disable=SC1091
  source "$EMSDK/emsdk_env.sh" >/dev/null 2>&1 || true
  EMCC_BIN="$(command -v emcc 2>/dev/null || echo "$EMSDK/upstream/emscripten/emcc")"
fi

if [ -n "$EMCC_BIN" ] && [ -x "$EMCC_BIN" ] && command -v node >/dev/null 2>&1; then
  if "$BIN" -I "$SERV_WLIB" emit-c --secure "$CORE_WLIB" examples/counter_wasm.w "$TMPD/counter_wasm.c" >/dev/null 2>&1 \
     && "$EMCC_BIN" -std=c99 -Oz -Wall -Wextra -Werror \
          -DWOMBAT_NO_MAIN -DWOMBAT_EMBEDDED \
          -I"$CORE_RT" \
          "$TMPD/counter_wasm.c" c_src/wombat_wasm_live.c "$CORE_RT/wombat_rt.c" \
          -sMODULARIZE=1 -sEXPORT_NAME=WombatCounterWasm \
          -sEXPORTED_FUNCTIONS='["_w_wasm_live_init","_w_wasm_live_step","_w_wasm_live_body"]' \
          -sEXPORTED_RUNTIME_METHODS='["ccall","cwrap"]' \
          -sALLOW_MEMORY_GROWTH=1 -sSTACK_SIZE=2097152 \
          -o "$TMPD/counter_wasm.js" 2>&1; then
    ok "emcc compiles %^secure counter_wasm.w + wombat_wasm_live.c + wombat_rt.c (-Oz -DWOMBAT_EMBEDDED -Werror)"
    if wasm_out="$(node tests/test_wasm_live.mjs "$TMPD/counter_wasm.js" 2>&1)"; then
      assert_contains "Node.js executes Wombat4 WASM LiveView (mount, VPatch, lock, spoof guard, hybrid relay)" "$wasm_out" "HybridRelay OK"
    else
      fail "node tests/test_wasm_live.mjs" "$wasm_out"
    fi
  else
    fail "emcc build examples/counter_wasm.w"
  fi
else
  echo "  [SKIP] emcc or node not found (set EMSDK=... to run WASM tests)"
fi

echo ""
echo "========================================"
echo "wombat-serv Test Summary: $PASS passed, $FAIL failed (ZERO Python)"
echo "========================================"
[ "$FAIL" -eq 0 ]
