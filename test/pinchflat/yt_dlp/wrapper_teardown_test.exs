defmodule Pinchflat.YtDlp.WrapperTeardownTest do
  use ExUnit.Case

  @moduletag :tmp_dir

  test "a cancel newline stops a TERM-immune child before exit status arrives", %{tmp_dir: dir} do
    port = launch(dir, ~S(trap '' TERM; sleep 30 & echo "$!"; wait))
    assert_receive {^port, {:data, pid}}, 2_000
    assert Port.command(port, "\n")
    assert_receive {^port, {:exit_status, status}}, 3_000
    assert status != 0
    refute running?(String.trim(pid))
  end

  test "closing the port stops a TERM-immune child", %{tmp_dir: dir} do
    port = launch(dir, ~S(trap '' TERM; sleep 30 & echo "$!"; wait))
    assert_receive {^port, {:data, pid}}, 2_000
    Port.close(port)
    wait_until_stopped(String.trim(pid))
  end

  test "a surviving child is stopped even if the launcher exits first", %{tmp_dir: dir} do
    port = launch(dir, ~S(trap '' TERM; sleep 30 & echo "$!"; exit 7))
    assert_receive {^port, {:data, pid}}, 2_000
    assert_receive {^port, {:exit_status, 7}}, 3_000
    refute running?(String.trim(pid))
  end

  test "a cancelled or timed out login removes its private cookie copy and stops its worker", %{tmp_dir: dir} do
    timeout = System.find_executable("timeout")

    File.write!(Path.join(dir, "timeout"), """
    #!/bin/sh
    [ "$1 $2 $3" = "--foreground -k 1s" ] || exit 2
    [ "$4" = "28s" ] || exit 2
    shift 4
    exec "#{timeout}" --foreground -k 0.2s 0.5s "$@"
    """)

    File.write!(Path.join(dir, "worker"), "#!/bin/sh\ntrap '' TERM\nsleep 30 & echo $! > pid\nwait\n")
    for name <- ~w(timeout worker), do: File.chmod!(Path.join(dir, name), 0o700)
    File.write!(Path.join(dir, "jar"), "original")
    File.mkdir!(Path.join(dir, "scratch"))
    script = Path.join(:code.priv_dir(:pinchflat), "check_youtube_login.sh")

    port = command(dir, ["env", "TMPDIR=#{dir}/scratch", "sh", script, "jar", "./worker"])
    assert_receive {^port, {:exit_status, 137}}, 5_000
    refute running?(String.trim(File.read!(Path.join(dir, "pid"))))
    assert File.ls!(Path.join(dir, "scratch")) == []
    assert File.read!(Path.join(dir, "jar")) == "original"
  end

  test "a cancelled login removes its private cookie copy before KILL escalation", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "worker"), "#!/bin/sh\ntrap '' TERM\nsleep 30 & echo $! > pid\nwait\n")
    File.chmod!(Path.join(dir, "worker"), 0o700)
    File.write!(Path.join(dir, "jar"), "original")
    File.mkdir!(Path.join(dir, "scratch"))
    script = Path.join(:code.priv_dir(:pinchflat), "check_youtube_login.sh")

    port = command(dir, ["env", "TMPDIR=#{dir}/scratch", "sh", script, "jar", "./worker"])
    wait_until_exists(Path.join(dir, "pid"))
    assert Port.command(port, "\n")
    assert_receive {^port, {:exit_status, status}}, 3_000
    assert status != 0
    refute running?(String.trim(File.read!(Path.join(dir, "pid"))))
    assert File.ls!(Path.join(dir, "scratch")) == []
    assert File.read!(Path.join(dir, "jar")) == "original"
  end

  defp launch(dir, script), do: command(dir, ["bash", "-c", script])

  defp command(dir, args) do
    wrapper = Path.join(:code.priv_dir(:pinchflat), "cmd_wrapper.sh")
    env = [{~c"PATH", String.to_charlist(dir <> ":" <> System.get_env("PATH"))}]
    Port.open({:spawn_executable, wrapper}, [:binary, :exit_status, cd: dir, args: args, env: env])
  end

  defp wait_until_exists(path, attempts \\ 40)
  defp wait_until_exists(path, 0), do: flunk("timed out waiting for #{path}")

  defp wait_until_exists(path, attempts) do
    if File.exists?(path) and String.trim(File.read!(path)) != "" do
      :ok
    else
      Process.sleep(50)
      wait_until_exists(path, attempts - 1)
    end
  end

  defp wait_until_stopped(pid, attempts \\ 60)
  defp wait_until_stopped(pid, 0), do: flunk("process #{pid} still running")

  defp wait_until_stopped(pid, attempts) do
    if running?(pid) do
      Process.sleep(50)
      wait_until_stopped(pid, attempts - 1)
    else
      :ok
    end
  end

  defp running?(pid) do
    case File.read("/proc/#{pid}/status") do
      {:ok, status} -> not String.contains?(status, "State:\tZ")
      {:error, reason} when reason in [:enoent, :esrch] -> false
    end
  end
end
