# Wombat4 Server, Pure LiveView Core, BEAM/OTP & PostgreSQL (`wombat-serv`) Makefile
# Uses core Wombat4 via `-I wlib`, BEAM/OTP stdlib, and native C99 `libpq` (zero Python!).

WOMBAT_DIR ?= ../wombat
WOMBAT_BIN ?= $(WOMBAT_DIR)/build/wombat_c
CORE_WLIB  ?= $(WOMBAT_DIR)/wlib
CORE_RT    ?= $(WOMBAT_DIR)/runtime
PORT       ?= 4000
CC         ?= cc
CFLAGS     ?= -std=c99 -O2 -Wall -Wextra -Werror

.PHONY: test serve-counter serve-checkout serve-todos-pg clean

test:
	WOMBAT_DIR="$(WOMBAT_DIR)" ./tests/run_tests.sh

build/wombat_pg: c_src/wombat_pg.c
	@mkdir -p build
	$(CC) $(CFLAGS) c_src/wombat_pg.c -lpq -o $@

build/counter_worker: examples/counter_worker.w wlib/serv.wh $(wildcard wlib/serv/*.wh)
	@mkdir -p build
	$(WOMBAT_BIN) -I wlib build-c $(CORE_WLIB) $(CORE_RT) examples/counter_worker.w $@

build/checkout_worker: examples/checkout_worker.w wlib/serv.wh $(wildcard wlib/serv/*.wh)
	@mkdir -p build
	$(WOMBAT_BIN) -I wlib build-c $(CORE_WLIB) $(CORE_RT) examples/checkout_worker.w $@

build/todos_pg_worker: examples/todos_pg_worker.w wlib/serv.wh $(wildcard wlib/serv/*.wh)
	@mkdir -p build
	$(WOMBAT_BIN) -I wlib build-c $(CORE_WLIB) $(CORE_RT) examples/todos_pg_worker.w $@

serve-counter: build/counter_worker
	elixir beam/wombat_live_server.exs --worker build/counter_worker --port $(PORT)

serve-checkout: build/checkout_worker
	elixir beam/wombat_live_server.exs --worker build/checkout_worker --port $(PORT)

# Serves the persistent PostgreSQL-backed Todo LiveView app.
# Pass DATABASE_URL="postgres://..." to use an existing DB, or omit it to use a local dev DB in build/pgdata.
serve-todos-pg: build/wombat_pg build/todos_pg_worker
	@if [ -n "$$DATABASE_URL" ]; then \
	  elixir beam/wombat_live_server.exs --worker build/todos_pg_worker --port $(PORT) --pg-bin build/wombat_pg --pg-dsn "$$DATABASE_URL" --pg-listen wombat_todos; \
	else \
	  PGDATA="$$(pwd)/build/pgdata"; PGSOCK="$$(pwd)/build/pgsock"; mkdir -p "$$PGSOCK"; \
	  if [ ! -f "$$PGDATA/PG_VERSION" ]; then initdb -D "$$PGDATA" --auth=trust --no-locale --encoding=UTF8 >/dev/null; fi; \
	  pg_ctl -D "$$PGDATA" -l build/pg.log -o "-k $$PGSOCK -h ''" start >/dev/null; \
	  trap 'pg_ctl -D "$$PGDATA" stop -m fast >/dev/null 2>&1 || true' EXIT INT TERM; \
	  DSN="host=$$PGSOCK dbname=postgres"; \
	  elixir beam/wombat_live_server.exs --worker build/todos_pg_worker --port $(PORT) --pg-bin build/wombat_pg --pg-dsn "$$DSN" --pg-listen wombat_todos; \
	fi

clean:
	rm -rf build
