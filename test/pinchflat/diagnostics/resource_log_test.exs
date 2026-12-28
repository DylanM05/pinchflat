defmodule Pinchflat.Diagnostics.ResourceLogTest do
  use ExUnit.Case, async: true

  alias Pinchflat.Diagnostics.LinuxResources
  alias Pinchflat.Diagnostics.ResourceLog
  alias Pinchflat.Utils.FilesystemUtils

  @moduletag :tmp_dir

  test "disabled by default" do
    assert :ignore = ResourceLog.start_link(nil)
  end

  test "records at startup and on subsequent ticks without queued work", %{tmp_dir: tmp} do
    path = Path.join(tmp, "logs/resources.jsonl")
    pid = start_supervised!({ResourceLog, path})
    send(pid, :sample)
    :sys.get_state(pid)

    assert [first, second] = Enum.map(File.stream!(path), &Jason.decode!/1)
    assert first["cpu_percent"] == nil
    assert first["beam_bytes"] > 0
    assert second["pinchflat"]["pid"] == String.to_integer(System.pid())
    assert is_map(second["running"])
    assert is_list(second["yt_dlp"])
    assert {:ok, _, 0} = DateTime.from_iso8601(second["time"])
  end

  test "limits include earlier runs and never overwrite the baseline", %{tmp_dir: tmp} do
    path = Path.join(tmp, "resources.jsonl")
    File.write!(path, String.duplicate("{}\n", 2304))
    run_to_limit(path)
    assert Enum.count(File.stream!(path)) == 2305
    full = File.read!(path)
    run_to_limit(path)
    assert File.read!(path) == full

    File.write!(path, String.duplicate("a", 8 * 1024 * 1024 - 1))
    run_to_limit(path)
    assert File.stat!(path).size == 8 * 1024 * 1024 - 1
  end

  test "captures both yt-dlp processes and sums device counters without recording arguments", %{tmp_dir: tmp} do
    write = fn path, data -> FilesystemUtils.write_p!(Path.join(tmp, path), data) end
    write.("proc/10/comm", "yt-dlp\n")
    write.("proc/10/status", "Pid:\t10\nPPid:\t1\nVmRSS:\t2048 kB\nVmHWM:\t4096 kB\n")
    write.("proc/11/comm", "yt-dlp\n")
    write.("proc/11/status", "Pid:\t11\nPPid:\t10\nVmRSS:\t42000 kB\nVmHWM:\t53000 kB\n")
    write.("proc/11/cmdline", "private-url")
    write.("proc/12/comm", "ffmpeg\n")
    write.("sys/fs/cgroup/cpu.stat", "usage_usec 12345\n")
    write.("sys/fs/cgroup/io.stat", "8:1 rbytes=10 wbytes=20\n8:2 rbytes=30 wbytes=40\n")
    write.("proc/net/dev", "lo: 99 0 0 0 0 0 0 0 99\neth0: 11 0 0 0 0 0 0 0 22\n")

    data = LinuxResources.snapshot(tmp)
    assert [%{rss_kib: 2048}, %{ppid: 10, rss_kib: 42_000, peak_kib: 53_000}] = Enum.sort_by(data.yt_dlp, & &1.pid)
    assert data.ffmpeg == []
    assert data.cpu_usec == 12_345
    assert data.disk_read_bytes == 40
    assert data.disk_write_bytes == 60
    assert data.network == %{rx_bytes: 11, tx_bytes: 22}
    refute Jason.encode!(data) =~ "private-url"
  end

  test "idle and missing counters are distinct from measured usage", %{tmp_dir: tmp} do
    data = LinuxResources.snapshot(tmp)
    assert data.yt_dlp == []
    assert is_nil(data.memory_bytes)
    assert is_nil(data.network)
  end

  defp run_to_limit(path) do
    {:ok, pid} = ResourceLog.start_link(path)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 2000
    assert reason in [:normal, :noproc]
  end
end
