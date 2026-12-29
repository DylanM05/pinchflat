defmodule Pinchflat.YtDlp.LimiterTest do
  use ExUnit.Case

  alias Pinchflat.Downloading.Progress
  alias Pinchflat.YtDlp.Limiter

  @moduletag :tmp_dir

  test "2+1 pools stay isolated with no borrowing in either direction", %{tmp_dir: dir} do
    limiter = start_limiter(%{download: 2, background: 1})
    dl1_gate = Path.join(dir, "dl1")
    dl2_gate = Path.join(dir, "dl2")
    bg1_gate = Path.join(dir, "bg1")

    dl1 = start_gated(limiter, :download, dir, dl1_gate, "dl1_started")
    dl2 = start_gated(limiter, :download, dir, dl2_gate, "dl2_started")
    wait_for_file(Path.join(dir, "dl1_started"))
    wait_for_file(Path.join(dir, "dl2_started"))

    # Third download waits even though the background slot is completely free.
    dl3 =
      Task.async(fn ->
        Limiter.run(:download, "bash", ["-c", "touch #{dir}/dl3_started; echo dl3"], limiter: limiter, cd: dir)
      end)

    refute_file_appears(Path.join(dir, "dl3_started"), 200)

    # Background work runs immediately while both download slots are busy.
    assert {"bg_ok\n", 0} = Limiter.run(:background, "bash", ["-c", "echo bg_ok"], limiter: limiter, cd: dir)

    # Free both downloads, verify dl3 runs, then test reverse no-borrowing.
    File.write!(dl1_gate, "go")
    File.write!(dl2_gate, "go")
    assert {"", 0} = Task.await(dl1, 3_000)
    assert {"", 0} = Task.await(dl2, 3_000)
    assert {"dl3\n", 0} = Task.await(dl3, 3_000)

    bg1 = start_gated(limiter, :background, dir, bg1_gate, "bg1_started")
    wait_for_file(Path.join(dir, "bg1_started"))

    # Second background task waits even though both download slots are idle.
    bg2 =
      Task.async(fn ->
        Limiter.run(:background, "bash", ["-c", "touch #{dir}/bg2_started; echo bg2"], limiter: limiter, cd: dir)
      end)

    refute_file_appears(Path.join(dir, "bg2_started"), 200)
    File.write!(bg1_gate, "go")
    assert {"", 0} = Task.await(bg1, 3_000)
    assert {"bg2\n", 0} = Task.await(bg2, 3_000)
  end

  test "background pool dispatches high priority ahead of normal in FIFO order", %{tmp_dir: dir} do
    limiter = start_limiter(%{download: 1, background: 1})
    gate = Path.join(dir, "gate")
    order_file = Path.join(dir, "order.log")

    active = start_gated(limiter, :background, dir, gate, "active_started")
    wait_for_file(Path.join(dir, "active_started"))

    run_labeled = fn priority, label ->
      Task.async(fn ->
        Limiter.run(:background, "bash", ["-c", "echo #{label} >> #{order_file}"],
          limiter: limiter,
          priority: priority,
          cd: dir
        )
      end)
    end

    n1 = run_labeled.(:normal, "normal-1")
    wait_for_waiter_count(limiter, :background, :normal, 1)
    n2 = run_labeled.(:normal, "normal-2")
    wait_for_waiter_count(limiter, :background, :normal, 2)
    h1 = run_labeled.(:high, "high-1")
    wait_for_waiter_count(limiter, :background, :high, 1)
    h2 = run_labeled.(:high, "high-2")
    wait_for_waiter_count(limiter, :background, :high, 2)

    File.write!(gate, "go")
    for task <- [active, n1, n2, h1, h2], do: assert({_, 0} = Task.await(task, 5_000))

    assert order_file |> File.read!() |> String.split("\n", trim: true) == [
             "high-1",
             "high-2",
             "normal-1",
             "normal-2"
           ]
  end

  test "cancelled queued waiter never starts and hard-killed holder keeps slot through teardown", %{tmp_dir: dir} do
    limiter = start_limiter(%{download: 1, background: 1})
    pid_file = Path.join(dir, "child.pid")
    unexpected = Path.join(dir, "unexpected")

    holder =
      spawn(fn ->
        Limiter.run(
          :download,
          "bash",
          ["-c", ~s(trap '' TERM; sleep 30 & echo "$!" > "#{pid_file}"; wait)],
          limiter: limiter,
          cd: dir
        )
      end)

    wait_for_file(pid_file)
    child_pid = pid_file |> File.read!() |> String.trim()

    cancelled =
      spawn(fn ->
        Limiter.run(:download, "bash", ["-c", ~s(touch "#{unexpected}")], limiter: limiter, cd: dir)
      end)

    wait_for_waiter_count(limiter, :download, :normal, 1)
    Process.exit(cancelled, :kill)
    wait_for_waiter_count(limiter, :download, :normal, 0)

    check_dead =
      ~s(if [ ! -e /proc/#{child_pid}/status ] || grep -q '^State:[[:space:]]*Z' /proc/#{child_pid}/status; ) <>
        ~s(then echo dead; else echo alive; fi)

    next =
      Task.async(fn ->
        Limiter.run(:download, "bash", ["-c", check_dead], limiter: limiter, cd: dir)
      end)

    wait_for_waiter_count(limiter, :download, :normal, 1)
    killed_at = System.monotonic_time(:millisecond)
    Process.exit(holder, :kill)

    assert {"dead\n", 0} = Task.await(next, 5_000)
    assert System.monotonic_time(:millisecond) - killed_at >= 900
    refute running?(child_pid)
    refute File.exists?(unexpected)
  end

  test "enforces monotonic deadlines while queued and while running", %{tmp_dir: dir} do
    limiter = start_limiter(%{download: 1, background: 1})
    gate = Path.join(dir, "gate")
    marker = Path.join(dir, "never_run")
    pid_file = Path.join(dir, "running.pid")

    active = start_gated(limiter, :background, dir, gate, "active")
    wait_for_file(Path.join(dir, "active"))

    queued_deadline = System.monotonic_time(:millisecond) + 250

    assert {:error, :timeout} =
             Limiter.run(:background, "bash", ["-c", ~s(touch "#{marker}")],
               limiter: limiter,
               priority: :high,
               deadline: queued_deadline,
               teardown_grace_ms: 50,
               cd: dir
             )

    refute File.exists?(marker)

    File.write!(gate, "go")
    assert {"", 0} = Task.await(active, 3_000)

    run_deadline = System.monotonic_time(:millisecond) + 700

    assert {:error, :timeout} =
             Limiter.run(
               :background,
               "bash",
               ["-c", ~s(trap '' TERM; sleep 30 & echo "$!" > "#{pid_file}"; wait)],
               limiter: limiter,
               deadline: run_deadline,
               teardown_grace_ms: 200,
               cd: dir
             )

    refute running?(pid_file |> File.read!() |> String.trim())
  end

  test "streams progress updates into the caller's Progress Registry entry", %{tmp_dir: dir} do
    limiter = start_limiter(%{download: 1, background: 1})
    job_id = System.unique_integer([:positive])

    result =
      Progress.track(job_id, fn ->
        output =
          Limiter.run(
            :download,
            "bash",
            [
              "-c",
              ~s(printf 'PF:{"status":"downloading","downloaded_bytes":420,"total_bytes":1000}\n'; echo errline)
            ],
            limiter: limiter,
            cd: dir,
            stderr_to_stdout: true,
            into: %Progress{}
          )

        {output, Progress.get(job_id)}
      end)

    assert {{"errline\n", 0}, %{status: :downloading, downloaded: 420, total: 1000}} = result
  end

  defp start_limiter(limits) do
    name = :"limiter_#{System.unique_integer([:positive])}"
    start_supervised!({Limiter, name: name, limits: limits})
    name
  end

  defp start_gated(limiter, pool, dir, gate_file, started_name) do
    started = Path.join(dir, started_name)
    script = ~s(touch "#{started}"; while [ ! -f "#{gate_file}" ]; do sleep 0.02; done)

    Task.async(fn ->
      Limiter.run(pool, "bash", ["-c", script], limiter: limiter, cd: dir)
    end)
  end

  defp wait_for_waiter_count(limiter, pool, priority, expected, attempts \\ 40)
  defp wait_for_waiter_count(_limiter, _pool, _priority, _expected, 0), do: flunk("waiter count did not settle")

  defp wait_for_waiter_count(limiter, pool, priority, expected, attempts) do
    state = :sys.get_state(limiter)

    if :queue.len(state.pools[pool][priority]) == expected do
      :ok
    else
      Process.sleep(20)
      wait_for_waiter_count(limiter, pool, priority, expected, attempts - 1)
    end
  end

  defp wait_for_file(path, attempts \\ 60)
  defp wait_for_file(path, 0), do: flunk("timed out waiting for #{path}")

  defp wait_for_file(path, attempts) do
    if File.exists?(path) do
      :ok
    else
      Process.sleep(25)
      wait_for_file(path, attempts - 1)
    end
  end

  defp refute_file_appears(path, ms) do
    Process.sleep(ms)
    refute File.exists?(path)
  end

  defp running?(pid) do
    case File.read("/proc/#{pid}/status") do
      {:ok, status} -> not String.contains?(status, "State:\tZ")
      {:error, reason} when reason in [:enoent, :esrch] -> false
    end
  end
end
