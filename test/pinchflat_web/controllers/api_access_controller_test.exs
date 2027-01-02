defmodule PinchflatWeb.ApiAccessControllerTest do
  use PinchflatWeb.ConnCase
  require Logger

  alias PinchflatWeb.Api.Access

  @path "/settings/api-access"

  setup do
    previous_user = Application.get_env(:pinchflat, :basic_auth_username)
    previous_pass = Application.get_env(:pinchflat, :basic_auth_password)

    on_exit(fn ->
      Application.put_env(:pinchflat, :basic_auth_username, previous_user)
      Application.put_env(:pinchflat, :basic_auth_password, previous_pass)
    end)

    Application.put_env(:pinchflat, :basic_auth_username, nil)
    Application.put_env(:pinchflat, :basic_auth_password, nil)
    start_supervised!(Access)
    :ok
  end

  test "emergency disable locks Settings and stays off after removal" do
    {:ok, :token, _} = Access.generate()
    stop_supervised!(Access)
    start_supervised!({Access, force_disable: "true"})
    html = html_response(get(build_conn(), "/settings"), 200)
    assert html =~ "API_FORCE_DISABLE"
    refute html =~ "Enable API"
    assert Access.config() == nil
    assert {:error, :forced_off} = Access.set_enabled(true)
    assert {:error, :forced_off} = Access.generate()
    assert {:error, :forced_off} = Access.regenerate(1)
    stop_supervised!(Access)
    start_supervised!(Access)
    assert %{enabled: false, has_key: true} = Access.status()
  end

  defp set_basic_auth(username, password) do
    Application.put_env(:pinchflat, :basic_auth_username, username)
    Application.put_env(:pinchflat, :basic_auth_password, password)
  end

  defp basic_conn(username, password) do
    build_conn()
    |> put_req_header("authorization", Plug.BasicAuth.encode_basic_auth(username, password))
  end

  defp reveal(conn_builder, params) do
    form = conn_builder.() |> put_private(:plug_skip_csrf_protection, false) |> get("/settings")
    assert get_resp_header(form, "content-security-policy") == ["frame-ancestors 'none'"]
    assert get_resp_header(form, "x-frame-options") == ["DENY"]
    html = html_response(form, 200)

    [csrf | _] =
      Floki.attribute(
        Floki.parse_document!(html),
        "form[action='/settings/api-access'] input[name='_csrf_token']",
        "value"
      )

    {conn, logs} =
      ExUnit.CaptureLog.with_log([level: :debug], fn ->
        Logger.debug("Capture active")

        conn_builder.()
        |> Plug.Test.recycle_cookies(form)
        |> put_private(:plug_skip_csrf_protection, false)
        |> post(@path, Map.put(params, "_csrf_token", csrf))
      end)

    reveal_html = html_response(conn, 200)

    [token] =
      Floki.attribute(
        Floki.parse_document!(reveal_html),
        "input[aria-label='New API key']",
        "value"
      )

    assert token =~ ~r/^[a-f0-9]{64}$/
    assert logs =~ "Capture active"
    refute logs =~ csrf
    refute logs =~ token
    refute inspect(get_session(conn)) =~ token
    refute inspect(Phoenix.Flash.get(conn.assigns[:flash] || %{}, :info)) =~ token
    refute inspect(conn.resp_headers) =~ token
    refute html_response(get(conn_builder.(), "/settings"), 200) =~ token

    {conn, token}
  end

  test "works on /settings without Basic Auth when unset, and enforces Basic Auth when configured" do
    html = html_response(get(build_conn(), "/settings"), 200)
    assert html =~ "API Access"
    assert html =~ "Generate API key"
    assert Floki.find(Floki.parse_document!(html), "input[name=read_queue]:not([checked])") != []
    assert Floki.find(Floki.parse_document!(html), "input[name=read_library]:not([checked])") != []
    assert html =~ "Off"

    set_basic_auth("admin", "secret")

    assert response(get(build_conn(), "/settings"), 401)
    assert response(get(build_conn(), @path), 401)
    assert response(post(build_conn(), @path, %{"action" => "generate", "generation" => "0"}), 401)

    bearer = build_conn() |> put_req_header("authorization", "Bearer " <> String.duplicate("a", 64))
    api_key = build_conn() |> put_req_header("x-api-key", String.duplicate("a", 64))

    for conn <- [bearer, api_key] do
      assert response(get(conn, "/settings"), 401)
      assert response(get(conn, @path), 401)
      assert response(post(conn, @path, %{"action" => "generate", "generation" => "0"}), 401)
    end

    assert %{has_key: false, enabled: false} = Access.status()
    assert html_response(get(basic_conn("admin", "secret"), "/settings"), 200) =~ "Generate API key"
    assert redirected_to(get(basic_conn("admin", "secret"), @path)) == "/settings"
  end

  test "GET /settings/api-access redirects to /settings" do
    assert redirected_to(get(build_conn(), @path)) == "/settings"
  end

  test "requires CSRF on POST /settings/api-access and ignores injected api_* params on PUT /settings" do
    assert_error_sent 403, fn ->
      build_conn()
      |> put_private(:plug_skip_csrf_protection, false)
      |> post(@path, %{"action" => "generate", "generation" => "0"})
    end

    put(build_conn(), "/settings",
      setting: %{api_enabled: true, api_mode: "on", api_key_digest: "deadbeef", api_generation: 99}
    )

    assert %{enabled: false, has_key: false, generation: 0} = Access.status()
  end

  test "generates, reveals once with defensive headers, disables, enables, regenerates, and rejects stale generation" do
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :debug)

    {created, token} = reveal(&build_conn/0, %{"action" => "generate", "generation" => "0"})

    assert get_resp_header(created, "cache-control") == ["no-store"]
    assert get_resp_header(created, "x-frame-options") == ["DENY"]
    assert get_resp_header(created, "referrer-policy") == ["no-referrer"]
    assert get_resp_header(created, "content-security-policy") |> hd() =~ "frame-ancestors 'none'"

    assert %{enabled: true, has_key: true, generation: 1} = Access.status()
    settings_html = html_response(get(build_conn(), "/settings"), 200)
    assert settings_html =~ "On"
    assert settings_html =~ "Key #1"
    assert settings_html =~ "Disable API"
    assert settings_html =~ "Regenerate key"
    refute settings_html =~ token

    # Stale regenerate returns an error flash and keeps generation 1.
    stale = post(build_conn(), @path, %{"action" => "regenerate", "generation" => "0"})
    assert redirected_to(stale) == "/settings"
    assert Phoenix.Flash.get(stale.assigns.flash, :error) =~ "changed"
    assert %{enabled: true, generation: 1} = Access.status()

    # Valid regenerate reveals replacement once and invalidates previous key.
    {rotated, replacement} =
      reveal(&build_conn/0, %{
        "action" => "regenerate",
        "generation" => "1",
        "read_library" => "true",
        "read_queue" => "true"
      })

    assert Access.status().read_library
    assert Access.status().read_queue
    assert rotated.resp_body =~ "Status, sources, profiles and download queue"
    assert replacement != token
    refute rotated.resp_body =~ token
    assert %{enabled: true, generation: 2} = Access.status()

    # Disable turns off API access.
    disabled = post(build_conn(), @path, %{"action" => "disable"})
    assert redirected_to(disabled) == "/settings"
    assert %{enabled: false, has_key: true, generation: 2} = Access.status()
    assert html_response(get(build_conn(), "/settings"), 200) =~ "Enable API"

    # Regenerating while disabled keeps the API disabled.
    {_rotated_off, third} = reveal(&build_conn/0, %{"action" => "regenerate", "generation" => "2"})
    refute Access.status().read_library
    refute Access.status().read_queue
    assert third != replacement
    assert %{enabled: false, has_key: true, generation: 3} = Access.status()

    # Enable turns API access back on.
    enabled = post(build_conn(), @path, %{"action" => "enable"})
    assert redirected_to(enabled) == "/settings"
    assert %{enabled: true, has_key: true, generation: 3} = Access.status()

    # Unknown action redirects with error flash.
    invalid = post(build_conn(), @path, %{"action" => "bogus"})
    assert redirected_to(invalid) == "/settings"
    assert Phoenix.Flash.get(invalid.assigns.flash, :error)
  end
end
