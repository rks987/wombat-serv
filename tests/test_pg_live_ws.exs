#!/usr/bin/env elixir
# tests/test_pg_live_ws.exs -- Full-Stack %^secure Live Test: Zero-Authority Wombat4 + BEAM/OTP + PostgreSQL 18
#
# Usage:
#   elixir tests/test_pg_live_ws.exs <todos_pg_worker_bin> <wombat_pg_bin> <pg_dsn>

defmodule PgWsClient do
  import Bitwise

  def http_get(port, path) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 3_000)
    :ok = :gen_tcp.send(sock, "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n")
    body = recv_all(sock, <<>>)
    :gen_tcp.close(sock)
    body
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 3_000) do
      {:ok, chunk} -> recv_all(sock, acc <> chunk)
      {:error, :closed} -> acc
    end
  end

  def ws_connect(port) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 3_000)
    key = Base.encode64(:crypto.strong_rand_bytes(16))
    req =
      "GET /live/ws HTTP/1.1\r\n" <>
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
        {:ok, chunk} = :gen_tcp.recv(sock, 0, 3_000)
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
    m = for(<<b <- mask>>, do: b) |> List.to_tuple()
    masked =
      for(<<b <- payload>>, do: b)
      |> Enum.with_index()
      |> Enum.map(fn {b, i} -> bxor(b, elem(m, rem(i, 4))) end)
      |> :erlang.list_to_binary()
    :ok = :gen_tcp.send(sock, hdr <> mask <> masked)
  end

  def ws_recv_json(sock, timeout \\ 4_000) do
    {:ok, <<_fin::1, _rsv::3, 0x1::4, 0::1, len7::7>>} = :gen_tcp.recv(sock, 2, timeout)
    len =
      case len7 do
        126 -> {:ok, <<l::16>>} = :gen_tcp.recv(sock, 2, timeout); l
        127 -> {:ok, <<l::64>>} = :gen_tcp.recv(sock, 8, timeout); l
        n -> n
      end
    {:ok, payload} = :gen_tcp.recv(sock, len, timeout)
    JSON.decode!(payload)
  end

  def recv_until_contains(sock, needle, attempts \\ 8) do
    msg = ws_recv_json(sock, 4_000)
    enc = JSON.encode!(msg)
    if String.contains?(enc, needle) do
      msg
    else
      if attempts > 1 do
        recv_until_contains(sock, needle, attempts - 1)
      else
        raise "Did not see #{inspect(needle)}; last frame: #{enc}"
      end
    end
  end

  def http_get_json(port, path) do
    raw = http_get(port, path)
    [_head, body] = String.split(raw, "\r\n\r\n", parts: 2)
    JSON.decode!(body)
  end

  def wait_worker_sessions_zero(port, attempts \\ 30) do
    st = http_get_json(port, "/stats")
    if st["workers"]["sessions"] == 0 do
      :ok
    else
      if attempts > 1 do
        Process.sleep(50)
        wait_worker_sessions_zero(port, attempts - 1)
      else
        raise "Expected 0 worker sessions after disconnect, got: #{inspect(st)}"
      end
    end
  end

  def wait_listening(port, attempts \\ 40) do
    case :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 200) do
      {:ok, s} -> :gen_tcp.close(s); :ok
      {:error, _} when attempts > 0 ->
        Process.sleep(100)
        wait_listening(port, attempts - 1)
      {:error, e} -> raise "Server failed to listen: #{inspect(e)}"
    end
  end
end

[worker_bin, pg_bin, pg_dsn] = System.argv()
server_script = Path.expand("../beam/wombat_live_server.exs", __DIR__)

{:ok, l} = :gen_tcp.listen(0, [:binary, reuseaddr: true])
{:ok, tcp_port} = :inet.port(l)
:gen_tcp.close(l)

srv =
  Port.open({:spawn_executable, System.find_executable("elixir")}, [
    :binary,
    :stderr_to_stdout,
    args: [
      server_script,
      "--worker", worker_bin,
      "--port", Integer.to_string(tcp_port),
      "--workers", "2",
      "--pg-bin", pg_bin,
      "--pg-dsn", pg_dsn,
      "--pg-pool-size", "2",
      "--pg-read-dsn", pg_dsn,
      "--pg-read-pool-size", "2",
      "--pg-listen", "wombat_todos"
    ]
  ])

PgWsClient.wait_listening(tcp_port)
# Brief pause to ensure WombatLive.PgListener has completed LISTEN
Process.sleep(250)

try do
  # 1. Initial SSR hydrated via BEAM `fxPgTx("init_todos", ...)` -> zero worker `runCmd`!
  html0 = PgWsClient.http_get(tcp_port, "/")
  true = String.contains?(html0, "Wombat4 + BEAM/OTP + PostgreSQL Todos")
  true = String.contains?(html0, "0 item(s)")

  # 2. Query-string pg_bin/pg_dsn overwrite attempt MUST be ignored!
  html_spoof = PgWsClient.http_get(tcp_port, "/?pg_bin=/bin/false&pg_dsn=host=/nonexistent")
  true = String.contains?(html_spoof, "0 item(s)")

  # 3. Open two live WebSocket tabs
  tab1 = PgWsClient.ws_connect(tcp_port)
  tab2 = PgWsClient.ws_connect(tcp_port)

  # 4. Tab 1 adds a todo -> persisted via BEAM PgWorker -> Postgres NOTIFY -> BOTH tabs patch via `fxPgQuery`!
  PgWsClient.ws_send_json(tab1, %{"type" => "event", "name" => "add", "params" => %{"title" => "Ship Wombat4 + Postgres"}})
  _t1_ok = PgWsClient.recv_until_contains(tab1, "Ship Wombat4 + Postgres")
  _t2_ok = PgWsClient.recv_until_contains(tab2, "Ship Wombat4 + Postgres")

  # 5. Reload SSR (`GET /`) -> persisted directly in PostgreSQL 18 (hydrated via `fxPgTx` + `db_reply`)!
  html1 = PgWsClient.http_get(tcp_port, "/")
  true = String.contains?(html1, "Ship Wombat4 + Postgres")
  true = String.contains?(html1, "1 item(s)")

  # 6. Invalid non-numeric id on delete rejected cleanly by `validatePosNat` (row remains intact!)
  PgWsClient.ws_send_json(tab1, %{"type" => "event", "name" => "delete", "params" => %{"id" => "1; DROP TABLE todos"}})
  _bad_del = PgWsClient.ws_recv_json(tab1)
  html_still = PgWsClient.http_get(tcp_port, "/")
  true = String.contains?(html_still, "1 item(s)")

  # 7. Open 6 more live tabs (8 total across 2 workers + 4 pooled PG conns!) and trigger external psql NOTIFY
  extra_tabs = for _ <- 1..6, do: PgWsClient.ws_connect(tcp_port)
  all_tabs = [tab1, tab2 | extra_tabs]

  {_, 0} =
    System.cmd("psql", [
      pg_dsn,
      "-c",
      "INSERT INTO todos(title) VALUES ('Inserted via psql'); SELECT pg_notify('wombat_todos', 'external_psql');"
    ])
  for t <- all_tabs do
    _ = PgWsClient.recv_until_contains(t, "Inserted via psql")
  end

  # Trigger a second NOTIFY wave so replica connections hit cached prepared statements!
  {_, 0} = System.cmd("psql", [pg_dsn, "-c", "SELECT pg_notify('wombat_todos', 'wave2');"])
  for t <- all_tabs do
    _ = PgWsClient.recv_until_contains(t, "wave2")
  end

  # 8. Verify pooled worker/PG primary+replica split, prepared-statement hits, coalescing & Prometheus /metrics!
  st_live = PgWsClient.http_get_json(tcp_port, "/stats")
  2 = st_live["workers"]["poolSize"]
  8 = st_live["workers"]["sessions"]
  2 = st_live["pg"]["poolSize"]
  "primary" = st_live["pg"]["role"]
  true = st_live["pg"]["txs"] > 0
  true = st_live["pg"]["batches"] > 0
  2 = st_live["pgReplica"]["poolSize"]
  "replica" = st_live["pgReplica"]["role"]
  true = st_live["pgReplica"]["queries"] >= 16
  true = (st_live["pg"]["prepHits"] + st_live["pgReplica"]["prepHits"]) > 0

  metrics_raw = PgWsClient.http_get(tcp_port, "/metrics")
  true = String.contains?(metrics_raw, "wombat_pg_batches_total{role=\"primary\"}")
  true = String.contains?(metrics_raw, "wombat_pg_queries_total{role=\"replica\"}")
  true = String.contains?(metrics_raw, "wombat_pg_wait_ms_total{role=\"replica\"}")

  for t <- all_tabs, do: :gen_tcp.close(t)
  PgWsClient.wait_worker_sessions_zero(tcp_port)
  IO.puts(
    "[pg-live-ws] Full-Stack %^secure Zero-Authority Wombat4 + BEAM/OTP + PostgreSQL 18 LISTEN/NOTIFY + Read/Write Split OK " <>
      "(8 tabs / 2 workers / 2 primary + 2 replica conns, prepHits=#{st_live["pg"]["prepHits"] + st_live["pgReplica"]["prepHits"]}, coalesced=#{st_live["pgReplica"]["coalesced"]})"
  )
after
  if Port.info(srv) != nil do
    case Port.info(srv, :os_pid) do
      {:os_pid, ospid} -> System.cmd("kill", ["-TERM", Integer.to_string(ospid)])
      _ -> :ok
    end
    try do
      Port.close(srv)
    catch
      _, _ -> :ok
    end
  end
end
