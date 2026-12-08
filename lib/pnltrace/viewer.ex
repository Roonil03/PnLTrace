defmodule Pnltrace.Viewer do
  @moduledoc false
  alias Pnltrace.{JSON, Paths, ViewerHTTP}
  alias Pnltrace.Viewer.Stats

  @asset_directory Path.expand("../../priv/viewer", __DIR__)
  @assets (for {url, file, type} <- [
                 {"/", "index.html", "text/html; charset=utf-8"},
                 {"/app.css", "dist/app.css", "text/css; charset=utf-8"},
                 {"/app.js", "dist/app.js", "text/javascript; charset=utf-8"},
                 {"/terrain.svg", "terrain.svg", "image/svg+xml; charset=utf-8"},
                 {"/share.png", "share.png", "image/png"}
               ],
               into: %{} do
             path = Path.join(@asset_directory, file)
             @external_resource path
             contents = File.read!(path)

             variants =
               if type == "image/png",
                 do: %{identity: contents},
                 else: %{identity: contents, gzip: :zlib.gzip(contents)}

             variants =
               Map.new(variants, fn {encoding, bytes} ->
                 digest = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
                 {encoding, {~s("#{digest}"), bytes}}
               end)

             {url, {:asset, type, variants}}
           end)

  def run!(store, kernel, port, timeout_ms, max_output_bytes, started \\ &announce/1) do
    store = Paths.expand!(store)
    kernel = Paths.expand!(kernel)

    unless File.dir?(store),
      do: raise(ArgumentError, "snapshot store is not a directory: #{store}")

    unless File.regular?(kernel), do: raise(ArgumentError, "kernel is not a file: #{kernel}")

    config = %{
      store: store,
      kernel: kernel,
      timeout_ms: timeout_ms,
      max_output_bytes: max_output_bytes
    }

    ViewerHTTP.run!(port, &route(&1, &2, &3, config), started)
  end

  defp announce(url), do: IO.puts("PnLTrace viewer is running at #{url}")

  defp route(:GET, target, "", _config) when is_map_key(@assets, target),
    do: Map.fetch!(@assets, target)

  defp route(method, target, body, config) do
    case {method, String.split(target, "/"), body} do
      {:GET, ["", "api", "snapshots"], ""} -> json(%{"snapshots" => list_snapshots(config)})
      {:GET, ["", "api", "snapshots", id], ""} -> json(open_snapshot(id, config))
      {:POST, ["", "api", "snapshots", id, "verify"], body} -> verify(id, body, config)
      {:POST, ["", "api", "snapshots", id, "preview"], body} -> preview(id, body, config)
      {:GET, ["", "api", "compare?" <> query], ""} -> compare(query, config)
      _ -> {:error, 404, "viewer route not found"}
    end
  rescue
    error in [ArgumentError, File.Error] -> {:error, 422, Exception.message(error)}
  end

  defp list_snapshots(config) do
    config.store
    |> Pnltrace.snapshot_ids!()
    |> Enum.map(&list_entry(&1, config))
    |> Enum.sort_by(&{&1["created_at"], &1["id"]}, :desc)
  end

  defp list_entry(id, config) do
    {metadata, _result} = Pnltrace.read_snapshot!(id, config.store, config.max_output_bytes)

    metadata
    |> Map.take(["created_at", "calculation_version"])
    |> Map.put("id", id)
  rescue
    error in [ArgumentError, File.Error] -> %{"id" => id, "error" => Exception.message(error)}
  end

  defp open_snapshot(id, config) do
    {metadata, result} = Pnltrace.read_snapshot!(id, config.store, config.max_output_bytes)
    snapshot(metadata, result)
  end

  defp snapshot(metadata, result) do
    %{"metadata" => metadata, "result" => result, "summary" => Stats.summary(result)}
  end

  defp verify(id, body, config) do
    case JSON.decode!(body) do
      payload when payload == %{} ->
        Pnltrace.replay!(
          id,
          config.kernel,
          config.store,
          config.timeout_ms,
          config.max_output_bytes
        )

        json(%{"verified" => true, "id" => id})

      _ ->
        {:error, 400, "verify expects an empty JSON object"}
    end
  end

  defp preview(id, body, config) do
    case JSON.decode!(body) do
      %{"fill_id" => fill_id, "reference_price" => price} = request
      when map_size(request) == 2 and is_binary(fill_id) and is_binary(price) ->
        unless Regex.match?(~r/\A[0-9]{1,19}\z/, price),
          do:
            raise(
              ArgumentError,
              "reference price must be nonnegative signed 64-bit integer cents"
            )

        price = String.to_integer(price)

        {metadata, saved, preview} =
          Pnltrace.preview_reference!(
            id,
            config.kernel,
            config.store,
            fill_id,
            price,
            config.timeout_ms,
            config.max_output_bytes
          )

        metadata
        |> snapshot(preview)
        |> Map.merge(%{
          "comparison" => Stats.compare(saved, preview),
          "fill_id" => fill_id,
          "reference_price" => price
        })
        |> json()

      _ ->
        {:error, 400, "preview expects a fill ID and a reference price in integer cents"}
    end
  end

  defp compare(query, config) do
    case query |> URI.query_decoder() |> Enum.sort() do
      [{"left", left_id}, {"right", right_id}, {"same_period", "true"}] ->
        left = open_snapshot(left_id, config)
        right = open_snapshot(right_id, config)

        notes =
          [
            comparison_kernel_note(left["metadata"], right["metadata"]),
            comparison_unit_note(currency(left), currency(right))
          ]
          |> Enum.reject(&is_nil/1)

        comparison =
          left["result"]
          |> Stats.compare(right["result"])
          |> Map.update!("notes", &(&1 ++ notes))

        json(%{
          "left" => left,
          "right" => right,
          "comparison" => comparison
        })

      _ ->
        {:error, 400,
         "comparison requires two snapshot IDs and confirmation of the same reporting period"}
    end
  end

  defp comparison_kernel_note(%{"kernel_sha256" => checksum}, %{"kernel_sha256" => checksum}),
    do: nil

  defp comparison_kernel_note(_left, _right),
    do:
      "The calculator executable checksums differ. Review the calculator builds before interpreting these movements."

  defp currency(%{"result" => %{"calculation_version" => version, "currency" => currency}})
       when version in ["2", "3"],
       do: currency

  defp currency(%{"metadata" => metadata, "result" => result}) do
    currency = if is_nil(metadata["currency"]), do: result["currency"], else: metadata["currency"]
    if is_binary(currency) and Regex.match?(~r/\A[A-Z]{3}\z/, currency), do: currency
  end

  defp comparison_unit_note(nil, nil) do
    "Neither snapshot specifies a currency. Monetary deltas are raw differences in cents (comparison minus baseline). Confirm that both source ledgers use the same currency before interpreting them."
  end

  defp comparison_unit_note(currency, currency), do: nil

  defp comparison_unit_note(left, right) when is_nil(left) or is_nil(right) do
    "Only one snapshot specifies a currency. Monetary deltas are raw differences in cents (comparison minus baseline) with unconfirmed units."
  end

  defp comparison_unit_note(left, right) do
    "The snapshots report different currencies (#{left} and #{right}). Monetary deltas are raw differences in cents (comparison minus baseline) without currency conversion."
  end

  defp json(value),
    do: {:ok, "application/json; charset=utf-8", value |> decimal_strings() |> JSON.encode()}

  # JavaScript numbers cannot represent the full signed 64-bit ledger range.
  defp decimal_strings(value) when is_integer(value), do: Integer.to_string(value)
  defp decimal_strings(value) when is_list(value), do: Enum.map(value, &decimal_strings/1)

  defp decimal_strings(value) when is_map(value),
    do: Map.new(value, fn {key, val} -> {key, decimal_strings(val)} end)

  defp decimal_strings(value), do: value
end
