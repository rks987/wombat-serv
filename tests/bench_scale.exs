#!/usr/bin/env elixir
# tests/bench_scale.exs -- Zero-Dependency Concurrent WebSocket Load Benchmark for Phase 1
#
# Usage:
#   elixir tests/bench_scale.exs <counter_worker_bin> [clients=500] [workers=4] [events_per_client=4] [rooms=25]
#
# Demonstrates Phase 1 concurrency scaling:
#   - Connects N simultaneous RFC 6455 WebSocket clients across a fixed pool of W Wombat4 OS workers.
#   - Measures connection ramp-up rate, total Wombat4 OS worker RSS, event throughput,
#     p50/p95/p99 round-trip latency, and clean session teardown (`workers.sessions == 0`).

defmodule ScaleBench do
  import Bitwise

  def ws_connect(port, path) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, nodelay: true], 10_000)
    key = Base.encode64(:crypto.strong_rand_bytes(16))
    req =
      "GET #{path} HTTP/1.1\r\n" <>
      "Host: 127.0.0.1:#{port}\r\n" <>
      "Upgrade: websocket\r\n" <>
      "Connection: Upgrade\r\n" <>
      "Sec-WebSocket-Key: #{key}\r\n" <>
      "Sec-WebSocket-Version: 13\r\n\r\n"
    :ok = :gen_tcp.send(sock, req)
    {:ok, resp} = read_hdr(sock, <<>>)
    true = String.contains?(resp, "101 Switching Protocols")
    sock
  end

  defp read_hdr(sock, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {_, 4} -> {:ok, acc}
      :nomatch ->
        {:ok, chunk} = :gen_tcp.recv(sock, 0, 10_000)
        read_hdr(sock, acc <> chunk)
    end
  end

  def ws_send_json(sock, map) do
    payload = JSON.encode!(map)
    mask = :crypto.strong_rand_bytes(4)
    len = byte_size(payload)
    hdr =
      cond do
        len < 126 -> <<0x81, 0x80 ||| len>>
        len < 65_536 -> <<0x81, 0x80 ||| 126, len::16>>
        true -> <<0x81, 0x80 ||| 127, len::64>>
      end
    full = div(len, 4)
    rem_b = rem(len, 4)
    key =
      case rem_b do
        0 -> :binary.copy(mask, full)
        _ -> :binary.copy(mask, full) <> binary_part(mask, 0, rem_b)
      end
    masked = :crypto.exor(payload, key)
    :ok = :gen_tcp.send(sock, hdr <> mask <> masked)
  end

  def ws_recv_patch(sock, timeout \\ 10_000) do
    {:ok, <<_fin::1, _rsv::3, op::4, 0::1, len7::7>>} = :gen_tcp.recv(sock, 2, timeout)
    len =
      case len7 do
        126 -> {:ok, <<l::16>>} = :gen_tcp.recv(sock, 2, timeout); l
        127 -> {:ok, <<l::64>>} = :gen_tcp.recv(sock, 8, timeout); l
        n -> n
      end
    payload = if len == 0, do: <<>>, else: elem(:gen_tcp.recv(sock, len, timeout), 1)
    if op == 0x1 do
      JSON.decode!(payload)
    else
      ws_recv_patch(sock, timeout)
    end
  end

  def http_get_json(port, path) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
    :ok = :gen_tcp.send(sock, "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n")
    raw = recv_all(sock, <<>>)
    :gen_tcp.close(sock)
    [_head, body] = String.split(raw, "\r\n\r\n", parts: 2)
    JSON.decode!(body)
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, c} -> recv_all(sock, acc <> c)
      {:error, :closed} -> acc
    end
  end

  def wait_listening(port, attempts \\ 60) do
    case :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 200) do
      {:ok, s} -> :gen_tcp.close(s); :ok
      {:error, _} when attempts > 0 -> Process.sleep(100); wait_listening(port, attempts - 1)
      {:error, e} -> raise "Server failed to start: #{inspect(e)}"
    end
  end

  defp all_descendants(pid_str) do
    case System.cmd("pgrep", ["-P", pid_str]) do
      {out, 0} ->
        kids = out |> String.split(~r/\s+/, trim: true)
        kids ++ Enum.flat_map(kids, &all_descendants/1)
      _ ->
        []
    end
  end

  def child_worker_rss_kb(server_ospid, worker_basename) do
    pids = all_descendants(Integer.to_string(server_ospid))
    prefix = String.slice(worker_basename, 0, 15)
    matched =
      Enum.filter(pids, fn pid ->
        case File.read("/proc/#{pid}/comm") do
          {:ok, comm} -> String.contains?(String.trim(comm), prefix)
          _ -> false
        end
      end)
    rss =
      Enum.reduce(matched, 0, fn pid, acc ->
        case File.read("/proc/#{pid}/status") do
          {:ok, st} ->
            case Regex.run(~r/VmRSS:\s+(\d+)\s+kB/, st) do
              [_, kb] -> acc + String.to_integer(kb)
              _ -> acc
            end
          _ -> acc
        end
      end)
    {length(matched), rss}
  end

  def percentile(sorted, p) when sorted != [] do
    n = length(sorted)
    idx = min(max(round(Float.ceil(p / 100.0 * n)) - 1, 0), n - 1)
    Enum.at(sorted, idx)
  end
end

args = System.argv()
{mode, pos_args} =
  case args do
    ["--relay" | rest] -> {:relay, rest}
    ["--nif" | rest] -> {:nif, rest}
    other -> {:port, other}
  end

worker_target = Enum.at(pos_args, 0) || raise("usage: elixir tests/bench_scale.exs [--relay|--nif] <worker_bin_or_nif_so> [clients=500] [workers=4] [events_per_client=4] [rooms=100]")
clients = String.to_integer(Enum.at(pos_args, 1) || "500")
workers = String.to_integer(Enum.at(pos_args, 2) || "4")
events_per_client = String.to_integer(Enum.at(pos_args, 3) || "4")
rooms = String.to_integer(Enum.at(pos_args, 4) || "100")

server_script = Path.expand("../beam/wombat_live_server.exs", __DIR__)
{:ok, l} = :gen_tcp.listen(0, [:binary, reuseaddr: true])
{:ok, port} = :inet.port(l)
:gen_tcp.close(l)

worker_flag = if mode == :nif, do: "--worker-nif", else: "--worker"

srv =
  Port.open({:spawn_executable, System.find_executable("elixir")}, [
    :binary,
    :stderr_to_stdout,
    args: [
      server_script,
      worker_flag, worker_target,
      "--port", Integer.to_string(port),
      "--workers", Integer.to_string(workers),
      "--acceptors", "4",
      "--max-sessions", Integer.to_string(clients + 200),
      "--rate-limit-burst", "0",
      "--ws-ping-ms", "0",
      "--ws-hibernate-ms", "0"
    ]
  ])

{:os_pid, srv_ospid} = Port.info(srv, :os_pid)
ScaleBench.wait_listening(port)

try do
  if mode == :relay do
    # Pair up clients in 2-client rooms so each broadcast has 1 deterministic peer receiver
    pair_rooms = max(div(clients, 2), 1)
    IO.puts("[bench-relay] Connecting #{clients} simultaneous Hybrid WASM Relay clients across #{pair_rooms} topics (0 worker sessions)...")
    t0 = System.monotonic_time(:microsecond)
    parent = self()

    client_pids =
      for i <- 0..(clients - 1) do
        room = "wasm_r#{rem(i, pair_rooms)}"
        is_sender = i < pair_rooms
        spawn_link(fn ->
          sock = ScaleBench.ws_connect(port, "/live/relay?topic=#{room}")
          send(parent, {:connected, self()})
          receive do
            :go ->
              if is_sender do
                for seq <- 1..events_per_client do
                  ScaleBench.ws_send_json(sock, %{
                    "type" => "broadcast",
                    "topic" => room,
                    "event" => "updated",
                    "payload" => Integer.to_string(seq)
                  })
                end
                send(parent, {:done, self(), []})
              else
                lats =
                  for _ <- 1..events_per_client do
                    ts = System.monotonic_time(:microsecond)
                    %{"kind" => "pubsub"} = ScaleBench.ws_recv_patch(sock)
                    (System.monotonic_time(:microsecond) - ts) / 1000.0
                  end
                send(parent, {:done, self(), lats})
              end
              receive do
                :close -> :gen_tcp.close(sock)
              end
          end
        end)
      end

    for _ <- 1..clients do
      receive do
        {:connected, _} -> :ok
      after
        20_000 -> raise "Timed out waiting for relay clients to connect"
      end
    end
    connect_ms = (System.monotonic_time(:microsecond) - t0) / 1000.0
    stats_peak = ScaleBench.http_get_json(port, "/stats")
    0 = stats_peak["workers"]["sessions"]

    t1 = System.monotonic_time(:microsecond)
    for pid <- client_pids, do: send(pid, :go)
    for _ <- 1..clients do
      receive do
        {:done, _, _} -> :ok
      after
        30_000 -> raise "Timed out waiting for relay broadcast completion"
      end
    end
    burst_sec = (System.monotonic_time(:microsecond) - t1) / 1_000_000.0
    total_relays = pair_rooms * events_per_client
    for pid <- client_pids, do: send(pid, :close)

    IO.puts("[bench-relay] Results:")
    IO.puts("  Simultaneous Relay WS   : #{clients} (across #{pair_rooms} paired topics)")
    IO.puts("  Wombat worker sessions  : 0 (100% browser WASM offload!)")
    IO.puts("  Total Wombat worker RSS : #{Float.round(stats_peak["workers"]["totalRssKb"] / 1024.0, 2)} MiB (idle pool only)")
    IO.puts("  Connect ramp-up         : #{Float.round(connect_ms, 1)} ms (#{round(clients / (connect_ms / 1000.0))} conn/s)")
    IO.puts("  PubSub relay throughput : #{total_relays} cross-tab messages in #{Float.round(burst_sec, 3)} s (#{round(total_relays / burst_sec)} msg/s)")
    IO.puts("[bench-relay] PHASE 2 HYBRID WASM RELAY BENCHMARK PASSED")
  else
  mode_label = if mode == :nif, do: "Zero-Pipe NIF shards", else: "Wombat4 OS workers"
  IO.puts("[bench-scale] Connecting #{clients} simultaneous WebSocket clients across #{rooms} rooms -> #{workers} #{mode_label}...")

  t0 = System.monotonic_time(:microsecond)
  parent = self()

  # Spawn all clients concurrently, hold connections open simultaneously, then run synchronized burst!
  client_pids =
    for i <- 1..clients do
      room = "r#{rem(i, rooms)}"
      spawn_link(fn ->
        sock = ScaleBench.ws_connect(port, "/live/ws?room=#{room}")
        send(parent, {:connected, self()})
        receive do
          :go ->
            lats =
              for _ <- 1..events_per_client do
                ts = System.monotonic_time(:microsecond)
                ScaleBench.ws_send_json(sock, %{"type" => "event", "name" => "inc", "params" => %{}})
                %{"type" => "patch"} = ScaleBench.ws_recv_patch(sock)
                (System.monotonic_time(:microsecond) - ts) / 1000.0
              end
            send(parent, {:done, self(), lats})
            receive do
              :close -> :gen_tcp.close(sock)
            end
        end
      end)
    end

  for _ <- 1..clients do
    receive do
      {:connected, _} -> :ok
    after
      20_000 -> raise "Timed out waiting for all #{clients} clients to connect"
    end
  end
  connect_ms = (System.monotonic_time(:microsecond) - t0) / 1000.0

  stats_peak = ScaleBench.http_get_json(port, "/stats")
  {os_worker_procs, total_rss_kb} =
    if mode == :nif do
      {0, stats_peak["workers"]["totalRssKb"]}
    else
      ScaleBench.child_worker_rss_kb(srv_ospid, Path.basename(worker_target))
    end

  t1 = System.monotonic_time(:microsecond)
  for pid <- client_pids, do: send(pid, :go)

  all_lats =
    Enum.flat_map(1..clients, fn _ ->
      receive do
        {:done, _, lats} -> lats
      after
        30_000 -> raise "Timed out waiting for clients to complete events"
      end
    end)
  burst_sec = (System.monotonic_time(:microsecond) - t1) / 1_000_000.0
  total_events = clients * events_per_client
  sorted = Enum.sort(all_lats)

  for pid <- client_pids, do: send(pid, :close)

  # Wait for session teardown to verify zero leaks
  wait_zero = fn f, attempts ->
    st = ScaleBench.http_get_json(port, "/stats")
    if st["workers"]["sessions"] == 0 do
      st
    else
      if attempts > 1 do
        Process.sleep(50)
        f.(f, attempts - 1)
      else
        raise "Worker sessions did not drain to 0: #{inspect(st)}"
      end
    end
  end
  _ = wait_zero.(wait_zero, 60)

  # Assertions verifying multiplexing worked!
  ^workers = stats_peak["workers"]["poolSize"]
  ^clients = stats_peak["workers"]["sessions"]
  if mode == :port and os_worker_procs > 0, do: ^workers = os_worker_procs

  IO.puts("[bench-scale] Results (#{mode}):")
  IO.puts("  Simultaneous WS clients : #{clients} (across #{rooms} rooms)")
  IO.puts("  Worker shards (#{mode})    : #{workers} (per-shard sessions: #{inspect(stats_peak["workers"]["perShard"], charlists: :as_lists)})")
  if total_rss_kb > 0 do
    rss_label = if mode == :nif, do: "BEAM+NIF total RSS     ", else: "Total Wombat worker RSS"
    IO.puts("  #{rss_label} : #{Float.round(total_rss_kb / 1024.0, 2)} MiB (#{Float.round(total_rss_kb / clients, 1)} KiB/client)")
  end
  IO.puts("  Connect ramp-up         : #{Float.round(connect_ms, 1)} ms (#{round(clients / (connect_ms / 1000.0))} conn/s)")
  IO.puts("  Event throughput        : #{total_events} client events in #{Float.round(burst_sec, 3)} s (#{round(total_events / burst_sec)} events/s)")
  IO.puts("  Client RTT latency      : p50=#{Float.round(ScaleBench.percentile(sorted, 50), 2)} ms, p95=#{Float.round(ScaleBench.percentile(sorted, 95), 2)} ms, p99=#{Float.round(ScaleBench.percentile(sorted, 99), 2)} ms")
  IO.puts("  Post-close worker leaks : 0 sessions remaining")
  IO.puts("[bench-scale] CONCURRENCY BENCHMARK PASSED (#{mode})")
  end
after
  if Port.info(srv) != nil do
    System.cmd("kill", ["-TERM", Integer.to_string(srv_ospid)])
    try do Port.close(srv) catch _, _ -> :ok end
  end
end
