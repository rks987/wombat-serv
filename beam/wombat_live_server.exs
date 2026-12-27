#!/usr/bin/env elixir
# beam/wombat_live_server.exs -- Zero-Dependency BEAM/OTP LiveView Server for Wombat4
#
# Usage:
#   elixir beam/wombat_live_server.exs --worker <path/to/compiled_wombat_worker> \
#     [--port 4000] [--client client/wombat_live.js] \
#     [--pg-dsn "host=... dbname=..."] [--pg-bin build/wombat_pg] [--pg-listen wombat_todos]
#
# Architecture:
#   - OTP `Supervisor` (:one_for_one):
#       1. `WombatLive.PubSub`     -- monitors live sessions & fans out broadcasts/Postgres NOTIFY
#       2. `WombatLive.PgWorker`   -- (optional) supervised `libpq` OTP Port for SQL & pg_notify
#       3. `WombatLive.PgListener` -- (optional) supervised `libpq` LISTEN/NOTIFY poll() Port
#       4. `WombatLive.SSRWorker`  -- supervised OTP Port serving stateless `GET /` SSR pages
#       5. `WombatLive.SessionSup` -- `DynamicSupervisor` isolating each client socket + Wombat4 Port
#       6. `WombatLive.Acceptor`   -- `:gen_tcp` listener spawning supervised `WombatLive.Session`s
#   - Implements HTTP/1.1 + RFC 6455 WebSocket natively with Erlang/Elixir stdlib (0 Hex deps).

defmodule WombatLive.WS do
  @moduledoc false
  import Bitwise

  @ws_guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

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
      {:ok, len, after_len} ->
        mask_bytes = if masked == 1, do: 4, else: 0
        if byte_size(after_len) >= mask_bytes + len do
          <<mask::binary-size(mask_bytes), payload::binary-size(len), tail::binary>> = after_len
          unmasked = if masked == 1, do: unmask(payload, mask), else: payload
          decode_frames(tail, [{opcode, unmasked} | acc])
        else
          {Enum.reverse(acc), orig}
        end
      :incomplete ->
        {Enum.reverse(acc), orig}
    end
  end
  def decode_frames(rest, acc), do: {Enum.reverse(acc), rest}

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

  def open(worker_bin, args \\ []) do
    Port.open({:spawn_executable, worker_bin}, [
      :binary,
      {:line, 1_048_576},
      :use_stdio,
      :exit_status,
      {:args, args}
    ])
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

  def notify(channel, payload) do
    GenServer.call(__MODULE__, {:notify, channel, payload}, 10_000)
  end

  @impl true
  def init(%{pg_bin: pg_bin, pg_dsn: pg_dsn}) do
    port = WombatLive.PortClient.open(pg_bin, ["--dsn", pg_dsn])
    {:ok, %{port: port}}
  end

  @impl true
  def handle_call({:query, sql, params}, _from, %{port: port} = st) do
    case WombatLive.PortClient.call(port, %{"op" => "query", "sql" => sql, "params" => params}) do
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
    port = WombatLive.PortClient.open(pg_bin, ["--dsn", pg_dsn, "--listen", channels])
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

  def render_page(params \\ %{}) do
    GenServer.call(__MODULE__, {:mount, params}, 10_000)
  end

  @impl true
  def init(worker_bin) do
    port = WombatLive.PortClient.open(worker_bin)
    {:ok, %{bin: worker_bin, port: port}}
  end

  @impl true
  def handle_call({:mount, params}, _from, %{port: port} = st) do
    case WombatLive.PortClient.call(port, %{"op" => "mount", "params" => params}) do
      {:ok, raw} ->
        case JSON.decode(raw) do
          {:ok, %{"html" => html}} -> {:reply, {:ok, html}, st}
          other -> {:reply, {:error, other}, st}
        end
      {:error, reason} ->
        {:stop, reason, {:error, reason}, st}
    end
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

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init(%{socket: sock, worker_bin: bin, client_js: js, pg_params: pg_params}) do
    {:ok, %{socket: sock, worker_bin: bin, client_js: js, pg_params: pg_params, mode: :http, port: nil, buf: <<>>}}
  end

  @impl true
  def handle_info(:socket_ready, %{socket: sock} = st) do
    case read_http_request(sock, <<>>) do
      {:ok, req} -> route_http(req, st)
      :closed -> {:stop, :normal, st}
    end
  end

  def handle_info({:tcp, sock, data}, %{socket: sock, mode: :ws, buf: buf} = st) do
    {frames, rem_buf} = WombatLive.WS.decode_frames(buf <> data)
    case process_ws_frames(frames, %{st | buf: rem_buf}) do
      {:continue, st2} ->
        :inet.setopts(sock, active: :once)
        {:noreply, st2}
      {:stop, st2} ->
        {:stop, :normal, st2}
    end
  end

  def handle_info({:tcp_closed, _sock}, st), do: {:stop, :normal, st}
  def handle_info({:tcp_error, _sock, _reason}, st), do: {:stop, :normal, st}

  def handle_info({:pubsub, topic, event, payload}, %{mode: :ws, port: port} = st) do
    dispatch_to_worker(port, %{"op" => "info", "topic" => topic, "event" => event, "payload" => payload}, st)
  end

  def handle_info({:scheduled_event, ev_name}, %{mode: :ws, port: port} = st) do
    dispatch_to_worker(port, %{"op" => "event", "name" => ev_name, "params" => %{}}, st)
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

  defp route_http({method, target, headers}, %{socket: sock, client_js: js, worker_bin: bin, pg_params: pg_params} = st) do
    {path, raw_query_params} = parse_target(target)
    query_params = Map.merge(pg_params, raw_query_params)
    upgrade = Map.get(headers, "upgrade", "") |> String.downcase()

    cond do
      method == "GET" and path == "/live/ws" and upgrade == "websocket" ->
        ws_key = Map.get(headers, "sec-websocket-key", "")
        accept = WombatLive.WS.accept_key(ws_key)
        resp =
          "HTTP/1.1 101 Switching Protocols\r\n" <>
          "Upgrade: websocket\r\n" <>
          "Connection: Upgrade\r\n" <>
          "Sec-WebSocket-Accept: #{accept}\r\n\r\n"
        :gen_tcp.send(sock, resp)
        port = WombatLive.PortClient.open(bin)
        {:ok, _mounted} = WombatLive.PortClient.call(port, %{"op" => "mount", "params" => query_params})
        WombatLive.PubSub.subscribe(self())
        :inet.setopts(sock, active: :once)
        {:noreply, %{st | mode: :ws, port: port}}

      method == "GET" and path == "/" ->
        case WombatLive.SSRWorker.render_page(query_params) do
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
  defp process_ws_frames([{0x1, text} | rest], %{port: port} = st) do
    case JSON.decode(text) do
      {:ok, %{"name" => name} = msg} ->
        params = Map.get(msg, "params", %{})
        case run_worker_step(port, %{"op" => "event", "name" => name, "params" => params}, st) do
          {:ok, st2} -> process_ws_frames(rest, st2)
          {:error, st2} -> {:stop, st2}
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
      "Connection: close\r\n\r\n" <>
      body
    :gen_tcp.send(sock, resp)
  end
end

defmodule WombatLive.Acceptor do
  @moduledoc false
  use Task

  def start_link(opts), do: Task.start_link(__MODULE__, :run, [opts])

  def run(%{port: port, worker_bin: bin, client_js: js, pg_params: pg_params}) do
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
    accept_loop(listen, bin, js, pg_params)
  end

  defp accept_loop(listen, bin, js, pg_params) do
    case :gen_tcp.accept(listen) do
      {:ok, sock} ->
        case DynamicSupervisor.start_child(
               WombatLive.SessionSup,
               {WombatLive.Session, %{socket: sock, worker_bin: bin, client_js: js, pg_params: pg_params}}
             ) do
          {:ok, pid} ->
            :ok = :gen_tcp.controlling_process(sock, pid)
            send(pid, :socket_ready)
          _ ->
            :gen_tcp.close(sock)
        end
        accept_loop(listen, bin, js, pg_params)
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
      pg_listen: :string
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

pg_params =
  if pg_dsn && pg_dsn != "" do
    %{"pg_dsn" => pg_dsn, "pg_bin" => pg_bin}
  else
    %{}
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
    {WombatLive.Acceptor, %{port: port, worker_bin: worker_bin, client_js: client_js, pg_params: pg_params}}
  ]

{:ok, _sup} = Supervisor.start_link(children, strategy: :one_for_one, name: WombatLive.Supervisor)
Process.sleep(:infinity)
