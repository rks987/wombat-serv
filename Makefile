# Wombat4 Server, %^secure LiveView Core, BEAM/OTP, PostgreSQL & Emscripten WASM (`wombat-serv`) Makefile
# Uses core Wombat4 via `-I wlib`, BEAM/OTP stdlib, native C99 `libpq`, and Emscripten (zero Python!).

WOMBAT_DIR ?= ../wombat
WOMBAT_BIN ?= $(WOMBAT_DIR)/build/wombat_c
CORE_WLIB  ?= $(WOMBAT_DIR)/wlib
CORE_RT    ?= $(WOMBAT_DIR)/runtime
EMSDK      ?= $(HOME)/emsdk
EMCC       ?= $(shell command -v emcc 2>/dev/null || echo $(EMSDK)/upstream/emscripten/emcc)
PORT       ?= 4000
ERL_INC    := $(shell erl -noshell -eval 'io:format("~s/erts-~s/include", [code:root_dir(), erlang:system_info(version)]), halt().' 2>/dev/null)
CC         ?= cc
CFLAGS     ?= -std=c99 -O2 -Wall -Wextra -Werror

SERV_HEADERS := wlib/serv.wh $(wildcard wlib/serv/*.wh)

.PHONY: test verify-laws bench-scale bench-nif bench-relay build-nif-counter build-wasm-counter serve-wasm-demo serve-counter serve-counter-nif serve-checkout serve-todos-pg clean

test:
	WOMBAT_DIR="$(WOMBAT_DIR)" EMSDK="$(EMSDK)" ./tests/run_tests.sh

verify-laws:
	$(WOMBAT_BIN) -I wlib verify-laws --secure $(CORE_WLIB) examples/checkout_laws
	$(WOMBAT_BIN) -I wlib verify-laws --secure $(CORE_WLIB) examples/serv_core_laws

bench-scale: build/counter_worker
	@ulimit -n 65536 2>/dev/null || true; \
	elixir tests/bench_scale.exs build/counter_worker $(or $(CLIENTS),500) $(or $(WORKERS),4) $(or $(EVENTS),4) $(or $(ROOMS),100)

bench-nif: build-nif-counter
	@ulimit -n 65536 2>/dev/null || true; \
	elixir tests/bench_scale.exs --nif build/counter_nif.so $(or $(CLIENTS),2000) $(or $(WORKERS),4) $(or $(EVENTS),4) $(or $(ROOMS),400)

bench-relay: build/counter_worker
	@ulimit -n 65536 2>/dev/null || true; \
	elixir tests/bench_scale.exs --relay build/counter_worker $(or $(CLIENTS),2000) $(or $(WORKERS),2) $(or $(EVENTS),10)

build/wombat_pg: c_src/wombat_pg.c
	@mkdir -p build
	$(CC) $(CFLAGS) c_src/wombat_pg.c -lpq -o $@

build/counter_worker: examples/counter_worker.w $(SERV_HEADERS)
	@mkdir -p build
	$(WOMBAT_BIN) -I wlib build-c --secure $(CORE_WLIB) $(CORE_RT) examples/counter_worker.w $@

build/checkout_worker: examples/checkout_worker.w $(SERV_HEADERS)
	@mkdir -p build
	$(WOMBAT_BIN) -I wlib build-c --secure $(CORE_WLIB) $(CORE_RT) examples/checkout_worker.w $@

build/todos_pg_worker: examples/todos_pg_worker.w $(SERV_HEADERS)
	@mkdir -p build
	$(WOMBAT_BIN) -I wlib build-c --secure $(CORE_WLIB) $(CORE_RT) examples/todos_pg_worker.w $@

build/counter_nif.c: examples/counter_nif.w $(SERV_HEADERS)
	@mkdir -p build
	$(WOMBAT_BIN) -I wlib emit-c --secure $(CORE_WLIB) examples/counter_nif.w $@

build-nif-counter: build/counter_nif.so

build/counter_nif.so: build/counter_nif.c c_src/wombat_nif_live.c $(CORE_RT)/wombat_rt.c
	@mkdir -p build
	$(CC) -std=c99 -O2 -fPIC -shared -pthread -Wall -Wextra -Werror \
	  -DWOMBAT_NO_MAIN -I$(CORE_RT) -I"$(ERL_INC)" \
	  build/counter_nif.c c_src/wombat_nif_live.c $(CORE_RT)/wombat_rt.c \
	  -lm -o $@

build/counter_wasm.c: examples/counter_wasm.w $(SERV_HEADERS)
	@mkdir -p build
	$(WOMBAT_BIN) -I wlib emit-c --secure $(CORE_WLIB) examples/counter_wasm.w $@

build-wasm-counter: build/wasm/counter_wasm.js

build/wasm/counter_wasm.js: build/counter_wasm.c c_src/wombat_wasm_live.c $(CORE_RT)/wombat_rt.c
	@mkdir -p build/wasm
	$(EMCC) -std=c99 -Oz -Wall -Wextra -Werror \
	  -DWOMBAT_NO_MAIN -DWOMBAT_EMBEDDED \
	  -I$(CORE_RT) \
	  build/counter_wasm.c c_src/wombat_wasm_live.c $(CORE_RT)/wombat_rt.c \
	  -sMODULARIZE=1 -sEXPORT_NAME=WombatCounterWasm \
	  -sEXPORTED_FUNCTIONS='["_w_wasm_live_init","_w_wasm_live_step","_w_wasm_live_body"]' \
	  -sEXPORTED_RUNTIME_METHODS='["ccall","cwrap"]' \
	  -sALLOW_MEMORY_GROWTH=1 -sSTACK_SIZE=2097152 \
	  -o $@

serve-wasm-demo: build-wasm-counter
	elixir beam/wasm_demo_server.exs --port $(PORT)

serve-counter: build/counter_worker
	elixir beam/wombat_live_server.exs --worker build/counter_worker --port $(PORT)

serve-counter-nif: build-nif-counter
	elixir beam/wombat_live_server.exs --worker-nif build/counter_nif.so --port $(PORT)

serve-checkout: build/checkout_worker
	elixir beam/wombat_live_server.exs --worker build/checkout_worker --port $(PORT)

# Serves the persistent PostgreSQL-backed Todo LiveView app (%^secure zero-authority worker).
# Pass DATABASE_URL="postgres://..." to use an existing DB, or omit it to use a local dev DB in build/pgdata.
serve-todos-pg: build/wombat_pg build/todos_pg_worker
	@if [ -n "$$DATABASE_URL" ]; then \
	  elixir beam/wombat_live_server.exs --worker build/todos_pg_worker --port $(PORT) --pg-bin build/wombat_pg --pg-dsn "$$DATABASE_URL" --pg-listen wombat_todos; \
	else \
	  PGDATA="$$(pwd)/build/pgdata"; PGSOCK="$$(pwd)/build/pgsock"; mkdir -p "$$PGSOCK"; \
	  if [ ! -f "$$PGDATA/PG_VERSION" ] || [ ! -d "$$PGDATA/pg_notify" ]; then \
	    rm -rf "$$PGDATA"; \
	    initdb -D "$$PGDATA" --auth=trust --no-locale --encoding=UTF8 >/dev/null || exit 1; \
	  fi; \
	  chmod 700 "$$PGDATA"; \
	  if ! pg_ctl -D "$$PGDATA" -l build/pg.log -o "-k $$PGSOCK -h ''" start >/dev/null; then \
	    echo "[serve-todos-pg] PostgreSQL failed to start; see build/pg.log:" >&2; \
	    tail -n 20 build/pg.log >&2; \
	    exit 1; \
	  fi; \
	  trap 'pg_ctl -D "$$PGDATA" stop -m fast >/dev/null 2>&1 || true' EXIT INT TERM; \
	  DSN="host=$$PGSOCK dbname=postgres"; \
	  elixir beam/wombat_live_server.exs --worker build/todos_pg_worker --port $(PORT) --pg-bin build/wombat_pg --pg-dsn "$$DSN" --pg-listen wombat_todos; \
	fi

clean:
	rm -rf build
