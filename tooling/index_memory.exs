# MIX_ENV=test mix run --no-start tooling/index_memory.exs [rows]
# Isolate the final JSONL replay from SQLite, downloads, and the live watcher.
defmodule IndexMemory do
  alias Pinchflat.YtDlp.{Media, MediaCollection}

  def run(_, :get_media_attributes_for_collection, _, _, opts) do
    true = opts[:stream_output]
    {:ok, File.stream!(opts[:output_filepath])}
  end

  def compare(rows) do
    path = Path.join(System.tmp_dir!(), "pinchflat-bench-#{Ecto.UUID.generate()}.jsonl")
    Application.put_env(:pinchflat, :yt_dlp_runner, __MODULE__)

    try do
      File.open!(path, [:write, :exclusive, :delayed_write], fn file ->
        description = String.duplicate("x", 1024)

        for id <- 1..rows, reduce: :ok do
          :ok ->
            data = %{id: to_string(id), title: "Video #{id}", description: description, duration: 360}
            IO.binwrite(file, [Jason.encode_to_iodata!(data), "\n"])
        end
      end)

      IO.puts("#{rows} records, #{File.stat!(path).size} bytes")
      expected = measure("Upstream", fn -> eager(path) end)
      ^expected = measure("Streaming", fn -> streamed(path) end)
      {^rows, _} = expected
    after
      File.rm(path)
    end
  end

  defp eager(path) do
    path
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(fn line -> line |> Jason.decode!() |> Media.response_to_struct() end)
    |> Enum.filter(&(&1 != nil))
  end

  defp streamed(path) do
    {:ok, stream} = MediaCollection.get_media_attributes_for_collection("fixture", [], stream_to: path)
    stream
  end

  defp measure(label, read) do
    :erlang.garbage_collect()
    baseline = :erlang.memory(:total)

    task =
      Task.async(fn ->
        Enum.reduce(read.(), {0, 0}, fn record, {n, hash} ->
          {n + 1, :erlang.phash2({hash, record})}
        end)
      end)

    {result, peak} = sample(task, baseline)
    IO.puts("#{label} peak BEAM growth: #{Float.round((peak - baseline) / 1_048_576, 2)} MiB")
    result
  end

  defp sample(task, peak) do
    peak = max(peak, :erlang.memory(:total))

    case Task.yield(task, 2) do
      nil -> sample(task, peak)
      {:ok, result} -> {result, peak}
    end
  end
end

IndexMemory.compare(String.to_integer(List.first(System.argv(), "50000")))
