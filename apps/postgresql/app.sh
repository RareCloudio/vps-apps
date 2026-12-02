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
#   - tls/: where the certificate and key for the server's name go, owned by the image's postgres
#     uid (PG_UID in the .env, read from the image once) with mode 0700: PostgreSQL refuses a key it
#     cannot read as its own user, and the directory is mounted, so a pair replaced by rename is seen.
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

# postgresql_prepare_page: what the host keeps for the page: the page's user and the password check
# (page_auth_prepare); /run/vps-apps-postgresql/inbox (the page user's, 0700), now and at every boot;
# the password copy's directory (root:vps-apps-page 0750); and the status directory (0755). Every
# step checks its result, since callers run it inside a condition, where errexit is off.
postgresql_prepare_page() {
  local uid gid run keydir status_dir tmpfiles
  page_auth_prepare || return 1
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  run="$(postgresql_run_dir)"
  keydir="$(dirname "$(postgresql_page_password_file)")"
  status_dir="$(app_data_dir)/page-status"
  if ! { mkdir -p "$run/inbox" "$keydir" "$status_dir" && chmod 0755 "$run" "$status_dir" &&
    chown "$uid:$gid" "$run/inbox" && chmod 0700 "$run/inbox" &&
    chown "root:$VA_PAGE_USER" "$keydir" && chmod 0750 "$keydir"; }; then
    log "postgresql: cannot make the page's directories"
    return 1
  fi
  tmpfiles="$(p /etc/tmpfiles.d)"
  mkdir -p "$tmpfiles" || return 1
  write_atomic "$tmpfiles/vps-apps-postgresql.conf" 0644 <<CONF
# vps-apps postgresql: the server page's inbox (tmpfs).
d /run/vps-apps-postgresql 0755 root root -
d /run/vps-apps-postgresql/inbox 0700 $VA_PAGE_USER $VA_PAGE_USER -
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

# app_prepare: the hba rules (every run), the superuser's password and the admin password (made
# once, kept on a re-run), the page's paths, the .env (made once, so the pinned digests, PG_UID and
# the memory settings stay on a re-run), and the TLS directory. Nothing is started or published.
app_prepare() {
  local pw
  mkdir -p "$(app_data_dir)" || return 1
  postgresql_write_hba || return 1
  postgresql_write_superuser_password || return 1
  postgresql_prepare_page || return 1
  pw="$(postgresql_password)" || pw="$(postgresql_new_secret)" || return 1
  postgresql_write_credentials "$pw" || return 1
  if [ ! -f "$(app_data_dir)/.env" ]; then
    postgresql_write_env || return 1
  fi
  postgresql_prepare_tls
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
# error, and runs each statement on its own (CREATE DATABASE cannot run in a transaction).
postgresql_super_sql() {
  local db=app
  if [ "${1:-}" = -d ]; then
    db="$2"
    shift 2
  fi
  printf '%s\n' "$1" | app_compose exec -T -u postgres postgres psql -X -v ON_ERROR_STOP=1 -d "$db"
}

# postgresql_password_sql <password>: the SQL that gives admin this password, for a superuser
# session. A failing statement is written to the server log with its text by default
# (log_min_error_statement = error), and a customer may turn on log_statement or a duration log
# later, so the session first turns every statement log off for itself (these settings are the
# superuser's to change), then sends the password. The password is a quoted literal; only one of
# the generated shape (64 lowercase hex characters) is taken, so it has nothing to escape.
postgresql_password_sql() {
  [[ "$1" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "SET log_statement = 'none';" "SET log_min_error_statement = 'panic';" \
    'SET log_min_duration_statement = -1;' 'SET log_min_duration_sample = -1;' \
    'SET log_transaction_sample_rate = 0;' "ALTER ROLE admin PASSWORD '$1';"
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
