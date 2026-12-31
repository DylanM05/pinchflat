defmodule Pinchflat.Downloading.DiskGuardTest do
  use ExUnit.Case

  alias Pinchflat.Downloading.DiskGuard

  setup do
    parent = self()
    {:ok, space} = Agent.start_link(fn -> {:disk, 130} end)

    opts = [
      disk_notifier: fn paused ->
        send(parent, {:alert, paused})
        {:error, :unreachable}
      end,
      min_free_bytes: 100,
      download_budget_bytes: 10,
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
    %{space: space}
  end

  test "separate volumes need room for a merge and final copy, shared ones need both" do
    assert DiskGuard.fits?({:a, 110}, {:b, 120}, 100, 10, false)
    refute DiskGuard.fits?({:a, 110}, {:b, 119}, 100, 10, false)
    refute DiskGuard.fits?({:a, 109}, {:b, 120}, 100, 10, false)
    refute DiskGuard.fits?({:a, 129}, {:a, 129}, 100, 10, false)
    assert DiskGuard.fits?({:a, 130}, {:a, 130}, 100, 10, false)
    refute DiskGuard.fits?({:a, 130}, :unknown, 100, 10, false)
  end

  test "recovery leaves the manual pause alone and sends one alert per transition", %{space: space} do
    Agent.update(space, fn _ -> :unknown end)
    assert {:snooze, 60} = DiskGuard.with_space(fn -> flunk() end)
    assert_receive {:alert, true}
    DiskGuard.manual(true)
    Agent.update(space, fn _ -> {:disk, 129} end)
    assert {:snooze, 60} = DiskGuard.with_space(fn -> flunk() end)
    assert DiskGuard.status() == {true, true}
    Agent.update(space, fn _ -> {:disk, 130} end)
    assert {:snooze, 60} = DiskGuard.with_space(fn -> flunk() end)
    assert_receive {:alert, false}
    assert DiskGuard.status() == {true, false}
    DiskGuard.manual(false)
    assert :ok = DiskGuard.with_space(fn -> :ok end)
    refute_receive {:alert, _}
  end

  test "the reservation survives guard restart and worker death until the port owner exits" do
    parent = self()

    worker =
      spawn(fn ->
        DiskGuard.with_space(fn ->
          caller = self()

          spawn(fn ->
            DiskGuard.attach(caller)
            send(parent, {:attached, self()})

            receive do
              :exit -> :ok
            end
          end)

          Process.sleep(:infinity)
        end)
      end)

    assert_receive {:attached, runner}, 1000
    stop_supervised!(DiskGuard)
    start_supervised!(DiskGuard)
    assert {:snooze, 60} = DiskGuard.with_space(fn -> flunk() end)
    kill_and_wait(worker)
    assert {:snooze, 60} = DiskGuard.with_space(fn -> flunk() end)
    kill_and_wait(runner)
    assert :ok = DiskGuard.with_space(fn -> :ok end)
  end

  test "publication rechecks actual size and holds its space until completion", %{space: space} do
    Agent.update(space, fn _ -> {:disk, 150} end)

    assert :ok =
             DiskGuard.with_space(fn ->
               DiskGuard.before_copy!("file", 45)
               task = Task.async(fn -> DiskGuard.with_space(fn -> flunk() end) end)
               assert {:snooze, 60} = Task.await(task)
               :ok
             end)

    assert :ok = DiskGuard.with_space(fn -> :ok end)
  end

  if match?({:unix, :linux}, :os.type()) do
    test "probes Linux free bytes and treats a missing path as unknown" do
      assert {_, bytes} = DiskGuard.probe(File.cwd!())
      assert bytes > 0
      assert DiskGuard.probe("missing-#{System.unique_integer()}") == :unknown
    end
  end

  test "competing workers cannot both claim the remaining space" do
    parent = self()

    tasks =
      for _ <- 1..2 do
        Task.async(fn ->
          result =
            DiskGuard.with_space(fn ->
              send(parent, {:started, self()})

              receive do
                :finish -> :ok
              end
            end)

          if result == {:snooze, 60}, do: send(parent, :waiting)
          result
        end)
      end

    assert_receive {:started, pid}, 1000
    assert_receive :waiting, 1000
    send(pid, :finish)
    assert Enum.sort(Task.await_many(tasks)) == [:ok, {:snooze, 60}]
  end

  test "a low disk defers the worker before it touches media", %{space: space} do
    Agent.update(space, fn _ -> {:disk, 99} end)
    job = %Oban.Job{args: %{"id" => -1}}
    assert {:snooze, 60} = Pinchflat.Downloading.MediaDownloadWorker.perform(job)
  end

  test "two admitted writers fit exactly on separate drives" do
    Application.put_env(:pinchflat, :temp_download_directory, "scratch")

    Application.put_env(:pinchflat, :space_probe, fn
      "scratch" -> {:scratch, 140}
      _ -> {:dest, 120}
    end)

    parent = self()

    tasks =
      for _ <- 1..2 do
        Task.async(fn ->
          DiskGuard.with_space(fn ->
            send(parent, {:ready, self()})

            receive do
              :publish -> DiskGuard.before_copy!("video", 10)
            end

            :ok
          end)
        end)
      end

    for _ <- tasks, do: assert_receive({:ready, _}, 1000)
    for task <- tasks, do: send(task.pid, :publish)
    assert Task.await_many(tasks) == [:ok, :ok]
    refute_receive {:alert, _}
  end

  test "a rejected copy keeps its observed requirement across checks and restart", %{space: space} do
    Application.put_env(:pinchflat, :temp_download_directory, "scratch")

    Application.put_env(:pinchflat, :space_probe, fn
      "scratch" -> {:scratch, 300}
      _ -> Agent.get(space, & &1)
    end)

    assert {:snooze, 60} = DiskGuard.with_space(fn -> DiskGuard.before_copy!("video", 45) end)
    assert_receive {:alert, true}
    stop_supervised!(DiskGuard)
    start_supervised!(DiskGuard)

    for _ <- 1..3 do
      assert {:snooze, 60} = DiskGuard.with_space(fn -> flunk() end)
    end

    refute_receive {:alert, _}
    Agent.update(space, fn _ -> {:disk, 155} end)
    assert :ok = DiskGuard.with_space(fn -> DiskGuard.before_copy!("video", 45) end)
    assert_receive {:alert, false}
  end

  @tag :tmp_dir
  test "the copy retains its reservation through cancellation, restart and cleanup", %{tmp_dir: tmp, space: space} do
    parent = self()
    Agent.update(space, fn _ -> {:disk, 150} end)
    media = Path.join(tmp, "media")
    staging = Path.join(tmp, "scratch")
    File.mkdir_p!(staging)
    source = Path.join(staging, "video.mp4")
    File.write!(source, String.duplicate("x", 45))
    old = Application.fetch_env!(:pinchflat, :media_directory)

    on_exit(fn ->
      Application.put_env(:pinchflat, :media_directory, old)
      Application.delete_env(:pinchflat, :staged_copy)
    end)

    Application.put_env(:pinchflat, :media_directory, media)

    Application.put_env(:pinchflat, :staged_copy, fn src, dest ->
      File.open!(src, [:read, :binary], fn input ->
        File.open!(dest, [:write, :binary], fn output ->
          10 = File.copy!(input, output, 10)
          send(parent, {:copying, self(), dest})

          receive do
            :continue -> 10 + File.copy!(input, output)
          end
        end)
      end)
    end)

    writer =
      spawn(fn ->
        DiskGuard.with_space(fn ->
          Pinchflat.Downloading.StagedDownload.publish!(%{"filepath" => source}, staging_directory: staging)
        end)
      end)

    assert_receive {:copying, owner, temp}, 2000
    assert File.stat!(temp).size == 10
    kill_and_wait(writer)
    stop_supervised!(DiskGuard)
    start_supervised!(DiskGuard)
    assert {:snooze, 60} = DiskGuard.with_space(fn -> flunk() end)
    ref = Process.monitor(owner)
    send(owner, :continue)
    assert_receive {:DOWN, ^ref, _, _, :normal}, 2000
    refute File.exists?(temp)
    refute File.exists?(Path.join(media, "video.mp4"))
    assert :ok = DiskGuard.with_space(fn -> :ok end)
  end

  defp kill_and_wait(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
  end
end
