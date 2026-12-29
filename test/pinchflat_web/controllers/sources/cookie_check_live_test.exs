defmodule PinchflatWeb.Sources.SourceLive.CookieCheckLiveTest do
  use PinchflatWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Pinchflat.YtDlp.Cookies
  alias PinchflatWeb.Sources.SourceLive.CookieCheckLive

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    original = Application.fetch_env!(:pinchflat, :yt_dlp_executable)
    extras = Application.fetch_env!(:pinchflat, :extras_directory)
    Application.put_env(:pinchflat, :extras_directory, dir)

    on_exit(fn ->
      Application.put_env(:pinchflat, :yt_dlp_executable, original)
      Application.put_env(:pinchflat, :extras_directory, extras)
    end)
  end

  test "checks login on demand without exposing output or updating the cookie file", %{conn: conn, tmp_dir: dir} do
    executable = Path.join(dir, "mock")
    marker = Path.join(dir, "ran")

    File.write!(executable, """
    #!/bin/sh
    set -eu
    while [ "$1" != "--cookies" ]; do shift; done
    echo "$2" > "#{marker}"
    echo private-output
    echo changed > "$2"
    """)

    File.chmod!(executable, 0o700)
    Application.put_env(:pinchflat, :yt_dlp_executable, executable)
    data = "#HttpOnly_.youtube.com\tTRUE\t/\tTRUE\t0\t__Secure-3PSID\tprivate-value\n"
    File.write!(Cookies.path(), data)

    {:ok, view, _} = live_isolated(conn, CookieCheckLive)
    refute File.exists?(marker)
    view |> element("button") |> render_click()
    html = render_async(view)
    assert html =~ "YouTube accepted your login"
    refute html =~ "private"
    refute File.exists?(String.trim(File.read!(marker)))
    assert File.read!(Cookies.path()) == data
  end

  test "a limited login reads relative extras from the app directory", %{tmp_dir: dir} do
    previous = Application.get_env(:pinchflat, :yt_dlp_max_concurrent)
    scratch = Application.fetch_env!(:pinchflat, :tmpfile_directory)

    on_exit(fn ->
      Application.put_env(:pinchflat, :tmpfile_directory, scratch)

      if previous,
        do: Application.put_env(:pinchflat, :yt_dlp_max_concurrent, previous),
        else: Application.delete_env(:pinchflat, :yt_dlp_max_concurrent)
    end)

    relative = Path.relative_to_cwd(dir)
    assert Path.type(relative) == :relative
    work = Path.join(dir, "scratch")
    File.mkdir!(work)
    Application.put_env(:pinchflat, :tmpfile_directory, work)
    Application.put_env(:pinchflat, :extras_directory, relative)
    Application.put_env(:pinchflat, :yt_dlp_max_concurrent, 1)
    Application.put_env(:pinchflat, :yt_dlp_executable, "/bin/true")
    File.write!(Cookies.path(), ".youtube.com\tTRUE\t/\tTRUE\t0\tSID\tfixture\n")
    assert Cookies.check_login() == :verified
  end

  test "distinguishes expired, missing and unconfirmed login cookies" do
    File.write!(Cookies.path(), "")
    assert Cookies.check_login() == :unavailable
    File.write!(Cookies.path(), ".notyoutube.com\tTRUE\t/\tTRUE\t0\tSID\tsecret\n")
    assert Cookies.check_login() == :no_login
    File.write!(Cookies.path(), ".youtube.com\tTRUE\t/\tTRUE\t100\tSID\tsecret\n")
    assert Cookies.check_login() == :expired

    Application.put_env(:pinchflat, :yt_dlp_executable, "/bin/false")
    File.write!(Cookies.path(), ".youtube.com\tTRUE\t/\tTRUE\t4102444800\tSID\tsecret\n", [:append])
    assert Cookies.check_login() == :inconclusive
  end
end
