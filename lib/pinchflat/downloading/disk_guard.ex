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

  def with_space(run) do
    if enabled?() do
      try do
        if GenServer.call(__MODULE__, :admit, :infinity), do: run.(), else: {:snooze, 60}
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
  end

  # The port owner can outlive its caller during cancellation.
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
    check(floor, :check)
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

  def handle_call(request, {pid, _}, floor) do
    allowed = check(floor, request, pid)
    if allowed and request == :admit, do: :ets.insert(__MODULE__, {pid, make_ref(), budget()})
    {:reply, allowed, floor}
  end

  defp check(floor, request, pid \\ nil) do
    {manual, paused} = :ets.lookup_element(__MODULE__, :pause, 2, {false, false})
    active = reservations()
    dest = Application.fetch_env!(:pinchflat, :media_directory)
    staging = Application.get_env(:pinchflat, :temp_download_directory)
    probe = Application.get_env(:pinchflat, :space_probe, &probe/1)

    allowed =
      case request do
        {:copy, directory, size} ->
          ref = :ets.lookup_element(__MODULE__, pid, 2, nil)
          others = active |> Map.delete(ref) |> Map.values() |> Enum.sum()

          with {_, free} <- probe.(directory),
               true <- free >= floor + size + others * 3 do
            :ets.update_element(__MODULE__, pid, {3, max(size, budget())})
          else
            _ -> false
          end

        _ ->
          target = probe.(dest)
          scratch = if staging, do: probe.(staging)
          fits?(target, scratch, floor, Enum.sum(Map.values(active)) + budget(), paused)
      end

    if request == :admit or request == :check or not allowed do
      set_pause(manual, not allowed)
    end

    allowed and (not manual or is_tuple(request))
  end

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
