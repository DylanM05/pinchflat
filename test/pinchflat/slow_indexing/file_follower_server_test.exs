defmodule Pinchflat.SlowIndexing.FileFollowerServerTest do
  use Pinchflat.DataCase

  alias Pinchflat.Utils.FilesystemUtils
  alias Pinchflat.SlowIndexing.FileFollowerServer

  setup do
    {:ok, pid} = FileFollowerServer.start_link()
    tmpfile = FilesystemUtils.generate_metadata_tmpfile(:txt)

    {:ok, %{pid: pid, tmpfile: tmpfile}}
  end

  describe "watch_file" do
    test "calls the handler for each existing line in the file", %{pid: pid, tmpfile: tmpfile} do
      File.write!(tmpfile, "line1\nline2")
      parent = self()

      handler = fn line -> send(parent, line) end
      FileFollowerServer.watch_file(pid, tmpfile, handler)

      assert_receive "line1\n"
      assert_receive "line2"
    end

    test "calls the handler for each new line in the file", %{pid: pid, tmpfile: tmpfile} do
      parent = self()
      file = File.open!(tmpfile, [:append])
      handler = fn line -> send(parent, line) end

      FileFollowerServer.watch_file(pid, tmpfile, handler)

      IO.binwrite(file, "line1\n")
      assert_receive "line1\n"
      IO.binwrite(file, "line2")
      assert_receive "line2"
    end
  end

  test "replays from a partial line even after reading more data", %{pid: pid, tmpfile: path} do
    File.write!(path, "first\r\npart")
    parent = self()

    FileFollowerServer.watch_file(pid, path, fn line ->
      send(parent, {:line, line})
      :ok
    end)

    assert_receive {:line, "part"}
    File.write!(path, "ial\nlast\n", [:append])
    assert_receive {:line, "last\n"}, 500
    assert FileFollowerServer.finish(pid) == {:lines, 1}
    assert FileFollowerServer.finish(pid) == {:lines, 0}
  end

  test "returns the byte position after complete CRLF records", %{pid: pid, tmpfile: path} do
    File.write!(path, "first\r\nlast\r\n")
    parent = self()

    FileFollowerServer.watch_file(pid, path, fn line ->
      send(parent, {:line, line})
      :ok
    end)

    assert_receive {:line, "last\n"}
    assert FileFollowerServer.finish(pid) == {:bytes, File.stat!(path).size}
  end

  test "stops the saved prefix at the first rejected record", %{pid: pid, tmpfile: path} do
    File.write!(path, "first\nfailed\nlast\n")
    parent = self()

    FileFollowerServer.watch_file(pid, path, fn line ->
      send(parent, {:line, line})
      if line == "failed\n", do: :error, else: :ok
    end)

    assert_receive {:line, "last\n"}
    assert FileFollowerServer.finish(pid) == {:lines, 1}
  end

  test "stops before a queued finish can use the position of a failed read", %{tmpfile: path} do
    {:ok, file} = :file.open(path, [:raw, :write, :binary])
    :ok = :file.write(file, "unsaved")
    state = %{io_device: file, last_activity: DateTime.utc_now()}

    assert {:stop, :normal, _} = FileFollowerServer.handle_info(:read_new_lines, state)
  end

  describe "stop" do
    test "stops the watcher", %{pid: pid, tmpfile: tmpfile} do
      handler = fn _line -> :noop end
      FileFollowerServer.watch_file(pid, tmpfile, handler)

      refute is_nil(Process.info(pid))
      FileFollowerServer.stop(pid)
      # Gotta wait for the server to stop async
      :timer.sleep(50)
      assert is_nil(Process.info(pid))
    end
  end
end
