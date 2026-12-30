defmodule Pinchflat.YtDlp.WorkerPoolsTest do
  use ExUnit.Case

  alias Pinchflat.YtDlp.CommandRunner
  alias Pinchflat.YtDlp.Cookies
  alias Pinchflat.YtDlp.Limiter

  @moduletag :tmp_dir
  @env_vars ["YT_DLP_WORKER_CONCURRENCY", "YT_DLP_DOWNLOAD_WORKERS", "YT_DLP_BACKGROUND_WORKERS"]

  describe "runtime config" do
    setup do
      saved = Map.new(@env_vars, &{&1, System.get_env(&1)})

      on_exit(fn ->
        Enum.each(saved, fn
          {key, nil} -> System.delete_env(key)
          {key, value} -> System.put_env(key, value)
        end)
      end)

      Enum.each(@env_vars, &System.delete_env/1)
      :ok
    end

    test "preserves defaults and legacy YT_DLP_WORKER_CONCURRENCY when new settings are unset" do
      config = read_runtime_config()
      assert is_nil(config[:yt_dlp_download_workers])
      assert is_nil(config[:yt_dlp_background_workers])
      assert oban_queues(config) == %{fast: 2, slow: 2, download: 2, metadata: 2}

      System.put_env("YT_DLP_WORKER_CONCURRENCY", "1")
      legacy = read_runtime_config()
      assert is_nil(legacy[:yt_dlp_download_workers])
      assert is_nil(legacy[:yt_dlp_background_workers])
      assert oban_queues(legacy) == %{fast: 1, slow: 1, download: 1, metadata: 1}
    end

    test "honors YT_DLP_DOWNLOAD_WORKERS and YT_DLP_BACKGROUND_WORKERS independently" do
      System.put_env("YT_DLP_DOWNLOAD_WORKERS", "3")
      dl_only = read_runtime_config()
      assert dl_only[:yt_dlp_download_workers] == 3
      assert is_nil(dl_only[:yt_dlp_background_workers])
      assert oban_queues(dl_only) == %{fast: 2, slow: 2, download: 3, metadata: 2}

      System.delete_env("YT_DLP_DOWNLOAD_WORKERS")
      System.put_env("YT_DLP_BACKGROUND_WORKERS", "4")
      bg_only = read_runtime_config()
      assert is_nil(bg_only[:yt_dlp_download_workers])
      assert bg_only[:yt_dlp_background_workers] == 4
      assert oban_queues(bg_only) == %{fast: 4, slow: 4, download: 2, metadata: 4}

      System.put_env("YT_DLP_DOWNLOAD_WORKERS", "2")
      System.put_env("YT_DLP_BACKGROUND_WORKERS", "1")
      both = read_runtime_config()
      assert both[:yt_dlp_download_workers] == 2
      assert both[:yt_dlp_background_workers] == 1
      assert oban_queues(both) == %{fast: 1, slow: 1, download: 2, metadata: 1}
    end

    test "rejects invalid values for both worker settings" do
      for var <- ["YT_DLP_DOWNLOAD_WORKERS", "YT_DLP_BACKGROUND_WORKERS"],
          invalid <- ["", "-1", "0", "1.5", "2x", "65"] do
        Enum.each(@env_vars, &System.delete_env/1)
        System.put_env(var, invalid)
        assert_raise ArgumentError, ~r/#{var}/, &read_runtime_config/0
      end
    end
  end

  test "action classification routes downloads together and prioritizes interactive source lookup" do
    assert CommandRunner.pool_and_priority(:download) == {:download, :normal}
    assert CommandRunner.pool_and_priority(:get_downloadable_status) == {:download, :normal}
    assert CommandRunner.pool_and_priority(:download_thumbnail) == {:download, :normal}
    assert CommandRunner.pool_and_priority(:get_source_details, skip_sleep_interval: true) == {:background, :high}
    assert CommandRunner.pool_and_priority(:get_source_details) == {:background, :normal}
    assert CommandRunner.pool_and_priority(:get_media_attributes) == {:background, :normal}
    assert CommandRunner.pool_and_priority(:get_media_attributes_for_collection) == {:background, :normal}
    assert CommandRunner.pool_and_priority(:get_source_metadata) == {:background, :normal}
  end

  test "CommandRunner.version/0 bypasses saturated download and background pools", %{tmp_dir: dir} do
    prev_dl = Application.get_env(:pinchflat, :yt_dlp_download_workers)
    prev_bg = Application.get_env(:pinchflat, :yt_dlp_background_workers)
    prev_exec = Application.get_env(:pinchflat, :yt_dlp_executable)

    on_exit(fn ->
      restore_env(:yt_dlp_download_workers, prev_dl)
      restore_env(:yt_dlp_background_workers, prev_bg)
      restore_env(:yt_dlp_executable, prev_exec)
    end)

    Application.put_env(:pinchflat, :yt_dlp_download_workers, 1)
    Application.put_env(:pinchflat, :yt_dlp_background_workers, 1)

    fake_yt = Path.join(dir, "yt-dlp")
    File.write!(fake_yt, "#!/bin/sh\necho 2026.12.29\n")
    File.chmod!(fake_yt, 0o700)
    Application.put_env(:pinchflat, :yt_dlp_executable, fake_yt)

    dl_gate = Path.join(dir, "dl_gate")
    bg_gate = Path.join(dir, "bg_gate")
    dl = start_gated(Limiter, :download, dir, dl_gate, "dl_busy")
    bg = start_gated(Limiter, :background, dir, bg_gate, "bg_busy")
    wait_for_file(Path.join(dir, "dl_busy"))
    wait_for_file(Path.join(dir, "bg_busy"))

    assert {:ok, "2026.12.29"} = CommandRunner.version()

    File.write!(dl_gate, "go")
    File.write!(bg_gate, "go")
    assert {"", 0} = Task.await(dl, 3_000)
    assert {"", 0} = Task.await(bg, 3_000)
  end

  test "login check uses monotonic budget, beats queued scans, and cleans up on timeout", %{tmp_dir: dir} do
    prev_exec = Application.get_env(:pinchflat, :yt_dlp_executable)
    prev_extras = Application.get_env(:pinchflat, :extras_directory)

    on_exit(fn ->
      restore_env(:yt_dlp_executable, prev_exec)
      restore_env(:extras_directory, prev_extras)
    end)

    Application.put_env(:pinchflat, :extras_directory, dir)
    File.write!(Cookies.path(), ".youtube.com\tTRUE\t/\tTRUE\t0\tSID\tsecret\n")

    limiter = start_limiter(%{download: 1, background: 1})
    gate = Path.join(dir, "bg_gate")
    marker = Path.join(dir, "never_run")

    fake_yt = Path.join(dir, "yt-dlp")
    File.write!(fake_yt, "#!/bin/sh\ntouch #{marker}\n")
    File.chmod!(fake_yt, 0o700)
    Application.put_env(:pinchflat, :yt_dlp_executable, fake_yt)

    # 1. Expiring while queued never spawns yt-dlp.
    active = start_gated(limiter, :background, dir, gate, "active")
    wait_for_file(Path.join(dir, "active"))

    assert Cookies.check_login(limiter: limiter, budget_ms: 300, teardown_grace_ms: 50) == :inconclusive
    refute File.exists?(marker)

    # 2. Queued login beats a queued normal scan once the active slot frees.
    order_file = Path.join(dir, "login_order.log")
    File.write!(fake_yt, "#!/bin/sh\necho login >> #{order_file}\n")
    File.chmod!(fake_yt, 0o700)

    scan =
      Task.async(fn ->
        Limiter.run(:background, "bash", ["-c", "echo scan >> #{order_file}"],
          limiter: limiter,
          priority: :normal,
          cd: dir
        )
      end)

    wait_for_waiter_count(limiter, :background, :normal, 1)

    login = Task.async(fn -> Cookies.check_login(limiter: limiter, budget_ms: 5_000, teardown_grace_ms: 500) end)
    wait_for_waiter_count(limiter, :background, :high, 1)

    File.write!(gate, "go")
    assert {"", 0} = Task.await(active, 3_000)
    assert :verified = Task.await(login, 3_000)
    assert {"", 0} = Task.await(scan, 3_000)
    assert order_file |> File.read!() |> String.split("\n", trim: true) == ["login", "scan"]

    # 3. Timing out while running kills a TERM-immune worker and cleans up the cookie copy.
    scratch = Path.join(dir, "scratch")
    File.mkdir!(scratch)
    pid_file = Path.join(dir, "login_worker.pid")
    File.write!(fake_yt, "#!/bin/sh\ntrap '' TERM\nsleep 30 & echo $! > #{pid_file}\nwait\n")
    File.chmod!(fake_yt, 0o700)

    assert Cookies.check_login(
             limiter: limiter,
             budget_ms: 800,
             teardown_grace_ms: 200,
             env: [{~c"TMPDIR", String.to_charlist(scratch)}]
           ) == :inconclusive

    refute running?(pid_file |> File.read!() |> String.trim())
    assert File.ls!(scratch) == []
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

  defp read_runtime_config do
    Config.Reader.read!("config/runtime.exs", env: :test)[:pinchflat]
  end

  defp oban_queues(config) do
    queues = config[Oban][:queues]

    %{
      fast: queues[:fast_indexing],
      slow: queues[:media_collection_indexing],
      download: queues[:media_fetching],
      metadata: queues[:remote_metadata]
    }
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

  defp restore_env(key, nil), do: Application.delete_env(:pinchflat, key)
  defp restore_env(key, value), do: Application.put_env(:pinchflat, key, value)

  defp running?(pid) do
    case File.read("/proc/#{pid}/status") do
      {:ok, status} -> not String.contains?(status, "State:\tZ")
      {:error, reason} when reason in [:enoent, :esrch] -> false
    end
  end
end
