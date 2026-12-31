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

  @tag :tmp_dir
  test "split drives count partial and completed copies only once", %{tmp_dir: tmp, space: space} do
    parent = self()
    staging = Path.join(tmp, "scratch")
    media = Path.join(tmp, "media")
    File.mkdir_p!(staging)
    old = Application.fetch_env!(:pinchflat, :media_directory)

    on_exit(fn ->
      Application.put_env(:pinchflat, :media_directory, old)
      Application.delete_env(:pinchflat, :staged_copy)
    end)

    Agent.update(space, fn _ -> {:dest, 120} end)
    Application.put_env(:pinchflat, :media_directory, media)
    Application.put_env(:pinchflat, :temp_download_directory, staging)

    Application.put_env(:pinchflat, :space_probe, fn
      ^staging -> {:scratch, 140}
      _ -> Agent.get(space, & &1)
    end)

    Application.put_env(:pinchflat, :staged_copy, fn src, dest ->
      if Path.basename(src) == "first" do
        File.open!(src, [:read, :binary], fn input ->
          File.open!(dest, [:write, :binary], fn output ->
            5 = File.copy!(input, output, 5)
            Agent.update(space, fn _ -> {:dest, 115} end)
            send(parent, {:partial, self()})

            receive do
              :continue -> 5 = File.copy!(input, output)
            end

            Agent.update(space, fn _ -> {:dest, 110} end)
            10
          end)
        end)
      else
        File.copy!(src, dest)
      end
    end)

    [first, second] =
      for name <- ["first", "second"] do
        source = Path.join(staging, name)
        File.write!(source, "1234567890")

        Task.async(fn ->
          DiskGuard.with_space(fn ->
            send(parent, :ready)

            receive do
              :publish ->
                Pinchflat.Downloading.StagedDownload.publish!(%{"filepath" => source}, staging_directory: staging)
            end

            send(parent, {:published, name})

            receive do
              :finish -> :ok
            end
          end)
        end)
      end

    for _ <- 1..2, do: assert_receive(:ready, 1000)
    send(first.pid, :publish)
    assert_receive {:partial, owner}, 2000
    send(DiskGuard, :check)
    :sys.get_state(DiskGuard)
    assert DiskGuard.status() == {false, false}
    assert {:snooze, 60} = DiskGuard.with_space(fn -> flunk() end)
    assert DiskGuard.status() == {false, false}
    send(second.pid, :publish)
    refute_receive {:alert, _}
    send(owner, :continue)
    assert_receive {:published, "first"}, 2000
    assert_receive {:published, "second"}, 5000
    for task <- [first, second], do: send(task.pid, :finish)
    assert Task.await_many([first, second]) == [:ok, :ok]
    assert File.read!(Path.join(media, "second")) == "1234567890"
    refute_receive {:alert, _}
  end

  test "a cancelled caller with no reservation cannot crash the monitor" do
    guard = Process.whereis(DiskGuard)
    assert catch_throw(DiskGuard.before_copy!("file", 10)) == :low_disk_space
    assert Process.whereis(DiskGuard) == guard
    assert :ok = DiskGuard.with_space(fn -> :ok end)
  end

  test "a rejected copy keeps its observed requirement across checks and restart", %{space: space} do
    Application.put_env(:pinchflat, :temp_download_directory, "scratch")

    Application.put_env(:pinchflat, :space_probe, fn
      "scratch" -> {:scratch, 300}
      "nested" -> Agent.get(space, & &1)
      _ -> {:root, 300}
    end)

    assert {:snooze, 60} = DiskGuard.with_space(fn -> DiskGuard.before_copy!("nested/video", 45) end)
    assert_receive {:alert, true}
    stop_supervised!(DiskGuard)
    start_supervised!(DiskGuard)

    for _ <- 1..3 do
      assert {:snooze, 60} = DiskGuard.with_space(fn -> flunk() end)
    end

    refute_receive {:alert, _}
    Agent.update(space, fn _ -> {:disk, 155} end)

    assert :ok =
             DiskGuard.with_space(fn ->
               root_job = hold_download(:root)

               try do
                 DiskGuard.before_copy!("nested/video", 45)
               after
                 finish(root_job)
               end
             end)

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

  test "a periodic check during a partial copy cannot latch the storage pause", %{space: space} do
    Application.put_env(:pinchflat, :temp_download_directory, "scratch")

    Application.put_env(:pinchflat, :space_probe, fn
      "scratch" -> {:scratch, 300}
      _ -> Agent.get(space, & &1)
    end)

    Agent.update(space, fn _ -> {:dest, 120} end)

    DiskGuard.with_space(fn ->
      DiskGuard.before_copy!("video", 10)
      Agent.update(space, fn _ -> {:dest, 115} end)
      send(DiskGuard, :check)
      :sys.get_state(DiskGuard)
      assert DiskGuard.status() == {false, false}
    end)

    Agent.update(space, fn _ -> {:dest, 110} end)
    assert :ok = DiskGuard.with_space(fn -> :ok end)
    refute_receive {:alert, _}
  end

  test "already staged files on the same drive are not reserved again", %{space: space} do
    Application.put_env(:pinchflat, :temp_download_directory, "scratch")
    Agent.update(space, fn _ -> {:shared, 190} end)
    a = hold_download(:a)
    b = hold_download(:b)

    assert :ok =
             DiskGuard.with_space(:c, fn ->
               Agent.update(space, fn _ -> {:shared, 160} end)
               DiskGuard.before_copy!("video", 10)
             end)

    finish(a)
    finish(b)
    refute_receive {:alert, _}
  end

  test "a nested retry shares its final write budget with staging", %{space: space} do
    Application.put_env(:pinchflat, :temp_download_directory, "scratch")

    Application.put_env(:pinchflat, :space_probe, fn
      "scratch" -> Agent.get(space, & &1)
      "nested" -> Agent.get(space, & &1)
      _ -> {:root, 300}
    end)

    assert {:snooze, 60} =
             DiskGuard.with_space(:retry, fn ->
               Agent.update(space, fn _ -> {:disk, 115} end)
               DiskGuard.before_copy!("nested/video", 20)
             end)

    Agent.update(space, fn _ -> {:disk, 170} end)
    retry_job = hold_download(:retry)
    assert {:snooze, 60} = DiskGuard.with_space(:root, fn -> :started end)
    finish(retry_job)
  end

  defp hold_download(id) do
    parent = self()

    task =
      Task.async(fn ->
        DiskGuard.with_space(id, fn ->
          send(parent, {:admitted, id})

          receive do
            :finish -> :ok
          end
        end)
      end)

    assert_receive {:admitted, ^id}, 1000
    task
  end

  defp finish(task) do
    send(task.pid, :finish)
    assert Task.await(task) == :ok
  end

  defp kill_and_wait(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
  end
end
