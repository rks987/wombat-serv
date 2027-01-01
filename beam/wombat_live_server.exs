#!/usr/bin/env elixir
# beam/wombat_live_server.exs -- Hardened Zero-Dependency BEAM/OTP LiveView Server for Wombat4
#
# Usage:
#   elixir beam/wombat_live_server.exs --worker <path/to/compiled_wombat_worker> \
#     [--port 4000] [--client client/wombat_live.js] \
#     [--pg-dsn "host=... dbname=..."] [--pg-bin build/wombat_pg] [--pg-listen wombat_todos] \
#     [--session-secret "..."] [--allowed-origins "http://127.0.0.1:4000,http://localhost:4000"]
#
# Security & Architecture (`%^secure` multi-boundary design):
#   - Zero-authority Wombat4 workers: `pg_dsn` and `pg_bin` are NEVER passed into workers.
#     All SQL queries (`fxPgQuery`), ACID transactions (`fxPgTx`), execs (`fxPgExec`), and
#     `pg_notify` execute through BEAM's supervised `WombatLive.PgWorker` persistent `libpq` Port,
#     returning structured `db_reply` frames over the worker's `PortCap` stdin/stdout channel.
#   - Strict trust-boundary separation:
#       * Untrusted URL query params (`"params"`) are stripped of `"__*"` reserved keys and
#         NEVER overwrite trusted BEAM-verified HMAC-SHA256 session claims (`"session"`).
#       * Browser WebSocket frames (`op: "event"`) cannot spoof `"__*"` internal names or
#         trusted server events (`op: "info"` with `"kind": "pubsub" | "timer" | "db_reply"`).
#       * RFC 6455 WebSocket upgrade enforces `Origin` checks and a 256 KiB frame / 512 KiB buffer cap.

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

  defp unmask(payload, <<m0, m1, m2, m3>>) do
    unmask_bytes(payload, {m0, m1, m2, m3}, 0, [])
    |> IO.iodata_to_binary()
  end

  defp unmask_bytes(<<>>, _m, _i, acc), do: Enum.reverse(acc)
  defp unmask_bytes(<<b, rest::binary>>, m, i, acc) do
    k = elem(m, rem(i, 4))
    unmask_bytes(rest, m, i + 1, [bxor(b, k) | acc])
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

  def call(port, payload_map, timeout \\ 5_000) do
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

defmodule WombatLive.PubSub do
  @moduledoc false
  use GenServer

  def start_link(_opts), do: GenServer.start_link(__MODULE__, MapSet.new(), name: __MODULE__)

  def subscribe(pid \\ self()), do: GenServer.call(__MODULE__, {:sub, pid})
  def broadcast(sender_pid, topic, event, payload) do
    GenServer.cast(__MODULE__, {:bcast, sender_pid, topic, event, payload})
  end
  def broadcast_all(topic, event, payload) do
    GenServer.cast(__MODULE__, {:bcast_all, topic, event, payload})
  end

  @impl true
  def init(subs), do: {:ok, subs}

  @impl true
  def handle_call({:sub, pid}, _from, subs) do
    Process.monitor(pid)
    {:reply, :ok, MapSet.put(subs, pid)}
  end

  @impl true
  def handle_cast({:bcast, sender_pid, topic, event, payload}, subs) do
    for pid <- subs, pid != sender_pid do
      send(pid, {:pubsub, topic, event, payload})
    end
    {:noreply, subs}
  end

  def handle_cast({:bcast_all, topic, event, payload}, subs) do
    for pid <- subs do
      send(pid, {:pubsub, topic, event, payload})
    end
    {:noreply, subs}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, subs) do
    {:noreply, MapSet.delete(subs, pid)}
  end
end

defmodule WombatLive.PgWorker do
  @moduledoc false
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def running?(), do: Process.whereis(__MODULE__) != nil

  def exec(sql, params \\ []) do
    GenServer.call(__MODULE__, {:query, sql, params}, 10_000)
  end

  def tx(stmts) when is_list(stmts) do
    GenServer.call(__MODULE__, {:tx, stmts}, 10_000)
  end

  def notify(channel, payload) do
    GenServer.call(__MODULE__, {:notify, channel, payload}, 10_000)
  end

  @impl true
  def init(%{pg_bin: pg_bin, pg_dsn: pg_dsn}) do
    # Pass DSN via DATABASE_URL env rather than argv so credentials stay hidden from `ps`
    port = WombatLive.PortClient.open(pg_bin, [], [{~c"DATABASE_URL", String.to_charlist(pg_dsn)}])
    {:ok, %{port: port}}
  end

  @impl true
  def handle_call({:query, sql, params}, _from, %{port: port} = st) do
    case WombatLive.PortClient.call(port, %{"op" => "query", "sql" => sql, "params" => params}) do
      {:ok, raw} -> {:reply, JSON.decode(raw), st}
      {:error, reason} -> {:stop, reason, {:error, reason}, st}
    end
  end

  def handle_call({:tx, stmts}, _from, %{port: port} = st) do
    case WombatLive.PortClient.call(port, %{"op" => "tx", "stmts" => stmts}) do
      {:ok, raw} -> {:reply, JSON.decode(raw), st}
      {:error, reason} -> {:stop, reason, {:error, reason}, st}
    end
  end

  def handle_call({:notify, channel, payload}, _from, %{port: port} = st) do
    case WombatLive.PortClient.call(port, %{"op" => "notify", "channel" => channel, "payload" => payload}) do
      {:ok, raw} -> {:reply, JSON.decode(raw), st}
      {:error, reason} -> {:stop, reason, {:error, reason}, st}
    end
  end

  @impl true
  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port} = st) do
    chunks = Map.get(st, :chunks, [])
    {:noreply, Map.put(st, :chunks, [chunk | chunks])}
  end

  def handle_info({port, {:data, {:eol, chunk}}}, %{port: port} = st) do
    chunks = Map.get(st, :chunks, [])
    line = Enum.reverse([chunk | chunks]) |> IO.iodata_to_binary()
    case JSON.decode(line) do
      {:ok, %{"ok" => false, "err" => err}} ->
        IO.puts(:stderr, "[WombatLive.PgWorker] #{err}")
      _ ->
        IO.puts(:stderr, "[WombatLive.PgWorker] unexpected output: #{line}")
    end
    {:noreply, Map.put(st, :chunks, [])}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = st) do
    {:stop, {:pg_worker_exited, code}, st}
  end

  @impl true
  def terminate(_reason, %{port: port}), do: WombatLive.PortClient.close(port)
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

defmodule WombatLive.SSRWorker do
  @moduledoc false
  use GenServer

  def start_link(worker_bin) do
    GenServer.start_link(__MODULE__, worker_bin, name: __MODULE__)
  end

  def render_page(params \\ %{}, session \\ %{}) do
    GenServer.call(__MODULE__, {:mount, params, session}, 10_000)
  end

  @impl true
  def init(worker_bin) do
    port = WombatLive.PortClient.open(worker_bin)
    {:ok, %{bin: worker_bin, port: port}}
  end

  @impl true
  def handle_call({:mount, params, session}, _from, %{port: port} = st) do
    case WombatLive.PortClient.call(port, %{"op" => "mount", "params" => params, "session" => session}) do
      {:ok, raw} ->
        case JSON.decode(raw) do
          {:ok, %{"html" => html} = mounted} ->
            fxs = Map.get(mounted, "effects", [])
            case hydrate_ssr_effects(port, fxs, 4) do
              {:ok, false} ->
                {:reply, {:ok, html}, st}
              {:ok, true} ->
                case WombatLive.PortClient.call(port, %{"op" => "render"}) do
                  {:ok, r_raw} ->
                    case JSON.decode(r_raw) do
                      {:ok, %{"html" => fresh_html}} -> {:reply, {:ok, fresh_html}, st}
                      other -> {:reply, {:error, other}, st}
                    end
                  {:error, reason} ->
                    {:stop, reason, {:error, reason}, st}
                end
              {:error, reason} ->
                {:stop, reason, {:error, reason}, st}
            end
          other ->
            {:reply, {:error, other}, st}
        end
      {:error, reason} ->
        {:stop, reason, {:error, reason}, st}
    end
  end

  defp hydrate_ssr_effects(_port, [], _fuel), do: {:ok, false}
  defp hydrate_ssr_effects(_port, _fxs, 0), do: {:ok, true}
  defp hydrate_ssr_effects(port, fxs, fuel) when is_list(fxs) do
    db_fxs = Enum.filter(fxs, fn fx -> Map.get(fx, "kind") in ["pg_query", "pg_tx"] end)
    if db_fxs == [] or not WombatLive.PgWorker.running?() do
      {:ok, false}
    else
      Enum.reduce_while(db_fxs, {:ok, true}, fn fx, _acc ->
        {req_id, pg_res} = run_pg_fx(fx)
        reply_msg = %{"op" => "info", "kind" => "db_reply", "reqId" => req_id, "result" => pg_res}
        case WombatLive.PortClient.call(port, reply_msg) do
          {:ok, step_raw} ->
            next_fxs =
              case JSON.decode(step_raw) do
                {:ok, %{"effects" => nf}} when is_list(nf) -> nf
                _ -> []
              end
            case hydrate_ssr_effects(port, next_fxs, fuel - 1) do
              {:ok, _} -> {:cont, {:ok, true}}
              {:error, r} -> {:halt, {:error, r}}
            end
          {:error, r} ->
            {:halt, {:error, r}}
        end
      end)
    end
  end

  defp run_pg_fx(%{"kind" => "pg_query", "reqId" => req_id, "sql" => sql, "args" => args}) do
    res =
      case WombatLive.PgWorker.exec(sql, args) do
        {:ok, map} when is_map(map) -> map
        other -> %{"ok" => false, "err" => inspect(other)}
      end
    {req_id, res}
  end

  defp run_pg_fx(%{"kind" => "pg_tx", "reqId" => req_id, "stmts" => stmts}) do
    res =
      case WombatLive.PgWorker.tx(stmts) do
        {:ok, map} when is_map(map) -> map
        other -> %{"ok" => false, "err" => inspect(other), "rolledBack" => true}
      end
    {req_id, res}
  end

  @impl true
  def handle_info({port, {:exit_status, code}}, %{port: port} = st) do
    {:stop, {:ssr_worker_exited, code}, st}
  end

  @impl true
  def terminate(_reason, %{port: port}), do: WombatLive.PortClient.close(port)
end

defmodule WombatLive.Session do
  @moduledoc false
  use GenServer, restart: :temporary

  @max_ws_buf_bytes 524_288

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init(%{socket: sock, worker_bin: bin, client_js: js, session_secret: secret, allowed_origins: origins}) do
    {:ok, %{
      socket: sock,
      worker_bin: bin,
      client_js: js,
      session_secret: secret,
      allowed_origins: origins,
      mode: :http,
      port: nil,
      buf: <<>>
    }}
  end

  @impl true
  def handle_info(:socket_ready, %{socket: sock} = st) do
    case read_http_request(sock, <<>>) do
      {:ok, req} -> route_http(req, st)
      :closed -> {:stop, :normal, st}
    end
  end

  def handle_info({:tcp, sock, data}, %{socket: sock, mode: :ws, buf: buf} = st) do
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
          case process_ws_frames(frames, %{st | buf: rem_buf}) do
            {:continue, st2} ->
              :inet.setopts(sock, active: :once)
              {:noreply, st2}
            {:stop, st2} ->
              {:stop, :normal, st2}
          end
      end
    end
  end

  def handle_info({:tcp_closed, _sock}, st), do: {:stop, :normal, st}
  def handle_info({:tcp_error, _sock, _reason}, st), do: {:stop, :normal, st}

  def handle_info({:pubsub, topic, event, payload}, %{mode: :ws, port: port} = st) do
    dispatch_to_worker(
      port,
      %{"op" => "info", "kind" => "pubsub", "topic" => topic, "event" => event, "payload" => payload},
      st
    )
  end

  def handle_info({:scheduled_event, ev_name}, %{mode: :ws, port: port} = st) do
    dispatch_to_worker(
      port,
      %{"op" => "info", "kind" => "timer", "event" => ev_name, "params" => %{}},
      st
    )
  end

  def handle_info({:db_reply, req_id, pg_res}, %{mode: :ws, port: port} = st) do
    dispatch_to_worker(
      port,
      %{"op" => "info", "kind" => "db_reply", "reqId" => req_id, "result" => pg_res},
      st
    )
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = st) do
    IO.puts(:stderr, "[WombatLive] worker port exited (status=#{code}); closing session")
    {:stop, :normal, st}
  end

  @impl true
  def terminate(_reason, %{socket: sock, port: port}) do
    if port != nil, do: WombatLive.PortClient.close(port)
    :gen_tcp.close(sock)
    :ok
  end

  # --- HTTP Routing & WebSocket Upgrade ---

  defp route_http({method, target, headers}, %{socket: sock, client_js: js, worker_bin: bin, session_secret: secret, allowed_origins: origins} = st) do
    {path, raw_query_params} = parse_target(target)
    clean_query_params = WombatLive.Security.strip_reserved_params(raw_query_params)
    verified_session = WombatLive.Security.verify_session(Map.get(headers, "cookie"), secret)
    upgrade = Map.get(headers, "upgrade", "") |> String.downcase()

    cond do
      method == "GET" and path == "/live/ws" and upgrade == "websocket" ->
        if not WombatLive.Security.origin_allowed?(headers, origins) do
          send_http(sock, 403, "Forbidden", "text/plain", "Forbidden Origin")
          {:stop, :normal, st}
        else
          ws_key = Map.get(headers, "sec-websocket-key", "")
          accept = WombatLive.WS.accept_key(ws_key)
          resp =
            "HTTP/1.1 101 Switching Protocols\r\n" <>
            "Upgrade: websocket\r\n" <>
            "Connection: Upgrade\r\n" <>
            "Sec-WebSocket-Accept: #{accept}\r\n\r\n"
          :gen_tcp.send(sock, resp)
          port = WombatLive.PortClient.open(bin)
          {:ok, mounted_raw} =
            WombatLive.PortClient.call(port, %{
              "op" => "mount",
              "params" => clean_query_params,
              "session" => verified_session
            })
          case JSON.decode(mounted_raw) do
            {:ok, %{"effects" => fxs}} when is_list(fxs) and fxs != [] ->
              execute_effects(fxs)
            _ -> :ok
          end
          WombatLive.PubSub.subscribe(self())
          :inet.setopts(sock, active: :once)
          {:noreply, %{st | mode: :ws, port: port}}
        end

      method == "GET" and path == "/" ->
        case WombatLive.SSRWorker.render_page(clean_query_params, verified_session) do
          {:ok, html} ->
            send_http(sock, 200, "OK", "text/html; charset=utf-8", html)
          {:error, reason} ->
            send_http(sock, 500, "Internal Server Error", "text/plain", "SSR error: #{inspect(reason)}")
        end
        {:stop, :normal, st}

      method == "GET" and path == "/wombat_live.js" ->
        send_http(sock, 200, "OK", "application/javascript; charset=utf-8", js)
        {:stop, :normal, st}

      method == "GET" and path == "/health" ->
        send_http(sock, 200, "OK", "application/json", "{\"status\":\"ok\"}")
        {:stop, :normal, st}

      true ->
        send_http(sock, 404, "Not Found", "text/plain", "Not Found")
        {:stop, :normal, st}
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
  defp process_ws_frames([{0x1, text} | rest], %{port: port, socket: sock} = st) do
    case JSON.decode(text) do
      {:ok, %{"name" => name} = msg} when is_binary(name) ->
        if WombatLive.Security.reserved_event_name?(name) do
          :gen_tcp.send(sock, WombatLive.WS.encode_text("{\"type\":\"error\",\"msg\":\"reserved event name\"}"))
          process_ws_frames(rest, st)
        else
          params = WombatLive.Security.strip_reserved_params(Map.get(msg, "params", %{}))
          case run_worker_step(port, %{"op" => "event", "name" => name, "params" => params}, st) do
            {:ok, st2} -> process_ws_frames(rest, st2)
            {:error, st2} -> {:stop, st2}
          end
        end
      _ ->
        process_ws_frames(rest, st)
    end
  end
  defp process_ws_frames([_ | rest], st), do: process_ws_frames(rest, st)

  defp dispatch_to_worker(port, msg, st) do
    case run_worker_step(port, msg, st) do
      {:ok, st2} -> {:noreply, st2}
      {:error, st2} -> {:stop, :normal, st2}
    end
  end

  defp run_worker_step(port, msg, %{socket: sock} = st) do
    case WombatLive.PortClient.call(port, msg) do
      {:ok, raw_resp} ->
        :gen_tcp.send(sock, WombatLive.WS.encode_text(raw_resp))
        case JSON.decode(raw_resp) do
          {:ok, %{"effects" => effects}} when is_list(effects) ->
            execute_effects(effects)
          _ -> :ok
        end
        {:ok, st}
      {:error, _} ->
        {:error, st}
    end
  end

  defp execute_effects(effects) do
    for fx <- effects do
      case fx do
        %{"kind" => "broadcast", "topic" => topic, "event" => ev, "payload" => payload} ->
          WombatLive.PubSub.broadcast(self(), topic, ev, payload)
        %{"kind" => "schedule", "delayMs" => ms, "event" => ev} when is_integer(ms) ->
          Process.send_after(self(), {:scheduled_event, ev}, max(ms, 1))
        %{"kind" => "sql", "name" => sql, "args" => args} ->
          if WombatLive.PgWorker.running?() do
            case WombatLive.PgWorker.exec(sql, args) do
              {:ok, %{"ok" => true}} -> :ok
              other -> IO.puts(:stderr, "[WombatLive] PostgreSQL SQL error: #{inspect(other)}")
            end
          else
            IO.puts("[WombatLive] SQL effect -> #{sql}(#{Enum.join(args, ", ")})")
          end
        %{"kind" => "pg_query", "reqId" => req_id, "sql" => sql, "args" => args} ->
          if WombatLive.PgWorker.running?() do
            pg_res =
              case WombatLive.PgWorker.exec(sql, args) do
                {:ok, map} when is_map(map) -> map
                other -> %{"ok" => false, "err" => inspect(other)}
              end
            send(self(), {:db_reply, req_id, pg_res})
          else
            send(self(), {:db_reply, req_id, %{"ok" => false, "err" => "PgWorker not configured"}})
          end
        %{"kind" => "pg_tx", "reqId" => req_id, "stmts" => stmts} when is_list(stmts) ->
          if WombatLive.PgWorker.running?() do
            pg_res =
              case WombatLive.PgWorker.tx(stmts) do
                {:ok, map} when is_map(map) -> map
                other -> %{"ok" => false, "err" => inspect(other), "rolledBack" => true}
              end
            send(self(), {:db_reply, req_id, pg_res})
          else
            send(self(), {:db_reply, req_id, %{"ok" => false, "err" => "PgWorker not configured", "rolledBack" => true}})
          end
        %{"kind" => "pg_notify", "payload" => spec} ->
          if WombatLive.PgWorker.running?() do
            case String.split(spec, ":", parts: 2) do
              [ch, pl] -> WombatLive.PgWorker.notify(ch, pl)
              _ -> :ok
            end
          end
        _ -> :ok
      end
    end
  end

  # --- Minimal HTTP/1.1 Parser & Writer ---

  defp read_http_request(sock, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {idx, 4} ->
        head = binary_part(acc, 0, idx)
        [req_line | hdr_lines] = String.split(head, "\r\n")
        [method, target | _] = String.split(req_line, " ")
        headers =
          Enum.reduce(hdr_lines, %{}, fn line, m ->
            case String.split(line, ":", parts: 2) do
              [k, v] -> Map.put(m, String.downcase(String.trim(k)), String.trim(v))
              _ -> m
            end
          end)
        {:ok, {method, target, headers}}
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

  defp send_http(sock, status, reason, ctype, body) do
    resp =
      "HTTP/1.1 #{status} #{reason}\r\n" <>
      "Content-Type: #{ctype}\r\n" <>
      "Content-Length: #{byte_size(body)}\r\n" <>
      "Cache-Control: no-store\r\n" <>
      "X-Content-Type-Options: nosniff\r\n" <>
      "Connection: close\r\n\r\n" <>
      body
    :gen_tcp.send(sock, resp)
  end
end

defmodule WombatLive.Acceptor do
  @moduledoc false
  use Task

  def start_link(opts), do: Task.start_link(__MODULE__, :run, [opts])

  def run(%{port: port, worker_bin: bin, client_js: js, session_secret: secret, allowed_origins: origins}) do
    {:ok, listen} =
      :gen_tcp.listen(port, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        backlog: 128
      ])
    {:ok, actual_port} = :inet.port(listen)
    IO.puts("[WombatLive] BEAM/OTP server listening on http://127.0.0.1:#{actual_port} (worker=#{Path.basename(bin)})")
    accept_loop(listen, bin, js, secret, origins)
  end

  defp accept_loop(listen, bin, js, secret, origins) do
    case :gen_tcp.accept(listen) do
      {:ok, sock} ->
        case DynamicSupervisor.start_child(
               WombatLive.SessionSup,
               {WombatLive.Session, %{
                 socket: sock,
                 worker_bin: bin,
                 client_js: js,
                 session_secret: secret,
                 allowed_origins: origins
               }}
             ) do
          {:ok, pid} ->
            :ok = :gen_tcp.controlling_process(sock, pid)
            send(pid, :socket_ready)
          _ ->
            :gen_tcp.close(sock)
        end
        accept_loop(listen, bin, js, secret, origins)
      {:error, :closed} ->
        :ok
    end
  end
end

# --- CLI Entrypoint ---

{opts, _, _} =
  OptionParser.parse(System.argv(),
    strict: [
      worker: :string,
      port: :integer,
      client: :string,
      pg_dsn: :string,
      pg_bin: :string,
      pg_listen: :string,
      session_secret: :string,
      allowed_origins: :string
    ]
  )

worker_bin = Path.expand(opts[:worker] || raise("missing --worker <compiled_wombat_bin>"))
port = opts[:port] || 4000
default_js = Path.expand("../client/wombat_live.js", __DIR__)
client_js = File.read!(Path.expand(opts[:client] || default_js))
pg_dsn = opts[:pg_dsn] || System.get_env("DATABASE_URL")
default_pg_bin = Path.expand("../build/wombat_pg", __DIR__)
pg_bin = Path.expand(opts[:pg_bin] || default_pg_bin)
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

pg_children =
  if pg_dsn && pg_dsn != "" do
    base = [{WombatLive.PgWorker, %{pg_bin: pg_bin, pg_dsn: pg_dsn}}]
    if pg_listen && pg_listen != "" do
      base ++ [{WombatLive.PgListener, %{pg_bin: pg_bin, pg_dsn: pg_dsn, channels: pg_listen}}]
    else
      base
    end
  else
    []
  end

children =
  [WombatLive.PubSub] ++
  pg_children ++
  [
    {WombatLive.SSRWorker, worker_bin},
    {DynamicSupervisor, name: WombatLive.SessionSup, strategy: :one_for_one},
    {WombatLive.Acceptor, %{
      port: port,
      worker_bin: worker_bin,
      client_js: client_js,
      session_secret: session_secret,
      allowed_origins: allowed_origins
    }}
  ]

{:ok, _sup} = Supervisor.start_link(children, strategy: :one_for_one, name: WombatLive.Supervisor)
Process.sleep(:infinity)
