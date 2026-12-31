import Config
require Logger

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/pinchflat start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :pinchflat, PinchflatWeb.Endpoint, server: true
end

config :pinchflat,
  basic_auth_username: System.get_env("BASIC_AUTH_USERNAME"),
  basic_auth_password: System.get_env("BASIC_AUTH_PASSWORD")

arch_string = to_string(:erlang.system_info(:system_architecture))

system_arch =
  cond do
    String.contains?(arch_string, "arm") -> "arm"
    String.contains?(arch_string, "aarch") -> "arm"
    String.contains?(arch_string, "x86") -> "x86"
    true -> "unknown"
  end

database_timeout =
  case Integer.parse(System.get_env("DATABASE_TIMEOUT_MS", "15000")) do
    {ms, ""} when ms > 0 and ms <= 4_294_967_295 -> ms
    _ -> raise ArgumentError, "DATABASE_TIMEOUT_MS must be an integer between 1 and 4294967295"
  end

if size = System.get_env("DATABASE_CACHE_SIZE_KIB") do
  case Integer.parse(size) do
    {kib, ""} when kib in 1..2_147_483_647 ->
      # SQLite treats negative values as KiB and positive values as pages.
      config :pinchflat, Pinchflat.Repo, cache_size: -kib

    _ ->
      raise ArgumentError, "DATABASE_CACHE_SIZE_KIB must be an integer between 1 and 2147483647"
  end
end

config :pinchflat, Pinchflat.Repo,
  timeout: database_timeout,
  load_extensions: [
    Path.join([:code.priv_dir(:pinchflat), "repo", "extensions", "sqlean-linux-#{system_arch}", "sqlean"])
  ]

# Some users may want to increase the number of workers that use yt-dlp to improve speeds
# Others may want to decrease the number of these workers to lessen the chance of an IP ban
{yt_dlp_worker_count, _} = Integer.parse(System.get_env("YT_DLP_WORKER_CONCURRENCY", "2"))

parse_worker_limit = fn env_var ->
  if value = System.get_env(env_var) do
    case Integer.parse(value) do
      {count, ""} when count in 1..64 -> count
      _ -> raise ArgumentError, "#{env_var} must be an integer between 1 and 64"
    end
  end
end

yt_dlp_download_workers = parse_worker_limit.("YT_DLP_DOWNLOAD_WORKERS")
yt_dlp_background_workers = parse_worker_limit.("YT_DLP_BACKGROUND_WORKERS")

if yt_dlp_download_workers, do: config(:pinchflat, :yt_dlp_download_workers, yt_dlp_download_workers)
if yt_dlp_background_workers, do: config(:pinchflat, :yt_dlp_background_workers, yt_dlp_background_workers)

if value = System.get_env("MIN_FREE_SPACE_GB") do
  case Integer.parse(System.get_env("DOWNLOAD_RESERVE_GB", "1")) do
    {gb, ""} when gb > 0 -> config :pinchflat, :download_budget_bytes, gb * 1_073_741_824
    _ -> raise ArgumentError, "DOWNLOAD_RESERVE_GB must be a positive integer"
  end

  case Integer.parse(value) do
    {gb, ""} when gb > 0 -> config :pinchflat, :min_free_bytes, gb * 1_073_741_824
    _ -> raise ArgumentError, "MIN_FREE_SPACE_GB must be a positive integer"
  end
end

download_queue_concurrency = yt_dlp_download_workers || yt_dlp_worker_count
background_queue_concurrency = yt_dlp_background_workers || yt_dlp_worker_count

# Used to set the cron for the yt-dlp update worker. The reason for this is
# to avoid all instances of PF updating yt-dlp at the same time, which 1)
# could result in rate limiting and 2) gives me time to react if an update
# breaks something
%{hour: current_hour, minute: current_minute} = DateTime.utc_now()

config :pinchflat, Oban,
  queues: [
    default: 10,
    fast_indexing: background_queue_concurrency,
    media_collection_indexing: background_queue_concurrency,
    media_fetching: download_queue_concurrency,
    remote_metadata: background_queue_concurrency,
    local_data: 8
  ],
  plugins: [
    # Keep old jobs for 30 days for display in the UI
    {Oban.Plugins.Pruner, max_age: 30 * 24 * 60 * 60},
    {Oban.Plugins.Cron,
     crontab: [
       {"#{current_minute} #{current_hour} * * *", Pinchflat.YtDlp.UpdateWorker},
       {"0 1 * * *", Pinchflat.Downloading.MediaRetentionWorker},
       {"0 2 * * *", Pinchflat.Downloading.MediaQualityUpgradeWorker}
     ]}
  ]

if config_env() == :prod do
  # Various paths. These ones shouldn't be tweaked if running in Docker
  media_path = System.get_env("MEDIA_PATH", "/downloads")
  temp_download_path = System.get_env("TEMP_DOWNLOAD_PATH")

  if temp_download_path not in [nil, ""] and Path.type(temp_download_path) != :absolute do
    raise ArgumentError, "TEMP_DOWNLOAD_PATH must be an absolute path"
  end

  config_path = System.get_env("CONFIG_PATH", "/config")
  db_path = System.get_env("DATABASE_PATH", Path.join([config_path, "db", "pinchflat.db"]))
  log_path = System.get_env("LOG_PATH", Path.join([config_path, "logs", "pinchflat.log"]))
  metadata_path = System.get_env("METADATA_PATH", Path.join([config_path, "metadata"]))
  extras_path = System.get_env("EXTRAS_PATH", Path.join([config_path, "extras"]))
  tmpfile_path = System.get_env("TMPFILE_PATH", Path.join([System.tmp_dir!(), "pinchflat", "data"]))
  # This one can be changed if you want
  tz_data_path = System.get_env("TZ_DATA_PATH", Path.join([extras_path, "elixir_tz_data"]))
  # For running PF as a podcast host on self-hosted environments
  expose_feed_endpoints = String.length(System.get_env("EXPOSE_FEED_ENDPOINTS", "")) > 0
  # For testing alternate journal modes (see issue #137)
  journal_mode = String.to_existing_atom(System.get_env("JOURNAL_MODE", "wal"))

  pool_size =
    case System.get_env("DATABASE_POOL_SIZE", "5") do
      size when size in ~w(1 2 3 4 5) -> String.to_integer(size)
      _ -> raise ArgumentError, "DATABASE_POOL_SIZE must be between 1 and 5"
    end

  # For running PF in a subdirectory via a reverse proxy
  base_route_path = System.get_env("BASE_ROUTE_PATH", "/")
  enable_ipv6 = String.length(System.get_env("ENABLE_IPV6", "")) > 0
  enable_prometheus = String.length(System.get_env("ENABLE_PROMETHEUS", "")) > 0

  config :logger, level: String.to_existing_atom(System.get_env("LOG_LEVEL", "info"))

  config :pinchflat,
    yt_dlp_executable: System.find_executable("yt-dlp"),
    apprise_executable: System.find_executable("apprise"),
    media_directory: media_path,
    temp_download_directory: if(temp_download_path != "", do: temp_download_path),
    metadata_directory: metadata_path,
    extras_directory: extras_path,
    tmpfile_directory: tmpfile_path,
    dns_cluster_query: System.get_env("DNS_CLUSTER_QUERY"),
    expose_feed_endpoints: expose_feed_endpoints,
    # This is configured in application.ex
    timezone: "UTC",
    log_path: log_path,
    resource_log_path:
      if(System.get_env("ENABLE_RESOURCE_LOG") == "true", do: Path.join([config_path, "logs", "resources.jsonl"])),
    base_route_path: base_route_path

  config :tzdata, :data_dir, tz_data_path

  config :pinchflat, Pinchflat.Repo,
    database: db_path,
    pool_size: pool_size,
    journal_mode: journal_mode

  config :pinchflat, Pinchflat.PromEx, disabled: !enable_prometheus

  secret_key_base =
    Pinchflat.SecretKeyBase.resolve(System.get_env("SECRET_KEY_BASE"), System.get_env("RUN_CONTEXT"), config_path)

  config :pinchflat, PinchflatWeb.Endpoint,
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://hexdocs.pm/plug_cowboy/Plug.Cowboy.html
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: if(enable_ipv6, do: {0, 0, 0, 0, 0, 0, 0, 0}, else: {0, 0, 0, 0}),
      port: String.to_integer(System.get_env("PORT") || "4000")
    ],
    url: [path: base_route_path],
    secret_key_base: secret_key_base

  config :pinchflat, :logger, [
    {:handler, :file_log, :logger_std_h,
     %{
       config: %{
         type: :file,
         file: String.to_charlist(log_path),
         filesync_repeat_interval: 5000,
         file_check: 5000,
         max_no_files: 5,
         max_no_bytes: 10_000_000
       },
       formatter: Logger.Formatter.new()
     }}
  ]
end
