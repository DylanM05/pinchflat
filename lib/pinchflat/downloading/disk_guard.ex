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
        :ets.delete(__MODULE__, self())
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
    :ets.delete(__MODULE__, self())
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
      {_, bytes} = :ets.lookup_element(__MODULE__, key, 2, {nil, budget()})
      :ets.insert(__MODULE__, {pid, {job_id, make_ref()}, bytes})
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

  defp reserve_copy(pid, {job_id, _} = ref, estimate, directory, size, floor) do
    others = reservations() |> Map.delete(ref) |> Map.values() |> Enum.sum()
    scratch = staging_space()

    allowed =
      with {device, free} <- probe_space(directory),
           true <- scratch != :unknown do
        multiplier = if match?({^device, _}, scratch), do: 3, else: 1
        free >= floor + size + others * multiplier
      else
        _ -> false
      end

    if allowed do
      :ets.update_element(__MODULE__, pid, {3, max(size, estimate)})
    else
      :ets.insert(__MODULE__, {{:retry, job_id}, {directory, max(size, estimate)}})
      {manual, _} = status()
      set_pause(manual, true)
    end

    allowed
  end

  defp check(floor) do
    {manual, paused} = :ets.lookup_element(__MODULE__, :pause, 2, {false, false})
    active = reservations()
    target = probe_space(Application.fetch_env!(:pinchflat, :media_directory))

    scratch = staging_space()
    reserved = Enum.sum(Map.values(active))

    # A source may publish to a nested mount with less room than the media root.
    allowed =
      fits?(target, scratch, floor, reserved + budget(), paused) and
        Enum.all?(:ets.match(__MODULE__, {{:retry, :_}, :"$1"}), fn [{directory, size}] ->
          fits?(probe_space(directory), scratch, floor, reserved + size, paused)
        end)

    set_pause(manual, not allowed)
    allowed and not manual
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
    for {pid, ref, bytes} <- :ets.tab2list(__MODULE__), is_pid(pid), reduce: %{} do
      acc ->
        if Process.alive?(pid) do
          Map.update(acc, ref, bytes, &max(&1, bytes))
        else
          :ets.delete(__MODULE__, pid)
          acc
        end
    end
  end

  def fits?({device, free}, scratch, floor, reserve, paused) do
    threshold = if paused, do: floor + div(floor, 10), else: floor

    case scratch do
      nil -> free >= threshold + 2 * reserve
      {^device, other} -> min(free, other) >= threshold + 3 * reserve
      {_, other} -> free >= threshold + reserve and other >= threshold + 2 * reserve
      _ -> false
    end
  end

  def fits?(_, _, _, _, _), do: false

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
