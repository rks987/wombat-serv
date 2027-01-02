#!/usr/bin/env elixir
# beam/wombat_live_server.exs -- High-Concurrency Hardened BEAM/OTP LiveView Server for Wombat4
#
# Usage:
#   elixir beam/wombat_live_server.exs --worker <path/to/compiled_wombat_worker> \
#     [--port 4000] [--client client/wombat_live.js] \
#     [--workers 4] [--acceptors 4] [--max-sessions 10000] \
#     [--pg-dsn "host=... dbname=..."] [--pg-bin build/wombat_pg] \
#     [--pg-pool-size 8] [--pg-statement-timeout 10000] [--pg-listen wombat_todos] \
#     [--ws-ping-ms 30000] [--ws-idle-ms 90000] \
#     [--rate-limit-burst 60] [--rate-limit-refill 30] \
#     [--session-secret "..."] [--allowed-origins "http://127.0.0.1:4000,http://localhost:4000"]
#
# Phase 1 High-Concurrency & `%^secure` Multi-Boundary Architecture:
#   - Multiplexed Hash-Sharded Worker Pool (`WombatLive.WorkerPool`):
#       * Runs a fixed pool of `N` persistent `%^secure` Wombat4 OS workers (default = schedulers).
#       * Each worker multiplexes thousands of isolated `LiveSession`s keyed by `"sid"` inside a
#         single OS process (eliminating per-tab `fork/exec` and cutting RAM by ~50-100x).
#       * Stateless SSR `GET /` shares the same worker pool with ephemeral session IDs.
#   - Pooled Async PostgreSQL (`WombatLive.PgPool`):
#       * Supervises `K` persistent `wombat_pg` `libpq` ports (prepared statements + statement_timeout).
#       * Executes WebSocket DB effects asynchronously so Sessions never block on SQL.
#       * Single-flight coalesces concurrent identical read-only `fxPgQuery` calls (preventing
#         N-way DB reload storms after `LISTEN/NOTIFY`) while preserving strict in-order execution
#         for multi-effect write+notify batches.
#   - Topic-Scoped Partitioned PubSub (`Registry`):
#       * Concurrent ETS-backed topic dispatch (`fxSubscribe` / `fxUnsubscribe`), zero singleton bottleneck.
#   - Hardened RFC 6455 WebSocket & HTTP/1.1 Edge:
#       * Native `:crypto.exor/2` unmasking, Ping/Pong idle reaper, `max_children` cap (503 backpressure),
#         per-session token-bucket event rate limiting, static JS `ETag` / `304`, HMAC-SHA256 cookies,
#         `Origin` checks, and reserved `"__*"` event/param rejection.

defmodule WombatLive.Security do
  @moduledoc false

  def strip_reserved_params(map) when is_map(map) do
    Enum.reduce(map, %{}, fn {k, v}, acc ->
      ks = to_string(k)
      if String.starts_with?(ks, "__") do
        acc
      else
        Map.put(acc, ks, to_string(v))
      end
    end)
  end
  def strip_reserved_params(_), do: %{}

  def reserved_event_name?(name) when is_binary(name), do: String.starts_with?(name, "__")
  def reserved_event_name?(_), do: true

  def sign_session(claims, secret) when is_map(claims) and is_binary(secret) do
    payload = JSON.encode!(claims) |> Base.url_encode64(padding: false)
    sig = :crypto.mac(:hmac, :sha256, secret, payload) |> Base.url_encode64(padding: false)
    payload <> "." <> sig
  end

  def verify_session(nil, _secret), do: %{}
  def verify_session("", _secret), do: %{}
  def verify_session(cookie_header, secret) when is_binary(cookie_header) and is_binary(secret) do
    token =
      cookie_header
      |> String.split(";")
      |> Enum.map(&String.trim/1)
      |> Enum.find_value(fn part ->
        case String.split(part, "=", parts: 2) do
          ["wombat_session", v] -> String.trim(v)
          _ -> nil
        end
      end)

    case token do
      nil -> %{}
      tok ->
        case String.split(tok, ".", parts: 2) do
          [payload, sig] ->
            expected = :crypto.mac(:hmac, :sha256, secret, payload) |> Base.url_encode64(padding: false)
            if byte_size(sig) == byte_size(expected) and :crypto.hash_equals(sig, expected) do
              case Base.url_decode64(payload, padding: false) do
                {:ok, raw} ->
                  case JSON.decode(raw) do
                    {:ok, m} when is_map(m) ->
                      Map.new(m, fn {k, v} -> {to_string(k), to_string(v)} end)
                    _ -> %{}
                  end
                _ -> %{}
              end
            else
              %{}
            end
          _ -> %{}
        end
    end
  end

  def origin_allowed?(headers, allowed_origins) do
    case Map.get(headers, "origin") do
      nil -> true
      "" -> true
      origin ->
        norm = String.trim(origin) |> String.downcase()
        if allowed_origins != [] do
          Enum.any?(allowed_origins, fn a -> String.downcase(a) == norm end)
        else
          host = Map.get(headers, "host", "") |> String.trim() |> String.downcase()
          norm == "http://" <> host or norm == "https://" <> host
        end
    end
  end
end

defmodule WombatLive.WS do
  @moduledoc false
  import Bitwise

  @ws_guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
  @max_frame_bytes 262_144

  def max_frame_bytes(), do: @max_frame_bytes

  def accept_key(client_key) do
    :crypto.hash(:sha, String.trim(client_key) <> @ws_guid) |> Base.encode64()
  end

  def encode_frame(opcode, payload) when is_binary(payload) do
    len = byte_size(payload)
    header =
      cond do
        len < 126 -> <<0x80 ||| opcode, 0::1, len::7>>
        len < 65_536 -> <<0x80 ||| opcode, 0::1, 126::7, len::16>>
        true -> <<0x80 ||| opcode, 0::1, 127::7, len::64>>
      end
    header <> payload
  end

  def encode_text(text), do: encode_frame(0x1, text)
  def encode_close(), do: encode_frame(0x8, <<>>)
  def encode_ping(payload \\ <<>>), do: encode_frame(0x9, payload)
  def encode_pong(payload), do: encode_frame(0xA, payload)

  def decode_frames(bin, acc \\ [])
  def decode_frames(<<_fin::1, _rsv::3, opcode::4, masked::1, len7::7, rest::binary>> = orig, acc) do
    case parse_len(len7, rest) do
      {:ok, len, _after_len} when len > @max_frame_bytes ->
        {:error, :frame_too_large}
      {:ok, len, after_len} ->
        mask_bytes = if masked == 1, do: 4, else: 0
        if byte_size(after_len) >= mask_bytes + len do
          <<mask::binary-size(^mask_bytes), payload::binary-size(^len), tail::binary>> = after_len
          unmasked = if masked == 1, do: unmask(payload, mask), else: payload
          decode_frames(tail, [{opcode, unmasked} | acc])
        else
          {:ok, Enum.reverse(acc), orig}
        end
      :incomplete ->
        {:ok, Enum.reverse(acc), orig}
    end
  end
  def decode_frames(rest, acc), do: {:ok, Enum.reverse(acc), rest}

  defp parse_len(126, <<len::16, rest::binary>>), do: {:ok, len, rest}
  defp parse_len(127, <<len::64, rest::binary>>), do: {:ok, len, rest}
  defp parse_len(n, rest) when n < 126, do: {:ok, n, rest}
  defp parse_len(_, _), do: :incomplete

  # Fast C-NIF unmasking via `:crypto.exor/2` + `:binary.copy/2`
  defp unmask(<<>>, _mask), do: <<>>
  defp unmask(payload, <<_::binary-size(4)>> = mask) do
    len = byte_size(payload)
    full = div(len, 4)
    rem_b = rem(len, 4)
    key =
      case rem_b do
        0 -> :binary.copy(mask, full)
        _ -> :binary.copy(mask, full) <> binary_part(mask, 0, rem_b)
      end
    :crypto.exor(payload, key)
  end
end

defmodule WombatLive.PortClient do
  @moduledoc false

  def open(worker_bin, args \\ [], env \\ []) do
    opts = [
      :binary,
      {:line, 1_048_576},
      :use_stdio,
      :exit_status,
      {:args, args}
    ]
    opts = if env != [], do: opts ++ [{:env, env}], else: opts
    Port.open({:spawn_executable, worker_bin}, opts)
  end

  def call(port, payload_map, timeout \\ 10_000) do
    line = JSON.encode!(payload_map) <> "\n"
    Port.command(port, line)
    recv_line(port, [], timeout)
  end

  defp recv_line(port, chunks, timeout) do
    receive do
      {^port, {:data, {:noeol, chunk}}} ->
        recv_line(port, [chunk | chunks], timeout)
      {^port, {:data, {:eol, chunk}}} ->
        full = Enum.reverse([chunk | chunks]) |> IO.iodata_to_binary()
        {:ok, full}
      {^port, {:exit_status, code}} ->
        {:error, {:worker_exit, code}}
    after
      timeout -> {:error, :timeout}
    end
  end

  def close(port) do
    if Port.info(port) != nil do
      try do
        Port.command(port, "{\"op\":\"quit\"}\n")
        Port.close(port)
      catch
        _, _ -> :ok
      end
    end
  end
end

# Lock-free Prometheus observability counters & worker step latency histogram (`:counters`)
defmodule WombatLive.Metrics do
  @moduledoc false

  @pt_key {__MODULE__, :counters}
  @bucket_bounds_us [250, 500, 1_000, 2_500, 5_000, 10_000, 25_000, 50_000, 100_000, 250_000]
  @bucket_labels ["0.25", "0.5", "1", "2.5", "5", "10", "25", "50", "100", "250"]

  def init() do
    ref = :counters.new(18, [:write_concurrency])
    :persistent_term.put(@pt_key, ref)
    :ok
  end

  defp ref(), do: :persistent_term.get(@pt_key)

  def inc(:ws_connections), do: :counters.add(ref(), 1, 1)
  def inc(:events), do: :counters.add(ref(), 2, 1)
  def inc(:relay_messages), do: :counters.add(ref(), 3, 1)
  def inc(:rate_limited), do: :counters.add(ref(), 4, 1)
  def inc(:capacity_rejected), do: :counters.add(ref(), 5, 1)
  def inc(:hibernated), do: :counters.add(ref(), 6, 1)

  def observe_step_us(us) when is_integer(us) and us >= 0 do
    r = ref()
    :counters.add(r, 7, us)
    :counters.add(r, 8, 1)
    idx = bucket_slot(us, @bucket_bounds_us, 9)
    if idx != nil, do: :counters.add(r, idx, 1)
    :ok
  end

  defp bucket_slot(_us, [], _slot), do: nil
  defp bucket_slot(us, [bound | _rest], slot) when us <= bound, do: slot
  defp bucket_slot(us, [_ | rest], slot), do: bucket_slot(us, rest, slot + 1)

  def format_prometheus() do
    r = ref()
    sup = DynamicSupervisor.count_children(WombatLive.SessionSup)
    w_stats = WombatLive.WorkerPool.stats()
    pg_primary = WombatLive.PgPool.stats(:primary)
    pg_replica = WombatLive.PgPool.stats(:replica)
    cluster_nodes = 1 + length(Node.list())

    step_sum_ms = :counters.get(r, 7) / 1000.0
    step_count = :counters.get(r, 8)
    raw_buckets = for i <- 9..18, do: :counters.get(r, i)
    {cum_buckets, _} = Enum.map_reduce(raw_buckets, 0, fn v, acc -> {acc + v, acc + v} end)

    bucket_lines =
      Enum.zip(@bucket_labels, cum_buckets)
      |> Enum.map(fn {le, cnt} ->
        "wombat_worker_step_duration_ms_bucket{le=\"#{le}\"} #{cnt}"
      end)

    pg_lines =
      format_pg_prom("primary", pg_primary) ++ format_pg_prom("replica", pg_replica)

    lines =
      [
        "# HELP wombat_ws_connections_total Total WebSocket upgrades accepted",
        "# TYPE wombat_ws_connections_total counter",
        "wombat_ws_connections_total #{:counters.get(r, 1)}",
        "# HELP wombat_ws_active_connections Active HTTP/WebSocket session processes",
        "# TYPE wombat_ws_active_connections gauge",
        "wombat_ws_active_connections #{sup.active}",
        "# HELP wombat_events_total Total LiveView client events processed",
        "# TYPE wombat_events_total counter",
        "wombat_events_total #{:counters.get(r, 2)}",
        "# HELP wombat_relay_messages_total Total hybrid WASM relay broadcasts dispatched",
        "# TYPE wombat_relay_messages_total counter",
        "wombat_relay_messages_total #{:counters.get(r, 3)}",
        "# HELP wombat_rate_limited_total Total client frames rejected by token-bucket rate limiter",
        "# TYPE wombat_rate_limited_total counter",
        "wombat_rate_limited_total #{:counters.get(r, 4)}",
        "# HELP wombat_capacity_rejected_total Total connections rejected with 503 max_sessions",
        "# TYPE wombat_capacity_rejected_total counter",
        "wombat_capacity_rejected_total #{:counters.get(r, 5)}",
        "# HELP wombat_hibernated_total Total idle sessions evicted from workers into hibernation",
        "# TYPE wombat_hibernated_total counter",
        "wombat_hibernated_total #{:counters.get(r, 6)}",
        "# HELP wombat_worker_pool_size Configured Wombat4 worker shards",
        "# TYPE wombat_worker_pool_size gauge",
        "wombat_worker_pool_size #{w_stats["poolSize"]}",
        "# HELP wombat_worker_sessions Active LiveSessions mounted inside Wombat4 workers",
        "# TYPE wombat_worker_sessions gauge",
        "wombat_worker_sessions #{w_stats["sessions"]}",
        "# HELP wombat_worker_queue_depth Pending requests queued across worker shards",
        "# TYPE wombat_worker_queue_depth gauge",
        "wombat_worker_queue_depth #{w_stats["queueDepth"]}",
        "# HELP wombat_worker_rss_bytes Resident set size of Wombat4 workers in bytes",
        "# TYPE wombat_worker_rss_bytes gauge",
        "wombat_worker_rss_bytes #{w_stats["totalRssKb"] * 1024}",
        "# HELP wombat_cluster_nodes Number of connected BEAM nodes in the cluster",
        "# TYPE wombat_cluster_nodes gauge",
        "wombat_cluster_nodes #{cluster_nodes}",
        "# HELP wombat_worker_step_duration_ms Wombat4 worker call latency in milliseconds",
        "# TYPE wombat_worker_step_duration_ms histogram"
      ] ++
        bucket_lines ++
        [
          "wombat_worker_step_duration_ms_bucket{le=\"+Inf\"} #{step_count}",
          "wombat_worker_step_duration_ms_sum #{Float.round(step_sum_ms, 3)}",
          "wombat_worker_step_duration_ms_count #{step_count}"
        ] ++
        pg_lines

    Enum.join(lines, "\n") <> "\n"
  end

  defp format_pg_prom(_role, nil), do: []
  defp format_pg_prom(role, st) do
    [
      "wombat_pg_pool_size{role=\"#{role}\"} #{st["poolSize"]}",
      "wombat_pg_busy_conns{role=\"#{role}\"} #{st["busy"]}",
      "wombat_pg_queued_jobs{role=\"#{role}\"} #{st["queued"]}",
      "wombat_pg_queries_total{role=\"#{role}\"} #{st["queries"]}",
      "wombat_pg_coalesced_total{role=\"#{role}\"} #{st["coalesced"]}",
      "wombat_pg_batches_total{role=\"#{role}\"} #{st["batches"]}",
      "wombat_pg_txs_total{role=\"#{role}\"} #{st["txs"]}",
      "wombat_pg_errors_total{role=\"#{role}\"} #{st["errors"]}",
      "wombat_pg_wait_ms_total{role=\"#{role}\"} #{Float.round(st["waitUsTotal"] / 1000.0, 3)}",
      "wombat_pg_prep_hits_total{role=\"#{role}\"} #{st["prepHits"]}"
    ]
  end
end

# Optional Zero-Pipe Pinned-Thread Wombat4 BEAM NIF Bridge (`c_src/wombat_nif_live.c`)
defmodule WombatLive.NifBridge do
  @moduledoc false

  def load(path) when is_binary(path) do
    clean = String.replace_suffix(path, ".so", "")
    :erlang.load_nif(String.to_charlist(clean), 0)
  end

  def new_shard(), do: :erlang.nif_error(:nif_not_loaded)
  def cast_async(_shard, _req_bin, _reply_pid, _ref), do: :erlang.nif_error(:nif_not_loaded)
  def cast_noreply(_shard, _req_bin), do: :erlang.nif_error(:nif_not_loaded)
  def queue_depth(_shard), do: :erlang.nif_error(:nif_not_loaded)
  def close_shard(_shard), do: :erlang.nif_error(:nif_not_loaded)
end

# Topic-scoped concurrent PubSub supporting BOTH single-node partitioned `Registry`
# AND multi-node distributed OTP `:pg` process groups!
defmodule WombatLive.PubSub do
  @moduledoc false

  @registry WombatLive.PubSubRegistry
  @pg_scope WombatLive.PgScope
  @pt_key {__MODULE__, :backend}

  def configure(backend) when backend in [:registry, :pg] do
    :persistent_term.put(@pt_key, backend)
  end

  def backend(), do: :persistent_term.get(@pt_key, :registry)

  def child_spec(_opts) do
    case backend() do
      :pg ->
        %{
          id: @pg_scope,
          start: {:pg, :start_link, [@pg_scope]},
          type: :worker
        }
      :registry ->
        Registry.child_spec(
          keys: :duplicate,
          name: @registry,
          partitions: System.schedulers_online()
        )
    end
  end

  def subscribe(topic) when is_binary(topic) do
    case backend() do
      :pg -> :pg.join(@pg_scope, topic, self())
      :registry -> Registry.register(@registry, topic, :ok)
    end
    :ok
  end

  def unsubscribe(topic) when is_binary(topic) do
    case backend() do
      :pg -> :pg.leave(@pg_scope, topic, self())
      :registry -> Registry.unregister_match(@registry, topic, :ok)
    end
    :ok
  end

  def broadcast(sender_pid, topic, event, payload) when is_binary(topic) do
    case backend() do
      :pg ->
        for pid <- :pg.get_members(@pg_scope, topic), pid != sender_pid do
          send(pid, {:pubsub, topic, event, payload})
        end
      :registry ->
        Registry.dispatch(@registry, topic, fn entries ->
          for {pid, _} <- entries, pid != sender_pid do
            send(pid, {:pubsub, topic, event, payload})
          end
        end)
    end
    :ok
  end

  def broadcast_all(topic, event, payload) when is_binary(topic) do
    case backend() do
      :pg ->
        for pid <- :pg.get_members(@pg_scope, topic) do
          send(pid, {:pubsub, topic, event, payload})
        end
      :registry ->
        Registry.dispatch(@registry, topic, fn entries ->
          for {pid, _} <- entries do
            send(pid, {:pubsub, topic, event, payload})
          end
        end)
    end
    :ok
  end
end

# Maintains connections to configured BEAM cluster peer nodes (`--cluster-peers`)
defmodule WombatLive.ClusterConnector do
  @moduledoc false
  use GenServer

  def start_link(peers), do: GenServer.start_link(__MODULE__, peers, name: __MODULE__)

  @impl true
  def init(peers) do
    connect_peers(peers)
    Process.send_after(self(), :sync_peers, 1_500)
    {:ok, peers}
  end

  @impl true
  def handle_info(:sync_peers, peers) do
    connect_peers(peers)
    Process.send_after(self(), :sync_peers, 2_000)
    {:noreply, peers}
  end

  defp connect_peers(peers) do
    connected = MapSet.new([Node.self() | Node.list()])
    for p <- peers, not MapSet.member?(connected, p) do
      Node.connect(p)
    end
  end
end

# Individual persistent `wombat_pg` `libpq` connection worker inside `WombatLive.PgPool`
defmodule WombatLive.PgConn do
  @moduledoc false
  use GenServer

  def via_name(role, idx), do: String.to_atom("wombat_pg_conn_#{role}_#{idx}")

  def child_spec(%{role: role, idx: idx} = opts) do
    %{
      id: {:pg_conn, role, idx},
      start: {__MODULE__, :start_link, [opts]},
      restart: :permanent
    }
  end

  def start_link(%{role: role, idx: idx} = opts) do
    GenServer.start_link(__MODULE__, opts, name: via_name(role, idx))
  end

  @impl true
  def init(%{role: role, idx: idx, pg_bin: pg_bin, pg_dsn: pg_dsn, stmt_timeout_ms: timeout_ms} = opts) do
    base_args = ["--statement-timeout", Integer.to_string(timeout_ms)]
    args = if Map.get(opts, :no_prepare, false), do: base_args ++ ["--no-prepare"], else: base_args
    # Pass DSN via DATABASE_URL env rather than argv so credentials stay hidden from `ps`
    port = WombatLive.PortClient.open(pg_bin, args, [{~c"DATABASE_URL", String.to_charlist(pg_dsn)}])
    pool_name = WombatLive.PgPool.via_name(role)
    if Process.whereis(pool_name) != nil do
      GenServer.cast(pool_name, {:conn_ready, idx})
    end
    {:ok, %{role: role, idx: idx, port: port, chunks: []}}
  end

  @impl true
  def handle_cast({:run, ref, job, pool_pid}, %{idx: idx, port: port} = st) do
    case execute_job(port, job) do
      {:ok, result} ->
        send(pool_pid, {:pg_done, idx, ref, result})
        {:noreply, st}
      {:port_error, reason} ->
        send(pool_pid, {:pg_failed, idx, ref, reason})
        {:stop, reason, st}
    end
  end

  @impl true
  def handle_call(:stats, _from, %{port: port} = st) do
    case WombatLive.PortClient.call(port, %{"op" => "stats"}) do
      {:ok, raw} ->
        case JSON.decode(raw) do
          {:ok, map} -> {:reply, {:ok, map}, st}
          other -> {:reply, {:error, other}, st}
        end
      {:error, reason} ->
        {:stop, reason, {:error, reason}, st}
    end
  end

  @impl true
  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port, chunks: chunks} = st) do
    {:noreply, %{st | chunks: [chunk | chunks]}}
  end

  def handle_info({port, {:data, {:eol, chunk}}}, %{port: port, chunks: chunks} = st) do
    line = Enum.reverse([chunk | chunks]) |> IO.iodata_to_binary()
    case JSON.decode(line) do
      {:ok, %{"ok" => false, "err" => err}} ->
        IO.puts(:stderr, "[WombatLive.PgConn##{st.idx}] #{err}")
      _ ->
        IO.puts(:stderr, "[WombatLive.PgConn##{st.idx}] unexpected output: #{line}")
    end
    {:noreply, %{st | chunks: []}}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = st) do
    {:stop, {:pg_conn_exited, code}, st}
  end

  @impl true
  def terminate(_reason, %{port: port}), do: WombatLive.PortClient.close(port)

  defp execute_job(port, {:query, sql, params}) do
    call_pg(port, %{"op" => "query", "sql" => sql, "params" => params})
  end

  defp execute_job(port, {:tx, stmts}) do
    call_pg(port, %{"op" => "tx", "stmts" => stmts})
  end

  defp execute_job(port, {:notify, channel, payload}) do
    call_pg(port, %{"op" => "notify", "channel" => channel, "payload" => payload})
  end

  defp execute_job(port, {:batch, db_fxs, reply_pid}) do
    Enum.reduce_while(db_fxs, {:ok, :batch_ok}, fn fx, _acc ->
      case fx do
        %{"kind" => "sql", "name" => sql, "args" => args} ->
          case call_pg(port, %{"op" => "query", "sql" => sql, "params" => args}) do
            {:ok, %{"ok" => true}} -> {:cont, {:ok, :batch_ok}}
            {:ok, other} ->
              IO.puts(:stderr, "[WombatLive] PostgreSQL SQL error: #{inspect(other)}")
              {:cont, {:ok, :batch_ok}}
            {:port_error, r} -> {:halt, {:port_error, r}}
          end

        %{"kind" => "pg_query", "reqId" => req_id, "sql" => sql, "args" => args} ->
          case call_pg(port, %{"op" => "query", "sql" => sql, "params" => args}) do
            {:ok, map} ->
              if is_pid(reply_pid), do: send(reply_pid, {:db_reply, req_id, map})
              {:cont, {:ok, :batch_ok}}
            {:port_error, r} ->
              if is_pid(reply_pid), do: send(reply_pid, {:db_reply, req_id, %{"ok" => false, "err" => inspect(r)}})
              {:halt, {:port_error, r}}
          end

        %{"kind" => "pg_tx", "reqId" => req_id, "stmts" => stmts} when is_list(stmts) ->
          case call_pg(port, %{"op" => "tx", "stmts" => stmts}) do
            {:ok, map} ->
              if is_pid(reply_pid), do: send(reply_pid, {:db_reply, req_id, map})
              {:cont, {:ok, :batch_ok}}
            {:port_error, r} ->
              if is_pid(reply_pid) do
                send(reply_pid, {:db_reply, req_id, %{"ok" => false, "err" => inspect(r), "rolledBack" => true}})
              end
              {:halt, {:port_error, r}}
          end

        %{"kind" => "pg_notify", "payload" => spec} ->
          case String.split(spec, ":", parts: 2) do
            [ch, pl] ->
              case call_pg(port, %{"op" => "notify", "channel" => ch, "payload" => pl}) do
                {:ok, _} -> {:cont, {:ok, :batch_ok}}
                {:port_error, r} -> {:halt, {:port_error, r}}
              end
            _ -> {:cont, {:ok, :batch_ok}}
          end

        _ ->
          {:cont, {:ok, :batch_ok}}
      end
    end)
  end

  defp call_pg(port, payload) do
    case WombatLive.PortClient.call(port, payload) do
      {:ok, raw} ->
        case JSON.decode(raw) do
          {:ok, map} when is_map(map) -> {:ok, map}
          other -> {:ok, %{"ok" => false, "err" => inspect(other)}}
        end
      {:error, reason} ->
        {:port_error, reason}
    end
  end
end

# Pooled async PostgreSQL coordinator with primary/replica split & single-flight read coalescing
defmodule WombatLive.PgPool do
  @moduledoc false
  use GenServer

  def via_name(:primary), do: WombatLive.PgPool.Primary
  def via_name(:replica), do: WombatLive.PgPool.Replica

  def child_spec(%{role: role} = opts) do
    %{
      id: {:pg_pool, role},
      start: {__MODULE__, :start_link, [opts]},
      restart: :permanent
    }
  end

  def start_link(%{role: role} = opts) do
    GenServer.start_link(__MODULE__, opts, name: via_name(role))
  end

  def running?(), do: Process.whereis(via_name(:primary)) != nil
  def replica_running?(), do: Process.whereis(via_name(:replica)) != nil

  defp read_pool_name() do
    if replica_running?(), do: via_name(:replica), else: via_name(:primary)
  end

  # Synchronous calls (used by SSR hydration)
  def query_sync(sql, params \\ []) do
    GenServer.call(read_pool_name(), {:query_sync, sql, params}, 15_000)
  end

  def tx_sync(stmts) when is_list(stmts) do
    GenServer.call(via_name(:primary), {:tx_sync, stmts}, 15_000)
  end

  # Asynchronous non-blocking calls (used by WebSocket sessions!)
  # Read-only `fxPgQuery` routes to read replica when configured; writes/tx/batches ALWAYS hit primary!
  def query_async(sql, params, reply_pid, req_id) do
    GenServer.cast(read_pool_name(), {:query_async, sql, params, reply_pid, req_id})
  end

  def run_batch_async(db_fxs, reply_pid) when is_list(db_fxs) do
    GenServer.cast(via_name(:primary), {:batch_async, db_fxs, reply_pid})
  end

  def stats(role \\ :primary) do
    name = via_name(role)
    if Process.whereis(name) != nil do
      GenServer.call(name, :stats, 5_000)
    else
      nil
    end
  end

  @impl true
  def init(%{role: role, pool_size: size}) do
    idle = Enum.reduce(0..(size - 1), :queue.new(), fn i, q -> :queue.in(i, q) end)
    {:ok, %{
      role: role,
      pool_size: size,
      idle: idle,
      busy: %{},
      queue: :queue.new(),
      inflight_queries: %{},
      stats: %{queries: 0, coalesced: 0, batches: 0, txs: 0, errors: 0, wait_us_total: 0}
    }}
  end

  @impl true
  def handle_call({:query_sync, sql, params}, from, st) do
    enqueue_single_flight_query(sql, params, {:sync, from}, st)
  end

  def handle_call({:tx_sync, stmts}, from, st) do
    st = update_in(st.stats.txs, &(&1 + 1))
    st = enqueue_job({:direct, {:sync, from}, {:tx, stmts}}, st)
    {:noreply, st}
  end

  def handle_call(:stats, _from, st) do
    {prep_hits, prep_misses} =
      Enum.reduce(0..(st.pool_size - 1), {0, 0}, fn idx, {h, m} ->
        case Process.whereis(WombatLive.PgConn.via_name(st.role, idx)) do
          nil -> {h, m}
          pid ->
            if Map.has_key?(st.busy, idx) do
              {h, m}
            else
              try do
                case GenServer.call(pid, :stats, 500) do
                  {:ok, %{"prepHits" => ph, "prepMisses" => pm}} -> {h + ph, m + pm}
                  _ -> {h, m}
                end
              catch
                _, _ -> {h, m}
              end
            end
        end
      end)

    res = %{
      "role" => Atom.to_string(st.role),
      "poolSize" => st.pool_size,
      "busy" => map_size(st.busy),
      "queued" => :queue.len(st.queue),
      "inflightCoalescedKeys" => map_size(st.inflight_queries),
      "queries" => st.stats.queries,
      "coalesced" => st.stats.coalesced,
      "batches" => st.stats.batches,
      "txs" => st.stats.txs,
      "errors" => st.stats.errors,
      "waitUsTotal" => st.stats.wait_us_total,
      "prepHits" => prep_hits,
      "prepMisses" => prep_misses
    }
    {:reply, res, st}
  end

  @impl true
  def handle_cast({:query_async, sql, params, reply_pid, req_id}, st) do
    {:noreply, st2} = enqueue_single_flight_query(sql, params, {:async, reply_pid, req_id}, st)
    {:noreply, st2}
  end

  def handle_cast({:batch_async, db_fxs, reply_pid}, st) do
    st = update_in(st.stats.batches, &(&1 + 1))
    st = enqueue_job({:batch_job, {:batch, db_fxs, reply_pid}}, st)
    {:noreply, st}
  end

  def handle_cast({:conn_ready, idx}, st) do
    already_known =
      Map.has_key?(st.busy, idx) or Enum.member?(:queue.to_list(st.idle), idx)
    st = if already_known, do: st, else: %{st | idle: :queue.in(idx, st.idle)}
    {:noreply, dispatch_queued(st)}
  end

  @impl true
  def handle_info({:pg_done, idx, ref, result}, st) do
    case Map.pop(st.busy, idx) do
      {%{ref: ^ref, mon: mon, kind: kind}, busy2} ->
        Process.demonitor(mon, [:flush])
        st2 = deliver_completion(kind, {:ok, result}, %{st | busy: busy2})
        st3 = %{st2 | idle: :queue.in(idx, st2.idle)}
        {:noreply, dispatch_queued(st3)}
      _ ->
        {:noreply, st}
    end
  end

  def handle_info({:pg_failed, idx, ref, reason}, st) do
    case Map.pop(st.busy, idx) do
      {%{ref: ^ref, mon: mon, kind: kind}, busy2} ->
        Process.demonitor(mon, [:flush])
        st2 = update_in(st.stats.errors, &(&1 + 1))
        st3 = deliver_completion(kind, {:error, reason}, %{st2 | busy: busy2})
        # Conn will send `:conn_ready` once Supervisor restarts it
        {:noreply, dispatch_queued(st3)}
      _ ->
        {:noreply, st}
    end
  end

  def handle_info({:DOWN, mon, :process, _pid, reason}, st) do
    case Enum.find(st.busy, fn {_idx, info} -> info.mon == mon end) do
      {idx, %{kind: kind}} ->
        st2 = update_in(st.stats.errors, &(&1 + 1))
        st3 = deliver_completion(kind, {:error, reason}, %{st2 | busy: Map.delete(st2.busy, idx)})
        {:noreply, dispatch_queued(st3)}
      nil ->
        {:noreply, st}
    end
  end

  defp enqueue_single_flight_query(sql, params, waiter, st) do
    key = {sql, params}
    st = update_in(st.stats.queries, &(&1 + 1))
    case Map.get(st.inflight_queries, key) do
      nil ->
        st2 = put_in(st.inflight_queries[key], [waiter])
        st3 = enqueue_job({:single_flight, key, {:query, sql, params}}, st2)
        {:noreply, st3}
      waiters ->
        st2 =
          st
          |> update_in([:stats, :coalesced], &(&1 + 1))
          |> put_in([:inflight_queries, key], [waiter | waiters])
        {:noreply, st2}
    end
  end

  defp enqueue_job(job_spec, st) do
    enq_us = System.monotonic_time(:microsecond)
    st2 = %{st | queue: :queue.in({enq_us, job_spec}, st.queue)}
    dispatch_queued(st2)
  end

  defp dispatch_queued(st) do
    case {:queue.out(st.idle), :queue.out(st.queue)} do
      {{{:value, idx}, idle2}, {{:value, {enq_us, job_spec}}, queue2}} ->
        case Process.whereis(WombatLive.PgConn.via_name(st.role, idx)) do
          nil ->
            # Conn currently restarting; keep job queued and wait for :conn_ready
            %{st | idle: idle2}
          pid ->
            wait_us = max(System.monotonic_time(:microsecond) - enq_us, 0)
            ref = make_ref()
            mon = Process.monitor(pid)
            {kind, conn_job} =
              case job_spec do
                {:single_flight, key, cj} -> {{:single_flight, key}, cj}
                {:direct, waiter, cj} -> {{:direct, waiter}, cj}
                {:batch_job, cj} -> {:batch_job, cj}
              end
            GenServer.cast(pid, {:run, ref, conn_job, self()})
            busy2 = Map.put(st.busy, idx, %{ref: ref, mon: mon, kind: kind})
            st2 = update_in(st.stats.wait_us_total, &(&1 + wait_us))
            dispatch_queued(%{st2 | idle: idle2, queue: queue2, busy: busy2})
        end
      _ ->
        st
    end
  end

  defp deliver_completion({:single_flight, key}, outcome, st) do
    {waiters, inflight2} = Map.pop(st.inflight_queries, key, [])
    payload =
      case outcome do
        {:ok, map} when is_map(map) -> map
        {:error, reason} -> %{"ok" => false, "err" => inspect(reason)}
      end
    for w <- Enum.reverse(waiters) do
      case w do
        {:async, pid, req_id} -> send(pid, {:db_reply, req_id, payload})
        {:sync, from} -> GenServer.reply(from, {:ok, payload})
      end
    end
    %{st | inflight_queries: inflight2}
  end

  defp deliver_completion({:direct, {:sync, from}}, outcome, st) do
    reply =
      case outcome do
        {:ok, map} -> {:ok, map}
        {:error, reason} -> {:error, reason}
      end
    GenServer.reply(from, reply)
    st
  end

  defp deliver_completion(:batch_job, _outcome, st), do: st
end

defmodule WombatLive.PgListener do
  @moduledoc false
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(%{pg_bin: pg_bin, pg_dsn: pg_dsn, channels: channels}) do
    port =
      WombatLive.PortClient.open(
        pg_bin,
        ["--listen", channels],
        [{~c"DATABASE_URL", String.to_charlist(pg_dsn)}]
      )
    {:ok, %{port: port, chunks: []}}
  end

  @impl true
  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port, chunks: chunks} = st) do
    {:noreply, %{st | chunks: [chunk | chunks]}}
  end

  def handle_info({port, {:data, {:eol, chunk}}}, %{port: port, chunks: chunks} = st) do
    line = Enum.reverse([chunk | chunks]) |> IO.iodata_to_binary()
    case JSON.decode(line) do
      {:ok, %{"type" => "notify", "channel" => ch, "payload" => pl}} ->
        WombatLive.PubSub.broadcast_all(ch, "notify", pl)
      {:ok, %{"type" => "listening", "channels" => chs}} ->
        IO.puts("[WombatLive] PostgreSQL LISTEN active on: #{Enum.join(chs, ", ")}")
      {:ok, %{"ok" => false, "err" => err}} ->
        IO.puts(:stderr, "[WombatLive.PgListener] #{err}")
      _ -> :ok
    end
    {:noreply, %{st | chunks: []}}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = st) do
    {:stop, {:pg_listener_exited, code}, st}
  end

  @impl true
  def terminate(_reason, %{port: port}) do
    if Port.info(port) != nil do
      try do
        Port.close(port)
      catch
        _, _ -> :ok
      end
    end
  end
end

# Individual multiplexed `%^secure` Wombat4 OS worker shard hosting many `LiveSession`s
defmodule WombatLive.WorkerShard do
  @moduledoc false
  use GenServer

  def via_name(idx), do: String.to_atom("wombat_worker_shard_#{idx}")

  def child_spec(%{idx: idx} = opts) do
    %{
      id: {:worker_shard, idx},
      start: {__MODULE__, :start_link, [opts]},
      restart: :permanent
    }
  end

  def start_link(%{idx: idx} = opts) do
    GenServer.start_link(__MODULE__, opts, name: via_name(idx))
  end

  @impl true
  def init(%{idx: idx, worker_bin: worker_bin} = opts) do
    port = WombatLive.PortClient.open(worker_bin)
    max_rss_kb = Map.get(opts, :max_rss_mb, 0) * 1024
    rss_check_ms = Map.get(opts, :rss_check_ms, 30_000)
    if max_rss_kb > 0 and rss_check_ms > 0 do
      Process.send_after(self(), :check_rss, rss_check_ms)
    end
    {:ok, %{idx: idx, bin: worker_bin, port: port, max_rss_kb: max_rss_kb, rss_check_ms: rss_check_ms}}
  end

  @impl true
  def handle_call({:call, payload_map}, _from, %{port: port} = st) do
    case WombatLive.PortClient.call(port, payload_map) do
      {:ok, raw} -> {:reply, {:ok, raw}, st}
      {:error, reason} -> {:stop, reason, {:error, reason}, st}
    end
  end

  def handle_call(:rss_kb, _from, %{port: port} = st) do
    {:reply, read_port_rss_kb(port), st}
  end

  @impl true
  def handle_cast({:close_session, sid}, %{port: port} = st) do
    case WombatLive.PortClient.call(port, %{"op" => "close", "sid" => sid}) do
      {:ok, _} -> {:noreply, st}
      {:error, reason} -> {:stop, reason, st}
    end
  end

  @impl true
  def handle_info(:check_rss, %{idx: idx, port: port, max_rss_kb: max_kb, rss_check_ms: check_ms} = st) do
    rss_kb = read_port_rss_kb(port)
    if max_kb > 0 and rss_kb > max_kb do
      IO.puts(:stderr, "[WombatLive] recycling worker shard ##{idx} (VmRSS=#{rss_kb} KiB > #{max_kb} KiB)")
      {:stop, :normal, st}
    else
      if max_kb > 0 and check_ms > 0, do: Process.send_after(self(), :check_rss, check_ms)
      {:noreply, st}
    end
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = st) do
    {:stop, {:worker_shard_exited, code}, st}
  end

  @impl true
  def terminate(_reason, %{port: port}), do: WombatLive.PortClient.close(port)

  defp read_port_rss_kb(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, ospid} ->
        case File.read("/proc/#{ospid}/status") do
          {:ok, text} ->
            case Regex.run(~r/VmRSS:\s+(\d+)\s+kB/, text) do
              [_, kb] -> String.to_integer(kb)
              _ -> 0
            end
          _ -> 0
        end
      _ -> 0
    end
  end
end

# Lock-free `:persistent_term`-routed hash-sharded pool over `WorkerShard` (OS Port)
# OR `WombatLive.NifBridge` (in-process pinned-thread Zero-Pipe NIF)!
defmodule WombatLive.WorkerPool do
  @moduledoc false

  @pt_key {__MODULE__, :config}

  def configure_ports(pool_size) when is_integer(pool_size) and pool_size >= 1 do
    names = for i <- 0..(pool_size - 1), do: WombatLive.WorkerShard.via_name(i)
    :persistent_term.put(@pt_key, {:port, pool_size, List.to_tuple(names)})
  end

  def configure_nif(nif_path, pool_size) when is_binary(nif_path) and is_integer(pool_size) and pool_size >= 1 do
    :ok = WombatLive.NifBridge.load(nif_path)
    shards =
      for _i <- 0..(pool_size - 1) do
        {:ok, res} = WombatLive.NifBridge.new_shard()
        res
      end
    :persistent_term.put(@pt_key, {:nif, pool_size, List.to_tuple(shards)})
  end

  def mode() do
    {mode, _, _} = :persistent_term.get(@pt_key)
    mode
  end

  def pool_size() do
    {_, size, _} = :persistent_term.get(@pt_key)
    size
  end

  def shard_pid(sid) when is_binary(sid) do
    case :persistent_term.get(@pt_key) do
      {:port, size, names} -> Process.whereis(elem(names, :erlang.phash2(sid, size)))
      {:nif, _, _} -> nil
    end
  end

  def call(sid, payload_map, timeout \\ 10_000) when is_binary(sid) and is_map(payload_map) do
    msg = Map.put(payload_map, "sid", sid)
    t0 = System.monotonic_time(:microsecond)
    res =
      case :persistent_term.get(@pt_key) do
        {:port, size, names} ->
          shard = elem(names, :erlang.phash2(sid, size))
          GenServer.call(shard, {:call, msg}, timeout)

        {:nif, size, shards} ->
          shard_res = elem(shards, :erlang.phash2(sid, size))
          ref = make_ref()
          req_bin = JSON.encode!(msg)
          case WombatLive.NifBridge.cast_async(shard_res, req_bin, self(), ref) do
            :ok ->
              receive do
                {^ref, {:ok, raw}} -> {:ok, raw}
                {^ref, {:error, reason}} -> {:error, reason}
              after
                timeout -> {:error, :timeout}
              end
            err ->
              err
          end
      end
    WombatLive.Metrics.observe_step_us(max(System.monotonic_time(:microsecond) - t0, 0))
    res
  end

  def close_session(sid) when is_binary(sid) do
    case :persistent_term.get(@pt_key) do
      {:port, size, names} ->
        shard = elem(names, :erlang.phash2(sid, size))
        GenServer.cast(shard, {:close_session, sid})

      {:nif, size, shards} ->
        shard_res = elem(shards, :erlang.phash2(sid, size))
        WombatLive.NifBridge.cast_noreply(shard_res, JSON.encode!(%{"op" => "close", "sid" => sid}))
    end
  end

  def stats() do
    case :persistent_term.get(@pt_key) do
      {:port, size, names} ->
        pairs =
          for i <- 0..(size - 1) do
            name = elem(names, i)
            sess_n =
              try do
                case GenServer.call(name, {:call, %{"op" => "stats"}}, 2_000) do
                  {:ok, raw} ->
                    case JSON.decode(raw) do
                      {:ok, %{"sessions" => n}} when is_integer(n) -> n
                      _ -> 0
                    end
                  _ -> 0
                end
              catch
                _, _ -> 0
              end
            rss_kb =
              try do
                GenServer.call(name, :rss_kb, 1_000)
              catch
                _, _ -> 0
              end
            {sess_n, rss_kb}
          end
        counts = Enum.map(pairs, &elem(&1, 0))
        rss_list = Enum.map(pairs, &elem(&1, 1))
        %{
          "mode" => "port",
          "poolSize" => size,
          "sessions" => Enum.sum(counts),
          "perShard" => counts,
          "queueDepth" => 0,
          "totalRssKb" => Enum.sum(rss_list),
          "perShardRssKb" => rss_list
        }

      {:nif, size, shards} ->
        pairs =
          for i <- 0..(size - 1) do
            sh = elem(shards, i)
            ref = make_ref()
            sess_n =
              case WombatLive.NifBridge.cast_async(sh, "{\"op\":\"stats\"}", self(), ref) do
                :ok ->
                  receive do
                    {^ref, {:ok, raw}} ->
                      case JSON.decode(raw) do
                        {:ok, %{"sessions" => n}} when is_integer(n) -> n
                        _ -> 0
                      end
                    {^ref, _} -> 0
                  after
                    2_000 -> 0
                  end
                _ -> 0
              end
            qd = WombatLive.NifBridge.queue_depth(sh)
            {sess_n, qd}
          end
        counts = Enum.map(pairs, &elem(&1, 0))
        qdepths = Enum.map(pairs, &elem(&1, 1))
        self_rss_kb =
          case File.read("/proc/self/status") do
            {:ok, txt} ->
              case Regex.run(~r/VmRSS:\s+(\d+)\s+kB/, txt) do
                [_, kb] -> String.to_integer(kb)
                _ -> 0
              end
            _ -> 0
          end
        %{
          "mode" => "nif",
          "poolSize" => size,
          "sessions" => Enum.sum(counts),
          "perShard" => counts,
          "queueDepth" => Enum.sum(qdepths),
          "totalRssKb" => self_rss_kb,
          "perShardRssKb" => []
        }
    end
  end

  # Stateless SSR `GET /` routed directly onto the multiplexed worker pool!
  def render_ssr(params \\ %{}, session \\ %{}) do
    sid = "ssr-#{System.unique_integer([:positive, :monotonic])}"
    try do
      case call(sid, %{"op" => "mount", "params" => params, "session" => session}) do
        {:ok, raw} ->
          case JSON.decode(raw) do
            {:ok, %{"html" => html} = mounted} ->
              fxs = Map.get(mounted, "effects", [])
              case hydrate_ssr_effects(sid, fxs, 4) do
                {:ok, false} ->
                  {:ok, html}
                {:ok, true} ->
                  case call(sid, %{"op" => "render"}) do
                    {:ok, r_raw} ->
                      case JSON.decode(r_raw) do
                        {:ok, %{"html" => fresh_html}} -> {:ok, fresh_html}
                        other -> {:error, other}
                      end
                    {:error, reason} ->
                      {:error, reason}
                  end
                {:error, reason} ->
                  {:error, reason}
              end
            other ->
              {:error, other}
          end
        {:error, reason} ->
          {:error, reason}
      end
    after
      close_session(sid)
    end
  end

  defp hydrate_ssr_effects(_sid, [], _fuel), do: {:ok, false}
  defp hydrate_ssr_effects(_sid, _fxs, 0), do: {:ok, true}
  defp hydrate_ssr_effects(sid, fxs, fuel) when is_list(fxs) do
    db_fxs = Enum.filter(fxs, fn fx -> Map.get(fx, "kind") in ["pg_query", "pg_tx"] end)
    if db_fxs == [] or not WombatLive.PgPool.running?() do
      {:ok, false}
    else
      Enum.reduce_while(db_fxs, {:ok, true}, fn fx, _acc ->
        {req_id, pg_res} = run_pg_fx_sync(fx)
        reply_msg = %{"op" => "info", "kind" => "db_reply", "reqId" => req_id, "result" => pg_res}
        case call(sid, reply_msg) do
          {:ok, step_raw} ->
            next_fxs =
              case JSON.decode(step_raw) do
                {:ok, %{"effects" => nf}} when is_list(nf) -> nf
                _ -> []
              end
            case hydrate_ssr_effects(sid, next_fxs, fuel - 1) do
              {:ok, _} -> {:cont, {:ok, true}}
              {:error, r} -> {:halt, {:error, r}}
            end
          {:error, r} ->
            {:halt, {:error, r}}
        end
      end)
    end
  end

  defp run_pg_fx_sync(%{"kind" => "pg_query", "reqId" => req_id, "sql" => sql, "args" => args}) do
    res =
      case WombatLive.PgPool.query_sync(sql, args) do
        {:ok, map} when is_map(map) -> map
        other -> %{"ok" => false, "err" => inspect(other)}
      end
    {req_id, res}
  end

  defp run_pg_fx_sync(%{"kind" => "pg_tx", "reqId" => req_id, "stmts" => stmts}) do
    res =
      case WombatLive.PgPool.tx_sync(stmts) do
        {:ok, map} when is_map(map) -> map
        other -> %{"ok" => false, "err" => inspect(other), "rolledBack" => true}
      end
    {req_id, res}
  end
end

defmodule WombatLive.Session do
  @moduledoc false
  use GenServer, restart: :temporary

  @max_ws_buf_bytes 524_288
  @max_keepalive_reqs 100
  @max_relay_topics 16
  @max_relay_payload_bytes 16_384

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init(%{socket: sock, cfg: cfg}) do
    now = System.monotonic_time(:millisecond)
    burst_milli = cfg.rate_limit_burst * 1000
    {:ok, %{
      socket: sock,
      cfg: cfg,
      mode: :http,
      http_reqs: 0,
      sid: nil,
      shard_pid: nil,
      shard_mon: nil,
      mount_params: %{},
      verified_session: %{},
      hibernated: false,
      hibernate_timer: nil,
      subs: MapSet.new(),
      buf: <<>>,
      last_activity_ms: now,
      rl_tokens: burst_milli,
      rl_burst: burst_milli,
      rl_refill: cfg.rate_limit_refill,
      rl_last_ms: now
    }}
  end

  @impl true
  def handle_info(:socket_ready, %{socket: sock} = st) do
    serve_http_loop(sock, <<>>, st)
  end

  def handle_info({:tcp, sock, data}, %{socket: sock, mode: mode, buf: buf} = st)
      when mode in [:ws, :relay] do
    now = System.monotonic_time(:millisecond)
    combined = buf <> data
    if byte_size(combined) > @max_ws_buf_bytes do
      :gen_tcp.send(sock, WombatLive.WS.encode_close())
      {:stop, :normal, st}
    else
      case WombatLive.WS.decode_frames(combined) do
        {:error, :frame_too_large} ->
          :gen_tcp.send(sock, WombatLive.WS.encode_close())
          {:stop, :normal, st}
        {:ok, frames, rem_buf} ->
          st1 = %{st | buf: rem_buf, last_activity_ms: now}
          step_res =
            if mode == :ws do
              process_ws_frames(frames, st1)
            else
              process_relay_frames(frames, st1)
            end
          case step_res do
            {:continue, st2} ->
              :inet.setopts(sock, active: :once)
              {:noreply, st2}
            {:stop, st2} ->
              {:stop, :normal, st2}
          end
      end
    end
  end

  def handle_info(:ws_ping, %{mode: mode, socket: sock, cfg: cfg} = st)
      when mode in [:ws, :relay] do
    now = System.monotonic_time(:millisecond)
    if cfg.ws_idle_ms > 0 and now - st.last_activity_ms > cfg.ws_idle_ms do
      :gen_tcp.send(sock, WombatLive.WS.encode_close())
      {:stop, :normal, st}
    else
      :gen_tcp.send(sock, WombatLive.WS.encode_ping())
      if cfg.ws_ping_ms > 0, do: Process.send_after(self(), :ws_ping, cfg.ws_ping_ms)
      if st.hibernated do
        {:noreply, st, :hibernate}
      else
        {:noreply, st}
      end
    end
  end

  # Evict idle LiveSession from Wombat4 OS worker memory & hibernate BEAM GenServer heap!
  def handle_info(:hibernate_session, %{mode: :ws, hibernated: false, sid: sid} = st)
      when is_binary(sid) do
    WombatLive.Metrics.inc(:hibernated)
    WombatLive.WorkerPool.close_session(sid)
    {:noreply, %{st | hibernated: true, hibernate_timer: nil}, :hibernate}
  end

  def handle_info({:tcp_closed, _sock}, st), do: {:stop, :normal, st}
  def handle_info({:tcp_error, _sock, _reason}, st), do: {:stop, :normal, st}

  def handle_info({:pubsub, topic, event, payload}, %{mode: :ws, sid: sid} = st) when is_binary(sid) do
    dispatch_to_worker(
      %{"op" => "info", "kind" => "pubsub", "topic" => topic, "event" => event, "payload" => payload},
      st
    )
  end

  def handle_info({:pubsub, topic, event, payload}, %{mode: :relay, socket: sock} = st) do
    frame = JSON.encode!(%{"kind" => "pubsub", "topic" => topic, "event" => event, "payload" => payload})
    :gen_tcp.send(sock, WombatLive.WS.encode_text(frame))
    {:noreply, st}
  end

  def handle_info({:scheduled_event, ev_name}, %{mode: :ws, sid: sid} = st) when is_binary(sid) do
    dispatch_to_worker(
      %{"op" => "info", "kind" => "timer", "event" => ev_name, "params" => %{}},
      st
    )
  end

  def handle_info({:db_reply, req_id, pg_res}, %{mode: :ws, sid: sid} = st) when is_binary(sid) do
    dispatch_to_worker(
      %{"op" => "info", "kind" => "db_reply", "reqId" => req_id, "result" => pg_res},
      st
    )
  end

  def handle_info({:DOWN, mon, :process, pid, _reason}, %{shard_mon: mon, shard_pid: pid, socket: sock} = st) do
    IO.puts(:stderr, "[WombatLive] worker shard restarted; closing session so client reconnects")
    :gen_tcp.send(sock, WombatLive.WS.encode_close())
    # Clear sid so terminate does not close on the newly restarted empty shard
    {:stop, :normal, %{st | sid: nil, shard_mon: nil, shard_pid: nil}}
  end

  def handle_info(_other, st), do: {:noreply, st}

  @impl true
  def terminate(_reason, %{socket: sock, sid: sid, hibernated: hib, shard_mon: mon}) do
    if mon != nil, do: Process.demonitor(mon, [:flush])
    if is_binary(sid) and not hib, do: WombatLive.WorkerPool.close_session(sid)
    :gen_tcp.close(sock)
    :ok
  end

  # --- HTTP/1.1 Keep-Alive Loop, Static Gzip, WebSocket Upgrade & Hybrid WASM Relay ---

  defp serve_http_loop(sock, buf, st) do
    case read_http_request(sock, buf) do
      {:ok, req, rest} ->
        case route_http(req, rest, st) do
          {:keep_alive, st2} -> serve_http_loop(sock, rest, st2)
          other -> other
        end
      :closed ->
        {:stop, :normal, st}
    end
  end

  defp route_http({method, target, headers}, rest, %{socket: sock, cfg: cfg} = st) do
    {path, raw_query_params} = parse_target(target)
    clean_query_params = WombatLive.Security.strip_reserved_params(raw_query_params)
    verified_session = WombatLive.Security.verify_session(Map.get(headers, "cookie"), cfg.session_secret)
    upgrade = Map.get(headers, "upgrade", "") |> String.downcase()
    conn_hdr = Map.get(headers, "connection", "") |> String.downcase()
    keep_alive = conn_hdr != "close" and st.http_reqs + 1 < @max_keepalive_reqs
    conn_value = if keep_alive, do: "keep-alive", else: "close"

    cond do
      method == "GET" and path == "/live/ws" and upgrade == "websocket" ->
        if not WombatLive.Security.origin_allowed?(headers, cfg.allowed_origins) do
          send_http(sock, 403, "Forbidden", "text/plain", "Forbidden Origin", "close")
          {:stop, :normal, st}
        else
          ws_key = Map.get(headers, "sec-websocket-key", "")
          accept = WombatLive.WS.accept_key(ws_key)
          want_resync = Map.get(clean_query_params, "resync") == "1"
          mount_params = Map.delete(clean_query_params, "resync")
          sid = "ws-#{System.unique_integer([:positive, :monotonic])}"
          shard_pid = WombatLive.WorkerPool.shard_pid(sid)
          shard_mon = if is_pid(shard_pid), do: Process.monitor(shard_pid), else: nil

          case WombatLive.WorkerPool.call(sid, %{
                 "op" => "mount",
                 "params" => mount_params,
                 "session" => verified_session
               }) do
            {:ok, mounted_raw} ->
              st1 = %{
                st
                | mode: :ws,
                  sid: sid,
                  shard_pid: shard_pid,
                  shard_mon: shard_mon,
                  mount_params: mount_params,
                  verified_session: verified_session,
                  hibernated: false,
                  buf: rest
              }
              {resync_body, st2} =
                case JSON.decode(mounted_raw) do
                  {:ok, decoded} ->
                    st_fx =
                      case Map.get(decoded, "effects") do
                        fxs when is_list(fxs) and fxs != [] -> execute_effects(fxs, st1)
                        _ -> st1
                      end
                    body = if want_resync and is_binary(decoded["body"]), do: decoded["body"], else: nil
                    {body, st_fx}
                  _ -> {nil, st1}
                end

              # Send 101 Switching Protocols AFTER mount + PubSub subscribe succeed (linearizable connect!)
              resp =
                "HTTP/1.1 101 Switching Protocols\r\n" <>
                "Upgrade: websocket\r\n" <>
                "Connection: Upgrade\r\n" <>
                "Sec-WebSocket-Accept: #{accept}\r\n\r\n"
              :gen_tcp.send(sock, resp)
              if is_binary(resync_body) do
                resync = JSON.encode!(%{"type" => "resync", "body" => resync_body})
                :gen_tcp.send(sock, WombatLive.WS.encode_text(resync))
              end
              st3 = schedule_hibernate(st2)
              WombatLive.Metrics.inc(:ws_connections)
              if cfg.ws_ping_ms > 0, do: Process.send_after(self(), :ws_ping, cfg.ws_ping_ms)
              :inet.setopts(sock, active: :once)
              {:noreply, st3}

            {:error, _reason} ->
              send_http(sock, 503, "Service Unavailable", "text/plain", "Worker mount failed", "close")
              {:stop, :normal, %{st | sid: nil, shard_mon: shard_mon}}
          end
        end

      # Lightweight Hybrid WASM PubSub Relay: zero Wombat4 worker sessions mounted!
      method == "GET" and path == "/live/relay" and upgrade == "websocket" ->
        if not WombatLive.Security.origin_allowed?(headers, cfg.allowed_origins) do
          send_http(sock, 403, "Forbidden", "text/plain", "Forbidden Origin", "close")
          {:stop, :normal, st}
        else
          ws_key = Map.get(headers, "sec-websocket-key", "")
          accept = WombatLive.WS.accept_key(ws_key)
          st1 = %{st | mode: :relay, sid: nil, buf: rest}
          st2 =
            case Map.get(clean_query_params, "topic") do
              t when is_binary(t) ->
                if valid_relay_topic?(t) do
                  WombatLive.PubSub.subscribe(t)
                  %{st1 | subs: MapSet.put(st1.subs, t)}
                else
                  st1
                end
              _ -> st1
            end
          resp =
            "HTTP/1.1 101 Switching Protocols\r\n" <>
            "Upgrade: websocket\r\n" <>
            "Connection: Upgrade\r\n" <>
            "Sec-WebSocket-Accept: #{accept}\r\n\r\n"
          :gen_tcp.send(sock, resp)
          WombatLive.Metrics.inc(:ws_connections)
          if cfg.ws_ping_ms > 0, do: Process.send_after(self(), :ws_ping, cfg.ws_ping_ms)
          :inet.setopts(sock, active: :once)
          {:noreply, st2}
        end

      method == "GET" and path == "/" ->
        case WombatLive.WorkerPool.render_ssr(clean_query_params, verified_session) do
          {:ok, html} ->
            send_http(sock, 200, "OK", "text/html; charset=utf-8", html, conn_value)
          {:error, reason} ->
            send_http(sock, 500, "Internal Server Error", "text/plain", "SSR error: #{inspect(reason)}", conn_value)
        end
        finish_http(keep_alive, st)

      method == "GET" and path == "/wombat_live.js" ->
        if Map.get(headers, "if-none-match") == cfg.client_js_etag do
          resp =
            "HTTP/1.1 304 Not Modified\r\n" <>
            "ETag: #{cfg.client_js_etag}\r\n" <>
            "Cache-Control: public, max-age=3600\r\n" <>
            "Vary: Accept-Encoding\r\n" <>
            "Connection: #{conn_value}\r\n\r\n"
          :gen_tcp.send(sock, resp)
        else
          accept_enc = Map.get(headers, "accept-encoding", "") |> String.downcase()
          if String.contains?(accept_enc, "gzip") do
            send_http_cached(
              sock,
              "application/javascript; charset=utf-8",
              cfg.client_js_gz,
              cfg.client_js_etag,
              conn_value,
              true
            )
          else
            send_http_cached(
              sock,
              "application/javascript; charset=utf-8",
              cfg.client_js,
              cfg.client_js_etag,
              conn_value,
              false
            )
          end
        end
        finish_http(keep_alive, st)

      method == "GET" and path == "/health" ->
        send_http(sock, 200, "OK", "application/json", "{\"status\":\"ok\"}", conn_value)
        finish_http(keep_alive, st)

      method == "GET" and path == "/stats" ->
        sup_counts = DynamicSupervisor.count_children(WombatLive.SessionSup)
        body =
          JSON.encode!(%{
            "activeConnections" => sup_counts.active,
            "pubsub" => Atom.to_string(WombatLive.PubSub.backend()),
            "clusterNodes" => Enum.map([Node.self() | Node.list()], &Atom.to_string/1),
            "workers" => WombatLive.WorkerPool.stats(),
            "pg" => WombatLive.PgPool.stats(:primary),
            "pgReplica" => WombatLive.PgPool.stats(:replica)
          })
        send_http(sock, 200, "OK", "application/json", body, conn_value)
        finish_http(keep_alive, st)

      method == "GET" and path == "/metrics" ->
        body = WombatLive.Metrics.format_prometheus()
        send_http(sock, 200, "OK", "text/plain; version=0.0.4; charset=utf-8", body, conn_value)
        finish_http(keep_alive, st)

      true ->
        send_http(sock, 404, "Not Found", "text/plain", "Not Found", conn_value)
        finish_http(keep_alive, st)
    end
  end

  defp finish_http(true, st), do: {:keep_alive, %{st | http_reqs: st.http_reqs + 1}}
  defp finish_http(false, st), do: {:stop, :normal, st}

  defp valid_relay_topic?(t) when is_binary(t) do
    byte_size(t) >= 1 and byte_size(t) <= 64 and Regex.match?(~r/^[a-zA-Z0-9_:-]+$/, t)
  end
  defp valid_relay_topic?(_), do: false

  defp schedule_hibernate(%{cfg: %{ws_hibernate_ms: ms}} = st) when ms > 0 do
    if st.hibernate_timer != nil, do: Process.cancel_timer(st.hibernate_timer)
    ref = Process.send_after(self(), :hibernate_session, ms)
    %{st | hibernate_timer: ref}
  end
  defp schedule_hibernate(st), do: st

  defp ensure_awake(%{hibernated: false} = st), do: {:ok, schedule_hibernate(st)}
  defp ensure_awake(%{hibernated: true, sid: sid, socket: sock} = st) do
    case WombatLive.WorkerPool.call(sid, %{
           "op" => "mount",
           "params" => st.mount_params,
           "session" => st.verified_session
         }) do
      {:ok, mounted_raw} ->
        st1 = %{st | hibernated: false}
        st2 =
          case JSON.decode(mounted_raw) do
            {:ok, decoded} ->
              if is_binary(decoded["body"]) do
                resync = JSON.encode!(%{"type" => "resync", "body" => decoded["body"]})
                :gen_tcp.send(sock, WombatLive.WS.encode_text(resync))
              end
              case Map.get(decoded, "effects") do
                fxs when is_list(fxs) and fxs != [] -> execute_effects(fxs, st1)
                _ -> st1
              end
            _ -> st1
          end
        {:ok, schedule_hibernate(st2)}
      {:error, _} ->
        {:error, st}
    end
  end

  defp process_ws_frames([], st), do: {:continue, st}
  defp process_ws_frames([{0x8, _} | _], %{socket: sock} = st) do
    :gen_tcp.send(sock, WombatLive.WS.encode_close())
    {:stop, st}
  end
  defp process_ws_frames([{0x9, payload} | rest], %{socket: sock} = st) do
    :gen_tcp.send(sock, WombatLive.WS.encode_pong(payload))
    process_ws_frames(rest, st)
  end
  defp process_ws_frames([{0xA, _} | rest], st), do: process_ws_frames(rest, st)
  defp process_ws_frames([{0x1, text} | rest], %{socket: sock} = st) do
    case check_rate_limit(st) do
      {:rate_limited, st_rl} ->
        WombatLive.Metrics.inc(:rate_limited)
        :gen_tcp.send(sock, WombatLive.WS.encode_text("{\"type\":\"error\",\"msg\":\"rate limited\"}"))
        process_ws_frames(rest, st_rl)

      {:ok, st_rl} ->
        case JSON.decode(text) do
          {:ok, %{"name" => name} = msg} when is_binary(name) ->
            if WombatLive.Security.reserved_event_name?(name) do
              :gen_tcp.send(sock, WombatLive.WS.encode_text("{\"type\":\"error\",\"msg\":\"reserved event name\"}"))
              process_ws_frames(rest, st_rl)
            else
              WombatLive.Metrics.inc(:events)
              params = WombatLive.Security.strip_reserved_params(Map.get(msg, "params", %{}))
              case run_worker_step(%{"op" => "event", "name" => name, "params" => params}, st_rl) do
                {:ok, st2} -> process_ws_frames(rest, st2)
                {:error, st2} -> {:stop, st2}
              end
            end
          _ ->
            process_ws_frames(rest, st_rl)
        end
    end
  end
  defp process_ws_frames([_ | rest], st), do: process_ws_frames(rest, st)

  defp process_relay_frames([], st), do: {:continue, st}
  defp process_relay_frames([{0x8, _} | _], %{socket: sock} = st) do
    :gen_tcp.send(sock, WombatLive.WS.encode_close())
    {:stop, st}
  end
  defp process_relay_frames([{0x9, payload} | rest], %{socket: sock} = st) do
    :gen_tcp.send(sock, WombatLive.WS.encode_pong(payload))
    process_relay_frames(rest, st)
  end
  defp process_relay_frames([{0xA, _} | rest], st), do: process_relay_frames(rest, st)
  defp process_relay_frames([{0x1, text} | rest], %{socket: sock} = st) do
    case check_rate_limit(st) do
      {:rate_limited, st_rl} ->
        WombatLive.Metrics.inc(:rate_limited)
        :gen_tcp.send(sock, WombatLive.WS.encode_text("{\"type\":\"error\",\"msg\":\"rate limited\"}"))
        process_relay_frames(rest, st_rl)

      {:ok, st_rl} ->
        st2 =
          case JSON.decode(text) do
            {:ok, %{"type" => "subscribe", "topic" => t}} ->
              if valid_relay_topic?(t) and not MapSet.member?(st_rl.subs, t) and MapSet.size(st_rl.subs) < @max_relay_topics do
                WombatLive.PubSub.subscribe(t)
                %{st_rl | subs: MapSet.put(st_rl.subs, t)}
              else
                st_rl
              end

            {:ok, %{"type" => "unsubscribe", "topic" => t}} when is_binary(t) ->
              if MapSet.member?(st_rl.subs, t) do
                WombatLive.PubSub.unsubscribe(t)
                %{st_rl | subs: MapSet.delete(st_rl.subs, t)}
              else
                st_rl
              end

            {:ok, %{"type" => "broadcast", "topic" => t, "event" => ev, "payload" => pl}}
            when is_binary(t) and is_binary(ev) and is_binary(pl) ->
              if MapSet.member?(st_rl.subs, t) and byte_size(ev) <= 64 and byte_size(pl) <= @max_relay_payload_bytes do
                WombatLive.Metrics.inc(:relay_messages)
                WombatLive.PubSub.broadcast(self(), t, ev, pl)
              end
              st_rl

            _ ->
              st_rl
          end
        process_relay_frames(rest, st2)
    end
  end
  defp process_relay_frames([_ | rest], st), do: process_relay_frames(rest, st)

  defp check_rate_limit(%{rl_burst: 0} = st), do: {:ok, st}
  defp check_rate_limit(st) do
    now = System.monotonic_time(:millisecond)
    elapsed = max(now - st.rl_last_ms, 0)
    avail = min(st.rl_burst, st.rl_tokens + elapsed * st.rl_refill)
    if avail >= 1000 do
      {:ok, %{st | rl_tokens: avail - 1000, rl_last_ms: now}}
    else
      {:rate_limited, %{st | rl_tokens: avail, rl_last_ms: now}}
    end
  end

  defp dispatch_to_worker(msg, st) do
    case run_worker_step(msg, st) do
      {:ok, st2} -> {:noreply, st2}
      {:error, st2} -> {:stop, :normal, st2}
    end
  end

  defp run_worker_step(msg, %{socket: sock, sid: sid} = st) do
    case ensure_awake(st) do
      {:error, st_err} ->
        {:error, st_err}
      {:ok, st_awake} ->
        case WombatLive.WorkerPool.call(sid, msg) do
          {:ok, raw_resp} ->
            :gen_tcp.send(sock, WombatLive.WS.encode_text(raw_resp))
            # Fast path: skip BEAM JSON.decode completely when worker emitted `"effects":[]`!
            st2 =
              if String.contains?(raw_resp, "\"effects\":[]") do
                st_awake
              else
                case JSON.decode(raw_resp) do
                  {:ok, %{"effects" => effects}} when is_list(effects) and effects != [] ->
                    execute_effects(effects, st_awake)
                  _ -> st_awake
                end
              end
            {:ok, st2}
          {:error, _} ->
            {:error, st_awake}
        end
    end
  end

  defp execute_effects(effects, st) do
    {st_out, db_fxs_rev} =
      Enum.reduce(effects, {st, []}, fn fx, {acc_st, db_acc} ->
        case fx do
          %{"kind" => "subscribe", "topic" => topic} when is_binary(topic) and topic != "" ->
            if MapSet.member?(acc_st.subs, topic) do
              {acc_st, db_acc}
            else
              WombatLive.PubSub.subscribe(topic)
              {%{acc_st | subs: MapSet.put(acc_st.subs, topic)}, db_acc}
            end

          %{"kind" => "unsubscribe", "topic" => topic} when is_binary(topic) and topic != "" ->
            if MapSet.member?(acc_st.subs, topic) do
              WombatLive.PubSub.unsubscribe(topic)
              {%{acc_st | subs: MapSet.delete(acc_st.subs, topic)}, db_acc}
            else
              {acc_st, db_acc}
            end

          %{"kind" => "broadcast", "topic" => topic, "event" => ev, "payload" => payload} ->
            WombatLive.PubSub.broadcast(self(), topic, ev, payload)
            {acc_st, db_acc}

          %{"kind" => "schedule", "delayMs" => ms, "event" => ev} when is_integer(ms) ->
            Process.send_after(self(), {:scheduled_event, ev}, max(ms, 1))
            {acc_st, db_acc}

          %{"kind" => kind} when kind in ["sql", "pg_query", "pg_tx", "pg_notify"] ->
            {acc_st, [fx | db_acc]}

          _ ->
            {acc_st, db_acc}
        end
      end)

    db_fxs = Enum.reverse(db_fxs_rev)
    dispatch_db_effects(db_fxs)
    st_out
  end

  defp dispatch_db_effects([]), do: :ok
  defp dispatch_db_effects(db_fxs) do
    if WombatLive.PgPool.running?() do
      case db_fxs do
        # Standalone read-only pg_query uses single-flight coalescing across all sessions!
        [%{"kind" => "pg_query", "reqId" => req_id, "sql" => sql, "args" => args}] ->
          WombatLive.PgPool.query_async(sql, args, self(), req_id)
        # Multi-effect batches (e.g. INSERT + pg_notify) execute strictly in-order on one pooled conn!
        _ ->
          WombatLive.PgPool.run_batch_async(db_fxs, self())
      end
    else
      for fx <- db_fxs do
        case fx do
          %{"kind" => "sql", "name" => sql, "args" => args} ->
            IO.puts("[WombatLive] SQL effect -> #{sql}(#{Enum.join(args, ", ")})")
          %{"kind" => "pg_query", "reqId" => req_id} ->
            send(self(), {:db_reply, req_id, %{"ok" => false, "err" => "PgPool not configured"}})
          %{"kind" => "pg_tx", "reqId" => req_id} ->
            send(self(), {:db_reply, req_id, %{"ok" => false, "err" => "PgPool not configured", "rolledBack" => true}})
          _ -> :ok
        end
      end
    end
    :ok
  end

  # --- Minimal HTTP/1.1 Parser & Writer ---

  defp read_http_request(sock, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {idx, 4} ->
        head = binary_part(acc, 0, idx)
        rest = binary_part(acc, idx + 4, byte_size(acc) - idx - 4)
        [req_line | hdr_lines] = String.split(head, "\r\n")
        case String.split(req_line, " ") do
          [method, target | _] ->
            headers =
              Enum.reduce(hdr_lines, %{}, fn line, m ->
                case String.split(line, ":", parts: 2) do
                  [k, v] -> Map.put(m, String.downcase(String.trim(k)), String.trim(v))
                  _ -> m
                end
              end)
            {:ok, {method, target, headers}, rest}
          _ ->
            :closed
        end
      :nomatch ->
        if byte_size(acc) > 16_384 do
          :closed
        else
          case :gen_tcp.recv(sock, 0, 5_000) do
            {:ok, chunk} -> read_http_request(sock, acc <> chunk)
            _ -> :closed
          end
        end
    end
  end

  defp parse_target(target) do
    case String.split(target, "?", parts: 2) do
      [path, qs] -> {path, URI.decode_query(qs)}
      [path] -> {path, %{}}
    end
  end

  defp send_http(sock, status, reason, ctype, body, conn_value) do
    resp =
      "HTTP/1.1 #{status} #{reason}\r\n" <>
      "Content-Type: #{ctype}\r\n" <>
      "Content-Length: #{byte_size(body)}\r\n" <>
      "Cache-Control: no-store\r\n" <>
      "X-Content-Type-Options: nosniff\r\n" <>
      "Connection: #{conn_value}\r\n\r\n" <>
      body
    :gen_tcp.send(sock, resp)
  end

  defp send_http_cached(sock, ctype, body, etag, conn_value, gzipped) do
    enc_hdr = if gzipped, do: "Content-Encoding: gzip\r\n", else: ""
    resp =
      "HTTP/1.1 200 OK\r\n" <>
      "Content-Type: #{ctype}\r\n" <>
      enc_hdr <>
      "Vary: Accept-Encoding\r\n" <>
      "Content-Length: #{byte_size(body)}\r\n" <>
      "ETag: #{etag}\r\n" <>
      "Cache-Control: public, max-age=3600\r\n" <>
      "X-Content-Type-Options: nosniff\r\n" <>
      "Connection: #{conn_value}\r\n\r\n" <>
      body
    :gen_tcp.send(sock, resp)
  end
end

defmodule WombatLive.Acceptor do
  @moduledoc false
  use Task

  def child_spec(%{idx: idx} = opts) do
    %{
      id: {:acceptor, idx},
      start: {__MODULE__, :start_link, [opts]},
      restart: :permanent
    }
  end

  def start_link(opts), do: Task.start_link(__MODULE__, :run, [opts])

  def run(%{listen_sock: listen, cfg: cfg}) do
    accept_loop(listen, cfg)
  end

  defp accept_loop(listen, cfg) do
    case :gen_tcp.accept(listen) do
      {:ok, sock} ->
        case DynamicSupervisor.start_child(
               WombatLive.SessionSup,
               {WombatLive.Session, %{socket: sock, cfg: cfg}}
             ) do
          {:ok, pid} ->
            :ok = :gen_tcp.controlling_process(sock, pid)
            send(pid, :socket_ready)
          {:error, :max_children} ->
            WombatLive.Metrics.inc(:capacity_rejected)
            :gen_tcp.send(
              sock,
              "HTTP/1.1 503 Service Unavailable\r\nContent-Type: text/plain\r\nContent-Length: 19\r\nConnection: close\r\n\r\nServer at capacity\n"
            )
            :gen_tcp.close(sock)
          _ ->
            :gen_tcp.close(sock)
        end
        accept_loop(listen, cfg)
      {:error, :closed} ->
        :ok
      {:error, :emfile} ->
        IO.puts(:stderr, "[WombatLive] accept hit EMFILE (open file descriptor limit; raise `ulimit -n`)")
        Process.sleep(100)
        accept_loop(listen, cfg)
      {:error, _other} ->
        accept_loop(listen, cfg)
    end
  end
end

# --- CLI Entrypoint ---

{opts, _, _} =
  OptionParser.parse(System.argv(),
    strict: [
      worker: :string,
      worker_nif: :string,
      port: :integer,
      client: :string,
      workers: :integer,
      acceptors: :integer,
      max_sessions: :integer,
      ws_ping_ms: :integer,
      ws_idle_ms: :integer,
      ws_hibernate_ms: :integer,
      worker_max_rss_mb: :integer,
      worker_rss_check_ms: :integer,
      rate_limit_burst: :integer,
      rate_limit_refill: :integer,
      pubsub_backend: :string,
      cluster_peers: :string,
      pg_dsn: :string,
      pg_read_dsn: :string,
      pg_bin: :string,
      pg_pool_size: :integer,
      pg_read_pool_size: :integer,
      pg_statement_timeout: :integer,
      pg_no_prepare: :boolean,
      pg_listen: :string,
      session_secret: :string,
      allowed_origins: :string
    ]
  )

WombatLive.Metrics.init()

scheds = System.schedulers_online()
worker_nif_path = if opts[:worker_nif], do: Path.expand(opts[:worker_nif]), else: nil
worker_bin =
  cond do
    opts[:worker] -> Path.expand(opts[:worker])
    worker_nif_path != nil -> nil
    true -> raise("missing --worker <compiled_wombat_bin> or --worker-nif <compiled_nif_so>")
  end

port = opts[:port] || 4000
worker_pool_size = max(opts[:workers] || min(max(scheds, 2), 16), 1)
acceptor_count = max(opts[:acceptors] || min(max(scheds, 2), 8), 1)
max_sessions = max(opts[:max_sessions] || 10_000, 1)
ws_ping_ms = max(opts[:ws_ping_ms] || 30_000, 0)
ws_idle_ms = max(opts[:ws_idle_ms] || 90_000, 0)
ws_hibernate_ms = max(opts[:ws_hibernate_ms] || 300_000, 0)
worker_max_rss_mb = max(opts[:worker_max_rss_mb] || 0, 0)
worker_rss_check_ms = max(opts[:worker_rss_check_ms] || 30_000, 100)
rate_limit_burst = max(opts[:rate_limit_burst] || 60, 0)
rate_limit_refill = max(opts[:rate_limit_refill] || 30, 1)

cluster_peers =
  case opts[:cluster_peers] do
    nil -> []
    "" -> []
    csv ->
      csv
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&String.to_atom/1)
  end

pubsub_backend =
  case opts[:pubsub_backend] do
    "pg" -> :pg
    "registry" -> :registry
    _ -> if Node.alive?() or cluster_peers != [], do: :pg, else: :registry
  end

WombatLive.PubSub.configure(pubsub_backend)

default_js = Path.expand("../client/wombat_live.js", __DIR__)
client_js = File.read!(Path.expand(opts[:client] || default_js))
client_js_gz = :zlib.gzip(client_js)
client_js_etag =
  "\"" <> (:crypto.hash(:sha256, client_js) |> Base.encode16(case: :lower) |> binary_part(0, 16)) <> "\""

pg_dsn = opts[:pg_dsn] || System.get_env("DATABASE_URL")
pg_read_dsn = opts[:pg_read_dsn] || System.get_env("DATABASE_READ_URL")
default_pg_bin = Path.expand("../build/wombat_pg", __DIR__)
pg_bin = Path.expand(opts[:pg_bin] || default_pg_bin)
pg_pool_size = max(opts[:pg_pool_size] || min(max(scheds, 4), 16), 1)
pg_read_pool_size = max(opts[:pg_read_pool_size] || pg_pool_size, 1)
pg_stmt_timeout = max(opts[:pg_statement_timeout] || 10_000, 0)
pg_no_prepare = opts[:pg_no_prepare] || false
pg_listen = opts[:pg_listen]

session_secret =
  opts[:session_secret] ||
    System.get_env("WOMBAT_SESSION_SECRET") ||
    Base.encode64(:crypto.strong_rand_bytes(32))

allowed_origins =
  case opts[:allowed_origins] do
    nil -> []
    "" -> []
    csv -> csv |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

worker_shards =
  if worker_nif_path != nil do
    WombatLive.WorkerPool.configure_nif(worker_nif_path, worker_pool_size)
    []
  else
    WombatLive.WorkerPool.configure_ports(worker_pool_size)
    for i <- 0..(worker_pool_size - 1) do
      {WombatLive.WorkerShard,
       %{idx: i, worker_bin: worker_bin, max_rss_mb: worker_max_rss_mb, rss_check_ms: worker_rss_check_ms}}
    end
  end

build_pg_role_children = fn role, dsn, size ->
  conn_specs =
    for i <- 0..(size - 1) do
      {WombatLive.PgConn,
       %{
         role: role,
         idx: i,
         pg_bin: pg_bin,
         pg_dsn: dsn,
         stmt_timeout_ms: pg_stmt_timeout,
         no_prepare: pg_no_prepare
       }}
    end
  conn_specs ++ [{WombatLive.PgPool, %{role: role, pool_size: size}}]
end

pg_children =
  if pg_dsn && pg_dsn != "" do
    primary = build_pg_role_children.(:primary, pg_dsn, pg_pool_size)
    replica =
      if pg_read_dsn && pg_read_dsn != "" do
        build_pg_role_children.(:replica, pg_read_dsn, pg_read_pool_size)
      else
        []
      end
    listener =
      if pg_listen && pg_listen != "" do
        [{WombatLive.PgListener, %{pg_bin: pg_bin, pg_dsn: pg_dsn, channels: pg_listen}}]
      else
        []
      end
    primary ++ replica ++ listener
  else
    []
  end

cluster_children =
  if cluster_peers != [] and Node.alive?() do
    [{WombatLive.ClusterConnector, cluster_peers}]
  else
    []
  end

{:ok, listen_sock} =
  :gen_tcp.listen(port, [
    :binary,
    packet: :raw,
    active: false,
    reuseaddr: true,
    backlog: 1024
  ])
{:ok, actual_port} = :inet.port(listen_sock)

session_cfg = %{
  client_js: client_js,
  client_js_gz: client_js_gz,
  client_js_etag: client_js_etag,
  session_secret: session_secret,
  allowed_origins: allowed_origins,
  ws_ping_ms: ws_ping_ms,
  ws_idle_ms: ws_idle_ms,
  ws_hibernate_ms: ws_hibernate_ms,
  rate_limit_burst: rate_limit_burst,
  rate_limit_refill: rate_limit_refill
}

acceptors =
  for i <- 0..(acceptor_count - 1) do
    {WombatLive.Acceptor, %{idx: i, listen_sock: listen_sock, cfg: session_cfg}}
  end

children =
  [WombatLive.PubSub] ++
  cluster_children ++
  worker_shards ++
  pg_children ++
  [
    {DynamicSupervisor, name: WombatLive.SessionSup, strategy: :one_for_one, max_children: max_sessions}
  ] ++
  acceptors

{:ok, _sup} = Supervisor.start_link(children, strategy: :one_for_one, name: WombatLive.Supervisor)
worker_label = if worker_nif_path != nil, do: "nif:#{Path.basename(worker_nif_path)}", else: Path.basename(worker_bin)
pg_note =
  cond do
    pg_dsn && pg_dsn != "" && pg_read_dsn && pg_read_dsn != "" ->
      ", pg_primary=#{pg_pool_size}, pg_replica=#{pg_read_pool_size}"
    pg_dsn && pg_dsn != "" ->
      ", pg_pool=#{pg_pool_size}"
    true ->
      ""
  end
IO.puts(
  "[WombatLive] BEAM/OTP server listening on http://127.0.0.1:#{actual_port} " <>
    "(worker=#{worker_label}, workers=#{worker_pool_size}, pubsub=#{pubsub_backend}, acceptors=#{acceptor_count}#{pg_note})"
)
Process.sleep(:infinity)
