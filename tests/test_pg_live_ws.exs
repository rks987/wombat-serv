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
      "--pg-bin", pg_bin,
      "--pg-dsn", pg_dsn,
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

  # 7. External out-of-band PostgreSQL INSERT + NOTIFY (via psql!) -> live browser tabs patch automatically!
  {_, 0} =
    System.cmd("psql", [
      pg_dsn,
      "-c",
      "INSERT INTO todos(title) VALUES ('Inserted via psql'); SELECT pg_notify('wombat_todos', 'external_psql');"
    ])
  _t1_ext = PgWsClient.recv_until_contains(tab1, "Inserted via psql")
  _t2_ext = PgWsClient.recv_until_contains(tab2, "Inserted via psql")

  :gen_tcp.close(tab1)
  :gen_tcp.close(tab2)
  IO.puts("[pg-live-ws] Full-Stack %^secure Zero-Authority Wombat4 + BEAM/OTP + PostgreSQL 18 LISTEN/NOTIFY OK")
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
