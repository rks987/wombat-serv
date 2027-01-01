# Wombat4 Server, %^secure LiveView Core, BEAM/OTP, PostgreSQL & Emscripten WASM (`wombat-serv`) Makefile
# Uses core Wombat4 via `-I wlib`, BEAM/OTP stdlib, native C99 `libpq`, and Emscripten (zero Python!).

WOMBAT_DIR ?= ../wombat
WOMBAT_BIN ?= $(WOMBAT_DIR)/build/wombat_c
CORE_WLIB  ?= $(WOMBAT_DIR)/wlib
CORE_RT    ?= $(WOMBAT_DIR)/runtime
EMSDK      ?= $(HOME)/emsdk
EMCC       ?= $(shell command -v emcc 2>/dev/null || echo $(EMSDK)/upstream/emscripten/emcc)
PORT       ?= 4000
CC         ?= cc
CFLAGS     ?= -std=c99 -O2 -Wall -Wextra -Werror

SERV_HEADERS := wlib/serv.wh $(wildcard wlib/serv/*.wh)

.PHONY: test verify-laws build-wasm-counter serve-wasm-demo serve-counter serve-checkout serve-todos-pg clean

test:
	WOMBAT_DIR="$(WOMBAT_DIR)" EMSDK="$(EMSDK)" ./tests/run_tests.sh

verify-laws:
	$(WOMBAT_BIN) -I wlib verify-laws --secure $(CORE_WLIB) examples/checkout_laws
	$(WOMBAT_BIN) -I wlib verify-laws --secure $(CORE_WLIB) examples/serv_core_laws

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

build/counter_wasm.c: examples/counter_wasm.w $(SERV_HEADERS)
	@mkdir -p build
	$(WOMBAT_BIN) -I wlib emit-c --secure $(CORE_WLIB) examples/counter_wasm.w $@

build-wasm-counter: build/wasm/counter_wasm.js

build/wasm/counter_wasm.js: build/counter_wasm.c c_src/wombat_wasm_live.c $(CORE_RT)/wombat_rt.c
	@mkdir -p build/wasm
	$(EMCC) -std=c99 -O2 -Wall -Wextra -Werror \
	  -DWOMBAT_NO_MAIN -DWOMBAT_EMBEDDED \
	  -I$(CORE_RT) \
	  build/counter_wasm.c c_src/wombat_wasm_live.c $(CORE_RT)/wombat_rt.c \
	  -sMODULARIZE=1 -sEXPORT_NAME=WombatCounterWasm \
	  -sEXPORTED_FUNCTIONS='["_w_wasm_live_init","_w_wasm_live_step","_w_wasm_live_body"]' \
	  -sEXPORTED_RUNTIME_METHODS='["ccall","cwrap"]' \
	  -sALLOW_MEMORY_GROWTH=1 -sSTACK_SIZE=2097152 \
	  -o $@

serve-wasm-demo: build-wasm-counter
	elixir -e ' \
	  port = $(PORT); \
	  files = %{ \
	    "/" => {"text/html; charset=utf-8", File.read!("client/wasm_demo.html")}, \
	    "/wombat_live.js" => {"application/javascript; charset=utf-8", File.read!("client/wombat_live.js")}, \
	    "/wasm/counter_wasm.js" => {"application/javascript; charset=utf-8", File.read!("build/wasm/counter_wasm.js")}, \
	    "/wasm/counter_wasm.wasm" => {"application/wasm", File.read!("build/wasm/counter_wasm.wasm")} \
	  }; \
	  {:ok, l} = :gen_tcp.listen(port, [:binary, packet: :raw, active: false, reuseaddr: true]); \
	  IO.puts("[WombatWasm] Browser demo listening on http://127.0.0.1:#{port}"); \
	  loop = fn f -> \
	    {:ok, s} = :gen_tcp.accept(l); \
	    spawn(fn -> \
	      case :gen_tcp.recv(s, 0, 3000) do \
	        {:ok, req} -> \
	          [line | _] = String.split(req, "\r\n"); \
	          [_, target | _] = String.split(line, " "); \
	          path = target |> String.split("?") |> hd(); \
	          {st, ct, body} = case Map.get(files, path) do \
	            {c, b} -> {"200 OK", c, b}; \
	            nil -> {"404 Not Found", "text/plain", "Not Found"} \
	          end; \
	          :gen_tcp.send(s, "HTTP/1.1 #{st}\r\nContent-Type: #{ct}\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body); \
	        _ -> :ok \
	      end; \
	      :gen_tcp.close(s) \
	    end); \
	    f.(f) \
	  end; \
	  loop.(loop) \
	'

serve-counter: build/counter_worker
	elixir beam/wombat_live_server.exs --worker build/counter_worker --port $(PORT)

serve-checkout: build/checkout_worker
	elixir beam/wombat_live_server.exs --worker build/checkout_worker --port $(PORT)

# Serves the persistent PostgreSQL-backed Todo LiveView app (%^secure zero-authority worker).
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
