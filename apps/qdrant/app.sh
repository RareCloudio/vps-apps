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

VA_APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The release line this code takes at least; app_prepare installs the newest v1.x line.
VA_QDRANT_IMAGE_REF="qdrant/qdrant:v1.20"
VA_QDRANT_URL="http://127.0.0.1:6333"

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
  local data found line out="" key
  data="$(app_data_dir)"
  mkdir -p "$data"
  if [ ! -f "$(qdrant_config_file)" ]; then
    qdrant_write_config || return 1
  fi
  [ ! -f "$data/.env" ] || return 0

  found="$(qdrant_newest_line "$VA_QDRANT_IMAGE_REF")" || return 1
  local -A vars=(
    [QDRANT_IMAGE]="${found#* }" [QDRANT_IMAGE_REF]="${found%% *}"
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
    cred="$(p /root/vps-apps-credentials.txt)"
    (
      umask 077
      mkdir -p "$(dirname "$cred")"
      printf 'Qdrant API key, generated on this server at install\nDashboard: https://%s/dashboard\nAPI key: %s\n' \
        "$VA_HOST" "$gen" | write_atomic "$cred" 0600
    ) || return 1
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
  qdrant_key_in_force "$work" "$keyfile"
}

# app_create_admin <password-file>: the API key, generated (the password file is taken, as every
# app's hook takes it, and never read), written to the root-only settings file, loaded by a restart
# and proven on loopback, on every run, so a retry repairs whatever an earlier one left. The work
# files (the key, the header, answers) live in a 0700 directory removed at the end; one a killed run
# left is removed first.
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
}

# qdrant_exposable <work-dir>: Qdrant may face the internet: its settings file holds a key, and on
# loopback a request without it is refused and one with it answered.
qdrant_exposable() {
  if ! qdrant_config_key "$1/key"; then
    log "qdrant: the settings file holds no API key"
    return 1
  fi
  qdrant_key_in_force "$1" "$1/key"
}

# app_expose: first puts the stack back into setup state (marker removed, Qdrant on the loopback port
# only) and waits for it. That makes a retry after a failed or interrupted expose recover on its own,
# and it is where the checks can be made. Then it refuses unless qdrant_exposable holds, so a Qdrant
# that answers without its key is never put on the internet.
app_expose() {
  local work rc=0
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

# Qdrant's /healthz must answer over HTTPS on the server's own name with a valid certificate; it
# needs no key. And the collection list, asked there without a key, must be refused (401, or 403),
# so a Qdrant that started without its settings file, and so without its key, is never reported
# ready. The body is captured first: a pipe into a reader can fail curl with error 23 under pipefail.
app_ready_check() {
  local body code
  body="$(curl -fsS --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/healthz")" || return 1
  [[ "$body" == *"healthz check passed"* ]] || return 1
  code="$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' --resolve "$VA_HOST:443:127.0.0.1" \
    "https://$VA_HOST/collections")" || return 1
  [ "$code" = 401 ] || [ "$code" = 403 ]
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

# qdrant_running_version: the version the running Qdrant reports, from GET / (it needs no key),
# over HTTPS on the server's own name as app_ready_check asks, and only when /readyz answers too.
# Fails when Qdrant does not answer, is not ready or reports no version.
qdrant_running_version() {
  local body version
  curl -fsS --max-time 10 -o /dev/null --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/readyz" \
    2>/dev/null || return 1
  body="$(curl -fsS --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/" 2>/dev/null)" || return 1
  version="$(jq -r '.version // empty' <<<"$body" 2>/dev/null)" || return 1
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || return 1
  printf '%s' "$version"
}

# app_update_env <env-file> <out-file>: rc update's hook. Writes to <out-file> what the app .env
# becomes, one step at a time, as Qdrant upgrades must go. The tag of the line the .env names is
# re-resolved first (lib/images.sh), so a newer patch of that line is always taken. Whether to move
# on to the next line, vX.(Y+1), is decided from what runs, never from the .env alone: rc update
# writes the .env before it pulls, so after a failed pull the .env names a line Qdrant does not run.
#   - Qdrant does not answer as ready (or reports no version): no step; the .env line stays.
#   - Qdrant runs an older line than the .env names (an earlier update did not finish): no step; the
#     .env line is applied again.
#   - Qdrant runs a newer line or another major: fails, so nothing is pulled or restarted and Qdrant
#     is never moved back.
#   - Qdrant runs the .env line, and the .env already has its newest patch: the next line, when the
#     registry has one, and never further or to another major. A newer patch comes first.
# Says what it did on stdout. A tag that is not a release line (set by hand) stays as it resolved.
# <env-file> itself is not written. Fails when the image cannot be resolved; a failed lookup of the
# next line keeps the line.
app_update_env() {
  local ref cur new repo major minor next found running
  resolve_env_images "$1" "$2" || return 1
  ref="$(qdrant_env_get "$2" QDRANT_IMAGE_REF)"
  [[ "$ref" =~ ^(.+):v([0-9]+)\.([0-9]+)$ ]] || return 0
  repo="${BASH_REMATCH[1]}" major="${BASH_REMATCH[2]}" minor="${BASH_REMATCH[3]}"
  if ! running="$(qdrant_running_version)"; then
    echo "rc update: Qdrant does not answer as ready on https://$VA_HOST, so it stays on the v$major.$minor release line (its newest patch); wait until Qdrant answers before running rc update again for a newer release line"
    return 0
  fi
  [[ "$running" =~ ^([0-9]+)\.([0-9]+)\. ]] || return 1
  if [ "${BASH_REMATCH[1]}" -ne "$major" ] || [ "${BASH_REMATCH[2]}" -gt "$minor" ]; then
    echo "rc update: Qdrant runs $running, newer than the v$major.$minor release line its .env names; nothing changed, so Qdrant is never moved back" >&2
    return 1
  fi
  if [ "${BASH_REMATCH[2]}" -lt "$minor" ]; then
    echo "rc update: Qdrant runs $running, not yet the v$major.$minor release line its .env names (an earlier update did not finish), so rc update applies the v$major.$minor release line again and moves no further; wait until Qdrant answers on it before running rc update again"
    return 0
  fi
  cur="$(qdrant_env_get "$1" QDRANT_IMAGE)"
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
