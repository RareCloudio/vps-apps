#!/usr/bin/env bash
# Renders the base Caddyfile in all four site modes and has the pinned caddy-docker-proxy image
# parse each one (caddy adapt), so invalid syntax fails here and not on a customer's server. Then it
# runs Caddy with the app mode file and checks the install status on port 80: both paths serve the
# old file while it exists, else the current one, as text/plain and not cached, and 404 with neither
# (an error answer carries no header of the handle, as before the current name).
# Needs Docker and network access to pull the image.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
name="vps-apps-caddyfile-check-$$"
trap 'docker rm -f "$name" >/dev/null 2>&1 || true; rm -rf "$tmp"' EXIT
export VPS_APPS_ROOT="$tmp/root"
mkdir -p "$VPS_APPS_ROOT"
# shellcheck source=/dev/null
. "$root/lib/common.sh"
# shellcheck source=/dev/null
. "$root/base/60-proxy.sh"
export VA_HOST="app.example.com"

for mode in http-only installing failed app; do
  set_site_mode "$mode"
  conf="$tmp/$mode"
  mkdir -p "$conf"
  cp "$(p /etc/vps-apps/caddy/Caddyfile)" "$conf/Caddyfile"
  chmod 0755 "$conf"
  echo "adapting the $mode Caddyfile"
  docker run --rm --entrypoint caddy -v "$conf:/etc/caddy:ro" "$VA_CADDY_IMAGE_REF" \
    adapt --adapter caddyfile --config /etc/caddy/Caddyfile >/dev/null
done
echo "all four Caddyfiles parse"

# A host app (lib/host-app.sh): app mode serves the server's name and an added domain from the web
# network's gateway.
printf 'PORT=3000\nBRIDGE=br-0123456789ab\nSUBNET=172.18.0.0/16\nGATEWAY=172.18.0.1\n' >"$(p /etc/vps-apps/host-app)"
printf 'shop.example.org\n' >"$(p /etc/vps-apps/domains)"
set_site_mode app
conf="$tmp/app-host"
mkdir -p "$conf"
cp "$(p /etc/vps-apps/caddy/Caddyfile)" "$conf/Caddyfile"
chmod 0755 "$conf"
grep -qxF $'\treverse_proxy 172.18.0.1:3000' "$conf/Caddyfile"
echo "adapting the app mode Caddyfile of a host app"
docker run --rm --entrypoint caddy -v "$conf:/etc/caddy:ro" "$VA_CADDY_IMAGE_REF" \
  adapt --adapter caddyfile --config /etc/caddy/Caddyfile >/dev/null
rm -f "$(p /etc/vps-apps/host-app)" "$(p /etc/vps-apps/domains)"
echo "the host app's Caddyfile parses"

well="$tmp/public/.well-known"
mkdir -p "$well"
chmod 0755 "$tmp/public" "$well"
docker run -d --name "$name" --entrypoint caddy -v "$tmp/app:/etc/caddy:ro" -v "$tmp/public:/srv/public:ro" \
  "$VA_CADDY_IMAGE_REF" run --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null

# answer <path>: "<status line> | <content type> | <cache control> | <body>" from Caddy on port 80.
answer() {
  docker exec "$name" sh -c 'wget -S -q -O /tmp/body "http://127.0.0.1$1" 2>/tmp/head; cat /tmp/body 2>/dev/null; rm -f /tmp/body' _ "$1" >"$tmp/body" || true
  docker exec "$name" cat /tmp/head >"$tmp/head" || true
  printf '%s | %s | %s | %s\n' \
    "$(grep -m1 -o 'HTTP/[0-9.]* [0-9]*' "$tmp/head" || true)" \
    "$(grep -i -m1 '^ *content-type:' "$tmp/head" | sed 's/^ *[^:]*: *//' | tr -d '\r' || true)" \
    "$(grep -i -m1 '^ *cache-control:' "$tmp/head" | sed 's/^ *[^:]*: *//' | tr -d '\r' || true)" \
    "$(cat "$tmp/body")"
}

# expect <old file content or -> <current file content or -> <answer at both paths>
expect() {
  local p got
  rm -f "$well/rarecloud-app-status" "$well/app-status"
  [ "$1" = - ] || printf '%s' "$1" >"$well/rarecloud-app-status"
  [ "$2" = - ] || printf '%s' "$2" >"$well/app-status"
  chmod 0644 "$well"/* 2>/dev/null || true
  for p in /.well-known/rarecloud-app-status /.well-known/app-status; do
    got="$(answer "$p")"
    if [ "$got" != "$3" ]; then
      echo "status at $p with old=$1 current=$2: got '$got', want '$3'" >&2
      exit 1
    fi
  done
}

for _ in $(seq 30); do
  [ -n "$(answer /.well-known/app-status | cut -d' ' -f1)" ] && break
  sleep 1
done
expect - - 'HTTP/1.1 404 |  |  | '
expect - ready 'HTTP/1.1 200 | text/plain | no-store | ready'
expect failed:timeout installing 'HTTP/1.1 200 | text/plain | no-store | failed:timeout'
expect installing - 'HTTP/1.1 200 | text/plain | no-store | installing'
echo "both status paths serve the status file"
