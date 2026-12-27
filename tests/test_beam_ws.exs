#!/usr/bin/env elixir
# tests/test_beam_ws.exs -- Live End-to-End HTTP + RFC 6455 WebSocket + PubSub + Timer Test
#
# Usage:
#   elixir tests/test_beam_ws.exs <counter_worker_bin> <checkout_worker_bin>

defmodule WsTestClient do
  import Bitwise

  def http_get(port, path) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 3_000)
    req = "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"
    :ok = :gen_tcp.send(sock, req)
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

  def ws_connect(port, path \\ "/live/ws") do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 3_000)
    key = Base.encode64(:crypto.strong_rand_bytes(16))
    req =
      "GET #{path} HTTP/1.1\r\n" <>
      "Host: 127.0.0.1:#{port}\r\n" <>
      "Upgrade: websocket\r\n" <>
      "Connection: Upgrade\r\n" <>
      "Sec-WebSocket-Key: #{key}\r\n" <>
      "Sec-WebSocket-Version: 13\r\n\r\n"
    :ok = :gen_tcp.send(sock, req)
    {:ok, resp} = read_until_hdr(sock, <<>>)
    true = String.contains?(resp, "101 Switching Protocols")
    expected_accept = :crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11") |> Base.encode64()
    true = String.contains?(resp, expected_accept)
    sock
  end

  defp read_until_hdr(sock, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {_, 4} -> {:ok, acc}
      :nomatch ->
        {:ok, chunk} = :gen_tcp.recv(sock, 0, 3_000)
        read_until_hdr(sock, acc <> chunk)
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
    masked = mask_payload(payload, mask)
    :ok = :gen_tcp.send(sock, hdr <> mask <> masked)
  end

  defp mask_payload(payload, <<m0, m1, m2, m3>>) do
    m = {m0, m1, m2, m3}
    for(<<b <- payload>>, do: b)
    |> Enum.with_index()
    |> Enum.map(fn {b, i} -> bxor(b, elem(m, rem(i, 4))) end)
    |> :erlang.list_to_binary()
  end

  def ws_recv_json(sock, timeout \\ 4_000) do
    {:ok, <<_fin::1, _rsv::3, 0x1::4, 0::1, len7::7>>} = :gen_tcp.recv(sock, 2, timeout)
    len =
      case len7 do
        126 ->
          {:ok, <<l::16>>} = :gen_tcp.recv(sock, 2, timeout)
          l
        127 ->
          {:ok, <<l::64>>} = :gen_tcp.recv(sock, 8, timeout)
          l
        n -> n
      end
    {:ok, payload} = :gen_tcp.recv(sock, len, timeout)
    JSON.decode!(payload)
  end

  def wait_listening(server_port, attempts \\ 40) do
    case :gen_tcp.connect({127, 0, 0, 1}, server_port, [:binary, active: false], 200) do
      {:ok, s} -> :gen_tcp.close(s); :ok
      {:error, _} when attempts > 0 ->
        Process.sleep(100)
        wait_listening(server_port, attempts - 1)
      {:error, err} ->
        raise "Server on port #{server_port} did not come up: #{inspect(err)}"
    end
  end

  def start_server(server_script, worker_bin, tcp_port) do
    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :stderr_to_stdout,
        args: [server_script, "--worker", worker_bin, "--port", Integer.to_string(tcp_port)]
      ])
    wait_listening(tcp_port)
    port
  end

  def stop_server(port) do
    if Port.info(port) != nil do
      case Port.info(port, :os_pid) do
        {:os_pid, ospid} -> System.cmd("kill", ["-TERM", Integer.to_string(ospid)])
        _ -> :ok
      end
      try do
        Port.close(port)
      catch
        _, _ -> :ok
      end
    end
  end
end

[counter_bin, checkout_bin] = System.argv()
server_script = Path.expand("../beam/wombat_live_server.exs", __DIR__)

# Pick two free local TCP ports via ephemeral binds
free_port = fn ->
  {:ok, l} = :gen_tcp.listen(0, [:binary, reuseaddr: true])
  {:ok, p} = :inet.port(l)
  :gen_tcp.close(l)
  p
end

p1 = free_port.()
p2 = free_port.()

# === 1. Test Counter LiveView (HTTP SSR + Query Params + 2-Tab WebSocket PubSub) ===
srv1 = WsTestClient.start_server(server_script, counter_bin, p1)
try do
  html = WsTestClient.http_get(p1, "/")
  true = String.contains?(html, "200 OK")
  true = String.contains?(html, "Wombat4 Live Counter")
  true = String.contains?(html, "data-w-click=\"inc\"")

  html10 = WsTestClient.http_get(p1, "/?start=10")
  true = String.contains?(html10, "<strong>10</strong>")

  js = WsTestClient.http_get(p1, "/wombat_live.js")
  true = String.contains?(js, "window.WombatLive")

  health = WsTestClient.http_get(p1, "/health")
  true = String.contains?(health, "{\"status\":\"ok\"}")

  # Two live browser tabs connected simultaneously
  tab1 = WsTestClient.ws_connect(p1)
  tab2 = WsTestClient.ws_connect(p1)

  # Tab 1 clicks "+" -> Tab 1 gets patch (count=1) AND Tab 2 gets BEAM PubSub sync patch!
  WsTestClient.ws_send_json(tab1, %{"type" => "event", "name" => "inc", "params" => %{}})
  msg1 = WsTestClient.ws_recv_json(tab1)
  "patch" = msg1["type"]
  1 = msg1["seq"]
  true = Enum.any?(msg1["ops"], fn op -> op["op"] == "text" and op["v"] == "1" end)

  msg2 = WsTestClient.ws_recv_json(tab2)
  "patch" = msg2["type"]
  true = Enum.any?(msg2["ops"], fn op -> op["op"] == "text" and op["v"] == "1" end)
  true = Enum.any?(msg2["ops"], fn op -> op["op"] == "text" and op["v"] == "Synced via BEAM PubSub" end)

  # Tab 1 locks counter, then inc is a no-op (0 DOM ops!)
  WsTestClient.ws_send_json(tab1, %{"type" => "event", "name" => "toggle_lock", "params" => %{}})
  _lock_msg = WsTestClient.ws_recv_json(tab1)
  WsTestClient.ws_send_json(tab1, %{"type" => "event", "name" => "inc", "params" => %{}})
  blocked = WsTestClient.ws_recv_json(tab1)
  [] = blocked["ops"]

  :gen_tcp.close(tab1)
  :gen_tcp.close(tab2)
  IO.puts("[beam-ws] Counter SSR + QueryMount + 2-Tab PubSub + Lock OK")
after
  WsTestClient.stop_server(srv1)
end

# === 2. Test Checkout LiveView (Auth Guard + Double-Click Guard + BEAM `fxSchedule` Timer) ===
srv2 = WsTestClient.start_server(server_script, checkout_bin, p2)
try do
  ws = WsTestClient.ws_connect(p2)

  # Review while logged out -> blocked (0 patches)
  WsTestClient.ws_send_json(ws, %{"type" => "event", "name" => "review", "params" => %{}})
  blocked_rev = WsTestClient.ws_recv_json(ws)
  [] = blocked_rev["ops"]

  # Add item -> login -> review -> submit
  WsTestClient.ws_send_json(ws, %{"type" => "event", "name" => "add_item", "params" => %{}})
  _ = WsTestClient.ws_recv_json(ws)
  WsTestClient.ws_send_json(ws, %{"type" => "event", "name" => "login", "params" => %{}})
  _ = WsTestClient.ws_recv_json(ws)
  WsTestClient.ws_send_json(ws, %{"type" => "event", "name" => "review", "params" => %{}})
  _ = WsTestClient.ws_recv_json(ws)
  WsTestClient.ws_send_json(ws, %{"type" => "event", "name" => "submit", "params" => %{}})
  sub_msg = WsTestClient.ws_recv_json(ws)
  true = Enum.any?(sub_msg["effects"], fn fx -> fx["kind"] == "schedule" and fx["event"] == "payment_ok" end)

  # Immediate double-click submit -> 0 ops, 0 effects!
  WsTestClient.ws_send_json(ws, %{"type" => "event", "name" => "submit", "params" => %{}})
  dbl_msg = WsTestClient.ws_recv_json(ws)
  [] = dbl_msg["ops"]
  [] = dbl_msg["effects"]

  # Wait for BEAM Process.send_after(800ms) to trigger `payment_ok` automatically!
  settled = WsTestClient.ws_recv_json(ws, 3_000)
  "patch" = settled["type"]
  settled_json = JSON.encode!(settled)
  true = String.contains?(settled_json, "Order confirmed: ord-wombat-001")

  :gen_tcp.close(ws)
  IO.puts("[beam-ws] Checkout AuthGuard + DoubleClick + BEAM fxSchedule Auto-Settle OK")
after
  WsTestClient.stop_server(srv2)
end

IO.puts("[beam-ws] ALL LIVE SERVER TESTS PASSED")
