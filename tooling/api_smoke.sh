#!/usr/bin/env bash
set -euo pipefail

tmp=$(mktemp -d)
net="api-test-$(openssl rand -hex 8)"
app="$net-app"
proxy="$net-proxy"
cleanup() {
  docker rm -fv "$app" "$proxy" >/dev/null 2>&1 || true
  docker volume rm "$net-config" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  docker image rm "$net" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

docker build -f docker/selfhosted.Dockerfile -t "$net" .
docker network create "$net"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
  -addext subjectAltName=DNS:localhost -keyout "$tmp/key.pem" -out "$tmp/cert.pem"

# Exercise the documented matcher both at the root and under a prefix.
sed -n '/^```caddyfile$/,/^```$/p' docs/api.md | sed '1d;$d' > "$tmp/site"
sed 's|^api.example.com {|https://localhost {\n    tls /etc/caddy/cert.pem /etc/caddy/key.pem|' \
  "$tmp/site" > "$tmp/Caddyfile"
sed -e 's|^api.example.com {|https://localhost:8443 {\n    tls /etc/caddy/cert.pem /etc/caddy/key.pem|' \
  -e 's|/api/v1/status|/pinchflat/api/v1/status|' \
  -e '/handle @status {/a\        uri strip_prefix /pinchflat' "$tmp/site" >> "$tmp/Caddyfile"

# Serve the documented admin site on a private loopback port for the test.
sed -n '/^admin.example.com {$/,/^}$/p' docs/api.md |
  sed 's|^admin.example.com {|https://localhost:9443 {\n    tls /etc/caddy/cert.pem /etc/caddy/key.pem|;s|192.168.1.0/24|private_ranges|' >> "$tmp/Caddyfile"

docker run -d --name "$proxy" --network "$net" -v "$tmp/Caddyfile:/etc/caddy/Caddyfile:ro" -v "$tmp/key.pem:/etc/caddy/key.pem:ro" \
  -v "$tmp/cert.pem:/etc/caddy/cert.pem:ro" \
  -p 127.0.0.1::443 -p 127.0.0.1::8443 -p 127.0.0.1::9443 caddy:2
ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$proxy")
root="https://localhost:$(docker port "$proxy" 443/tcp | cut -d: -f2)"
prefix="https://localhost:$(docker port "$proxy" 8443/tcp | cut -d: -f2)/pinchflat"
path=/api/v1/status
old=$(openssl rand -hex 32)
new=$(openssl rand -hex 32)
entry() { printf '%s' "$1" | openssl dgst -sha256 -r | awk '{print $1 "=status:read"}'; }

start() {
  docker run -d --name "$app" --network "$net" --network-alias pinchflat "$@" "$net"
  for _ in {1..60}; do
    if docker exec "$app" curl -fs --max-time 2 http://localhost:8945/healthcheck >/dev/null; then
      return
    fi
    sleep 1
  done
  echo 'Pinchflat failed to start' >&2
  exit 1
}

check() {
  local status
  status=$(printf 'Authorization: Bearer %s\n' "$3" | curl -4sS --noproxy localhost --max-time 10 --cacert "$tmp/cert.pem" \
    -H @- -o "$tmp/body" -w '%{http_code}' "${@:4}" "$2")
  echo "$2 returned $status (expected $1)"
  test "$status" = "$1"
  if [[ $status = 200 ]]; then
    python3 -c 'import json,sys; assert json.load(sys.stdin) == {"status":"ok","api_version":1}' < "$tmp/body"
  fi
}

start
check 404 "$root$path" "$old"
docker rm -fv "$app"
docker run -d --name "$app" --network "$net" -e API_PROXY_IP="$ip" -e API_TOKEN_DIGESTS=invalid "$net"
test "$(timeout 60 docker wait "$app")" -gt 0
docker logs "$app" > "$tmp/startup" 2>&1
grep -q 'Invalid API_TOKEN_DIGESTS' "$tmp/startup"
docker rm -fv "$app"

password=$(openssl rand -hex 16)
admin="https://localhost:$(docker port "$proxy" 9443/tcp | cut -d: -f2)/settings/api-access"
start -e API_PROXY_IP="$ip" -e API_BASE_URL="$prefix/api/v1" \
  -e BASIC_AUTH_USERNAME=reader -e BASIC_AUTH_PASSWORD="$password"
check 404 "$root/settings/api-access" "$old"
check 401 "$admin" "$old"
check 404 "$root$path" "$old"
manage() {
  curl -4fsS --noproxy localhost --max-time 10 --cacert "$tmp/cert.pem" \
    -u "reader:$password" -c "$tmp/cookies" -b "$tmp/cookies" "$admin" "$@"
}
manage > "$tmp/form"
grep -Fq "$prefix/api/v1" "$tmp/form"
csrf=$(sed -n 's/.*name="csrf-token" content="\([^"]*\)".*/\1/p' "$tmp/form")
test -n "$csrf"
manage -H "x-csrf-token: $csrf" -d 'action=create&name=dashboard&scope=status:read' > "$tmp/reveal"
key=$(grep -oE 'value="[a-f0-9]{64}"' "$tmp/reveal" | cut -d'"' -f2)
test "${#key}" = 64
check 404 "$root$path" "$key"
manage -H "x-csrf-token: $csrf" -d 'action=enable' >/dev/null
check 200 "$prefix$path" "$key"
# Caddy returns an empty 404. A JSON 404 means the request reached Pinchflat.
for blocked in "$path" /API/v1/status; do
  check 404 "${admin%/settings/api-access}$blocked" "$key"
  test ! -s "$tmp/body"
done
manage -H "x-csrf-token: $csrf" -d 'action=disable' >/dev/null
check 404 "$root$path" "$key"
docker rm -fv "$app"

start -e API_PROXY_IP="$ip" -e API_TOKEN_DIGESTS="$(entry "$old")" \
  -e BASIC_AUTH_USERNAME=reader -e BASIC_AUTH_PASSWORD="$password"
check 200 "$root$path" "$old"
check 200 "$root$path" "$old" -H 'X-Forwarded-Proto: http'
check 200 "$prefix$path" "$old"
check 401 "$root$path" "$new"
check 404 "$root/" "$old"
check 404 "$root$path?unexpected=1" "$old"
test "$(printf 'Authorization: Bearer %s\n' "$old" | docker exec -i "$app" curl -sS --max-time 5 \
  -H @- -o /dev/null -w '%{http_code}' http://localhost:8945/)" = 401
ui=$(docker exec "$app" curl -sS --max-time 5 -u "reader:$password" \
  -o /dev/null -w '%{http_code} %{content_type}' http://localhost:8945/)
[[ $ui == '200 text/html'* ]]
test "$(printf 'Authorization: Bearer %s\n' "$old" | docker exec -i "$app" curl -sS --max-time 5 \
  -H @- -H 'X-Forwarded-Proto: https' -o /dev/null -w '%{http_code}' "http://localhost:8945$path")" = 403
docker rm -fv "$app"

start -e API_PROXY_IP="$ip" -e API_TOKEN_DIGESTS="$(entry "$old"),$(entry "$new")"
check 200 "$root$path" "$old"
check 200 "$root$path" "$new"
docker rm -fv "$app"

# Keep the same database through emergency shutdown and recovery.
start -v "$net-config:/config" -e API_FORCE_DISABLE=true -e API_TOKEN_DIGESTS="$(entry "$new")"
check 404 "$root$path" "$new"
docker rm -fv "$app"
start -v "$net-config:/config" -e API_PROXY_IP="$ip" -e API_TOKEN_DIGESTS="$(entry "$new")"
check 404 "$root$path" "$new"
docker exec "$app" /app/bin/pinchflat rpc '{:ok, "on"} = PinchflatWeb.Api.Access.set_enabled(true)'
check 401 "$root$path" "$old"
check 200 "$root$path" "$new"
