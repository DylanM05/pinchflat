defmodule Pinchflat.Downloading.DiskGuardTest do
  use ExUnit.Case

  alias Pinchflat.Downloading.DiskGuard

  setup do
    parent = self()
    {:ok, space} = Agent.start_link(fn -> 130 end)

    opts = [
      disk_notifier: fn paused ->
        send(parent, {:alert, paused})
        {:error, :unreachable}
      end,
      min_free_bytes: 100,
      media_directory: File.cwd!(),
      temp_download_directory: nil,
      space_probe: fn _ -> Agent.get(space, & &1) end
    ]

    for {key, value} <- opts do
      old = Application.fetch_env(:pinchflat, key)
      Application.put_env(:pinchflat, key, value)

      on_exit(fn ->
        case old do
          :error -> Application.delete_env(:pinchflat, key)
          {:ok, prior} -> Application.put_env(:pinchflat, key, prior)
        end
      end)
    end

    DiskGuard.init_ledger()
    start_supervised!(DiskGuard)
    refresh()
    %{space: space}
  end

  defp refresh, do: GenServer.call(DiskGuard, :refresh)

  test "pause at equality and resume one byte above without clearing manual intent", %{space: space} do
    Agent.update(space, fn _ -> 100 end)
    refresh()
    assert_receive {:alert, true}, 1000
    assert {:snooze, 60} = Pinchflat.Downloading.MediaDownloadWorker.perform(%Oban.Job{args: %{"id" => -1}})
    DiskGuard.manual(true)
    stop_supervised!(DiskGuard)
    refute DiskGuard.allowed?()
    start_supervised!(DiskGuard)
    refresh()
    assert DiskGuard.status() == {true, true}
    Agent.update(space, fn _ -> 101 end)
    refresh()
    assert_receive {:alert, false}, 1000
    assert DiskGuard.status() == {true, false}
    assert {:snooze, 60} = DiskGuard.with_space(fn -> flunk() end)
    DiskGuard.manual(false)
    assert :ok = DiskGuard.with_space(fn -> :ok end)
    refute_receive {:alert, _}
  end

  @tag :tmp_dir
  test "direct downloads and repairs check the nearest existing nested mount", %{tmp_dir: root, space: space} do
    nested = Path.join(root, "archive")
    File.mkdir_p!(nested)
    Application.put_env(:pinchflat, :media_directory, root)

    Application.put_env(:pinchflat, :space_probe, fn
      ^nested -> Agent.get(space, & &1)
      _ -> 200
    end)

    Agent.update(space, fn _ -> 100 end)

    for output <- ["new/video.%(ext)s", "repair.%(ext)s"] do
      DiskGuard.attach(self(), DiskGuard.output_directories([Path.join(nested, output)]))
      refute DiskGuard.allowed?()
    end

    Agent.update(space, fn _ -> 101 end)
    refresh()
    assert DiskGuard.allowed?()
    Agent.update(space, fn _ -> 99 end)
    refresh()
    refute DiskGuard.allowed?()
  end

  test "unavailable scratch and hung probes block starts" do
    Application.put_env(:pinchflat, :temp_download_directory, "scratch")

    Application.put_env(:pinchflat, :space_probe, fn
      "scratch" -> :unknown
      _ -> 110
    end)

    refresh()
    refute DiskGuard.allowed?()
    Application.put_env(:pinchflat, :space_probe, fn _ -> Process.sleep(:infinity) end)
    refresh()
    refute DiskGuard.allowed?()
  end

  @tag :tmp_dir
  test "cancellation during a nested destination pause removes scratch", %{tmp_dir: root} do
    parent = self()
    media = Path.join(root, "media")
    nested = Path.join(media, "nested")
    File.mkdir_p!(nested)
    Application.put_env(:pinchflat, :media_directory, media)
    Application.put_env(:pinchflat, :temp_download_directory, root)

    Application.put_env(:pinchflat, :space_probe, fn
      ^nested -> 100
      _ -> 200
    end)

    {:ok, worker} =
      Task.Supervisor.start_child(Pinchflat.YtDlp.PortSupervisor, fn ->
        Pinchflat.Downloading.StagedDownload.with_directory(fn dir ->
          source = Path.join(dir, "nested/test.mp4")
          File.mkdir_p!(Path.dirname(source))
          File.write!(source, "video")
          send(parent, {:scratch, dir})
          Pinchflat.Downloading.StagedDownload.publish!(%{"filepath" => source}, staging_directory: dir)
        end)
      end)

    assert_receive {:scratch, dir}, 1000
    assert_receive {:alert, true}, 2000
    assert File.dir?(dir)
    Task.Supervisor.terminate_child(Pinchflat.YtDlp.PortSupervisor, worker)
    eventually(fn -> not File.exists?(dir) end)
    assert File.ls!(nested) == []
  end

  @tag :tmp_dir
  test "waits before creating folders on a full nested mount and publishes the original file", %{
    tmp_dir: root,
    space: space
  } do
    media = Path.join(root, "media")
    mount = Path.join(media, "archive")
    folder = Path.join(mount, "new")
    scratch = Path.join(root, "scratch")
    source = Path.join(scratch, "archive/new/video.mp4")
    File.mkdir_p!(mount)
    File.mkdir_p!(Path.dirname(source))
    File.write!(source, "original")
    Application.put_env(:pinchflat, :media_directory, media)

    Application.put_env(:pinchflat, :space_probe, fn
      ^mount -> Agent.get(space, & &1)
      ^folder -> Agent.get(space, & &1)
      _ -> 200
    end)

    Agent.update(space, fn _ -> 100 end)

    publisher =
      Task.async(fn ->
        Pinchflat.Downloading.StagedDownload.publish!(%{"filepath" => source}, staging_directory: scratch)
      end)

    assert_receive {:alert, true}, 2000
    refute File.exists?(folder)
    assert File.read!(source) == "original"
    Agent.update(space, fn _ -> 101 end)
    refresh()
    assert %{"filepath" => path} = Task.await(publisher)
    assert File.read!(path) == "original"
  end

  @tag :tmp_dir
  test "a revoked grant prevents installation until recovery", %{tmp_dir: root, space: space} do
    media = Path.join(root, "media")
    scratch = Path.join(root, "scratch")
    File.mkdir_p!(scratch)
    Application.put_env(:pinchflat, :media_directory, media)
    source = Path.join(scratch, "video.mp4")
    destination = Path.join(media, "video.mp4")
    contents = :binary.copy("abc", 500_000)
    File.write!(source, contents)
    lock = {Pinchflat.Downloading.StagedDownload, self()}
    :global.set_lock(lock, [node()])

    publisher =
      Task.async(fn ->
        Pinchflat.Downloading.StagedDownload.publish!(%{"filepath" => source}, staging_directory: scratch)
      end)

    try do
      eventually(fn ->
        Enum.any?(Path.wildcard(Path.join(media, ".pinchflat-*.tmp"), match_dot: true), fn path ->
          File.stat!(path).size == byte_size(contents)
        end)
      end)

      Agent.update(space, fn _ -> 100 end)
      refresh()
    after
      :global.del_lock(lock, [node()])
    end

    assert Task.yield(publisher, 400) == nil
    refute File.exists?(destination)
    Agent.update(space, fn _ -> 101 end)
    refresh()
    assert %{"filepath" => ^destination} = Task.await(publisher)
    assert File.read!(destination) == contents
  end

  defp eventually(check, retries \\ 100)
  defp eventually(check, 0), do: assert(check.())

  defp eventually(check, retries) do
    unless check.() do
      Process.sleep(25)
      eventually(check, retries - 1)
    end
  end

  if match?({:unix, :linux}, :os.type()) do
    test "controller handles expired grants, blocked output and launcher exit" do
      script = Path.expand("guarded_download_test.py", __DIR__)
      assert {_, 0} = System.cmd("python3", [script], stderr_to_stdout: true)
    end

    @tag :tmp_dir
    test "a queued command gets the slot after cancelling a noisy writer on a nested mount", %{
      tmp_dir: root,
      space: space
    } do
      alias Pinchflat.YtDlp.Limiter
      limiter = start_supervised!({Limiter, name: nil, limits: %{download: 1, background: 1}})
      nested = Path.join(root, "nested")
      File.mkdir_p!(nested)
      Application.put_env(:pinchflat, :media_directory, root)
      Application.put_env(:pinchflat, :temp_download_directory, root)

      Application.put_env(:pinchflat, :space_probe, fn
        ^nested -> Agent.get(space, & &1)
        _ -> 200
      end)

      Agent.update(space, fn _ -> 100 end)
      marker = Path.join(nested, "started")
      parent = self()

      caller =
        Task.async(fn ->
          Pinchflat.Downloading.StagedDownload.with_directory(fn dir ->
            send(parent, {:scratch, dir})

            Limiter.run(:download, "bash", ["-c", "touch started; head -c 131072 /dev/zero; sleep 60"],
              limiter: limiter,
              cd: nested,
              write_paths: DiskGuard.output_directories([marker])
            )
          end)
        end)

      assert_receive {:scratch, dir}, 2000
      assert_receive {:alert, true}, 2000
      refute File.exists?(marker)
      Agent.update(space, fn _ -> 110 end)
      refresh()
      eventually(fn -> File.exists?(marker) end)
      next = Task.async(fn -> Limiter.run(:download, "echo", ["next"], limiter: limiter, cd: root) end)
      assert Task.yield(next, 100) == nil
      Task.shutdown(caller, :brutal_kill)
      assert {"next\n", 0} = Task.await(next, 5000)
      eventually(fn -> not File.exists?(dir) end)
    end

    test "probe returns available bytes" do
      assert is_integer(DiskGuard.probe(File.cwd!()))
      assert DiskGuard.probe("does-not-exist") == :unknown
    end

    @tag :tmp_dir
    test "suspends a real command and child, resumes in place and cancels while stopped", %{tmp_dir: root, space: space} do
      file = Path.join(root, "bytes")

      script = ~S"""
      echo $$ > pid
      (while true; do printf x >> bytes; sleep 0.02; done) &
      wait
      """

      worker =
        Task.async(fn ->
          Pinchflat.YtDlp.Limiter.run(:download, "bash", ["-c", script], cd: root)
        end)

      eventually(fn -> File.exists?(file) end)
      pid = File.read!(Path.join(root, "pid"))
      Agent.update(space, fn _ -> 100 end)
      refresh()
      Process.sleep(500)
      size = File.stat!(file).size
      Process.sleep(300)
      assert File.stat!(file).size == size
      stop_supervised!(DiskGuard)
      start_supervised!(DiskGuard)
      Agent.update(space, fn _ -> 101 end)
      refresh()
      eventually(fn -> File.stat!(file).size > size end)
      assert File.read!(Path.join(root, "pid")) == pid
      Agent.update(space, fn _ -> 100 end)
      refresh()
      Process.sleep(500)
      caller = worker.pid
      Task.shutdown(worker, :brutal_kill)
      eventually(fn -> DiskGuard.writers(caller) == [] end)
      refute File.exists?("/proc/#{String.trim(pid)}")
    end
  end
end
