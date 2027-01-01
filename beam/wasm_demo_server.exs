#!/usr/bin/env elixir
# Static HTTP server for the Emscripten WebAssembly LiveView browser demo.
# Usage: elixir beam/wasm_demo_server.exs [--port 4000]

defmodule WombatWasm.DemoServer do
  @routes %{
    "/" => {"text/html; charset=utf-8", "client/wasm_demo.html"},
    "/wombat_live.js" => {"application/javascript; charset=utf-8", "client/wombat_live.js"},
    "/wasm/counter_wasm.js" =>
      {"application/javascript; charset=utf-8", "build/wasm/counter_wasm.js"},
    "/wasm/counter_wasm.wasm" => {"application/wasm", "build/wasm/counter_wasm.wasm"}
  }

  def start(port) do
    {:ok, listen} =
      :gen_tcp.listen(port, [:binary, packet: :raw, active: false, reuseaddr: true])

    IO.puts("[WombatWasm] Browser demo listening on http://127.0.0.1:#{port}")
    accept_loop(listen)
  end

  defp accept_loop(listen) do
    {:ok, sock} = :gen_tcp.accept(listen)
    spawn(fn -> handle_client(sock) end)
    accept_loop(listen)
  end

  defp handle_client(sock) do
    try do
      case :gen_tcp.recv(sock, 0, 3000) do
        {:ok, req} ->
          path = parse_path(req)
          {status, content_type, body} = serve_route(path)

          response =
            "HTTP/1.1 #{status}\r\n" <>
              "Content-Type: #{content_type}\r\n" <>
              "Content-Length: #{byte_size(body)}\r\n" <>
              "Cache-Control: no-store\r\n" <>
              "Connection: close\r\n\r\n" <>
              body

          :gen_tcp.send(sock, response)

        _ ->
          :ok
      end
    after
      :gen_tcp.close(sock)
    end
  end

  defp parse_path(req) do
    case String.split(req, "\r\n", parts: 2) do
      [request_line | _] ->
        case String.split(request_line, " ") do
          [_method, target | _] -> target |> String.split("?", parts: 2) |> hd()
          _ -> ""
        end

      _ ->
        ""
    end
  end

  defp serve_route(path) do
    case Map.get(@routes, path) do
      {ct, file_path} ->
        case File.read(file_path) do
          {:ok, body} ->
            {"200 OK", ct, body}

          {:error, _} ->
            {"404 Not Found", "text/plain; charset=utf-8", "Missing artifact: #{file_path}"}
        end

      nil ->
        {"404 Not Found", "text/plain; charset=utf-8", "Not Found"}
    end
  end
end

{opts, _, _} = OptionParser.parse(System.argv(), switches: [port: :integer])
port = Keyword.get(opts, :port, 4000)
WombatWasm.DemoServer.start(port)
