defmodule PinchflatWeb.ApiTest do
  use ExUnit.Case
  require Logger
  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias PinchflatWeb.Api.Access
  alias PinchflatWeb.Endpoint

  @token String.duplicate("ab", 32)
  @second String.duplicate("cd", 32)
  @path "/api/v1/status"
  @peer {172, 30, 0, 2}

  defp entry(token), do: Base.encode16(:crypto.hash(:sha256, token), case: :lower) <> "=status:read"

  defp enable do
    config = Access.configure(entry(@token) <> "," <> entry(@second), "172.30.0.2")
    start_access(config)
  end

  defp start_access(config) do
    start_supervised!(%{id: Access, start: {GenServer, :start_link, [Access, config, []]}})
  end

  defp request(path \\ @path, token \\ @token) do
    conn(:get, "https://example.test" <> path)
    |> put_req_header("authorization", "Bearer " <> token)
    |> via_proxy()
  end

  defp via_proxy(conn) do
    conn
    |> put_peer_data(%{address: @peer, port: 1234, ssl_cert: nil})
    |> put_req_header("x-forwarded-proto", "https")
  end

  defp check(conn, status) do
    response = Endpoint.call(conn, Endpoint.init([]))
    assert response.status == status
    challenge = if status == 401, do: [~s(Bearer realm="pinchflat")], else: []
    assert get_resp_header(response, "www-authenticate") == challenge
    assert get_resp_header(response, "cache-control") == ["no-store"]
    assert get_resp_header(response, "content-type") == ["application/json; charset=utf-8"]
    assert get_resp_header(response, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(response, "location") == []
    assert get_req_header(response, "authorization") == []
    assert get_resp_header(response, "retry-after") == if(status == 429, do: ["60"], else: [])
    assert response.halted
    Jason.decode!(response.resp_body)
  end

  defp duplicate(conn, key, value), do: %{conn | req_headers: [{key, value} | conn.req_headers]}

  test "disabled by default and invalid settings fail closed without printing credentials" do
    assert Access.configure(nil, nil) == nil
    check(request(), 404)
    valid = entry(@token)

    for bad <- [
          "",
          @token,
          valid <> "+admin",
          valid <> "+status:read",
          valid <> "," <> valid,
          String.duplicate("a", 8193)
        ] do
      error = assert_raise ArgumentError, fn -> Access.configure(bad, "172.30.0.2") end
      refute Exception.message(error) =~ @token
    end

    for bad <- [nil, "", "172.30.0.0/24", "localhost", "127.1", "172.30.0.2,127.0.0.1"] do
      assert_raise ArgumentError, fn -> Access.configure(valid, bad) end
    end
  end

  test "accepts up to 32 distinct credentials" do
    entries = Enum.map_join(1..32, ",", fn n -> entry(Base.encode16(<<n::256>>, case: :lower)) end)
    assert length(Access.configure(entries, "172.30.0.2").tokens) == 32

    assert_raise ArgumentError, fn ->
      Access.configure(entries <> "," <> entry(@token), "172.30.0.2")
    end
  end

  test "only the canonical authenticated route returns a minimal response" do
    enable()
    assert check(request(), 200) == %{"status" => "ok", "api_version" => 1}

    for path <- [
          "/API/v1/status",
          "/%61pi/v1/status",
          "/api/v1/./status",
          @path <> ".json",
          @path <> "/",
          "/api/v1",
          "/api/v1/sources"
        ] do
      check(request(path), 404)
    end

    check(request(@path <> "?token=secret"), 400)
    check(%{request() | method: "HEAD"}, 404)
    check(%{request() | method: "POST"}, 404)
    assert_raise ArgumentError, fn -> :ets.insert(Access, {:config, nil}) end
    check(request(), 200)
  end

  test "a valid token still needs the status scope" do
    start_access(%{proxy: @peer, tokens: [{:crypto.hash(:sha256, @token), []}]})
    check(request(), 403)
  end

  test "no browser or query credential fallback, ambiguous bearer headers fail" do
    enable()
    check(request() |> delete_req_header("authorization") |> put_req_header("cookie", "token=" <> @token), 401)
    check(request(@path <> "?token=" <> @token) |> delete_req_header("authorization"), 401)
    check(request() |> put_req_header("authorization", "Basic dGVzdA=="), 401)
    check(duplicate(request(), "authorization", "Bearer " <> @token), 401)

    for bad <- ["", String.duplicate("a", 64), @token <> " ", String.upcase(@token), @token <> ", Bearer " <> @token] do
      assert check(request(@path, bad), 401) == %{"error" => "unauthorized"}
    end
  end

  test "only an exact socket peer can assert HTTPS, even if remote_ip is rewritten" do
    enable()
    direct = conn(:get, "https://example.test" <> @path) |> put_req_header("authorization", "Bearer " <> @token)
    check(direct, 403)
    http = %{direct | scheme: :http, remote_ip: @peer}
    check(http, 403)
    forwarded = http |> put_req_header("x-forwarded-proto", "https") |> put_req_header("x-forwarded-for", "172.30.0.2")
    check(forwarded, 403)
    trusted = put_peer_data(forwarded, %{address: @peer, port: 1234, ssl_cert: nil})
    check(trusted, 200)
    check(duplicate(trusted, "x-forwarded-proto", "https"), 403)
    check(put_req_header(trusted, "x-forwarded-proto", "https,http"), 403)
    check(delete_req_header(trusted, "x-forwarded-proto"), 403)
  end

  test "a dual-stack listener trusts only the mapped address of the configured IPv4 proxy" do
    enable()
    mapped = %{address: {0, 0, 0, 0, 0, 0xFFFF, 0xAC1E, 2}, port: 1234, ssl_cert: nil}
    check(put_peer_data(request(), mapped), 200)
    check(put_peer_data(request(), %{mapped | address: {0, 0, 0, 0, 0, 0xFFFF, 0xAC1E, 3}}), 403)
    check(put_peer_data(request(), %{mapped | address: {0, 0, 0, 0, 0, 0, 0xAC1E, 2}}), 403)
  end

  test "rejects malformed bodies before parsing and keeps secrets out of request logs" do
    enable()

    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :debug)

    logs =
      capture_log([level: :debug], fn ->
        Logger.debug("API capture active")
        check(request(), 200)
        check(request(@path, @token <> "x"), 401)

        conn(:post, "https://example.test/api/v1/status?token=" <> @token, "{invalid")
        |> via_proxy()
        |> put_req_header("content-type", "application/json")
        |> check(401)
      end)

    assert logs =~ "API capture active"
    refute logs =~ @token
  end

  test "concurrent requests cannot overspend the client allowance" do
    enable()

    statuses =
      1..100
      |> Task.async_stream(fn _ -> Endpoint.call(request(), Endpoint.init([])).status end, max_concurrency: 16)
      |> Enum.frequencies()

    assert statuses == %{{:ok, 200} => 60, {:ok, 429} => 40}
  end

  test "an exhausted token cannot spend the rejection allowance or another token's quota" do
    enable()
    for _ <- 1..60, do: check(request(), 200)
    for _ <- 1..601, do: check(request(), 429)
    check(request(@path, "bad"), 401)
    check(request(@path, @second), 200)
  end

  test "rejected requests leave client quotas intact and all counters reset together" do
    pid = enable()
    for _ <- 1..600, do: check(request(@path, "bad"), 401)
    check(request(@path, "bad"), 429)
    for _ <- 1..60, do: check(request(), 200)
    check(request(), 429)
    assert :ets.info(Access, :size) == 1
    send(pid, :reset)
    :sys.get_state(pid)
    check(request(), 200)
    check(request(@path, "bad"), 401)
  end
end
