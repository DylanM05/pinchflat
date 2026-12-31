defmodule Pinchflat.Downloading.DiskGuard do
  @moduledoc "Pause active writers and the download queue at the configured free-space limit."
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
    if enabled?(), do: {manual?(), not allowed?()}
  end

  defp manual?, do: :ets.lookup_element(__MODULE__, :manual, 2, false)

  def manual(pause) do
    if enabled?(), do: GenServer.call(__MODULE__, {:manual, pause}, :infinity), else: signal(pause)
  end

  def with_space(run) do
    if enabled?() and (manual?() or not allowed?()), do: {:snooze, 60}, else: run.()
  end

  # Register before checking caller liveness so cleanup never misses a writer.
  def attach(caller, path \\ nil) do
    :ets.insert(__MODULE__, {self(), caller, path})
    GenServer.call(__MODULE__, :refresh, :infinity)
  end

  def output_directories(outputs) do
    for path when is_binary(path) <- outputs, Path.type(path) == :absolute, uniq: true do
      # yt-dlp fills in dynamic path segments after startup.
      directory = path |> Path.dirname() |> String.replace("%%", "%")
      {:output, directory}
    end
  end

  defp existing_parent(path) do
    case File.stat(path) do
      {:error, :enoent} ->
        parent = Path.dirname(path)
        if parent != path, do: existing_parent(parent), else: path

      _ ->
        path
    end
  end

  def writers(caller) do
    for {pid, ^caller, _} <- :ets.tab2list(__MODULE__), is_pid(pid), Process.alive?(pid), do: pid
  end

  def lease do
    case :ets.lookup(__MODULE__, :lease) do
      [{:lease, generation, deadline, monitor}] ->
        if Process.alive?(monitor) and deadline > now(), do: {generation, deadline}, else: {generation, 0}

      [] ->
        {0, 0}
    end
  end

  def allowed?, do: elem(lease(), 1) > 0
  defp now, do: System.system_time(:millisecond)

  @impl true
  def init(_) do
    {:ok, :erlang.start_timer(0, self(), :check)}
  end

  @impl true
  def handle_info({:timeout, timer, :check}, timer), do: {:noreply, refresh()}
  def handle_info({:timeout, _, :check}, timer), do: {:noreply, timer}

  @impl true
  def handle_call(:refresh, _, timer) do
    if timer, do: Process.cancel_timer(timer)
    {:reply, :ok, refresh()}
  end

  def handle_call({:manual, pause}, _, timer) do
    :ets.insert(__MODULE__, {:manual, pause})
    if Oban.check_queue(queue: :media_fetching), do: signal(pause or not allowed?())
    {:reply, :ok, timer}
  end

  defp refresh do
    paths =
      for {pid, _, path} <- :ets.tab2list(__MODULE__), is_pid(pid) do
        if Process.alive?(pid) do
          path
        else
          :ets.delete(__MODULE__, pid)
          nil
        end
      end

    roots = [
      Application.fetch_env!(:pinchflat, :media_directory),
      Application.get_env(:pinchflat, :temp_download_directory)
    ]

    directories = Enum.uniq(roots ++ List.flatten(paths)) -- [nil]
    floor = Application.fetch_env!(:pinchflat, :min_free_bytes)
    started = now()
    interval = if paths == [], do: 10_000, else: 1_000
    deadline = started + interval + 1500
    probe = Application.get_env(:pinchflat, :space_probe, &probe/1)

    results =
      Task.Supervisor.async_stream_nolink(
        Pinchflat.YtDlp.PortSupervisor,
        directories,
        fn
          {:output, directory} -> probe.(existing_parent(directory))
          directory -> probe.(directory)
        end,
        timeout: 900,
        on_timeout: :kill_task,
        max_concurrency: 8
      )

    healthy =
      Enum.all?(results, fn
        {:ok, bytes} when is_integer(bytes) -> bytes > floor
        _ -> false
      end) and now() < deadline

    :ets.insert(
      __MODULE__,
      {:lease, System.unique_integer([:positive, :monotonic]), if(healthy, do: deadline, else: 0), self()}
    )

    set_pause(manual?(), not healthy)
    :erlang.start_timer(max(100, interval - (now() - started)), self(), :check)
  end

  @doc false
  def probe(path) do
    with {output, 0} <-
           System.cmd("timeout", ["-k", "0.1", "0.7", "stat", "-fLc", "%a %S", "--", path], stderr_to_stdout: true),
         [blocks, size] <- String.split(output),
         {available, ""} <- Integer.parse(blocks),
         {block_size, ""} <- Integer.parse(size) do
      available * block_size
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
