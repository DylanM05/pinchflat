defmodule Pinchflat.Downloading.DiskGuard do
  @moduledoc """
  Gate new downloads on available space. The application owns the ledger so
  a monitor restart cannot forget running downloads or the manual pause.
  """
  use GenServer

  alias Pinchflat.Settings

  def enabled?, do: Application.get_env(:pinchflat, :min_free_bytes) != nil

  def init_ledger do
    if enabled?(), do: :ets.new(__MODULE__, [:named_table, :public])
  end

  def start_link(_) do
    if enabled?(), do: GenServer.start_link(__MODULE__, [], name: __MODULE__), else: :ignore
  end

  def status do
    if enabled?(), do: :ets.lookup_element(__MODULE__, :pause, 2, {false, true}), else: nil
  end

  def manual(pause) do
    if enabled?(), do: GenServer.call(__MODULE__, {:manual, pause}, :infinity), else: signal(pause)
  end

  def with_space(job_id \\ nil, run) do
    if enabled?() do
      try do
        if GenServer.call(__MODULE__, {:admit, job_id}, :infinity), do: run.(), else: {:snooze, 60}
      catch
        :throw, :low_disk_space -> {:snooze, 60}
      after
        release()
      end
    else
      run.()
    end
  end

  def before_copy!(destination, bytes) do
    if not GenServer.call(__MODULE__, {:copy, Path.dirname(destination), bytes}, :infinity),
      do: throw(:low_disk_space)

    :ok
  end

  # The publisher has finished cleanup. Its caller may still be updating metadata.
  def published(caller) do
    :ets.delete(__MODULE__, caller)
    release()
  end

  defp release do
    :ets.delete(__MODULE__, self())
    :ets.delete(__MODULE__, {:copying, self()})
  end

  # Port owners and publishers can outlive their callers during cancellation.
  def attach(caller) do
    if enabled?(), do: GenServer.call(__MODULE__, {:attach, caller}, :infinity)
  end

  @impl true
  def init(_) do
    send(self(), :check)
    {:ok, Application.fetch_env!(:pinchflat, :min_free_bytes)}
  end

  @impl true
  def handle_info(:check, floor) do
    drop_finished_jobs()
    check(floor)
    Process.send_after(self(), :check, 30_000)
    {:noreply, floor}
  end

  @impl true
  def handle_call({:attach, caller}, {pid, _}, floor) do
    case :ets.lookup(__MODULE__, caller) do
      [{_, ref, bytes}] -> :ets.insert(__MODULE__, {pid, ref, bytes})
      [] -> :ok
    end

    {:reply, :ok, floor}
  end

  def handle_call({:manual, manual}, _, floor) do
    {_, disk} = status()
    set_pause(manual, disk)
    {:reply, :ok, floor}
  end

  def handle_call({:admit, job_id}, {pid, _}, floor) do
    allowed = check(floor)

    if allowed do
      key = {:retry, job_id}
      reservation = :ets.lookup_element(__MODULE__, key, 2, {media_directory(), budget()})
      :ets.insert(__MODULE__, {pid, {job_id, make_ref()}, reservation})
      :ets.delete(__MODULE__, key)
    end

    {:reply, allowed, floor}
  end

  def handle_call({:copy, directory, size}, {pid, _}, floor) do
    case :ets.lookup(__MODULE__, pid) do
      [{_, ref, estimate}] -> {:reply, reserve_copy(pid, ref, estimate, directory, size, floor), floor}
      [] -> {:reply, false, floor}
    end
  end

  # Copies are serialized. At this point the staging files already occupy
  # space. Reserve just the outstanding final writes on this destination.
  defp reserve_copy(pid, {job_id, _} = ref, {_, estimate}, directory, size, floor) do
    others = Map.delete(reservations(), ref) |> Map.values()
    spaces = sample([{directory, size} | others])

    allowed =
      with {device, free} <- spaces[directory],
           true <- Enum.all?(Map.values(spaces), &is_tuple/1) do
        free >= floor + size + outstanding(others, spaces, device)
      else
        _ -> false
      end

    if allowed do
      :ets.insert(__MODULE__, {{:copying, pid}, true})
      :ets.update_element(__MODULE__, pid, {3, {directory, max(size, estimate)}})
    else
      :ets.insert(__MODULE__, {{:retry, job_id}, {directory, max(size, estimate)}})
      {manual, _} = status()
      set_pause(manual, true)
    end

    allowed
  end

  defp check(floor) do
    {manual, paused} = :ets.lookup_element(__MODULE__, :pause, 2, {false, false})
    copying = copying?()
    active = Map.values(reservations())
    pending = for [entry] <- :ets.match(__MODULE__, {{:retry, :_}, :"$1"}), do: entry
    candidates = [{media_directory(), budget()} | pending]
    spaces = sample(active ++ candidates)
    scratch = staging_space()
    active_bytes = Enum.sum(Enum.map(active, &elem(&1, 1)))

    allowed =
      Enum.all?(Map.values(spaces), &is_tuple/1) and
        Enum.all?(candidates, fn {directory, size} ->
          {device, free} = spaces[directory]
          destination = outstanding(active, spaces, device) + size
          staging = active_bytes + size
          # A nested destination can share the staging drive even when the root does not.
          available =
            case scratch do
              {id, bytes} when id != device -> {id, bytes - outstanding(active, spaces, id)}
              other -> other
            end

          fits?({device, free}, available, floor, destination, staging, paused)
        end)

    # During a copy, free space already reflects a changing part of the
    # reservation. Defer unsafe starts without latching a false queue pause.
    if copying do
      allowed and not manual and not paused
    else
      set_pause(manual, not allowed)
      allowed and not manual
    end
  end

  defp copying? do
    Enum.any?(:ets.match(__MODULE__, {{:copying, :"$1"}, true}), fn [pid] ->
      if Process.alive?(pid) do
        true
      else
        :ets.delete(__MODULE__, {:copying, pid})
        false
      end
    end)
  end

  defp media_directory, do: Application.fetch_env!(:pinchflat, :media_directory)

  defp sample(entries) do
    entries |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Map.new(&{&1, probe_space(&1)})
  end

  defp outstanding(entries, spaces, device) do
    for {path, bytes} <- entries, match?({^device, _}, spaces[path]), reduce: 0 do
      total -> total + bytes
    end
  end

  defp drop_finished_jobs do
    for [id] when is_integer(id) <- :ets.match(__MODULE__, {{:retry, :"$1"}, :_}) do
      case Pinchflat.Repo.get(Oban.Job, id) do
        %{state: state} when state in ~w(available executing retryable scheduled) -> :ok
        _ -> :ets.delete(__MODULE__, {:retry, id})
      end
    end
  end

  defp staging_space do
    if path = Application.get_env(:pinchflat, :temp_download_directory), do: probe_space(path)
  end

  defp probe_space(path), do: Application.get_env(:pinchflat, :space_probe, &probe/1).(path)

  defp budget, do: Application.get_env(:pinchflat, :download_budget_bytes, 1_073_741_824)

  defp reservations do
    for {pid, ref, entry} <- :ets.tab2list(__MODULE__), is_pid(pid), reduce: %{} do
      acc ->
        if Process.alive?(pid) do
          Map.update(acc, ref, entry, fn prior -> if elem(entry, 1) > elem(prior, 1), do: entry, else: prior end)
        else
          :ets.delete(__MODULE__, pid)
          acc
        end
    end
  end

  def fits?(target, scratch, floor, reserve, paused), do: fits?(target, scratch, floor, reserve, reserve, paused)

  defp fits?({device, free}, scratch, floor, reserve, staging, paused) do
    threshold = if paused, do: floor + div(floor, 10), else: floor

    case scratch do
      nil -> free >= threshold + 2 * reserve
      {^device, other} -> min(free, other) >= threshold + reserve + 2 * staging
      {_, other} -> free >= threshold + reserve and other >= threshold + 2 * staging
      _ -> false
    end
  end

  defp fits?(_, _, _, _, _, _), do: false

  @doc false
  def probe(path) do
    with {output, 0} <-
           System.cmd("timeout", ["-k", "1", "5", "stat", "-fLc", "%i %a %S", "--", path], stderr_to_stdout: true),
         [device, blocks, size] <- String.split(output),
         {available, ""} <- Integer.parse(blocks),
         {block_size, ""} <- Integer.parse(size) do
      {device, available * block_size}
    else
      _ -> :unknown
    end
  rescue
    ErlangError -> :unknown
  end

  defp set_pause(manual, disk) do
    previous = :ets.lookup(__MODULE__, :pause)
    :ets.insert(__MODULE__, {:pause, {manual, disk}})
    paused = manual or disk

    if queue = Oban.check_queue(queue: :media_fetching) do
      if queue.paused != paused or previous != [{:pause, {manual, disk}}], do: signal(paused)
    end

    case previous do
      [{:pause, {_, ^disk}}] ->
        :ok

      [] when not disk ->
        :ok

      _ ->
        notify = Application.get_env(:pinchflat, :disk_notifier, &notify/1)
        Task.start(fn -> notify.(disk) end)
    end
  end

  defp signal(true), do: Oban.pause_queue(queue: :media_fetching, local_only: true)
  defp signal(false), do: Oban.resume_queue(queue: :media_fetching, local_only: true)

  defp notify(paused) do
    if server = Settings.get!(:apprise_server) do
      runner = Application.fetch_env!(:pinchflat, :apprise_runner)

      body =
        if paused,
          do: "Downloads paused. Free space is low or unavailable.",
          else: "Free space recovered. Manual pauses still apply."

      runner.run(server, title: "[#{Pinchflat.display_name()}] Storage", body: body)
    end
  end
end
