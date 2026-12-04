#!/usr/bin/env bash
# The "postgresql" app: PostgreSQL with pgvector, reachable on <host>:5432 over TLS only, with the
# certificate the proxy obtains for the server's own name, and the server page that shows the
# connection details. Sourced by install.sh and by rc, never executed. It implements the hook
# contract described in apps/docker/app.sh.
#
# The order that keeps it safe: before exposure PostgreSQL runs with ssl = off, listens on no TCP
# address and publishes no port (compose.setup.yml), so the database and its account are made over
# the socket inside the container, where nobody else can reach. Exposed (compose.expose.yml), it
# runs with ssl = on and publishes 5432: PostgreSQL with ssl = on does not start without its
# certificate and key, so it can never answer on the public port without TLS. Both files carry the
# same hba file (plain TCP refused before a password is asked, the superuser refused over the
# network), the short authentication timeout and SCRAM password hashing.
#
# The image is pgvector's build on top of the official PostgreSQL image, on a tag that pins both the
# PostgreSQL major and the Debian release (pg18-trixie), pinned by digest like every image. A tag
# that moved to a new Debian release could change glibc's collation order under existing text
# indexes; the cluster is also made with the builtin locale provider (compose.yml), which does not
# depend on glibc.
#
# What app_prepare keeps on the host, under /opt/vps-apps-data/postgresql:
#   - hba/pg_hba.conf: the app's rules (postgresql_hba_body), rewritten on every run. root:root, the
#     file 0644 in a 0755 directory: only root writes it, and PostgreSQL, which reads it as the
#     image's postgres uid, gets it through the other bits. The rules are this public code, so
#     reading them gives nothing away. The directory is mounted, not the file, so a file replaced by
#     rename is seen by a reload (pg_reload_conf()) without recreating the container.
#   - superuser-password: the superuser's password, 32 random bytes in hex, made once, root 0600. The
#     image's entrypoint reads POSTGRES_PASSWORD_FILE as root, before it drops to the postgres user,
#     and unsets it before PostgreSQL starts; it is used nowhere after initdb, since the superuser
#     logs in by peer over the socket only.
#   - the admin password: 32 random bytes in hex, made once, kept in /root/vps-apps-credentials.txt
#     (root 0600, the source of truth) and in the page's copy, page-key/password (root:vps-apps-page
#     0640 in a root:vps-apps-page 0750 directory). Nowhere else: no compose file, .env, environment
#     or command line.
#   - the directory itself is root's, 0700: only root on the host goes in (postgresql_prepare_data_dir).
#   - tls/: where the certificate and key for the server's name go, owned by the image's postgres
#     uid (PG_UID in the .env, read from the image once) with mode 0700: PostgreSQL refuses a key it
#     cannot read as its own user, and the directory is mounted, so a pair replaced by rename is seen.
#   - tls-stage/: root's, 0700, where certsync stages the copies before it renames them into tls/.
#   - .env (0600), made once: the pinned images, the page's user, PG_UID, the site names and the
#     memory settings from the RAM at install.

VA_APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=apps/_page-common/page.sh
. "$VA_APP_DIR/../_page-common/page.sh"
# The tag this code installs and rc update resolves again: the PostgreSQL major and the Debian
# release in one tag.
VA_POSTGRESQL_IMAGE_REF="pgvector/pgvector:pg18-trixie"

app_data_dir() {
  p /opt/vps-apps-data/postgresql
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

# The page's paths on the host: the inbox (the page's) on /run, the password's copy, and the
# status the page shows.
postgresql_run_dir() {
  p /run/vps-apps-postgresql
}

postgresql_page_password_file() {
  printf '%s/page-key/password' "$(app_data_dir)"
}

postgresql_cred_file() {
  p /root/vps-apps-credentials.txt
}

# postgresql_hba_body: the app's pg_hba.conf. PostgreSQL takes the first rule that matches the
# connection type, database and user (https://www.postgresql.org/docs/18/auth-pg-hba-conf.html):
#   1. the superuser over the socket, as the OS user postgres only (docker compose exec -u postgres);
#   2. every other role over the socket, with its password;
#   3. a TCP connection without TLS is refused before any password is asked, loopback included;
#   4. the superuser is refused over the network, with TLS too;
#   5. every other role over TLS, with its password.
postgresql_hba_body() {
  cat <<'HBA'
# The PostgreSQL app's rules, written by vps-apps (apps/postgresql/app.sh). rc update writes this
# file again: a change made here does not last.
local all postgres peer
local all all scram-sha-256
hostnossl all all 0.0.0.0/0 reject
hostnossl all all ::/0 reject
hostssl all postgres 0.0.0.0/0 reject
hostssl all postgres ::/0 reject
hostssl all all 0.0.0.0/0 scram-sha-256
hostssl all all ::/0 scram-sha-256
HBA
}

# postgresql_write_hba: hba/pg_hba.conf, root:root 0644 in a root:root 0755 directory, replaced
# atomically with its owner and mode set before the rename (page_install_file); a file that already
# has the rules is left in place.
postgresql_write_hba() {
  local dir
  dir="$(app_data_dir)/hba"
  if ! { mkdir -p "$dir" && chown root:root "$dir" && chmod 0755 "$dir"; }; then
    log "postgresql: cannot make the hba directory"
    return 1
  fi
  postgresql_hba_body | page_install_file "$dir/pg_hba.conf" 0644 root:root
}

# postgresql_new_secret: 32 random bytes as 64 lowercase hex characters.
postgresql_new_secret() {
  local s
  s="$(openssl rand -hex 32)" || return 1
  [[ "$s" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s' "$s"
}

# postgresql_write_superuser_password: the superuser's password file, made once, root 0600. A file
# that holds a value of the generated shape is kept; the cluster was made with it.
postgresql_write_superuser_password() {
  local f s
  f="$(app_data_dir)/superuser-password"
  if [ -f "$f" ] && [[ "$(cat "$f")" =~ ^[0-9a-f]{64}$ ]]; then
    chmod 0600 "$f"
    return
  fi
  s="$(postgresql_new_secret)" || return 1
  (
    umask 077
    printf '%s\n' "$s" | write_atomic "$f" 0600
  )
}

# postgresql_password: the admin password recorded in /root/vps-apps-credentials.txt. Fails, and
# prints nothing, without one of the generated shape (64 lowercase hex characters).
postgresql_password() {
  local f pw
  f="$(postgresql_cred_file)"
  [ -f "$f" ] || return 1
  pw="$(sed -n 's/^Password: //p' "$f" | head -n 1)"
  [[ "$pw" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$pw"
}

# postgresql_write_credentials <password>: /root/vps-apps-credentials.txt with the connection
# details and the password (root 0600, written whole: the server runs this one app), and the page's
# copy (root:vps-apps-page 0640), each replaced atomically. Only a password of the generated shape
# is written. printf and the function call are in this shell: the password is on no command line.
postgresql_write_credentials() {
  local pw="$1" cred
  [[ "$pw" =~ ^[0-9a-f]{64}$ ]] || return 1
  cred="$(postgresql_cred_file)"
  (
    umask 077
    mkdir -p "$(dirname "$cred")" &&
      printf 'PostgreSQL, generated on this server\nServer page: https://%s/_server/ (log in with the server'"'"'s root password)\nHost: %s\nPort: 5432\nDatabase: app\nUser: admin\nPassword: %s\nConnection string: postgresql://admin:%s@%s:5432/app?sslmode=verify-full&sslrootcert=system\n' \
        "$VA_HOST" "$VA_HOST" "$pw" "$pw" "$VA_HOST" | write_atomic "$cred" 0600
  ) || return 1
  printf '%s\n' "$pw" | page_install_file "$(postgresql_page_password_file)" 0640 "root:$VA_PAGE_USER"
}

postgresql_status_file() {
  printf '%s/page-status/status.json' "$(app_data_dir)"
}

# postgresql_page_host_file: the server's own name for the page, the one PostgreSQL's certificate
# is for. The page is also served on every extra domain, so it cannot take the name from the
# request.
postgresql_page_host_file() {
  printf '%s/page-status/host' "$(app_data_dir)"
}

# postgresql_write_status <state> <message>: the status the page shows, replaced atomically, mode
# 0644. state is none, working, done or failed. Never carries a password.
postgresql_write_status() {
  local f
  f="$(postgresql_status_file)"
  mkdir -p "$(dirname "$f")" || return 1
  jq -n --arg s "$1" --arg m "$2" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{state: $s, message: $m, updated: $t}' | write_atomic "$f" 0644
}

# postgresql_prepare_page: what the host keeps for the page: the page's user and the password check
# (page_auth_prepare); /run/vps-apps-postgresql/inbox (the page user's, 0700) and work (root's,
# 0700, where the root unit takes a request), now and at every boot; the password copy's directory
# (root:vps-apps-page 0750); the status directory (0755) with the server's name and, the first
# time, an empty status. Every step checks its result, since callers run it inside a condition,
# where errexit is off.
postgresql_prepare_page() {
  local uid gid run keydir status_dir tmpfiles host_file
  page_auth_prepare || return 1
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  run="$(postgresql_run_dir)"
  keydir="$(dirname "$(postgresql_page_password_file)")"
  status_dir="$(app_data_dir)/page-status"
  if ! { mkdir -p "$run/inbox" "$run/work" "$keydir" "$status_dir" && chmod 0755 "$run" "$status_dir" &&
    chown "$uid:$gid" "$run/inbox" && chmod 0700 "$run/inbox" "$run/work" &&
    chown "root:$VA_PAGE_USER" "$keydir" && chmod 0750 "$keydir"; }; then
    log "postgresql: cannot make the page's directories"
    return 1
  fi
  host_file="$(postgresql_page_host_file)"
  if [ "$(cat "$host_file" 2>/dev/null)" != "$VA_HOST" ]; then
    printf '%s\n' "$VA_HOST" | write_atomic "$host_file" 0644 || return 1
  fi
  if [ ! -f "$(postgresql_status_file)" ]; then
    postgresql_write_status none "" || return 1
  fi
  tmpfiles="$(p /etc/tmpfiles.d)"
  mkdir -p "$tmpfiles" || return 1
  write_atomic "$tmpfiles/vps-apps-postgresql.conf" 0644 <<CONF
# vps-apps postgresql: the server page's inbox and the root unit's work directory (tmpfs).
d /run/vps-apps-postgresql 0755 root root -
d /run/vps-apps-postgresql/inbox 0700 $VA_PAGE_USER $VA_PAGE_USER -
d /run/vps-apps-postgresql/work 0700 root root -
CONF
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

# postgresql_memory: "<shared_buffers> <effective_cache_size>" from the RAM: 25 % and 75 % of
# MemTotal, rounded down to whole MB, the sizes PostgreSQL's documentation starts from for a
# dedicated server (https://www.postgresql.org/docs/18/runtime-config-resource.html). Fails when
# /proc/meminfo has no MemTotal.
postgresql_memory() {
  local kib
  kib="$(awk '$1 == "MemTotal:" { print $2; exit }' "$(p /proc/meminfo)" 2>/dev/null)"
  if ! [[ "$kib" =~ ^[1-9][0-9]*$ ]]; then
    log "postgresql: cannot read MemTotal from /proc/meminfo"
    return 1
  fi
  printf '%sMB %sMB\n' "$((kib / 4096))" "$((kib * 3 / 4096))"
}

# postgresql_image_uid <image>: the uid of the user postgres in the image, from a one-off container
# with no network. Fails unless it is a number other than 0.
postgresql_image_uid() {
  local uid
  uid="$(docker run --rm --network none --entrypoint id "$1" -u postgres)" || return 1
  if ! [[ "$uid" =~ ^[1-9][0-9]*$ ]]; then
    log "postgresql: the image's postgres user has no usable uid"
    return 1
  fi
  printf '%s\n' "$uid"
}

# postgresql_env_get <key>: a value from the app's .env, read as data.
postgresql_env_get() {
  sed -n "s/^$1=//p" "$(app_data_dir)/.env" 2>/dev/null | head -n 1
}

# postgresql_write_env: the .env from env.tmpl, mode 0600. The images and PG_UID are resolved before
# it is written, so a failure leaves no .env.
postgresql_write_env() {
  local data line out="" key image page_image uid gid pg_uid mem
  data="$(app_data_dir)"
  image="$(resolve_image_digest "$VA_POSTGRESQL_IMAGE_REF")" || return 1
  page_image="$(resolve_image_digest "$VA_PAGE_IMAGE_REF")" || return 1
  pg_uid="$(postgresql_image_uid "$image")" || return 1
  mem="$(postgresql_memory)" || return 1
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  local -A vars=(
    [POSTGRES_IMAGE]="$image" [POSTGRES_IMAGE_REF]="$VA_POSTGRESQL_IMAGE_REF"
    [PAGE_IMAGE]="$page_image" [PAGE_IMAGE_REF]="$VA_PAGE_IMAGE_REF" [PAGE_UID]="$uid" [PAGE_GID]="$gid"
    [PG_UID]="$pg_uid" [VA_SITE_ADDRS]="$(app_site_addrs)"
    [PG_SHARED_BUFFERS]="${mem% *}" [PG_EFFECTIVE_CACHE_SIZE]="${mem#* }"
  )
  while IFS= read -r line || [ -n "$line" ]; do
    for key in "${!vars[@]}"; do
      line="${line//@${key}@/"${vars[$key]}"}"
    done
    out+="$line"$'\n'
  done <"$VA_APP_DIR/env.tmpl"
  printf '%s' "$out" | write_atomic "$data/.env" 0600
}

# postgresql_prepare_data_dir: the data directory, root's, 0700. Only root on the host goes in: the
# containers get their files through bind mounts, which dockerd (root) sets up. tls/ inside it
# belongs to the image's postgres uid, and that uid may be a system account's on the host; with the
# data directory closed, no process of that account can read the key or change the pair.
postgresql_prepare_data_dir() {
  local data
  data="$(app_data_dir)"
  if ! { mkdir -p "$data" && chown root:root "$data" && chmod 0700 "$data"; }; then
    log "postgresql: cannot make the data directory"
    return 1
  fi
}

# postgresql_prepare_tls: tls/, owned by PG_UID from the .env, mode 0700. Its content (the pair
# certsync installs) is kept.
postgresql_prepare_tls() {
  local dir pg_uid
  dir="$(app_data_dir)/tls"
  pg_uid="$(postgresql_env_get PG_UID)"
  if ! [[ "$pg_uid" =~ ^[1-9][0-9]*$ ]]; then
    log "postgresql: the .env has no PG_UID, the image's postgres uid"
    return 1
  fi
  if ! { mkdir -p "$dir" && chown "$pg_uid" "$dir" && chmod 0700 "$dir"; }; then
    log "postgresql: cannot make the TLS directory"
    return 1
  fi
}

# postgresql_prepare_credentials: the credentials file and the page's copy with the recorded
# password, or a new generated one when none is recorded. app_prepare runs it under the
# new-password lock (postgresql_with_lock), so it never writes between a password change and that
# change's own write of the files.
postgresql_prepare_credentials() {
  local pw
  pw="$(postgresql_password)" || pw="$(postgresql_new_secret)" || return 1
  postgresql_write_credentials "$pw"
}

# app_prepare: the hba rules (every run), the superuser's password and the admin password (made
# once, kept on a re-run), the page's paths, the .env (made once, so the pinned digests, PG_UID and
# the memory settings stay on a re-run), the TLS directory, the certificate's timer and the
# new-password units. No container is started and no port published.
app_prepare() {
  postgresql_prepare_data_dir || return 1
  postgresql_write_hba || return 1
  postgresql_write_superuser_password || return 1
  postgresql_prepare_page || return 1
  if ! postgresql_with_lock postgresql_prepare_credentials; then
    log "postgresql: cannot write the credentials file and the page's copy"
    return 1
  fi
  if [ ! -f "$(app_data_dir)/.env" ]; then
    postgresql_write_env || return 1
  fi
  postgresql_prepare_tls || return 1
  postgresql_install_cert_units || return 1
  postgresql_install_newpass_units
}

app_up_setup() {
  # PostgreSQL alone: the page starts only in app_expose, once there is something safe to show.
  app_compose up -d postgres
}

# postgresql_ready: PostgreSQL accepts connections on its socket inside the container, and it is
# the server for good: during its first start the image's entrypoint runs a temporary server on the
# same socket (to make the cluster's first database), then stops it and execs PostgreSQL as PID 1.
postgresql_ready() {
  # shellcheck disable=SC2016 # expanded by the container's sh, not here
  app_compose exec -T postgres sh -c 'pg_isready -q && [ "$(cat /proc/1/comm)" = postgres ]' >/dev/null 2>&1
}

# postgresql_wait_ready: wait, bounded by VA_POSTGRESQL_WAIT (300 seconds), until PostgreSQL is
# ready on its socket; a first start makes the cluster before it serves.
postgresql_wait_ready() {
  local deadline
  deadline=$((SECONDS + ${VA_POSTGRESQL_WAIT:-300}))
  until postgresql_ready; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "postgresql: not ready on its socket"
      return 1
    fi
    sleep "${VA_POSTGRESQL_INTERVAL:-2}"
  done
}

# postgresql_super_sql [-d <db>] <sql>: run SQL as the superuser, over the socket inside the
# container (peer, as the OS user postgres), connected to <db> (app by default). The SQL reaches
# psql on its stdin through printf, a builtin, so it is on no command line; psql stops at the first
# error, runs each statement on its own (CREATE DATABASE cannot run in a transaction), and prints
# no command tags (-q).
postgresql_super_sql() {
  local db=app
  if [ "${1:-}" = -d ]; then
    db="$2"
    shift 2
  fi
  printf '%s\n' "$1" | app_compose exec -T -u postgres postgres psql -X -q -v ON_ERROR_STOP=1 -d "$db"
}

# postgresql_password_sql <password>: the SQL that gives admin this password, for a superuser
# session. A failing statement is written to the server log with its text by default
# (log_min_error_statement = error), and a customer may turn on log_statement, a duration log or
# pg_stat_statements later, so the session first turns each of them off for itself (these settings
# are the superuser's to change; pg_stat_statements.track_utility is a plain placeholder when the
# module is not loaded), then sends the password. psql's own error lines carry the failing
# statement's text at the default verbosity, so the session starts with terse errors. The password
# is a quoted literal; only one of the generated shape (64 lowercase hex characters) is taken, so
# it has nothing to escape.
postgresql_password_sql() {
  [[ "$1" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' '\set VERBOSITY terse' "SET log_statement = 'none';" "SET log_min_error_statement = 'panic';" \
    'SET log_min_duration_statement = -1;' 'SET log_min_duration_sample = -1;' \
    'SET log_transaction_sample_rate = 0;' 'SET pg_stat_statements.track_utility = off;' \
    "ALTER ROLE admin PASSWORD '$1';"
}

# postgresql_set_admin_password <password>: admin's password, set over the socket, in the
# maintenance database. Nothing is logged: neither the SQL nor, by the settings above, the server.
postgresql_set_admin_password() {
  local sql
  sql="$(postgresql_password_sql "$1")" || return 1
  postgresql_super_sql -d postgres "$sql"
}

# postgresql_socket_login <password>: admin opens app over the socket inside the container with
# this password (hba rule 2, scram-sha-256). PGPASSWORD is exported only in the subshell that runs
# the exec, and named on its command line without a value, so docker compose reads the value from
# its environment. -w: never prompt.
postgresql_socket_login() {
  local out
  [[ "$1" =~ ^[0-9a-f]{64}$ ]] || return 1
  out="$(
    # shellcheck disable=SC2030 # local to this subshell on purpose: it must not outlive the client
    export PGPASSWORD="$1"
    app_compose exec -T -e PGPASSWORD postgres psql -X -w -U admin -d app -tA -c 'SELECT 1'
  )" || return 1
  [ "$out" = 1 ]
}

# postgresql_admin_sql: the role admin (not a superuser) and the database app it owns, for the
# maintenance database. Both are made only when missing: the role in a DO block that checks
# pg_roles (an existing one gets the same attributes again); the database by \gexec, as a statement
# of its own, since CREATE DATABASE runs in no block or transaction.
postgresql_admin_sql() {
  cat <<'SQL'
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'admin') THEN
    CREATE ROLE admin LOGIN CREATEDB CREATEROLE NOSUPERUSER;
  ELSE
    ALTER ROLE admin LOGIN CREATEDB CREATEROLE NOSUPERUSER;
  END IF;
END
$$;
SELECT 'CREATE DATABASE app OWNER admin' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'app')\gexec
ALTER DATABASE app OWNER TO admin;
SQL
}

# app_create_admin <password-file>: admin and app, made as the superuser over the socket, pgvector
# in app, then admin's recorded password proven to open app over the socket. On a rerun the
# statements make nothing twice, and the password is set only when the recorded one does not open
# app already. The password file is read for one thing only: the page login's fallback, the install
# password's hash, for a server whose root has no password (page_set_install_password).
app_create_admin() {
  local pw
  if ! pw="$(postgresql_password)"; then
    log "postgresql: no generated admin password in the credentials file"
    return 1
  fi
  postgresql_wait_ready || return 1
  if ! postgresql_super_sql -d postgres "$(postgresql_admin_sql)"; then
    log "postgresql: cannot create the admin role and the app database"
    return 1
  fi
  if ! postgresql_super_sql -d app 'CREATE EXTENSION IF NOT EXISTS vector;'; then
    log "postgresql: cannot create the vector extension in app"
    return 1
  fi
  if ! postgresql_socket_login "$pw" 2>/dev/null; then
    if ! postgresql_set_admin_password "$pw"; then
      log "postgresql: cannot set the admin password"
      return 1
    fi
    if ! postgresql_socket_login "$pw"; then
      log "postgresql: the admin password does not open the app database over the socket"
      return 1
    fi
  fi
  page_set_install_password "$1"
}

# --- The certificate (certsync.sh and its timer) ------------------------------------------------
#
# PostgreSQL serves the certificate the proxy obtains for the server's own name (the page is a site
# on that name, so Caddy gets it and renews it). Caddy keeps it in the proxy's data volume as
# caddy/certificates/<issuer>/<host>/<host>.crt (the chain, the server's own certificate first) and
# <host>.key, with one issuer directory per ACME CA it has used. postgresql_cert_sync, run as root
# by certsync.sh from its timers (twice a day and after boot) and by app_expose once, copies the
# pair for VA_HOST into tls/ when it differs from the one there, then asks PostgreSQL to reload:
# open connections keep their session, new ones get the new certificate. A reload that finds a bad
# pair keeps the old one (PostgreSQL logs "SSL configuration was not reloaded").

# The proxy's Caddy data volume: caddy_data of the compose project vps-apps-proxy
# (base/proxy/compose.yml).
VA_POSTGRESQL_CADDY_VOLUME=vps-apps-proxy_caddy_data
# A chain or key file larger than this is not one Caddy wrote: it is not read.
VA_POSTGRESQL_CERT_MAX=65536

postgresql_tls_dir() {
  printf '%s/tls' "$(app_data_dir)"
}

postgresql_cert_expiry_file() {
  printf '%s/page-status/cert-expiry' "$(app_data_dir)"
}

# postgresql_put_unit <path>: stdin as the unit file, mode 0644, replaced atomically, unless the
# file already holds exactly that with that mode: then it is left alone. Sets
# VA_POSTGRESQL_UNITS_WRITTEN=yes when it wrote.
postgresql_put_unit() {
  local tmp
  tmp="$(mktemp "$(dirname "$1")/.unit.XXXXXX")" || return 1
  if ! cat >"$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if [ -f "$1" ] && cmp -s "$tmp" "$1" && [ "$(stat -c %a "$1")" = 644 ]; then
    rm -f "$tmp"
    return 0
  fi
  if ! { chmod 0644 "$tmp" && mv -f "$tmp" "$1"; }; then
    rm -f "$tmp"
    return 1
  fi
  VA_POSTGRESQL_UNITS_WRITTEN=yes
}

# postgresql_units_settled <unit...>: no unit file was written by this run (postgresql_put_unit) and
# systemd has every one of these units as it is on disk (no daemon-reload pending for it).
postgresql_units_settled() {
  local u
  [ -z "${VA_POSTGRESQL_UNITS_WRITTEN:-}" ] || return 1
  for u in "$@"; do
    [ "$(systemctl show --property=NeedDaemonReload --value "$u" 2>/dev/null)" != yes ] || return 1
  done
}

# postgresql_unit_running <unit>: the unit active, started when it is not (a failed state cleared
# first: a path unit that hit its trigger limit stays failed until then). No file changes.
postgresql_unit_running() {
  systemctl is-active --quiet "$1" 2>/dev/null && return 0
  systemctl reset-failed "$1" >/dev/null 2>&1 || true
  systemctl start "$1"
}

# postgresql_install_cert_units: the oneshot service that runs certsync.sh, and its two timers,
# enabled. The service runs as root (no User=): it reads the proxy's volume and gives the files to
# PostgreSQL's uid. Its exit 75 (EX_TEMPFAIL: the proxy has no certificate for the name yet, as
# right after install) counts as a success (SuccessExitStatus): nothing is wrong with the unit, the
# next run looks again. certsync.sh gives that one result its own code, so exit 1, which bash also
# uses for a failure of the script itself (a library it cannot load, say), is never hidden. Exit 2,
# an error, and any other code leave it failed.
#   - vps-apps-postgresql-cert.timer, twice a day: enough for certificates of 90 days and shorter,
#     which Caddy renews at a third of their life left. The random delay spreads the servers' runs,
#     and Persistent runs a missed one at the next boot.
#   - vps-apps-postgresql-cert-boot.timer, two minutes after every boot, without a random delay:
#     systemd applies RandomizedDelaySec to every trigger of a timer, so the boot run has a timer of
#     its own. A pair left unmatched by a run cut between its two renames is put right soon after
#     the server comes back, not up to an hour later. systemd also runs it at once when the timer
#     first starts more than two minutes after boot, as at install, which is harmless.
# Each file is written only when it differs, and systemd is reloaded and the timers enabled only
# when a file was written, systemd still has an older copy, or a timer is not enabled, so on a
# server that has them (rc update) nothing changes. A timer that is enabled but not active
# (stopped) is started again.
postgresql_install_cert_units() {
  local unit_dir
  unit_dir="$(p /etc/systemd/system)"
  mkdir -p "$unit_dir" || return 1
  VA_POSTGRESQL_UNITS_WRITTEN=""
  postgresql_put_unit "$unit_dir/vps-apps-postgresql-cert.service" <<'UNIT' || return 1
[Unit]
Description=vps-apps: give PostgreSQL the proxy's certificate for the server's name
After=docker.service

[Service]
Type=oneshot
ExecStart=/bin/bash /opt/vps-apps/current/apps/postgresql/certsync.sh
SuccessExitStatus=75
UMask=0077
TimeoutStartSec=10min
UNIT
  postgresql_put_unit "$unit_dir/vps-apps-postgresql-cert.timer" <<'UNIT' || return 1
[Unit]
Description=vps-apps: check the proxy's certificate for PostgreSQL twice a day

[Timer]
OnCalendar=*-*-* 00/12:00:00
RandomizedDelaySec=1h
Persistent=true
Unit=vps-apps-postgresql-cert.service

[Install]
WantedBy=timers.target
UNIT
  postgresql_put_unit "$unit_dir/vps-apps-postgresql-cert-boot.timer" <<'UNIT' || return 1
[Unit]
Description=vps-apps: check the proxy's certificate for PostgreSQL after boot

[Timer]
OnBootSec=2min
Unit=vps-apps-postgresql-cert.service

[Install]
WantedBy=timers.target
UNIT
  local timer
  if ! { postgresql_units_settled vps-apps-postgresql-cert.service vps-apps-postgresql-cert.timer \
    vps-apps-postgresql-cert-boot.timer &&
    systemctl is-enabled --quiet vps-apps-postgresql-cert.timer 2>/dev/null &&
    systemctl is-enabled --quiet vps-apps-postgresql-cert-boot.timer 2>/dev/null; }; then
    systemctl daemon-reload || return 1
    for timer in vps-apps-postgresql-cert.timer vps-apps-postgresql-cert-boot.timer; do
      systemctl enable --now "$timer" || return 1
    done
  fi
  for timer in vps-apps-postgresql-cert.timer vps-apps-postgresql-cert-boot.timer; do
    postgresql_unit_running "$timer" || return 1
  done
}

# postgresql_cert_log <message>: to the install log and to stderr (the unit's journal).
postgresql_cert_log() {
  log "postgresql: $*"
  printf 'postgresql: %s\n' "$*" >&2
}

# postgresql_caddy_certs: the directory where Caddy keeps its certificates, in the proxy's volume.
postgresql_caddy_certs() {
  local mnt
  mnt="$(docker volume inspect --format '{{.Mountpoint}}' "$VA_POSTGRESQL_CADDY_VOLUME" 2>/dev/null)" || return 1
  [[ "$mnt" == /* ]] || return 1
  printf '%s/caddy/certificates\n' "$mnt"
}

# postgresql_cert_source_ok <storage> <file>: the file is a regular file inside the storage once
# every link is followed, and no larger than VA_POSTGRESQL_CERT_MAX. The proxy's container writes
# the storage; a link it left there must not make root copy a file from elsewhere on the host.
postgresql_cert_source_ok() {
  local root real size
  root="$(realpath -e -- "$1" 2>/dev/null)" || return 1
  real="$(realpath -e -- "$2" 2>/dev/null)" || return 1
  [[ "$real" == "$root"/* ]] && [ -f "$real" ] || return 1
  size="$(stat -c %s -- "$real")" || return 1
  [ "$size" -le "$VA_POSTGRESQL_CERT_MAX" ]
}

# postgresql_cert_names <crt>: the DNS names the certificate is for, one per line: its
# subjectAltName DNS entries, or its subject's common name when it has none (what libpq's
# verify-full checks).
postgresql_cert_names() {
  local san
  san="$(openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null | tail -n +2 | tr ',' '\n' |
    sed -n 's/^[[:space:]]*DNS://p')"
  if [ -n "$san" ]; then
    printf '%s\n' "$san"
    return
  fi
  openssl x509 -in "$1" -noout -subject -nameopt multiline 2>/dev/null |
    sed -n 's/^[[:space:]]*commonName[[:space:]]*= //p'
}

# postgresql_cert_date <crt>: the certificate's notAfter as YYYY-MM-DD (UTC).
postgresql_cert_date() {
  local end
  end="$(openssl x509 -in "$1" -noout -enddate 2>/dev/null)" || return 1
  [ -n "${end#notAfter=}" ] || return 1
  date -u -d "${end#notAfter=}" +%F 2>/dev/null
}

# postgresql_cert_check <crt> <key>: prints the certificate's notAfter in seconds since 1970 when
# the pair can serve VA_HOST: the first certificate in the file (the server's own) parses, has not
# expired, names VA_HOST exactly (a wildcard does not count), its public key is the key's, and it
# verifies against the system's CA bundle (postgresql_cert_verifies). Otherwise prints why not and
# fails. openssl reads both files by path; nothing secret is on a command line.
postgresql_cert_check() {
  local crt="$1" key="$2" end epoch names cpub kpub
  if ! end="$(openssl x509 -in "$crt" -noout -enddate 2>/dev/null)" || [ -z "${end#notAfter=}" ] ||
    ! epoch="$(date -u -d "${end#notAfter=}" +%s 2>/dev/null)"; then
    echo "it cannot be read as a certificate"
    return 1
  fi
  if ! openssl x509 -in "$crt" -noout -checkend 0 >/dev/null 2>&1; then
    echo "it has expired"
    return 1
  fi
  names="$(postgresql_cert_names "$crt")"
  if ! grep -qxF -- "$VA_HOST" <<<"$names"; then
    echo "it is not for $VA_HOST"
    return 1
  fi
  # Both public keys through the same encoder, so the same key compares equal.
  cpub="$(openssl x509 -in "$crt" -noout -pubkey 2>/dev/null | openssl pkey -pubin -pubout 2>/dev/null)"
  kpub="$(openssl pkey -in "$key" -pubout 2>/dev/null)"
  if [ -z "$kpub" ] || [ "$kpub" != "$cpub" ]; then
    echo "its key does not match it"
    return 1
  fi
  if ! postgresql_cert_verifies "$crt"; then
    echo "it does not verify against the system's CA certificates"
    return 1
  fi
  printf '%s\n' "$epoch"
}

# postgresql_cert_verifies <crt>: the first certificate in the file chains to a root in the system's
# CA bundle (postgresql_ca_bundle), the trust store a customer's client checks it against too,
# through the intermediates the CA sent with it, which Caddy stores after it in the same file and
# which count only as links of the chain (-untrusted), never as roots. No other store of the host's
# OpenSSL counts. A certificate that signs itself, or one from a CA the system does not trust, fails:
# whatever lies in the proxy's storage, PostgreSQL only ever gets a certificate a public CA issued.
postgresql_cert_verifies() {
  local bundle
  bundle="$(postgresql_ca_bundle)"
  [ -f "$bundle" ] || return 1
  openssl verify -no-CApath -no-CAstore -CAfile "$bundle" -untrusted "$1" -- "$1" >/dev/null 2>&1
}

# postgresql_cert_expiry: the installed certificate's notAfter as YYYY-MM-DD; fails without one.
postgresql_cert_expiry() {
  local crt
  crt="$(postgresql_tls_dir)/server.crt"
  [ -f "$crt" ] || return 1
  postgresql_cert_date "$crt"
}

# postgresql_write_cert_expiry: page-status/cert-expiry, the installed certificate's expiry date
# for the page (root 0644 in the 0755 status directory, which the page mounts read-only), replaced
# atomically; left alone when it already holds that date.
postgresql_write_cert_expiry() {
  local f day
  f="$(postgresql_cert_expiry_file)"
  day="$(postgresql_cert_expiry)" || return 1
  [ "$(cat "$f" 2>/dev/null)" != "$day" ] || return 0
  mkdir -p "$(dirname "$f")" || return 1
  printf '%s\n' "$day" | write_atomic "$f" 0644
}

# postgresql_cert_sync: give PostgreSQL the proxy's certificate for VA_HOST. Returns 0 when tls/
# holds the proxy's current pair (installed now, or there already), 1 when the proxy has no usable
# certificate for the name yet (tls/ is left as it is), 2 on an error. One run at a time (flock on
# fd 9, open only for the call), whether the timer or app_expose started it.
postgresql_cert_sync() {
  local lock rc=0
  lock="$(app_data_dir)/.certsync.lock"
  if ! { [ -d "$(app_data_dir)" ] && : >>"$lock"; } 2>/dev/null; then
    postgresql_cert_log "cannot open the certificate sync's lock"
    return 2
  fi
  (
    if ! flock -w 300 9; then
      postgresql_cert_log "another certificate sync still runs"
      exit 2
    fi
    postgresql_cert_sync_locked
  ) 9>>"$lock" || rc=$?
  return "$rc"
}

# postgresql_cert_issuer <storage> <crt>: the issuer directory the certificate is in, for the log,
# with any character outside A-Z a-z 0-9 . _ - shown as ?.
postgresql_cert_issuer() {
  local i="${2#"$1"/}"
  i="${i%%/*}"
  printf '%s' "${i//[^A-Za-z0-9._-]/?}"
}

# postgresql_cert_reload_marker: the file that says tls/ holds a pair (or, after rc update, the hba
# file holds rules: postgresql_update_hba) PostgreSQL may not have reloaded yet. In the data
# directory, root's: tls/ is mounted into the container and holds only the pair.
postgresql_cert_reload_marker() {
  printf '%s/cert-reload-pending' "$(app_data_dir)"
}

# postgresql_cert_reload: PostgreSQL reloads its configuration (pg_reload_conf() over the socket)
# when its container runs, by the container's state. A container that does not run reads the files
# at its next start, so there is nothing to reload. The pending marker is cleared only then, or
# after a reload that succeeded; a state that cannot be read, or a running container whose reload
# fails, returns 2 with the marker kept.
postgresql_cert_reload() {
  local state
  if ! state="$(app_compose ps --status running --quiet postgres 2>/dev/null)"; then
    postgresql_cert_log "cannot read the PostgreSQL container's state: the reload is left for the next run"
    return 2
  fi
  if [ -n "$state" ] && ! postgresql_super_sql -d postgres 'SELECT pg_reload_conf();' >/dev/null; then
    postgresql_cert_log "PostgreSQL did not reload its configuration: the next run tries again"
    return 2
  fi
  if ! rm -f -- "$(postgresql_cert_reload_marker)"; then
    postgresql_cert_log "cannot clear the pending reload"
    return 2
  fi
}

# postgresql_cert_stage_dir: tls-stage/ in the data directory, root's, 0700, made when missing;
# prints its path. Fails, logged, when it is not a directory of its own (a link, say) or not on the
# file system of tls/: a rename into tls/ must be one atomic step, never a copy.
postgresql_cert_stage_dir() {
  local stage tls
  stage="$(app_data_dir)/tls-stage"
  tls="$(postgresql_tls_dir)"
  if ! { { [ -d "$stage" ] && [ ! -L "$stage" ]; } || { [ ! -e "$stage" ] && [ ! -L "$stage" ] && mkdir "$stage"; }; } ||
    ! { chown root:root "$stage" && chmod 0700 "$stage"; }; then
    postgresql_cert_log "cannot prepare the staging directory for the certificate"
    return 1
  fi
  if [ "$(stat -c %d -- "$stage")" != "$(stat -c %d -- "$tls")" ]; then
    postgresql_cert_log "the staging directory is not on the TLS directory's file system"
    return 1
  fi
  printf '%s\n' "$stage"
}

# postgresql_cert_sync_locked: postgresql_cert_sync's work, under its lock.
#   1. Every <issuer>/<VA_HOST>/<VA_HOST>.crt in Caddy's storage with its .key is a candidate; one
#      that fails postgresql_cert_source_ok or postgresql_cert_check is skipped, with the reason
#      logged. Another name's directory, an extra domain's included, is never looked at.
#   2. The candidate with the latest notAfter wins. Byte for byte the pair in tls/: nothing is
#      written, and nothing reloaded unless an earlier run's reload is still pending (step 5); only
#      copies a cut run left in tls-stage/ (or in tls/, from an older release) are removed.
#   3. Otherwise both files are copied to temp files in tls-stage/ (postgresql_cert_stage_dir), at
#      most one byte more than VA_POSTGRESQL_CERT_MAX each, and the copies are checked again while
#      they are still root's 0600 files: no larger than the limit, then postgresql_cert_check, the
#      CA verification included. The source checks of step 1 and the copy are apart in time (Caddy
#      may renew in between, and the proxy's container writes the storage), so the copies, which are
#      what gets installed, decide. Only then do they get PG_UID and their mode (key 0600, which
#      PostgreSQL requires of a key its own user owns; certificate 0644), before anything is
#      renamed. tls-stage/ is root's and 0700, so no process with PostgreSQL's uid, which owns tls/,
#      can swap a copy for a link between its checks, its chown and its rename.
#   4. The key is renamed over server.key first, then the certificate over server.crt (mv -T: a
#      directory that took either name makes the rename fail, never moves the file into it): a
#      server.crt in place means its key is in place too, and a run cut between the two leaves a
#      pair that differs from the proxy's, which the next run replaces.
#   With no candidate in step 1 the result is 1, after a reload an earlier run left pending.
#   5. The reload (postgresql_cert_reload). It is marked pending in the data directory before the
#      first rename and cleared only once it is done, so a run that misses it leaves it to the next
#      one, which finds the pair unchanged and reloads all the same. Then the expiry for the page.
postgresql_cert_sync_locked() {
  local dir stage pg_uid certs f key issuer out ok best="" best_end=-1 kt ct day
  if ! valid_hostname "${VA_HOST:-}"; then
    postgresql_cert_log "no valid server name to look the certificate up for"
    return 2
  fi
  dir="$(postgresql_tls_dir)"
  pg_uid="$(postgresql_env_get PG_UID)"
  if ! [[ "$pg_uid" =~ ^[1-9][0-9]*$ ]] || [ ! -d "$dir" ]; then
    postgresql_cert_log "the TLS directory or the .env's PG_UID is missing"
    return 2
  fi
  if ! certs="$(postgresql_caddy_certs)"; then
    postgresql_cert_log "cannot find the proxy's volume $VA_POSTGRESQL_CADDY_VOLUME"
    return 2
  fi
  for f in "$certs"/*/"$VA_HOST/$VA_HOST.crt"; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    issuer="$(postgresql_cert_issuer "$certs" "$f")"
    key="${f%.crt}.key"
    if ! postgresql_cert_source_ok "$certs" "$f" || ! postgresql_cert_source_ok "$certs" "$key"; then
      postgresql_cert_log "skipped the certificate in $issuer: a file is missing, outside the proxy's storage or not a regular file"
      continue
    fi
    if ! out="$(postgresql_cert_check "$f" "$key")"; then
      postgresql_cert_log "skipped the certificate in $issuer: $out"
      continue
    fi
    if [ "$out" -gt "$best_end" ]; then
      best="$f"
      best_end="$out"
    fi
  done
  if [ -z "$best" ]; then
    postgresql_cert_log "no certificate for $VA_HOST in the proxy's storage yet"
    # A reload an earlier run left pending is for the pair in tls/, which is still what PostgreSQL
    # must load.
    if [ -e "$(postgresql_cert_reload_marker)" ]; then
      postgresql_cert_reload || return 2
    fi
    return 1
  fi
  key="${best%.crt}.key"
  if cmp -s -- "$best" "$dir/server.crt" && cmp -s -- "$key" "$dir/server.key"; then
    # The pair of an earlier run whose reload did not happen.
    if [ -e "$(postgresql_cert_reload_marker)" ]; then
      postgresql_cert_reload || return 2
    fi
    if ! postgresql_write_cert_expiry; then
      postgresql_cert_log "cannot write the certificate's expiry for the page"
      return 2
    fi
    # Copies a cut run left behind go here too, not only when a new pair comes: only once the
    # staging directory is checked to be root's own 0700 directory, and only by their names.
    if compgen -G "$(app_data_dir)/tls-stage/.new.*" >/dev/null || compgen -G "$dir/.new.*" >/dev/null; then
      stage="$(postgresql_cert_stage_dir)" || return 2
      rm -f -- "$stage"/.new.* "$dir"/.new.*
    fi
    return 0
  fi
  stage="$(postgresql_cert_stage_dir)" || return 2
  # Copies a cut run left behind: in the staging directory, or inside tls/ where an older release
  # staged them (rm removes a link, never what it points to).
  rm -f -- "$stage"/.new.* "$dir"/.new.*
  kt="" ct=""
  if ! { kt="$(mktemp "$stage/.new.XXXXXX")" && ct="$(mktemp "$stage/.new.XXXXXX")" &&
    head -c "$((VA_POSTGRESQL_CERT_MAX + 1))" -- "$key" >"$kt" &&
    head -c "$((VA_POSTGRESQL_CERT_MAX + 1))" -- "$best" >"$ct"; }; then
    rm -f -- "$kt" "$ct"
    postgresql_cert_log "cannot copy the certificate into the staging directory"
    return 2
  fi
  # The copies are what gets installed, so they are what is checked, while they are still root's.
  ok=no
  if [ "$(stat -c %s -- "$kt")" -gt "$VA_POSTGRESQL_CERT_MAX" ] ||
    [ "$(stat -c %s -- "$ct")" -gt "$VA_POSTGRESQL_CERT_MAX" ]; then
    out="a file is larger than $VA_POSTGRESQL_CERT_MAX bytes"
  elif out="$(postgresql_cert_check "$ct" "$kt")"; then
    ok=yes
  fi
  if [ "$ok" != yes ]; then
    rm -f -- "$kt" "$ct"
    postgresql_cert_log "the certificate changed while it was copied ($out): the next run takes it"
    return 2
  fi
  if ! { chown "$pg_uid" "$kt" && chmod 0600 "$kt" && chown "$pg_uid" "$ct" && chmod 0644 "$ct"; }; then
    rm -f -- "$kt" "$ct"
    postgresql_cert_log "cannot give the certificate's copies to PostgreSQL's user"
    return 2
  fi
  # Before the first rename: from here on, a run that ends before its reload leaves it pending.
  if ! : >"$(postgresql_cert_reload_marker)"; then
    rm -f -- "$kt" "$ct"
    postgresql_cert_log "cannot mark the reload as pending"
    return 2
  fi
  if ! mv -fT "$kt" "$dir/server.key"; then
    rm -f -- "$kt" "$ct"
    postgresql_cert_log "cannot put the new key in place"
    return 2
  fi
  if ! mv -fT "$ct" "$dir/server.crt"; then
    rm -f -- "$ct"
    postgresql_cert_log "cannot put the new certificate in place, after its key: the next run puts the pair right"
    return 2
  fi
  day="$(postgresql_cert_expiry)" || day=unknown
  issuer="$(postgresql_cert_issuer "$certs" "$best")"
  postgresql_cert_log "installed the certificate for $VA_HOST from $issuer, valid until $day"
  postgresql_cert_reload || return 2
  if ! postgresql_write_cert_expiry; then
    postgresql_cert_log "cannot write the certificate's expiry for the page"
    return 2
  fi
  return 0
}

# --- Exposure (app_expose, app_ready_check, app_domain_added) ------------------------------------
#
# app_expose puts PostgreSQL on the internet only after a client on the server's own address has
# proved what a customer gets there: admin opens app over TLS with the certificate verified against
# the system's CA store, and a connection without TLS is refused by the hba rules before a password
# is asked. The firewall opens 5432 last. Until then the host's rules drop 5432 from the outside
# even while PostgreSQL publishes it (DOCKER-USER drops the outside interface for any port that
# /etc/vps-apps/open-ports does not list).

# The page's path prefix on the server's names, and PostgreSQL's port.
VA_POSTGRESQL_PAGE_PREFIX=/_server
VA_POSTGRESQL_PORT=5432

# postgresql_page_exec <command...>: a command in the page's container.
postgresql_page_exec() {
  app_compose exec -T page "$@"
}

# postgresql_ca_bundle: the host's CA bundle, the system trust store a customer's client also has,
# which the proofs give psql as sslrootcert.
postgresql_ca_bundle() {
  p /etc/ssl/certs/ca-certificates.crt
}

# postgresql_reason <output>: the line of psql's or docker's output that says why it failed (the
# first that names an error, else the first), printable characters only, at most 300, for the log.
postgresql_reason() {
  local line
  line="$(grep -m 1 -iE 'error|fatal' <<<"$1")" || line="$(grep -m 1 . <<<"$1")" || line=""
  line="${line//[^[:print:]]/}"
  printf '%s' "${line:0:300}"
}

# postgresql_net_psql <sslmode> [-e PGPASSWORD]: psql as a client of the server's own address
# (host=VA_HOST for the certificate's name, hostaddr=VA_IP so no DNS answer decides where it goes),
# SELECT 1 as admin in app. Prints psql's output and its errors. It runs in a one-off container of the image PostgreSQL
# runs (pinned in the .env and on the host already: --pull never) on the host network, never inside
# PostgreSQL's container: that container's traffic to the public address enters the host's input
# chain, which drops it. From the host's own network namespace, Docker's nat rule takes the
# connection to the published port: the path a customer's connection takes once the firewall lets
# the outside in. The container runs as PostgreSQL's uid with a read-only root, no capabilities and
# no way to gain privileges; the CA bundle is mounted read-only (--mount fails on a missing file
# instead of making an empty directory). With -e PGPASSWORD the caller's PGPASSWORD is passed by
# name only, so its value is on no command line; without it the client gets no password at all.
# gssencmode=disable: the connection asks for TLS or nothing, never GSSAPI encryption.
postgresql_net_psql() {
  local mode="$1" image uid ca
  local -a env=()
  if [ "$#" -eq 3 ] && [ "$2" = -e ] && [ "$3" = PGPASSWORD ]; then
    env=(-e PGPASSWORD)
  elif [ "$#" -ne 1 ]; then
    echo "error: postgresql_net_psql takes <sslmode> [-e PGPASSWORD]"
    return 1
  fi
  image="$(postgresql_env_get POSTGRES_IMAGE)"
  uid="$(postgresql_env_get PG_UID)"
  ca="$(postgresql_ca_bundle)"
  if ! [[ "$image" =~ ^[a-z0-9][a-z0-9./_-]*@sha256:[0-9a-f]{64}$ ]] || ! [[ "$uid" =~ ^[1-9][0-9]*$ ]]; then
    echo "error: the .env has no pinned PostgreSQL image or no PG_UID"
    return 1
  fi
  if ! valid_hostname "${VA_HOST:-}" || ! valid_ipv4 "${VA_IP:-}"; then
    echo "error: no valid server name or address"
    return 1
  fi
  if [ ! -f "$ca" ]; then
    echo "error: no CA bundle at $ca"
    return 1
  fi
  docker run --rm --pull never --network host --read-only --cap-drop ALL \
    --security-opt no-new-privileges --user "$uid" "${env[@]}" \
    --mount "type=bind,source=$ca,target=/etc/vps-apps/ca.crt,readonly" --entrypoint psql "$image" \
    "host=$VA_HOST hostaddr=$VA_IP port=$VA_POSTGRESQL_PORT dbname=app user=admin sslmode=$mode sslrootcert=/etc/vps-apps/ca.crt gssencmode=disable connect_timeout=10" \
    -X -w -tA -c 'SELECT 1' 2>&1
}

# postgresql_tls_login <password>: admin opens app over TLS on the server's address with this
# password, the certificate verified for VA_HOST against the CA bundle (sslmode=verify-full).
# PGPASSWORD is exported only in the subshell that runs the client. On a failure the reason goes to
# stderr; only a password of the generated shape is tried.
postgresql_tls_login() {
  local out rc=0
  [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]] || return 1
  out="$(
    # shellcheck disable=SC2030,SC2031 # local to this subshell on purpose: it must not outlive the client
    export PGPASSWORD="$1"
    postgresql_net_psql verify-full -e PGPASSWORD
  )" || rc=$?
  if [ "$rc" -eq 0 ] && [ "$(tail -n 1 <<<"$out")" = 1 ]; then
    return 0
  fi
  postgresql_reason "$out" >&2
  return 1
}

# postgresql_plain_refused: a connection without TLS to the same address is refused by PostgreSQL's
# hba rules, before any password is asked ("no encryption"). Any other end does not count: one
# that got in, one that reached the password stage, or one that PostgreSQL never answered
# (connection refused, a timeout), which proves nothing about the rules. No password is given. On
# a failure the reason goes to stderr.
postgresql_plain_refused() {
  local out rc=0
  out="$(postgresql_net_psql disable)" || rc=$?
  if [ "$rc" -ne 0 ] && [[ "$out" == *"pg_hba.conf rejects connection for host "*", no encryption"* ]]; then
    return 0
  fi
  if [ "$rc" -eq 0 ]; then
    echo "a connection without TLS got in" >&2
  else
    postgresql_reason "$out" >&2
  fi
  return 1
}

# postgresql_wait_cert: postgresql_cert_sync until tls/ holds the proxy's certificate for VA_HOST,
# VA_POSTGRESQL_CERT_TRIES times (60), VA_POSTGRESQL_CERT_INTERVAL seconds apart (5): five minutes
# for the proxy to obtain it. A sync that errors (exit 2) ends the wait at once. The sync's own
# lines still reach the install log; its stderr copy of them is dropped.
postgresql_wait_cert() {
  local i rc tries="${VA_POSTGRESQL_CERT_TRIES:-60}"
  for ((i = 1; i <= tries; i++)); do
    rc=0
    postgresql_cert_sync 2>/dev/null || rc=$?
    case "$rc" in
      0) return 0 ;;
      1) ;;
      *)
        log "postgresql: the certificate for $VA_HOST could not be installed"
        return 1
        ;;
    esac
    [ "$i" -eq "$tries" ] || sleep "${VA_POSTGRESQL_CERT_INTERVAL:-5}"
  done
  log "postgresql: no certificate for $VA_HOST from the proxy after $tries tries"
  return 1
}

# postgresql_open_port: list 5432/tcp in /etc/vps-apps/open-ports through the firewall's own apply
# (base/50-firewall.sh, as rc port open does), so the host and the DOCKER-USER rules let customers
# in. Every port already listed is kept; one already there is left as it is, never listed twice.
# On a failure nothing changes.
postgresql_open_port() {
  local file cand current entry="$VA_POSTGRESQL_PORT/tcp"
  file="$(p /etc/vps-apps/open-ports)"
  fw_lock
  current="$(fw_open_ports "$file")" || return 1
  if grep -qxF "$entry" <<<"$current"; then
    return 0
  fi
  mkdir -p "$(dirname "$file")" || return 1
  cand="$(mktemp "$(dirname "$file")/.open-ports.XXXXXX")" || return 1
  {
    [ -z "$current" ] || printf '%s\n' "$current"
    printf '%s\n' "$entry"
  } >"$cand"
  if ! firewall_apply "$cand"; then
    rm -f "$cand"
    log "postgresql: the firewall did not take $entry"
    return 1
  fi
}

# postgresql_back_to_setup: after a failure once the page went on the server's names. The marker
# goes first, so rc names the setup file again; then the stack starts again from it, which
# recreates PostgreSQL on its socket only, publishing nothing, and the page off the proxy's
# network; then the failed page is shown on the server's name, which the page no longer serves.
# When that start fails, or the marker cannot be removed, the stack is taken down, so nothing stays
# published either way. The firewall is left alone: a 5432 an earlier run listed stays listed, and
# with nothing published it reaches nothing.
postgresql_back_to_setup() {
  rm -f "$(app_data_dir)/exposed"
  if [ -e "$(app_data_dir)/exposed" ] || ! app_compose up -d; then
    log "postgresql: cannot start the setup stack again, taking it down"
    app_compose down || true
  fi
  set_site_mode failed
}

# app_expose: refuses unless the password check answers (page_auth_ready: a service that cannot
# start fails here in seconds), the server has a valid address and the credentials file holds the
# admin password. Then, in this order:
#   1. the stack back in setup state (marker removed, PostgreSQL on its socket only, the page on no
#      proxy network), so a retry after a failed or cut run starts from the same place;
#   2. the page, asked in its own container, must answer a request without a session with the login
#      and nothing else (page_login_enforced_inside);
#   3. the marker, the site mode app, and the page recreated on the server's names (the expose
#      file; only the page: PostgreSQL keeps running from the setup file), so the proxy serves it
#      and keeps the certificate for VA_HOST;
#   4. the wait for that certificate, and its install in tls/ (postgresql_wait_cert);
#   5. PostgreSQL recreated from the expose file: ssl on with that certificate, 5432 published, still
#      closed to the outside by the firewall;
#   6. the TLS login proved, then the connection without TLS proved refused, on the server's
#      address;
#   7. 5432 opened in the firewall.
# A failure from step 3 on goes back to setup (postgresql_back_to_setup) and leaves 5432 as it was.
app_expose() {
  local pw err
  if ! page_auth_ready; then
    log "postgresql: refusing to expose, the password check does not answer"
    return 1
  fi
  if ! valid_ipv4 "${VA_IP:-}"; then
    log "postgresql: refusing to expose, no valid server address"
    return 1
  fi
  if ! pw="$(postgresql_password)"; then
    log "postgresql: refusing to expose, no generated admin password in the credentials file"
    return 1
  fi
  rm -f "$(app_data_dir)/exposed"
  if ! app_compose up -d; then
    log "postgresql: cannot bring the setup stack up before exposing"
    return 1
  fi
  postgresql_wait_ready || return 1
  if ! page_retry page_login_enforced_inside postgresql_page_exec "$VA_POSTGRESQL_PAGE_PREFIX"; then
    log "postgresql: refusing to expose, the server page does not enforce its login or the password check does not answer"
    return 1
  fi
  if ! : >"$(app_data_dir)/exposed"; then
    log "postgresql: cannot write the exposed marker"
    return 1
  fi
  set_site_mode app
  if ! app_compose up -d page; then
    log "postgresql: starting the exposed page failed"
    postgresql_back_to_setup
    return 1
  fi
  if ! postgresql_wait_cert; then
    postgresql_back_to_setup
    return 1
  fi
  if ! app_compose up -d postgres || ! postgresql_wait_ready; then
    log "postgresql: starting PostgreSQL with TLS failed"
    postgresql_back_to_setup
    return 1
  fi
  if ! err="$(postgresql_tls_login "$pw" 2>&1 >/dev/null)"; then
    log "postgresql: refusing to expose, admin cannot log in over TLS on $VA_HOST:$VA_POSTGRESQL_PORT${err:+ ($err)}"
    postgresql_back_to_setup
    return 1
  fi
  if ! err="$(postgresql_plain_refused 2>&1 >/dev/null)"; then
    log "postgresql: refusing to expose, a connection without TLS is not refused by the hba rules${err:+ ($err)}"
    postgresql_back_to_setup
    return 1
  fi
  if ! postgresql_open_port; then
    postgresql_back_to_setup
    return 1
  fi
}

# app_ready_check: over HTTPS on the server's own name the page sends a visitor without a session
# to its login and the password check answers (page_login_enforced_https), and admin opens app over
# TLS on the server's address with the recorded password (postgresql_tls_login).
app_ready_check() {
  local pw
  page_login_enforced_https "$VA_POSTGRESQL_PAGE_PREFIX" || return 1
  pw="$(postgresql_password)" || return 1
  postgresql_tls_login "$pw"
}

# app_domain_added <domain>: rewrite the address list from the host and /etc/vps-apps/domains, so
# every name stays served, and recreate the page with the new labels. PostgreSQL is not restarted
# and keeps the certificate of the server's own name: an extra domain reaches the page only.
app_domain_added() {
  local env_file line out="" site_addrs
  env_file="$(app_data_dir)/.env"
  site_addrs="$(app_site_addrs)"
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" != VA_SITE_ADDRS=* ]] || line="VA_SITE_ADDRS=\"$site_addrs\""
    out+="$line"$'\n'
  done <"$env_file"
  printf '%s' "$out" | write_atomic "$env_file" 0600 || return 1
  app_compose up -d page
}

# --- A new password (newpass.sh and its units) --------------------------------------------------
#
# "Make a new password" on the server page drops an empty request into
# /run/vps-apps-postgresql/inbox; the path unit vps-apps-postgresql-newpass.path starts the root
# service that runs newpass.sh. PostgreSQL keeps only a SCRAM hash of a password, so a change that
# is cut off half way leaves nothing to rebuild a lost password from. So the new password is written
# to a pending file (root 0600, password.pending in the data directory) before anything changes,
# and it is the record of a change in flight: the credentials file and the page's copy are written
# one after the other, never as one atomic pair, so neither of them alone is trusted after a cut.
# Every run starts by settling an earlier cut one (postgresql_recover_locked), and so does
# vps-apps-postgresql-recover.service at every boot (newpass.sh --recover): it proves which password
# opens app over the socket, and makes both files say that one. One run at a time, either way (a
# lock in the data directory). No password reaches a command line, a log line or the status.

# The largest request file the page may leave; it writes an empty one.
VA_POSTGRESQL_MAX_REQUEST=64
# The page's two outcome messages, also written when a boot check settles a cut change.
VA_POSTGRESQL_NEWPASS_DONE="The new password is in force. Apps still connected keep their session; give the others the new password."
VA_POSTGRESQL_NEWPASS_FAILED="The password was not changed. The old one still works."
VA_POSTGRESQL_NEWPASS_DETAILS="Details: journalctl -u vps-apps-postgresql-newpass"

postgresql_pending_file() {
  printf '%s/password.pending' "$(app_data_dir)"
}

# postgresql_install_newpass_units: the path unit on the inbox and the service it starts, and the
# oneshot that runs the check at boot, all as root (no User=): they run the superuser's SQL in
# PostgreSQL's container and write root's credentials file. The check at boot is ordered after
# Docker; the stack has no unit of its own, so newpass.sh --recover waits, bounded, for PostgreSQL
# on its socket and gives up without touching anything when it does not come (a failed oneshot does
# not fail the boot). TMPDIR keeps anything bash or a tool writes on the tmpfs. As for the
# certificate's units, a file is written only when it differs, and systemd reloaded and the units
# enabled only when a file was written, systemd still has an older copy, or one is not enabled. A
# path unit that is enabled but not active (stopped, or failed on its trigger limit) is started
# again.
postgresql_install_newpass_units() {
  local unit_dir
  unit_dir="$(p /etc/systemd/system)"
  mkdir -p "$unit_dir" || return 1
  VA_POSTGRESQL_UNITS_WRITTEN=""
  postgresql_put_unit "$unit_dir/vps-apps-postgresql-newpass.path" <<'UNIT' || return 1
[Unit]
Description=vps-apps: a new PostgreSQL password asked for from the server page

[Path]
PathExists=/run/vps-apps-postgresql/inbox/request
Unit=vps-apps-postgresql-newpass.service

[Install]
WantedBy=multi-user.target
UNIT
  postgresql_put_unit "$unit_dir/vps-apps-postgresql-newpass.service" <<'UNIT' || return 1
[Unit]
Description=vps-apps: give the PostgreSQL account admin a new password and prove it
After=docker.service

[Service]
Type=oneshot
ExecStart=/bin/bash /opt/vps-apps/current/apps/postgresql/newpass.sh
Environment=TMPDIR=/run/vps-apps-postgresql/work
UMask=0077
TimeoutStartSec=10min
UNIT
  postgresql_put_unit "$unit_dir/vps-apps-postgresql-recover.service" <<'UNIT' || return 1
[Unit]
Description=vps-apps: make the PostgreSQL password files agree with the password in force
After=docker.service

[Service]
Type=oneshot
ExecStart=/bin/bash /opt/vps-apps/current/apps/postgresql/newpass.sh --recover
Environment=TMPDIR=/run/vps-apps-postgresql/work
UMask=0077
TimeoutStartSec=10min

[Install]
WantedBy=multi-user.target
UNIT
  if ! { postgresql_units_settled vps-apps-postgresql-newpass.path vps-apps-postgresql-newpass.service \
    vps-apps-postgresql-recover.service &&
    systemctl is-enabled --quiet vps-apps-postgresql-recover.service 2>/dev/null &&
    systemctl is-enabled --quiet vps-apps-postgresql-newpass.path 2>/dev/null; }; then
    systemctl daemon-reload || return 1
    systemctl enable vps-apps-postgresql-recover.service || return 1
    systemctl enable --now vps-apps-postgresql-newpass.path || return 1
  fi
  postgresql_unit_running vps-apps-postgresql-newpass.path
}

# postgresql_say <message>: one line on stdout, which the unit's journal keeps.
postgresql_say() {
  printf 'postgresql: %s\n' "$*"
}

# postgresql_take_request: the page's request, moved out of the inbox into the root-only work
# directory (a rename, so the page cannot change it afterwards), checked to be what the page writes
# (a regular file of the page user, one link, at most VA_POSTGRESQL_MAX_REQUEST bytes) and deleted,
# whatever it is. Its content is never read: the request carries nothing. 1 when there is none; 2
# when there was one that is not what the page writes. A symlink or a hard link is never followed.
postgresql_take_request() {
  local inbox work req info uid type owner links size
  inbox="$(postgresql_run_dir)/inbox/request"
  work="$(postgresql_run_dir)/work"
  req="$work/request"
  [ -e "$inbox" ] || [ -L "$inbox" ] || return 1
  if ! { mkdir -p "$work" && chmod 0700 "$work"; }; then
    rm -rf -- "$inbox"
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
    [ "$links" != 1 ] || ! [[ "$size" =~ ^[0-9]+$ ]] || [ "$size" -gt "$VA_POSTGRESQL_MAX_REQUEST" ]; then
    return 2
  fi
}

# postgresql_read_pending: the pending password on stdout. 1 without a pending file, 2 with one
# that holds no password of the generated shape. Read with the read builtin.
postgresql_read_pending() {
  local f pw=""
  f="$(postgresql_pending_file)"
  [ -e "$f" ] || [ -L "$f" ] || return 1
  if [ ! -f "$f" ] || [ -L "$f" ]; then
    return 2
  fi
  IFS= read -r pw <"$f" || [ -n "$pw" ] || return 2
  [[ "$pw" =~ ^[0-9a-f]{64}$ ]] || return 2
  printf '%s\n' "$pw"
}

# postgresql_write_pending <password>: the pending file, root 0600, replaced atomically.
postgresql_write_pending() {
  [[ "$1" =~ ^[0-9a-f]{64}$ ]] || return 1
  (
    umask 077
    printf '%s\n' "$1" | write_atomic "$(postgresql_pending_file)" 0600
  )
}

# postgresql_files_agree <password>: the credentials file and the page's copy both hold it.
postgresql_files_agree() {
  local rec copy=""
  rec="$(postgresql_password)" || return 1
  IFS= read -r copy 2>/dev/null <"$(postgresql_page_password_file)" || [ -n "$copy" ] || return 1
  [ "$rec" = "$1" ] && [ "$copy" = "$1" ]
}

# postgresql_socket_check <password>: whether admin opens app with it over the socket inside the
# container (hba rule 2): 0 it does, 1 PostgreSQL refused the password, 2 anything else (the
# container does not answer, no client), which says nothing about the password. PGPASSWORD is
# exported only in the subshell that runs the client and named on its command line without a value.
postgresql_socket_check() {
  local out rc=0
  [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]] || return 2
  out="$(
    # shellcheck disable=SC2030,SC2031 # local to this subshell on purpose: it must not outlive the client
    export PGPASSWORD="$1"
    app_compose exec -T -e PGPASSWORD postgres psql -X -w -U admin -d app -tA -c 'SELECT 1' 2>&1
  )" || rc=$?
  if [ "$rc" -eq 0 ] && [ "$(tail -n 1 <<<"$out")" = 1 ]; then
    return 0
  fi
  if [[ "$out" == *'password authentication failed for user "admin"'* ]]; then
    return 1
  fi
  postgresql_reason "$out" >&2
  return 2
}

# postgresql_tls_refused <password>: a TLS login on the server's address with this password is
# refused by PostgreSQL for the password itself. A client that never reached PostgreSQL (refused,
# timed out, a certificate it did not take) proves nothing and does not count. On a failure the
# reason goes to stderr.
postgresql_tls_refused() {
  local out rc=0
  [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]] || return 1
  out="$(
    # shellcheck disable=SC2030,SC2031 # local to this subshell on purpose: it must not outlive the client
    export PGPASSWORD="$1"
    postgresql_net_psql verify-full -e PGPASSWORD
  )" || rc=$?
  if [ "$rc" -ne 0 ] && [[ "$out" == *'password authentication failed for user "admin"'* ]]; then
    return 0
  fi
  if [ "$rc" -eq 0 ]; then
    echo "the old password still opens app over TLS" >&2
  else
    postgresql_reason "$out" >&2
  fi
  return 1
}

# postgresql_with_lock <command...>: the command under the new-password lock (flock on fd 8, open
# only for the call), waiting at most VA_POSTGRESQL_NEWPASS_LOCK_WAIT seconds (300) for a run that
# holds it. 1 when the lock cannot be had.
postgresql_with_lock() {
  local lock rc=0
  lock="$(app_data_dir)/.newpass.lock"
  if ! { [ -d "$(app_data_dir)" ] && : >>"$lock"; } 2>/dev/null; then
    postgresql_say "cannot open the new password's lock"
    return 1
  fi
  (
    if ! flock -w "${VA_POSTGRESQL_NEWPASS_LOCK_WAIT:-300}" 8; then
      postgresql_say "another run still changes or checks the password: this request waits for it"
      exit 1
    fi
    "$@"
  ) 8>>"$lock" || rc=$?
  return "$rc"
}

# The status the page shows when admin's password was changed outside the page (\password in psql,
# ALTER ROLE from an app): the boot check leaves such a password alone.
VA_POSTGRESQL_CHANGED_OUTSIDE="The password shown here no longer opens the database: it was changed outside this page. Make a new password to get one that works again."

# postgresql_container_state: the PostgreSQL container's state as compose reports it (running,
# restarting, created, exited, ...), nothing when there is no container. Fails when compose does
# not answer.
postgresql_container_state() {
  local out
  out="$(app_compose ps --all --format '{{.State}}' postgres 2>/dev/null)" || return 1
  printf '%s\n' "${out%%$'\n'*}"
}

# postgresql_recover_locked [--boot]: the files made to agree with the password that opens app.
#   1. A pending file that holds no generated password is dropped. Without a pending file and
#      before exposure there is nothing to check: app_create_admin owns the password then.
#   2. At boot (--boot), a stack with no PostgreSQL container, or one stopped on purpose (any
#      state but running, restarting or created: Docker has started every container it restarts
#      by the time docker.service is up), is left alone, and nothing is waited for.
#   3. PostgreSQL must answer on its socket (postgresql_wait_ready, bounded); else nothing changes.
#   4. Each password is proved over the socket: the pending one first, then the recorded one. The
#      first that opens app is in force. A check that cannot tell (anything but PostgreSQL's own
#      refusal of the password) stops here and changes nothing.
#   5. Neither opens app:
#      - with a pending file, one of our changes was cut while in flight: admin is given the
#        recorded password over the socket as the superuser, and it is proved;
#      - without one, the customer changed admin's password outside the page. It is theirs to
#        keep: the role and the files are left alone, and the page says so.
#   6. The credentials file and the page's copy are written with the password in force when either
#      differs; then the pending file goes, and the status says how a cut change ended.
postgresql_recover_locked() {
  local pending="" rec="" target="" rc=0 how state
  postgresql_read_pending >/dev/null || rc=$?
  if [ "$rc" -eq 2 ]; then
    postgresql_say "dropped a pending password file that holds no generated password"
    rm -f -- "$(postgresql_pending_file)" || return 1
  elif [ "$rc" -eq 0 ]; then
    pending="$(postgresql_read_pending)" || return 1
  fi
  if [ -z "$pending" ] && [ ! -f "$(app_data_dir)/exposed" ]; then
    return 0
  fi
  if [ "${1:-}" = --boot ]; then
    if ! state="$(postgresql_container_state)"; then
      postgresql_say "cannot read the PostgreSQL container's state: the password files are left as they are"
      return 1
    fi
    case "$state" in
      running | restarting | created) ;;
      "")
        postgresql_say "there is no PostgreSQL container: nothing to check"
        return 0
        ;;
      *)
        postgresql_say "PostgreSQL is stopped (${state//[^a-z]/}): nothing to check until it runs"
        return 0
        ;;
    esac
  fi
  if ! postgresql_wait_ready; then
    postgresql_say "PostgreSQL is not ready on its socket: the password files are left as they are"
    return 1
  fi
  rec="$(postgresql_password)" || rec=""
  if [ -n "$pending" ]; then
    rc=0
    postgresql_socket_check "$pending" || rc=$?
    case "$rc" in
      0) target="$pending" how="the pending password opens app" ;;
      1) ;;
      *)
        postgresql_say "cannot tell whether the pending password opens app: the password files are left as they are"
        return 1
        ;;
    esac
  fi
  if [ -z "$target" ] && [ -n "$rec" ]; then
    rc=0
    postgresql_socket_check "$rec" || rc=$?
    case "$rc" in
      0) target="$rec" how="the recorded password opens app" ;;
      1) ;;
      *)
        postgresql_say "cannot tell whether the recorded password opens app: the password files are left as they are"
        return 1
        ;;
    esac
  fi
  if [ -z "$target" ] && [ -z "$pending" ]; then
    if [ -z "$rec" ]; then
      postgresql_say "no password is recorded or pending: nothing to check"
      return 1
    fi
    postgresql_say "the recorded password does not open app: admin's password was changed outside the page, and is left as it is"
    postgresql_write_status failed "$VA_POSTGRESQL_CHANGED_OUTSIDE"
    return 0
  fi
  if [ -z "$target" ]; then
    target="${rec:-$pending}"
    postgresql_say "neither the pending nor the recorded password opens app: admin gets the recorded one again"
    if ! postgresql_set_admin_password "$target" >/dev/null || ! postgresql_socket_check "$target"; then
      postgresql_say "admin's password could not be set and proved: the password files are left as they are"
      return 1
    fi
    how="admin has the recorded password again"
  fi
  if ! postgresql_files_agree "$target"; then
    if ! postgresql_write_credentials "$target"; then
      postgresql_say "the credentials file and the page's copy could not be written"
      return 1
    fi
    postgresql_say "$how: the credentials file and the page's copy now hold it"
  fi
  if [ -n "$pending" ]; then
    rm -f -- "$(postgresql_pending_file)" || return 1
    if [ "$target" = "$pending" ]; then
      postgresql_say "an interrupted change was finished: the pending password opens app"
      postgresql_write_status "done" "$VA_POSTGRESQL_NEWPASS_DONE"
    else
      postgresql_say "an interrupted change was dropped: the pending password does not open app"
      postgresql_write_status failed "$VA_POSTGRESQL_NEWPASS_FAILED"
    fi
  elif [ "$(jq -r '.message // ""' "$(postgresql_status_file)" 2>/dev/null)" = "$VA_POSTGRESQL_CHANGED_OUTSIDE" ]; then
    # The recorded password opens app again: the page's warning no longer holds.
    postgresql_write_status none ""
  fi
}

# postgresql_newpass_change: the forward flow, after the check. Sets POSTGRESQL_RESULT, the message
# the page shows.
#   1. The pending file with a new password (openssl rand, made here as root) before anything
#      changes.
#   2. ALTER ROLE admin over the socket as the superuser (postgresql_set_admin_password).
#   3. The new password proved over TLS on the server's address (postgresql_tls_login), then the
#      old one proved refused there for its password (postgresql_tls_refused).
#   4. The credentials file and the page's copy with the new password; then the pending file goes.
# A new password that is not proved: admin gets the old one back over the socket, and once the old
# one is proved to open app the pending file goes and nothing else changed. When the old one cannot
# be put back, the pending file stays, so the next run or boot settles it (postgresql_recover_locked).
postgresql_newpass_change() {
  local old new err=""
  POSTGRESQL_RESULT="$VA_POSTGRESQL_NEWPASS_FAILED"
  if [ ! -f "$(app_data_dir)/exposed" ]; then
    postgresql_say "PostgreSQL is not open to the network yet: no new password"
    POSTGRESQL_RESULT="The password was not changed: the server is not ready yet."
    return 1
  fi
  if ! old="$(postgresql_password)"; then
    postgresql_say "no generated password in the credentials file: no new password"
    POSTGRESQL_RESULT="The password was not changed: the current one cannot be read. $VA_POSTGRESQL_NEWPASS_DETAILS"
    return 1
  fi
  if ! new="$(postgresql_new_secret)" || [ "$new" = "$old" ]; then
    postgresql_say "a new password could not be made"
    return 1
  fi
  if ! postgresql_write_pending "$new"; then
    postgresql_say "the pending password could not be written: nothing changed"
    return 1
  fi
  if postgresql_set_admin_password "$new" >/dev/null && err="$(postgresql_tls_login "$new" 2>&1)" &&
    err="$(postgresql_tls_refused "$old" 2>&1)"; then
    if postgresql_write_credentials "$new" && rm -f -- "$(postgresql_pending_file)"; then
      POSTGRESQL_RESULT="$VA_POSTGRESQL_NEWPASS_DONE"
      return 0
    fi
    postgresql_say "the new password is in force, but the credentials file or the page's copy could not be written"
    POSTGRESQL_RESULT="The new password is in force, but this page could not be updated yet. Make a new password again. $VA_POSTGRESQL_NEWPASS_DETAILS"
    return 1
  fi
  postgresql_say "the new password could not be proved${err:+ ($err)}; putting the old one back"
  if postgresql_set_admin_password "$old" >/dev/null && postgresql_socket_check "$old" 2>/dev/null &&
    rm -f -- "$(postgresql_pending_file)"; then
    return 1
  fi
  postgresql_say "the old password could not be put back and proved: the pending file stays for the next run"
  POSTGRESQL_RESULT="The password was not changed, and the old one could not be put back yet. Make a new password again. $VA_POSTGRESQL_NEWPASS_DETAILS"
  return 1
}

# postgresql_newpass_locked: one run of the newpass unit, under the lock. Takes the request
# (postgresql_take_request), settles an earlier cut change (postgresql_recover_locked), changes the
# password (postgresql_newpass_change) and writes the status the page shows.
postgresql_newpass_locked() {
  local rc=0
  postgresql_take_request || rc=$?
  case "$rc" in
    1) return 0 ;;
    2)
      postgresql_say "a request that is not an empty file of the page user was dropped"
      postgresql_write_status failed "The request could not be read. Try again."
      return 1
      ;;
  esac
  postgresql_write_status working "The new password is being set and checked."
  if ! postgresql_recover_locked; then
    postgresql_write_status failed "The password was not changed: the current one could not be checked. Try again in a minute. $VA_POSTGRESQL_NEWPASS_DETAILS"
    return 1
  fi
  # Settling an earlier cut change writes its own outcome: the page shows this change in progress
  # again, so nobody asks for another one from a "done" page meanwhile.
  postgresql_write_status working "The new password is being set and checked."
  postgresql_say "making a new password"
  POSTGRESQL_RESULT=""
  rc=0
  postgresql_newpass_change || rc=$?
  if [ "$rc" -eq 0 ]; then
    postgresql_say "the new password is in force"
    postgresql_write_status "done" "$POSTGRESQL_RESULT"
    return 0
  fi
  postgresql_write_status failed "${POSTGRESQL_RESULT:-$VA_POSTGRESQL_NEWPASS_FAILED}"
  return 1
}

# postgresql_newpass_request: newpass.sh with no argument, the path unit's run.
postgresql_newpass_request() {
  postgresql_with_lock postgresql_newpass_locked
}

# postgresql_newpass_recover: newpass.sh --recover, the check at boot. A status still "working"
# afterwards is a run a reboot cut before it wrote its pending file: it is marked failed.
postgresql_newpass_recover() {
  postgresql_with_lock postgresql_recover_boot
}

postgresql_recover_boot() {
  postgresql_recover_locked --boot || return 1
  postgresql_newpass_interrupted
}

# postgresql_newpass_interrupted: newpass.sh's exit trap, and the end of the check at boot. A run
# that ended while the status said "working" says so, so the page does not wait for ever. A new
# password asked for again settles the change first.
postgresql_newpass_interrupted() {
  local state
  state="$(jq -r '.state // ""' "$(postgresql_status_file)" 2>/dev/null)" || return 0
  if [ "$state" = working ]; then
    postgresql_write_status failed "Setting the new password was interrupted. Make a new password again."
  fi
}

# --- rc status and rc update ----------------------------------------------------------------------

# app_status: rc status's last lines: when the certificate PostgreSQL serves expires, and a warning
# when that is under 14 days away or past. Caddy renews at a third of a certificate's life left, so
# a certificate this close to its end means the renewal does not happen: most often the server's
# name no longer points here. The days are counted between UTC dates.
app_status() {
  local crt day left when
  crt="$(postgresql_tls_dir)/server.crt"
  if [ ! -f "$crt" ]; then
    echo "TLS certificate: not installed yet"
    return 0
  fi
  if ! day="$(postgresql_cert_expiry)"; then
    echo "TLS certificate: $crt cannot be read"
    return 0
  fi
  if ! openssl x509 -in "$crt" -noout -checkend 0 >/dev/null 2>&1; then
    echo "TLS certificate: expired on $day"
    echo "Warning: PostgreSQL serves an expired certificate; check that the server's name still points here."
    return 0
  fi
  echo "TLS certificate: valid until $day"
  left=$((($(date -u -d "$day" +%s) - $(date -u -d "$(date -u +%F)" +%s)) / 86400))
  [ "$left" -lt 14 ] || return 0
  case "$left" in
    0) when="today" ;;
    1) when="in 1 day" ;;
    *) when="in $left days" ;;
  esac
  echo "Warning: the certificate expires $when; check that the server's name still points here."
}

# postgresql_image_facts <image>: "<PostgreSQL major> <Debian major>" of an image pinned by digest:
# PG_MAJOR from the image's config (the official image sets it), and the number before the first
# dot of its /etc/debian_version, read in a one-off container of the image with no network, no
# capabilities and a read-only root. The image is pulled first when it is not on the server. Fails,
# printing nothing, when either cannot be read as a number.
postgresql_image_facts() {
  local img="$1" major deb
  [[ "$img" =~ ^[a-z0-9][a-z0-9./_-]*@sha256:[0-9a-f]{64}$ ]] || return 1
  if ! docker image inspect "$img" >/dev/null 2>&1 && ! docker pull -q "$img" >/dev/null 2>&1; then
    return 1
  fi
  major="$(docker image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$img" 2>/dev/null |
    sed -n 's/^PG_MAJOR=//p' | head -n 1)"
  [[ "$major" =~ ^[0-9]+$ ]] || return 1
  deb="$(docker run --rm --pull never --network none --read-only --cap-drop ALL \
    --security-opt no-new-privileges --entrypoint cat "$img" /etc/debian_version 2>/dev/null)" || return 1
  deb="${deb%%.*}"
  [[ "$deb" =~ ^[0-9]+$ ]] || return 1
  printf '%s %s\n' "$major" "$deb"
}

# postgresql_update_refused <why>: rc update's refusal, to the install log and to stderr.
postgresql_update_refused() {
  log "postgresql: rc update: $*"
  echo "rc update: $*" >&2
}

# app_update_env <env-file> <out-file>: rc update's hook. Every image re-resolved from its tag
# (lib/images.sh); the tag itself never changes. PostgreSQL's tag pins a major and a Debian
# release, but a tag can be moved: so when its newest digest differs from the image the server runs
# (POSTGRES_IMAGE in <env-file>, what compose runs: this hook only ever lets it move within one
# major and one Debian release), both images' PostgreSQL major and Debian release are read
# (postgresql_image_facts), and rc update is refused unless both are the same. A new major cannot
# read the cluster on disk without pg_upgrade or a dump and restore; a new Debian release can change
# how glibc sorts text under existing indexes. Refused, or when either image cannot be read: fails,
# so rc update writes no .env and restarts nothing; the candidate image, pulled by digest to be read,
# stays on the server unused. <env-file> itself is not written. Says what it did on stdout, and why
# it refused on stderr.
app_update_env() {
  local ref cur new have want
  resolve_env_images "$1" "$2" || return 1
  ref="$(sed -n 's/^POSTGRES_IMAGE_REF=//p' "$2" | tail -n 1)"
  cur="$(sed -n 's/^POSTGRES_IMAGE=//p' "$1" | tail -n 1)"
  new="$(sed -n 's/^POSTGRES_IMAGE=//p' "$2" | tail -n 1)"
  [ "$new" != "$cur" ] || return 0
  if ! have="$(postgresql_image_facts "$cur")"; then
    postgresql_update_refused "cannot tell the PostgreSQL major and the Debian release of the image this server runs (${cur:-none}): nothing changed, PostgreSQL keeps the image it runs"
    return 1
  fi
  if ! want="$(postgresql_image_facts "$new")"; then
    postgresql_update_refused "cannot tell the PostgreSQL major and the Debian release of the newest $ref ($new): nothing changed, PostgreSQL keeps the image it runs"
    return 1
  fi
  if [ "$have" != "$want" ]; then
    postgresql_update_refused "the newest $ref is PostgreSQL ${want% *} on Debian ${want#* }, and this server runs PostgreSQL ${have% *} on Debian ${have#* }: nothing changed, PostgreSQL keeps the image it runs. rc update stays on one PostgreSQL major and one Debian release: a new major needs a dump and restore (or pg_upgrade), and a new Debian release can change how text sorts under existing indexes"
    return 1
  fi
  echo "rc update: PostgreSQL moves to the newest $ref image, still PostgreSQL ${have% *} on Debian ${have#* }"
}

# postgresql_update_hba: the hba rules written again (postgresql_write_hba: the file is the app's),
# and a running PostgreSQL asked to reload them when they changed, since rc update recreates
# PostgreSQL only when its image or settings change. Under the certificate sync's lock and with its
# pending-reload marker, set before the rules change and cleared once the reload is done, so a
# reload this run misses is made by the certificate timer's next run.
postgresql_update_hba() {
  local lock rc=0
  lock="$(app_data_dir)/.certsync.lock"
  if ! { : >>"$lock"; } 2>/dev/null; then
    log "postgresql: cannot open the certificate sync's lock to write the hba rules"
    return 1
  fi
  (
    if ! flock -w 300 9; then
      log "postgresql: a certificate sync still runs, the hba rules are left as they are"
      exit 1
    fi
    postgresql_update_hba_locked
  ) 9>>"$lock" || rc=$?
  return "$rc"
}

postgresql_update_hba_locked() {
  local f marker
  f="$(app_data_dir)/hba/pg_hba.conf"
  marker="$(postgresql_cert_reload_marker)"
  if ! { [ -f "$f" ] && cmp -s "$f" <(postgresql_hba_body); }; then
    : >"$marker" || return 1
  fi
  postgresql_write_hba || return 1
  [ -e "$marker" ] || return 0
  postgresql_cert_reload || return 1
}

# app_update_host: rc update's first hook. What the host keeps for this code: the data directory
# closed to all but root (postgresql_prepare_data_dir, which also closes one an older release left
# at 0755), the page's files (postgresql_prepare_page: the password check, the page's directories
# and the server's name it shows, which follows a renamed server), the hba rules, and the
# certificate's and the new password's units, written and enabled only where they are missing or
# differ. The credentials, the page's copy of the password and the role admin are never touched.
app_update_host() {
  postgresql_prepare_data_dir || return 1
  postgresql_prepare_page || return 1
  postgresql_update_hba || return 1
  postgresql_install_cert_units || return 1
  postgresql_install_newpass_units
}

# postgresql_tls_answers <password>: PostgreSQL answers admin over TLS on the server's address with
# the certificate verified for VA_HOST (sslmode=verify-full): it lets the password in, or refuses
# that password itself, with PostgreSQL's own "password authentication failed" line, which it can
# only send once libpq verified the certificate and the TLS session is up (the hba rules ask no
# password without TLS). Anything else fails, with the reason on stderr: a certificate that does not
# verify or does not match the name, a server without TLS, one that does not answer. One client run.
postgresql_tls_answers() {
  local out rc=0
  [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]] || return 1
  out="$(
    # shellcheck disable=SC2030,SC2031 # local to this subshell on purpose: it must not outlive the client
    export PGPASSWORD="$1"
    postgresql_net_psql verify-full -e PGPASSWORD
  )" || rc=$?
  if [ "$rc" -eq 0 ] && [ "$(tail -n 1 <<<"$out")" = 1 ]; then
    return 0
  fi
  if [ "$rc" -ne 0 ] && [[ "$out" == *'password authentication failed for user "admin"'* ]]; then
    return 0
  fi
  postgresql_reason "$out" >&2
  return 1
}

# postgresql_tls_try <password>: postgresql_tls_answers for page_retry, its reason kept in
# VA_POSTGRESQL_TLS_ERR instead of printed on every try.
postgresql_tls_try() {
  local err
  err="$(postgresql_tls_answers "$1" 2>&1 >/dev/null)" && return 0
  VA_POSTGRESQL_TLS_ERR="$err"
  return 1
}

# app_update_check: rc update's last hook: what app_ready_check proves, each part retried while the
# proxy reads the new labels and PostgreSQL starts again (page_retry).
#   1. The server page's login over HTTPS (page_login_enforced_https). When it cannot be proven, the
#      page is stopped, so it stays closed, and rc update fails.
#   2. PostgreSQL over TLS on the server's address with the recorded password
#      (postgresql_tls_answers). A customer may have changed admin's password outside the page (the
#      page says so, and the password is theirs to keep), so PostgreSQL refusing the recorded one
#      over verified TLS passes too. Otherwise rc update fails; PostgreSQL is left running, since
#      with ssl on it serves nothing without TLS.
app_update_check() {
  local pw err
  if ! page_retry page_login_enforced_https "$VA_POSTGRESQL_PAGE_PREFIX"; then
    log "postgresql: the server page's login cannot be proven after rc update, the page is stopped"
    app_compose stop page || true
    return 1
  fi
  if ! pw="$(postgresql_password)"; then
    log "postgresql: no generated admin password in the credentials file to check PostgreSQL with after rc update"
    return 1
  fi
  VA_POSTGRESQL_TLS_ERR=""
  page_retry postgresql_tls_try "$pw" && return 0
  err="$VA_POSTGRESQL_TLS_ERR"
  log "postgresql: PostgreSQL does not answer over TLS on $VA_HOST:$VA_POSTGRESQL_PORT after rc update${err:+ ($err)}"
  return 1
}

# app_restart_check: rc restart's check, one try (rc restart retries it until its wait ends):
# app_update_check's two proofs, without closing anything. The server page's login over HTTPS, and
# PostgreSQL answering admin over verified TLS (postgresql_tls_answers), so a password the customer
# set outside the page does not make rc restart wait in vain, as app_ready_check would.
app_restart_check() {
  local pw
  page_login_enforced_https "$VA_POSTGRESQL_PAGE_PREFIX" || return 1
  pw="$(postgresql_password)" || return 1
  postgresql_tls_answers "$pw"
}
