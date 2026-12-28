# MIX_ENV=test mix run --no-start tooling/sqlite_contention.exs
# Use an isolated file and the same Ecto adapter as production. Never open the app database.
defmodule ContentionBench do
  defmodule Repo do
    use Ecto.Repo, otp_app: :pinchflat, adapter: Ecto.Adapters.SQLite3
  end

  def run(pool_size, delay) do
    db = Path.join(System.tmp_dir!(), "pinchflat-bench-#{Ecto.UUID.generate()}.db")
    {:ok, conn} = Exqlite.Sqlite3.open(db)
    :ok = Exqlite.Sqlite3.execute(conn, "PRAGMA journal_mode=WAL")
    :ok = Exqlite.Sqlite3.close(conn)
    {:ok, pid} = Repo.start_link(database: db, pool_size: pool_size, journal_mode: :wal, log: false)

    try do
      Repo.query!("CREATE TABLE jobs (id INTEGER PRIMARY KEY, state TEXT)")
      Repo.query!("INSERT INTO jobs VALUES (1, 'available')")
      {elapsed, samples} = :timer.tc(fn -> workload(delay) end)
      errors = Enum.frequencies(for {_, _, status} <- samples, status != :ok, do: status)
      reads = for {:read, us, :ok} <- samples, do: us
      p95 = reads |> Enum.sort() |> Enum.at(ceil(length(reads) * 0.95) - 1)

      IO.puts(
        "pool=#{pool_size} hold_ms=#{delay} elapsed_ms=#{div(elapsed, 1000)} " <>
          "errors=#{inspect(errors)} requests=#{length(samples)} read_p95_us=#{p95 || "n/a"}"
      )
    after
      Supervisor.stop(pid)
      for suffix <- ["", "-wal", "-shm"], do: File.rm(db <> suffix)
    end
  end

  defp workload(delay) do
    1..12
    |> Task.async_stream(
      fn worker ->
        kind = if worker <= 8, do: :write, else: :read

        for _ <- 1..40 do
          {us, status} = :timer.tc(fn -> query(kind, delay) end)
          {kind, us, status}
        end
      end,
      max_concurrency: 12,
      timeout: 60_000
    )
    |> Enum.flat_map(fn {:ok, samples} -> samples end)
  end

  defp query(kind, delay) do
    case kind do
      :read ->
        Repo.query!("SELECT count(*) FROM jobs WHERE state = 'available'")

      :write ->
        {:ok, _} =
          Repo.transaction(fn ->
            Repo.query!("INSERT INTO jobs (state) VALUES ('available')")
            if delay > 0, do: Process.sleep(delay)
          end)
    end

    :ok
  rescue
    error in [Exqlite.Error, DBConnection.ConnectionError] -> Exception.message(error)
  end
end

Application.ensure_all_started(:ecto_sqlite3)
for delay <- [0, 8], size <- [5, 2, 1], do: ContentionBench.run(size, delay)
