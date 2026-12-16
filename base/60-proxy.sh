#!/usr/bin/env bash
# Base step 7: the HTTPS reverse proxy (caddy-docker-proxy behind a socket proxy), the install
# status over HTTP, the landing pages and the wait for DNS. Sourced after lib/common.sh and
# lib/images.sh, never executed.

VA_BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Image tags; the compose .env stores them as image@sha256:... (resolved at install).
VA_CADDY_IMAGE_REF="lucaslorentz/caddy-docker-proxy:2.13.1-alpine"
VA_SOCKET_PROXY_IMAGE_REF="tecnativa/docker-socket-proxy:latest"

# set_site_mode http-only|installing|failed|app
#   http-only   the installing page on http://<VA_HOST>, no HTTPS site (no certificate yet)
#   installing  HTTPS site for VA_HOST with the installing page
#   failed      HTTPS site for VA_HOST with the failed page
#   app         no site for VA_HOST here: the app container's labels own it. A host app (one that
#               runs on the server itself, /etc/vps-apps/host-app, see lib/host-app.sh) has no
#               container, so its site is here: VA_HOST and every domain in /etc/vps-apps/domains,
#               proxied to the web network's gateway on the app's port.
# The status on :80 is in every mode. Never reloads caddy: caddy-docker-proxy rebuilds its config
# from this file and the labels on Docker events and every polling interval. An unreadable template
# or host-app record is refused before anything is written: an empty Caddyfile would take the
# status off port 80.
set_site_mode() {
  local mode="$1" page="" addr="" dir sites="" line tmpl="$VA_BASE_DIR/proxy/Caddyfile.tmpl"
  case "$mode" in
    http-only) page=installing.html addr="http://${VA_HOST:-}" ;;
    installing) page=installing.html addr="${VA_HOST:-}" ;;
    failed) page=failed.html addr="${VA_HOST:-}" ;;
    app)
      if [ -e "$(host_app_file)" ]; then
        sites="$(host_app_site)" || return 1
      fi
      ;;
    *)
      log "set_site_mode: unknown mode $mode"
      return 1
      ;;
  esac
  if [ -n "$page" ]; then
    if [ -z "${VA_HOST:-}" ]; then
      log "set_site_mode: $mode needs VA_HOST"
      return 1
    fi
    # The status at both of its paths, as on :80 in the template.
    sites="$(printf '\n%s {\n\troot * /srv/public\n\t@status path /.well-known/rarecloud-app-status /.well-known/app-status\n\thandle @status {\n\t\ttry_files /.well-known/rarecloud-app-status /.well-known/app-status\n\t\theader Content-Type text/plain\n\t\theader Cache-Control no-store\n\t\tfile_server\n\t}\n\thandle {\n\t\trewrite * /%s\n\t\tfile_server\n\t}\n}\n' "$addr" "$page")"
  fi
  if [ ! -r "$tmpl" ]; then
    log "set_site_mode: cannot read $tmpl"
    return 1
  fi

  # Each write is checked: rc update calls this in a condition, where errexit does not apply.
  dir="$(p /etc/vps-apps/caddy)"
  mkdir -p "$dir" || return 1
  {
    while IFS= read -r line || [ -n "$line" ]; do
      if [ "$line" = "@SITES@" ]; then
        [ -z "$sites" ] || printf '%s\n' "$sites"
      else
        printf '%s\n' "${line//@MODE@/$mode}"
      fi
    done <"$tmpl"
  } | write_atomic "$dir/Caddyfile" 0644 || return 1

  mkdir -p "$(p /var/lib/vps-apps)" || return 1
  printf '%s' "$mode" | write_atomic "$(p /var/lib/vps-apps/site-mode)" 0644 || return 1
  log "site mode: $mode"
}

# host_app_site: print the host app's site block: VA_HOST and every domain added with rc domain add
# (a line of /etc/vps-apps/domains that is not a valid name is skipped), proxied to the web network's
# gateway on the app's port. Fails with a message when VA_HOST is empty or the record is malformed.
host_app_site() {
  local names domain file
  if [ -z "${VA_HOST:-}" ]; then
    log "set_site_mode: a host app needs VA_HOST"
    return 1
  fi
  host_app_read || return 1
  names="$VA_HOST"
  file="$(p /etc/vps-apps/domains)"
  if [ -f "$file" ]; then
    while IFS= read -r domain || [ -n "$domain" ]; do
      if valid_hostname "$domain" && [ "$domain" != "$VA_HOST" ] && [[ ", $names, " != *", $domain, "* ]]; then
        names+=", $domain"
      fi
    done <"$file"
  fi
  printf '\n%s {\n\treverse_proxy %s:%s\n}\n' "$names" "$HOST_APP_GATEWAY" "$HOST_APP_PORT"
}

# wait_for_name <host> <ip> <max_seconds>: 0 once the public resolver 1.1.1.1 (not the local one,
# which caches "no such name") returns <ip> for <host>, 1 at the wall-clock deadline. Each dig
# call is capped at about 2 seconds, so the total stays near max_seconds. Callers carry on either way.
wait_for_name() {
  local host="$1" ip="$2" max="$3" deadline
  deadline=$((SECONDS + max))
  while :; do
    if dig +short +time=2 +tries=1 @1.1.1.1 A "$host" | grep -qxF "$ip"; then
      return 0
    fi
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 1
  done
}

# proxy_wait_serving: 0 once the proxy serves the status on port 80, 1 after VA_PROXY_TRIES attempts
# (30) VA_PROXY_INTERVAL seconds apart (2), each capped at 5 seconds. Every failure is retried:
# docker-proxy accepts the connection before Caddy has loaded its config, and curl then exits 52
# (empty reply), which curl's own --retry does not retry.
proxy_wait_serving() {
  local n=0 tries="${VA_PROXY_TRIES:-30}"
  until curl -fsS -o /dev/null --max-time 5 http://127.0.0.1/.well-known/app-status; do
    n=$((n + 1))
    [ "$n" -lt "$tries" ] || return 1
    sleep "${VA_PROXY_INTERVAL:-2}"
  done
}

# proxy_wait_status: 0 once the proxy answers /.well-known/app-status on port 80 with the status, so
# it has loaded a Caddyfile that serves the file's current name (one rendered by an older release
# answers that path with an empty page), 1 after VA_PROXY_TRIES attempts VA_PROXY_INTERVAL seconds
# apart. Needs lib/steps.sh.
proxy_wait_status() {
  local n=0 tries="${VA_PROXY_TRIES:-30}" want got
  want="$(status_read)"
  [ -n "$want" ] || return 1
  until got="$(curl -fsS --max-time 5 http://127.0.0.1/.well-known/app-status)" && [ "$got" = "$want" ]; do
    n=$((n + 1))
    [ "$n" -lt "$tries" ] || return 1
    sleep "${VA_PROXY_INTERVAL:-2}"
  done
}

# proxy_compose <docker compose args...>: docker compose for the base proxy, with its own .env. An
# app that brings its own proxy on 80 and 443 (app_own_proxy: Coolify) takes it down with this once
# its proxy takes over, and brings it back up when that fails.
proxy_compose() {
  local data
  data="$(p /opt/vps-apps-data/proxy)"
  docker compose -f "$data/compose.yml" --env-file "$data/.env" "$@"
}

base_proxy() {
  local data pub caddy_image socket_image
  data="$(p /opt/vps-apps-data/proxy)"
  pub="$(p /var/lib/vps-apps/public)"
  mkdir -p "$data" "$pub"

  caddy_image="$(resolve_image_digest "$VA_CADDY_IMAGE_REF")" || return 1
  socket_image="$(resolve_image_digest "$VA_SOCKET_PROXY_IMAGE_REF")" || return 1
  write_atomic "$data/compose.yml" 0644 <"$VA_BASE_DIR/proxy/compose.yml"
  # The REF lines let rc update re-resolve the digests (convention in lib/images.sh).
  printf 'CADDY_IMAGE=%s\nCADDY_IMAGE_REF=%s\nSOCKET_PROXY_IMAGE=%s\nSOCKET_PROXY_IMAGE_REF=%s\n' \
    "$caddy_image" "$VA_CADDY_IMAGE_REF" "$socket_image" "$VA_SOCKET_PROXY_IMAGE_REF" | write_atomic "$data/.env" 0644

  write_atomic "$pub/installing.html" 0644 <"$VA_BASE_DIR/www/installing.html"
  write_atomic "$pub/failed.html" 0644 <"$VA_BASE_DIR/www/failed.html"

  set_site_mode http-only
  docker network inspect web >/dev/null 2>&1 || docker network create web
  docker compose -f "$data/compose.yml" --env-file "$data/.env" up -d
  # The step succeeds only once the proxy answers on port 80.
  proxy_wait_serving || {
    log "proxy: nothing answers on port 80"
    return 1
  }

  # No certificate can be issued before the name points here; carry on after the wait either way.
  if ! wait_for_name "$VA_HOST" "$VA_IP" 300; then
    log "proxy: $VA_HOST does not resolve to $VA_IP yet, continuing"
  fi
  set_site_mode installing
}
