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

cat > "$tmp/Caddyfile" <<'EOF'
:8080 {
    reverse_proxy pinchflat:8945
}
EOF

docker run -d --name "$proxy" --network "$net" -v "$tmp/Caddyfile:/etc/caddy/Caddyfile:ro" \
  -p 127.0.0.1::8080 caddy:2
proxy_url="http://127.0.0.1:$(docker port "$proxy" 8080/tcp | cut -d: -f2)"
path=/api/v1/status

start() {
  docker run -d --name "$app" --network "$net" --network-alias pinchflat "$@" "$net"
  for _ in {1..60}; do
    if docker exec "$app" curl -fs --max-time 2 http://localhost:8945/healthcheck >/dev/null; then
      return
    fi
    sleep 1
  done
  echo 'Pinchflat failed to start' >&2
  docker logs "$app" >&2 || true
  exit 1
}

check_status() {
  local expected="$1" url="$2"
  shift 2
  local status
  status=$(printf '%s\n' "$@" | curl -4sS --noproxy 127.0.0.1 --max-time 10 -o "$tmp/body" -w '%{http_code}' -H @- "$url")
  echo "request returned $status (expected $expected)"
  test "$status" = "$expected"
  if [[ $status = 200 && $url = *"$path" ]]; then
    python3 -c 'import json,sys; assert json.load(sys.stdin) == {"status":"ok","api_version":1}' < "$tmp/body"
  fi
}

check_sibling() {
  local expected="$1" url="$2"
  shift 2
  local status
  status=$(printf '%s\n' "$@" | docker run -i --rm --network "$net" --entrypoint curl "$net" -sS --max-time 10 \
    -o /dev/stdout -w '\n%{http_code}' -H @- "$url")
  local code
  code=$(printf '%s' "$status" | tail -n1)
  echo "sibling request returned $code (expected $expected)"
  test "$code" = "$expected"
  if [[ $code = 200 ]]; then
    printf '%s' "$status" | sed '$d' | \
      python3 -c 'import json,sys; assert json.load(sys.stdin) == {"status":"ok","api_version":1}'
  fi
}

extract_csrf() {
  python3 -c '
import re, sys
html = sys.stdin.read()
m = re.search(r"<form[^>]*action=\"/settings/api-access\"[^>]*>.*?name=\"_csrf_token\"[^>]*value=\"([^\"]+)\"", html, re.S)
assert m, "CSRF token not found"
print(m.group(1))
'
}

extract_key() {
  python3 -c '
import re, sys
html = sys.stdin.read()
m = re.search(r"aria-label=\"New API key\"[^>]*value=\"([a-f0-9]{64})\"", html)
assert m, "API key not found"
print(m.group(1))
'
}

# 1. Default container (no API env vars, no Basic Auth).
start -v "$net-config:/config" -p 127.0.0.1::8945
app_url="http://127.0.0.1:$(docker port "$app" 8945/tcp | cut -d: -f2)"

check_status 404 "$app_url$path"

# GET /settings works without auth and missing CSRF is rejected with 403.
curl -4fsS --noproxy 127.0.0.1 -c "$tmp/cookies" "$app_url/settings" > "$tmp/settings"
csrf=$(extract_csrf < "$tmp/settings")
test -n "$csrf"

no_csrf=$(curl -4sS --noproxy 127.0.0.1 -b "$tmp/cookies" -o /dev/null -w '%{http_code}' \
  -d 'action=generate&generation=0' "$app_url/settings/api-access")
test "$no_csrf" = 403

# Generate key and verify it is shown once and gone on next GET /settings.
curl -4fsS --noproxy 127.0.0.1 -c "$tmp/cookies" -b "$tmp/cookies" \
  -d "_csrf_token=$csrf&action=generate&generation=0" "$app_url/settings/api-access" > "$tmp/reveal"
key1=$(extract_key < "$tmp/reveal")
test "${#key1}" = 64

curl -4fsS --noproxy 127.0.0.1 -c "$tmp/cookies" -b "$tmp/cookies" "$app_url/settings" > "$tmp/after"
if grep -Fq -f <(printf '%s\n' "$key1") "$tmp/after"; then
  echo 'API key leaked on subsequent GET /settings' >&2
  exit 1
fi

# Verify X-Api-Key and Authorization: Bearer locally, via Caddy proxy, and from sibling container.
check_status 200 "$app_url$path" "X-Api-Key: $key1"
check_status 200 "$app_url$path" "Authorization: Bearer $key1"
check_status 200 "$proxy_url$path" "X-Api-Key: $key1"
check_status 200 "$proxy_url$path" "Authorization: Bearer $key1"
check_sibling 200 "http://pinchflat:8945$path" "X-Api-Key: $key1"
check_sibling 200 "http://pinchflat:8945$path" "Authorization: Bearer $key1"

# Verify rejection of query param, wrong/ambiguous headers, query param on authed request, non-canonical paths.
check_status 401 "$app_url$path?apikey=unused"
check_status 401 "$app_url$path" "X-Api-Key: wrong"
check_status 401 "$app_url$path" "X-Api-Key: $key1" "Authorization: Bearer $key1"
check_status 400 "$app_url$path?unexpected=1" "X-Api-Key: $key1"
check_status 404 "$app_url/API/v1/status" "X-Api-Key: $key1"
check_status 404 "$app_url/api/v1/status/" "X-Api-Key: $key1"
check_status 403 "$app_url/api/v1/queue" "X-Api-Key: $key1"
check_status 403 "$app_url/api/v1/sources" "X-Api-Key: $key1"

# Regenerate key: old returns 401, new returns 200.
csrf=$(extract_csrf < "$tmp/after")
curl -4fsS --noproxy 127.0.0.1 -c "$tmp/cookies" -b "$tmp/cookies" \
  -d "_csrf_token=$csrf&action=regenerate&generation=1&read_library=true&read_queue=true" "$app_url/settings/api-access" > "$tmp/reveal2"
key2=$(extract_key < "$tmp/reveal2")
test "${#key2}" = 64
test "$key2" != "$key1"

check_status 401 "$app_url$path" "X-Api-Key: $key1"
check_status 200 "$app_url$path" "X-Api-Key: $key2"

for route in sources profiles queue; do
  check_status 200 "$app_url/api/v1/$route?limit=1" "X-Api-Key: $key2"
  python3 -c 'import json,sys; page=json.load(sys.stdin); assert len(page["items"]) <= 1 and "next_cursor" in page' < "$tmp/body"
  if [[ $route = queue ]]; then
    python3 -c 'import json,sys; assert "paused" in json.load(sys.stdin)' < "$tmp/body"
  fi
done
check_status 404 "$app_url/api/v1/sources/1" "Authorization: Bearer $key2"

# Disable API and verify it persists across restart on the shared /config volume.
curl -4fsS --noproxy 127.0.0.1 -c "$tmp/cookies" -b "$tmp/cookies" \
  -d "_csrf_token=$csrf&action=disable" "$app_url/settings/api-access" >/dev/null
check_status 404 "$app_url$path" "X-Api-Key: $key2"

docker logs "$app" > "$tmp/logs1" 2>&1
docker rm -fv "$app"

start -v "$net-config:/config" -p 127.0.0.1::8945
app_url="http://127.0.0.1:$(docker port "$app" 8945/tcp | cut -d: -f2)"
check_status 404 "$app_url$path" "X-Api-Key: $key2"

# Re-enable API.
curl -4fsS --noproxy 127.0.0.1 -c "$tmp/cookies2" "$app_url/settings" > "$tmp/settings2"
csrf2=$(extract_csrf < "$tmp/settings2")
curl -4fsS --noproxy 127.0.0.1 -c "$tmp/cookies2" -b "$tmp/cookies2" \
  -d "_csrf_token=$csrf2&action=enable" "$app_url/settings/api-access" >/dev/null
check_status 200 "$app_url$path" "X-Api-Key: $key2"

docker logs "$app" > "$tmp/logs2" 2>&1
docker rm -fv "$app"

# 2. Container with Basic Auth configured on the same volume.
password=$(openssl rand -hex 16)
start -v "$net-config:/config" -e BASIC_AUTH_USERNAME=reader -e BASIC_AUTH_PASSWORD="$password" \
  -p 127.0.0.1::8945
app_url="http://127.0.0.1:$(docker port "$app" 8945/tcp | cut -d: -f2)"

check_status 401 "$app_url/settings"
check_status 401 "$app_url/settings/api-access"
check_status 200 "$app_url$path" "X-Api-Key: $key2"
check_status 200 "$proxy_url$path" "Authorization: Bearer $key2"
check_status 401 "$app_url$path" "Authorization: Basic $(printf 'reader:%s' "$password" | openssl base64 -A)"

# Confirm no generated API key ever appeared in container logs.
docker logs "$app" > "$tmp/logs3" 2>&1
for key in "$key1" "$key2"; do
  for log in "$tmp/logs1" "$tmp/logs2" "$tmp/logs3"; do
    if grep -Fq -f <(printf '%s\n' "$key") "$log"; then
      echo "API key leaked into $log" >&2
      exit 1
    fi
  done
done

echo 'API smoke test passed.'
