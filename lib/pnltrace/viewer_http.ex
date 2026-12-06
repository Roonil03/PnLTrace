defmodule Pnltrace.ViewerHTTP do
  @moduledoc false
  alias Pnltrace.JSON
  @loopback {127, 0, 0, 1}
  @read_timeout 5_000
  @max_headers 40
  @max_body_bytes 4_096
  @encoding_entry ~r/\A(gzip|identity|\*)(?:[ \t]*;[ \t]*q=(0(?:\.[0-9]{0,3})?|1(?:\.0{0,3})?))?\z/
  @statuses %{
    200 => "OK",
    304 => "Not Modified",
    400 => "Bad Request",
    403 => "Forbidden",
    404 => "Not Found",
    406 => "Not Acceptable",
    415 => "Unsupported Media Type",
    422 => "Unprocessable Content",
    503 => "Service Unavailable"
  }
  @response_headers [
    "Connection: close\r\n",
    "X-Content-Type-Options: nosniff\r\n",
    "Cross-Origin-Resource-Policy: same-origin\r\n",
    "Referrer-Policy: no-referrer\r\n",
    "Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; " <>
      "img-src 'self' data:; connect-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'\r\n"
  ]

  def run!(port, handler, started) do
    options = [
      :binary,
      ip: @loopback,
      active: false,
      packet: :http_bin,
      packet_size: 8_192,
      send_timeout: @read_timeout
    ]

    case :gen_tcp.listen(port, options) do
      {:ok, listener} ->
        {:ok, {@loopback, actual_port}} = :inet.sockname(listener)
        host = "127.0.0.1:#{actual_port}"
        {:ok, clients} = Task.Supervisor.start_link(max_children: 8)

        try do
          started.("http://#{host}/")
          accept!(listener, clients, host, handler)
        after
          :gen_tcp.close(listener)
          Supervisor.stop(clients)
        end

      {:error, reason} ->
        raise ArgumentError,
              "could not listen on 127.0.0.1:#{port}: #{:inet.format_error(reason)}"
    end
  end

  defp accept!(listener, clients, host, handler) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        case Task.Supervisor.start_child(clients, fn -> await_socket(host, handler) end) do
          {:ok, worker} ->
            case :gen_tcp.controlling_process(socket, worker) do
              :ok ->
                send(worker, {:socket, socket})

              {:error, _reason} ->
                Task.Supervisor.terminate_child(clients, worker)
                :gen_tcp.close(socket)
            end

          {:error, :max_children} ->
            respond(socket, {:error, 503, "viewer is busy"})
            :gen_tcp.close(socket)
        end

        accept!(listener, clients, host, handler)

      {:error, reason} ->
        raise ArgumentError, "viewer stopped accepting connections: #{:inet.format_error(reason)}"
    end
  end

  defp await_socket(host, handler) do
    receive do
      {:socket, socket} ->
        try do
          respond(socket, request(socket, host, handler))
        after
          :gen_tcp.close(socket)
        end
    end
  end

  defp request(socket, host, handler) do
    deadline = System.monotonic_time(:millisecond) + @read_timeout

    with {:ok, {:http_request, method, {:abs_path, target}, {1, 1}}} <-
           receive_packet(socket, deadline),
         true <- method in [:GET, :POST] and String.valid?(target),
         {:ok, headers} <- read_headers(socket, deadline, %{}),
         :ok <- authorize(headers, host, method),
         {:ok, body} <- read_body(socket, headers, method, deadline) do
      case handler.(method, target, body) do
        {:asset, type, variants} -> asset_response(type, variants, headers)
        result -> result
      end
    else
      {:error, status, message} -> {:error, status, message}
      {:error, :closed} -> :closed
      _ -> {:error, 400, "invalid viewer request"}
    end
  end

  defp read_headers(socket, deadline, headers) do
    case receive_packet(socket, deadline) do
      {:ok, :http_eoh} ->
        {:ok, headers}

      {:ok, {:http_header, _index, name, _reserved, value}}
      when map_size(headers) < @max_headers ->
        name = name |> to_string() |> String.downcase(:ascii)

        if Map.has_key?(headers, name),
          do: {:error, 400, "duplicate request headers"},
          else: read_headers(socket, deadline, Map.put(headers, name, value))

      _ ->
        {:error, 400, "incomplete or oversized request headers"}
    end
  end

  defp authorize(headers, host, method) do
    origin = "http://#{host}"

    if headers["host"] == host and
         headers["origin"] in [nil, origin] and
         headers["sec-fetch-site"] in [nil, "same-origin", "none"] and
         (method == :GET or headers["origin"] == origin) do
      :ok
    else
      {:error, 403, "viewer only accepts requests from its loopback origin"}
    end
  end

  defp read_body(_socket, headers, :GET, _deadline) do
    if headers["content-length"] in [nil, "0"] and headers["transfer-encoding"] == nil,
      do: {:ok, ""},
      else: {:error, 400, "GET does not accept a request body"}
  end

  defp read_body(socket, headers, :POST, deadline) do
    if headers["content-type"] == "application/json" do
      with nil <- headers["transfer-encoding"],
           nil <- headers["expect"],
           length when is_binary(length) <- headers["content-length"],
           true <- Regex.match?(~r/\A[0-9]{1,4}\z/, length),
           bytes when bytes in 1..@max_body_bytes <- String.to_integer(length),
           :ok <- :inet.setopts(socket, packet: :raw),
           {:ok, body} <- :gen_tcp.recv(socket, bytes, remaining(deadline)) do
        {:ok, body}
      else
        _ -> {:error, 400, "viewer expects a JSON body of up to #{@max_body_bytes} bytes"}
      end
    else
      {:error, 415, "viewer expects application/json"}
    end
  end

  defp receive_packet(socket, deadline), do: :gen_tcp.recv(socket, 0, remaining(deadline))
  defp remaining(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))

  defp asset_response(type, variants, headers) do
    case asset_encoding(variants, headers["accept-encoding"]) do
      nil ->
        {:error, 406, "viewer has no acceptable content encoding for this asset"}

      encoding ->
        {etag, bytes} = Map.fetch!(variants, encoding)

        cache = [
          "Cache-Control: private, no-cache\r\n",
          "Vary: Accept-Encoding\r\n",
          "ETag: #{etag}\r\n"
        ]

        if matching_etag?(headers["if-none-match"], etag) do
          {:not_modified, cache}
        else
          headers = if encoding == :gzip, do: ["Content-Encoding: gzip\r\n" | cache], else: cache
          {:static, type, bytes, headers}
        end
    end
  end

  defp asset_encoding(variants, accept_encoding) do
    preferences = encoding_preferences(accept_encoding || "")
    wildcard = preferences["*"]
    gzip = Map.get(preferences, "gzip", wildcard || 0)
    identity = Map.get(preferences, "identity", if(wildcard == 0, do: 0))

    cond do
      Map.has_key?(variants, :gzip) and gzip > 0 and gzip >= (identity || 0) -> :gzip
      identity != 0 -> :identity
      true -> nil
    end
  end

  defp encoding_preferences(header) do
    for entry <- String.split(String.downcase(header, :ascii), ","),
        [_, encoding | quality] <- [Regex.run(@encoding_entry, String.trim(entry))],
        into: %{},
        do: {encoding, encoding_quality(quality)}
  end

  defp encoding_quality([]), do: 1000
  defp encoding_quality(["1" <> _]), do: 1000
  defp encoding_quality(["0"]), do: 0

  defp encoding_quality(["0." <> fraction]),
    do: fraction |> String.pad_trailing(3, "0") |> String.to_integer()

  defp matching_etag?(nil, _etag), do: false

  defp matching_etag?(header, etag) do
    String.trim(header) == "*" or
      Enum.any?(String.split(header, ","), fn candidate ->
        String.trim(candidate) in [etag, "W/" <> etag]
      end)
  end

  defp respond(_socket, :closed), do: :ok
  defp respond(socket, {:ok, type, body}), do: send_response(socket, 200, type, body)

  defp respond(socket, {:static, type, body, headers}),
    do: send_response(socket, 200, type, body, headers)

  defp respond(socket, {:not_modified, headers}) do
    :gen_tcp.send(socket, [status_line(304), @response_headers, headers, "\r\n"])
  end

  defp respond(socket, {:error, status, message}) do
    message =
      if String.valid?(message), do: message, else: "viewer could not process this request"

    send_response(
      socket,
      status,
      "application/json; charset=utf-8",
      JSON.encode(%{"error" => message})
    )
  end

  defp send_response(socket, status, type, body, headers \\ ["Cache-Control: no-store\r\n"]) do
    :gen_tcp.send(socket, [
      status_line(status),
      "Content-Type: #{type}\r\n",
      "Content-Length: #{byte_size(body)}\r\n",
      @response_headers,
      headers,
      "\r\n",
      body
    ])
  end

  defp status_line(status), do: "HTTP/1.1 #{status} #{Map.fetch!(@statuses, status)}\r\n"
end
