defmodule PinchflatWeb.ApiTest do
  use Pinchflat.DataCase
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

  @proxy %{"API_PROXY_IP" => "172.30.0.2"}

  defp boot(vars) do
    start_supervised!({Access, vars})
  end

  defp restart(vars) do
    stop_supervised!(Access)
    boot(vars)
  end

  test "proxy-only startup stays closed until enabled and revoking the last key saves off" do
    boot(@proxy)
    assert {:error, :no_keys} = Access.set_enabled(true)
    assert {:error, :invalid_key} = Access.create("phone", ["admin"])
    assert {:error, :invalid_name} = Access.create(" ", ["status:read"])
    assert {:ok, id, token} = Access.create("phone", ["status:read"])
    assert [%{id: ^id, name: "phone", generation: 1} = info] = Access.status().keys
    refute Map.has_key?(info, :digest)
    assert Repo.get!(PinchflatWeb.Api.Key, id).digest == :crypto.hash(:sha256, token)
    check(request(@path, token), 404)
    assert {:ok, "on"} = Access.set_enabled(true)
    restart(@proxy)
    check(request(@path, token), 200)
    assert {:ok, ^id} = Access.revoke(id, 1)
    assert {:ok, _, replacement} = Access.create("phone", ["status:read"])
    restart(@proxy)
    assert Access.status().mode == "off"
    check(request(@path, replacement), 404)
  end

  test "legacy keys work independently until managed access is enabled; off covers both" do
    env = Map.put(@proxy, "API_TOKEN_DIGESTS", entry(@token))
    boot(env)
    {:ok, _, managed} = Access.create("tablet", ["status:read"])
    check(request(), 200)
    check(request(@path, managed), 401)
    Access.set_enabled(true)
    check(request(@path, managed), 200)
    Access.set_enabled(false)
    restart(Map.put(env, "API_TOKEN_DIGESTS", entry(@second)))
    check(request(@path, @second), 404)
    check(request(@path, managed), 404)
  end

  test "forced off persists even with a missing proxy and existing environment credentials" do
    env = %{"API_TOKEN_DIGESTS" => entry(@token)}
    boot(Map.merge(env, @proxy))
    Access.create("phone", ["status:read"])
    Access.set_enabled(true)
    restart(Map.put(env, "API_FORCE_DISABLE", "true"))
    assert %{env_count: nil, enabled: false} = Access.status()
    assert {:error, :forced_off} = Access.set_enabled(true)
    restart(Map.merge(env, @proxy))
    assert Access.status().mode == "off"
    check(request(), 404)
  end

  test "forced off survives a startup error during configuration validation" do
    env = Map.put(@proxy, "API_TOKEN_DIGESTS", entry(@token))
    boot(env)
    check(request(), 200)
    stop_supervised!(Access)
    invalid = %{"API_PROXY_IP" => "invalid", "API_FORCE_DISABLE" => "true"}
    assert_raise ArgumentError, fn -> Access.init({:boot, invalid}) end
    boot(env)
    assert %{mode: "off", env_count: 1} = Access.status()
    check(request(), 404)
  end

  test "removing the proxy suspends managed access without changing the saved mode" do
    boot(@proxy)
    {:ok, _, token} = Access.create("phone", ["status:read"])
    Access.set_enabled(true)
    restart(%{})
    check(request(@path, token), 404)
    restart(@proxy)
    check(request(@path, token), 200)
    restart(Map.put(@proxy, "API_FORCE_DISABLE", "true"))
    check(request(@path, token), 404)
    assert {:error, :forced_off} = Access.set_enabled(true)
    restart(@proxy)
    check(request(@path, token), 404)
  end

  test "losing the last environment key persists off on startup" do
    boot(Map.put(@proxy, "API_TOKEN_DIGESTS", entry(@token)))
    Access.set_enabled(true)
    restart(%{})
    assert {:error, :no_proxy} = Access.set_enabled(true)
    restart(@proxy)
    assert Access.status().mode == "off"
  end

  test "32 managed credentials coexist with a full environment configuration" do
    entries = Enum.map_join(1..32, ",", fn n -> entry(Base.encode16(<<n::256>>, case: :lower)) end)
    boot(Map.put(@proxy, "API_TOKEN_DIGESTS", entries))
    for i <- 1..32, do: assert({:ok, _, _} = Access.create("client #{i}", ["status:read"]))
    assert {:error, :limit} = Access.create("extra", ["status:read"])
    assert %{env_count: 32, keys: keys} = Access.status()
    assert length(keys) == 32
    collision = %{tokens: [{hd(Repo.all(PinchflatWeb.Api.Key)).digest, ["status:read"]}]}
    assert_raise ArgumentError, fn -> PinchflatWeb.Api.Key.load(collision) end
  end

  test "only one competing rotation succeeds, stale changes and rollback preserve access and quotas" do
    boot(Map.put(@proxy, "API_TOKEN_DIGESTS", entry(@token)))
    {:ok, id, old} = Access.create("phone", ["status:read"])
    Access.set_enabled(true)
    for _ <- 1..60, do: check(request(), 200)
    for _ <- 1..600, do: check(request(@path, "bad"), 401)
    results = 1..2 |> Task.async_stream(fn _ -> Access.rotate(id, 1) end) |> Enum.map(&elem(&1, 1))
    assert [{:ok, ^id, token}] = Enum.filter(results, &match?({:ok, _, _}, &1))
    assert {:error, :stale} in results
    ref = make_ref()
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    :ok = :telemetry.attach(ref, event, &__MODULE__.observe_delete/4, self())
    on_exit(fn -> :telemetry.detach(ref) end)
    assert {:error, :stale} = Access.revoke(id, 1)
    assert_received {:during_delete, nil}
    check(request(@path, token), 200)
    check(request(), 429)
    check(request(@path, old), 429)
    assert {:error, :stale} = Access.rotate("invalid", nil)
    assert {:error, :duplicate_name} = Access.create("phone", ["status:read"])
    check(request(@path, token), 200)
    check(request(), 429)
    check(request(@path, old), 429)
  end

  def observe_delete(_, _, %{query: "DELETE" <> _}, caller), do: send(caller, {:during_delete, Access.config()})
  def observe_delete(_, _, _, _), do: :ok

  test "successful and rejected requests never query SQLite" do
    boot(@proxy)
    {:ok, _, token} = Access.create("phone", ["status:read"])
    Access.set_enabled(true)
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    ref = make_ref()
    :ok = :telemetry.attach(ref, event, &__MODULE__.report_query/4, self())
    on_exit(fn -> :telemetry.detach(ref) end)
    check(request(@path, token), 200)
    check(request(), 401)
    refute_received :sql
    Repo.all(PinchflatWeb.Api.Key)
    assert_received :sql
  end

  def report_query(_, _, _, caller), do: send(caller, :sql)

  for outcome <- [:commit, :rollback] do
    @tag :tmp_dir
    test "startup waits for a pending revocation to #{outcome}", %{tmp_dir: dir} do
      repo =
        start_supervised!(
          {Repo,
           name: nil,
           database: Path.join(dir, "api.db"),
           pool: DBConnection.ConnectionPool,
           pool_size: 1,
           busy_timeout: 5000}
        )

      Repo.put_dynamic_repo(repo)
      Repo.query!("CREATE TABLE api_access (id INTEGER PRIMARY KEY, mode TEXT)")
      Repo.query!("INSERT INTO api_access VALUES (1, 'on')")
      Repo.query!("CREATE TABLE api_keys (id BLOB PRIMARY KEY, name TEXT, generation INTEGER, digest BLOB)")
      Repo.insert!(%PinchflatWeb.Api.Key{name: "phone", digest: :crypto.hash(:sha256, @token)})
      caller = self()

      {:ok, writer} = Exqlite.Sqlite3.open(Path.join(dir, "api.db"))
      on_exit(fn -> Exqlite.Sqlite3.close(writer) end)
      :ok = Exqlite.Sqlite3.execute(writer, "BEGIN IMMEDIATE; DELETE FROM api_keys;")
      assert Repo.aggregate(PinchflatWeb.Api.Key, :count) == 1

      reader =
        Task.async(fn ->
          Repo.put_dynamic_repo(repo)
          send(caller, :starting)
          {:ok, _} = Access.init({:boot, @proxy})
          send(caller, :published)

          receive do
            :stop -> :ok
          end
        end)

      assert_receive :starting, 2000
      refute_receive :published, 150
      check(request(), 404)
      :ok = Exqlite.Sqlite3.execute(writer, unquote(if outcome == :commit, do: "COMMIT", else: "ROLLBACK"))
      assert_receive :published, 2000
      check(request(), unquote(if outcome == :commit, do: 404, else: 200))
      send(reader.pid, :stop)
      Task.await(reader)
    end
  end

  test "an interrupted publication cannot reopen a committed rotation" do
    owner = boot(@proxy)
    {:ok, id, old} = Access.create("phone", ["status:read"])
    Access.set_enabled(true)
    pause_publication()
    caller = self()

    spawn(fn ->
      catch_exit(Access.rotate(id, 1))
      send(caller, :interrupted)
    end)

    assert_receive {:committed, ^owner}, 2000
    assert Repo.get!(PinchflatWeb.Api.Key, id).generation == 2
    check(request(@path, old), 404)
    Process.exit(owner, :kill)
    assert_receive :interrupted, 2000
    stop_supervised!(Access)
    boot(@proxy)
    check(request(@path, old), 401)
    assert [%{generation: 2}] = Access.status().keys
    assert {:ok, ^id, new} = Access.rotate(id, 2)
    check(request(@path, new), 200)
  end

  test "revocation and shutdown deny fresh requests before publication" do
    owner = boot(Map.put(@proxy, "API_TOKEN_DIGESTS", entry(@token)))
    {:ok, id, token} = Access.create("phone", ["status:read"])
    Access.set_enabled(true)
    pause_publication()
    revoke = Task.async(fn -> Access.revoke(id, 1) end)
    assert_receive {:committed, ^owner}, 2000
    check(request(@path, token), 404)
    send(owner, :publish)
    assert {:ok, ^id} = Task.await(revoke)
    check(request(@path, token), 401)
    pause_publication()
    disable = Task.async(fn -> Access.set_enabled(false) end)
    assert_receive {:committed, ^owner}, 2000
    check(request(), 404)
    send(owner, :publish)
    assert {:ok, "off"} = Task.await(disable)
    check(request(), 404)
  end

  defp pause_publication do
    ref = make_ref()
    :ok = :telemetry.attach(ref, [:pinchflat, :api, :committed], &__MODULE__.pause/4, {ref, self()})
    on_exit(fn -> :telemetry.detach(ref) end)
  end

  def pause(_, _, _, {ref, caller}) do
    :telemetry.detach(ref)
    send(caller, {:committed, self()})

    receive do
      :publish -> :ok
    after
      5000 -> exit(:timeout)
    end
  end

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
