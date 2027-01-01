defmodule Pinchflat.YtDlp.Limiter do
  @moduledoc """
  Coordinates optional concurrency limits for yt-dlp commands across two
  independent pools (`:download` and `:background`) without borrowing between
  them. Background work dispatches `:high` priority callers ahead of `:normal`
  routine work in FIFO order.

  Each admitted command runs under a transient port-owning task that streams
  output back to the caller so caller-scoped `Collectable` implementations such
  as `Pinchflat.Downloading.Progress` keep running in the caller process, and
  holds the pool slot until `cmd_wrapper.sh` finishes process-group teardown.
  """

  use GenServer

  @teardown_safety_cap_ms 5_000

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  def limit(:download), do: Application.get_env(:pinchflat, :yt_dlp_download_workers)
  def limit(:background), do: Application.get_env(:pinchflat, :yt_dlp_background_workers)

  @doc """
  Runs `command` through `cmd_wrapper.sh` under the given pool limit.

  `args` may be a list of strings or a 1-arity function receiving the remaining
  execution budget in milliseconds (or `:infinity`) once admitted.
  """
  def run(pool, command, args, opts \\ []) when pool in [:download, :background] do
    limiter = Keyword.get(opts, :limiter, __MODULE__)
    port_supervisor = Keyword.get(opts, :port_supervisor, Pinchflat.YtDlp.PortSupervisor)
    priority = if pool == :background, do: Keyword.get(opts, :priority, :normal), else: :normal

    cmd_spec =
      Map.put(
        build_cmd_spec(command, args, opts),
        :guarded,
        pool == :download and Pinchflat.Downloading.DiskGuard.enabled?()
      )

    wait_deadline = if cmd_spec.deadline, do: cmd_spec.deadline - cmd_spec.teardown_grace_ms

    if wait_deadline && wait_deadline <= now_ms() do
      {:error, :timeout}
    else
      ref = make_ref()
      into = Keyword.get(opts, :into, "")

      case GenServer.call(limiter, {:acquire, pool, priority, self(), ref, cmd_spec, wait_deadline}, :infinity) do
        {:ok, runner_pid} ->
          collect_from_runner(runner_pid, ref, into)

        {:error, :timeout} ->
          {:error, :timeout}

        :bypass ->
          if cmd_spec.guarded do
            run_supervised(port_supervisor, ref, cmd_spec, into)
          else
            run_unbounded(port_supervisor, ref, cmd_spec, into)
          end
      end
    end
  end

  @impl GenServer
  def init(opts) do
    state = %{
      limits: Keyword.get(opts, :limits, :env),
      port_supervisor: Keyword.get(opts, :port_supervisor, Pinchflat.YtDlp.PortSupervisor),
      pools: %{download: empty_pool(), background: empty_pool()},
      runners: %{},
      waiters: %{}
    }

    {:ok, state}
  end

  @impl GenServer
  def handle_call({:acquire, pool, priority, caller_pid, ref, cmd_spec, wait_deadline}, from, state) do
    if is_nil(pool_limit(state, pool)) do
      {:reply, :bypass, state}
    else
      state = enqueue_waiter(state, pool, priority, from, caller_pid, ref, cmd_spec, wait_deadline)
      {:noreply, dispatch_pool(state, pool)}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, mon, :process, _pid, _reason}, state) do
    cond do
      Map.has_key?(state.runners, mon) ->
        {pool, runners} = Map.pop!(state.runners, mon)
        pools = update_in(state.pools, [pool, :running], &Map.delete(&1, mon))
        {:noreply, dispatch_pool(%{state | runners: runners, pools: pools}, pool)}

      Map.has_key?(state.waiters, mon) ->
        {{pool, priority, ref, timer_ref}, waiters} = Map.pop!(state.waiters, mon)
        cancel_timer(timer_ref)
        pools = remove_waiter(state.pools, pool, priority, ref)
        {:noreply, %{state | waiters: waiters, pools: pools}}

      true ->
        {:noreply, state}
    end
  end

  def handle_info({:wait_timeout, pool, priority, ref}, state) do
    case pop_waiter(state.pools, pool, priority, ref) do
      {:ok, waiter, pools} ->
        Process.demonitor(waiter.caller_mon, [:flush])
        waiters = Map.delete(state.waiters, waiter.caller_mon)
        GenServer.reply(waiter.from, {:error, :timeout})
        {:noreply, %{state | pools: pools, waiters: waiters}}

      :error ->
        {:noreply, state}
    end
  end

  defp build_cmd_spec(command, args, opts) do
    %{
      command: command,
      write_paths: opts[:write_paths],
      args: args,
      cd: Keyword.get_lazy(opts, :cd, fn -> Application.get_env(:pinchflat, :tmpfile_directory) end),
      stderr_to_stdout: Keyword.get(opts, :stderr_to_stdout, false),
      env: Keyword.get(opts, :env, []),
      deadline: Keyword.get(opts, :deadline),
      teardown_grace_ms: Keyword.get(opts, :teardown_grace_ms, 0)
    }
  end

  defp empty_pool, do: %{running: %{}, high: :queue.new(), normal: :queue.new()}

  defp pool_limit(%{limits: :env}, pool), do: limit(pool)
  defp pool_limit(%{limits: limits}, pool), do: Map.get(limits, pool)

  defp enqueue_waiter(state, pool, priority, from, caller_pid, ref, cmd_spec, wait_deadline) do
    caller_mon = Process.monitor(caller_pid)

    timer_ref =
      if wait_deadline do
        Process.send_after(self(), {:wait_timeout, pool, priority, ref}, max(wait_deadline - now_ms(), 0))
      end

    waiter = %{
      from: from,
      caller_pid: caller_pid,
      caller_mon: caller_mon,
      ref: ref,
      cmd_spec: cmd_spec,
      wait_deadline: wait_deadline,
      timer_ref: timer_ref
    }

    pools = update_in(state.pools, [pool, priority], &:queue.in(waiter, &1))
    waiters = Map.put(state.waiters, caller_mon, {pool, priority, ref, timer_ref})
    %{state | pools: pools, waiters: waiters}
  end

  defp dispatch_pool(state, pool) do
    cap = pool_limit(state, pool)
    pool_state = state.pools[pool]

    if is_nil(cap) or map_size(pool_state.running) < cap do
      case next_waiter(pool_state) do
        {:ok, waiter, updated_pool} ->
          state
          |> put_in([:pools, pool], updated_pool)
          |> admit_waiter(pool, waiter)
          |> dispatch_pool(pool)

        :empty ->
          state
      end
    else
      state
    end
  end

  defp next_waiter(pool_state) do
    case :queue.out(pool_state.high) do
      {{:value, waiter}, high} ->
        {:ok, waiter, %{pool_state | high: high}}

      {:empty, _} ->
        case :queue.out(pool_state.normal) do
          {{:value, waiter}, normal} -> {:ok, waiter, %{pool_state | normal: normal}}
          {:empty, _} -> :empty
        end
    end
  end

  defp admit_waiter(state, pool, waiter) do
    cancel_timer(waiter.timer_ref)
    Process.demonitor(waiter.caller_mon, [:flush])
    state = %{state | waiters: Map.delete(state.waiters, waiter.caller_mon)}

    cond do
      not Process.alive?(waiter.caller_pid) ->
        state

      waiter.wait_deadline && waiter.wait_deadline <= now_ms() ->
        GenServer.reply(waiter.from, {:error, :timeout})
        state

      true ->
        {:ok, runner_pid} = start_port_runner(state.port_supervisor, waiter.caller_pid, waiter.ref, waiter.cmd_spec)
        runner_mon = Process.monitor(runner_pid)
        pools = update_in(state.pools, [pool, :running], &Map.put(&1, runner_mon, runner_pid))
        runners = Map.put(state.runners, runner_mon, pool)
        GenServer.reply(waiter.from, {:ok, runner_pid})
        %{state | pools: pools, runners: runners}
    end
  end

  defp remove_waiter(pools, pool, priority, ref) do
    update_in(pools, [pool, priority], fn queue ->
      queue |> :queue.to_list() |> Enum.reject(&(&1.ref == ref)) |> :queue.from_list()
    end)
  end

  defp pop_waiter(pools, pool, priority, ref) do
    items = :queue.to_list(pools[pool][priority])

    case Enum.split_with(items, &(&1.ref == ref)) do
      {[waiter], rest} -> {:ok, waiter, put_in(pools, [pool, priority], :queue.from_list(rest))}
      _ -> :error
    end
  end

  defp run_unbounded(_port_supervisor, _ref, %{deadline: nil} = cmd_spec, into) do
    resolved_args = resolve_args(cmd_spec.args, :infinity)

    opts =
      [cd: cmd_spec.cd, into: into, stderr_to_stdout: cmd_spec.stderr_to_stdout] ++
        if(cmd_spec.env != [], do: [env: cmd_spec.env], else: [])

    System.cmd(wrapper_path(), [cmd_spec.command | resolved_args], opts)
  end

  defp run_unbounded(port_supervisor, ref, cmd_spec, into), do: run_supervised(port_supervisor, ref, cmd_spec, into)

  defp run_supervised(port_supervisor, ref, cmd_spec, into) do
    {:ok, runner_pid} = start_port_runner(port_supervisor, self(), ref, cmd_spec)
    collect_from_runner(runner_pid, ref, into)
  end

  defp start_port_runner(port_supervisor, caller_pid, ref, cmd_spec) do
    Task.Supervisor.start_child(port_supervisor, fn -> run_port(caller_pid, ref, cmd_spec) end)
  end

  defp run_port(caller_pid, ref, cmd_spec) do
    caller_mon = Process.monitor(caller_pid)
    if cmd_spec.guarded, do: Pinchflat.Downloading.DiskGuard.attach(caller_pid, cmd_spec.write_paths)

    if Process.alive?(caller_pid) do
      case remaining_run_ms(cmd_spec) do
        :expired -> send(caller_pid, {ref, :timeout})
        run_ms -> execute_port(caller_pid, caller_mon, ref, cmd_spec, run_ms)
      end
    end
  end

  defp execute_port(caller, monitor, ref, %{guarded: true} = spec, ms) do
    args = resolve_args(spec.args, ms)
    Pinchflat.YtDlp.GuardedPort.run(caller, monitor, ref, spec, args, ms)
  end

  defp execute_port(caller_pid, caller_mon, ref, cmd_spec, run_ms) do
    resolved_args = resolve_args(cmd_spec.args, run_ms)

    port_opts =
      [:binary, :exit_status, :use_stdio, cd: cmd_spec.cd, args: [cmd_spec.command | resolved_args]] ++
        if(cmd_spec.stderr_to_stdout, do: [:stderr_to_stdout], else: []) ++
        if(cmd_spec.env != [], do: [env: cmd_spec.env], else: [])

    case open_port(wrapper_path(), port_opts) do
      {:ok, port} ->
        timer_ref = if is_integer(run_ms), do: Process.send_after(self(), :run_timeout, run_ms)
        port_loop(port, caller_pid, caller_mon, ref, timer_ref)

      {:error, error} ->
        Process.demonitor(caller_mon, [:flush])
        send(caller_pid, {ref, {:port_error, error}})
    end
  end

  defp open_port(wrapper, port_opts) do
    {:ok, Port.open({:spawn_executable, wrapper}, port_opts)}
  rescue
    error in [ArgumentError, ErlangError] -> {:error, error}
  end

  defp port_loop(port, caller_pid, caller_mon, ref, timer_ref) do
    receive do
      {^port, {:data, chunk}} ->
        send(caller_pid, {ref, {:data, chunk}})
        port_loop(port, caller_pid, caller_mon, ref, timer_ref)

      {^port, {:exit_status, status}} ->
        cancel_timer(timer_ref)
        Process.demonitor(caller_mon, [:flush])
        send(caller_pid, {ref, {:exit_status, status}})

      {:DOWN, ^caller_mon, :process, ^caller_pid, _reason} ->
        cancel_timer(timer_ref)
        cancel_port_and_wait(port)

      :run_timeout ->
        Process.demonitor(caller_mon, [:flush])
        cancel_port_and_wait(port)
        send(caller_pid, {ref, :timeout})
    end
  end

  # Signal cmd_wrapper.sh via newline without calling Port.close/1 so we keep
  # the slot occupied until {:exit_status, _} arrives after group teardown.
  # If the OS wrapper ever hangs, the 5s safety cap closes the port and exits
  # so a slot cannot leak forever.
  defp cancel_port_and_wait(port) do
    signal_cancel(port)
    wait_for_port_exit(port, now_ms() + @teardown_safety_cap_ms)
  end

  defp signal_cancel(port) do
    Port.command(port, "\n")
  rescue
    ArgumentError -> :ok
  end

  defp wait_for_port_exit(port, deadline) do
    remaining = max(deadline - now_ms(), 0)

    receive do
      {^port, {:exit_status, _status}} -> :ok
      {^port, {:data, _chunk}} -> wait_for_port_exit(port, deadline)
    after
      remaining -> close_port_safely(port)
    end
  end

  defp close_port_safely(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp collect_from_runner(runner_pid, ref, into) do
    runner_mon = Process.monitor(runner_pid)
    {acc, collector} = Collectable.into(into)

    try do
      collect_loop(runner_pid, runner_mon, ref, acc, collector)
    after
      Process.demonitor(runner_mon, [:flush])
    end
  end

  defp collect_loop(runner_pid, runner_mon, ref, acc, collector) do
    receive do
      {^ref, {:data, chunk}} ->
        next_acc = collect_chunk(collector, acc, chunk)
        collect_loop(runner_pid, runner_mon, ref, next_acc, collector)

      {^ref, {:exit_status, status}} ->
        {collector.(acc, :done), status}

      {^ref, :timeout} ->
        collector.(acc, :halt)
        {:error, :timeout}

      {^ref, {:port_error, error}} ->
        collector.(acc, :halt)
        raise error

      {:DOWN, ^runner_mon, :process, ^runner_pid, reason} ->
        collector.(acc, :halt)
        exit(reason)
    end
  end

  defp collect_chunk(collector, acc, chunk) do
    collector.(acc, {:cont, chunk})
  catch
    kind, reason ->
      collector.(acc, :halt)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp remaining_run_ms(%{deadline: nil}), do: :infinity

  defp remaining_run_ms(%{deadline: deadline, teardown_grace_ms: grace}) do
    remaining = deadline - now_ms() - grace
    if remaining > 0, do: remaining, else: :expired
  end

  defp resolve_args(args, run_ms) when is_function(args, 1), do: args.(run_ms)
  defp resolve_args(args, _run_ms) when is_list(args), do: args

  defp wrapper_path, do: Path.join(:code.priv_dir(:pinchflat), "cmd_wrapper.sh")

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref), do: Process.cancel_timer(ref)

  defp now_ms, do: System.monotonic_time(:millisecond)
end
