defmodule Pinchflat.Diagnostics.ResourceLog do
  @moduledoc """
  Optional, bounded resource snapshots independent of job activity and log rotation.
  """
  use GenServer, restart: :temporary
  require Logger

  alias Pinchflat.Diagnostics.LinuxResources

  @interval :timer.minutes(5)
  @max_samples 8 * 24 * 12 + 1
  @max_bytes 8 * 1024 * 1024

  def start_link(nil), do: :ignore
  def start_link(path), do: GenServer.start_link(__MODULE__, path)

  @impl true
  def init(path), do: {:ok, path, {:continue, :start}}

  @impl true
  def handle_continue(:start, path) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "", [:append])

    if File.stat!(path).size < @max_bytes do
      remaining = @max_samples - Enum.count(File.stream!(path))
      record(%{path: path, remaining: remaining, previous: nil})
    else
      stop()
    end
  rescue
    e in File.Error -> failed(e.reason)
  end

  @impl true
  def handle_info(:sample, state), do: record(state)

  defp record(%{remaining: remaining}) when remaining <= 0, do: stop()

  defp record(state) do
    now = System.monotonic_time(:microsecond)
    metrics = LinuxResources.snapshot()
    cpu = metrics.cpu_usec

    sample =
      Map.merge(metrics, %{
        time: DateTime.utc_now() |> DateTime.truncate(:second),
        version: Pinchflat.Build.version(),
        cpu_percent: cpu_percent(state.previous, now, cpu),
        beam_bytes: :erlang.memory(:total),
        running: Map.new(Oban.check_all_queues(), &{&1.queue, length(&1.running)})
      })

    line = Jason.encode!(sample) <> "\n"

    if File.stat!(state.path).size + byte_size(line) <= @max_bytes do
      File.write!(state.path, line, [:append])
      schedule(%{state | remaining: state.remaining - 1, previous: {now, cpu}})
    else
      stop()
    end
  rescue
    e in File.Error -> failed(e.reason)
  end

  defp schedule(%{remaining: 0}), do: stop()

  defp schedule(state) do
    Process.send_after(self(), :sample, @interval)
    {:noreply, state}
  end

  defp stop do
    Logger.info("Resource log limit reached. Sampling stopped.")
    {:stop, :normal, nil}
  end

  defp cpu_percent({start, before}, now, cpu)
       when is_integer(before) and is_integer(cpu) and cpu >= before and now > start do
    Float.round(100 * (cpu - before) / (now - start), 2)
  end

  defp cpu_percent(_, _, _), do: nil

  defp failed(reason) do
    Logger.warning("Resource logging stopped: #{:file.format_error(reason)}")
    {:stop, :normal, nil}
  end
end
