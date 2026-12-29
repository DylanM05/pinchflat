defmodule Pinchflat.Utils.CliUtilsTest do
  use Pinchflat.DataCase

  alias Pinchflat.Utils.CliUtils

  describe "command logging" do
    setup do
      previous_level = Logger.level()
      on_exit(fn -> Logger.configure(level: previous_level) end)
    end

    test "successful commands stay quiet at info" do
      Logger.configure(level: :info)

      logs =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {"output\n", 0} = CliUtils.wrap_cmd("echo", ["output"])
        end)

      refute logs =~ "[command_wrapper]"
    end

    test "debug and error logs respect the argument override" do
      Logger.configure(level: :debug)
      opts = [logging_arg_override: "[suppressed]"]

      logs =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {"", 0} = CliUtils.wrap_cmd("true", ["private"], [], opts)
          assert {"partial", 101} = CliUtils.wrap_cmd("bash", ["-c", "printf partial; exit 101", "private"], [], opts)
        end)

      assert logs =~ "true called with: [suppressed] exited: 0"
      assert logs =~ "bash called with: [suppressed] exited: 101 with: partial"
      refute logs =~ "private"
    end

    test "logs nonzero exits as errors and preserves the command's output and status" do
      Logger.configure(level: :error)

      logs =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {"partial", 101} = CliUtils.wrap_cmd("bash", ["-c", "printf partial; exit 101"])
        end)

      assert logs =~ "exited: 101 with: partial"
    end
  end

  describe "wrap_cmd/3" do
    test "delegates to System.cmd/3" do
      assert {"output\n", 0} = CliUtils.wrap_cmd("echo", ["output"])
    end

    test "sets the current directory to the tmp dir" do
      assert {"/tmp/test/tmpfiles\n", 0} = CliUtils.wrap_cmd("pwd", [])
    end

    test "closing the job port stops the launcher and its worker" do
      assert_cancelled(~S(sleep 15 & echo "$$ $!"; wait))
    end

    test "cancellation also stops a command that ignores SIGTERM" do
      assert_cancelled(~S(trap '' TERM; sleep 15 & echo "$$ $!"; wait))
    end
  end

  defp assert_cancelled(script) do
    wrapper = Path.join(:code.priv_dir(:pinchflat), "cmd_wrapper.sh")
    port = Port.open({:spawn_executable, wrapper}, [:binary, :exit_status, args: ["bash", "-c", script]])

    assert_receive {^port, {:data, pids}}, 2_000
    [launcher, worker] = String.split(pids)
    assert running?(launcher) and running?(worker)
    Port.close(port)

    assert Enum.any?(1..150, fn _ ->
             Process.sleep(20)
             not running?(launcher) and not running?(worker)
           end)
  end

  defp running?(pid) do
    case File.read("/proc/#{pid}/status") do
      {:ok, status} -> not String.contains?(status, "State:\tZ")
      # A process may disappear between opening and reading its status.
      {:error, reason} when reason in [:enoent, :esrch] -> false
    end
  end

  describe "parse_options/1" do
    test "it converts symbol k-v arg keys to kebab case" do
      assert ["--buffer-size", "1024"] = CliUtils.parse_options(buffer_size: 1024)
    end

    test "it keeps string k-v arg keys untouched" do
      assert ["--under_score", "1024"] = CliUtils.parse_options({"--under_score", 1024})
    end

    test "it converts symbol arg keys to kebab case" do
      assert ["--ignore-errors"] = CliUtils.parse_options(:ignore_errors)
    end

    test "it keeps string arg keys untouched" do
      assert ["-v"] = CliUtils.parse_options("-v")
    end
  end
end
