# REST API

The API is off by default. So far you can use `GET /api/v1/status` to check that Pinchflat+ is responding and your key works. It returns `{"status":"ok","api_version":1}`. Your browser login and podcast links don't grant API access.

This is the only REST endpoint available. It doesn't report download progress or disk space. For a container health check, use `/healthcheck` instead.

## Upgrading from multiple keys

Back up your config and database before upgrading. This release removes all managed keys and turns API access off. Remove `API_TOKEN_DIGESTS`, `API_PROXY_IP` and `API_BASE_URL` from Compose. Generate a new key in Settings and update each client. You can keep your reverse proxy.

Rolling back the migration leaves access off and recreates an empty key list. To recover previous keys, stop the app and restore the matching database backup with the old image. Restoring a backup can bring back revoked keys, so check access before reconnecting clients.

## Set up in Settings

Open **Config > Settings** and scroll to **API Access**. There's one API key per instance, and you don't need any extra environment variables for localhost, LAN, Tailscale, Docker networks, or reverse proxies.

1. Click **Generate API key**. This creates the key and turns API access on.
2. Copy the key into your client's secret store before leaving the page. Pinchflat+ only stores its SHA-256 digest in SQLite, so you'll only see the plaintext key once.
3. Use **Disable API** or **Enable API** to pause or resume access without replacing the key.
4. Use **Regenerate key** to replace the key immediately. Any app using the old key stops working. If you regenerate while the API is off, it stays off until you enable it.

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

## Response codes and rate limits

| Response | Meaning                                                                                                        |
| -------- | -------------------------------------------------------------------------------------------------------------- |
| `200`    | Success. Returns `{"status":"ok","api_version":1}`.                                                            |
| `400`    | Query parameters were sent with a valid key. Remove them and retry.                                            |
| `401`    | Missing, invalid, duplicate, or conflicting credentials. Returns `WWW-Authenticate: Bearer realm="pinchflat"`. |
| `404`    | API access is off, or the method or path doesn't match `GET /api/v1/status` exactly.                           |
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

To test the setup locally, run `bash tooling/api_smoke.sh` from the repo root on Linux with Docker, OpenSSL, Python 3, and curl installed. It builds the release and exercises default access, Basic Auth, a sibling container, a Caddy reverse proxy, key regeneration, persistence across restarts, and log redaction.
