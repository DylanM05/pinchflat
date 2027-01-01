defmodule PinchflatWeb.ApiAccessControllerTest do
  use PinchflatWeb.ConnCase
  alias PinchflatWeb.Api.Access

  @path "/settings/api-access"
  @create %{"action" => "create", "name" => "Dashboard", "scope" => "status:read"}
  @proxy {172, 30, 0, 2}

  require Logger

  setup context do
    for {key, value} <- [
          basic_auth_username: "admin",
          basic_auth_password: "secret",
          api_base_url: "https://api.test/prefix/api/v1"
        ] do
      previous = Application.get_env(:pinchflat, key)
      on_exit(fn -> Application.put_env(:pinchflat, key, previous) end)
      Application.put_env(:pinchflat, key, value)
    end

    env = Map.get(context, :api_env, %{})
    start_supervised!({Access, Map.put(env, "API_PROXY_IP", "172.30.0.2")})
    :ok
  end

  defp admin do
    build_conn()
    |> Plug.Test.put_peer_data(%{address: @proxy, port: 443, ssl_cert: nil})
    |> put_req_header("x-forwarded-proto", "https")
    |> put_req_header("authorization", Plug.BasicAuth.encode_basic_auth("admin", "secret"))
  end

  test "settings gives setup guidance without credentials and locks both routes" do
    assert html_response(get(admin(), "/settings"), 200) =~ "Manage API keys"

    for value <- [nil, "", " "] do
      Application.put_env(:pinchflat, :basic_auth_password, value)
      assert response(get(admin(), @path), 403)
      assert response(post(admin(), @path, @create), 403)
    end

    Application.put_env(:pinchflat, :basic_auth_username, nil)
    assert html_response(get(build_conn(), "/settings"), 200) =~ "Setup guide"
    assert Access.status().keys == []
  end

  test "requires the trusted peer, HTTPS and browser credentials for every action" do
    for {conn, status} <- [
          {delete_req_header(admin(), "authorization"), 401},
          {put_req_header(admin(), "authorization", "Bearer " <> String.duplicate("a", 64)), 401},
          {put_req_header(admin(), "x-forwarded-proto", "http"), 403},
          {Plug.Test.put_peer_data(admin(), %{address: {127, 0, 0, 1}, port: 443, ssl_cert: nil}), 403}
        ] do
      assert response(get(conn, @path), status)
      assert response(post(conn, @path, @create), status)
    end

    assert Access.status().keys == []
  end

  test "requires CSRF and ignores ordinary Settings updates" do
    assert_error_sent 403, fn ->
      admin() |> put_private(:plug_skip_csrf_protection, false) |> post(@path, @create)
    end

    put(admin(), "/settings", setting: %{api_enabled: true, api_keys: [@create]})
    assert %{enabled: false, keys: []} = Access.status()
  end

  @docker %{"API_TOKEN_DIGESTS" => String.duplicate("a", 64) <> "=status:read"}
  @tag api_env: @docker
  test "Docker-only access can be disabled or extended to managed keys" do
    html = html_response(get(admin(), @path), 200)
    assert html =~ "Docker keys only"
    assert html =~ "Disable API"
    assert html =~ "Enable all keys"
  end

  @tag api_env: Map.put(@docker, "API_FORCE_DISABLE", "true")
  test "forced off hides controls and rejects enable even with Docker keys" do
    html = html_response(get(admin(), @path), 200)
    assert html =~ "API_FORCE_DISABLE is set"
    refute html =~ "Enable all keys"
    refute html =~ "Disable API"
    conn = post(admin(), @path, action: "enable")
    assert redirected_to(conn) == @path
    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "API_FORCE_DISABLE"
    refute Access.status().enabled
  end

  defp reveal(params) do
    form = admin() |> put_private(:plug_skip_csrf_protection, false) |> get(@path)
    [csrf | _] = Floki.attribute(Floki.parse_document!(form.resp_body), "input[name='_csrf_token']", "value")

    {conn, logs} =
      ExUnit.CaptureLog.with_log([level: :debug], fn ->
        Logger.debug("Capture active")

        admin()
        |> Plug.Test.recycle_cookies(form)
        |> put_private(:plug_skip_csrf_protection, false)
        |> post(@path, Map.put(params, "_csrf_token", csrf))
      end)

    [token] =
      Floki.attribute(Floki.parse_document!(html_response(conn, 200)), "input[aria-label='New API key']", "value")

    assert token =~ ~r/^[a-f0-9]{64}$/
    assert logs =~ "Capture active"
    refute logs =~ csrf
    refute logs =~ token
    refute inspect(get_session(conn)) =~ token
    refute inspect(conn.resp_headers) =~ token
    refute html_response(get(admin(), @path), 200) =~ token
    {conn, token}
  end

  test "reveals a token once, toggles access, rotates and revokes" do
    html = get(admin(), @path) |> html_response(200)
    assert html =~ "https://api.test/prefix/api/v1"
    assert html =~ "Generate key"
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :debug)
    {created, token} = reveal(@create)

    assert get_resp_header(created, "cache-control") == ["no-store"]
    assert get_resp_header(created, "x-frame-options") == ["DENY"]
    assert get_resp_header(created, "content-security-policy") |> hd() =~ "frame-ancestors 'none'"

    assert %{enabled: false, keys: [%{id: id}]} = Access.status()
    assert redirected_to(post(admin(), @path, action: "enable")) == @path
    assert Access.status().enabled
    html = html_response(get(admin(), @path), 200)
    assert html =~ "Dashboard"
    refute html =~ token
    rotate = %{"action" => "rotate", "key_id" => id, "generation" => "1"}
    {rotated, replacement} = reveal(rotate)
    assert replacement != token
    refute rotated.resp_body =~ token
    assert redirected_to(post(admin(), @path, rotate)) == @path
    assert redirected_to(post(admin(), @path, action: "disable")) == @path
    refute Access.status().enabled
    assert redirected_to(post(admin(), @path, action: "revoke", key_id: id, generation: "2")) == @path
    assert Access.status().keys == []
  end

  test "rejects unknown scopes and does not derive the client URL from the request" do
    Application.put_env(:pinchflat, :api_base_url, "https://user:secret@api.test/api/v1")
    assert redirected_to(post(admin(), @path, Map.put(@create, "scope", "admin"))) == @path
    assert Access.status().keys == []
    html = html_response(get(admin(), @path), 200)
    assert html =~ "Set API_BASE_URL"
    refute html =~ "user:secret"
  end
end
