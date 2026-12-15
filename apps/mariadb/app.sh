#!/usr/bin/env bash
# The "mariadb" app: MariaDB, reachable on <host>:3306 over TLS only, with the certificate the proxy
# obtains for the server's own name, and the server page that shows the connection details. Sourced
# by install.sh and by rc, never executed. It implements the hook contract described in
# apps/docker/app.sh. It follows the postgresql app step for step; where MariaDB differs, the
# comment says how.
#
# The order that keeps it safe: before exposure MariaDB runs with skip-networking (TLS on, with the
# self-signed certificate MariaDB makes for itself, which no client can reach) and publishes no port
# (compose.setup.yml), so the database and its account are made over the socket
# inside the container, where nobody else can reach. Exposed (compose.expose.yml), it runs with
# require_secure_transport and its certificate, and publishes 3306: MariaDB 12.3 with ssl_cert and
# ssl_key set does not start when it cannot load them ("Failed to setup SSL ... Aborting"), and with
# require_secure_transport it refuses every TCP connection that did not start TLS (error 3159),
# before it checks any password. MariaDB has no hba file: the superuser root is root@localhost,
# identified by unix_socket only, an account the network never matches (the image runs with
# skip-name-resolve, so a TCP client is never "localhost").
#
# The image is the official MariaDB image on the tag of one release line (12.3, an LTS release),
# pinned by digest like every image. Unlike PostgreSQL, MariaDB sorts text with its own collation
# tables, not glibc's, so the tag does not need to pin the Ubuntu release under it.
#
# What app_prepare keeps on the host, under /opt/vps-apps-data/mariadb:
#   - superuser-password: the password the image's entrypoint gives root@localhost when it makes the
#     data directory, 32 random bytes in hex, made once, root 0600. The entrypoint reads
#     MARIADB_ROOT_PASSWORD_FILE as root, before it drops to the mysql user, and unsets it before
#     MariaDB starts. app_create_admin then moves root@localhost to unix_socket only, which takes no
#     password at all, so the file is used for that one statement and nowhere after it.
#   - the admin password: 32 random bytes in hex, made once, kept in /root/vps-apps-credentials.txt
#     (root 0600, the source of truth) and in the page's copy, page-key/password (root:vps-apps-page
#     0640 in a root:vps-apps-page 0750 directory). Nowhere else: no compose file, .env, environment
#     or command line.
#   - the directory itself is root's, 0700: only root on the host goes in (mariadb_prepare_data_dir).
#   - tls/: where the certificate and key for the server's name go, owned by the image's mysql uid
#     (MARIADB_UID in the .env, read from the image once) with mode 0700. The directory is mounted,
#     so a pair replaced by rename is seen by FLUSH SSL without recreating the container.
#   - tls-stage/: root's, 0700, where certsync stages the copies before it renames them into tls/.
#   - .env (0600), made once: the pinned images, the page's user, MARIADB_UID, the site names and the
#     InnoDB buffer pool size from the RAM at install.
#
# The account admin owns the database app the way MariaDB allows: it has no privilege on *.* at all
# (no SUPER, FILE, SHUTDOWN, PROCESS, RELOAD, CREATE USER or any other server-wide one), and every
# privilege on every database through the wildcard `%`, so it creates, uses and drops databases of
# its own. MariaDB's own schemas are taken out of that wildcard by a grant of their own, a fence:
# MariaDB applies the most specific matching database grant alone. mysql and sys get SHOW VIEW
# only, so admin can neither read nor change the grant tables, nor replace sys's routines that root
# runs. performance_schema takes no SHOW VIEW (ERROR 1044 on 12.3.4), so its fence is LOCK TABLES,
# which reads and changes nothing there: without it admin could empty its setup tables or drop
# the schema, and the drop outlives a restart (checked on 12.3.4). The grant option is on app
# alone: on the wildcard it would let admin hand `%`.* to another account, which has no fences to
# keep it out of MariaDB's schemas (checked on 12.3.4). So admin grants other accounts rights on app; rights on other databases are given by
# root. admin cannot create accounts either: in MariaDB the CREATE USER privilege also lets its
# holder ALTER, RENAME and DROP any account, root included (checked on 12.3.4), which would make
# admin a superuser. root makes accounts and gives grants across databases, over SSH with
# rc mariadb.

VA_APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=apps/_page-common/page.sh
. "$VA_APP_DIR/../_page-common/page.sh"
# The tag this code installs and rc update resolves again: one MariaDB release line.
VA_MARIADB_IMAGE_REF="mariadb:12.3"
# The release line that tag follows, as MARIADB_VERSION in the image names it (major.minor).
VA_MARIADB_LINE="12.3"

app_data_dir() {
  p /opt/vps-apps-data/mariadb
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
mariadb_run_dir() {
  p /run/vps-apps-mariadb
}

mariadb_page_password_file() {
  printf '%s/page-key/password' "$(app_data_dir)"
}

mariadb_cred_file() {
  p /root/vps-apps-credentials.txt
}

# mariadb_new_secret: 32 random bytes as 64 lowercase hex characters.
mariadb_new_secret() {
  local s
  s="$(openssl rand -hex 32)" || return 1
  [[ "$s" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s' "$s"
}

# mariadb_write_superuser_password: the superuser's password file, made once, root 0600. A file
# that holds a value of the generated shape is kept; the data directory was made with it.
mariadb_write_superuser_password() {
  local f s
  f="$(app_data_dir)/superuser-password"
  if [ -f "$f" ] && [[ "$(cat "$f")" =~ ^[0-9a-f]{64}$ ]]; then
    chmod 0600 "$f"
    return
  fi
  s="$(mariadb_new_secret)" || return 1
  (
    umask 077
    printf '%s\n' "$s" | write_atomic "$f" 0600
  )
}

# mariadb_password: the admin password recorded in /root/vps-apps-credentials.txt. Fails, and
# prints nothing, without one of the generated shape (64 lowercase hex characters).
mariadb_password() {
  local f pw
  f="$(mariadb_cred_file)"
  [ -f "$f" ] || return 1
  pw="$(sed -n 's/^Password: //p' "$f" | head -n 1)"
  [[ "$pw" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$pw"
}

# mariadb_write_credentials <password>: /root/vps-apps-credentials.txt with the connection details
# and the password (root 0600, written whole: the server runs this one app), and the page's copy
# (root:vps-apps-page 0640), each replaced atomically. Only a password of the generated shape is
# written. printf and the function call are in this shell: the password is on no command line.
mariadb_write_credentials() {
  local pw="$1" cred
  [[ "$pw" =~ ^[0-9a-f]{64}$ ]] || return 1
  cred="$(mariadb_cred_file)"
  (
    umask 077
    mkdir -p "$(dirname "$cred")" &&
      printf 'MariaDB, generated on this server\nServer page: https://%s/_server/ (log in with the server'"'"'s root password)\nHost: %s\nPort: 3306\nDatabase: app\nUser: admin\nPassword: %s\nConnection string: mysql://admin:%s@%s:3306/app?ssl-mode=VERIFY_IDENTITY\nTLS only: a client must verify the certificate for %s against the system'"'"'s CA certificates.\n' \
        "$VA_HOST" "$VA_HOST" "$pw" "$pw" "$VA_HOST" "$VA_HOST" | write_atomic "$cred" 0600
  ) || return 1
  printf '%s\n' "$pw" | page_install_file "$(mariadb_page_password_file)" 0640 "root:$VA_PAGE_USER"
}

mariadb_status_file() {
  printf '%s/page-status/status.json' "$(app_data_dir)"
}

# mariadb_page_host_file: the server's own name for the page, the one MariaDB's certificate is for.
# The page is also served on every extra domain, so it cannot take the name from the request.
mariadb_page_host_file() {
  printf '%s/page-status/host' "$(app_data_dir)"
}

# mariadb_write_status <state> <message>: the status the page shows, replaced atomically, mode
# 0644. state is none, working, done or failed. Never carries a password.
mariadb_write_status() {
  local f
  f="$(mariadb_status_file)"
  mkdir -p "$(dirname "$f")" || return 1
  jq -n --arg s "$1" --arg m "$2" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{state: $s, message: $m, updated: $t}' | write_atomic "$f" 0644
}

# mariadb_prepare_page: what the host keeps for the page: the page's user and the password check
# (page_auth_prepare); /run/vps-apps-mariadb/inbox (the page user's, 0700) and work (root's, 0700,
# where the root unit takes a request), now and at every boot; the password copy's directory
# (root:vps-apps-page 0750); the status directory (0755) with the server's name and, the first
# time, an empty status. Every step checks its result, since callers run it inside a condition,
# where errexit is off.
mariadb_prepare_page() {
  local uid gid run keydir status_dir tmpfiles host_file
  page_auth_prepare || return 1
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  run="$(mariadb_run_dir)"
  keydir="$(dirname "$(mariadb_page_password_file)")"
  status_dir="$(app_data_dir)/page-status"
  if ! { mkdir -p "$run/inbox" "$run/work" "$keydir" "$status_dir" && chmod 0755 "$run" "$status_dir" &&
    chown "$uid:$gid" "$run/inbox" && chmod 0700 "$run/inbox" "$run/work" &&
    chown "root:$VA_PAGE_USER" "$keydir" && chmod 0750 "$keydir"; }; then
    log "mariadb: cannot make the page's directories"
    return 1
  fi
  host_file="$(mariadb_page_host_file)"
  if [ "$(cat "$host_file" 2>/dev/null)" != "$VA_HOST" ]; then
    printf '%s\n' "$VA_HOST" | write_atomic "$host_file" 0644 || return 1
  fi
  if [ ! -f "$(mariadb_status_file)" ]; then
    mariadb_write_status none "" || return 1
  fi
  tmpfiles="$(p /etc/tmpfiles.d)"
  mkdir -p "$tmpfiles" || return 1
  write_atomic "$tmpfiles/vps-apps-mariadb.conf" 0644 <<CONF
# vps-apps mariadb: the server page's inbox and the root unit's work directory (tmpfs).
d /run/vps-apps-mariadb 0755 root root -
d /run/vps-apps-mariadb/inbox 0700 $VA_PAGE_USER $VA_PAGE_USER -
d /run/vps-apps-mariadb/work 0700 root root -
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

# mariadb_memory: the InnoDB buffer pool size from the RAM: half of MemTotal, rounded down to whole
# MB. InnoDB keeps its data and indexes in the buffer pool and reads its files with O_DIRECT, so the
# page cache does not cache them a second time; MariaDB's documentation puts the pool at up to 80 %
# of the RAM of a server that runs nothing else
# (https://mariadb.com/docs/server/server-usage/storage-engines/innodb/innodb-buffer-pool). Half
# leaves room for the connections' own buffers, the proxy, the page and the system on a small
# server. Fails when /proc/meminfo has no MemTotal.
mariadb_memory() {
  local kib
  kib="$(awk '$1 == "MemTotal:" { print $2; exit }' "$(p /proc/meminfo)" 2>/dev/null)"
  if ! [[ "$kib" =~ ^[1-9][0-9]*$ ]]; then
    log "mariadb: cannot read MemTotal from /proc/meminfo"
    return 1
  fi
  printf '%sM\n' "$((kib / 2048))"
}

# mariadb_image_uid <image>: the uid of the user mysql in the image, from a one-off container with
# no network. Fails unless it is a number other than 0.
mariadb_image_uid() {
  local uid
  uid="$(docker run --rm --network none --entrypoint id "$1" -u mysql)" || return 1
  if ! [[ "$uid" =~ ^[1-9][0-9]*$ ]]; then
    log "mariadb: the image's mysql user has no usable uid"
    return 1
  fi
  printf '%s\n' "$uid"
}

# mariadb_env_get <key>: a value from the app's .env, read as data.
mariadb_env_get() {
  sed -n "s/^$1=//p" "$(app_data_dir)/.env" 2>/dev/null | head -n 1
}

# mariadb_write_env: the .env from env.tmpl, mode 0600. The images and MARIADB_UID are resolved
# before it is written, so a failure leaves no .env.
mariadb_write_env() {
  local data line out="" key image page_image uid gid db_uid mem
  data="$(app_data_dir)"
  image="$(resolve_image_digest "$VA_MARIADB_IMAGE_REF")" || return 1
  page_image="$(resolve_image_digest "$VA_PAGE_IMAGE_REF")" || return 1
  db_uid="$(mariadb_image_uid "$image")" || return 1
  mem="$(mariadb_memory)" || return 1
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  local -A vars=(
    [MARIADB_IMAGE]="$image" [MARIADB_IMAGE_REF]="$VA_MARIADB_IMAGE_REF"
    [PAGE_IMAGE]="$page_image" [PAGE_IMAGE_REF]="$VA_PAGE_IMAGE_REF" [PAGE_UID]="$uid" [PAGE_GID]="$gid"
    [MARIADB_UID]="$db_uid" [VA_SITE_ADDRS]="$(app_site_addrs)" [MARIADB_BUFFER_POOL]="$mem"
  )
  while IFS= read -r line || [ -n "$line" ]; do
    for key in "${!vars[@]}"; do
      line="${line//@${key}@/"${vars[$key]}"}"
    done
    out+="$line"$'\n'
  done <"$VA_APP_DIR/env.tmpl"
  printf '%s' "$out" | write_atomic "$data/.env" 0600
}

# mariadb_prepare_data_dir: the data directory, root's, 0700. Only root on the host goes in: the
# containers get their files through bind mounts, which dockerd (root) sets up. tls/ inside it
# belongs to the image's mysql uid, and that uid may be a system account's on the host; with the
# data directory closed, no process of that account can read the key or change the pair.
mariadb_prepare_data_dir() {
  local data
  data="$(app_data_dir)"
  if ! { mkdir -p "$data" && chown root:root "$data" && chmod 0700 "$data"; }; then
    log "mariadb: cannot make the data directory"
    return 1
  fi
}

# mariadb_prepare_tls: tls/, owned by MARIADB_UID from the .env, mode 0700. Its content (the pair
# certsync installs) is kept.
mariadb_prepare_tls() {
  local dir db_uid
  dir="$(app_data_dir)/tls"
  db_uid="$(mariadb_env_get MARIADB_UID)"
  if ! [[ "$db_uid" =~ ^[1-9][0-9]*$ ]]; then
    log "mariadb: the .env has no MARIADB_UID, the image's mysql uid"
    return 1
  fi
  if ! { mkdir -p "$dir" && chown "$db_uid" "$dir" && chmod 0700 "$dir"; }; then
    log "mariadb: cannot make the TLS directory"
    return 1
  fi
}

# mariadb_prepare_credentials: the credentials file and the page's copy with the recorded password,
# or a new generated one when none is recorded. app_prepare runs it under the new-password lock
# (mariadb_with_lock), so it never writes between a password change and that change's own write of
# the files.
mariadb_prepare_credentials() {
  local pw
  pw="$(mariadb_password)" || pw="$(mariadb_new_secret)" || return 1
  mariadb_write_credentials "$pw"
}

# app_prepare: the superuser's password and the admin password (made once, kept on a re-run), the
# page's paths, the .env (made once, so the pinned digests, MARIADB_UID and the buffer pool size
# stay on a re-run), the TLS directory, the certificate's timer and the new-password units. No
# container is started and no port published.
app_prepare() {
  mariadb_prepare_data_dir || return 1
  mariadb_write_superuser_password || return 1
  mariadb_prepare_page || return 1
  if ! mariadb_with_lock mariadb_prepare_credentials; then
    log "mariadb: cannot write the credentials file and the page's copy"
    return 1
  fi
  if [ ! -f "$(app_data_dir)/.env" ]; then
    mariadb_write_env || return 1
  fi
  mariadb_prepare_tls || return 1
  mariadb_install_cert_units || return 1
  mariadb_install_newpass_units
}

app_up_setup() {
  # MariaDB alone: the page starts only in app_expose, once there is something safe to show.
  app_compose up -d mariadb
}

# mariadb_ready: MariaDB answers on its socket inside the container, and it is the server for good:
# during its first start the image's entrypoint runs a temporary server on the same socket (to make
# the data directory's accounts), then stops it and execs mariadbd as PID 1. mariadb-admin ping
# exits 0 whenever the server answers, an "Access denied" included, so it needs no account.
mariadb_ready() {
  # shellcheck disable=SC2016 # expanded by the container's sh, not here
  app_compose exec -T mariadb sh -c 'mariadb-admin --no-defaults --protocol=socket --skip-ssl ping --silent && [ "$(cat /proc/1/comm)" = mariadbd ]' >/dev/null 2>&1
}

# mariadb_wait_ready: wait, bounded by VA_MARIADB_WAIT (300 seconds), until MariaDB is ready on
# its socket; a first start makes the data directory before it serves.
mariadb_wait_ready() {
  local deadline
  deadline=$((SECONDS + ${VA_MARIADB_WAIT:-300}))
  until mariadb_ready; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "mariadb: not ready on its socket"
      return 1
    fi
    sleep "${VA_MARIADB_INTERVAL:-2}"
  done
}

# mariadb_super_sql <sql>: run SQL as root, over the socket inside the container, identified by
# unix_socket (docker compose exec runs as the container's root, whose name is MariaDB's root). The
# SQL reaches the client on its stdin through printf, a builtin, so it is on no command line; the
# client reads its stdin in batch mode, which stops at the first error, and prints only the rows
# a statement returns, without column names. Batch mode also prints a failed statement whole by
# default (print-query-on-error, checked on 12.3.4), and the statement that sets a password holds
# it: --skip-print-query-on-error keeps the error's code and message only. --no-defaults: no option
# file in the image changes it. --skip-ssl: the client asks for TLS on the socket too, and once the
# certificate has expired, say while the proxy cannot renew it, it fails with ERROR 2026 before it
# logs in (checked on 12.3.4), which would lock root out of the server that FLUSH SSL must reload.
# The socket never leaves the container, so every client call over it in this file, in rc mariadb
# and in the README carries --skip-ssl.
mariadb_super_sql() {
  printf '%s\n' "$1" | app_compose exec -T mariadb mariadb --no-defaults --protocol=socket --skip-ssl -u root --batch --skip-column-names --skip-print-query-on-error
}

# mariadb_root_socket_sql: root@localhost identified by unix_socket only, and no other root account.
# The image's entrypoint gives root@localhost a password (MARIADB_ROOT_PASSWORD_FILE) and no other
# host (MARIADB_ROOT_HOST=localhost, compose.yml); this makes the socket the only way in.
mariadb_root_socket_sql() {
  cat <<'SQL'
SET SESSION sql_log_bin = 0;
ALTER USER 'root'@'localhost' IDENTIFIED VIA unix_socket;
SQL
}

# mariadb_secure_root: mariadb_root_socket_sql, run once as root over the socket with the superuser
# password, which the client reads from MYSQL_PWD: the container's sh sets it from the mounted file,
# so the password is on no command line, here or in the container. On a rerun root is unix_socket
# already, which takes the socket's own user and ignores the password, so the same call passes.
mariadb_secure_root() {
  # shellcheck disable=SC2016 # expanded by the container's sh, not here
  mariadb_root_socket_sql | app_compose exec -T mariadb sh -c 'MYSQL_PWD="$(cat /etc/vps-apps/superuser-password)" exec mariadb --no-defaults --protocol=socket --skip-ssl -u root --batch --skip-column-names --skip-print-query-on-error'
}

# mariadb_password_sql <password>: the SQL that gives admin this password, for a root session. The
# session first turns off, for itself, the general query log (sql_log_off), the slow query log
# (log_slow_query) and the binary log (sql_log_bin), which a customer may turn on later and which
# would keep the statement's text; these are root's to change. MariaDB writes no failed statement to
# its error log, and mariadb_super_sql's client prints an error's code and message, never the
# statement. The password is a quoted literal; only one of the generated shape (64 lowercase hex
# characters) is taken, so it has nothing to escape.
mariadb_password_sql() {
  [[ "$1" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' 'SET SESSION sql_log_off = 1;' 'SET SESSION log_slow_query = 0;' 'SET SESSION sql_log_bin = 0;' \
    "ALTER USER 'admin'@'%' IDENTIFIED BY '$1';"
}

# mariadb_set_admin_password <password>: admin's password, set over the socket as root. Nothing is
# logged: neither the SQL nor, by the settings above, the server.
mariadb_set_admin_password() {
  local sql
  sql="$(mariadb_password_sql "$1")" || return 1
  mariadb_super_sql "$sql"
}

# mariadb_socket_login <password>: admin opens app over the socket inside the container with this
# password (admin@'%' matches the socket too). MYSQL_PWD is exported only in the subshell that runs
# the exec, and named on its command line without a value, so docker compose reads the value from
# its environment.
mariadb_socket_login() {
  local out
  [[ "$1" =~ ^[0-9a-f]{64}$ ]] || return 1
  out="$(
    # shellcheck disable=SC2030 # local to this subshell on purpose: it must not outlive the client
    export MYSQL_PWD="$1"
    app_compose exec -T -e MYSQL_PWD mariadb mariadb --no-defaults --protocol=socket --skip-ssl -u admin --batch --skip-column-names -e 'SELECT 1' app
  )" || return 1
  [ "$out" = 1 ]
}

# mariadb_admin_sql: the database app and the account admin, for a root session. Both are made only
# when missing (IF NOT EXISTS): a new admin gets a password that no client can send ('invalid' is
# no mysql_native_password hash), which mariadb_set_admin_password replaces. The grants are given
# again on every run, and every privilege and grant option admin may have, at every level, is
# taken back first, so a rerun leaves exactly the grants the header of this file explains:
#   - nothing on *.*;
#   - ALL PRIVILEGES on every database through the wildcard `%`, without the grant option;
#   - ALL PRIVILEGES WITH GRANT OPTION on app;
#   - SHOW VIEW alone on mysql and on sys, and LOCK TABLES alone on performance_schema, more
#     specific than `%`, so each is the only grant MariaDB applies to its schema (neither reads or
#     changes anything there without SELECT).
# The fences are given before the wildcard, so a session cut between two statements never leaves
# `%` granted without them.
mariadb_admin_sql() {
  cat <<'SQL'
SET SESSION sql_log_bin = 0;
CREATE DATABASE IF NOT EXISTS `app`;
CREATE USER IF NOT EXISTS 'admin'@'%' IDENTIFIED VIA mysql_native_password USING 'invalid';
REVOKE ALL PRIVILEGES, GRANT OPTION FROM 'admin'@'%';
GRANT SHOW VIEW ON `mysql`.* TO 'admin'@'%';
GRANT SHOW VIEW ON `sys`.* TO 'admin'@'%';
GRANT LOCK TABLES ON `performance_schema`.* TO 'admin'@'%';
GRANT ALL PRIVILEGES ON `%`.* TO 'admin'@'%';
GRANT ALL PRIVILEGES ON `app`.* TO 'admin'@'%' WITH GRANT OPTION;
SQL
}

# app_create_admin <password-file>: root moved to unix_socket only, admin and app made as root over
# the socket, then admin's recorded password proven to open app over the socket. On a rerun the
# statements make nothing twice, and the password is set only when the recorded one does not open
# app already. The password file is read for one thing only: the page login's fallback, the install
# password's hash, for a server whose root has no password (page_set_install_password).
app_create_admin() {
  local pw
  if ! pw="$(mariadb_password)"; then
    log "mariadb: no generated admin password in the credentials file"
    return 1
  fi
  mariadb_wait_ready || return 1
  if ! mariadb_secure_root; then
    log "mariadb: cannot make root log in by the socket only"
    return 1
  fi
  if ! mariadb_super_sql "$(mariadb_admin_sql)"; then
    log "mariadb: cannot create the admin account and the app database"
    return 1
  fi
  if ! mariadb_socket_login "$pw" 2>/dev/null; then
    if ! mariadb_set_admin_password "$pw"; then
      log "mariadb: cannot set the admin password"
      return 1
    fi
    if ! mariadb_socket_login "$pw"; then
      log "mariadb: the admin password does not open the app database over the socket"
      return 1
    fi
  fi
  page_set_install_password "$1"
}

# --- The certificate (certsync.sh and its timer) ------------------------------------------------
#
# MariaDB serves the certificate the proxy obtains for the server's own name (the page is a site
# on that name, so Caddy gets it and renews it). Caddy keeps it in the proxy's data volume as
# caddy/certificates/<issuer>/<host>/<host>.crt (the chain, the server's own certificate first) and
# <host>.key, with one issuer directory per ACME CA it has used. mariadb_cert_sync, run as root
# by certsync.sh from its timers (twice a day and after boot) and by app_expose once, copies the
# pair for VA_HOST into tls/ when it differs from the one there, then has MariaDB load it with
# FLUSH SSL, without a restart: open connections keep their session, new ones get the new
# certificate. A FLUSH SSL that cannot load the pair fails ("Failed to refresh SSL") and MariaDB
# keeps serving the pair it had (checked on 12.3.4). MariaDB has no ALTER INSTANCE RELOAD TLS,
# which is MySQL's statement.

# The proxy's Caddy data volume: caddy_data of the compose project vps-apps-proxy
# (base/proxy/compose.yml).
VA_MARIADB_CADDY_VOLUME=vps-apps-proxy_caddy_data
# A chain or key file larger than this is not one Caddy wrote: it is not read.
VA_MARIADB_CERT_MAX=65536

mariadb_tls_dir() {
  printf '%s/tls' "$(app_data_dir)"
}

mariadb_cert_expiry_file() {
  printf '%s/page-status/cert-expiry' "$(app_data_dir)"
}

# mariadb_put_unit <path>: stdin as the unit file, mode 0644, replaced atomically, unless the
# file already holds exactly that with that mode: then it is left alone. Sets
# VA_MARIADB_UNITS_WRITTEN=yes when it wrote.
mariadb_put_unit() {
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
  VA_MARIADB_UNITS_WRITTEN=yes
}

# mariadb_units_settled <unit...>: no unit file was written by this run (mariadb_put_unit) and
# systemd has every one of these units as it is on disk (no daemon-reload pending for it).
mariadb_units_settled() {
  local u
  [ -z "${VA_MARIADB_UNITS_WRITTEN:-}" ] || return 1
  for u in "$@"; do
    [ "$(systemctl show --property=NeedDaemonReload --value "$u" 2>/dev/null)" != yes ] || return 1
  done
}

# mariadb_unit_running <unit>: the unit active, started when it is not (a failed state cleared
# first: a path unit that hit its trigger limit stays failed until then). No file changes.
mariadb_unit_running() {
  systemctl is-active --quiet "$1" 2>/dev/null && return 0
  systemctl reset-failed "$1" >/dev/null 2>&1 || true
  systemctl start "$1"
}

# mariadb_install_cert_units: the oneshot service that runs certsync.sh, and its two timers,
# enabled. The service runs as root (no User=): it reads the proxy's volume and gives the files to
# MariaDB's uid. Its exit 75 (EX_TEMPFAIL: the proxy has no certificate for the name yet, as
# right after install) counts as a success (SuccessExitStatus): nothing is wrong with the unit, the
# next run looks again. certsync.sh gives that one result its own code, so exit 1, which bash also
# uses for a failure of the script itself (a library it cannot load, say), is never hidden. Exit 2,
# an error, and any other code leave it failed.
#   - vps-apps-mariadb-cert.timer, twice a day: enough for certificates of 90 days and shorter,
#     which Caddy renews at a third of their life left. The random delay spreads the servers' runs,
#     and Persistent runs a missed one at the next boot.
#   - vps-apps-mariadb-cert-boot.timer, two minutes after every boot, without a random delay:
#     systemd applies RandomizedDelaySec to every trigger of a timer, so the boot run has a timer of
#     its own. A pair left unmatched by a run cut between its two renames is put right soon after
#     the server comes back, not up to an hour later. systemd also runs it at once when the timer
#     first starts more than two minutes after boot, as at install, which is harmless.
# Each file is written only when it differs, and systemd is reloaded and the timers enabled only
# when a file was written, systemd still has an older copy, or a timer is not enabled, so on a
# server that has them (rc update) nothing changes. A timer that is enabled but not active
# (stopped) is started again.
mariadb_install_cert_units() {
  local unit_dir
  unit_dir="$(p /etc/systemd/system)"
  mkdir -p "$unit_dir" || return 1
  VA_MARIADB_UNITS_WRITTEN=""
  mariadb_put_unit "$unit_dir/vps-apps-mariadb-cert.service" <<'UNIT' || return 1
[Unit]
Description=vps-apps: give MariaDB the proxy's certificate for the server's name
After=docker.service

[Service]
Type=oneshot
ExecStart=/bin/bash /opt/vps-apps/current/apps/mariadb/certsync.sh
SuccessExitStatus=75
UMask=0077
TimeoutStartSec=10min
UNIT
  mariadb_put_unit "$unit_dir/vps-apps-mariadb-cert.timer" <<'UNIT' || return 1
[Unit]
Description=vps-apps: check the proxy's certificate for MariaDB twice a day

[Timer]
OnCalendar=*-*-* 00/12:00:00
RandomizedDelaySec=1h
Persistent=true
Unit=vps-apps-mariadb-cert.service

[Install]
WantedBy=timers.target
UNIT
  mariadb_put_unit "$unit_dir/vps-apps-mariadb-cert-boot.timer" <<'UNIT' || return 1
[Unit]
Description=vps-apps: check the proxy's certificate for MariaDB after boot

[Timer]
OnBootSec=2min
Unit=vps-apps-mariadb-cert.service

[Install]
WantedBy=timers.target
UNIT
  local timer
  if ! { mariadb_units_settled vps-apps-mariadb-cert.service vps-apps-mariadb-cert.timer \
    vps-apps-mariadb-cert-boot.timer &&
    systemctl is-enabled --quiet vps-apps-mariadb-cert.timer 2>/dev/null &&
    systemctl is-enabled --quiet vps-apps-mariadb-cert-boot.timer 2>/dev/null; }; then
    systemctl daemon-reload || return 1
    for timer in vps-apps-mariadb-cert.timer vps-apps-mariadb-cert-boot.timer; do
      systemctl enable --now "$timer" || return 1
    done
  fi
  for timer in vps-apps-mariadb-cert.timer vps-apps-mariadb-cert-boot.timer; do
    mariadb_unit_running "$timer" || return 1
  done
}

# mariadb_cert_log <message>: to the install log and to stderr (the unit's journal).
mariadb_cert_log() {
  log "mariadb: $*"
  printf 'mariadb: %s\n' "$*" >&2
}

# mariadb_caddy_certs: the directory where Caddy keeps its certificates, in the proxy's volume.
mariadb_caddy_certs() {
  local mnt
  mnt="$(docker volume inspect --format '{{.Mountpoint}}' "$VA_MARIADB_CADDY_VOLUME" 2>/dev/null)" || return 1
  [[ "$mnt" == /* ]] || return 1
  printf '%s/caddy/certificates\n' "$mnt"
}

# mariadb_cert_source_ok <storage> <file>: the file is a regular file inside the storage once
# every link is followed, and no larger than VA_MARIADB_CERT_MAX. The proxy's container writes
# the storage; a link it left there must not make root copy a file from elsewhere on the host.
mariadb_cert_source_ok() {
  local root real size
  root="$(realpath -e -- "$1" 2>/dev/null)" || return 1
  real="$(realpath -e -- "$2" 2>/dev/null)" || return 1
  [[ "$real" == "$root"/* ]] && [ -f "$real" ] || return 1
  size="$(stat -c %s -- "$real")" || return 1
  [ "$size" -le "$VA_MARIADB_CERT_MAX" ]
}

# mariadb_cert_names <crt>: the DNS names the certificate is for, one per line: its
# subjectAltName DNS entries, or its subject's common name when it has none (what a client's
# name check takes).
mariadb_cert_names() {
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

# mariadb_cert_date <crt>: the certificate's notAfter as YYYY-MM-DD (UTC).
mariadb_cert_date() {
  local end
  end="$(openssl x509 -in "$1" -noout -enddate 2>/dev/null)" || return 1
  [ -n "${end#notAfter=}" ] || return 1
  date -u -d "${end#notAfter=}" +%F 2>/dev/null
}

# mariadb_cert_check <crt> <key>: prints the certificate's notAfter in seconds since 1970 when
# the pair can serve VA_HOST: the first certificate in the file (the server's own) parses, has not
# expired, names VA_HOST exactly (a wildcard does not count), its public key is the key's, and it
# verifies against the system's CA bundle (mariadb_cert_verifies). Otherwise prints why not and
# fails. openssl reads both files by path; nothing secret is on a command line.
mariadb_cert_check() {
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
  names="$(mariadb_cert_names "$crt")"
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
  if ! mariadb_cert_verifies "$crt"; then
    echo "it does not verify against the system's CA certificates"
    return 1
  fi
  printf '%s\n' "$epoch"
}

# mariadb_cert_verifies <crt>: the first certificate in the file chains to a root in the system's
# CA bundle (mariadb_ca_bundle), the trust store a customer's client checks it against too,
# through the intermediates the CA sent with it, which Caddy stores after it in the same file and
# which count only as links of the chain (-untrusted), never as roots. No other store of the host's
# OpenSSL counts. A certificate that signs itself, or one from a CA the system does not trust, fails:
# whatever lies in the proxy's storage, MariaDB only ever gets a certificate a public CA issued.
mariadb_cert_verifies() {
  local bundle
  bundle="$(mariadb_ca_bundle)"
  [ -f "$bundle" ] || return 1
  openssl verify -no-CApath -no-CAstore -CAfile "$bundle" -untrusted "$1" -- "$1" >/dev/null 2>&1
}

# mariadb_cert_expiry: the installed certificate's notAfter as YYYY-MM-DD; fails without one.
mariadb_cert_expiry() {
  local crt
  crt="$(mariadb_tls_dir)/server.crt"
  [ -f "$crt" ] || return 1
  mariadb_cert_date "$crt"
}

# mariadb_write_cert_expiry: page-status/cert-expiry, the installed certificate's expiry date
# for the page (root 0644 in the 0755 status directory, which the page mounts read-only), replaced
# atomically; left alone when it already holds that date.
mariadb_write_cert_expiry() {
  local f day
  f="$(mariadb_cert_expiry_file)"
  day="$(mariadb_cert_expiry)" || return 1
  [ "$(cat "$f" 2>/dev/null)" != "$day" ] || return 0
  mkdir -p "$(dirname "$f")" || return 1
  printf '%s\n' "$day" | write_atomic "$f" 0644
}

# mariadb_cert_sync: give MariaDB the proxy's certificate for VA_HOST. Returns 0 when tls/
# holds the proxy's current pair (installed now, or there already), 1 when the proxy has no usable
# certificate for the name yet (tls/ is left as it is), 2 on an error. One run at a time (flock on
# fd 9, open only for the call), whether the timer or app_expose started it.
mariadb_cert_sync() {
  local lock rc=0
  lock="$(app_data_dir)/.certsync.lock"
  if ! { [ -d "$(app_data_dir)" ] && : >>"$lock"; } 2>/dev/null; then
    mariadb_cert_log "cannot open the certificate sync's lock"
    return 2
  fi
  (
    if ! flock -w 300 9; then
      mariadb_cert_log "another certificate sync still runs"
      exit 2
    fi
    mariadb_cert_sync_locked
  ) 9>>"$lock" || rc=$?
  return "$rc"
}

# mariadb_cert_issuer <storage> <crt>: the issuer directory the certificate is in, for the log,
# with any character outside A-Z a-z 0-9 . _ - shown as ?.
mariadb_cert_issuer() {
  local i="${2#"$1"/}"
  i="${i%%/*}"
  printf '%s' "${i//[^A-Za-z0-9._-]/?}"
}

# mariadb_cert_reload_marker: the file that says tls/ holds a pair MariaDB may not have loaded yet.
# In the data directory, root's: tls/ is mounted into the container and holds only the pair.
mariadb_cert_reload_marker() {
  printf '%s/cert-reload-pending' "$(app_data_dir)"
}

# mariadb_cert_reload: MariaDB loads the pair in tls/ again (FLUSH SSL as root over the socket)
# when its container runs, by the container's state. A container that does not run reads the files
# at its next start, so there is nothing to reload. The pending marker is cleared only then, or
# after a reload that succeeded; a state that cannot be read, or a running container whose reload
# fails, returns 2 with the marker kept.
mariadb_cert_reload() {
  local state
  if ! state="$(app_compose ps --status running --quiet mariadb 2>/dev/null)"; then
    mariadb_cert_log "cannot read the MariaDB container's state: the reload is left for the next run"
    return 2
  fi
  if [ -n "$state" ] && ! mariadb_super_sql 'FLUSH SSL;' >/dev/null; then
    mariadb_cert_log "MariaDB did not load the certificate (FLUSH SSL): the next run tries again"
    return 2
  fi
  if ! rm -f -- "$(mariadb_cert_reload_marker)"; then
    mariadb_cert_log "cannot clear the pending reload"
    return 2
  fi
}

# mariadb_cert_stage_dir: tls-stage/ in the data directory, root's, 0700, made when missing;
# prints its path. Fails, logged, when it is not a directory of its own (a link, say) or not on the
# file system of tls/: a rename into tls/ must be one atomic step, never a copy.
mariadb_cert_stage_dir() {
  local stage tls
  stage="$(app_data_dir)/tls-stage"
  tls="$(mariadb_tls_dir)"
  if ! { { [ -d "$stage" ] && [ ! -L "$stage" ]; } || { [ ! -e "$stage" ] && [ ! -L "$stage" ] && mkdir "$stage"; }; } ||
    ! { chown root:root "$stage" && chmod 0700 "$stage"; }; then
    mariadb_cert_log "cannot prepare the staging directory for the certificate"
    return 1
  fi
  if [ "$(stat -c %d -- "$stage")" != "$(stat -c %d -- "$tls")" ]; then
    mariadb_cert_log "the staging directory is not on the TLS directory's file system"
    return 1
  fi
  printf '%s\n' "$stage"
}

# mariadb_cert_sync_locked: mariadb_cert_sync's work, under its lock.
#   1. Every <issuer>/<VA_HOST>/<VA_HOST>.crt in Caddy's storage with its .key is a candidate; one
#      that fails mariadb_cert_source_ok or mariadb_cert_check is skipped, with the reason
#      logged. Another name's directory, an extra domain's included, is never looked at.
#   2. The candidate with the latest notAfter wins. Byte for byte the pair in tls/: nothing is
#      written, and nothing reloaded unless an earlier run's reload is still pending (step 5); only
#      copies a cut run left in tls-stage/ (or in tls/, from an older release) are removed.
#   3. Otherwise both files are copied to temp files in tls-stage/ (mariadb_cert_stage_dir), at
#      most one byte more than VA_MARIADB_CERT_MAX each, and the copies are checked again while
#      they are still root's 0600 files: no larger than the limit, then mariadb_cert_check, the
#      CA verification included. The source checks of step 1 and the copy are apart in time (Caddy
#      may renew in between, and the proxy's container writes the storage), so the copies, which are
#      what gets installed, decide. Only then do they get MARIADB_UID and their mode (key 0600, read by
#      MariaDB's own user only; certificate 0644), before anything is
#      renamed. tls-stage/ is root's and 0700, so no process with MariaDB's uid, which owns tls/,
#      can swap a copy for a link between its checks, its chown and its rename.
#   4. The key is renamed over server.key first, then the certificate over server.crt (mv -T: a
#      directory that took either name makes the rename fail, never moves the file into it): a
#      server.crt in place means its key is in place too, and a run cut between the two leaves a
#      pair that differs from the proxy's, which the next run replaces.
#   With no candidate in step 1 the result is 1, after a reload an earlier run left pending.
#   5. The reload (mariadb_cert_reload). It is marked pending in the data directory before the
#      first rename and cleared only once it is done, so a run that misses it leaves it to the next
#      one, which finds the pair unchanged and reloads all the same. Then the expiry for the page.
mariadb_cert_sync_locked() {
  local dir stage db_uid certs f key issuer out ok best="" best_end=-1 kt ct day
  if ! valid_hostname "${VA_HOST:-}"; then
    mariadb_cert_log "no valid server name to look the certificate up for"
    return 2
  fi
  dir="$(mariadb_tls_dir)"
  db_uid="$(mariadb_env_get MARIADB_UID)"
  if ! [[ "$db_uid" =~ ^[1-9][0-9]*$ ]] || [ ! -d "$dir" ]; then
    mariadb_cert_log "the TLS directory or the .env's MARIADB_UID is missing"
    return 2
  fi
  if ! certs="$(mariadb_caddy_certs)"; then
    mariadb_cert_log "cannot find the proxy's volume $VA_MARIADB_CADDY_VOLUME"
    return 2
  fi
  for f in "$certs"/*/"$VA_HOST/$VA_HOST.crt"; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    issuer="$(mariadb_cert_issuer "$certs" "$f")"
    key="${f%.crt}.key"
    if ! mariadb_cert_source_ok "$certs" "$f" || ! mariadb_cert_source_ok "$certs" "$key"; then
      mariadb_cert_log "skipped the certificate in $issuer: a file is missing, outside the proxy's storage or not a regular file"
      continue
    fi
    if ! out="$(mariadb_cert_check "$f" "$key")"; then
      mariadb_cert_log "skipped the certificate in $issuer: $out"
      continue
    fi
    if [ "$out" -gt "$best_end" ]; then
      best="$f"
      best_end="$out"
    fi
  done
  if [ -z "$best" ]; then
    mariadb_cert_log "no certificate for $VA_HOST in the proxy's storage yet"
    # A reload an earlier run left pending is for the pair in tls/, which is still what MariaDB
    # must load.
    if [ -e "$(mariadb_cert_reload_marker)" ]; then
      mariadb_cert_reload || return 2
    fi
    return 1
  fi
  key="${best%.crt}.key"
  if cmp -s -- "$best" "$dir/server.crt" && cmp -s -- "$key" "$dir/server.key"; then
    # The pair of an earlier run whose reload did not happen.
    if [ -e "$(mariadb_cert_reload_marker)" ]; then
      mariadb_cert_reload || return 2
    fi
    if ! mariadb_write_cert_expiry; then
      mariadb_cert_log "cannot write the certificate's expiry for the page"
      return 2
    fi
    # Copies a cut run left behind go here too, not only when a new pair comes: only once the
    # staging directory is checked to be root's own 0700 directory, and only by their names.
    if compgen -G "$(app_data_dir)/tls-stage/.new.*" >/dev/null || compgen -G "$dir/.new.*" >/dev/null; then
      stage="$(mariadb_cert_stage_dir)" || return 2
      rm -f -- "$stage"/.new.* "$dir"/.new.*
    fi
    return 0
  fi
  stage="$(mariadb_cert_stage_dir)" || return 2
  # Copies a cut run left behind: in the staging directory, or inside tls/ where an older release
  # staged them (rm removes a link, never what it points to).
  rm -f -- "$stage"/.new.* "$dir"/.new.*
  kt="" ct=""
  if ! { kt="$(mktemp "$stage/.new.XXXXXX")" && ct="$(mktemp "$stage/.new.XXXXXX")" &&
    head -c "$((VA_MARIADB_CERT_MAX + 1))" -- "$key" >"$kt" &&
    head -c "$((VA_MARIADB_CERT_MAX + 1))" -- "$best" >"$ct"; }; then
    rm -f -- "$kt" "$ct"
    mariadb_cert_log "cannot copy the certificate into the staging directory"
    return 2
  fi
  # The copies are what gets installed, so they are what is checked, while they are still root's.
  ok=no
  if [ "$(stat -c %s -- "$kt")" -gt "$VA_MARIADB_CERT_MAX" ] ||
    [ "$(stat -c %s -- "$ct")" -gt "$VA_MARIADB_CERT_MAX" ]; then
    out="a file is larger than $VA_MARIADB_CERT_MAX bytes"
  elif out="$(mariadb_cert_check "$ct" "$kt")"; then
    ok=yes
  fi
  if [ "$ok" != yes ]; then
    rm -f -- "$kt" "$ct"
    mariadb_cert_log "the certificate changed while it was copied ($out): the next run takes it"
    return 2
  fi
  if ! { chown "$db_uid" "$kt" && chmod 0600 "$kt" && chown "$db_uid" "$ct" && chmod 0644 "$ct"; }; then
    rm -f -- "$kt" "$ct"
    mariadb_cert_log "cannot give the certificate's copies to MariaDB's user"
    return 2
  fi
  # Before the first rename: from here on, a run that ends before its reload leaves it pending.
  if ! : >"$(mariadb_cert_reload_marker)"; then
    rm -f -- "$kt" "$ct"
    mariadb_cert_log "cannot mark the reload as pending"
    return 2
  fi
  if ! mv -fT "$kt" "$dir/server.key"; then
    rm -f -- "$kt" "$ct"
    mariadb_cert_log "cannot put the new key in place"
    return 2
  fi
  if ! mv -fT "$ct" "$dir/server.crt"; then
    rm -f -- "$ct"
    mariadb_cert_log "cannot put the new certificate in place, after its key: the next run puts the pair right"
    return 2
  fi
  day="$(mariadb_cert_expiry)" || day=unknown
  issuer="$(mariadb_cert_issuer "$certs" "$best")"
  mariadb_cert_log "installed the certificate for $VA_HOST from $issuer, valid until $day"
  mariadb_cert_reload || return 2
  if ! mariadb_write_cert_expiry; then
    mariadb_cert_log "cannot write the certificate's expiry for the page"
    return 2
  fi
  return 0
}

# --- Exposure (app_expose, app_ready_check, app_domain_added) ------------------------------------
#
# app_expose puts MariaDB on the internet only after a client on the server's own address has proved
# what a customer gets there: admin opens app over TLS with the certificate verified for the name
# against the system's CA store, and a connection without TLS is refused for that alone, before any
# password is checked. The firewall opens 3306 last. Until then the host's rules drop 3306 from the
# outside even while MariaDB publishes it (DOCKER-USER drops the outside interface for any port that
# /etc/vps-apps/open-ports does not list).

# The page's path prefix on the server's names, and MariaDB's port.
VA_MARIADB_PAGE_PREFIX=/_server
VA_MARIADB_PORT=3306

# mariadb_page_exec <command...>: a command in the page's container.
mariadb_page_exec() {
  app_compose exec -T page "$@"
}

# mariadb_ca_bundle: the host's CA bundle, the system trust store a customer's client also has,
# which the proofs give the client as --ssl-ca.
mariadb_ca_bundle() {
  p /etc/ssl/certs/ca-certificates.crt
}

# mariadb_reason <output>: the line of the client's or docker's output that says why it failed (the
# first that names an error, else the first), printable characters only, at most 300, for the log.
mariadb_reason() {
  local line
  line="$(grep -m 1 -iE 'error|fatal' <<<"$1")" || line="$(grep -m 1 . <<<"$1")" || line=""
  line="${line//[^[:print:]]/}"
  printf '%s' "${line:0:300}"
}

# mariadb_net_client <tls|plain> [-e MYSQL_PWD]: the mariadb client as a client of the server's own
# address, SELECT 1 as admin in app. Prints the client's output and its errors. It runs in a one-off
# container of the image MariaDB runs (pinned in the .env and on the host already: --pull never) on
# the host network, never inside MariaDB's container: that container's traffic to the public address
# enters the host's input chain, which drops it. From the host's own network namespace, Docker's nat
# rule takes the connection to the published port: the path a customer's connection takes once the
# firewall lets the outside in. The client connects to VA_HOST, which --add-host points at VA_IP in
# the container's /etc/hosts, so the certificate's name is checked and no DNS answer decides where
# it goes. The container runs as MariaDB's uid with a read-only root, no capabilities and no way to
# gain privileges; the CA bundle is mounted read-only (--mount fails on a missing file instead of
# making an empty directory). --no-defaults: no option file in the image changes the client.
#   - tls: TLS with the certificate verified against the CA bundle and for the name
#     (--ssl-verify-server-cert with --ssl-ca: a certificate that does not chain to it fails, even
#     with the right password).
#   - plain: no TLS at all (--skip-ssl).
# With -e MYSQL_PWD the caller's MYSQL_PWD is passed by name only, so its value is on no command
# line; without it the client sends no password.
mariadb_net_client() {
  local mode="$1" image uid ca
  local -a env=() tls=()
  if [ "$#" -eq 3 ] && [ "$2" = -e ] && [ "$3" = MYSQL_PWD ]; then
    env=(-e MYSQL_PWD)
  elif [ "$#" -ne 1 ]; then
    echo "error: mariadb_net_client takes <tls|plain> [-e MYSQL_PWD]"
    return 1
  fi
  case "$mode" in
    tls) tls=(--ssl-verify-server-cert --ssl-ca=/etc/vps-apps/ca.crt) ;;
    plain) tls=(--skip-ssl) ;;
    *)
      echo "error: mariadb_net_client takes <tls|plain> [-e MYSQL_PWD]"
      return 1
      ;;
  esac
  image="$(mariadb_env_get MARIADB_IMAGE)"
  uid="$(mariadb_env_get MARIADB_UID)"
  ca="$(mariadb_ca_bundle)"
  if ! [[ "$image" =~ ^[a-z0-9][a-z0-9./_-]*@sha256:[0-9a-f]{64}$ ]] || ! [[ "$uid" =~ ^[1-9][0-9]*$ ]]; then
    echo "error: the .env has no pinned MariaDB image or no MARIADB_UID"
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
  docker run --rm --pull never --network host --add-host "$VA_HOST:$VA_IP" --read-only --cap-drop ALL \
    --security-opt no-new-privileges --user "$uid" "${env[@]}" \
    --mount "type=bind,source=$ca,target=/etc/vps-apps/ca.crt,readonly" --entrypoint mariadb "$image" \
    --no-defaults --host="$VA_HOST" --port="$VA_MARIADB_PORT" --protocol=tcp --user=admin "${tls[@]}" \
    --connect-timeout=10 --batch --skip-column-names -e 'SELECT 1' app 2>&1
}

# mariadb_refused_password <output>: the client's output is MariaDB's own refusal of admin's
# password (error 1045), which it sends only once the connection got past the transport check.
mariadb_refused_password() {
  [[ "$1" == *"ERROR 1045 (28000): Access denied for user 'admin'@"* ]]
}

# mariadb_tls_login <password>: admin opens app over TLS on the server's address with this
# password, the certificate verified for VA_HOST against the CA bundle. MYSQL_PWD is exported only in
# the subshell that runs the client. On a failure the reason goes to stderr; only a password of the
# generated shape is tried.
mariadb_tls_login() {
  local out rc=0
  [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]] || return 1
  out="$(
    # shellcheck disable=SC2030,SC2031 # local to this subshell on purpose: it must not outlive the client
    export MYSQL_PWD="$1"
    mariadb_net_client tls -e MYSQL_PWD
  )" || rc=$?
  if [ "$rc" -eq 0 ] && [ "$(tail -n 1 <<<"$out")" = 1 ]; then
    return 0
  fi
  mariadb_reason "$out" >&2
  return 1
}

# mariadb_plain_refused: a connection without TLS to the same address is refused by MariaDB for
# that alone (require_secure_transport, error 3159), before any password is checked: MariaDB gives
# the same answer to a right, a wrong or no password. Any other end does not count: one that got
# in, one that MariaDB refused for its password, or one that MariaDB never answered (connection
# refused, a timeout), which proves nothing about the setting. No password is given. On a failure
# the reason goes to stderr.
mariadb_plain_refused() {
  local out rc=0
  out="$(mariadb_net_client plain)" || rc=$?
  if [ "$rc" -ne 0 ] && [[ "$out" == *"ERROR 3159 (08004): Connections using insecure transport are prohibited while --require_secure_transport=ON."* ]]; then
    return 0
  fi
  if [ "$rc" -eq 0 ]; then
    echo "a connection without TLS got in" >&2
  else
    mariadb_reason "$out" >&2
  fi
  return 1
}

# mariadb_wait_cert: mariadb_cert_sync until tls/ holds the proxy's certificate for VA_HOST,
# VA_MARIADB_CERT_TRIES times (60), VA_MARIADB_CERT_INTERVAL seconds apart (5): five minutes for the
# proxy to obtain it. A sync that errors (exit 2) ends the wait at once. The sync's own lines still
# reach the install log; its stderr copy of them is dropped.
mariadb_wait_cert() {
  local i rc tries="${VA_MARIADB_CERT_TRIES:-60}"
  for ((i = 1; i <= tries; i++)); do
    rc=0
    mariadb_cert_sync 2>/dev/null || rc=$?
    case "$rc" in
      0) return 0 ;;
      1) ;;
      *)
        log "mariadb: the certificate for $VA_HOST could not be installed"
        return 1
        ;;
    esac
    [ "$i" -eq "$tries" ] || sleep "${VA_MARIADB_CERT_INTERVAL:-5}"
  done
  log "mariadb: no certificate for $VA_HOST from the proxy after $tries tries"
  return 1
}

# mariadb_open_port: list 3306/tcp in /etc/vps-apps/open-ports through the firewall's own apply
# (base/50-firewall.sh, as rc port open does), so the host and the DOCKER-USER rules let customers
# in. Every port already listed is kept; one already there is left as it is, never listed twice.
# On a failure nothing changes.
mariadb_open_port() {
  local file cand current entry="$VA_MARIADB_PORT/tcp"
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
    log "mariadb: the firewall did not take $entry"
    return 1
  fi
}

# mariadb_root_accounts_sql: the root accounts, one row each as user@host=plugin, for a root session.
# A + follows the plugin when the account takes two plugins or more. Such an account keeps one of
# them in plugin and lists them all in auth_or, with {} for the one in plugin, so the plugin alone
# would not show the others: IDENTIFIED VIA unix_socket OR mysql_native_password keeps
# mysql_native_password as the plugin, and unix_socket only in auth_or. ALTER USER back to one
# plugin leaves auth_or as [{}], which is one plugin, so only two entries or more count (all checked
# on 12.3.4).
mariadb_root_accounts_sql() {
  cat <<'SQL'
SELECT CONCAT(user, '@', host, '=', JSON_VALUE(priv, '$.plugin'), IF(IFNULL(JSON_LENGTH(priv, '$.auth_or'), 0) > 1, '+', '')) FROM mysql.global_priv WHERE user = 'root';
SQL
}

# mariadb_root_socket_only: root is root@localhost by unix_socket alone, and no other root account
# exists, read as root over the socket. app_create_admin made it so; this proves it again before
# 3306 opens, so a root with a password, or one for another host, never meets the network.
mariadb_root_socket_only() {
  local out why
  if ! out="$(mariadb_super_sql "$(mariadb_root_accounts_sql)" 2>&1)"; then
    why="$(mariadb_reason "$out")"
    log "mariadb: refusing to expose, cannot read the root accounts${why:+ ($why)}"
    return 1
  fi
  if [ "$out" != 'root@localhost=unix_socket' ]; then
    [ -n "$out" ] || out='no root account'
    out="$(paste -sd' ' <<<"$out")"
    out="${out//[^[:print:]]/}"
    log "mariadb: refusing to expose, root is not root@localhost by unix_socket alone: ${out:0:300}"
    return 1
  fi
}

# mariadb_back_to_setup: after a failure once the page went on the server's names. The marker goes
# first, so rc names the setup file again; then the stack starts again from it, which recreates
# MariaDB on its socket only, publishing nothing, and the page off the proxy's network; then the
# failed page is shown on the server's name, which the page no longer serves. When that start
# fails, or the marker cannot be removed, the stack is taken down, so nothing stays published
# either way. The firewall is left alone: a 3306 an earlier run listed stays listed, and with
# nothing published it reaches nothing.
mariadb_back_to_setup() {
  rm -f "$(app_data_dir)/exposed"
  if [ -e "$(app_data_dir)/exposed" ] || ! app_compose up -d; then
    log "mariadb: cannot start the setup stack again, taking it down"
    app_compose down || true
  fi
  set_site_mode failed
}

# app_expose: refuses unless the password check answers (page_auth_ready: a service that cannot
# start fails here in seconds), the server has a valid address and the credentials file holds the
# admin password. Then, in this order:
#   1. the stack back in setup state (marker removed, MariaDB on its socket only, the page on no
#      proxy network), so a retry after a failed or cut run starts from the same place;
#   2. the page, asked in its own container, must answer a request without a session with the login
#      and nothing else (page_login_enforced_inside);
#   3. the marker, the site mode app, and the page recreated on the server's names (the expose
#      file; only the page: MariaDB keeps running from the setup file), so the proxy serves it and
#      keeps the certificate for VA_HOST;
#   4. the wait for that certificate, and its install in tls/ (mariadb_wait_cert);
#   5. MariaDB recreated from the expose file: TLS only with that certificate, 3306 published, still
#      closed to the outside by the firewall;
#   6. the TLS login proved, then the connection without TLS proved refused, on the server's
#      address;
#   7. root read back as root@localhost by unix_socket alone (mariadb_root_socket_only);
#   8. 3306 opened in the firewall.
# A failure from step 3 on goes back to setup (mariadb_back_to_setup) and leaves 3306 as it was.
app_expose() {
  local pw err
  if ! page_auth_ready; then
    log "mariadb: refusing to expose, the password check does not answer"
    return 1
  fi
  if ! valid_ipv4 "${VA_IP:-}"; then
    log "mariadb: refusing to expose, no valid server address"
    return 1
  fi
  if ! pw="$(mariadb_password)"; then
    log "mariadb: refusing to expose, no generated admin password in the credentials file"
    return 1
  fi
  rm -f "$(app_data_dir)/exposed"
  if ! app_compose up -d; then
    log "mariadb: cannot bring the setup stack up before exposing"
    return 1
  fi
  mariadb_wait_ready || return 1
  if ! page_retry page_login_enforced_inside mariadb_page_exec "$VA_MARIADB_PAGE_PREFIX"; then
    log "mariadb: refusing to expose, the server page does not enforce its login or the password check does not answer"
    return 1
  fi
  if ! : >"$(app_data_dir)/exposed"; then
    log "mariadb: cannot write the exposed marker"
    return 1
  fi
  set_site_mode app
  if ! app_compose up -d page; then
    log "mariadb: starting the exposed page failed"
    mariadb_back_to_setup
    return 1
  fi
  if ! mariadb_wait_cert; then
    mariadb_back_to_setup
    return 1
  fi
  if ! app_compose up -d mariadb || ! mariadb_wait_ready; then
    log "mariadb: starting MariaDB with TLS failed"
    mariadb_back_to_setup
    return 1
  fi
  if ! err="$(mariadb_tls_login "$pw" 2>&1 >/dev/null)"; then
    log "mariadb: refusing to expose, admin cannot log in over TLS on $VA_HOST:$VA_MARIADB_PORT${err:+ ($err)}"
    mariadb_back_to_setup
    return 1
  fi
  if ! err="$(mariadb_plain_refused 2>&1 >/dev/null)"; then
    log "mariadb: refusing to expose, a connection without TLS is not refused for its transport${err:+ ($err)}"
    mariadb_back_to_setup
    return 1
  fi
  if ! mariadb_root_socket_only; then
    mariadb_back_to_setup
    return 1
  fi
  if ! mariadb_open_port; then
    mariadb_back_to_setup
    return 1
  fi
}

# app_ready_check: over HTTPS on the server's own name the page sends a visitor without a session
# to its login and the password check answers (page_login_enforced_https), and admin opens app over
# TLS on the server's address with the recorded password (mariadb_tls_login).
app_ready_check() {
  local pw
  page_login_enforced_https "$VA_MARIADB_PAGE_PREFIX" || return 1
  pw="$(mariadb_password)" || return 1
  mariadb_tls_login "$pw"
}

# app_domain_added <domain>: rewrite the address list from the host and /etc/vps-apps/domains, so
# every name stays served, and recreate the page with the new labels. MariaDB is not restarted and
# keeps the certificate of the server's own name: an extra domain reaches the page only.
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
# /run/vps-apps-mariadb/inbox; the path unit vps-apps-mariadb-newpass.path starts the root
# service that runs newpass.sh. MariaDB keeps only a hash of a password, so a change that
# is cut off half way leaves nothing to rebuild a lost password from. So the new password is written
# to a pending file (root 0600, password.pending in the data directory) before anything changes,
# and it is the record of a change in flight: the credentials file and the page's copy are written
# one after the other, never as one atomic pair, so neither of them alone is trusted after a cut.
# Every run starts by settling an earlier cut one (mariadb_recover_locked), and so does
# vps-apps-mariadb-recover.service at every boot (newpass.sh --recover): it proves which password
# opens app over the socket, and makes both files say that one. One run at a time, either way (a
# lock in the data directory). No password reaches a command line, a log line or the status.

# The largest request file the page may leave; it writes an empty one.
VA_MARIADB_MAX_REQUEST=64
# The page's two outcome messages, also written when a boot check settles a cut change.
VA_MARIADB_NEWPASS_DONE="The new password is in force. Apps still connected keep their session; give the others the new password."
VA_MARIADB_NEWPASS_FAILED="The password was not changed. The old one still works."
VA_MARIADB_NEWPASS_DETAILS="Details: journalctl -u vps-apps-mariadb-newpass"

mariadb_pending_file() {
  printf '%s/password.pending' "$(app_data_dir)"
}

# mariadb_install_newpass_units: the path unit on the inbox and the service it starts, and the
# oneshot that runs the check at boot, all as root (no User=): they run root's SQL in
# MariaDB's container and write root's credentials file. The check at boot is ordered after
# Docker; the stack has no unit of its own, so newpass.sh --recover waits, bounded, for MariaDB
# on its socket and gives up without touching anything when it does not come (a failed oneshot does
# not fail the boot). TMPDIR keeps anything bash or a tool writes on the tmpfs. As for the
# certificate's units, a file is written only when it differs, and systemd reloaded and the units
# enabled only when a file was written, systemd still has an older copy, or one is not enabled. A
# path unit that is enabled but not active (stopped, or failed on its trigger limit) is started
# again.
mariadb_install_newpass_units() {
  local unit_dir
  unit_dir="$(p /etc/systemd/system)"
  mkdir -p "$unit_dir" || return 1
  VA_MARIADB_UNITS_WRITTEN=""
  mariadb_put_unit "$unit_dir/vps-apps-mariadb-newpass.path" <<'UNIT' || return 1
[Unit]
Description=vps-apps: a new MariaDB password asked for from the server page

[Path]
PathExists=/run/vps-apps-mariadb/inbox/request
Unit=vps-apps-mariadb-newpass.service

[Install]
WantedBy=multi-user.target
UNIT
  mariadb_put_unit "$unit_dir/vps-apps-mariadb-newpass.service" <<'UNIT' || return 1
[Unit]
Description=vps-apps: give the MariaDB account admin a new password and prove it
After=docker.service

[Service]
Type=oneshot
ExecStart=/bin/bash /opt/vps-apps/current/apps/mariadb/newpass.sh
Environment=TMPDIR=/run/vps-apps-mariadb/work
UMask=0077
TimeoutStartSec=10min
UNIT
  mariadb_put_unit "$unit_dir/vps-apps-mariadb-recover.service" <<'UNIT' || return 1
[Unit]
Description=vps-apps: make the MariaDB password files agree with the password in force
After=docker.service

[Service]
Type=oneshot
ExecStart=/bin/bash /opt/vps-apps/current/apps/mariadb/newpass.sh --recover
Environment=TMPDIR=/run/vps-apps-mariadb/work
UMask=0077
TimeoutStartSec=10min

[Install]
WantedBy=multi-user.target
UNIT
  if ! { mariadb_units_settled vps-apps-mariadb-newpass.path vps-apps-mariadb-newpass.service \
    vps-apps-mariadb-recover.service &&
    systemctl is-enabled --quiet vps-apps-mariadb-recover.service 2>/dev/null &&
    systemctl is-enabled --quiet vps-apps-mariadb-newpass.path 2>/dev/null; }; then
    systemctl daemon-reload || return 1
    systemctl enable vps-apps-mariadb-recover.service || return 1
    systemctl enable --now vps-apps-mariadb-newpass.path || return 1
  fi
  mariadb_unit_running vps-apps-mariadb-newpass.path
}

# mariadb_say <message>: one line on stdout, which the unit's journal keeps.
mariadb_say() {
  printf 'mariadb: %s\n' "$*"
}

# mariadb_take_request: the page's request, moved out of the inbox into the root-only work
# directory (a rename, so the page cannot change it afterwards), checked to be what the page writes
# (a regular file of the page user, one link, at most VA_MARIADB_MAX_REQUEST bytes) and deleted,
# whatever it is. Its content is never read: the request carries nothing. 1 when there is none; 2
# when there was one that is not what the page writes. A symlink or a hard link is never followed.
mariadb_take_request() {
  local inbox work req info uid type owner links size
  inbox="$(mariadb_run_dir)/inbox/request"
  work="$(mariadb_run_dir)/work"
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
    [ "$links" != 1 ] || ! [[ "$size" =~ ^[0-9]+$ ]] || [ "$size" -gt "$VA_MARIADB_MAX_REQUEST" ]; then
    return 2
  fi
}

# mariadb_read_pending: the pending password on stdout. 1 without a pending file, 2 with one
# that holds no password of the generated shape. Read with the read builtin.
mariadb_read_pending() {
  local f pw=""
  f="$(mariadb_pending_file)"
  [ -e "$f" ] || [ -L "$f" ] || return 1
  if [ ! -f "$f" ] || [ -L "$f" ]; then
    return 2
  fi
  IFS= read -r pw <"$f" || [ -n "$pw" ] || return 2
  [[ "$pw" =~ ^[0-9a-f]{64}$ ]] || return 2
  printf '%s\n' "$pw"
}

# mariadb_write_pending <password>: the pending file, root 0600, replaced atomically.
mariadb_write_pending() {
  [[ "$1" =~ ^[0-9a-f]{64}$ ]] || return 1
  (
    umask 077
    printf '%s\n' "$1" | write_atomic "$(mariadb_pending_file)" 0600
  )
}

# mariadb_files_agree <password>: the credentials file and the page's copy both hold it.
mariadb_files_agree() {
  local rec copy=""
  rec="$(mariadb_password)" || return 1
  IFS= read -r copy 2>/dev/null <"$(mariadb_page_password_file)" || [ -n "$copy" ] || return 1
  [ "$rec" = "$1" ] && [ "$copy" = "$1" ]
}

# mariadb_socket_check <password>: whether admin opens app with it over the socket inside the
# container: 0 it does, 1 MariaDB refused the password (error 1045), 2 anything else (the
# container does not answer, no client), which says nothing about the password. MYSQL_PWD is
# exported only in the subshell that runs the client and named on its command line without a value.
mariadb_socket_check() {
  local out rc=0
  [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]] || return 2
  out="$(
    # shellcheck disable=SC2030,SC2031 # local to this subshell on purpose: it must not outlive the client
    export MYSQL_PWD="$1"
    app_compose exec -T -e MYSQL_PWD mariadb mariadb --no-defaults --protocol=socket --skip-ssl -u admin --batch --skip-column-names -e 'SELECT 1' app 2>&1
  )" || rc=$?
  if [ "$rc" -eq 0 ] && [ "$(tail -n 1 <<<"$out")" = 1 ]; then
    return 0
  fi
  if mariadb_refused_password "$out"; then
    return 1
  fi
  mariadb_reason "$out" >&2
  return 2
}

# mariadb_tls_refused <password>: a TLS login on the server's address with this password is
# refused by MariaDB for the password itself. A client that never reached MariaDB (refused,
# timed out, a certificate it did not take) proves nothing and does not count. On a failure the
# reason goes to stderr.
mariadb_tls_refused() {
  local out rc=0
  [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]] || return 1
  out="$(
    # shellcheck disable=SC2030,SC2031 # local to this subshell on purpose: it must not outlive the client
    export MYSQL_PWD="$1"
    mariadb_net_client tls -e MYSQL_PWD
  )" || rc=$?
  if [ "$rc" -ne 0 ] && mariadb_refused_password "$out"; then
    return 0
  fi
  if [ "$rc" -eq 0 ]; then
    echo "the old password still opens app over TLS" >&2
  else
    mariadb_reason "$out" >&2
  fi
  return 1
}

# mariadb_with_lock <command...>: the command under the new-password lock (flock on fd 8, open
# only for the call), waiting at most VA_MARIADB_NEWPASS_LOCK_WAIT seconds (300) for a run that
# holds it. 1 when the lock cannot be had.
mariadb_with_lock() {
  local lock rc=0
  lock="$(app_data_dir)/.newpass.lock"
  if ! { [ -d "$(app_data_dir)" ] && : >>"$lock"; } 2>/dev/null; then
    mariadb_say "cannot open the new password's lock"
    return 1
  fi
  (
    if ! flock -w "${VA_MARIADB_NEWPASS_LOCK_WAIT:-300}" 8; then
      mariadb_say "another run still changes or checks the password: this request waits for it"
      exit 1
    fi
    "$@"
  ) 8>>"$lock" || rc=$?
  return "$rc"
}

# The status the page shows when admin's password was changed outside the page (SET PASSWORD or
# ALTER USER from a client): the boot check leaves such a password alone.
VA_MARIADB_CHANGED_OUTSIDE="The password shown here no longer opens the database: it was changed outside this page. Make a new password to get one that works again."

# mariadb_container_state: the MariaDB container's state as compose reports it (running,
# restarting, created, exited, ...), nothing when there is no container. Fails when compose does
# not answer.
mariadb_container_state() {
  local out
  out="$(app_compose ps --all --format '{{.State}}' mariadb 2>/dev/null)" || return 1
  printf '%s\n' "${out%%$'\n'*}"
}

# mariadb_recover_locked [--boot]: the files made to agree with the password that opens app.
#   1. A pending file that holds no generated password is dropped. Without a pending file and
#      before exposure there is nothing to check: app_create_admin owns the password then.
#   2. At boot (--boot), a stack with no MariaDB container, or one stopped on purpose (any
#      state but running, restarting or created: Docker has started every container it restarts
#      by the time docker.service is up), is left alone, and nothing is waited for.
#   3. MariaDB must answer on its socket (mariadb_wait_ready, bounded); else nothing changes.
#   4. Each password is proved over the socket: the pending one first, then the recorded one. The
#      first that opens app is in force. A check that cannot tell (anything but MariaDB's own
#      refusal of the password) stops here and changes nothing.
#   5. Neither opens app:
#      - with a pending file, one of our changes was cut while in flight: admin is given the
#        recorded password over the socket as root, and it is proved;
#      - without one, the customer changed admin's password outside the page. It is theirs to
#        keep: the account and the files are left alone, and the page says so.
#   6. The credentials file and the page's copy are written with the password in force when either
#      differs; then the pending file goes, and the status says how a cut change ended.
mariadb_recover_locked() {
  local pending="" rec="" target="" rc=0 how state
  mariadb_read_pending >/dev/null || rc=$?
  if [ "$rc" -eq 2 ]; then
    mariadb_say "dropped a pending password file that holds no generated password"
    rm -f -- "$(mariadb_pending_file)" || return 1
  elif [ "$rc" -eq 0 ]; then
    pending="$(mariadb_read_pending)" || return 1
  fi
  if [ -z "$pending" ] && [ ! -f "$(app_data_dir)/exposed" ]; then
    return 0
  fi
  if [ "${1:-}" = --boot ]; then
    if ! state="$(mariadb_container_state)"; then
      mariadb_say "cannot read the MariaDB container's state: the password files are left as they are"
      return 1
    fi
    case "$state" in
      running | restarting | created) ;;
      "")
        mariadb_say "there is no MariaDB container: nothing to check"
        return 0
        ;;
      *)
        mariadb_say "MariaDB is stopped (${state//[^a-z]/}): nothing to check until it runs"
        return 0
        ;;
    esac
  fi
  if ! mariadb_wait_ready; then
    mariadb_say "MariaDB is not ready on its socket: the password files are left as they are"
    return 1
  fi
  rec="$(mariadb_password)" || rec=""
  if [ -n "$pending" ]; then
    rc=0
    mariadb_socket_check "$pending" || rc=$?
    case "$rc" in
      0) target="$pending" how="the pending password opens app" ;;
      1) ;;
      *)
        mariadb_say "cannot tell whether the pending password opens app: the password files are left as they are"
        return 1
        ;;
    esac
  fi
  if [ -z "$target" ] && [ -n "$rec" ]; then
    rc=0
    mariadb_socket_check "$rec" || rc=$?
    case "$rc" in
      0) target="$rec" how="the recorded password opens app" ;;
      1) ;;
      *)
        mariadb_say "cannot tell whether the recorded password opens app: the password files are left as they are"
        return 1
        ;;
    esac
  fi
  if [ -z "$target" ] && [ -z "$pending" ]; then
    if [ -z "$rec" ]; then
      mariadb_say "no password is recorded or pending: nothing to check"
      return 1
    fi
    mariadb_say "the recorded password does not open app: admin's password was changed outside the page, and is left as it is"
    mariadb_write_status failed "$VA_MARIADB_CHANGED_OUTSIDE"
    return 0
  fi
  if [ -z "$target" ]; then
    target="${rec:-$pending}"
    mariadb_say "neither the pending nor the recorded password opens app: admin gets the recorded one again"
    if ! mariadb_set_admin_password "$target" >/dev/null || ! mariadb_socket_check "$target"; then
      mariadb_say "admin's password could not be set and proved: the password files are left as they are"
      return 1
    fi
    how="admin has the recorded password again"
  fi
  if ! mariadb_files_agree "$target"; then
    if ! mariadb_write_credentials "$target"; then
      mariadb_say "the credentials file and the page's copy could not be written"
      return 1
    fi
    mariadb_say "$how: the credentials file and the page's copy now hold it"
  fi
  if [ -n "$pending" ]; then
    rm -f -- "$(mariadb_pending_file)" || return 1
    if [ "$target" = "$pending" ]; then
      mariadb_say "an interrupted change was finished: the pending password opens app"
      mariadb_write_status "done" "$VA_MARIADB_NEWPASS_DONE"
    else
      mariadb_say "an interrupted change was dropped: the pending password does not open app"
      mariadb_write_status failed "$VA_MARIADB_NEWPASS_FAILED"
    fi
  elif [ "$(jq -r '.message // ""' "$(mariadb_status_file)" 2>/dev/null)" = "$VA_MARIADB_CHANGED_OUTSIDE" ]; then
    # The recorded password opens app again: the page's warning no longer holds.
    mariadb_write_status none ""
  fi
}

# mariadb_newpass_change: the forward flow, after the check. Sets MARIADB_RESULT, the message
# the page shows.
#   1. The pending file with a new password (openssl rand, made here as root) before anything
#      changes.
#   2. ALTER USER admin over the socket as root (mariadb_set_admin_password).
#   3. The new password proved over TLS on the server's address (mariadb_tls_login), then the
#      old one proved refused there for its password (mariadb_tls_refused).
#   4. The credentials file and the page's copy with the new password; then the pending file goes.
# A new password that is not proved: admin gets the old one back over the socket, and once the old
# one is proved to open app the pending file goes and nothing else changed. When the old one cannot
# be put back, the pending file stays, so the next run or boot settles it (mariadb_recover_locked).
mariadb_newpass_change() {
  local old new err=""
  MARIADB_RESULT="$VA_MARIADB_NEWPASS_FAILED"
  if [ ! -f "$(app_data_dir)/exposed" ]; then
    mariadb_say "MariaDB is not open to the network yet: no new password"
    MARIADB_RESULT="The password was not changed: the server is not ready yet."
    return 1
  fi
  if ! old="$(mariadb_password)"; then
    mariadb_say "no generated password in the credentials file: no new password"
    MARIADB_RESULT="The password was not changed: the current one cannot be read. $VA_MARIADB_NEWPASS_DETAILS"
    return 1
  fi
  if ! new="$(mariadb_new_secret)" || [ "$new" = "$old" ]; then
    mariadb_say "a new password could not be made"
    return 1
  fi
  if ! mariadb_write_pending "$new"; then
    mariadb_say "the pending password could not be written: nothing changed"
    return 1
  fi
  if mariadb_set_admin_password "$new" >/dev/null && err="$(mariadb_tls_login "$new" 2>&1)" &&
    err="$(mariadb_tls_refused "$old" 2>&1)"; then
    if mariadb_write_credentials "$new" && rm -f -- "$(mariadb_pending_file)"; then
      MARIADB_RESULT="$VA_MARIADB_NEWPASS_DONE"
      return 0
    fi
    mariadb_say "the new password is in force, but the credentials file or the page's copy could not be written"
    MARIADB_RESULT="The new password is in force, but this page could not be updated yet. Make a new password again. $VA_MARIADB_NEWPASS_DETAILS"
    return 1
  fi
  mariadb_say "the new password could not be proved${err:+ ($err)}; putting the old one back"
  if mariadb_set_admin_password "$old" >/dev/null && mariadb_socket_check "$old" 2>/dev/null &&
    rm -f -- "$(mariadb_pending_file)"; then
    return 1
  fi
  mariadb_say "the old password could not be put back and proved: the pending file stays for the next run"
  MARIADB_RESULT="The password was not changed, and the old one could not be put back yet. Make a new password again. $VA_MARIADB_NEWPASS_DETAILS"
  return 1
}

# mariadb_newpass_locked: one run of the newpass unit, under the lock. Takes the request
# (mariadb_take_request), settles an earlier cut change (mariadb_recover_locked), changes the
# password (mariadb_newpass_change) and writes the status the page shows.
mariadb_newpass_locked() {
  local rc=0
  mariadb_take_request || rc=$?
  case "$rc" in
    1) return 0 ;;
    2)
      mariadb_say "a request that is not an empty file of the page user was dropped"
      mariadb_write_status failed "The request could not be read. Try again."
      return 1
      ;;
  esac
  mariadb_write_status working "The new password is being set and checked."
  if ! mariadb_recover_locked; then
    mariadb_write_status failed "The password was not changed: the current one could not be checked. Try again in a minute. $VA_MARIADB_NEWPASS_DETAILS"
    return 1
  fi
  # Settling an earlier cut change writes its own outcome: the page shows this change in progress
  # again, so nobody asks for another one from a "done" page meanwhile.
  mariadb_write_status working "The new password is being set and checked."
  mariadb_say "making a new password"
  MARIADB_RESULT=""
  rc=0
  mariadb_newpass_change || rc=$?
  if [ "$rc" -eq 0 ]; then
    mariadb_say "the new password is in force"
    mariadb_write_status "done" "$MARIADB_RESULT"
    return 0
  fi
  mariadb_write_status failed "${MARIADB_RESULT:-$VA_MARIADB_NEWPASS_FAILED}"
  return 1
}

# mariadb_newpass_request: newpass.sh with no argument, the path unit's run.
mariadb_newpass_request() {
  mariadb_with_lock mariadb_newpass_locked
}

# mariadb_newpass_recover: newpass.sh --recover, the check at boot. A status still "working"
# afterwards is a run a reboot cut before it wrote its pending file: it is marked failed.
mariadb_newpass_recover() {
  mariadb_with_lock mariadb_recover_boot
}

mariadb_recover_boot() {
  mariadb_recover_locked --boot || return 1
  mariadb_newpass_interrupted
}

# mariadb_newpass_interrupted: newpass.sh's exit trap, and the end of the check at boot. A run
# that ended while the status said "working" says so, so the page does not wait for ever. A new
# password asked for again settles the change first.
mariadb_newpass_interrupted() {
  local state
  state="$(jq -r '.state // ""' "$(mariadb_status_file)" 2>/dev/null)" || return 0
  if [ "$state" = working ]; then
    mariadb_write_status failed "Setting the new password was interrupted. Make a new password again."
  fi
}

# --- rc status and rc update ----------------------------------------------------------------------

# app_status: rc status's last lines: when the certificate MariaDB serves expires, and a warning
# when that is under 14 days away or past. Caddy renews at a third of a certificate's life left, so
# a certificate this close to its end means the renewal does not happen: most often the server's
# name no longer points here. The days are counted between UTC dates.
app_status() {
  local crt day left when
  crt="$(mariadb_tls_dir)/server.crt"
  if [ ! -f "$crt" ]; then
    echo "TLS certificate: not installed yet"
    return 0
  fi
  if ! day="$(mariadb_cert_expiry)"; then
    echo "TLS certificate: $crt cannot be read"
    return 0
  fi
  if ! openssl x509 -in "$crt" -noout -checkend 0 >/dev/null 2>&1; then
    echo "TLS certificate: expired on $day"
    echo "Warning: MariaDB serves an expired certificate; check that the server's name still points here."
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

# mariadb_image_line <image>: the MariaDB release line ("<major>.<minor>") of an image pinned by
# digest, from MARIADB_VERSION in the image's config, which the official image sets (for example
# 1:12.3.4+maria~ubu2404: an optional epoch, then the version). The image is pulled first when it
# is not on the server. Fails, printing nothing, when the version cannot be read.
mariadb_image_line() {
  local img="$1" version
  [[ "$img" =~ ^[a-z0-9][a-z0-9./_-]*@sha256:[0-9a-f]{64}$ ]] || return 1
  if ! docker image inspect "$img" >/dev/null 2>&1 && ! docker pull -q "$img" >/dev/null 2>&1; then
    return 1
  fi
  version="$(docker image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$img" 2>/dev/null |
    sed -n 's/^MARIADB_VERSION=//p' | head -n 1)"
  [[ "$version" =~ ^([0-9]+:)?([0-9]+)\.([0-9]+)\. ]] || return 1
  printf '%s.%s\n' "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
}

# mariadb_update_refused <why>: rc update's refusal, to the install log and to stderr.
mariadb_update_refused() {
  log "mariadb: rc update: $*"
  echo "rc update: $*" >&2
}

# app_update_env <env-file> <out-file>: rc update's hook. Every image re-resolved from its tag
# (lib/images.sh); the tag itself never changes. MariaDB's tag follows one release line, but a tag
# can be moved: so when its newest digest differs from the image the server runs (MARIADB_IMAGE in
# <env-file>, what compose runs: this hook only ever lets it move within one release line), both
# images' release lines are read (mariadb_image_line), and rc update is refused unless both are
# VA_MARIADB_LINE. A new release line can change the data directory's format and the system tables,
# and MariaDB documents a move between them as an upgrade of its own, with a backup first and
# mariadb-upgrade after; rc update does not do that for the customer. Refused, or when either image
# cannot be read: fails, so rc update writes no .env and restarts nothing; the candidate image,
# pulled by digest to be read, stays on the server unused. <env-file> itself is not written. Says
# what it did on stdout, and why it refused on stderr.
app_update_env() {
  local ref cur new have want
  resolve_env_images "$1" "$2" || return 1
  ref="$(sed -n 's/^MARIADB_IMAGE_REF=//p' "$2" | tail -n 1)"
  cur="$(sed -n 's/^MARIADB_IMAGE=//p' "$1" | tail -n 1)"
  new="$(sed -n 's/^MARIADB_IMAGE=//p' "$2" | tail -n 1)"
  [ "$new" != "$cur" ] || return 0
  if ! have="$(mariadb_image_line "$cur")"; then
    mariadb_update_refused "cannot tell the MariaDB release line of the image this server runs (${cur:-none}): nothing changed, MariaDB keeps the image it runs"
    return 1
  fi
  if ! want="$(mariadb_image_line "$new")"; then
    mariadb_update_refused "cannot tell the MariaDB release line of the newest $ref ($new): nothing changed, MariaDB keeps the image it runs"
    return 1
  fi
  if [ "$have" != "$want" ] || [ "$want" != "$VA_MARIADB_LINE" ]; then
    mariadb_update_refused "the newest $ref is MariaDB $want, and this server runs MariaDB $have: nothing changed, MariaDB keeps the image it runs. rc update stays on MariaDB $VA_MARIADB_LINE: another release line is an upgrade of its own, with a backup (mariadb-dump) first"
    return 1
  fi
  echo "rc update: MariaDB moves to the newest $ref image, still MariaDB $have"
}

# app_update_host: rc update's first hook. What the host keeps for this code: the data directory
# closed to all but root (mariadb_prepare_data_dir), the page's files (mariadb_prepare_page: the
# password check, the page's directories and the server's name it shows, which follows a renamed
# server), and the certificate's and the new password's units, written and enabled only where they
# are missing or differ. The credentials, the page's copy of the password and the account admin are
# never touched.
app_update_host() {
  mariadb_prepare_data_dir || return 1
  mariadb_prepare_page || return 1
  mariadb_install_cert_units || return 1
  mariadb_install_newpass_units
}

# mariadb_tls_answers <password>: MariaDB answers admin over TLS on the server's address with the
# certificate verified for VA_HOST: it lets the password in, or refuses that password itself, with
# MariaDB's own error 1045, which the client only gets once it verified the certificate and the TLS
# session is up (MariaDB refuses a connection without TLS before it checks a password, with another
# error). Anything else fails, with the reason on stderr: a certificate that does not verify or does
# not match the name, a server without TLS, one that does not answer. One client run.
mariadb_tls_answers() {
  local out rc=0
  [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]] || return 1
  out="$(
    # shellcheck disable=SC2030,SC2031 # local to this subshell on purpose: it must not outlive the client
    export MYSQL_PWD="$1"
    mariadb_net_client tls -e MYSQL_PWD
  )" || rc=$?
  if [ "$rc" -eq 0 ] && [ "$(tail -n 1 <<<"$out")" = 1 ]; then
    return 0
  fi
  if [ "$rc" -ne 0 ] && mariadb_refused_password "$out"; then
    return 0
  fi
  mariadb_reason "$out" >&2
  return 1
}

# mariadb_tls_try <password>: mariadb_tls_answers for page_retry, its reason kept in
# VA_MARIADB_TLS_ERR instead of printed on every try.
mariadb_tls_try() {
  local err
  err="$(mariadb_tls_answers "$1" 2>&1 >/dev/null)" && return 0
  VA_MARIADB_TLS_ERR="$err"
  return 1
}

# app_update_check: rc update's last hook: what app_ready_check proves, each part retried while the
# proxy reads the new labels and MariaDB starts again (page_retry).
#   1. The server page's login over HTTPS (page_login_enforced_https). When it cannot be proven, the
#      page is stopped, so it stays closed, and rc update fails.
#   2. MariaDB over TLS on the server's address with the recorded password (mariadb_tls_answers). A
#      customer may have changed admin's password outside the page (the page says so, and the
#      password is theirs to keep), so MariaDB refusing the recorded one over verified TLS passes
#      too. Otherwise rc update fails; MariaDB is left running, since with require_secure_transport
#      it serves nothing without TLS.
app_update_check() {
  local pw err
  if ! page_retry page_login_enforced_https "$VA_MARIADB_PAGE_PREFIX"; then
    log "mariadb: the server page's login cannot be proven after rc update, the page is stopped"
    app_compose stop page || true
    return 1
  fi
  if ! pw="$(mariadb_password)"; then
    log "mariadb: no generated admin password in the credentials file to check MariaDB with after rc update"
    return 1
  fi
  VA_MARIADB_TLS_ERR=""
  page_retry mariadb_tls_try "$pw" && return 0
  err="$VA_MARIADB_TLS_ERR"
  log "mariadb: MariaDB does not answer over TLS on $VA_HOST:$VA_MARIADB_PORT after rc update${err:+ ($err)}"
  return 1
}

# app_restart_check: rc restart's check, one try (rc restart retries it until its wait ends):
# app_update_check's two proofs, without closing anything. The server page's login over HTTPS, and
# MariaDB answering admin over verified TLS (mariadb_tls_answers), so a password the customer set
# outside the page does not make rc restart wait in vain, as app_ready_check would.
app_restart_check() {
  local pw
  page_login_enforced_https "$VA_MARIADB_PAGE_PREFIX" || return 1
  pw="$(mariadb_password)" || return 1
  mariadb_tls_answers "$pw"
}
