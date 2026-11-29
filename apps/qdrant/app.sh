#!/usr/bin/env bash
# The "qdrant" app: Qdrant, the vector database, with its REST API and web dashboard over HTTPS.
# Sourced by install.sh and by rc, never executed. It implements the hook contract described in
# apps/docker/app.sh.
#
# Qdrant has no user accounts: whoever holds its API key holds the database. So the "admin" here is
# the key. The order that matters: the stack starts with Qdrant's REST port published on 127.0.0.1
# only (compose.setup.yml), still without a key. app_create_admin writes the key into Qdrant's
# settings file, restarts Qdrant so it loads it, and proves on loopback that a request without the
# key is refused and one with it is answered. Only then does app_expose swap in compose.expose.yml
# (the caddy labels, no published port), and it makes the same two checks first. Nobody else can
# reach Qdrant before the key is in force.
#
# The key: always generated on this server, 32 random bytes in hex, kept in
# /root/vps-apps-credentials.txt (mode 0600) and used again on a retry. The password file is not
# used: it holds the server's root password, while an API key ends up in client configs and signs
# JWT tokens, so the two must never be the same. app_create_admin still takes the password file
# argument, as every app's does, and never reads it. Qdrant compares the key it was given in plain
# text and cannot take a hash of it, so the key is written, once, in plain text into
# /opt/vps-apps-data/qdrant/config/vps-apps.yaml: mode 0600 in a 0700 directory, both root's, which
# the container mounts read-only and reads with --config-path. It is in no compose file, env file,
# container environment (QDRANT__SERVICE__API_KEY would show in docker inspect), command line or log
# line; the checks send it from a 0600 header file (curl -H @file).
#
# JWT RBAC is on (service.jwt_rbac): the customer can sign tokens with the key that give an app read
# or write access to single collections, instead of handing out the key itself. Qdrant signs and
# checks those tokens with the key (HS256), and recommends a key of at least 32 bytes for that
# (src/settings.rs, validate_and_warn); the generated key has 64 characters.
#
# What Qdrant 1.20.2 does, from its source (https://github.com/qdrant/qdrant, tag v1.20.2) and
# https://qdrant.tech/documentation/security/:
#   - With an API key, every route needs the key in the api-key header (or as a bearer token), and
#     a request without it gets 401; /, /healthz, /livez, /readyz and the /dashboard files answer
#     without it, and the dashboard then asks for the key (src/actix/mod.rs, src/actix/auth.rs).
#   - Settings load from the built-in config, then the image's files, then --config-path, then the
#     QDRANT__ environment (src/settings.rs, Settings::new).
#   - Telemetry goes off with QDRANT__TELEMETRY_DISABLED (compose.yml).
#
# The image is the official qdrant/qdrant on a release line tag, v1.20 (the newest 1.20.x); the
# image runs as root, so it can read the root-only settings file. Qdrant must not skip a release
# line when it upgrades, even on a single node: "upgrade to the latest patch version of each
# intermediate minor version first" (https://qdrant.tech/documentation/upgrades/). So app_prepare
# installs the newest v1.x line (a new server has no data to migrate), and rc update moves one step
# at a time (app_update_env): first to the newest patch of the line the .env names, and only once
# Qdrant itself reports that it runs that line and is ready, to the next line. It never moves to
# another major.
#
# The server page: https://<host>/_server/ (apps/qdrant/page.py, on the shared login of
# apps/_page-common) shows the key, the REST address and examples after a login with the server's
# root password, so a customer who never opens a shell has the key. It reads a copy of the key alone,
# /opt/vps-apps-data/qdrant/page-key/api-key (root:vps-apps-page 0440, in a root:vps-apps-page 0750
# directory), never the credentials file or the settings file. "Make a new API key" drops an empty
# request into /run/vps-apps-qdrant/inbox; the path unit vps-apps-qdrant-newkey.path starts the root
# service that makes the new key, puts it in force and proves it (qdrant_newkey_request). The proxy
# sends /_server* to the page and everything else to Qdrant, and sends a browser that opens / to the
# page; an API client asking / gets Qdrant's answer as before (compose.expose.yml).

VA_APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=apps/_page-common/page.sh
. "$VA_APP_DIR/../_page-common/page.sh"
# The release line this code takes at least; app_prepare installs the newest v1.x line.
VA_QDRANT_IMAGE_REF="qdrant/qdrant:v1.20"
VA_QDRANT_URL="http://127.0.0.1:6333"
VA_QDRANT_PAGE_PREFIX="/_server"
# The largest request file the page may leave; it writes an empty one.
VA_QDRANT_MAX_REQUEST=64

app_data_dir() {
  p /opt/vps-apps-data/qdrant
}

app_compose_files() {
  printf '%s\n' "$VA_APP_DIR/compose.yml"
  if [ -f "$(app_data_dir)/exposed" ]; then
    printf '%s\n' "$VA_APP_DIR/compose.expose.yml"
  else
    printf '%s\n' "$VA_APP_DIR/compose.setup.yml"
  fi
}

# app_compose <docker compose args...>
app_compose() {
  compose_run "$(app_data_dir)/.env" "$@"
}

# qdrant_config_file: Qdrant's settings file from this app, mounted at /qdrant/config/vps-apps.
qdrant_config_file() {
  printf '%s/config/vps-apps.yaml' "$(app_data_dir)"
}

# The page's paths on the host: the inbox (the page's) and the work directory (root's) on /run, the
# key's copy, and the status the page shows.
qdrant_run_dir() {
  p /run/vps-apps-qdrant
}

qdrant_page_key_file() {
  printf '%s/page-key/api-key' "$(app_data_dir)"
}

qdrant_status_file() {
  printf '%s/page-status/status.json' "$(app_data_dir)"
}

# qdrant_write_status <state> <message>: the status the page shows, replaced atomically, mode 0644.
# state is none, working, done or failed. Never carries a key.
qdrant_write_status() {
  local f
  f="$(qdrant_status_file)"
  mkdir -p "$(dirname "$f")"
  jq -n --arg s "$1" --arg m "$2" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{state: $s, message: $m, updated: $t}' | write_atomic "$f" 0644
}

# qdrant_prepare_page: what the host keeps for the page: the page's user and the password check
# (page_auth_prepare); /run/vps-apps-qdrant/inbox (the page user's, 0700) and work (root's, 0700),
# now and at every boot; the key's directory (root:vps-apps-page 0750); the status directory (0755);
# and the path unit with the root service that makes a new key, enabled. Rewritten whole on every
# run; an existing status is kept. Every step checks its result, since callers run it inside a
# condition, where errexit is off.
qdrant_prepare_page() {
  local uid gid run keydir status_dir unit_dir tmpfiles
  page_auth_prepare || return 1
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  run="$(qdrant_run_dir)"
  keydir="$(dirname "$(qdrant_page_key_file)")"
  status_dir="$(dirname "$(qdrant_status_file)")"
  if ! { mkdir -p "$run/inbox" "$run/work" "$keydir" "$status_dir" && chmod 0755 "$run" "$status_dir" &&
    chown "$uid:$gid" "$run/inbox" && chmod 0700 "$run/inbox" "$run/work" &&
    chown "root:$VA_PAGE_USER" "$keydir" && chmod 0750 "$keydir"; }; then
    log "qdrant: cannot make the page's directories"
    return 1
  fi
  if [ ! -f "$(qdrant_status_file)" ]; then
    qdrant_write_status none "" || return 1
  fi
  tmpfiles="$(p /etc/tmpfiles.d)"
  unit_dir="$(p /etc/systemd/system)"
  mkdir -p "$tmpfiles" "$unit_dir" || return 1
  write_atomic "$tmpfiles/vps-apps-qdrant.conf" 0644 <<CONF || return 1
# vps-apps qdrant: the server page's inbox and the root unit's work directory (tmpfs).
d /run/vps-apps-qdrant 0755 root root -
d /run/vps-apps-qdrant/inbox 0700 $VA_PAGE_USER $VA_PAGE_USER -
d /run/vps-apps-qdrant/work 0700 root root -
CONF
  write_atomic "$unit_dir/vps-apps-qdrant-newkey.path" 0644 <<UNIT || return 1
[Unit]
Description=vps-apps: a new Qdrant API key asked for from the server page

[Path]
PathExists=/run/vps-apps-qdrant/inbox/request
Unit=vps-apps-qdrant-newkey.service

[Install]
WantedBy=multi-user.target
UNIT
  # Root on purpose (no User=): it writes Qdrant's root-only settings and recreates Qdrant. TMPDIR
  # keeps anything bash or a tool writes on the tmpfs. Enabled for boot too: with no request it only
  # republishes the page's key and the credentials file from the settings file, and marks a run a
  # reboot cut off as failed (qdrant_newkey_locked).
  write_atomic "$unit_dir/vps-apps-qdrant-newkey.service" 0644 <<UNIT || return 1
[Unit]
Description=vps-apps: make a new Qdrant API key, put it in force and prove it
After=docker.service

[Service]
Type=oneshot
ExecStart=/bin/bash /opt/vps-apps/current/apps/qdrant/newkey.sh
Environment=TMPDIR=/run/vps-apps-qdrant/work
UMask=0077
TimeoutStartSec=10min

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload || return 1
  systemctl enable vps-apps-qdrant-newkey.service || return 1
  systemctl enable --now vps-apps-qdrant-newkey.path
}

# qdrant_publish_key <key-file>: the key's copy the page reads, root:vps-apps-page 0440, replaced
# atomically with its owner and mode set before the rename (page_install_file), so a cut never leaves
# it unreadable for the page; a copy that already holds the key gets its owner and mode again. Only a
# key of the generated shape is published.
qdrant_publish_key() {
  local key f
  key="$(cat "$1")" || return 1
  [[ "$key" =~ ^[0-9a-f]{64}$ ]] || return 1
  f="$(qdrant_page_key_file)"
  mkdir -p "$(dirname "$f")" || return 1
  printf '%s\n' "$key" | page_install_file "$f" 0440 "root:$VA_PAGE_USER"
}

# qdrant_write_credentials <key-file>: /root/vps-apps-credentials.txt with the key, where the page
# and the dashboard are, mode 0600, replaced whole and atomically.
qdrant_write_credentials() {
  local key cred
  key="$(cat "$1")" || return 1
  [[ "$key" =~ ^[0-9a-f]{64}$ ]] || return 1
  cred="$(p /root/vps-apps-credentials.txt)"
  (
    umask 077
    mkdir -p "$(dirname "$cred")"
    printf 'Qdrant API key, generated on this server\nServer page: https://%s/_server/ (log in with the server'"'"'s root password)\nDashboard: https://%s/dashboard\nAPI key: %s\n' \
      "$VA_HOST" "$VA_HOST" "$key" | write_atomic "$cred" 0600
  )
}

# app_site_addrs: the server's own name first, then every valid extra domain from
# /etc/vps-apps/domains (one per line), separated by spaces. The caddy label uses it byte for byte.
app_site_addrs() {
  local addrs="$VA_HOST" f line
  f="$(p /etc/vps-apps/domains)"
  if [ -f "$f" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      if valid_hostname "$line" && [ "$line" != "$VA_HOST" ] && [[ " $addrs " != *" $line "* ]]; then
        addrs+=" $line"
      fi
    done <"$f"
  fi
  printf '%s' "$addrs"
}

# qdrant_probe_digest <repo:tag>: like resolve_image_digest, but quiet: a tag that does not exist is
# an expected answer here, not an error for the install log.
qdrant_probe_digest() {
  local digest
  digest="$(docker buildx imagetools inspect "$1" --format '{{json .Manifest}}' 2>/dev/null | jq -r '.digest' 2>/dev/null)" ||
    return 1
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s@%s\n' "${1%:*}" "$digest"
}

# qdrant_newest_line <repo:vX.Y>: print "<repo:vX.Z> <image>", the newest vX.Z line the registry
# has, Z >= Y, and its digest-pinned image, for a new server. The lookup goes up from Y and stops at
# the first line that does not resolve, after VA_QDRANT_MINOR_PROBES (20) lines at most. Fails only
# when vX.Y cannot be resolved.
qdrant_newest_line() {
  local ref="$1" image repo major minor next found i
  [[ "$ref" =~ ^(.+):v([0-9]+)\.([0-9]+)$ ]] || return 1
  repo="${BASH_REMATCH[1]}" major="${BASH_REMATCH[2]}" minor="${BASH_REMATCH[3]}"
  image="$(resolve_image_digest "$ref")" || return 1
  for ((i = 0; i < ${VA_QDRANT_MINOR_PROBES:-20}; i++)); do
    next="$repo:v$major.$((minor + 1))"
    found="$(qdrant_probe_digest "$next")" || break
    ref="$next" image="$found" minor=$((minor + 1))
  done
  printf '%s %s\n' "$ref" "$image"
}

# qdrant_config_body [<key-file>]: the settings file's content. Without a key file: the settings
# before the admin step (no key). With one: the key and JWT RBAC under service. The key goes in a
# YAML single-quoted scalar, where only a single quote needs escaping (doubled); the generated key
# is hex, so that never happens. printf is a builtin: the key is on no command line.
qdrant_config_body() {
  local key q="'"
  printf '%s\n' "# Qdrant settings from vps-apps (apps/qdrant/app.sh), loaded with --config-path. Root only:" \
    "# once the install made its admin step, this file holds the API key." "log_level: INFO"
  [ -n "${1:-}" ] || return 0
  key="$(
    cat "$1"
    printf x
  )"
  key="${key%x}"
  printf 'service:\n  api_key: %s\n  jwt_rbac: true\n' "$q${key//"$q"/"$q$q"}$q"
}

# qdrant_write_config [<key-file>]: the settings file, mode 0600, in its 0700 directory, replaced
# atomically. The directory is mounted, not the file, so the container sees the new file.
qdrant_write_config() {
  local dir
  dir="$(dirname "$(qdrant_config_file)")"
  (
    umask 077
    mkdir -p "$dir"
  ) || return 1
  chmod 700 "$dir" || return 1
  qdrant_config_body "${1:-}" | write_atomic "$(qdrant_config_file)" 0600
}

# app_prepare: the settings file without a key, unless one exists (it may hold the key: a re-run
# keeps it as it is), then the .env, created once, mode 0600. An existing .env is kept, so the pinned
# digest stays on a re-run. The image is resolved before the .env is written.
app_prepare() {
  local data found line out="" key page_image uid gid
  data="$(app_data_dir)"
  mkdir -p "$data"
  if [ ! -f "$(qdrant_config_file)" ]; then
    qdrant_write_config || return 1
  fi
  qdrant_prepare_page || return 1
  [ ! -f "$data/.env" ] || return 0

  found="$(qdrant_newest_line "$VA_QDRANT_IMAGE_REF")" || return 1
  page_image="$(resolve_image_digest "$VA_PAGE_IMAGE_REF")" || return 1
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  local -A vars=(
    [QDRANT_IMAGE]="${found#* }" [QDRANT_IMAGE_REF]="${found%% *}"
    [PAGE_IMAGE]="$page_image" [PAGE_IMAGE_REF]="$VA_PAGE_IMAGE_REF" [PAGE_UID]="$uid" [PAGE_GID]="$gid"
    [VA_SITE_ADDRS]="$(app_site_addrs)"
  )
  while IFS= read -r line || [ -n "$line" ]; do
    for key in "${!vars[@]}"; do
      line="${line//@${key}@/"${vars[$key]}"}"
    done
    out+="$line"$'\n'
  done <"$VA_APP_DIR/env.tmpl"
  printf '%s' "$out" | write_atomic "$data/.env" 0600
}

app_up_setup() {
  app_compose up -d
}

# qdrant_healthy: Qdrant's /healthz on the loopback port answers, with no key needed.
qdrant_healthy() {
  local body
  body="$(curl -fsS --max-time 30 "$VA_QDRANT_URL/healthz" 2>/dev/null)" || return 1
  [[ "$body" == *"healthz check passed"* ]]
}

# qdrant_wait_for_api: wait, bounded, until Qdrant answers on the loopback port. It loads its
# collections before it serves, which takes a while with much data.
qdrant_wait_for_api() {
  local deadline
  deadline=$((SECONDS + ${VA_QDRANT_WAIT:-300}))
  until qdrant_healthy; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "qdrant: not ready on 127.0.0.1:6333"
      return 1
    fi
    sleep "${VA_QDRANT_INTERVAL:-3}"
  done
}

# qdrant_cred_key: the generated key in /root/vps-apps-credentials.txt, empty without one or when
# the line there is not a key of the generated shape (64 hex characters).
qdrant_cred_key() {
  local f key
  f="$(p /root/vps-apps-credentials.txt)"
  [ -f "$f" ] || return 0
  key="$(sed -n 's/^API key: //p' "$f" | head -n 1 | tr -d '\n')"
  [[ "$key" =~ ^[0-9a-f]{64}$ ]] || return 0
  printf '%s' "$key"
}

# qdrant_key_file <file>: write the API key into <file>: the one already in the credentials file (a
# retry), or a new one of 32 random bytes in hex, then kept there with the dashboard address, mode
# 0600.
qdrant_key_file() {
  local gen cred
  gen="$(qdrant_cred_key)"
  if [ -z "$gen" ]; then
    gen="$(openssl rand -hex 32)" || return 1
    [[ "$gen" =~ ^[0-9a-f]{64}$ ]] || return 1
    printf '%s' "$gen" >"$1"
    qdrant_write_credentials "$1" || return 1
  fi
  printf '%s' "$gen" >"$1"
}

# qdrant_config_key <file>: write the key the settings file holds into <file>; fails without one.
qdrant_config_key() {
  local key q="'"
  key="$(sed -n "s/^  api_key: '\(.*\)'\$/\1/p" "$(qdrant_config_file)" 2>/dev/null | head -n 1)"
  [ -n "$key" ] || return 1
  printf '%s' "${key//"$q$q"/"$q"}" >"$1"
}

# qdrant_call <path> <header-file> <body-out>: one loopback GET, with the api-key header read from
# <header-file> unless it is empty. Prints the HTTP status, 000 when nothing answered.
qdrant_call() {
  local code
  local -a extra=()
  if [ -n "$2" ]; then
    extra+=(-H "@$2")
  fi
  code="$(curl -sS --max-time 30 -o "$3" -w '%{http_code}' "${extra[@]}" "$VA_QDRANT_URL$1")" || code=000
  printf '%s' "${code:-000}"
}

# qdrant_key_in_force <work-dir> <key-file>: on loopback, the collection list is refused without a
# key (401) and answered with this one. The header file is made from the key file with printf, a
# builtin, in the 0700 work dir.
qdrant_key_in_force() {
  local code key
  code="$(qdrant_call /collections "" "$1/body")"
  if [ "$code" != 401 ]; then
    log "qdrant: a request without the API key is not refused (HTTP $code, not 401)"
    return 1
  fi
  key="$(cat "$2")"
  printf 'api-key: %s\n' "$key" >"$1/header"
  key=""
  code="$(qdrant_call /collections "$1/header" "$1/body")"
  if [ "$code" != 200 ] || ! jq -e '.status == "ok"' "$1/body" >/dev/null 2>&1; then
    log "qdrant: a request with the API key is not answered (HTTP $code)"
    return 1
  fi
}

# qdrant_set_key <work-dir>: the admin step itself (see app_create_admin).
qdrant_set_key() {
  local work="$1" keyfile="$1/key"
  if [ -n "$(qdrant_cred_key)" ]; then
    log "qdrant: using the generated API key from an earlier attempt"
  else
    log "qdrant: generating the API key"
  fi
  qdrant_key_file "$keyfile" || return 1
  qdrant_write_config "$keyfile" || return 1
  # Qdrant reads its settings when it starts: recreated, it runs with the key.
  if ! app_compose up -d --force-recreate qdrant; then
    log "qdrant: cannot restart Qdrant with its key"
    return 1
  fi
  qdrant_wait_for_api || return 1
  qdrant_key_in_force "$work" "$keyfile" || return 1
  qdrant_publish_key "$keyfile"
}

# app_create_admin <password-file>: the API key, generated (never the password), written to the
# root-only settings file, loaded by a restart and proven on loopback, then copied for the server
# page, on every run, so a retry repairs whatever an earlier one left. The work files (the key, the
# header, answers) live in a 0700 directory removed at the end; one a killed run left is removed
# first. The password file is read for one thing only: the page login's fallback, the install
# password's hash, for a server whose root has no password (page_set_install_password).
app_create_admin() {
  local work rc=0
  rm -rf "$(app_data_dir)"/.admin.*
  work="$(mktemp -d "$(app_data_dir)/.admin.XXXXXX")" || return 1
  (
    umask 077
    qdrant_set_key "$work"
  ) || rc=$?
  rm -rf "$work"
  [ "$rc" -eq 0 ] || return 1
  page_set_install_password "$1"
}

# qdrant_exposable <work-dir>: Qdrant may face the internet: its settings file holds a key, and on
# loopback a request without it is refused and one with it answered. The page's copy of the key is
# written again from the settings file, so it always shows the key in force.
qdrant_exposable() {
  if ! qdrant_config_key "$1/key"; then
    log "qdrant: the settings file holds no API key"
    return 1
  fi
  qdrant_key_in_force "$1" "$1/key" || return 1
  qdrant_publish_key "$1/key"
}

# qdrant_page_exec <command...>: a command in the page's container.
qdrant_page_exec() {
  app_compose exec -T page "$@"
}

# app_expose: first the password check must answer (page_auth_ready: a service that cannot start
# fails here in seconds, with its reason in the install log). Then it puts the stack back into setup
# state (marker removed, Qdrant on the loopback port only, the page on no proxy network) and waits
# for it. That makes a retry after a failed or interrupted expose recover on its own, and it is where
# the checks can be made. Then it refuses unless qdrant_exposable holds, so a Qdrant that answers
# without its key is never put on the internet, and unless the page, asked in its own container,
# answers a request without a session with the login and nothing else, and the password check
# answers.
app_expose() {
  local work rc=0
  if ! page_auth_ready; then
    log "qdrant: refusing to expose, the password check does not answer"
    return 1
  fi
  rm -f "$(app_data_dir)/exposed"
  if ! app_compose up -d; then
    log "qdrant: cannot bring the setup stack up before exposing"
    return 1
  fi
  qdrant_wait_for_api || return 1
  rm -rf "$(app_data_dir)"/.expose.*
  work="$(mktemp -d "$(app_data_dir)/.expose.XXXXXX")" || return 1
  (
    umask 077
    qdrant_exposable "$work"
  ) || rc=$?
  rm -rf "$work"
  if [ "$rc" -ne 0 ]; then
    log "qdrant: refusing to expose, the API key is not in force or cannot be checked"
    return 1
  fi
  if ! page_retry page_login_enforced_inside qdrant_page_exec "$VA_QDRANT_PAGE_PREFIX"; then
    log "qdrant: refusing to expose, the server page does not enforce its login or the password check does not answer"
    return 1
  fi
  : >"$(app_data_dir)/exposed"
  set_site_mode app
  if ! app_compose up -d; then
    log "qdrant: starting the exposed stack failed"
    # Stop whatever came up, drop the marker (so rc names the setup file again) and show the failed
    # page instead of leaving a half-exposed server.
    app_compose down || true
    rm -f "$(app_data_dir)/exposed"
    set_site_mode failed
    return 1
  fi
}

# qdrant_page_check: over HTTPS on the server's own name, the server page sends a visitor without a
# session to its login and the password check answers (page_login_enforced_https), and a browser
# that opens / is sent to the page: a 302 to /_server/ for a top-level navigation (Sec-Fetch-Mode:
# navigate), with Vary: Sec-Fetch-Mode. None of it needs Qdrant itself.
qdrant_page_check() {
  local head
  page_login_enforced_https "$VA_QDRANT_PAGE_PREFIX" || return 1
  head="$(curl -sS -o /dev/null -D - --max-time 10 -H 'Sec-Fetch-Mode: navigate' -H 'Accept: text/html' \
    --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/")" || return 1
  [[ "$head" =~ ^HTTP/[0-9.]+\ 302[[:space:]] ]] || return 1
  grep -qi "^location: $VA_QDRANT_PAGE_PREFIX/"$'\r'"\?$" <<<"$head" || return 1
  grep -qi '^vary:.*sec-fetch-mode' <<<"$head"
}

# app_ready_check: Qdrant's /healthz must answer over HTTPS on the server's own name with a valid
# certificate; it needs no key. The collection list, asked there without a key, must be refused (401,
# or 403), so a Qdrant that started without its settings file, and so without its key, is never
# reported ready. GET / from an API client is still Qdrant's own answer (its version), which API
# clients read, even with an Accept header that names text/html as Java's default does, and the
# server page answers as qdrant_page_check says. The bodies are captured first: a pipe into a reader
# can fail curl with error 23 under pipefail.
app_ready_check() {
  local body code
  body="$(curl -fsS --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/healthz")" || return 1
  [[ "$body" == *"healthz check passed"* ]] || return 1
  code="$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' --resolve "$VA_HOST:443:127.0.0.1" \
    "https://$VA_HOST/collections")" || return 1
  [ "$code" = 401 ] || [ "$code" = 403 ] || return 1
  body="$(curl -fsS --max-time 10 -H 'Accept: text/html, image/gif, image/jpeg, *; q=.2, */*; q=.2' \
    --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/")" || return 1
  jq -e '.version | strings | length > 0' <<<"$body" >/dev/null 2>&1 || return 1
  qdrant_page_check
}

# app_domain_added <domain>: rewrite the address list from the host and /etc/vps-apps/domains, so
# every name stays served, and recreate Qdrant with the new labels. Qdrant itself does not know its
# names, so nothing else changes.
app_domain_added() {
  local env_file line out="" site_addrs
  env_file="$(app_data_dir)/.env"
  site_addrs="$(app_site_addrs)"
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" != VA_SITE_ADDRS=* ]] || line="VA_SITE_ADDRS=\"$site_addrs\""
    out+="$line"$'\n'
  done <"$env_file"
  printf '%s' "$out" | write_atomic "$env_file" 0600
  app_compose up -d
}

# qdrant_env_get <file> <key>: the value on the key's last line.
qdrant_env_get() {
  sed -n "s/^$2=//p" "$1" | tail -n 1
}

# qdrant_env_set <file> <key> <value>: every line of the key set to the value, the others kept.
qdrant_env_set() {
  local line out=""
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" != "$2="* ]] || line="$2=$3"
    out+="$line"$'\n'
  done <"$1"
  printf '%s' "$out" >"$1"
}

# qdrant_reported_version: the version Qdrant reports at GET / (it needs no key), over HTTPS on the
# server's own name as app_ready_check asks, whether or not it is ready yet. Fails when Qdrant does
# not answer or reports no version. The version is printed with letters, digits and . + - only, at
# most 64 characters, so it is safe to show.
qdrant_reported_version() {
  local body version
  body="$(curl -fsS --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/" 2>/dev/null)" || return 1
  version="$(jq -r '.version | strings' <<<"$body" 2>/dev/null)" || return 1
  [ -n "$version" ] || return 1
  version="${version//[^0-9A-Za-z.+-]/}"
  printf '%s' "${version:0:64}"
}

# qdrant_ready_https: Qdrant's /readyz answers over HTTPS on the server's own name.
qdrant_ready_https() {
  curl -fsS --max-time 10 -o /dev/null --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/readyz" 2>/dev/null
}

# qdrant_running_image: the image the running Qdrant container was created from, as compose gave it:
# the QDRANT_IMAGE of the .env it was started with, repo@sha256:<digest>, byte for byte. Fails when
# no Qdrant container runs.
qdrant_running_image() {
  local id
  id="$(app_compose ps -q qdrant 2>/dev/null | head -n 1)"
  [ -n "$id" ] || return 1
  docker inspect --format '{{.Config.Image}}' "$id" 2>/dev/null
}

# app_update_env <env-file> <out-file>: rc update's hook. Writes to <out-file> what the app .env
# becomes, one step at a time, as Qdrant upgrades must go. The tag of the line the .env names is
# re-resolved first (lib/images.sh), so a newer patch of that line is always taken. Whether to move
# on to the next line, vX.(Y+1), is decided from what runs, never from the .env alone: rc update
# writes the .env before it pulls, so after a failed pull the .env names an image Qdrant does not
# run. In this order:
#   - Qdrant answers with a version that is not X.Y.Z, runs a newer line or another major, or runs
#     more than one line behind the .env: fails, so nothing is pulled or restarted, Qdrant is never
#     moved back and never made to skip a line. This is asked before readiness, so a Qdrant that is
#     still loading is judged too.
#   - Qdrant does not answer, or is not ready: no step; the .env line stays (its newest patch).
#   - Qdrant runs the line before the .env's (an earlier update did not finish): no step; the .env
#     line is applied again.
#   - The running container was not made from the QDRANT_IMAGE of <env-file> (a pull or restart
#     failed after an update that moved the patch): no step; the .env line is applied again, so the
#     newest patch of the line runs before the next line is taken.
#   - The .env has an older patch of the line than the registry: that patch first.
#   - Otherwise the next line, when the registry has one, and never further or to another major.
# Says what it did on stdout. A tag that is not a release line (set by hand) stays as it resolved.
# <env-file> itself is not written. Fails when the image cannot be resolved; a failed lookup of the
# next line keeps the line.
app_update_env() {
  local ref cur new repo major minor next found version="" vminor running
  resolve_env_images "$1" "$2" || return 1
  ref="$(qdrant_env_get "$2" QDRANT_IMAGE_REF)"
  [[ "$ref" =~ ^(.+):v([0-9]+)\.([0-9]+)$ ]] || return 0
  repo="${BASH_REMATCH[1]}" major="${BASH_REMATCH[2]}" minor="${BASH_REMATCH[3]}"
  if version="$(qdrant_reported_version)"; then
    if ! [[ "$version" =~ ^([0-9]+)\.([0-9]+)\.[0-9]+ ]]; then
      echo "rc update: Qdrant reports a version that is not of the form X.Y.Z, so rc update cannot tell which release line it runs; nothing changed" >&2
      return 1
    fi
    vminor="${BASH_REMATCH[2]}"
    if [ "${BASH_REMATCH[1]}" -ne "$major" ] || [ "$vminor" -gt "$minor" ]; then
      echo "rc update: Qdrant runs $version, newer than the v$major.$minor release line its .env names; nothing changed, so Qdrant is never moved back" >&2
      return 1
    fi
    if [ "$vminor" -lt $((minor - 1)) ]; then
      echo "rc update: Qdrant runs $version, more than one release line behind the v$major.$minor its .env names, and Qdrant must not skip a line; nothing changed. Set QDRANT_IMAGE_REF in $1 to $repo:v$major.$((vminor + 1)) and run rc update again" >&2
      return 1
    fi
  fi
  if [ -z "$version" ] || ! qdrant_ready_https; then
    echo "rc update: Qdrant does not answer as ready on https://$VA_HOST, so it stays on the v$major.$minor release line (its newest patch); wait until Qdrant answers before running rc update again for a newer release line"
    return 0
  fi
  if [ "$vminor" -lt "$minor" ]; then
    echo "rc update: Qdrant runs $version, not yet the v$major.$minor release line its .env names (an earlier update did not finish), so rc update applies the v$major.$minor release line again and moves no further; wait until Qdrant answers on it before running rc update again"
    return 0
  fi
  cur="$(qdrant_env_get "$1" QDRANT_IMAGE)"
  if ! running="$(qdrant_running_image)" || [ "$running" != "$cur" ]; then
    echo "rc update: Qdrant does not run the QDRANT_IMAGE in $1 (an earlier rc update did not finish), so rc update applies the v$major.$minor release line again, its newest patch, and moves no further; wait until Qdrant answers on it before running rc update again"
    return 0
  fi
  new="$(qdrant_env_get "$2" QDRANT_IMAGE)"
  if [ "$new" != "$cur" ]; then
    echo "rc update: Qdrant moves to the newest v$major.$minor release first; wait until Qdrant answers, then run rc update again for a newer release line"
    return 0
  fi
  next="$repo:v$major.$((minor + 1))"
  found="$(qdrant_probe_digest "$next")" || return 0
  qdrant_env_set "$2" QDRANT_IMAGE_REF "$next" || return 1
  qdrant_env_set "$2" QDRANT_IMAGE "$found" || return 1
  echo "rc update: Qdrant moves to the v$major.$((minor + 1)) release line. Qdrant upgrades one release line at a time: wait until Qdrant answers, then run rc update again to check for the next one"
}

# --- rc update on a server installed before the server page ------------------------------------

# app_update_host: rc update's first hook. The server page's host side (qdrant_prepare_page, which
# also sets up the password check), and the page's copy of the key from the settings file. A server
# installed before the page has no install password's hash (its password file is long gone), so its
# page takes the server's root password only.
app_update_host() {
  local work rc=0
  qdrant_prepare_page || return 1
  work="$(mktemp -d "$(qdrant_run_dir)/work/update.XXXXXX")" || return 1
  if qdrant_config_key "$work/key"; then
    qdrant_publish_key "$work/key" || rc=1
  fi
  rm -rf "$work"
  return "$rc"
}

# app_fill_env <env-file>: the page's keys a .env from before the server page lacks: its image tag
# (rc update then resolves PAGE_IMAGE from it, as for every image) and its user. Every other line is
# kept; a key already there is never changed.
app_fill_env() {
  local add="" uid gid
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  grep -q '^PAGE_IMAGE_REF=' "$1" || add+="PAGE_IMAGE_REF=$VA_PAGE_IMAGE_REF"$'\n'
  grep -q '^PAGE_UID=' "$1" || add+="PAGE_UID=$uid"$'\n'
  grep -q '^PAGE_GID=' "$1" || add+="PAGE_GID=$gid"$'\n'
  [ -n "$add" ] || return 0
  { cat "$1" && printf '%s' "$add"; } | write_atomic "$1" 0600
}

# app_update_check: rc update's last hook: the server page must be proven over HTTPS
# (qdrant_page_check, retried by page_retry while the proxy reads the new labels). When it cannot be
# proven, the page is stopped, so it stays closed, and rc update fails. Qdrant itself keeps serving
# with its key either way.
app_update_check() {
  page_retry qdrant_page_check && return 0
  log "qdrant: the server page's login cannot be proven after rc update, the page is stopped"
  app_compose stop page || true
  return 1
}

# --- A new API key (the root unit, newkey.sh) --------------------------------------------------

# qdrant_say <message>: one line on stdout, which the unit's journal keeps.
qdrant_say() {
  printf 'qdrant: %s\n' "$*"
}

# qdrant_take_request: the page's request, moved out of the inbox into the root-only work directory
# (a rename, so the page cannot change it afterwards), checked to be what the page writes (a regular
# file of the page user, one link, at most VA_QDRANT_MAX_REQUEST bytes) and deleted. Its content is
# never read: the request carries nothing. 1 when there is none; 2 when there was one that is not
# what the page writes (it is deleted all the same). A symlink or a hard link is never followed.
qdrant_take_request() {
  local inbox work req info uid type owner links size
  inbox="$(qdrant_run_dir)/inbox/request"
  work="$(qdrant_run_dir)/work"
  req="$work/request"
  [ -e "$inbox" ] || [ -L "$inbox" ] || return 1
  if ! { mkdir -p "$work" && chmod 0700 "$work"; }; then
    return 2
  fi
  rm -rf -- "$req"
  if ! mv -fT -- "$inbox" "$req" 2>/dev/null; then
    rm -rf -- "$inbox"
    return 2
  fi
  uid="$(id -u "$VA_PAGE_USER" 2>/dev/null)" || uid=""
  info="$(stat -c '%F|%u|%h|%s' -- "$req" 2>/dev/null)" || info=""
  IFS='|' read -r type owner links size <<<"$info"
  rm -rf -- "$req"
  if [[ "$type" != "regular file" && "$type" != "regular empty file" ]] || [ -z "$uid" ] || [ "$owner" != "$uid" ] ||
    [ "$links" != 1 ] || ! [[ "$size" =~ ^[0-9]+$ ]] || [ "$size" -gt "$VA_QDRANT_MAX_REQUEST" ]; then
    return 2
  fi
}

# qdrant_https_code <path> [header-file]: the HTTP status of one GET over HTTPS on the server's own
# name, through the proxy, with the api-key header line from the file when one is given; 000 when
# nothing answered.
qdrant_https_code() {
  local code
  local -a extra=()
  [ -z "${2:-}" ] || extra+=(-H "@$2")
  code="$(curl -sS --max-time 30 -o /dev/null -w '%{http_code}' "${extra[@]}" --resolve "$VA_HOST:443:127.0.0.1" \
    "https://$VA_HOST$1" 2>/dev/null)" || code=000
  printf '%s' "${code:-000}"
}

# qdrant_wait_https: wait, bounded by VA_QDRANT_WAIT (300 seconds), until Qdrant's /healthz answers
# over HTTPS.
qdrant_wait_https() {
  local deadline body
  deadline=$((SECONDS + ${VA_QDRANT_WAIT:-300}))
  while :; do
    body="$(curl -fsS --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/healthz" 2>/dev/null)" || body=""
    [[ "$body" != *"healthz check passed"* ]] || return 0
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep "${VA_QDRANT_INTERVAL:-3}"
  done
}

# qdrant_key_proven <work-dir> <new-key-file> <old-key-file>: over HTTPS, the collection list is
# answered with the new key and refused (401) with the old one.
qdrant_key_proven() {
  printf 'api-key: %s\n' "$(cat "$2")" >"$1/new.header"
  printf 'api-key: %s\n' "$(cat "$3")" >"$1/old.header"
  [ "$(qdrant_https_code /collections "$1/new.header")" = 200 ] &&
    [ "$(qdrant_https_code /collections "$1/old.header")" = 401 ]
}

# qdrant_use_key <key-file>: the key in Qdrant's settings, in the credentials file and in the page's
# copy, then Qdrant recreated with it and waited for.
qdrant_use_key() {
  qdrant_write_config "$1" && qdrant_write_credentials "$1" && qdrant_publish_key "$1" &&
    app_compose up -d --force-recreate qdrant && qdrant_wait_https
}

# qdrant_rotate <work-dir>: the new key in force, or the old one back. Sets QDRANT_RESULT, the
# message the page shows.
qdrant_rotate() {
  local work="$1" gen
  if ! qdrant_config_key "$work/old"; then
    QDRANT_RESULT="The current API key cannot be read, so nothing changed. Details: journalctl -u vps-apps-qdrant-newkey"
    return 1
  fi
  if ! gen="$(openssl rand -hex 32)" || ! [[ "$gen" =~ ^[0-9a-f]{64}$ ]]; then
    QDRANT_RESULT="A new API key could not be made, so nothing changed."
    return 1
  fi
  printf '%s' "$gen" >"$work/new"
  gen=""
  if qdrant_use_key "$work/new" && qdrant_key_proven "$work" "$work/new" "$work/old"; then
    QDRANT_RESULT="A new API key is in force. The old key, and every access token made with it, no longer work."
    return 0
  fi
  qdrant_say "the new key could not be proven; putting the old one back"
  if qdrant_use_key "$work/old"; then
    QDRANT_RESULT="Qdrant did not take the new key, so it keeps the old one. Details: journalctl -u vps-apps-qdrant-newkey"
  else
    QDRANT_RESULT="Qdrant did not take the new key, and does not answer yet with the old one. Details: journalctl -u vps-apps-qdrant-newkey"
  fi
  return 1
}

# qdrant_newkey_request: one run of the newkey unit. Takes the request (qdrant_take_request), makes
# the new key, puts it in force and proves it (qdrant_rotate), and writes the status the page shows.
# One run at a time (flock on fd 8, open only for the call), however the unit was started. The keys
# live in a 0700 work directory on the tmpfs, removed at the end, and reach no log or argv.
qdrant_newkey_request() {
  local work
  work="$(qdrant_run_dir)/work"
  if ! { mkdir -p "$work" && chmod 0700 "$work"; }; then
    return 1
  fi
  qdrant_newkey_locked 8>"$work/.lock"
}

# qdrant_sync_from_config: the page's copy of the key and the credentials file written again from
# Qdrant's settings file, the source of truth: Qdrant reads that file and nothing else when it
# starts. A run cut off after it wrote the settings file and before the other two (qdrant_use_key)
# can never leave the page and the credentials showing another key than the one Qdrant takes after
# its next start. Nothing to do before the admin step, when the file holds no key yet.
qdrant_sync_from_config() {
  local tmp rc=0
  tmp="$(mktemp -d "$(qdrant_run_dir)/work/sync.XXXXXX")" || return 1
  if qdrant_config_key "$tmp/key"; then
    (
      umask 077
      qdrant_publish_key "$tmp/key" && qdrant_write_credentials "$tmp/key"
    ) || rc=1
  fi
  rm -rf "$tmp"
  return "$rc"
}

qdrant_newkey_locked() {
  local rc=0 tmp
  flock -w 300 8 || return 1
  qdrant_sync_from_config || qdrant_say "the page's key and the credentials file could not be written from the settings file"
  qdrant_take_request || rc=$?
  case "$rc" in
    1) return 0 ;;
    2)
      qdrant_say "a request that is not an empty file of the page user was dropped"
      qdrant_write_status failed "The request could not be read. Try again."
      return 1
      ;;
  esac
  qdrant_write_status working "Qdrant restarts with a new API key."
  qdrant_say "making a new API key"
  tmp="$(mktemp -d "$(qdrant_run_dir)/work/newkey.XXXXXX")" || return 1
  QDRANT_RESULT=""
  (
    umask 077
    qdrant_rotate "$tmp"
    rc=$?
    printf '%s' "$QDRANT_RESULT" >"$tmp/result"
    exit "$rc"
  ) || rc=$?
  QDRANT_RESULT="$(cat "$tmp/result" 2>/dev/null)"
  rm -rf "$tmp"
  if [ "$rc" -eq 0 ]; then
    qdrant_say "a new API key is in force"
    qdrant_write_status "done" "${QDRANT_RESULT:-A new API key is in force.}"
    return 0
  fi
  qdrant_say "the new API key failed"
  qdrant_write_status failed "${QDRANT_RESULT:-The new API key failed.}"
  return 1
}

# qdrant_newkey_interrupted: newkey.sh's exit trap. A run that died while the status said "working"
# says so, so the page does not wait for ever. Making a new key again puts everything in line.
qdrant_newkey_interrupted() {
  local state
  state="$(jq -r '.state // ""' "$(qdrant_status_file)" 2>/dev/null)" || return 0
  if [ "$state" = working ]; then
    qdrant_write_status failed "Making the new key was interrupted. Make a new API key again."
  fi
}
