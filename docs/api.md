# REST API

The API is off by default. So far you can use `GET /api/v1/status` to check that Pinchflat+ is responding and your token works. It returns `{"status":"ok","api_version":1}`. Your browser login and podcast links don't grant API access.

This is the only REST endpoint available. It doesn't report download progress or disk space. For a local container health check, use `/healthcheck` instead.

## Create a token

Use a different token for each client. Run this in Bash on a trusted machine with OpenSSL.

```bash
token="$(openssl rand -hex 32)"
digest="$(printf '%s' "$token" | openssl dgst -sha256 -r | cut -d' ' -f1)"
export API_TOKEN_DIGESTS="$digest=status:read"
```

Save `$token` in your client's secret store. Pinchflat+ only needs the digest of the 64 lowercase hex characters, with no trailing newline. Keep the token out of URLs, Compose files and logs.

For multiple clients, separate entries with commas. Each entry looks like `digest=status:read`. You can add up to 32. The only permission available right now is `status:read`. A bad entry, duplicate digest or unknown permission stops startup.

## Run behind HTTPS

Here's an API-only example using [Caddy](https://caddyserver.com/docs/caddyfile/directives/reverse_proxy) and a [dedicated Compose network](https://docs.docker.com/compose/how-tos/networking/). It doesn't expose the web UI. Use your existing config and download folders and adjust the user ID. Choose an unused subnet. Only the proxy publishes ports.

```yaml
services:
  pinchflat:
    image: ghcr.io/dylanm05/pinchflat-plus:dev
    user: '1000:1000'
    environment:
      API_TOKEN_DIGESTS: ${API_TOKEN_DIGESTS:?Set API_TOKEN_DIGESTS}
      API_PROXY_IP: '172.30.0.2'
    volumes:
      - ./config:/config
      - ./downloads:/downloads
    networks:
      api:
        ipv4_address: 172.30.0.3
  proxy:
    image: caddy:2
    ports:
      - '80:80'
      - '443:443'
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - caddy_data:/data
    networks:
      api:
        ipv4_address: 172.30.0.2
networks:
  api:
    ipam:
      config:
        - subnet: 172.30.0.0/24
volumes:
  caddy_data:
```

Save this as `Caddyfile`. Replace `api.example.com` with your domain and point it at the proxy. Allow Caddy to obtain a certificate. Use HTTPS from the first request. An HTTP redirect can't protect a token you've already sent.

```caddyfile
api.example.com {
    @status expression `{orig_method} == "GET" && {orig_uri} == "/api/v1/status"`
    handle @status {
        reverse_proxy pinchflat:8945 {
            header_up X-Forwarded-Proto {scheme}
        }
    }
    handle {
        respond 404
    }
}
```

The example uses Docker-managed tokens. On a fresh install you can set just `API_PROXY_IP` and leave out `API_TOKEN_DIGESTS` to start with access disabled. Don't leave an empty value in Compose. Use the proxy's IP on the dedicated network, not the client's IP or a subnet. With `ENABLE_IPV6` set, an IPv4 proxy address also matches its IPv4-mapped IPv6 form.

Keep this network private to the two containers. Pinchflat+ checks the socket peer against `API_PROXY_IP` and requires a single `X-Forwarded-Proto: https` header. Don't trust a shared Docker gateway or publish the backend port. A host proxy can share that gateway address with other processes. For a prefix like `/pinchflat`, match the full original URI `/pinchflat/api/v1/status` and add `uri strip_prefix /pinchflat` inside the matched block before forwarding. Keep any UI routes behind their own authentication.

## Check access

Run `docker compose up -d` with the digest variable set. From the shell where you created the token, run

```bash
printf 'Authorization: Bearer %s\n' "$token" | curl --fail-with-body --header @- https://api.example.com/api/v1/status
unset token
```

### Troubleshooting

| Response | What to check                                                                                                                                         |
| -------- | ----------------------------------------------------------------------------------------------------------------------------------------------------- |
| `200`    | Expect `{"status":"ok","api_version":1}`.                                                                                                             |
| `400`    | Remove query parameters. Send the token in the Authorization header.                                                                                  |
| `401`    | A missing or invalid token returns `WWW-Authenticate: Bearer realm="pinchflat"`. Send the original token, not its digest.                             |
| `403`    | Check the proxy IP, the HTTPS header and the token's `status:read` permission.                                                                        |
| `404`    | Check that the API is enabled and the method and path match exactly. The Caddy example also rejects query strings with 404 before they reach the app. |
| `429`    | Wait for the number of seconds in `Retry-After` before trying again.                                                                                  |

Each token gets 60 requests per minute per instance. Failed authentication and transport checks share a separate allowance of 600 per minute. Once you hit either limit, further requests in that group return 429. Wait 60 seconds before retrying.

Pinchflat+ still checks credentials on every trusted request. Keep access private or limit connections and request rates upstream. The Caddy example only filters routes. API requests skip the usual Phoenix request logs, so keep any proxy logs free of credentials and query strings.

## Rotate or revoke a token

For a Docker-managed token, add the new digest, recreate the container, switch the client, then remove the old digest and recreate again. Keep the same config volume and database. If you're already using Docker tokens, upgrading doesn't change which ones work.

## How access is saved

Pinchflat+ stores the access setting and up to 32 named keys in SQLite, separate from the 32 Docker tokens. Only the digest is saved for each secret. The only permission is `status:read`. Settings controls aren't available in this release.

- **Inherit** is the default. Only Docker tokens work.
- **On** accepts both kinds of keys. It requires a proxy and at least one key. Losing the last key while On saves Off.
- **Off** blocks both kinds of keys across restarts. Creating a key doesn't turn access on.

New requests can briefly return 404 while changes are saved. Existing rate limits survive key changes, but reset when the access process restarts. If a managed key is rotated and you lose the response, check its generation and rotate it again. The old key stays revoked and the replacement can't be displayed again.

## Emergency shutdown and recovery

Set `API_FORCE_DISABLE: 'true'` under `environment` and recreate the container. This saves Off even if Docker tokens are still set and the proxy IP is missing. Removing the override won't turn access back on. Removing just the proxy and Docker tokens suspends access, but restoring the proxy can reactivate managed keys if the saved setting is On.

Close the API route at the proxy before restoring a backup or rolling back. Keep it closed until you've verified access.

- **Restoring a backup:** Start with the override set. A backup can contain revoked keys. Review the keys and revoke any you no longer trust. If the proxy IP is missing, `env_count: nil` means Docker tokens weren't checked. Review `API_TOKEN_DIGESTS` in Compose before enabling access.
- **Rolling back to an older release:** Remove both `API_TOKEN_DIGESTS` and `API_PROXY_IP` before starting the older container. Older releases can ignore the override and may not support the commands below.

Check the saved mode, managed key names and generations from the running container.

```sh
docker compose exec pinchflat /app/bin/pinchflat rpc 'IO.inspect(PinchflatWeb.Api.Access.status())'
```

To revoke a managed key, replace `KEY_ID` and `GENERATION` with the ID and generation you just checked.

```sh
docker compose exec pinchflat /app/bin/pinchflat rpc 'IO.inspect(PinchflatWeb.Api.Access.revoke("KEY_ID", GENERATION))'
```

Remove the override, restore the proxy configuration and recreate the container. When you're ready to enable **all** configured keys, run the following command.

```sh
docker compose exec pinchflat /app/bin/pinchflat rpc 'IO.inspect(PinchflatWeb.Api.Access.set_enabled(true))'
```

## Test the release

To test the setup locally, run `bash tooling/api_smoke.sh` from the repo root on Linux with Docker, OpenSSL, Python 3 and curl installed. It builds the release and uses disposable containers and tokens.
