defmodule Pnltrace.ViewerHTTPTest do
  use ExUnit.Case, async: true
  alias Pnltrace.{JSON, Viewer}

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "pnltrace-viewer-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      )

    store = Path.join(root, "store")
    kernel = Path.join(root, "kernel")
    File.mkdir_p!(store)
    File.write!(kernel, "the read-only viewer must never execute this file")
    on_exit(fn -> File.rm_rf!(root) end)

    test = self()

    start_supervised!(
      {Task,
       fn ->
         Viewer.run!(store, kernel, 0, 100, 16_384, &send(test, {:viewer, &1}))
       end}
    )

    assert_receive {:viewer, base}, 10_000
    {:ok, %{origin: String.trim_trailing(base, "/"), port: URI.parse(base).port, store: store}}
  end

  test "reads exact checked archive values and detects tampering without running a kernel",
       context do
    id = archive!(context.store)
    File.mkdir!(Path.join(context.store, ".capture-hidden"))
    assert {200, %{"snapshots" => [%{"id" => ^id}]}} = get(context, "/api/snapshots")

    assert {200, %{"metadata" => %{"snapshot_id" => ^id}, "result" => result}} =
             get(context, "/api/snapshots/#{id}")

    assert result["recorded_pnl"] == "9223372036854775807"
    assert result["residual"] == "9223372036854775807"

    comparison = "/api/compare?left=#{id}&right=#{id}"
    assert {400, %{"error" => _}} = get(context, comparison)
    assert {200, %{"comparison" => _}} = get(context, comparison <> "&same_period=true")
    assert {422, %{"error" => "invalid snapshot ID"}} = get(context, "/api/snapshots/%2e%2e")

    File.write!(Path.join([context.store, id, "result.json"]), "{}")

    assert {422, %{"error" => "snapshot checksum mismatch"}} =
             get(context, "/api/snapshots/#{id}")

    assert {200, %{"snapshots" => [%{"id" => ^id, "error" => "snapshot checksum mismatch"}]}} =
             get(context, "/api/snapshots")
  end

  test "comparison explains uncertain currencies and preserves exact raw deltas", context do
    low = archive!(context.store, recorded: -9_223_372_036_854_775_808)
    high = archive!(context.store)
    usd = archive!(context.store, recorded: 1, metadata: %{"currency" => "USD"})
    eur = archive!(context.store, recorded: 2, result: %{"currency" => "EUR"})
    other_usd = archive!(context.store, recorded: 3, result: %{"currency" => "USD"})

    assert {200, %{"comparison" => comparison}} = compare(context, low, high)

    assert Enum.any?(
             comparison["notes"],
             &String.contains?(&1, "Neither snapshot specifies a currency")
           )

    assert comparison["movements"]["recorded_pnl"] == %{
             "left" => "-9223372036854775808",
             "right" => "9223372036854775807",
             "delta" => "18446744073709551615"
           }

    for {left, right} <- [{usd, low}, {low, usd}] do
      assert {200, %{"comparison" => %{"notes" => notes}}} = compare(context, left, right)
      assert Enum.any?(notes, &String.contains?(&1, "Only one snapshot specifies a currency"))
    end

    assert {200, %{"comparison" => comparison}} = compare(context, usd, eur)

    assert Enum.any?(
             comparison["notes"],
             &String.contains?(&1, "different currencies (USD and EUR)")
           )

    assert comparison["movements"]["recorded_pnl"]["delta"] == "1"

    assert {200, %{"comparison" => %{"notes" => notes}}} = compare(context, usd, other_usd)
    refute Enum.any?(notes, &String.contains?(&1, "currency"))
  end

  test "comparison flags differing calculators with the same calculation version", context do
    baseline = archive!(context.store)
    changed = archive!(context.store, kernel: "different kernel")

    assert {200, %{"comparison" => %{"notes" => notes}}} = compare(context, baseline, changed)
    assert "Both snapshots use calculation version 1." in notes
    assert Enum.any?(notes, &String.contains?(&1, "calculator executable checksums differ"))

    assert {200, %{"comparison" => %{"notes" => notes}}} = compare(context, baseline, baseline)
    refute Enum.any?(notes, &String.contains?(&1, "checksums differ"))
  end

  test "rejects rebinding, cross-origin and unframed execution requests", context do
    assert {403, _} = get(context, "/api/snapshots", host: "other.example:#{context.port}")
    assert {403, _} = get(context, "/api/snapshots", headers: ["Origin: http://other.example"])
    assert {403, _} = get(context, "/api/snapshots", headers: ["Sec-Fetch-Site: cross-site"])
    assert {400, _} = get(context, "/api/snapshots", headers: ["Host: other.example"])

    route = "/api/snapshots/#{String.duplicate("0", 64)}/verify"
    framing = ["Content-Type: application/json", "Content-Length: 2"]
    assert {403, _} = request(context, "POST", route, "{}", headers: framing)
    assert {403, _} = request(context, "POST", route, "{}", headers: ["Origin: null" | framing])
    same_origin = "Origin: #{context.origin}"

    assert {415, _} =
             request(context, "POST", route, "{}", headers: [same_origin, "Content-Length: 2"])

    assert {400, _} =
             request(context, "POST", route, "{}",
               headers: [same_origin, "Transfer-Encoding: chunked" | framing]
             )
  end

  defp get(context, path, opts \\ []), do: request(context, "GET", path, "", opts)

  defp compare(context, left, right),
    do: get(context, "/api/compare?left=#{left}&right=#{right}&same_period=true")

  defp request(context, method, path, body, opts) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, context.port, [:binary, active: false])

    try do
      host = Keyword.get(opts, :host, "127.0.0.1:#{context.port}")
      headers = Enum.join(["Host: #{host}" | Keyword.get(opts, :headers, [])], "\r\n")
      :ok = :gen_tcp.send(socket, "#{method} #{path} HTTP/1.1\r\n#{headers}\r\n\r\n#{body}")
      [head, payload] = socket |> read_response([]) |> String.split("\r\n\r\n", parts: 2)
      [_, code | _] = String.split(head, " ", parts: 3)
      {String.to_integer(code), JSON.decode!(payload)}
    after
      :gen_tcp.close(socket)
    end
  end

  defp read_response(socket, chunks) do
    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, bytes} -> read_response(socket, [bytes | chunks])
      {:error, :closed} -> chunks |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp archive!(store, opts \\ []) do
    recorded = Keyword.get(opts, :recorded, 9_223_372_036_854_775_807)
    kernel = Keyword.get(opts, :kernel, "another kernel")
    input = "V\t1\t#{recorded}\n"

    result =
      %{
        "calculation_version" => "1",
        "recorded_pnl" => recorded,
        "explained_pnl" => 0,
        "residual" => recorded,
        "components" =>
          Map.new(
            ~w(position_pnl signal_pnl execution_pnl fees net_execution_pnl explained_pnl),
            &{&1, 0}
          ),
        "positions" => [],
        "signals" => [],
        "fills" => []
      }
      |> Map.merge(Keyword.get(opts, :result, %{}))
      |> JSON.encode()

    [input_hash, kernel_hash, result_hash] =
      digests = Enum.map([input, kernel, result], &hash/1)

    id = hash(Enum.join(["pnltrace-snapshot-v1" | digests], "\n") <> "\n")
    path = Path.join(store, id)
    File.mkdir!(path)
    File.write!(Path.join(path, "input.tsv"), input)
    File.write!(Path.join(path, "result.json"), result)

    metadata =
      %{
        "snapshot_version" => 1,
        "snapshot_id" => id,
        "input_sha256" => input_hash,
        "kernel_sha256" => kernel_hash,
        "result_sha256" => result_hash,
        "calculation_version" => "1",
        "created_at" => "2026-12-05T00:00:00Z"
      }
      |> Map.merge(Keyword.get(opts, :metadata, %{}))
      |> JSON.encode()

    File.write!(Path.join(path, "metadata.json"), metadata)

    id
  end

  defp hash(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
end
