# Configuration and maintenance

I used `pinchflat` as the service name in the [Compose example](../README.md#quick-start-with-docker-compose). If yours is different, just swap it out in the commands below. After changing an environment variable, run `docker compose up -d pinchflat`.

## Remote access

If youre opening Pinchflat+ on your phone, `127.0.0.1` points back to your phone. The [Compose port](https://docs.docker.com/engine/network/port-publishing/) only listens on the Docker host. Use an HTTPS reverse proxy with WebSocket support. If the proxy runs directly on the host it can forward requests to `http://127.0.0.1:8945`.

To add a login, put this under the `pinchflat` service. Set `BASIC_AUTH_USERNAME` and `BASIC_AUTH_PASSWORD` in your shell or a private `.env` file. If either one is blank, the app wont ask you to log in. This example makes Compose catch that before it starts.

```yaml
environment:
  BASIC_AUTH_USERNAME: ${BASIC_AUTH_USERNAME:?Set a username}
  BASIC_AUTH_PASSWORD: ${BASIC_AUTH_PASSWORD:?Set a password}
```

If you serve the app under a prefix such as `/pinchflat`, set `BASE_ROUTE_PATH` to that prefix and configure the proxy to strip it before forwarding.

## REST API

The REST API is off by default. Follow the [API setup guide](api.md) to check `GET /api/v1/status` through a dedicated HTTPS proxy. The browser login above and the YouTube key for Fast Indexing are separate.

To generate keys in [Settings](api.md#manage-keys-in-settings), configure the browser login and a private HTTPS proxy first. For Docker-managed tokens, set `API_PROXY_IP` and `API_TOKEN_DIGESTS` together. You can set the proxy IP on its own before adding keys. Omit unused entries instead of leaving them blank. See [emergency shutdown and recovery](api.md#emergency-shutdown-and-recovery) before restoring a backup.

## Environment variables

You dont need to set any of these to get started. The paths are inside the container.

| Variable                    | Default                         | Purpose                                                                                               |
| --------------------------- | ------------------------------- | ----------------------------------------------------------------------------------------------------- |
| `TZ`                        | `UTC`                           | IANA time zone, such as `America/New_York`. `TIMEZONE` takes precedence if set.                       |
| `TZ_DATA_PATH`              | `/config/extras/elixir_tz_data` | Writable directory for time zone data.                                                                |
| `UMASK`                     | `022`                           | File creation mask.                                                                                   |
| `LOG_LEVEL`                 | `info`                          | Set `LOG_LEVEL=debug` to see commands and their output when troubleshooting.                          |
| `API_TOKEN_DIGESTS`         | Unset                           | Comma-separated [token digests and scopes](api.md#create-a-token). Up to 32 clients.                  |
| `API_BASE_URL`              | Unset                           | HTTPS address to copy from Settings, including the prefix and `/api/v1`.                              |
| `API_FORCE_DISABLE`         | Unset                           | Set to `true` to save Off for all API keys and prevent re-enabling access.                            |
| `API_PROXY_IP`              | Unset                           | Exact IP address of the [HTTPS proxy](api.md#run-behind-https) as seen by Pinchflat+.                 |
| `MIN_FREE_SPACE_GB`         | Unset                           | [Pause downloads](#pause-downloads-when-space-runs-low) at or below this many free GiB.               |
| `YT_DLP_WORKER_CONCURRENCY` | `2`                             | Default workers per yt-dlp queue when the separate worker limits below aren't set.                    |
| `YT_DLP_DOWNLOAD_WORKERS`   | Unset                           | Limit for concurrent download yt-dlp commands, from 1 to 64.                                          |
| `YT_DLP_BACKGROUND_WORKERS` | Unset                           | Shared limit for scans, metadata, updates, and login checks, from 1 to 64.                            |
| `TEMP_DOWNLOAD_PATH`        | Unset                           | Absolute path for temporary downloads. Mount a writable local directory separately from `/downloads`. |
| `DATABASE_PATH`             | `/config/db/pinchflat.db`       | SQLite database file.                                                                                 |
| `DATABASE_POOL_SIZE`        | `5`                             | SQLite connections, from 1 to 5. Fewer connections can reduce contention.                             |
| `DATABASE_CACHE_SIZE_KIB`   | `64000`                         | SQLite page cache target per connection in KiB. Use a positive whole number.                          |
| `DATABASE_TIMEOUT_MS`       | `15000`                         | Operation timeout in milliseconds. SQLite lock waits are separate.                                    |
| `JOURNAL_MODE`              | `wal`                           | SQLite journal mode. Back up the database before changing it.                                         |
| `ENABLE_RESOURCE_LOG`       | Unset                           | Set to `true` to [record resource usage](#resource-usage).                                            |

If you want any of these three turned off, leave them out entirely. Even `false` turns them on.

- `EXPOSE_FEED_ENDPOINTS` bypasses Basic authentication for podcast feeds, images, and media streams.
- `ENABLE_IPV6` binds the app to IPv6.
- `ENABLE_PROMETHEUS` enables Prometheus metrics.

## Thumbnails

If you want the cover art in the file without a separate JPEG next to it, turn on Embed Thumbnail and turn off Download Thumbnail in your media profile. If you want both, leave both on.

On Linux, Pinchflat+ can reuse the embedded JPEG from a new download for its own library. If it can't read the artwork or you're using a custom yt-dlp config, it fetches the thumbnail separately. You don't need to download your existing files again.

## Checking your YouTube API key

To see whether Fast Indexing is using your [YouTube API key](https://github.com/DylanM05/pinchflat-plus/wiki/Generating-a-YouTube-API-key), set `LOG_LEVEL=debug`. In Compose, add `LOG_LEVEL: debug` under `environment` for the `pinchflat` service and run `docker compose up -d pinchflat`.

After the next fast scan, run `docker compose logs pinchflat` and look for `Fetching recent media IDs from YouTube API`. If you also see `YouTube API request failed`, check your Google Cloud project and key restrictions.

Once you're done, put `LOG_LEVEL` back the way it was and run `docker compose up -d pinchflat` again.

## Library storage

Click **Library size** on Home. The bar at the top shows the five largest sources and groups the rest under **Other**. The list below includes every source with downloads, largest first. Click a source or its profile to open it.

Switch to **Media profiles** to group downloads by the profile each source uses now. If you change a source's profile, its existing videos count toward the new profile too.

Each percentage uses the whole library, even on later pages. Pinchflat+ adds up recorded video sizes without scanning your drive. Videos with unknown sizes still count toward the video total, but they're left out of the size and percentages. Thumbnails, sidecar files and temporary downloads aren't included either.

If you're trying to keep the drive from filling up, [set a free space limit](#pause-downloads-when-space-runs-low). That uses the space left on the drive.

## Pause downloads when space runs low

Set `MIN_FREE_SPACE_GB` under the Pinchflat+ service in Compose and recreate the container.

```yaml
environment:
  MIN_FREE_SPACE_GB: '10'
```

At 10 GiB free or less, Pinchflat+ pauses active downloads, FFmpeg and staged copies. New downloads wait too. Free up space and they resume once every checked drive is above 10 GiB. If you paused the queue yourself, new downloads still wait for you to resume it.

Pinchflat+ checks the media directory, `TEMP_DOWNLOAD_PATH` if set, and the nearest existing folder for known download, repair and staged copy paths. If yt-dlp changes the destination at runtime, a separate mount under that path can go undetected. Make sure those directories are accessible. If a check fails, downloads wait. The queue shows the pause and Apprise can notify you when it starts and ends.

Leave some room for writes between checks. Pinchflat+ checks about once a second during downloads. A long pause can time out a connection and cause a retry. Paused downloads keep their worker slots and temporary files. If the download controller crashes, a separate process stops its writers. If Pinchflat+ cannot confirm cleanup, it holds that slot until you restart the container.

To turn this off, remove `MIN_FREE_SPACE_GB` and recreate the container. It's off by default and requires the Linux image.

## Limiting yt-dlp

If downloads and scans running together use too much RAM, you can cap downloads and background work separately. Add this under the `pinchflat` service in your Compose file. If you already have an `environment` section, just add the two lines there.

```yaml
environment:
  YT_DLP_DOWNLOAD_WORKERS: '2'
  YT_DLP_BACKGROUND_WORKERS: '1'
```

Run `docker compose up -d pinchflat` to apply it. With those values, Pinchflat+ runs up to two downloads and one background task at the same time, for at most three yt-dlp commands at once.

`YT_DLP_DOWNLOAD_WORKERS` covers video downloads, audio downloads, quality upgrades, and download sidecars. `YT_DLP_BACKGROUND_WORKERS` covers channel scans, playlist indexing, metadata, yt-dlp updates, interactive source lookups, and login checks.

The two pools don't borrow from each other, so long downloads won't block scans, updates, or login checks. Inside the background pool, login checks, yt-dlp updates, and adding a new source jump ahead of routine scans when the next slot opens. A login check still has a 30-second total timeout including wait time, so if it comes back inconclusive while a slow scan is running, try again once the scan finishes. Version checks don't count against either limit.

Each setting is optional on its own. Leaving either one unset keeps `YT_DLP_WORKER_CONCURRENCY`, which defaults to `2`, for those queues. To remove the limits, delete the variables and run `docker compose up -d pinchflat` again.

## SQLite maintenance

The first time you start Pinchflat+ after upgrading, SQLite may take a bit longer to build the indexes for same-day video numbering and the download queue. This happens automatically. You don't need to rescan your sources or clear the queue.

Your downloads can go on a network share. Keep the database on a local drive since [SQLite WAL](https://www.sqlite.org/wal.html) doesnt support network filesystems.

If you deleted a bunch of videos and the database is still the same size, thats normal. SQLite reuses the space. Run `docker compose exec pinchflat python3 /app/database.py` to see how much it can reuse. This just gives you a report.

To reclaim space, stop every instance using the database. Allow free space equal to three times the database size. Run the following commands in order, checking that each succeeds before continuing.

```sh
docker compose stop pinchflat
docker compose run --rm --no-deps pinchflat python3 /app/database.py --compact
docker compose start pinchflat
```

If there are free pages, the tool creates and verifies a `.bak` next to the database before compacting it. Check the result before moving the backup off the volume.

## Resource usage

If you're short on RAM, try `DATABASE_CACHE_SIZE_KIB=16000` and recreate the container. SQLite fills each connection's cache as needed. A smaller cache can mean more disk reads, so check how long your scans take. Remove the setting to go back to the default.

If youre trying to figure out why memory usage keeps climbing, set `ENABLE_RESOURCE_LOG=true` and recreate the container. It takes a sample on startup and every five minutes, even when nothing is downloading. It stops at 2,305 samples or 8 MiB. Restarting the container doesnt reset either limit.

After a week, export the log with `docker compose cp pinchflat:/config/logs/resources.jsonl ./resources.jsonl`. Remove the setting and recreate the container before deleting the original.

Samples include queue activity, memory, and Linux cgroup v2 counters where available. CPU usage averages the interval between samples (100% is one core). Disk and network counters are cumulative and may reset on restart. Short-lived processes can finish between samples.

## Build from source

For a local build, including on a Linux ARM64 host, run this from the root of a Pinchflat+ checkout on the target machine.

```sh
docker build -f docker/selfhosted.Dockerfile -t pinchflat-plus:local .
```

Set `image: pinchflat-plus:local` in your Compose file and run `docker compose up -d pinchflat` without pulling. Docker uses the host architecture by default.

To test an upgrade against disposable Docker volumes, run `bash tooling/check_upgrade.sh pinchflat-plus:local` from the checkout. The [upgrade check](../tooling/check_upgrade.sh) seeds a pinned upstream image and checks the saved data across two starts of your build.
