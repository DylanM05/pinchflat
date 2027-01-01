# REST API

The API is off by default. So far you can use `GET /api/v1/status` to check that Pinchflat+ is responding and your token works. It returns `{"status":"ok","api_version":1}`. Your browser login and podcast links don't grant API access.

This is the only REST endpoint available. It doesn't report download progress or disk space. For a local container health check, use `/healthcheck` instead.

## Manage keys in Settings

Open **Config > Settings > API access** through your private HTTPS proxy. If you only see setup instructions, check the proxy IP and [browser login](operations.md#remote-access). Both login fields are required. A bearer token can't manage keys.

1. Click **Manage API keys**. Give each app a name and keep **Read status** selected. That's the only permission available today.
2. Click **Generate key**. Copy the key into the app's secret store before leaving the page. You'll only see it once. Keep it handy for the [test request](#check-access).
3. Click **Enable all keys** when you're ready. This includes any keys configured in Docker. If you see **Docker keys only**, managed keys won't work yet.

**Disable API** blocks both kinds of keys without deleting them. **Regenerate** immediately replaces one key. **Revoke** removes it. If you lose the response, check the version beside its name and regenerate again. Manage Docker keys in Compose.

### Set up a private admin host

The [Caddy example](#run-behind-https) only exposes the status endpoint. Keep that restriction. To manage keys, add a separate site on the same Caddy instance. Use a private hostname, a trusted certificate and a firewall or VPN that limits access to your own devices. Replace the example subnet with your admin network. Only use this example when Caddy sees the real client IP.

```text
admin.example.com {
    @admin {
        remote_ip 192.168.1.0/24
        not path /api /api/*
    }
    handle @admin {
        reverse_proxy pinchflat:8945
    }
    handle {
        respond 404
    }
}
```

Under the Pinchflat+ service's `environment` section, keep `API_PROXY_IP` and add the following. For a new installation using only managed keys, omit the `API_TOKEN_DIGESTS` line from the [Compose example](#run-behind-https). Keep it if you already use Docker tokens.

```yaml
BASIC_AUTH_USERNAME: ${BASIC_AUTH_USERNAME:?Set a username}
BASIC_AUTH_PASSWORD: ${BASIC_AUTH_PASSWORD:?Set a password}
API_BASE_URL: https://api.example.com/api/v1
```

Recreate the container and reload Caddy. The browser login applies to the whole UI. `API_BASE_URL` is optional and only sets the address you can copy. Include any public prefix before `/api/v1` and leave off the trailing slash. It doesn't configure routes or change which proxy is trusted.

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

For Docker keys, run `docker compose up -d` with the digest variable set. For Settings keys, click **Enable all keys**, then run `read -rsp 'API key: ' token; echo` in Bash. Paste the key and press Enter. The key won't appear as you type.

In the same shell, run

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

Pinchflat+ stores the access setting and up to 32 named keys in SQLite, separate from the 32 Docker tokens. Only the digest is saved for each secret. The only permission is `status:read`.

- **Inherit** is the default. Only Docker tokens work.
- **On** accepts both kinds of keys. It requires a proxy and at least one key. Losing the last key while On saves Off.
- **Off** blocks both kinds of keys across restarts. Creating a key doesn't turn access on.

New requests can briefly return 404 while changes are saved. Existing rate limits survive key changes, but reset when the access process restarts. A request that already authenticated can finish.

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
