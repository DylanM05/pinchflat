# REST API

The API is off by default. Use `GET /api/v1/status` to check that Pinchflat+ is responding and your key works. It returns `{"status":"ok","api_version":1}`. Your browser login and podcast links don't grant API access.

If you're already using a single key, upgrading keeps its permissions. Queue access starts off. For a container health check, use `/healthcheck` instead.

## Upgrading from multiple keys

Back up your config and database before upgrading. This release removes all managed keys and turns API access off. Remove `API_TOKEN_DIGESTS`, `API_PROXY_IP` and `API_BASE_URL` from Compose. Generate a new key in Settings and update each client. You can keep your reverse proxy.

Rolling back the migration leaves access off and recreates an empty key list. To recover previous keys, stop the app and restore the matching database backup with the old image. Restoring a backup can bring back revoked keys, so check access before reconnecting clients.

## Set up in Settings

Open **Config > Settings** and scroll to **API Access**. There's one API key per instance, and you don't need any extra environment variables for localhost, LAN, Tailscale, Docker networks, or reverse proxies.

1. Leave both boxes unchecked for status only. You can allow the new key to read sources and profiles, the download queue, or both. Click **Generate API key**. This creates the key and turns API access on.
2. Copy the key into your client's secret store before leaving the page. Pinchflat+ only stores its SHA-256 digest in SQLite, so you'll only see the plaintext key once.
3. Use **Disable API** or **Enable API** to pause or resume access without replacing the key.
4. To change permissions, choose access for the new key and click **Regenerate key**. The boxes start unchecked each time. Select every permission you want to keep. Settings shows what the current key can read next to its number. Disabling and enabling access keeps the current permissions. Any app using the old key stops working. If you regenerate while the API is off, it stays off until you enable it.

Anyone who can open Settings can replace the key. Set `BASIC_AUTH_USERNAME` and `BASIC_AUTH_PASSWORD` to protect the UI. Plain HTTP sends keys and passwords unencrypted. Use HTTPS outside trusted networks and keep credentials out of proxy logs.

## Send requests

Send the key in either the `X-Api-Key` header or the `Authorization: Bearer` header, never both at once and never in query parameters or cookies.

```bash
read -rsp 'API key: ' key; echo
printf 'X-Api-Key: %s\n' "$key" | curl --fail-with-body --header @- http://127.0.0.1:8945/api/v1/status
unset key
```

You can also use `Authorization: Bearer`:

```bash
read -rsp 'API key: ' key; echo
printf 'Authorization: Bearer %s\n' "$key" | curl --fail-with-body --header @- http://127.0.0.1:8945/api/v1/status
unset key
```

API requests run before Phoenix logging, body parsing, and session handling. Both credential headers are stripped immediately so the key stays out of logs, sessions, and query parsers.

## Sources and profiles

Use the same header as the status request. Only keys issued with source and profile access can use these routes. All three are read-only.

| Request                  | Response                                                                                                                                                                         |
| ------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `GET /api/v1/sources`    | A page of sources with `id`, `name` (custom name), `type` (channel or playlist), `profile_id` and `download_media`.                                                              |
| `GET /api/v1/sources/42` | One source with the fields above plus `index_frequency_minutes`, `last_indexed_at`, `min_duration_seconds`, `max_duration_seconds` and `stats`. Replace `42` with the source ID. |
| `GET /api/v1/profiles`   | A page of media profiles with `id` and `name`. Match the ID to a source's `profile_id`.                                                                                          |

Unset values return `null`. The last scan time is in UTC. `stats.indexed` counts all media records for that source. `stats.downloaded` counts those with a recorded media path, without checking files on disk. Results skip sources and profiles pending deletion, including sources whose profile is pending deletion.

Lists return up to 50 items by default, ordered by increasing ID. For example, `GET /api/v1/sources?limit=1` might return

```json
{
  "items": [
    { "id": 42, "name": "Workshop", "type": "channel", "profile_id": 3, "download_media": true }
  ],
  "next_cursor": 42
}
```

Request `/api/v1/sources?limit=1&cursor=42` for the next page. The cursor is the last ID returned when more items exist. Stop when `next_cursor` is `null`. Each page reflects the current library.

Use plain positive decimal IDs and cursors up to 9223372036854775807, without leading zeros. The limit is 1 to 100. Only lists accept query parameters. Keep the query within 64 bytes and avoid repeated or encoded parameters.

## Download queue

Select **Allow the new key to read the download queue** when generating or replacing your key. This lets a dashboard show active downloads without giving it access to the sources and profiles endpoints.

```bash
read -rsp 'API key: ' key; echo
printf 'X-Api-Key: %s\n' "$key" | curl --fail-with-body --header @- 'http://127.0.0.1:8945/api/v1/queue?limit=1'
unset key
```

For example, `GET /api/v1/queue?limit=1` might return

```json
{
  "items": [
    {
      "id": 318,
      "media_id": 97,
      "source_id": 42,
      "title": "Building a home server",
      "state": "executing",
      "scheduled_at": "2027-01-01T12:00:00Z"
    }
  ],
  "next_cursor": 318,
  "paused": false
}
```

- `id` identifies the job. Two jobs can download the same video. `media_id` and `source_id` are local database IDs. `scheduled_at` is the scheduled time in UTC.
- Jobs can be `available`, `executing`, `scheduled` or `retryable`. The list skips `available` jobs that have used all their attempts, jobs without a matching task and video, and sources or profiles marked for deletion.
- `paused` tells you whether the local worker queue has paused starting new downloads. Changes can take a moment to show up. Running jobs can continue. If the dispatcher is unavailable, this value is `null`, even on an empty page.

Use the same pagination rules as sources and profiles (50 jobs by default, 100 max). For the next page, request `/api/v1/queue?limit=1&cursor=318`. Stop when `next_cursor` is `null`. Pages show live jobs in ascending job ID order, regardless of priority. Jobs can enter or leave between requests.

## Response codes and rate limits

| Response | Meaning                                                                                                        |
| -------- | -------------------------------------------------------------------------------------------------------------- |
| `200`    | Success. See the response for each route above.                                                                |
| `400`    | Invalid source ID or query parameters.                                                                         |
| `401`    | Missing, invalid, duplicate, or conflicting credentials. Returns `WWW-Authenticate: Bearer realm="pinchflat"`. |
| `403`    | This key lacks permission for the requested route.                                                             |
| `404`    | API access is off, the route is unknown, or the source is missing.                                             |
| `429`    | Rate limit reached. Wait for `Retry-After` seconds (`60`).                                                     |

The active key gets 60 requests per minute per instance. Rejected requests share a separate allowance of 600 per minute. Toggling access off and on keeps the current quota, and regenerating the key gives the new key a fresh quota.

## Emergency disable

Set `API_FORCE_DISABLE=true` and recreate the container to turn access off and lock key controls. Removing the override and recreating the container unlocks Settings. Access stays off until you enable it.

## Disable from the CLI

To turn API access off from a running container without opening the UI:

```sh
docker compose exec pinchflat /app/bin/pinchflat rpc 'IO.inspect(PinchflatWeb.Api.Access.set_enabled(false))'
```

## Smoke test

To test the setup locally, run `bash tooling/api_smoke.sh` from the repo root on Linux with Docker, OpenSSL, Python 3, and curl installed. It builds the release and exercises default access, Basic Auth, a sibling container, a Caddy reverse proxy, key regeneration, library and queue permissions, persistence across restarts, and log redaction.
