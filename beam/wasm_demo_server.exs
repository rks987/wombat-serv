#!/usr/bin/env elixir
# Static HTTP server with gzip compression & ETag caching for the Emscripten WebAssembly LiveView demo.
# Usage: elixir beam/wasm_demo_server.exs [--port 4000]

defmodule WombatWasm.DemoServer do
  @routes %{
    "/" => {"text/html; charset=utf-8", "client/wasm_demo.html", false},
    "/wombat_live.js" => {"application/javascript; charset=utf-8", "client/wombat_live.js", true},
    "/wasm/counter_wasm.js" =>
      {"application/javascript; charset=utf-8", "build/wasm/counter_wasm.js", true},
    "/wasm/counter_wasm.wasm" => {"application/wasm", "build/wasm/counter_wasm.wasm", true}
  }

  def start(port) do
    {:ok, listen} =
      :gen_tcp.listen(port, [:binary, packet: :raw, active: false, reuseaddr: true, backlog: 256])

    IO.puts("[WombatWasm] Browser demo listening on http://127.0.0.1:#{port} (gzip + ETag enabled)")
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
          {path, headers} = parse_request(req)
          send_route(sock, path, headers)

        _ ->
          :ok
      end
    after
      :gen_tcp.close(sock)
    end
  end

  defp parse_request(req) do
    [head | _] = String.split(req, "\r\n\r\n", parts: 2)
    [request_line | hdr_lines] = String.split(head, "\r\n")
    path =
      case String.split(request_line, " ") do
        [_method, target | _] -> target |> String.split("?", parts: 2) |> hd()
        _ -> ""
      end
    headers =
      Enum.reduce(hdr_lines, %{}, fn line, acc ->
        case String.split(line, ":", parts: 2) do
          [k, v] -> Map.put(acc, String.downcase(String.trim(k)), String.trim(v))
          _ -> acc
        end
      end)
    {path, headers}
  end

  defp send_route(sock, path, headers) do
    case Map.get(@routes, path) do
      {ct, file_path, cacheable} ->
        case File.read(file_path) do
          {:ok, raw} ->
            etag = "\"" <> (:crypto.hash(:sha256, raw) |> Base.encode16(case: :lower) |> binary_part(0, 16)) <> "\""
            cache_hdr = if cacheable, do: "public, max-age=3600", else: "no-store"

            if Map.get(headers, "if-none-match") == etag do
              resp =
                "HTTP/1.1 304 Not Modified\r\n" <>
                  "ETag: #{etag}\r\n" <>
                  "Cache-Control: #{cache_hdr}\r\n" <>
                  "Vary: Accept-Encoding\r\n" <>
                  "Connection: close\r\n\r\n"
              :gen_tcp.send(sock, resp)
            else
              accept_enc = Map.get(headers, "accept-encoding", "") |> String.downcase()
              {body, enc_hdr} =
                if String.contains?(accept_enc, "gzip") do
                  {:zlib.gzip(raw), "Content-Encoding: gzip\r\n"}
                else
                  {raw, ""}
                end

              resp =
                "HTTP/1.1 200 OK\r\n" <>
                  "Content-Type: #{ct}\r\n" <>
                  enc_hdr <>
                  "Vary: Accept-Encoding\r\n" <>
                  "ETag: #{etag}\r\n" <>
                  "Cache-Control: #{cache_hdr}\r\n" <>
                  "Content-Length: #{byte_size(body)}\r\n" <>
                  "Connection: close\r\n\r\n" <>
                  body
              :gen_tcp.send(sock, resp)
            end

          {:error, _} ->
            body = "Missing artifact: #{file_path}"
            :gen_tcp.send(
              sock,
              "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
            )
        end

      nil ->
        body = "Not Found"
        :gen_tcp.send(
          sock,
          "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
        )
    end
  end
end

{opts, _, _} = OptionParser.parse(System.argv(), switches: [port: :integer])
port = Keyword.get(opts, :port, 4000)
WombatWasm.DemoServer.start(port)
