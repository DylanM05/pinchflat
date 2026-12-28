defmodule Pinchflat.Diagnostics.LinuxResources do
  @moduledoc false

  # Only read numeric counters and known process names. Never read argv or the environment.
  def snapshot(root \\ "/") do
    proc = Path.join(root, "proc")
    group = Path.join(root, "sys/fs/cgroup")
    memory = read(group, "memory.stat")
    cpu = read(group, "cpu.stat")
    io = read(group, "io.stat")
    processes = processes(proc)

    %{
      pinchflat: process_memory(read(proc, "self/status")),
      yt_dlp: Map.get(processes, "yt-dlp", []),
      ffmpeg: Map.get(processes, "ffmpeg", []),
      deno: Map.get(processes, "deno", []),
      memory_bytes: number(read(group, "memory.current"), ~r/^(\d+)/),
      memory_limit_bytes: number(read(group, "memory.max"), ~r/^(\d+)/),
      peak_bytes: number(read(group, "memory.peak"), ~r/^(\d+)/),
      anon_bytes: number(memory, ~r/^anon (\d+)/m),
      file_bytes: number(memory, ~r/^file (\d+)/m),
      swap_bytes: number(read(group, "memory.swap.current"), ~r/^(\d+)/),
      oom_kills: number(read(group, "memory.events"), ~r/^oom_kill (\d+)/m),
      cpu_usec: number(cpu, ~r/^usage_usec (\d+)/m),
      throttled_usec: number(cpu, ~r/^throttled_usec (\d+)/m),
      disk_read_bytes: sum(io, ~r/\brbytes=(\d+)/),
      disk_write_bytes: sum(io, ~r/\bwbytes=(\d+)/),
      network: network(read(proc, "net/dev"))
    }
  end

  defp processes(proc) do
    for pid <- Path.wildcard(Path.join(proc, "[0-9]*")),
        name = read(pid, "comm"),
        name in ["yt-dlp\n", "ffmpeg\n", "deno\n"],
        status = read(pid, "status"),
        reduce: %{} do
      acc ->
        data = process_memory(status)
        Map.update(acc, String.trim(name), [data], &[data | &1])
    end
  end

  defp process_memory(status) do
    %{
      pid: number(status, ~r/^Pid:\s+(\d+)/m),
      ppid: number(status, ~r/^PPid:\s+(\d+)/m),
      rss_kib: number(status, ~r/^VmRSS:\s+(\d+)/m),
      peak_kib: number(status, ~r/^VmHWM:\s+(\d+)/m)
    }
  end

  defp network(nil), do: nil

  defp network(data) do
    for line <- String.split(data, "\n"),
        [interface, rx, _, _, _, _, _, _, _, tx | _] <- [String.split(line)],
        interface != "lo:" and String.ends_with?(interface, ":"),
        reduce: %{rx_bytes: 0, tx_bytes: 0} do
      acc -> %{rx_bytes: acc.rx_bytes + String.to_integer(rx), tx_bytes: acc.tx_bytes + String.to_integer(tx)}
    end
  end

  defp sum(nil, _regex), do: nil

  defp sum(data, regex) do
    for [_, bytes] <- Regex.scan(regex, data), reduce: 0 do
      total -> total + String.to_integer(bytes)
    end
  end

  defp number(nil, _regex), do: nil

  defp number(data, regex) do
    case Regex.run(regex, data) do
      [_, n] -> String.to_integer(n)
      _ -> nil
    end
  end

  # A process may exit between reads. Older kernels may lack some counters.
  defp read(dir, file) do
    case File.read(Path.join(dir, file)) do
      {:ok, data} -> data
      _ -> nil
    end
  end
end
