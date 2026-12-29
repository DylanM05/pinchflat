# Configuration and maintenance

These instructions use the [Compose example](../README.md#quick-start-with-docker-compose) and its `pinchflat` service name. Apply environment changes with `docker compose up -d pinchflat`.

## Remote access

The example [publishes the port on localhost](https://docs.docker.com/engine/network/port-publishing/). For remote access, use an HTTPS reverse proxy with WebSocket support. A proxy running on the Docker host can forward requests to `http://127.0.0.1:8945`.

Set both `BASIC_AUTH_USERNAME` and `BASIC_AUTH_PASSWORD` to nonblank values to enable HTTP Basic authentication. For example, add this under the `pinchflat` service and supply the values in your shell or a private `.env` file.

```yaml
environment:
  BASIC_AUTH_USERNAME: ${BASIC_AUTH_USERNAME:?Set a username}
  BASIC_AUTH_PASSWORD: ${BASIC_AUTH_PASSWORD:?Set a password}
```

If you serve the app under a prefix such as `/pinchflat`, set `BASE_ROUTE_PATH` to that prefix and configure the proxy to strip it before forwarding.

## Environment variables

All settings are optional. Paths refer to locations inside the container.

| Variable                    | Default                         | Purpose                                                                                               |
| --------------------------- | ------------------------------- | ----------------------------------------------------------------------------------------------------- |
| `TZ`                        | `UTC`                           | IANA time zone, such as `America/New_York`. `TIMEZONE` takes precedence if set.                       |
| `TZ_DATA_PATH`              | `/config/extras/elixir_tz_data` | Writable directory for time zone data.                                                                |
| `UMASK`                     | `022`                           | File creation mask.                                                                                   |
| `LOG_LEVEL`                 | `debug`                         | Use `info` for less detail.                                                                           |
| `YT_DLP_WORKER_CONCURRENCY` | `2`                             | Workers **per** yt-dlp queue. Set to `1` to reduce parallel work.                                     |
| `TEMP_DOWNLOAD_PATH`        | Unset                           | Absolute path for temporary downloads. Mount a writable local directory separately from `/downloads`. |
| `DATABASE_PATH`             | `/config/db/pinchflat.db`       | SQLite database file.                                                                                 |
| `DATABASE_POOL_SIZE`        | `5`                             | SQLite connections, from 1 to 5. Fewer connections can reduce contention.                             |
| `DATABASE_TIMEOUT_MS`       | `15000`                         | Operation timeout in milliseconds. SQLite lock waits are separate.                                    |
| `JOURNAL_MODE`              | `wal`                           | SQLite journal mode. Back up the database before changing it.                                         |
| `ENABLE_RESOURCE_LOG`       | Unset                           | Set to `true` to [record resource usage](#resource-usage).                                            |

**Leave the following variables unset to disable them.** Any nonempty value, including `false`, enables the setting.

- `EXPOSE_FEED_ENDPOINTS` bypasses Basic authentication for podcast feeds, images, and media streams.
- `ENABLE_IPV6` binds the app to IPv6.
- `ENABLE_PROMETHEUS` enables Prometheus metrics.

## SQLite maintenance

Keep the database on local storage. [SQLite WAL](https://www.sqlite.org/wal.html) does not support network filesystems. You can mount downloaded media separately.

SQLite reuses freed space. To check how much is reusable, run `docker compose exec pinchflat python3 /app/database.py`. This report is read-only.

To reclaim space, stop every instance using the database. Allow free space equal to three times the database size. Run the following commands in order, checking that each succeeds before continuing.

```sh
docker compose stop pinchflat
docker compose run --rm --no-deps pinchflat python3 /app/database.py --compact
docker compose start pinchflat
```

If there are free pages, the tool creates and verifies a `.bak` next to the database before compacting it. Check the result before moving the backup off the volume.

## Resource usage

Set `ENABLE_RESOURCE_LOG=true` and recreate the container. Pinchflat+ records a sample at startup and every five minutes, even when idle. It stops at 2,305 samples or 8 MiB. Restarts reuse the same file and limits.

After a week, export the log with `docker compose cp pinchflat:/config/logs/resources.jsonl ./resources.jsonl`. Remove the setting and recreate the container before deleting the original.

Samples include queue activity, memory, and Linux cgroup v2 counters where available. CPU usage averages the interval between samples (100% is one core). Disk and network counters are cumulative and may reset on restart. Short-lived processes can finish between samples.

## Build from source

For a local build, including on a Linux ARM64 host, run this from the root of a Pinchflat+ checkout on the target machine.

```sh
docker build -f docker/selfhosted.Dockerfile -t pinchflat-plus:local .
```

Set `image: pinchflat-plus:local` in your Compose file and run `docker compose up -d pinchflat` without pulling. Docker uses the host architecture by default.

To test an upgrade against disposable Docker volumes, run `bash tooling/check_upgrade.sh pinchflat-plus:local` from the checkout. The [upgrade check](../tooling/check_upgrade.sh) seeds a pinned upstream image and checks the saved data across two starts of your build.
