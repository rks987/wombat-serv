#!/usr/bin/env elixir
# tests/test_beam_ws.exs -- Live End-to-End HTTP + RFC 6455 WebSocket + PubSub + Timer + Security Tests
#
# Usage:
#   elixir tests/test_beam_ws.exs <counter_worker_bin> <checkout_worker_bin>

defmodule WsTestClient do
  import Bitwise

  def http_keepalive_req(sock, port, path, extra_headers \\ []) do
    hdrs = Enum.map_join(extra_headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)
    req = "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n#{hdrs}Connection: keep-alive\r\n\r\n"
    :ok = :gen_tcp.send(sock, req)
    {:ok, head, rest} = read_http_head(sock, <<>>)
    [_, cl_str] = Regex.run(~r/Content-Length:\s*(\d+)/i, head)
    cl = String.to_integer(cl_str)
    body = read_exact(sock, rest, cl)
    {head, body}
  end

  defp read_http_head(sock, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {idx, 4} ->
        head = binary_part(acc, 0, idx)
        rest = binary_part(acc, idx + 4, byte_size(acc) - idx - 4)
        {:ok, head, rest}
      :nomatch ->
        {:ok, chunk} = :gen_tcp.recv(sock, 0, 3_000)
        read_http_head(sock, acc <> chunk)
    end
  end

  defp read_exact(_sock, buf, need) when byte_size(buf) >= need do
    binary_part(buf, 0, need)
  end
  defp read_exact(sock, buf, need) do
    {:ok, chunk} = :gen_tcp.recv(sock, 0, 3_000)
    read_exact(sock, buf <> chunk, need)
  end

  def http_get(port, path, extra_headers \\ []) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 3_000)
    hdrs = Enum.map_join(extra_headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)
    req = "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n#{hdrs}Connection: close\r\n\r\n"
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

  def ws_connect_raw(port, path \\ "/live/ws", extra_headers \\ []) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 3_000)
    key = Base.encode64(:crypto.strong_rand_bytes(16))
    hdrs = Enum.map_join(extra_headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)
    req =
      "GET #{path} HTTP/1.1\r\n" <>
      "Host: 127.0.0.1:#{port}\r\n" <>
      "Upgrade: websocket\r\n" <>
      "Connection: Upgrade\r\n" <>
      "Sec-WebSocket-Key: #{key}\r\n" <>
      "Sec-WebSocket-Version: 13\r\n" <>
      hdrs <> "\r\n"
    :ok = :gen_tcp.send(sock, req)
    {:ok, resp} = read_until_hdr(sock, <<>>)
    {sock, key, resp}
  end

  def ws_connect(port, path \\ "/live/ws", extra_headers \\ []) do
    {sock, key, resp} = ws_connect_raw(port, path, extra_headers)
    true = String.contains?(resp, "101 Switching Protocols")
    expected_accept = :crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11") |> Base.encode64()
    true = String.contains?(resp, expected_accept)
    sock
  end

  defp read_until_hdr(sock, acc) do
    if String.ends_with?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      {:ok, byte} = :gen_tcp.recv(sock, 1, 3_000)
      read_until_hdr(sock, acc <> byte)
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

  def ws_recv_frame(sock, timeout \\ 4_000) do
    case :gen_tcp.recv(sock, 2, timeout) do
      {:ok, <<_fin::1, _rsv::3, opcode::4, 0::1, len7::7>>} ->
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
        payload =
          if len == 0 do
            <<>>
          else
            {:ok, p} = :gen_tcp.recv(sock, len, timeout)
            p
          end
        {:ok, opcode, payload}
      other ->
        other
    end
  end

  def ws_recv_json(sock, timeout \\ 4_000) do
    {:ok, 0x1, payload} = ws_recv_frame(sock, timeout)
    JSON.decode!(payload)
  end

  def http_get_json(port, path) do
    raw = http_get(port, path)
    [_head, body] = String.split(raw, "\r\n\r\n", parts: 2)
    JSON.decode!(body)
  end

  def wait_worker_sessions_zero(port, attempts \\ 30) do
    stats = http_get_json(port, "/stats")
    if stats["workers"]["sessions"] == 0 do
      :ok
    else
      if attempts > 1 do
        Process.sleep(50)
        wait_worker_sessions_zero(port, attempts - 1)
      else
        raise "Expected 0 worker sessions after disconnect, got: #{inspect(stats)}"
      end
    end
  end

  def sign_session(claims, secret) do
    payload = JSON.encode!(claims) |> Base.url_encode64(padding: false)
    sig = :crypto.mac(:hmac, :sha256, secret, payload) |> Base.url_encode64(padding: false)
    payload <> "." <> sig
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

  def start_server(server_script, worker_bin, tcp_port, extra_args \\ []) do
    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :stderr_to_stdout,
        args: [server_script, "--worker", worker_bin, "--port", Integer.to_string(tcp_port)] ++ extra_args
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
test_secret = "wombat-test-hmac-secret-key-2027"

free_port = fn ->
  {:ok, l} = :gen_tcp.listen(0, [:binary, reuseaddr: true])
  {:ok, p} = :inet.port(l)
  :gen_tcp.close(l)
  p
end

p1 = free_port.()
p2 = free_port.()
p3 = free_port.()
p4 = free_port.()

# === 1. Test Counter LiveView (Multiplexed Pool + SSR + ETag/304 + Topic-Scoped PubSub + Origin Guard) ===
srv1 = WsTestClient.start_server(server_script, counter_bin, p1, [
  "--session-secret", test_secret,
  "--workers", "2",
  "--acceptors", "2"
])
try do
  html = WsTestClient.http_get(p1, "/")
  true = String.contains?(html, "200 OK")
  true = String.contains?(html, "Wombat4 Live Counter")
  true = String.contains?(html, "data-w-click=\"inc\"")

  html10 = WsTestClient.http_get(p1, "/?start=10")
  true = String.contains?(html10, "<strong>10</strong>")

  # CSWSH protection: cross-origin WebSocket upgrade must be rejected with 403!
  {evil_sock, _, evil_resp} = WsTestClient.ws_connect_raw(p1, "/live/ws", [{"Origin", "https://evil.example"}])
  true = String.contains?(evil_resp, "403 Forbidden")
  :gen_tcp.close(evil_sock)

  # Static JS returns ETag, supports gzip Content-Encoding, HTTP/1.1 Keep-Alive, and 304 Not Modified!
  {:ok, ka_sock} = :gen_tcp.connect({127, 0, 0, 1}, p1, [:binary, active: false], 3_000)
  {h_health, b_health} = WsTestClient.http_keepalive_req(ka_sock, p1, "/health")
  true = String.contains?(h_health, "200 OK")
  true = String.contains?(h_health, "Connection: keep-alive")
  true = b_health == "{\"status\":\"ok\"}"

  {h_js, b_js_plain} = WsTestClient.http_keepalive_req(ka_sock, p1, "/wombat_live.js")
  true = String.contains?(h_js, "Cache-Control: public, max-age=3600")
  true = String.contains?(b_js_plain, "window.WombatLive")
  [_, etag] = Regex.run(~r/ETag: ("[^"]+")/, h_js)

  {h_gz, b_js_gz} = WsTestClient.http_keepalive_req(ka_sock, p1, "/wombat_live.js", [{"Accept-Encoding", "gzip, deflate"}])
  true = String.contains?(h_gz, "Content-Encoding: gzip")
  true = byte_size(b_js_gz) < byte_size(b_js_plain)
  true = :zlib.gunzip(b_js_gz) == b_js_plain
  :gen_tcp.close(ka_sock)

  js304 = WsTestClient.http_get(p1, "/wombat_live.js", [{"If-None-Match", etag}])
  true = String.contains?(js304, "304 Not Modified")

  # Reconnect resync frame (`?resync=1`) delivers fresh body snapshot immediately!
  resync_ws = WsTestClient.ws_connect(p1, "/live/ws?start=7&resync=1", [{"Origin", "http://127.0.0.1:#{p1}"}])
  resync_msg = WsTestClient.ws_recv_json(resync_ws)
  "resync" = resync_msg["type"]
  true = String.contains?(resync_msg["body"], "<strong>7</strong>")
  :gen_tcp.close(resync_ws)
  WsTestClient.wait_worker_sessions_zero(p1)

  # Two live browser tabs connected simultaneously (matching Origin allowed)
  tab1 = WsTestClient.ws_connect(p1, "/live/ws", [{"Origin", "http://127.0.0.1:#{p1}"}])
  tab2 = WsTestClient.ws_connect(p1, "/live/ws", [{"Origin", "http://127.0.0.1:#{p1}"}])

  # Topic-scoped Registry PubSub isolation: room=alpha tabs vs room=beta tab!
  alpha1 = WsTestClient.ws_connect(p1, "/live/ws?room=alpha", [{"Origin", "http://127.0.0.1:#{p1}"}])
  alpha2 = WsTestClient.ws_connect(p1, "/live/ws?room=alpha", [{"Origin", "http://127.0.0.1:#{p1}"}])
  beta1  = WsTestClient.ws_connect(p1, "/live/ws?room=beta",  [{"Origin", "http://127.0.0.1:#{p1}"}])

  # Multiplexed pool hosts all 5 sessions across only 2 OS worker shards!
  st_live = WsTestClient.http_get_json(p1, "/stats")
  2 = st_live["workers"]["poolSize"]
  5 = st_live["workers"]["sessions"]

  # Client trying to spoof reserved `__pubsub:counter:updated` is rejected!
  WsTestClient.ws_send_json(tab1, %{"type" => "event", "name" => "__pubsub:counter:updated", "params" => %{"payload" => "999"}})
  spoof_err = WsTestClient.ws_recv_json(tab1)
  "error" = spoof_err["type"]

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

  # Room isolation: alpha1 increments -> alpha2 receives PubSub sync, beta1 does NOT!
  WsTestClient.ws_send_json(alpha1, %{"type" => "event", "name" => "inc", "params" => %{}})
  _a1 = WsTestClient.ws_recv_json(alpha1)
  a2 = WsTestClient.ws_recv_json(alpha2)
  true = Enum.any?(a2["ops"], fn op -> op["op"] == "text" and op["v"] == "Synced via BEAM PubSub" end)
  # Verify beta1 got zero stray frames: its first event has seq=1 and count=1 (not 2!)
  WsTestClient.ws_send_json(beta1, %{"type" => "event", "name" => "inc", "params" => %{}})
  b1 = WsTestClient.ws_recv_json(beta1)
  1 = b1["seq"]
  true = Enum.any?(b1["ops"], fn op -> op["op"] == "text" and op["v"] == "1" end)

  # Tab 1 locks counter, then inc is a no-op (0 DOM ops!)
  WsTestClient.ws_send_json(tab1, %{"type" => "event", "name" => "toggle_lock", "params" => %{}})
  _lock_msg = WsTestClient.ws_recv_json(tab1)
  WsTestClient.ws_send_json(tab1, %{"type" => "event", "name" => "inc", "params" => %{}})
  blocked = WsTestClient.ws_recv_json(tab1)
  [] = blocked["ops"]

  for s <- [tab1, tab2, alpha1, alpha2, beta1], do: :gen_tcp.close(s)
  WsTestClient.wait_worker_sessions_zero(p1)
  IO.puts("[beam-ws] Counter SSR + ETag/304 + MuxPool + Topic-Scoped PubSub + Lock + Origin/Spoof Guard OK")
after
  WsTestClient.stop_server(srv1)
end

# === 2. Test Checkout LiveView (HMAC Session + Query-Spoof Rejection + Timer-Spoof Rejection + fxSchedule) ===
srv2 = WsTestClient.start_server(server_script, checkout_bin, p2, ["--session-secret", test_secret])
try do
  # Query-string auth spoofing (`/?user=admin&__session:user=admin`) MUST stay Logged out!
  spoof_html = WsTestClient.http_get(p2, "/?user=admin&__session:user=admin")
  true = String.contains?(spoof_html, "Logged out")

  # Tampered HMAC cookie MUST stay Logged out!
  bad_cookie_html = WsTestClient.http_get(p2, "/", [{"Cookie", "wombat_session=eyJ1c2VyIjoiYWRtaW4ifQ.badsignature"}])
  true = String.contains?(bad_cookie_html, "Logged out")

  # Valid HMAC-SHA256 signed session cookie authenticates cleanly!
  valid_tok = WsTestClient.sign_session(%{"user" => "alice"}, test_secret)
  authed_html = WsTestClient.http_get(p2, "/", [{"Cookie", "wombat_session=#{valid_tok}"}])
  true = String.contains?(authed_html, "Logged in")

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

  # Browser trying to spoof `payment_ok` directly -> ignored (0 ops, does NOT confirm!)
  WsTestClient.ws_send_json(ws, %{"type" => "event", "name" => "payment_ok", "params" => %{"order_id" => "forged"}})
  spoof_pay = WsTestClient.ws_recv_json(ws)
  [] = spoof_pay["ops"]

  # Immediate double-click submit -> 0 ops, 0 effects!
  WsTestClient.ws_send_json(ws, %{"type" => "event", "name" => "submit", "params" => %{}})
  dbl_msg = WsTestClient.ws_recv_json(ws)
  [] = dbl_msg["ops"]
  [] = dbl_msg["effects"]

  # Wait for trusted BEAM Process.send_after(800ms) timer to settle `payment_ok`!
  settled = WsTestClient.ws_recv_json(ws, 3_000)
  "patch" = settled["type"]
  settled_json = JSON.encode!(settled)
  true = String.contains?(settled_json, "Order confirmed: ord-wombat-001")

  :gen_tcp.close(ws)
  WsTestClient.wait_worker_sessions_zero(p2)
  IO.puts("[beam-ws] Checkout AuthGuard + HMAC Session + SpoofGuard + DoubleClick + BEAM fxSchedule Auto-Settle OK")
after
  WsTestClient.stop_server(srv2)
end

# === 3. Phase 1 Guardrails: Rate Limiting, max_children (503), WS Ping/Pong Idle Reaper ===
srv3 = WsTestClient.start_server(server_script, counter_bin, p3, [
  "--workers", "1",
  "--max-sessions", "2",
  "--rate-limit-burst", "3",
  "--rate-limit-refill", "1",
  "--ws-ping-ms", "150",
  "--ws-idle-ms", "450"
])
try do
  c1 = WsTestClient.ws_connect(p3, "/live/ws?room=guard")
  c2 = WsTestClient.ws_connect(p3, "/live/ws?room=guard2")

  # 3rd simultaneous connection hits max_sessions=2 -> 503 Service Unavailable!
  cap_resp = WsTestClient.http_get(p3, "/health")
  true = String.contains?(cap_resp, "503 Service Unavailable")

  # Token bucket allows 3 burst events, rejects 4th immediate event with "rate limited"!
  for _ <- 1..3 do
    WsTestClient.ws_send_json(c1, %{"type" => "event", "name" => "inc", "params" => %{}})
    %{"type" => "patch"} = WsTestClient.ws_recv_json(c1)
  end
  WsTestClient.ws_send_json(c1, %{"type" => "event", "name" => "inc", "params" => %{}})
  rl_err = WsTestClient.ws_recv_json(c1)
  "error" = rl_err["type"]
  "rate limited" = rl_err["msg"]

  # Heartbeat sends Ping (0x9) and idle reaper sends Close (0x8) when client stays silent!
  {:ok, 0x9, _} = WsTestClient.ws_recv_frame(c2, 1_500)
  wait_close = fn f, attempts ->
    case WsTestClient.ws_recv_frame(c2, 1_500) do
      {:ok, 0x8, _} -> :ok
      {:error, :closed} -> :ok
      {:ok, 0x9, _} when attempts > 0 -> f.(f, attempts - 1)
      other -> raise "Expected idle WS close, got: #{inspect(other)}"
    end
  end
  :ok = wait_close.(wait_close, 6)

  :gen_tcp.close(c1)
  :gen_tcp.close(c2)
  IO.puts("[beam-ws] Phase 1 Guardrails (RateLimit + MaxSessions 503 + WS Ping/Idle Reaper) OK")
after
  WsTestClient.stop_server(srv3)
end

# === 4. Phase 2: Idle Session Hibernation/Wake-Up, Worker RSS Stats & Hybrid WASM PubSub Relay ===
srv4 = WsTestClient.start_server(server_script, counter_bin, p4, [
  "--workers", "2",
  "--ws-ping-ms", "0",
  "--ws-hibernate-ms", "200"
])
try do
  # 4a. Idle session hibernation evicts LiveSession from Wombat worker while keeping WS open!
  hib_ws = WsTestClient.ws_connect(p4, "/live/ws?start=5", [{"Origin", "http://127.0.0.1:#{p4}"}])
  st_awake = WsTestClient.http_get_json(p4, "/stats")
  1 = st_awake["workers"]["sessions"]
  true = st_awake["workers"]["totalRssKb"] > 0

  # Wait > 200ms -> worker session is evicted (`sessions == 0`) while TCP socket stays alive!
  WsTestClient.wait_worker_sessions_zero(p4)

  # Sending an event wakes the hibernated session transparently (`resync` + `patch`)!
  WsTestClient.ws_send_json(hib_ws, %{"type" => "event", "name" => "inc", "params" => %{}})
  wake_resync = WsTestClient.ws_recv_json(hib_ws)
  "resync" = wake_resync["type"]
  true = String.contains?(wake_resync["body"], "<strong>5</strong>")
  wake_patch = WsTestClient.ws_recv_json(hib_ws)
  "patch" = wake_patch["type"]
  true = Enum.any?(wake_patch["ops"], fn op -> op["op"] == "text" and op["v"] == "6" end)
  :gen_tcp.close(hib_ws)
  WsTestClient.wait_worker_sessions_zero(p4)

  # 4b. Hybrid WASM PubSub Relay (`/live/relay`): 0 Wombat worker sessions used + CSWSH Origin guard!
  {evil_r, _, evil_r_resp} = WsTestClient.ws_connect_raw(p4, "/live/relay", [{"Origin", "https://evil.example"}])
  true = String.contains?(evil_r_resp, "403 Forbidden")
  :gen_tcp.close(evil_r)

  r1 = WsTestClient.ws_connect(p4, "/live/relay", [{"Origin", "http://127.0.0.1:#{p4}"}])
  r2 = WsTestClient.ws_connect(p4, "/live/relay", [{"Origin", "http://127.0.0.1:#{p4}"}])
  WsTestClient.ws_send_json(r1, %{"type" => "subscribe", "topic" => "counter:wasm"})
  WsTestClient.ws_send_json(r2, %{"type" => "subscribe", "topic" => "counter:wasm"})
  Process.sleep(40)

  # Confirm ZERO Wombat4 OS worker sessions mounted for hybrid relay clients!
  st_relay = WsTestClient.http_get_json(p4, "/stats")
  0 = st_relay["workers"]["sessions"]

  WsTestClient.ws_send_json(r1, %{"type" => "broadcast", "topic" => "counter:wasm", "event" => "updated", "payload" => "42"})
  relayed = WsTestClient.ws_recv_json(r2)
  "pubsub" = relayed["kind"]
  "counter:wasm" = relayed["topic"]
  "updated" = relayed["event"]
  "42" = relayed["payload"]

  :gen_tcp.close(r1)
  :gen_tcp.close(r2)
  IO.puts("[beam-ws] Phase 2 (Keep-Alive + Gzip + Resync + Idle Hibernation + Hybrid WASM Relay) OK")
after
  WsTestClient.stop_server(srv4)
end

IO.puts("[beam-ws] ALL LIVE SERVER TESTS PASSED")
