#!/usr/bin/env elixir
# tests/test_cluster_pg.exs -- Phase 3 Live 2-Node Distributed BEAM Cluster (:pg) + Zero-Pipe NIF + Prometheus /metrics Test
#
# Usage:
#   elixir tests/test_cluster_pg.exs <counter_nif_so> <counter_worker_bin>
#
# Boots TWO independent distributed BEAM nodes:
#   - Node A (`--worker-nif` Zero-Pipe Pinned-Thread Wombat4 NIF + `--pubsub-backend pg`)
#   - Node B (`--worker` OS Port Wombat4 worker + `--pubsub-backend pg`)
# Verifies:
#   1. Automatic BEAM clustering (`--cluster-peers`) -> `wombat_cluster_nodes 2`
#   2. Zero-Pipe NIF SSR + WebSocket VPatch + clean 0-leak teardown
#   3. Cross-node LiveView PubSub (Tab 1 on Node A clicks `+` -> Tab 2 on Node B patches via `:pg`)
#   4. Cross-node Hybrid WASM Relay (`/live/relay` on Node A -> `/live/relay` on Node B, 0 worker sessions)
#   5. Standard Prometheus `/metrics` exposition format (counters, gauges, latency histogram buckets)

defmodule ClusterClient do
  import Bitwise

  def http_get(port, path) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 4_000)
    :ok = :gen_tcp.send(sock, "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n")
    raw = recv_all(sock, <<>>)
    :gen_tcp.close(sock)
    raw
  end

  def http_get_body(port, path) do
    raw = http_get(port, path)
    [head, body] = String.split(raw, "\r\n\r\n", parts: 2)
    {head, body}
  end

  def http_get_json(port, path) do
    {_head, body} = http_get_body(port, path)
    JSON.decode!(body)
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 4_000) do
      {:ok, c} -> recv_all(sock, acc <> c)
      {:error, :closed} -> acc
    end
  end

  def ws_connect(port, path) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 4_000)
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
        {:ok, c} = :gen_tcp.recv(sock, 0, 4_000)
        read_hdr(sock, acc <> c)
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
    key = if rem_b == 0, do: :binary.copy(mask, full), else: :binary.copy(mask, full) <> binary_part(mask, 0, rem_b)
    :ok = :gen_tcp.send(sock, hdr <> mask <> :crypto.exor(payload, key))
  end

  def ws_recv_json(sock, timeout \\ 5_000) do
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

  def wait_listening(port, attempts \\ 60) do
    case :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 200) do
      {:ok, s} -> :gen_tcp.close(s); :ok
      {:error, _} when attempts > 0 -> Process.sleep(100); wait_listening(port, attempts - 1)
      {:error, e} -> raise "Node on port #{port} did not start: #{inspect(e)}"
    end
  end

  def wait_cluster_size(port, expected, attempts \\ 50) do
    st = http_get_json(port, "/stats")
    if length(st["clusterNodes"]) >= expected do
      st
    else
      if attempts > 1 do
        Process.sleep(100)
        wait_cluster_size(port, expected, attempts - 1)
      else
        raise "Cluster did not form #{expected} nodes on port #{port}: #{inspect(st)}"
      end
    end
  end

  def wait_sessions_zero(port, attempts \\ 40) do
    st = http_get_json(port, "/stats")
    if st["workers"]["sessions"] == 0 do
      :ok
    else
      if attempts > 1 do
        Process.sleep(50)
        wait_sessions_zero(port, attempts - 1)
      else
        raise "Expected 0 sessions on port #{port}, got: #{inspect(st)}"
      end
    end
  end

  def stop_node(port_handle) do
    if Port.info(port_handle) != nil do
      case Port.info(port_handle, :os_pid) do
        {:os_pid, ospid} -> System.cmd("kill", ["-TERM", Integer.to_string(ospid)])
        _ -> :ok
      end
      try do Port.close(port_handle) catch _, _ -> :ok end
    end
  end
end

[nif_so, worker_bin] = System.argv()
server_script = Path.expand("../beam/wombat_live_server.exs", __DIR__)

# Ensure epmd daemon is running for distributed BEAM node discovery
case System.find_executable("epmd") do
  nil -> :ok
  epmd -> System.cmd(epmd, ["-daemon"])
end

free_port = fn ->
  {:ok, l} = :gen_tcp.listen(0, [:binary, reuseaddr: true])
  {:ok, p} = :inet.port(l)
  :gen_tcp.close(l)
  p
end

pA = free_port.()
pB = free_port.()
suffix = Integer.to_string(:erlang.unique_integer([:positive]))
node_a = "wombat_a_#{suffix}@127.0.0.1"
node_b = "wombat_b_#{suffix}@127.0.0.1"
cookie = "wombat_cluster_cookie_#{suffix}"

srv_a =
  Port.open({:spawn_executable, System.find_executable("elixir")}, [
    :binary,
    :stderr_to_stdout,
    args: [
      "--name", node_a,
      "--cookie", cookie,
      server_script,
      "--worker-nif", nif_so,
      "--port", Integer.to_string(pA),
      "--workers", "2",
      "--pubsub-backend", "pg",
      "--cluster-peers", node_b,
      "--ws-ping-ms", "0"
    ]
  ])

srv_b =
  Port.open({:spawn_executable, System.find_executable("elixir")}, [
    :binary,
    :stderr_to_stdout,
    args: [
      "--name", node_b,
      "--cookie", cookie,
      server_script,
      "--worker", worker_bin,
      "--port", Integer.to_string(pB),
      "--workers", "2",
      "--pubsub-backend", "pg",
      "--cluster-peers", node_a,
      "--ws-ping-ms", "0"
    ]
  ])

try do
  ClusterClient.wait_listening(pA)
  ClusterClient.wait_listening(pB)

  # 1. Verify 2-node distributed BEAM cluster formed automatically via --cluster-peers!
  stA = ClusterClient.wait_cluster_size(pA, 2)
  stB = ClusterClient.wait_cluster_size(pB, 2)
  "nif" = stA["workers"]["mode"]
  "port" = stB["workers"]["mode"]
  "pg" = stA["pubsub"]
  "pg" = stB["pubsub"]

  # 2. Verify Zero-Pipe NIF SSR rendering on Node A
  {_h, html_nif} = ClusterClient.http_get_body(pA, "/?start=15")
  true = String.contains?(html_nif, "Wombat4 Live Counter (NIF)")
  true = String.contains?(html_nif, "<strong>15</strong>")

  # 3. Cross-Node LiveView PubSub over OTP `:pg` (Node A NIF -> Node B OS Port!)
  tabA = ClusterClient.ws_connect(pA, "/live/ws?room=cluster")
  tabB = ClusterClient.ws_connect(pB, "/live/ws?room=cluster")
  # Allow brief `:pg` process group sync across BEAM nodes
  Process.sleep(150)

  ClusterClient.ws_send_json(tabA, %{"type" => "event", "name" => "inc", "params" => %{}})
  msgA = ClusterClient.ws_recv_json(tabA)
  "patch" = msgA["type"]
  true = Enum.any?(msgA["ops"], fn op -> op["op"] == "text" and op["v"] == "1" end)
  true = Enum.any?(msgA["ops"], fn op -> op["op"] == "text" and op["v"] == "Updated locally (NIF)" end)

  msgB = ClusterClient.ws_recv_json(tabB)
  "patch" = msgB["type"]
  true = Enum.any?(msgB["ops"], fn op -> op["op"] == "text" and op["v"] == "1" end)
  true = Enum.any?(msgB["ops"], fn op -> op["op"] == "text" and op["v"] == "Synced via BEAM PubSub" end)

  # 4. Cross-Node Hybrid WASM Relay (`/live/relay` Node A -> Node B!)
  rA = ClusterClient.ws_connect(pA, "/live/relay?topic=hybrid_cluster")
  rB = ClusterClient.ws_connect(pB, "/live/relay?topic=hybrid_cluster")
  Process.sleep(150)

  ClusterClient.ws_send_json(rA, %{
    "type" => "broadcast",
    "topic" => "hybrid_cluster",
    "event" => "updated",
    "payload" => "99"
  })
  relayedB = ClusterClient.ws_recv_json(rB)
  "pubsub" = relayedB["kind"]
  "hybrid_cluster" = relayedB["topic"]
  "99" = relayedB["payload"]

  # 5. Prometheus `/metrics` exposition check on Node A (NIF) & Node B (Port)
  {mHead, mBody} = ClusterClient.http_get_body(pA, "/metrics")
  true = String.contains?(mHead, "text/plain; version=0.0.4")
  true = String.contains?(mBody, "wombat_cluster_nodes 2")
  true = String.contains?(mBody, "wombat_ws_connections_total 2")
  true = String.contains?(mBody, "wombat_events_total 1")
  true = String.contains?(mBody, "wombat_relay_messages_total 1")
  true = String.contains?(mBody, "wombat_worker_step_duration_ms_bucket{le=\"+Inf\"}")
  true = String.contains?(mBody, "wombat_worker_step_duration_ms_sum")
  true = String.contains?(mBody, "wombat_worker_rss_bytes")

  for s <- [tabA, tabB, rA, rB], do: :gen_tcp.close(s)
  ClusterClient.wait_sessions_zero(pA)
  ClusterClient.wait_sessions_zero(pB)

  IO.puts("[cluster-pg] 2-Node Distributed BEAM (:pg) + Zero-Pipe NIF + Cross-Node LiveView/Relay + Prometheus /metrics OK")
after
  ClusterClient.stop_node(srv_a)
  ClusterClient.stop_node(srv_b)
end
