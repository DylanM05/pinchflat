defmodule Pinchflat.YtDlp.ConcurrencyTest do
  use ExUnit.Case

  @moduletag :tmp_dir
  @key "YT_DLP_MAX_CONCURRENT"

  test "the shared limit is optional and requires a positive integer up to 64" do
    previous = System.get_env(@key)
    on_exit(fn -> if previous, do: System.put_env(@key, previous), else: System.delete_env(@key) end)
    System.delete_env(@key)
    assert is_nil(configured_limit())
    System.put_env(@key, "2")
    assert configured_limit() == 2

    for invalid <- ["", "-1", "0", "1.5", "2x", "65"] do
      System.put_env(@key, invalid)
      assert_raise ArgumentError, ~r/YT_DLP_MAX_CONCURRENT/, &configured_limit/0
    end
  end

  test "a cancelled waiter never starts and a failed command frees its slot", %{tmp_dir: dir} do
    first = launch(dir, 1, "echo ready; sleep 30")
    assert_receive {^first, {:data, "ready\n"}}, 2_000
    waiter = launch(dir, 1, "touch unexpected")
    refute_receive {^waiter, _}, 150
    Port.close(waiter)
    Port.close(first)

    next = launch(dir, 1, "printf result; exit 101")
    assert_receive {^next, {:data, "result"}}, 3_000
    assert_receive {^next, {:exit_status, 101}}, 2_000
    last = launch(dir, 1, "exit 0")
    assert_receive {^last, {:exit_status, 0}}, 2_000
    refute File.exists?(Path.join(dir, "unexpected"))
  end

  test "two slots allow two commands and keep a third waiting through teardown", %{tmp_dir: dir} do
    first = launch(dir, 2, ~S(trap '' TERM; sleep 30 & echo "$!"; wait))
    second = launch(dir, 2, "echo ready; sleep 30")
    assert_receive {^first, {:data, pid}}, 2_000
    assert_receive {^second, {:data, "ready\n"}}, 2_000
    third = launch(dir, 2, "echo next")
    refute_receive {^third, _}, 150
    Port.close(first)
    refute_receive {^third, _}, 400
    assert_receive {^third, {:data, "next\n"}}, 3_000
    refute running?(String.trim(pid))
    Port.close(second)
  end

  test "a surviving child is stopped even if the launcher exits first", %{tmp_dir: dir} do
    first = launch(dir, 1, ~S(trap '' TERM; sleep 30 & echo "$!"; exit 7))
    assert_receive {^first, {:data, pid}}, 2_000
    assert_receive {^first, {:exit_status, 7}}, 3_000
    refute running?(String.trim(pid))
  end

  test "cancellation during setsid stops dispatch", %{tmp_dir: dir} do
    # Hold launch until stdin closes, even if the wrapper sends TERM first.
    shim = Path.join(dir, "setsid")

    File.write!(shim, """
    #!/bin/sh
    trap '' TERM
    echo starting
    cat >/dev/null
    exec "#{System.find_executable("setsid")}" "$@"
    """)

    File.chmod!(shim, 0o700)
    port = command(dir, 1, ["touch", "unexpected"])
    assert_receive {^port, {:data, "starting\n"}}, 2_000
    Port.close(port)
    File.rm!(shim)
    next = launch(dir, 1, "exit 0")
    assert_receive {^next, {:exit_status, 0}}, 3_000
    refute File.exists?(Path.join(dir, "unexpected"))
  end

  test "waiting for a slot uses the login deadline", %{tmp_dir: dir} do
    first = launch(dir, 1, "echo ready; sleep 30")
    assert_receive {^first, {:data, "ready\n"}}, 2_000
    login = command(dir, 1, ["--login-timeout", "1", "touch", "unexpected"])
    assert_receive {^login, {:exit_status, 124}}, 3_000
    Port.close(first)
    refute File.exists?(Path.join(dir, "unexpected"))
  end

  test "a timed out login removes the cookie copy and stops its worker", %{tmp_dir: dir} do
    # Exercise GNU timeout with a shorter deadline, keeping its process group options.
    timeout = System.find_executable("timeout")

    File.write!(Path.join(dir, "timeout"), """
    #!/bin/sh
    [ "$1 $2 $3" = "--foreground -k 3s" ] || exit 2
    [ "$4" = 30s ] || [ "$4" = 29s ] || exit 2
    shift 4
    exec "#{timeout}" --foreground -k 0.2s 0.5s "$@"
    """)

    File.write!(Path.join(dir, "worker"), "#!/bin/sh\ntrap '' TERM\nsleep 30 & echo $! > pid\nwait\n")
    for name <- ~w(timeout worker), do: File.chmod!(Path.join(dir, name), 0o700)
    File.write!(Path.join(dir, "jar"), "original")
    File.mkdir!(Path.join(dir, "scratch"))
    script = Path.join(:code.priv_dir(:pinchflat), "check_youtube_login.sh")

    login = command(dir, 1, ["--login-timeout", "30", "env", "TMPDIR=#{dir}/scratch", "sh", script, "jar", "./worker"])

    assert_receive {^login, {:exit_status, 137}}, 5_000
    refute running?(String.trim(File.read!(Path.join(dir, "pid"))))
    assert File.ls!(Path.join(dir, "scratch")) == []
    assert File.read!(Path.join(dir, "jar")) == "original"
  end

  defp configured_limit do
    config = Config.Reader.read!("config/runtime.exs", env: :test)
    config[:pinchflat][:yt_dlp_max_concurrent]
  end

  defp launch(dir, limit, script), do: command(dir, limit, ["bash", "-c", script])

  defp command(dir, limit, command) do
    wrapper = Path.join(:code.priv_dir(:pinchflat), "cmd_wrapper.sh")
    args = ["--yt-dlp-slots", to_string(limit) | command]
    env = [{~c"PATH", String.to_charlist(dir <> ":" <> System.get_env("PATH"))}]
    Port.open({:spawn_executable, wrapper}, [:binary, :exit_status, cd: dir, args: args, env: env])
  end

  defp running?(pid) do
    case File.read("/proc/#{pid}/status") do
      {:ok, status} -> not String.contains?(status, "State:\tZ")
      {:error, reason} when reason in [:enoent, :esrch] -> false
    end
  end
end
