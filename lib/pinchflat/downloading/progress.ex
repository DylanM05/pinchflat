defmodule Pinchflat.Downloading.Progress do
  @moduledoc """
  Keep only the latest stream sample for each running job. Registry also
  removes the entry if the worker is cancelled or killed.
  """
  defstruct []

  def track(job_id, run) do
    {:ok, _} = Registry.register(__MODULE__, job_id, nil)

    try do
      run.()
    after
      Registry.unregister(__MODULE__, job_id)
    end
  end

  def get(job_id) do
    case Registry.lookup(__MODULE__, job_id) do
      [{_, progress}] -> progress
      [] -> nil
    end
  end

  # Track changes in bytes, not how long the job has been running.
  def update(progress) do
    now = System.monotonic_time(:second)

    for id <- Registry.keys(__MODULE__, self()) do
      Registry.update_value(__MODULE__, id, fn previous ->
        changed_at = if previous && previous.downloaded == progress.downloaded, do: previous.changed_at, else: now
        Map.put(progress, :changed_at, changed_at)
      end)
    end
  end

  # System.cmd may split a line across messages. Keep diagnostics for the
  # existing error and cookie handling, but consume progress as it arrives.
  defimpl Collectable do
    def into(_) do
      {{[], ""}, &collect/2}
    end

    defp collect({errors, tail}, {:cont, chunk}) do
      [rest | lines] = :binary.split(tail <> chunk, "\n", [:global]) |> Enum.reverse()
      {Enum.reduce(Enum.reverse(lines), errors, &line/2), rest}
    end

    defp collect({errors, tail}, :done), do: IO.iodata_to_binary([Enum.reverse(errors), tail])
    defp collect(_, :halt), do: :ok

    defp line("PF:" <> json, errors) do
      with {:ok, %{"status" => status, "downloaded_bytes" => bytes} = data} <- Jason.decode(json),
           true <- status in ["downloading", "finished"] and is_integer(bytes) and bytes >= 0 do
        Pinchflat.Downloading.Progress.update(%{
          status: if(status == "finished", do: :finished, else: :downloading),
          downloaded: bytes,
          total: measurement(data["total_bytes"]) || measurement(data["total_bytes_estimate"]),
          speed: measurement(data["speed"]),
          eta: measurement(data["eta"])
        })
      end

      errors
    end

    defp line(text, errors), do: [[text, "\n"] | errors]

    defp measurement(value) when is_number(value) and value >= 0, do: round(value)
    defp measurement(_), do: nil
  end
end
