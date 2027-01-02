defmodule PinchflatWeb.ApiTest do
  use Pinchflat.DataCase
  require Logger
  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias PinchflatWeb.Api.Access
  alias PinchflatWeb.Api.Key
  alias PinchflatWeb.Endpoint

  @path "/api/v1/status"

  @tag :tmp_dir
  test "upgrading and rolling back both leave API access off", %{tmp_dir: dir} do
    repo =
      start_supervised!(
        {Repo, name: nil, database: Path.join(dir, "upgrade.db"), pool: DBConnection.ConnectionPool, pool_size: 2}
      )

    Repo.put_dynamic_repo(repo)

    for file <-
          ~w(20270101000000_create_api_keys.exs 20270102000000_simplify_api_access.exs 20270103000000_add_library_reads.exs 20270104000000_add_queue_reads.exs) do
      Code.require_file(file, "priv/repo/migrations")
    end

    migrations = [
      {20_270_101_000_000, Pinchflat.Repo.Migrations.CreateApiKeys},
      {20_270_102_000_000, Pinchflat.Repo.Migrations.SimplifyApiAccess},
      {20_270_103_000_000, Pinchflat.Repo.Migrations.AddLibraryReads},
      {20_270_104_000_000, Pinchflat.Repo.Migrations.AddQueueReads}
    ]

    migrate = fn direction ->
      Ecto.Migrator.run(Repo, migrations, direction, step: 1, dynamic_repo: repo, log: false)
    end

    assert [20_270_101_000_000] = migrate.(:up)
    Repo.query!("UPDATE api_access SET mode = 'on'")
    Repo.query!("INSERT INTO api_keys (id, name, digest) VALUES (randomblob(16), 'legacy', randomblob(32))")
    assert [20_270_102_000_000] = migrate.(:up)
    assert Repo.query!("SELECT mode,key_digest,generation FROM api_access").rows == [["off", nil, 0]]
    digest = :crypto.strong_rand_bytes(32)

    for mode <- ["off", "on"] do
      Repo.query!("UPDATE api_access SET mode = ?, key_digest = ?, generation = 1", [mode, digest])
      assert [20_270_103_000_000] = migrate.(:up)
      assert Repo.query!("SELECT read_library FROM api_access").rows == [[0]]
      Repo.query!("UPDATE api_access SET read_library = 1")
      assert [20_270_104_000_000] = migrate.(:up)
      assert %{mode: ^mode, key_digest: ^digest, generation: 1, read_library: true, read_queue: false} = Key.load()
      assert [20_270_104_000_000] = migrate.(:down)
      assert Repo.query!("SELECT read_library FROM api_access").rows == [[1]]
      assert [20_270_103_000_000] = migrate.(:down)
    end

    assert [20_270_102_000_000] = migrate.(:down)
    assert Repo.query!("SELECT mode FROM api_access").rows == [["off"]]
    assert Repo.query!("SELECT count(*) FROM api_keys").rows == [[0]]
  end

  test "library reads require rotating the key and survive toggles and restart" do
    boot()
    {:ok, :token, old} = Access.generate()

    for path <- ["/api/v1/sources", "/api/v1/sources/1", "/api/v1/profiles"] do
      check(api_key_request(path, old), 403)
      check(bearer_request(path, "invalid"), 401)
    end

    {:ok, :token, token} = Access.regenerate(1, read_library: true)
    check(api_key_request("/api/v1/sources", old), 401)
    Access.set_enabled(false)
    check(api_key_request("/api/v1/sources", token), 404)
    Access.set_enabled(true)
    restart()
    empty = %{"items" => [], "next_cursor" => nil}
    assert check(bearer_request("/api/v1/sources", token), 200) == empty
    {:ok, :token, restricted} = Access.regenerate(2)
    check(api_key_request("/api/v1/sources", restricted), 403)
    check(api_key_request(restricted), 200)
  end

  test "source and profile reads project public fields, counts and deletion visibility" do
    boot()
    {:ok, :token, token} = Access.generate(0, read_library: true)
    s = Pinchflat.SourcesFixtures.source_fixture(%{custom_name: "My channel"})
    profile = Repo.get!(Pinchflat.Profiles.MediaProfile, s.media_profile_id)
    path = "/api/v1/sources/#{s.id}"

    item = %{
      "id" => s.id,
      "name" => "My channel",
      "profile_id" => profile.id,
      "type" => "channel",
      "download_media" => true
    }

    assert check(api_key_request("/api/v1/sources", token), 200) == %{"items" => [item], "next_cursor" => nil}
    assert %{"items" => [%{"name" => _, "id" => _} = p]} = check(bearer_request("/api/v1/profiles", token), 200)
    assert p == %{"id" => profile.id, "name" => profile.name}
    assert check(api_key_request(path, token), 200)["stats"] == %{"indexed" => 0, "downloaded" => 0}
    Pinchflat.MediaFixtures.media_item_fixture(%{source_id: s.id})
    Pinchflat.MediaFixtures.media_item_fixture(%{source_id: s.id, media_filepath: nil})

    assert check(api_key_request(path, token), 200) ==
             Map.merge(item, %{
               "index_frequency_minutes" => 60,
               "last_indexed_at" => nil,
               "min_duration_seconds" => nil,
               "max_duration_seconds" => nil,
               "stats" => %{"indexed" => 2, "downloaded" => 1}
             })

    now = DateTime.utc_now() |> DateTime.truncate(:second)
    Repo.update!(change(profile, marked_for_deletion_at: now))
    check(api_key_request(path, token), 404)
    assert check(api_key_request("/api/v1/sources", token), 200)["items"] == []
    refute p in check(api_key_request("/api/v1/profiles", token), 200)["items"]
    Repo.update!(change(Repo.reload!(profile), marked_for_deletion_at: nil))
    Repo.update!(change(s, marked_for_deletion_at: now))
    check(api_key_request(path, token), 404)
  end

  test "list queries use a single bounded page and the last returned id" do
    boot()
    {:ok, :token, token} = Access.generate(0, read_library: true)
    [first, second, third] = for _ <- 1..3, do: Pinchflat.SourcesFixtures.source_fixture().id
    ref = make_ref()
    :ok = :telemetry.attach(ref, Repo.config()[:telemetry_prefix] ++ [:query], &__MODULE__.report_query/4, self())
    on_exit(fn -> :telemetry.detach(ref) end)

    assert %{"items" => [%{"id" => ^first}, %{"id" => ^second}], "next_cursor" => ^second} =
             check(api_key_request("/api/v1/sources?limit=2", token), 200)

    assert_received :sql
    refute_received :sql

    assert %{"items" => [%{"id" => ^third}], "next_cursor" => nil} =
             check(api_key_request("/api/v1/sources?cursor=#{second}&limit=1", token), 200)

    assert_received :sql
    refute_received :sql
  end

  test "profiles default to 50 rows and share the status rate limit" do
    boot()
    {:ok, :token, token} = Access.generate(0, read_library: true)
    for _ <- 1..51, do: Pinchflat.ProfilesFixtures.media_profile_fixture()
    page = check(api_key_request("/api/v1/profiles", token), 200)
    assert length(page["items"]) == 50
    assert page["next_cursor"] == List.last(page["items"])["id"]
    cursor = page["next_cursor"]
    last = check(bearer_request("/api/v1/profiles?cursor=#{cursor}&limit=100", token), 200)
    assert [%{"id" => id}] = last["items"]
    assert id > cursor
    assert last["next_cursor"] == nil
    for _ <- 1..58, do: check(api_key_request(token), 200)
    check(api_key_request("/api/v1/profiles", token), 429)
    stop_supervised!(Access)
    start_supervised!({Access, force_disable: "true"})
    check(api_key_request("/api/v1/profiles", token), 404)
  end

  test "strict pagination and source IDs reject malformed and oversized input" do
    boot()
    {:ok, :token, token} = Access.generate(0, read_library: true)

    for bad <- ["0", "01", "-1", "+1", "1a", "9223372036854775808", String.duplicate("1", 100)] do
      check(api_key_request("/api/v1/sources/" <> bad, token), 400)
      check(api_key_request("/api/v1/sources?cursor=" <> bad, token), 400)
    end

    for query <- ["limit=101", "limit=0", "limit=2&limit=1", "cursor=1&%63ursor=2", "limit=1&", "foo=1"] do
      check(api_key_request("/api/v1/profiles?" <> query, token), 400)
    end

    check(api_key_request("/api/v1/sources/9223372036854775807", token), 404)
    check(api_key_request("/api/v1/sources/1?limit=1", token), 400)
  end

  @queue "/api/v1/queue"

  test "queue access is independent and only changes with a new key" do
    boot()
    {:ok, :token, old} = Access.generate(0, read_library: true)
    check(api_key_request(@queue, old), 403)
    check(api_key_request(@queue, "bad"), 401)
    {:ok, :token, token} = Access.regenerate(1, read_queue: true)
    check(api_key_request(@queue, old), 401)
    check(api_key_request("/api/v1/sources", token), 403)
    Access.set_enabled(false)
    check(api_key_request(@queue, token), 404)
    Access.set_enabled(true)
    restart()
    assert check(bearer_request(@queue, token), 200) == %{"items" => [], "next_cursor" => nil, "paused" => nil}

    for suffix <- ["?cursor=0", "?limit=101", "?limit=1&limit=2", "?state=available"] do
      check(api_key_request(@queue <> suffix, token), 400)
    end

    check(api_key_request(@queue <> "/", token), 404)
    check(%{api_key_request(@queue, token) | method: "POST"}, 404)
    {:ok, :token, restricted} = Access.regenerate(2)
    check(api_key_request(@queue, restricted), 403)
  end

  defmodule Producer do
    @moduledoc false
    use GenServer

    def start_link(paused),
      do: GenServer.start_link(__MODULE__, paused, name: Oban.Registry.via(Oban, {:producer, "media_fetching"}))

    @impl true
    def init(paused), do: {:ok, paused}
    @impl true
    def handle_call(:check, _, paused), do: {:reply, %{paused: paused}, paused}
  end

  test "queue reports local dispatch independently of the page" do
    boot()
    {:ok, :token, token} = Access.generate(0, read_queue: true)

    for paused <- [true, false] do
      start_supervised!({Producer, paused})
      assert check(api_key_request(@queue, token), 200)["paused"] == paused
      stop_supervised!(Producer)
    end
  end

  defp download(media, changes) do
    {:ok, task} =
      Pinchflat.Downloading.MediaDownloadWorker.kickoff_with_task(media, %{force: true, private: "secret"},
        unique: false
      )

    Repo.get!(Oban.Job, task.job_id) |> change(changes) |> Repo.update!()
  end

  test "queue pages return one row per job even with duplicate or conflicting tasks" do
    boot()
    {:ok, :token, token} = Access.generate(0, read_queue: true)
    media = Pinchflat.MediaFixtures.media_item_fixture(title: "Video", media_filepath: nil)
    other = Pinchflat.MediaFixtures.media_item_fixture()
    mismatch = download(media, args: %{"id" => other.id})
    download(media, args: %{"id" => true})
    first = download(media, state: "executing")
    second = download(media, priority: 5)

    for id <- [other.id, media.id] do
      Repo.insert!(%Pinchflat.Tasks.Task{job_id: first.id, media_item_id: id})
    end

    assert mismatch.id < first.id
    ref = make_ref()
    :ok = :telemetry.attach(ref, Repo.config()[:telemetry_prefix] ++ [:query], &__MODULE__.report_query/4, self())
    on_exit(fn -> :telemetry.detach(ref) end)

    item = %{
      "id" => first.id,
      "media_id" => media.id,
      "source_id" => media.source_id,
      "title" => "Video",
      "state" => "executing",
      "scheduled_at" => DateTime.to_iso8601(first.scheduled_at)
    }

    assert check(api_key_request(@queue <> "?limit=1", token), 200) == %{
             "items" => [item],
             "next_cursor" => first.id,
             "paused" => nil
           }

    assert_received :sql
    refute_received :sql
    Pinchflat.Downloading.DownloadQueue.change_job("prioritize", second.id)
    assert Repo.reload!(second).priority == 0
    assert check(api_key_request(@queue <> "?limit=1", token), 200)["items"] == [item]
    last = check(api_key_request(@queue <> "?cursor=#{first.id}&limit=1", token), 200)
    assert last["next_cursor"] == nil
    assert Enum.map(last["items"], & &1["id"]) == [second.id]
  end

  test "queue includes only active downloads for visible sources and profiles" do
    boot()
    {:ok, :token, token} = Access.generate(0, read_queue: true)
    media = Pinchflat.MediaFixtures.media_item_fixture()

    for changes <- [
          [state: "completed"],
          [state: "cancelled"],
          [state: "discarded"],
          [attempt: 2, max_attempts: 2],
          [queue: "other"],
          [worker: "Other"]
        ] do
      download(media, changes)
    end

    download(media, state: "scheduled")
    download(media, state: "retryable")
    items = fn -> check(api_key_request(@queue, token), 200)["items"] end
    assert Enum.map(items.(), & &1["state"]) == ["scheduled", "retryable"]
    source = Repo.get!(Pinchflat.Sources.Source, media.source_id)
    profile = Repo.get!(Pinchflat.Profiles.MediaProfile, source.media_profile_id)
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    Repo.update!(change(profile, marked_for_deletion_at: now))
    assert items.() == []
    Repo.update!(change(Repo.reload!(profile), marked_for_deletion_at: nil))
    Repo.update!(change(source, marked_for_deletion_at: now))
    assert items.() == []
  end

  defp boot do
    start_supervised!(Access)
  end

  defp restart do
    stop_supervised!(Access)
    boot()
  end

  defp bearer_request(path \\ @path, token) do
    conn(:get, "http://example.test" <> path)
    |> put_req_header("authorization", "Bearer " <> token)
  end

  defp api_key_request(path \\ @path, token) do
    conn(:get, "http://example.test" <> path)
    |> put_req_header("x-api-key", token)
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
    assert get_req_header(response, "x-api-key") == []
    assert get_resp_header(response, "retry-after") == if(status == 429, do: ["60"], else: [])
    assert response.halted
    Jason.decode!(response.resp_body)
  end

  defp duplicate(conn, key, value), do: %{conn | req_headers: [{key, value} | conn.req_headers]}

  test "off by default, requires a key to enable, and generate activates and persists digest only" do
    boot()
    assert %{enabled: false, has_key: false, generation: 0} = Access.status()
    assert {:error, :no_key} = Access.set_enabled(true)
    check(conn(:get, "http://example.test" <> @path), 404)

    assert {:ok, :token, token} = Access.generate(0)
    assert token =~ ~r/^[a-f0-9]{64}$/
    assert %{enabled: true, has_key: true, generation: 1} = status = Access.status()
    refute Map.has_key?(status, :key_digest)
    refute Map.has_key?(status, :digest)

    row = Repo.one!(Key)
    assert row.mode == "on"
    assert row.generation == 1
    assert row.key_digest == :crypto.hash(:sha256, token)

    assert {:error, :already_exists} = Access.generate(0)

    restart()
    assert %{enabled: true, has_key: true, generation: 1} = Access.status()
    assert check(api_key_request(token), 200) == %{"status" => "ok", "api_version" => 1}
    assert check(bearer_request(token), 200) == %{"status" => "ok", "api_version" => 1}
  end

  test "load normalizes unknown modes and clears mode when key_digest is missing" do
    Repo.query!("UPDATE api_access SET mode = 'inherit', key_digest = NULL, generation = 0 WHERE id = 1")
    assert %{mode: "off", key_digest: nil, generation: 0} = Key.load()

    Repo.query!("UPDATE api_access SET mode = 'on', key_digest = NULL, generation = 0 WHERE id = 1")
    assert %{mode: "off", key_digest: nil, generation: 0} = Key.load()
    assert Repo.one!(Key).mode == "off"
  end

  test "works over plain HTTP, with forwarding headers, and from any peer IP" do
    boot()
    {:ok, :token, token} = Access.generate(0)

    for peer <- [
          {127, 0, 0, 1},
          {192, 168, 1, 50},
          {100, 64, 10, 20},
          {203, 0, 113, 5},
          {0, 0, 0, 0, 0, 0xFFFF, 0xAC1E, 2}
        ] do
      for req <- [api_key_request(token), bearer_request(token)] do
        req
        |> put_peer_data(%{address: peer, port: 43_210, ssl_cert: nil})
        |> put_req_header("x-forwarded-for", "198.51.100.7")
        |> put_req_header("x-forwarded-proto", "http")
        |> check(200)
      end
    end
  end

  test "rejects missing, invalid, ambiguous, and non-header credentials and strips both headers" do
    boot()
    {:ok, :token, token} = Access.generate(0)
    wrong = String.duplicate("a", 64)

    check(conn(:get, "http://example.test" <> @path), 401)
    check(conn(:get, "http://example.test" <> @path <> "?apikey=" <> token), 401)
    check(conn(:get, "http://example.test" <> @path <> "?token=" <> token), 401)

    check(
      conn(:get, "http://example.test" <> @path) |> put_req_header("cookie", "token=" <> token),
      401
    )

    check(
      conn(:get, "http://example.test" <> @path) |> put_req_header("authorization", "Basic dGVzdA=="),
      401
    )

    # Both headers sent together are rejected and stripped.
    both =
      api_key_request(token)
      |> put_req_header("authorization", "Bearer " <> token)

    check(both, 401)

    # Duplicate headers are rejected.
    check(duplicate(api_key_request(token), "x-api-key", token), 401)
    check(duplicate(bearer_request(token), "authorization", "Bearer " <> token), 401)

    # Mixed-case header names are stripped.
    mixed = %{conn(:get, "http://example.test" <> @path) | req_headers: [{"X-Api-Key", token}]}
    check(mixed, 200)

    for bad <- ["", wrong, token <> " ", String.upcase(token), String.slice(token, 0, 63), token <> "0"] do
      assert check(api_key_request(bad), 401) == %{"error" => "unauthorized"}
      assert check(bearer_request(bad), 401) == %{"error" => "unauthorized"}
    end
  end

  test "only the canonical GET /api/v1/status route without query params returns 200" do
    boot()
    {:ok, :token, token} = Access.generate(0)
    assert check(api_key_request(token), 200) == %{"status" => "ok", "api_version" => 1}

    for path <- [
          "/API/v1/status",
          "/%61pi/v1/status",
          "/api/v1/./status",
          @path <> ".json",
          @path <> "/",
          "/api/v1",
          "/api/v1/unknown"
        ] do
      check(api_key_request(path, token), 404)
    end

    check(api_key_request(@path <> "?unexpected=1", token), 400)
    check(%{api_key_request(token) | method: "HEAD"}, 404)
    check(%{api_key_request(token) | method: "POST"}, 404)
    assert_raise ArgumentError, fn -> :ets.insert(Access, {:config, nil}) end
    check(api_key_request(token), 200)
  end

  test "rejects malformed bodies before parsing and keeps secrets out of debug logs" do
    boot()
    {:ok, :token, token} = Access.generate(0)

    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :debug)

    logs =
      capture_log([level: :debug], fn ->
        Logger.debug("API capture active")
        check(api_key_request(token), 200)
        check(bearer_request(token), 200)
        check(api_key_request(token <> "x"), 401)

        conn(:post, "http://example.test/api/v1/status?apikey=" <> token, "{invalid")
        |> put_req_header("content-type", "application/json")
        |> check(401)
      end)

    assert logs =~ "API capture active"
    refute logs =~ token
  end

  test "concurrent regenerate race allows only one winner, stale changes preserve access, disable persists, regenerate while disabled stays disabled" do
    boot()
    {:ok, :token, first} = Access.generate(0)

    results = 1..2 |> Task.async_stream(fn _ -> Access.regenerate(1) end) |> Enum.map(&elem(&1, 1))
    assert [{:ok, :token, second}] = Enum.filter(results, &match?({:ok, :token, _}, &1))
    assert {:error, :stale} in results
    assert second != first
    assert %{enabled: true, has_key: true, generation: 2} = Access.status()

    check(api_key_request(first), 401)
    check(api_key_request(second), 200)

    # Stale regeneration fails without touching active key or rate limits.
    assert {:error, :stale} = Access.regenerate(1)
    assert {:error, :stale} = Access.regenerate(0)
    assert {:error, :stale} = Access.regenerate("2")
    check(api_key_request(second), 200)

    # Disable turns off API access and persists across restart.
    assert {:ok, "off"} = Access.set_enabled(false)
    check(api_key_request(second), 404)

    # Regenerating while disabled keeps the API disabled.
    assert {:ok, :token, third} = Access.regenerate(2)
    assert %{enabled: false, has_key: true, generation: 3} = Access.status()
    check(api_key_request(third), 404)

    restart()
    assert %{enabled: false, has_key: true, generation: 3} = Access.status()
    check(api_key_request(third), 404)

    assert {:ok, "on"} = Access.set_enabled(true)
    check(api_key_request(second), 401)
    check(api_key_request(third), 200)
  end

  test "successful and rejected requests never query SQLite" do
    boot()
    {:ok, :token, token} = Access.generate(0)
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    ref = make_ref()
    :ok = :telemetry.attach(ref, event, &__MODULE__.report_query/4, self())
    on_exit(fn -> :telemetry.detach(ref) end)

    check(api_key_request(token), 200)
    check(bearer_request(token), 200)
    check(api_key_request("bad"), 401)
    refute_received :sql

    Repo.one!(Key)
    assert_received :sql
  end

  def report_query(_, _, _, caller), do: send(caller, :sql)

  for outcome <- [:commit, :rollback] do
    @tag :tmp_dir
    test "startup waits for a pending disable to #{outcome}", %{tmp_dir: dir} do
      repo =
        start_supervised!(
          {Repo,
           name: nil,
           database: Path.join(dir, "api.db"),
           pool: DBConnection.ConnectionPool,
           pool_size: 1,
           busy_timeout: 5000}
        )

      token = String.duplicate("ab", 32)
      digest = :crypto.hash(:sha256, token)

      Repo.put_dynamic_repo(repo)

      Repo.query!(
        "CREATE TABLE api_access (id INTEGER PRIMARY KEY, mode TEXT, key_digest BLOB, generation INTEGER, read_library INTEGER DEFAULT 0, read_queue INTEGER DEFAULT 0)"
      )

      Repo.query!("INSERT INTO api_access VALUES (1, 'on', ?1, 1, 0, 0)", [digest])
      caller = self()

      {:ok, writer} = Exqlite.Sqlite3.open(Path.join(dir, "api.db"))
      on_exit(fn -> Exqlite.Sqlite3.close(writer) end)
      :ok = Exqlite.Sqlite3.execute(writer, "BEGIN IMMEDIATE; UPDATE api_access SET mode = 'off' WHERE id = 1;")
      assert Repo.one!(Key).mode == "on"

      reader =
        Task.async(fn ->
          Repo.put_dynamic_repo(repo)
          send(caller, :starting)
          {:ok, _} = Access.init(:boot)
          send(caller, :published)

          receive do
            :stop -> :ok
          end
        end)

      assert_receive :starting, 2000
      refute_receive :published, 150
      check(api_key_request(token), 404)
      :ok = Exqlite.Sqlite3.execute(writer, unquote(if outcome == :commit, do: "COMMIT", else: "ROLLBACK"))
      assert_receive :published, 2000
      check(api_key_request(token), unquote(if outcome == :commit, do: 404, else: 200))
      send(reader.pid, :stop)
      Task.await(reader)
    end
  end

  test "an interrupted publication cannot reopen a committed regeneration" do
    owner = boot()
    {:ok, :token, old} = Access.generate(0)
    pause_publication()
    caller = self()

    spawn(fn ->
      catch_exit(Access.regenerate(1))
      send(caller, :interrupted)
    end)

    assert_receive {:committed, ^owner}, 2000
    assert Repo.one!(Key).generation == 2
    check(api_key_request(old), 404)
    Process.exit(owner, :kill)
    assert_receive :interrupted, 2000

    restart()
    check(api_key_request(old), 401)
    assert %{enabled: true, has_key: true, generation: 2} = Access.status()
    assert {:ok, :token, new} = Access.regenerate(2)
    check(api_key_request(new), 200)
  end

  test "disable and regenerate deny fresh requests before publication" do
    owner = boot()
    {:ok, :token, first} = Access.generate(0)

    pause_publication()
    regen = Task.async(fn -> Access.regenerate(1) end)
    assert_receive {:committed, ^owner}, 2000
    check(api_key_request(first), 404)
    send(owner, :publish)
    assert {:ok, :token, second} = Task.await(regen)
    check(api_key_request(first), 401)
    check(api_key_request(second), 200)

    pause_publication()
    disable = Task.async(fn -> Access.set_enabled(false) end)
    assert_receive {:committed, ^owner}, 2000
    check(api_key_request(second), 404)
    send(owner, :publish)
    assert {:ok, "off"} = Task.await(disable)
    check(api_key_request(second), 404)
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

  test "concurrent requests cannot overspend the 60/min key allowance" do
    boot()
    {:ok, :token, token} = Access.generate(0)

    statuses =
      1..100
      |> Task.async_stream(fn _ -> Endpoint.call(api_key_request(token), Endpoint.init([])).status end,
        max_concurrency: 16
      )
      |> Enum.frequencies()

    assert statuses == %{{:ok, 200} => 60, {:ok, 429} => 40}
  end

  test "quotas are isolated, preserved across disable/enable, refreshed after regenerate, and reset periodically" do
    pid = boot()
    {:ok, :token, first} = Access.generate(0)

    for _ <- 1..60, do: check(api_key_request(first), 200)
    check(api_key_request(first), 429)

    # Rejected requests still use their own 600/min counter.
    check(api_key_request("bad"), 401)

    # Toggling Off/On preserves the active key's exhausted quota.
    assert {:ok, "off"} = Access.set_enabled(false)
    assert {:ok, "on"} = Access.set_enabled(true)
    check(api_key_request(first), 429)

    # Exhaust the rejected counter; regenerating gives the new key a fresh 60/min quota
    # while keeping the 600/min rejected counter exhausted.
    for _ <- 1..599, do: check(api_key_request("bad"), 401)
    check(api_key_request("bad"), 429)

    {:ok, :token, second} = Access.regenerate(1)
    check(api_key_request(second), 200)
    check(api_key_request("bad"), 429)

    assert :ets.info(Access, :size) == 1
    send(pid, :reset)
    :sys.get_state(pid)
    check(api_key_request(second), 200)
    check(api_key_request("bad"), 401)
  end
end
