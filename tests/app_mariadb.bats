#!/usr/bin/env bats
# The mariadb app: MariaDB, TLS only on port 3306, and the server page beside it
# (apps/mariadb/page.py, on the shared login of apps/_page-common). It follows the postgresql app,
# and so does this file: tests/app_postgresql.bats, test for test, where MariaDB works the same.
load test_helper
load page_helper

setup() {
  root_shadow '!'
  ROOT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  APP_DIR="$ROOT_DIR/apps/mariadb"
  # shellcheck source=../lib/common.sh
  . "$ROOT_DIR/lib/common.sh"
  # shellcheck source=../lib/compose.sh
  . "$ROOT_DIR/lib/compose.sh"
  # shellcheck source=../lib/images.sh
  . "$ROOT_DIR/lib/images.sh"
  # shellcheck source=../base/50-firewall.sh
  . "$ROOT_DIR/base/50-firewall.sh"
  # shellcheck source=../base/60-proxy.sh
  . "$ROOT_DIR/base/60-proxy.sh"
  # shellcheck source=../apps/mariadb/app.sh
  . "$APP_DIR/app.sh"
  VA_HOST=db.example.com
  # The server's address, from the documentation range.
  VA_IP=203.0.113.10
  export VA_HOST VA_IP
  DATA="$(p /opt/vps-apps-data/mariadb)"
  CRED="$(p /root/vps-apps-credentials.txt)"
  INSTALL_LOG="$(p /var/log/vps-apps-install.log)"
  # The uid of the user mysql in the image, as the one-off container answers it.
  IMAGE_DB_UID=999
  mem_total 4194304
  PWF="$BATS_TEST_TMPDIR/password"
  KEY32='Kq7!x#Order-Pass_for:MariaDB=2026'
  printf '%s' "$KEY32" >"$PWF"
  export VA_MARIADB_WAIT=2 VA_MARIADB_INTERVAL=0
  fake_host
  fake_image_id
  fake_mariadb
  fake_caddy
  fake_net
  # The password check's ping (page.sh), logged in order with the docker calls; DB/auth_down makes
  # it fail.
  page_auth_answers() {
    printf 'auth-ping\n' >>"$STUB_TMP/docker.log"
    [ ! -e "$DB/auth_down" ]
  }
}

# mem_total <kB>: the host's MemTotal, as app_prepare reads it from /proc/meminfo.
mem_total() {
  mkdir -p "$(p /proc)"
  printf 'MemTotal:       %s kB\nMemFree:          100000 kB\n' "$1" >"$(p /proc/meminfo)"
}

# fake_host: users and ownership as functions, since the tests do not run as root (every user gets
# the test's own uid and gid). chown only records its arguments.
fake_host() {
  USERS="$BATS_TEST_TMPDIR/users"
  mkdir -p "$USERS"
  ME_UID="$(command id -u)"
  ME_GID="$(command id -g)"
  useradd() {
    printf 'useradd %s\n' "$*" >>"$STUB_TMP/calls.log"
    : >"$USERS/${*: -1}"
  }
  chown() { printf 'chown %s\n' "$*" >>"$STUB_TMP/calls.log"; }
  id() {
    if [ "$#" -eq 2 ] && { [ "$1" = -u ] || [ "$1" = -g ]; }; then
      [ -e "$USERS/$2" ] || return 1
      if [ "$1" = -u ]; then echo "$ME_UID"; else echo "$ME_GID"; fi
      return 0
    fi
    command id "$@"
  }
}

# fake_image_id: "docker run ... --entrypoint id <image> -u mysql" answers IMAGE_DB_UID (fails
# when STUB_TMP/id_fail exists); every other docker call goes to the stub.
fake_image_id() {
  docker() {
    if [ "${1:-}" = run ]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      [ ! -e "$STUB_TMP/id_fail" ] || return 1
      case " $* " in
        *" --entrypoint id "*" -u mysql ") printf '%s\n' "$IMAGE_DB_UID" ;;
      esac
      return 0
    fi
    command docker "$@"
  }
}

# The client's command lines inside MariaDB's container, as app.sh runs them.
# The root client never prints a failed statement, which its batch mode does by default
# (print-query-on-error, checked on 12.3.4): the statement that sets a password holds it.
# Every client call over the socket carries --skip-ssl: without it the client asks for TLS on the
# socket too, and once the certificate has expired every call fails with ERROR 2026 (checked on
# 12.3.4), the readiness check, root's sessions and rc mariadb included. The fake below answers only
# the calls that skip it, as a server with an expired certificate would.
ROOT_CLIENT="mariadb --no-defaults --protocol=socket --skip-ssl -u root --batch --skip-column-names --skip-print-query-on-error"
ADMIN_LOGIN="exec -T -e MYSQL_PWD mariadb mariadb --no-defaults --protocol=socket --skip-ssl -u admin --batch --skip-column-names -e SELECT 1 app"
READY_CHECK="exec -T mariadb sh -c mariadb-admin --no-defaults --protocol=socket --skip-ssl ping"

# fake_mariadb: "docker compose ... exec" answers as the running MariaDB would, on top of
# fake_image_id's docker. The fake's state, in DB: sql (every root session: a "--- <how>" line, root
# for a session over unix_socket, secure for the one that reads the superuser password, then the
# SQL it read on stdin), admin_pw (the admin password the last ALTER USER set, empty without one),
# login_pw (the MYSQL_PWD of every admin login, one per line), not_ready (the number of readiness
# checks that fail first). Failure injection: DB/sql_fail fails every root session, DB/pw_sql_fail
# only a session that holds IDENTIFIED BY (it changes nothing), DB/secure_fail only the session that
# moves root to unix_socket, DB/login_fail every admin login with an error that is not about the
# password. A login with a wrong password fails with MariaDB's own line for it. A root session that
# reads mysql.global_priv prints DB/root_rows, the root accounts as user@host=plugin, or
# root@localhost=unix_socket without that file; it fails when DB/root_rows_fail exists.
fake_mariadb() {
  DB="$BATS_TEST_TMPDIR/db"
  mkdir -p "$DB"
  : >"$DB/sql"
  : >"$DB/admin_pw"
  : >"$DB/login_pw"
  eval "fake_image_id_$(declare -f docker)"
  docker() {
    if [ "${1:-}" != compose ] || [[ " $* " != *" exec "* ]]; then
      fake_image_id_docker "$@"
      return
    fi
    printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
    local n pw
    case " $* " in
      *" $READY_CHECK "*)
        n="$(cat "$DB/not_ready" 2>/dev/null || echo 0)"
        if [ "$n" -gt 0 ]; then
          echo "$((n - 1))" >"$DB/not_ready"
          return 1
        fi
        ;;
      *" exec -T mariadb sh -c MYSQL_PWD="*" exec $ROOT_CLIENT ")
        printf -- '--- secure\n' >>"$DB/sql"
        cat >"$DB/stdin"
        cat "$DB/stdin" >>"$DB/sql"
        [ ! -e "$DB/sql_fail" ] || return 1
        [ ! -e "$DB/secure_fail" ] || return 1
        ;;
      *" exec -T mariadb $ROOT_CLIENT ")
        printf -- '--- root\n' >>"$DB/sql"
        cat >"$DB/stdin"
        cat "$DB/stdin" >>"$DB/sql"
        [ ! -e "$DB/sql_fail" ] || return 1
        if [ -e "$DB/pw_sql_fail" ] && grep -qF 'IDENTIFIED BY' "$DB/stdin"; then
          echo "ERROR 1396 (HY000) at line 4: Operation ALTER USER failed for 'admin'@'%'" >&2
          return 1
        fi
        pw="$(sed -n "s/^ALTER USER 'admin'@'%' IDENTIFIED BY '\([0-9a-f]*\)';\$/\1/p" "$DB/stdin")"
        [ -z "$pw" ] || printf '%s' "$pw" >"$DB/admin_pw"
        if grep -qF 'FROM mysql.global_priv' "$DB/stdin"; then
          if [ -e "$DB/root_rows_fail" ]; then
            echo 'ERROR 2013 (HY000): Lost connection to server during query' >&2
            return 1
          fi
          if [ -e "$DB/root_rows" ]; then cat "$DB/root_rows"; else echo 'root@localhost=unix_socket'; fi
        fi
        ;;
      *" $ADMIN_LOGIN ")
        printf '%s\n' "${MYSQL_PWD:-}" >>"$DB/login_pw"
        if [ -e "$DB/login_fail" ]; then
          echo "ERROR 2002 (HY000): Can't connect to local server through socket '/run/mysqld/mysqld.sock' (2)" >&2
          return 1
        fi
        if [ -z "${MYSQL_PWD:-}" ] || [ "$MYSQL_PWD" != "$(cat "$DB/admin_pw")" ]; then
          echo "ERROR 1045 (28000): Access denied for user 'admin'@'localhost' (using password: YES)" >&2
          return 1
        fi
        echo 1
        ;;
      *) return 99 ;;
    esac
  }
}

# session_with <text>: the root session (its "--- <how>" line and its SQL) that holds the text.
session_with() {
  awk -v t="$1" '/^--- / { if (hit) exit; buf = "" } { buf = buf $0 "\n" } index($0, t) { hit = 1 }
    END { if (hit) printf "%s", buf }' "$DB/sql"
}

# fake_caddy: "docker volume inspect --format {{.Mountpoint}} vps-apps-proxy_caddy_data" answers
# CADDY, a directory that stands for the proxy's Caddy data volume (fails when STUB_TMP/no_caddy
# exists). "docker compose ... ps --status running --quiet mariadb" answers the container's state:
# a container id while it runs, nothing once DB/stopped exists, a failure when DB/ps_fail exists.
# Every other docker call goes to fake_mariadb's docker.
fake_caddy() {
  CADDY="$BATS_TEST_TMPDIR/caddy-data"
  mkdir -p "$CADDY"
  eval "fake_mariadb_$(declare -f docker)"
  docker() {
    if [ "$*" = "volume inspect --format {{.Mountpoint}} vps-apps-proxy_caddy_data" ]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      [ ! -e "$STUB_TMP/no_caddy" ] || return 1
      printf '%s\n' "$CADDY"
      return 0
    fi
    if [ "${1:-}" = compose ] && [[ " $* " == *" ps --status running --quiet mariadb " ]]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      [ ! -e "$DB/ps_fail" ] || return 1
      [ -e "$DB/stopped" ] || echo 0123456789ab
      return 0
    fi
    # The container's state: DB/container_state when it exists, else none while fake_net's stack
    # is down, running otherwise.
    if [ "${1:-}" = compose ] && [[ " $* " == *" ps --all --format {{.State}} mariadb " ]]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      [ ! -e "$DB/ps_fail" ] || return 1
      if [ -e "$DB/container_state" ]; then
        cat "$DB/container_state"
      elif [ "$(cat "$NET/mariadb" 2>/dev/null)" != down ]; then
        echo running
      fi
      return 0
    fi
    fake_mariadb_docker "$@"
  }
}

# fake_net: on top of fake_caddy's docker, the stack's state as the compose calls leave it, and the
# answers a client gets on the server's address:
#   - NET/mariadb and NET/page hold setup, expose or down: "up -d" with the setup or the expose
#     file sets every service it names (all of them when it names none), "down" sets both down. A
#     compose call that is exactly the line in NET/up_fail fails and changes nothing;
#   - "exec -T page python3 ..." (page_login_enforced_inside) answers the page's closed answers:
#     the 303 to the login and the login form; NET/page_open makes it show a page without a session;
#   - "run ... --entrypoint mariadb ..." is a client on the host network. MariaDB answers on 3306
#     only while it runs with the expose file: a TLS login (--ssl-verify-server-cert) gets in when
#     tls/ holds the pair and MYSQL_PWD is admin's password, and gets MariaDB's refusal of the
#     password (1045) otherwise; a plain one (--skip-ssl) gets the transport refusal (3159) before
#     any password. Without tls/server.crt a TLS login gets the client's "server does not support
#     it" error, before any password; NET/tls_badcert makes it get the client's line in that file (a
#     certificate that does not verify or does not match the name), before any password too.
#     NET/tls_fail refuses the password of every TLS login; NET/tls_any lets any password in over
#     TLS; NET/tls_down answers every TLS login as a server that does not answer; NET/plain_in lets a
#     plain one in; NET/plain_nopw lets a plain one reach the password stage. Every run's MYSQL_PWD
#     is appended to NET/run_pw.
fake_net() {
  NET="$BATS_TEST_TMPDIR/net"
  mkdir -p "$NET"
  echo down >"$NET/mariadb"
  echo down >"$NET/page"
  eval "fake_caddy_$(declare -f docker)"
  docker() {
    local mode svc rest denied all="$*"
    if [ "${1:-}" = compose ] && [[ " $* " == *" up -d"* || " $* " == *" down "* ]]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      if [ -s "$NET/up_fail" ] && [ "$*" = "$(cat "$NET/up_fail")" ]; then
        return 1
      fi
      if [[ " $* " == *" down "* ]]; then
        echo down >"$NET/mariadb"
        echo down >"$NET/page"
        return 0
      fi
      mode=setup
      [[ "$*" != *compose.expose.yml* ]] || mode=expose
      rest="${all##* up -d}"
      if [ -z "${rest// /}" ]; then
        rest="mariadb page"
      fi
      for svc in $rest; do
        echo "$mode" >"$NET/$svc"
      done
      return 0
    fi
    if [ "${1:-}" = compose ] && [[ " $* " == *" exec -T page python3 "* ]]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      if [ -e "$NET/page_open" ]; then
        printf 'HTTP/1.1 200 x\nLocation: \n\n<p>admin</p>'
      else
        printf 'HTTP/1.1 303 x\nLocation: /_server/login\n\n<form method="post" action="/_server/login"><input name="password" type="password"></form>'
      fi
      return 0
    fi
    if [ "${1:-}" = run ] && [[ " $* " == *" --entrypoint mariadb "* ]]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      printf '%s\n' "${MYSQL_PWD:-}" >>"$NET/run_pw"
      denied="ERROR 1045 (28000): Access denied for user 'admin'@'$VA_IP' (using password: YES)"
      if [ "$(cat "$NET/mariadb")" != expose ]; then
        echo "ERROR 2002 (HY000): Can't connect to server on '$VA_HOST' (115)" >&2
        return 1
      fi
      case " $* " in
        *" --ssl-verify-server-cert --ssl-ca=/etc/vps-apps/ca.crt "*)
          if [ -e "$NET/tls_down" ]; then
            echo "ERROR 2002 (HY000): Can't connect to server on '$VA_HOST' (110)" >&2
            return 1
          fi
          if [ ! -f "$DATA/tls/server.crt" ]; then
            echo "ERROR 2026 (HY000): TLS/SSL error: SSL is required, but the server does not support it" >&2
            return 1
          fi
          if [ -s "$NET/tls_badcert" ]; then
            cat "$NET/tls_badcert" >&2
            return 1
          fi
          if [ -e "$NET/tls_any" ]; then
            echo 1
            return 0
          fi
          if [ -e "$NET/tls_fail" ] || [ -z "${MYSQL_PWD:-}" ] ||
            [ "$MYSQL_PWD" != "$(cat "$DB/admin_pw")" ]; then
            echo "$denied" >&2
            return 1
          fi
          echo 1
          ;;
        *" --skip-ssl "*)
          if [ -e "$NET/plain_in" ]; then
            echo 1
            return 0
          fi
          if [ -e "$NET/plain_nopw" ]; then
            echo "ERROR 1045 (28000): Access denied for user 'admin'@'$VA_IP' (using password: NO)" >&2
            return 1
          fi
          echo "ERROR 3159 (08004): Connections using insecure transport are prohibited while --require_secure_transport=ON." >&2
          return 1
          ;;
        *) return 99 ;;
      esac
      return 0
    fi
    fake_caddy_docker "$@"
  }
}

# fixture_ca [<name>]: a test certificate authority in BATS_TEST_TMPDIR/ca-<name> (fixture by
# default), made once: a root and an intermediate it signs, as a public CA has. The fixture CA's
# root is the host's CA bundle (mariadb_ca_bundle), the system trust store the certificate sync
# verifies against; another name's root is in no bundle. Prints the directory.
fixture_ca() {
  local d="$BATS_TEST_TMPDIR/ca-${1:-fixture}"
  if [ ! -f "$d/int.crt" ]; then
    mkdir -p "$d"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$d/root.key" \
      -out "$d/root.crt" -subj "/CN=Test Root ${1:-fixture}" -days 3650 2>/dev/null || return 1
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$d/int.key" \
      -out "$d/int.csr" -subj "/CN=Test Intermediate ${1:-fixture}" 2>/dev/null || return 1
    printf 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n' >"$d/int.ext"
    openssl x509 -req -in "$d/int.csr" -CA "$d/root.crt" -CAkey "$d/root.key" \
      -set_serial "0x$(openssl rand -hex 8)" -days 3650 -extfile "$d/int.ext" -out "$d/int.crt" 2>/dev/null || return 1
    if [ -z "${1:-}" ]; then
      mkdir -p "$(dirname "$(mariadb_ca_bundle)")"
      cp "$d/root.crt" "$(mariadb_ca_bundle)"
    fi
  fi
  printf '%s\n' "$d"
}

# make_pair <dir> <base> <days> [<san>] [<ca>]: <dir>/<base>.crt and <dir>/<base>.key, an ECDSA
# P-256 certificate valid for <days> days, its subject and its one SAN DNS name <san> (the base by
# default), issued by fixture_ca's intermediate (of <ca>'s, when given). The .crt holds the
# certificate, then the intermediate, as Caddy stores the chain a CA sends.
make_pair() {
  local san="${4:-$2}" ca
  ca="$(fixture_ca "${5:-}")" || return 1
  mkdir -p "$1"
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$1/$2.key" \
    -out "$BATS_TEST_TMPDIR/leaf.csr" -subj "/CN=$san" 2>/dev/null || return 1
  printf 'subjectAltName=DNS:%s\nbasicConstraints=CA:FALSE\n' "$san" >"$BATS_TEST_TMPDIR/leaf.ext"
  openssl x509 -req -in "$BATS_TEST_TMPDIR/leaf.csr" -CA "$ca/int.crt" -CAkey "$ca/int.key" \
    -set_serial "0x$(openssl rand -hex 8)" -days "$3" -extfile "$BATS_TEST_TMPDIR/leaf.ext" \
    -out "$BATS_TEST_TMPDIR/leaf.crt" 2>/dev/null || return 1
  cat "$BATS_TEST_TMPDIR/leaf.crt" "$ca/int.crt" >"$1/$2.crt"
}

# self_signed_pair <dir> <base> <days>: a pair for <base> that signs itself, which no CA issued.
self_signed_pair() {
  mkdir -p "$1"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$1/$2.key" \
    -out "$1/$2.crt" -subj "/CN=$2" -addext "subjectAltName=DNS:$2" -days "$3" 2>/dev/null
}

# caddy_pair <issuer> <host> <days> [<san>]: a pair where Caddy keeps it:
# <volume>/caddy/certificates/<issuer>/<host>/<host>.crt and .key.
caddy_pair() {
  make_pair "$CADDY/caddy/certificates/$1/$2" "$2" "$3" "${4:-}"
}

# caddy_crt <issuer> [<host>]: the path of the certificate Caddy keeps for the host (VA_HOST).
caddy_crt() {
  local h="${2:-$VA_HOST}"
  printf '%s/caddy/certificates/%s/%s/%s.crt' "$CADDY" "$1" "$h" "$h"
}

# expired_pair <dir> <base>: a self-signed pair for <base> that expired in 2020. openssl ca takes
# explicit dates (req -x509 takes no past end date on OpenSSL 3.0, Ubuntu 24.04's).
expired_pair() {
  local ca="$BATS_TEST_TMPDIR/ca"
  mkdir -p "$ca" "$1"
  : >"$ca/index.txt"
  echo 01 >"$ca/serial"
  cat >"$ca/ca.cnf" <<CNF
[ca]
default_ca = d
[d]
database = $ca/index.txt
serial = $ca/serial
new_certs_dir = $ca
default_md = sha256
policy = p
copy_extensions = copy
[p]
commonName = supplied
CNF
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$1/$2.key" -out "$ca/csr" \
    -subj "/CN=$2" -addext "subjectAltName=DNS:$2" 2>/dev/null
  openssl ca -batch -config "$ca/ca.cnf" -selfsign -keyfile "$1/$2.key" -in "$ca/csr" -out "$1/$2.crt" \
    -startdate 20200101000000Z -enddate 20200201000000Z -notext 2>/dev/null
}

# end_date <crt>: the certificate's notAfter as YYYY-MM-DD (UTC).
end_date() {
  date -u -d "$(openssl x509 -in "$1" -noout -enddate | cut -d= -f2)" +%F
}

# log_mv: every mv, logged into calls.log, then run.
log_mv() {
  mv() {
    printf 'mv %s\n' "$*" >>"$STUB_TMP/calls.log"
    command mv "$@"
  }
}

# tls_state: the TLS directory's entries with their inode, size and mode, to tell a write.
tls_state() {
  local f
  for f in "$DATA/tls"/.[!.]* "$DATA/tls"/*; do
    [ ! -e "$f" ] || stat -c '%n %i %s %a %Y' "$f"
  done
}

# reloads: the number of FLUSH SSL statements MariaDB got.
reloads() {
  grep -c 'FLUSH SSL' "$DB/sql" || true
}

# digest_of <ref>: the digest the docker stub answers for a tag.
digest_of() {
  printf '%s' "$1" | sha256sum | cut -d' ' -f1
}

# config_env [<site addresses>]: the app's .env from env.tmpl, with the values app_prepare puts in
# it (pinned images, the page's user, the memory settings), so compose can render the files.
config_env() {
  local addrs="${1:-$VA_HOST}"
  mkdir -p "$DATA"
  sed -e "s|@MARIADB_IMAGE@|mariadb@sha256:$(digest_of "$VA_MARIADB_IMAGE_REF")|" \
    -e "s|@MARIADB_IMAGE_REF@|$VA_MARIADB_IMAGE_REF|" \
    -e "s|@PAGE_IMAGE@|python@sha256:$(digest_of python:3.14-alpine)|" \
    -e 's|@PAGE_IMAGE_REF@|python:3.14-alpine|' \
    -e "s|@PAGE_UID@|$ME_UID|" -e "s|@PAGE_GID@|$ME_GID|" -e "s|@MARIADB_UID@|$IMAGE_DB_UID|" \
    -e 's|@MARIADB_BUFFER_POOL@|2048M|' \
    -e "s|@VA_SITE_ADDRS@|$addrs|" "$APP_DIR/env.tmpl" >"$DATA/.env"
}

# native_path <path>: the path as the real docker reads it: a Windows path for a Windows docker
# driven from WSL, the path itself everywhere else (CI, a Linux docker in WSL).
native_path() {
  local d
  d="$(real_docker)"
  if command -v wslpath >/dev/null && { [[ "$d" == *.exe ]] || [[ "$d" == /mnt/* ]]; }; then
    wslpath -w "$1"
  else
    echo "$1"
  fi
}

# merged_config <compose files...>: what the real docker compose makes of the files with the .env.
merged_config() {
  local docker f
  local -a args=()
  docker="$(real_docker)" || { echo "merged_config needs a real docker: start the test with need_real_docker" >&2; return 1; }
  for f in "$@"; do args+=(-f "$(native_path "$APP_DIR/$f")"); done
  "$docker" compose "${args[@]}" --env-file "$(native_path "$DATA/.env")" config --format json
}

# setting <config> <--option[=value]>: MariaDB's command line holds exactly this word once.
setting() {
  jq -e --arg kv "$2" '[.services.mariadb.command[1:][] | select(. == $kv)] | length == 1' <<<"$1" >/dev/null
}

# setting_named <config> <--option>: the number of words that set the option, whatever the value.
setting_named() {
  jq -r --arg k "$2" '[.services.mariadb.command[1:][] | select(. == $k or startswith($k + "="))] | length' <<<"$1"
}

@test "the slug's paths: the data directory and the compose project" {
  [ "$(app_data_dir)" = "$(p /opt/vps-apps-data/mariadb)" ]
  grep -qx 'name: vps-apps-mariadb' "$APP_DIR/compose.yml"
}

@test "the compose files are the base and setup ones, then the base and expose ones once the marker exists" {
  mkdir -p "$DATA"
  run app_compose_files
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[0]}" = "$APP_DIR/compose.yml" ]
  [ "${lines[1]}" = "$APP_DIR/compose.setup.yml" ]
  : >"$DATA/exposed"
  run app_compose_files
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[0]}" = "$APP_DIR/compose.yml" ]
  [ "${lines[1]}" = "$APP_DIR/compose.expose.yml" ]
}

@test "app_compose runs docker compose with the app's files and its .env" {
  config_env
  app_compose ps
  grep -qxF "compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.setup.yml --env-file $DATA/.env ps" "$STUB_TMP/docker.log"
}

@test "the image is the official MariaDB image, on the tag of the 12.3 release line, never latest" {
  [ "$VA_MARIADB_IMAGE_REF" = "mariadb:12.3" ]
  [ "$VA_MARIADB_LINE" = "12.3" ]
  [ "${VA_MARIADB_IMAGE_REF#mariadb:}" = "$VA_MARIADB_LINE" ]
  grep -qF "image: \${MARIADB_IMAGE:-$VA_MARIADB_IMAGE_REF}" "$APP_DIR/compose.yml"
  grep -qF 'image: ${PAGE_IMAGE:-python:3.14-alpine}' "$APP_DIR/compose.yml"
  refute_grep -qiE 'latest|beta|rc[0-9]|nightly|rolling' "$APP_DIR"/compose*.yml
}

@test "the .env template carries the image pairs, the page's user, MariaDB's uid, the site names and the buffer pool size, and nothing else" {
  run sed -n 's/=.*//p' "$APP_DIR/env.tmpl"
  [ "$output" = "$(printf '%s\n' MARIADB_IMAGE MARIADB_IMAGE_REF PAGE_IMAGE PAGE_IMAGE_REF PAGE_UID PAGE_GID \
    MARIADB_UID VA_SITE_ADDRS MARIADB_BUFFER_POOL)" ]
  grep -qxF 'VA_SITE_ADDRS="@VA_SITE_ADDRS@"' "$APP_DIR/env.tmpl"
  grep -qxF 'MARIADB_IMAGE=@MARIADB_IMAGE@' "$APP_DIR/env.tmpl"
  grep -qxF 'MARIADB_IMAGE_REF=@MARIADB_IMAGE_REF@' "$APP_DIR/env.tmpl"
}

@test "before exposure no compose file in use names the proxy, its network or a port, read as text" {
  refute_grep -qi 'caddy' "$APP_DIR/compose.yml" "$APP_DIR/compose.setup.yml"
  refute_grep -qE '^\s+- web$|external: true' "$APP_DIR/compose.yml" "$APP_DIR/compose.setup.yml"
  refute_grep -qE '^\s+ports:' "$APP_DIR/compose.yml" "$APP_DIR/compose.setup.yml"
}

@test "before exposure MariaDB publishes nothing and opens no TCP port" {
  need_real_docker
  config_env
  cfg="$(merged_config compose.yml compose.setup.yml)"
  [ "$(jq -r '[.services[] | .ports // [] | length] | add' <<<"$cfg")" = 0 ]
  # skip-networking: no TCP port at all, only the socket inside the container.
  setting "$cfg" --skip-networking
  [ "$(setting_named "$cfg" --require-secure-transport)" = 0 ]
  [ "$(setting_named "$cfg" --ssl-cert)" = 0 ]
  [ "$(setting_named "$cfg" --ssl-key)" = 0 ]
  [ "$(setting_named "$cfg" --bind-address)" = 0 ]
  [ "$(setting_named "$cfg" --port)" = 0 ]
  setting "$cfg" --innodb-buffer-pool-size=2048M
  setting "$cfg" --local-infile=0
  [ "$(jq -r '.services.mariadb.command | length' <<<"$cfg")" = 4 ]
  [ "$(jq -r '.services.mariadb.command[0]' <<<"$cfg")" = mariadbd ]
  [ "$(jq -r '.services.mariadb.networks | keys | join(",")' <<<"$cfg")" = default ]
  [ "$(jq -r '.services.mariadb.labels // {} | length' <<<"$cfg")" = 0 ]
  # The server page is not on the proxy network, and carries no label.
  [ "$(jq -r '.services.page.networks // {} | keys | map(select(. == "web")) | length' <<<"$cfg")" = 0 ]
  [ "$(jq -r '.services.page.labels // {} | length' <<<"$cfg")" = 0 ]
  [ "$(jq -r '.networks.web // empty' <<<"$cfg")" = "" ]
}

@test "after exposure the expose file publishes 3306 and gives MariaDB no caddy label, read as text" {
  refute_grep -qi 'caddy' <(sed -n '/^  mariadb:/,/^  page:/p' "$APP_DIR/compose.expose.yml")
  grep -qF -- '- "3306:3306"' "$APP_DIR/compose.expose.yml"
}

@test "after exposure TLS 1.2 takes only forward-secret AEAD ciphers, read as text" {
  grep -qxF -- '      - --ssl-cipher=ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305' \
    "$APP_DIR/compose.expose.yml"
}

@test "MariaDB reads no client file with LOAD DATA LOCAL, and looks up no client's name, read as text" {
  # local_infile off: MariaDB refuses LOAD DATA LOCAL, so a statement, an app's injected one
  # included, cannot pull a file from the machine of the client that runs it. skip_name_resolve: an
  # account's host is matched by address alone, and a slow or hostile reverse DNS never holds up a
  # login. Setup has no TCP clients to look up, so only the expose file names it.
  grep -qxF -- '      - --local-infile=0' "$APP_DIR/compose.setup.yml"
  grep -qxF -- '      - --local-infile=0' "$APP_DIR/compose.expose.yml"
  grep -qxF -- '      - --skip-name-resolve=ON' "$APP_DIR/compose.expose.yml"
}

@test "the page depends on no service: starting it alone never starts or recreates MariaDB" {
  refute_grep -q 'depends_on' "$APP_DIR/compose.yml" "$APP_DIR/compose.setup.yml" "$APP_DIR/compose.expose.yml"
}

@test "after exposure MariaDB publishes 3306 on every address, TLS only" {
  need_real_docker
  config_env
  cfg="$(merged_config compose.yml compose.expose.yml)"
  [ "$(jq -r '.services.mariadb.ports | length' <<<"$cfg")" = 1 ]
  [ "$(jq -r '.services.mariadb.ports[0] | "\(.host_ip // ""):\(.published):\(.target):\(.protocol)"' <<<"$cfg")" = ":3306:3306:tcp" ]
  setting "$cfg" --require-secure-transport=ON
  [ "$(setting_named "$cfg" --require-secure-transport)" = 1 ]
  setting "$cfg" --ssl-cert=/etc/vps-apps/tls/server.crt
  setting "$cfg" --ssl-key=/etc/vps-apps/tls/server.key
  setting "$cfg" --tls-version=TLSv1.2,TLSv1.3
  setting "$cfg" --ssl-cipher=ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305
  setting "$cfg" --innodb-buffer-pool-size=2048M
  # Nothing turns TLS or the networking check off again.
  [ "$(setting_named "$cfg" --skip-ssl)" = 0 ]
  [ "$(setting_named "$cfg" --skip-networking)" = 0 ]
  [ "$(setting_named "$cfg" --ssl)" = 0 ]
  setting "$cfg" --local-infile=0
  setting "$cfg" --skip-name-resolve=ON
  [ "$(setting_named "$cfg" --local-infile)" = 1 ]
  [ "$(setting_named "$cfg" --skip-name-resolve)" = 1 ]
  [ "$(jq -r '.services.mariadb.command | length' <<<"$cfg")" = 9 ]
  [ "$(jq -r '.services.mariadb.command[0]' <<<"$cfg")" = mariadbd ]
  # MariaDB is never on the proxy network and carries no caddy label; only the page publishes
  # nothing and joins web.
  [ "$(jq -r '.services.mariadb.networks | keys | join(",")' <<<"$cfg")" = default ]
  [ "$(jq -r '.services.mariadb.labels // {} | length' <<<"$cfg")" = 0 ]
  [ "$(jq -r '.services.page.ports // [] | length' <<<"$cfg")" = 0 ]
}

@test "MariaDB is never published without TLS: only the expose file publishes, always with require_secure_transport, its certificate and key" {
  need_real_docker
  config_env
  published=""
  for files in "compose.yml" "compose.yml compose.setup.yml" "compose.yml compose.expose.yml"; do
    # shellcheck disable=SC2086 # the file names, one word each
    cfg="$(merged_config $files)"
    [ "$(jq -r '[.services[] | select(has("ports"))] | map(.ports | length) | add // 0' <<<"$cfg")" = \
      "$(jq -r '.services.mariadb.ports // [] | length' <<<"$cfg")" ]
    if [ "$(jq -r '.services.mariadb.ports // [] | length' <<<"$cfg")" != 0 ]; then
      published+="$files;"
      # MariaDB 12.3 does not start when it cannot load these files, and refuses every TCP
      # connection without TLS.
      setting "$cfg" --require-secure-transport=ON
      setting "$cfg" --ssl-cert=/etc/vps-apps/tls/server.crt
      setting "$cfg" --ssl-key=/etc/vps-apps/tls/server.key
      [ "$(jq -r '[.services.mariadb.volumes[] | select(.target == "/etc/vps-apps/tls")] | length' <<<"$cfg")" = 1 ]
    fi
  done
  [ "$published" = "compose.yml compose.expose.yml;" ]
}

@test "MariaDB keeps its data in a volume and mounts the TLS directory and the superuser password read-only" {
  need_real_docker
  config_env
  for over in compose.setup.yml compose.expose.yml; do
    cfg="$(merged_config compose.yml "$over")"
    [ "$(jq -r '[.services.mariadb.volumes[] | select(.type == "volume")] | map("\(.source) \(.target)") | join(",")' <<<"$cfg")" = \
      "mariadb_data /var/lib/mysql" ]
    [ "$(jq -r '[.services.mariadb.volumes[] | select(.type == "bind") | "\(.source) \(.target) \(.read_only // false)"] | join(",")' <<<"$cfg")" = \
      "/opt/vps-apps-data/mariadb/tls /etc/vps-apps/tls true,/opt/vps-apps-data/mariadb/superuser-password /etc/vps-apps/superuser-password true" ]
    # Nothing in the container reads the host's CA bundle: the TLS proofs run in a container of
    # their own (mariadb_net_client).
    refute_grep -qF ca-certificates <<<"$cfg"
    # A missing host path fails the start: Docker never makes an empty directory in its place.
    [ "$(jq -r '[.services.mariadb.volumes[] | select(.type == "bind") | .bind.create_host_path // false] | unique | join(",")' <<<"$cfg")" = false ]
    [ "$(jq -r '.volumes | keys | join(",")' <<<"$cfg")" = mariadb_data ]
  done
}

@test "root is made for localhost only, from a mounted password file" {
  need_real_docker
  config_env
  cfg="$(merged_config compose.yml compose.setup.yml)"
  # Without MARIADB_ROOT_HOST=localhost the image's entrypoint also makes root@'%'.
  [ "$(jq -r '.services.mariadb.environment.MARIADB_ROOT_HOST' <<<"$cfg")" = localhost ]
}

@test "no secret in any compose file or the .env template, read as text" {
  refute_grep -qE 'MARIADB_ROOT_PASSWORD=|MARIADB_ROOT_PASSWORD:|MARIADB_PASSWORD|MYSQL_PWD|MYSQL_ROOT_PASSWORD' "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl"
  refute_grep -qiE '(password|secret|key)\s*[:=]\s*\S' <(cat "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl" | grep -v '^\s*#' |
    grep -vE '^\s+MARIADB_ROOT_PASSWORD_FILE: /etc/vps-apps/superuser-password$|--ssl-key=')
  refute_grep -qiE 'password|secret' "$APP_DIR/env.tmpl"
}

@test "no secret in the merged compose files: root's install password comes from a read-only mounted file" {
  need_real_docker
  config_env
  for over in compose.setup.yml compose.expose.yml; do
    cfg="$(merged_config compose.yml "$over")"
    [ "$(jq -r '.services.mariadb.environment | keys | join(",")' <<<"$cfg")" = "MARIADB_ROOT_HOST,MARIADB_ROOT_PASSWORD_FILE" ]
    f="$(jq -r '.services.mariadb.environment.MARIADB_ROOT_PASSWORD_FILE' <<<"$cfg")"
    [ "$f" = /etc/vps-apps/superuser-password ]
    [ "$(jq -r --arg f "$f" '[.services.mariadb.volumes[] | select(.target == $f) | .read_only] | join(",")' <<<"$cfg")" = true ]
    [ "$(jq -r '.services.page.environment // {} | length' <<<"$cfg")" = 0 ]
  done
}

@test "the page runs unprivileged, with the password's copy, the status and the auth socket read-only, and the inbox" {
  need_real_docker
  config_env
  cfg="$(merged_config compose.yml compose.setup.yml)"
  [ "$(jq -r .services.page.user <<<"$cfg")" = "$ME_UID:$ME_GID" ]
  [ "$(jq -r .services.page.read_only <<<"$cfg")" = true ]
  [ "$(jq -r '.services.page.cap_drop | join(",")' <<<"$cfg")" = ALL ]
  [ "$(jq -r '.services.page.security_opt | join(",")' <<<"$cfg")" = no-new-privileges:true ]
  [ "$(jq -r .services.page.mem_limit <<<"$cfg")" = 67108864 ]
  [ "$(jq -r .services.page.pids_limit <<<"$cfg")" = 32 ]
  [ "$(jq -r '.services.page.command | join(" ")' <<<"$cfg")" = "python3 -I /app/mariadb/page.py" ]
  [ "$(jq -r '.services.page.image' <<<"$cfg")" = "python@sha256:$(digest_of python:3.14-alpine)" ]
  [ "$(jq -r '.services.page.volumes | length' <<<"$cfg")" = 6 ]
  [ "$(jq -r '[.services.page.volumes[] | "\(.target) \(.read_only // false)"] | join(",")' <<<"$cfg")" = \
    "/app/mariadb/page.py true,/app/_page-common/pagelib.py true,/inbox false,/key true,/status true,/auth true" ]
  [ "$(jq -r '[.services.page.volumes[2:][] | .source] | join(",")' <<<"$cfg")" = \
    "/run/vps-apps-mariadb/inbox,/opt/vps-apps-data/mariadb/page-key,/opt/vps-apps-data/mariadb/page-status,/run/vps-apps-auth" ]
  [ "$(jq -r '[.services.page.volumes[].bind.create_host_path // false] | unique | join(",")' <<<"$cfg")" = false ]
  # Never the Docker socket, the credentials file, the shadow file or anything of MariaDB's.
  refute_grep -qE 'docker\.sock|credentials|/etc/shadow|superuser-password|tls|mariadb_data|/var/lib/mysql' \
    <(sed -n '/^  page:/,/^volumes:/p' "$APP_DIR/compose.yml")
  [ "$(jq -r '.services.page.healthcheck.test | join(" ")' <<<"$cfg")" = \
    "CMD python3 -I -c import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/_server/healthz', timeout=5)" ]
}

@test "the page labels name the site addresses and nothing else, read as text" {
  grep -qF 'caddy: ${VA_SITE_ADDRS:?VA_SITE_ADDRS is not set}' "$APP_DIR/compose.expose.yml"
  refute_grep -qE '^[^#]*(https?://|:443)' "$APP_DIR/compose.expose.yml"
  refute_grep -qiE '^[^#]*sec-fetch' "$APP_DIR/compose.expose.yml"
}

@test "the page labels serve /_server* and redirect / to /_server/ for every request" {
  need_real_docker
  config_env "db.example.com db.example.org"
  cfg="$(merged_config compose.yml compose.expose.yml)"
  [ "$(jq -r '.services.page.labels | keys | join(" ")' <<<"$cfg")" = \
    "caddy caddy.redir caddy.reverse_proxy caddy.reverse_proxy.request_buffers" ]
  [ "$(jq -r '.services.page.labels.caddy' <<<"$cfg")" = "db.example.com db.example.org" ]
  # / goes to the page for every client: nothing else answers on this name.
  [ "$(jq -r '.services.page.labels["caddy.redir"]' <<<"$cfg")" = "/ /_server/ 302" ]
  # Every other path, /_server* included, goes to the page, which answers 404 outside /_server.
  [ "$(jq -r '.services.page.labels["caddy.reverse_proxy"]' <<<"$cfg")" = "{{upstreams 8080}}" ]
  [ "$(jq -r '.services.page.labels["caddy.reverse_proxy.request_buffers"]' <<<"$cfg")" = 16KiB ]
  [ "$(jq -r '.services.page.networks | keys | join(",")' <<<"$cfg")" = web ]
  [ "$(jq -r '.networks.web.external' <<<"$cfg")" = true ]
}

@test "the admin password is 64 lowercase hex characters, in the credentials file (0600) and the page copy (root and the page group only, 0640), and nowhere else under /opt/vps-apps-data/mariadb" {
  app_prepare
  pw="$(mariadb_password)"
  [[ "$pw" =~ ^[0-9a-f]{64}$ ]]
  [ "$(stat -c %a "$CRED")" = 600 ]
  grep -qxF "Password: $pw" "$CRED"
  grep -qxF "Host: db.example.com" "$CRED"
  grep -qxF "Port: 3306" "$CRED"
  grep -qxF "Database: app" "$CRED"
  grep -qxF "User: admin" "$CRED"
  [ "$(cat "$DATA/page-key/password")" = "$pw" ]
  [ "$(stat -c %a "$DATA/page-key/password")" = 640 ]
  grep -qE "^chown root:vps-apps-page $DATA/page-key/.new.[A-Za-z0-9]+$" "$STUB_TMP/calls.log"
  [ "$(stat -c %a "$DATA/page-key")" = 750 ]
  grep -qxF "chown root:vps-apps-page $DATA/page-key" "$STUB_TMP/calls.log"
  [ "$(grep -rlF "$pw" "$DATA")" = "$DATA/page-key/password" ]
  refute_grep -qF "$pw" "$STUB_TMP/docker.log" "$STUB_TMP/calls.log"
  [ ! -e "$INSTALL_LOG" ] || refute_grep -qF "$pw" "$INSTALL_LOG"
}

@test "the superuser password file is 0600, 64 hex, and differs from the admin password" {
  app_prepare
  su="$(cat "$DATA/superuser-password")"
  [[ "$su" =~ ^[0-9a-f]{64}$ ]]
  [ "$(stat -c %a "$DATA/superuser-password")" = 600 ]
  [ "$su" != "$(mariadb_password)" ]
  refute_grep -qF "$su" "$CRED" "$DATA/page-key/password" "$DATA/.env"
}

@test "a rerun keeps the same .env, password and superuser password" {
  app_prepare
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  grep -qxF "MARIADB_IMAGE=mariadb@sha256:$(digest_of mariadb:12.3)" "$DATA/.env"
  grep -qxF 'MARIADB_IMAGE_REF=mariadb:12.3' "$DATA/.env"
  grep -qxF "PAGE_IMAGE=python@sha256:$(digest_of python:3.14-alpine)" "$DATA/.env"
  grep -qxF 'PAGE_IMAGE_REF=python:3.14-alpine' "$DATA/.env"
  grep -qxF "PAGE_UID=$ME_UID" "$DATA/.env"
  grep -qxF "PAGE_GID=$ME_GID" "$DATA/.env"
  grep -qxF 'MARIADB_UID=999' "$DATA/.env"
  grep -qxF 'VA_SITE_ADDRS="db.example.com"' "$DATA/.env"
  grep -qxF 'MARIADB_BUFFER_POOL=2048M' "$DATA/.env"
  refute_grep -q '@[A-Z_]*@' "$DATA/.env"
  mkdir "$BATS_TEST_TMPDIR/first"
  cp "$DATA/.env" "$DATA/superuser-password" "$CRED" "$DATA/page-key/password" "$BATS_TEST_TMPDIR/first/"
  : >"$STUB_TMP/docker.log"
  app_prepare
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/first/.env"
  cmp "$DATA/superuser-password" "$BATS_TEST_TMPDIR/first/superuser-password"
  cmp "$CRED" "$BATS_TEST_TMPDIR/first/vps-apps-credentials.txt"
  cmp "$DATA/page-key/password" "$BATS_TEST_TMPDIR/first/password"
  # A rerun resolves no image and runs no container: the pinned digest and the uid stay.
  refute_grep -qE 'imagetools|^run ' "$STUB_TMP/docker.log"
}

@test "mariadb_password prints the recorded password, and fails without one of the generated shape" {
  run mariadb_password
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  mkdir -p "$(dirname "$CRED")"
  printf 'Password: not-a-generated-one\n' >"$CRED"
  run mariadb_password
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  # app_prepare replaces it with a generated one.
  app_prepare
  [[ "$(mariadb_password)" =~ ^[0-9a-f]{64}$ ]]
}

@test "mariadb_write_credentials refuses a password that is not of the generated shape, and changes nothing" {
  app_prepare
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  cp "$DATA/page-key/password" "$BATS_TEST_TMPDIR/page-copy"
  run mariadb_write_credentials short
  [ "$status" -ne 0 ]
  run mariadb_write_credentials "$(printf 'A%.0s' {1..64})"
  [ "$status" -ne 0 ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  cmp "$DATA/page-key/password" "$BATS_TEST_TMPDIR/page-copy"
  new="$(printf 'b%.0s' {1..64})"
  mariadb_write_credentials "$new"
  [ "$(mariadb_password)" = "$new" ]
  [ "$(cat "$DATA/page-key/password")" = "$new" ]
  [ "$(stat -c %a "$CRED")" = 600 ]
  [ "$(stat -c %a "$DATA/page-key/password")" = 640 ]
}

@test "the InnoDB buffer pool is half the RAM" {
  mem_total 1048576
  app_prepare
  grep -qxF 'MARIADB_BUFFER_POOL=512M' "$DATA/.env"
}

@test "the buffer pool rounds down to whole MB" {
  # A server sold as 2 GB reports a little less than 2 GiB.
  mem_total 2014352
  app_prepare
  grep -qxF 'MARIADB_BUFFER_POOL=983M' "$DATA/.env"
}

@test "app_prepare fails and leaves no .env when the RAM cannot be read" {
  rm -f "$(p /proc/meminfo)"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/.env" ]
}

@test "the data directory is root's, 0700: no account on the host reaches tls/, one with the image's mysql uid included" {
  mkdir -p "$DATA"
  chmod 0755 "$DATA"
  app_prepare
  [ "$(stat -c %a "$DATA")" = 700 ]
  grep -qxF "chown root:root $DATA" "$STUB_TMP/calls.log"
}

@test "the TLS dir exists, owned by the image's mysql uid, 0700, empty" {
  app_prepare
  [ -d "$DATA/tls" ]
  [ "$(stat -c %a "$DATA/tls")" = 700 ]
  grep -qxF "chown 999 $DATA/tls" "$STUB_TMP/calls.log"
  [ -z "$(ls -A "$DATA/tls")" ]
  # The uid is read from the image itself, in a one-off container with no network.
  grep -qxF "run --rm --network none --entrypoint id mariadb@sha256:$(digest_of mariadb:12.3) -u mysql" \
    "$STUB_TMP/docker.log"
}

@test "the image's mysql uid is read once: a rerun takes it from the .env" {
  app_prepare
  IMAGE_DB_UID=1234
  : >"$STUB_TMP/calls.log"
  app_prepare
  grep -qxF "chown 999 $DATA/tls" "$STUB_TMP/calls.log"
  grep -qxF 'MARIADB_UID=999' "$DATA/.env"
}

@test "app_prepare fails and leaves no .env when the image's mysql uid cannot be read, or is root or not a number" {
  : >"$STUB_TMP/id_fail"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/.env" ]
  rm -f "$STUB_TMP/id_fail"
  for bad in 0 '' mysql '99 9'; do
    IMAGE_DB_UID="$bad"
    run app_prepare
    [ "$status" -ne 0 ]
    [ ! -e "$DATA/.env" ]
  done
}

@test "an image that cannot be resolved fails app_prepare and leaves no .env" {
  : >"$STUB_TMP/inspect_fail"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/.env" ]
}

@test "app_prepare makes the page's paths: the inbox (the page user's, 0700) and the status directory, now and at boot" {
  app_prepare
  grep -qxF 'useradd --system --user-group --shell /usr/sbin/nologin --no-create-home --home-dir /nonexistent vps-apps-page' "$STUB_TMP/calls.log"
  run_dir="$(p /run/vps-apps-mariadb)"
  [ "$(stat -c %a "$run_dir")" = 755 ]
  [ "$(stat -c %a "$run_dir/inbox")" = 700 ]
  grep -qxF "chown $ME_UID:$ME_GID $run_dir/inbox" "$STUB_TMP/calls.log"
  [ "$(stat -c %a "$DATA/page-status")" = 755 ]
  grep -qxF 'd /run/vps-apps-mariadb/inbox 0700 vps-apps-page vps-apps-page -' "$(p /etc/tmpfiles.d/vps-apps-mariadb.conf)"
  # The root unit's work directory, where it takes the request.
  [ "$(stat -c %a "$run_dir/work")" = 700 ]
  grep -qxF 'd /run/vps-apps-mariadb/work 0700 root root -' "$(p /etc/tmpfiles.d/vps-apps-mariadb.conf)"
  # The server's own name for the page (the certificate's name), and no status yet.
  [ "$(cat "$DATA/page-status/host")" = db.example.com ]
  [ "$(stat -c %a "$DATA/page-status/host")" = 644 ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = none ]
  # The password check the page logs in through.
  [ -f "$(p /etc/systemd/system/vps-apps-auth.socket)" ]
}

@test "VA_SITE_ADDRS has the host, then the valid extra domains; invalid ones are dropped" {
  mkdir -p "$(p /etc/vps-apps)"
  printf 'db.example.org\nnot a domain\n$(id).example.net\ndb.example.com\n' >"$(p /etc/vps-apps/domains)"
  app_prepare
  grep -qxF 'VA_SITE_ADDRS="db.example.com db.example.org"' "$DATA/.env"
}

@test "every client call over the socket skips TLS, so an expired certificate never locks root out, read as text" {
  # The fakes above answer only calls that carry --skip-ssl; this also covers the lines no test
  # runs: rc mariadb's and the README's dump command. Each call is one line in these files.
  local f n=0 line
  for f in "$APP_DIR/app.sh" "$ROOT_DIR/bin/rc.d/mariadb.sh" "$ROOT_DIR/README.md"; do
    while IFS= read -r line; do
      n=$((n + 1))
      [[ "$line" == *"--protocol=socket --skip-ssl "* ]] || { echo "no --skip-ssl in $f: $line"; return 1; }
    done < <(grep -F -- '--protocol=socket' "$f")
  done
  # The readiness check, root's two sessions, the two admin logins, rc mariadb and the dump.
  [ "$n" -eq 7 ]
}

@test "app_up_setup starts MariaDB alone with the setup file, and exposes nothing" {
  app_prepare
  : >"$STUB_TMP/docker.log"
  app_up_setup
  [ "$(cat "$STUB_TMP/docker.log")" = "compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.setup.yml --env-file $DATA/.env up -d mariadb" ]
  [ ! -e "$DATA/exposed" ]
  [ ! -e "$(p /var/lib/vps-apps/site-mode)" ]
}

@test "app_create_admin moves root to the socket only, then makes app and admin with grants on databases and none on the server" {
  app_prepare
  pw="$(mariadb_password)"
  app_up_setup
  : >"$STUB_TMP/docker.log"
  app_create_admin "$PWF"
  # First root, with the superuser password the container's sh reads from its file into MYSQL_PWD:
  # root@localhost is identified by unix_socket from then on.
  [ "$(head -n 1 "$DB/sql")" = '--- secure' ]
  sec="$(session_with 'IDENTIFIED VIA unix_socket')"
  [ "$(head -n 1 <<<"$sec")" = '--- secure' ]
  grep -qxF "ALTER USER 'root'@'localhost' IDENTIFIED VIA unix_socket;" <<<"$sec"
  grep -qF 'exec -T mariadb sh -c MYSQL_PWD="$(cat /etc/vps-apps/superuser-password)" exec mariadb --no-defaults --protocol=socket --skip-ssl -u root' \
    "$STUB_TMP/docker.log"
  [ "$(grep -c '^--- secure' "$DB/sql")" -eq 1 ]
  # Then app and admin, as root over the socket: made when missing, and admin's grants given again,
  # every one of them, at every level and with every grant option, taken back first.
  acc="$(session_with "CREATE USER IF NOT EXISTS 'admin'@'%'")"
  [ "$(head -n 1 <<<"$acc")" = '--- root' ]
  grep -qxF 'CREATE DATABASE IF NOT EXISTS `app`;' <<<"$acc"
  grep -qxF "CREATE USER IF NOT EXISTS 'admin'@'%' IDENTIFIED VIA mysql_native_password USING 'invalid';" <<<"$acc"
  # The grants, in this order: everything taken back, then the three fences on MariaDB's own
  # schemas, then the wildcard, then app. A session cut between two statements never leaves `%`
  # granted without its fences. performance_schema takes no SHOW VIEW (ERROR 1044 on 12.3.4), so its
  # fence is LOCK TABLES, which reads and changes nothing there.
  diff <(sed -n '/^REVOKE ALL/,$p' <<<"$acc" | grep -E '^(REVOKE|GRANT) ') - <<'WANT'
REVOKE ALL PRIVILEGES, GRANT OPTION FROM 'admin'@'%';
GRANT SHOW VIEW ON `mysql`.* TO 'admin'@'%';
GRANT SHOW VIEW ON `sys`.* TO 'admin'@'%';
GRANT LOCK TABLES ON `performance_schema`.* TO 'admin'@'%';
GRANT ALL PRIVILEGES ON `%`.* TO 'admin'@'%';
GRANT ALL PRIVILEGES ON `app`.* TO 'admin'@'%' WITH GRANT OPTION;
WANT
  # The grant option on app alone: with it on the wildcard, admin could hand `%`.* to another
  # account, which has no SHOW VIEW rows to keep it out of mysql and sys.
  [ "$(grep -c 'WITH GRANT OPTION' "$DB/sql")" -eq 1 ]
  # Nothing on the server as a whole: no grant on *.*, so no CREATE USER (it lets its holder change
  # root), no SUPER, no FILE.
  refute_grep -qE "GRANT .* ON \*\.\*" "$DB/sql"
  refute_grep -qE 'CREATE USER ON|SUPER|FILE' <(grep '^GRANT' "$DB/sql")
  # The password reached the client on stdin only, as an ALTER USER ... IDENTIFIED BY.
  grep -qxF "ALTER USER 'admin'@'%' IDENTIFIED BY '$pw';" "$DB/sql"
  [ "$(cat "$DB/admin_pw")" = "$pw" ]
  refute_grep -qF "$pw" "$STUB_TMP/docker.log" "$STUB_TMP/calls.log"
  [ ! -e "$INSTALL_LOG" ] || refute_grep -qF "$pw" "$INSTALL_LOG"
  # Then proven: admin opens app over the socket with it, through MYSQL_PWD named on the command
  # line and valued from the environment.
  [ "$(tail -n 1 "$DB/login_pw")" = "$pw" ]
  grep -qxF "compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.setup.yml --env-file $DATA/.env $ADMIN_LOGIN" \
    "$STUB_TMP/docker.log"
  # Every root session goes through the setup files.
  refute_grep -qF 'compose.expose.yml' "$STUB_TMP/docker.log"
  [ "$(grep -c " exec -T mariadb $ROOT_CLIENT\$" "$STUB_TMP/docker.log")" -eq "$(grep -c '^--- root' "$DB/sql")" ]
  # No session goes to the binary log, which a customer may turn on for replication.
  [ "$(grep -c '^SET SESSION sql_log_bin = 0;$' "$DB/sql")" -eq "$(grep -c '^--- ' "$DB/sql")" ]
}

@test "the session that sends the password turns the query logs off before the ALTER USER" {
  app_prepare
  pw="$(mariadb_password)"
  app_create_admin "$PWF"
  s="$(session_with 'IDENTIFIED BY')"
  [ "$(head -n 1 <<<"$s")" = '--- root' ]
  at() { grep -nxF "$1" <<<"$s" | head -n 1 | cut -d: -f1; }
  a="$(at 'SET SESSION sql_log_off = 1;')"
  b="$(at 'SET SESSION log_slow_query = 0;')"
  c="$(at 'SET SESSION sql_log_bin = 0;')"
  d="$(at "ALTER USER 'admin'@'%' IDENTIFIED BY '$pw';")"
  [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ] && [ -n "$d" ]
  [ "$a" -lt "$d" ] && [ "$b" -lt "$d" ] && [ "$c" -lt "$d" ]
  # The client runs in batch mode, which stops at the first error and prints no statement.
  grep -qF " exec -T mariadb $ROOT_CLIENT" "$STUB_TMP/docker.log"
  # The helper the new-password flow reuses gives the same SQL, and refuses a password of any other
  # shape before building any.
  [ "$(mariadb_password_sql "$pw")" = "$(tail -n +2 <<<"$s")" ]
  run mariadb_password_sql "x'; DROP USER admin; --"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  run mariadb_password_sql "$(printf 'A%.0s' {1..64})"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

@test "a rerun after admin exists changes nothing and still proves the login" {
  app_prepare
  pw="$(mariadb_password)"
  app_create_admin "$PWF"
  : >"$DB/sql"
  : >"$DB/login_pw"
  app_create_admin "$PWF"
  [ "$(cat "$DB/admin_pw")" = "$pw" ]
  # The account and the database statements are guarded, so a rerun makes nothing twice; the
  # password already opens app, so it is not set again. Root is on unix_socket already, and the same
  # session passes (unix_socket takes the socket's user and ignores the password).
  grep -qxF "CREATE USER IF NOT EXISTS 'admin'@'%' IDENTIFIED VIA mysql_native_password USING 'invalid';" "$DB/sql"
  grep -qxF 'CREATE DATABASE IF NOT EXISTS `app`;' "$DB/sql"
  grep -qxF "ALTER USER 'root'@'localhost' IDENTIFIED VIA unix_socket;" "$DB/sql"
  refute_grep -qF 'IDENTIFIED BY' "$DB/sql"
  [ "$(cat "$DB/login_pw")" = "$pw" ]
}

@test "a rerun sets the recorded password again when it does not open app" {
  app_prepare
  pw="$(mariadb_password)"
  app_create_admin "$PWF"
  printf 'c%.0s' {1..64} >"$DB/admin_pw"
  app_create_admin "$PWF"
  [ "$(cat "$DB/admin_pw")" = "$pw" ]
  [ "$(tail -n 1 "$DB/login_pw")" = "$pw" ]
}

@test "app_create_admin fails when the socket login with the recorded password fails" {
  app_prepare
  : >"$DB/login_fail"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  grep -qF 'mariadb: the admin password does not open the app database over the socket' "$INSTALL_LOG"
  refute_grep -qF "$(mariadb_password)" "$INSTALL_LOG"
  # No page fallback hash is written for a step that failed.
  [ ! -e "$(p /etc/vps-apps-auth/install.hash)" ]
}

@test "app_create_admin fails when root cannot be moved to the socket, and makes nothing else" {
  app_prepare
  : >"$DB/secure_fail"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  grep -qF 'mariadb: cannot make root log in by the socket only' "$INSTALL_LOG"
  refute_grep -qF -- '--- root' "$DB/sql"
  [ -z "$(cat "$DB/admin_pw")" ]
}

@test "app_create_admin fails when a root statement fails, and sets no password" {
  app_prepare
  : >"$DB/sql_fail"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  grep -qF 'mariadb: cannot make root log in by the socket only' "$INSTALL_LOG"
  [ -z "$(cat "$DB/admin_pw")" ]
}

@test "app_create_admin fails when the account session fails, and sets no password" {
  app_prepare
  # Root moved to the socket, then every root session fails.
  docker_secure_then_fail() {
    eval "inner_$(declare -f docker)"
    docker() {
      if [[ " $* " == *" exec -T mariadb $ROOT_CLIENT "* ]]; then
        : >"$DB/sql_fail"
      fi
      inner_docker "$@"
    }
  }
  docker_secure_then_fail
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  grep -qF 'mariadb: cannot create the admin account and the app database' "$INSTALL_LOG"
  [ -z "$(cat "$DB/admin_pw")" ]
}

@test "app_create_admin fails with its own line when only the session that sets the password fails" {
  app_prepare
  pw="$(mariadb_password)"
  : >"$DB/pw_sql_fail"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  # The account and the database were made; the password session alone failed.
  grep -qF "CREATE USER IF NOT EXISTS 'admin'@'%'" "$DB/sql"
  grep -qF 'mariadb: cannot set the admin password' "$INSTALL_LOG"
  refute_grep -qF 'mariadb: cannot create' "$INSTALL_LOG"
  [ -z "$(cat "$DB/admin_pw")" ]
  refute_grep -qF "$pw" "$INSTALL_LOG" "$STUB_TMP/docker.log"
  [[ "$output" != *"$pw"* ]]
  [ ! -e "$(p /etc/vps-apps-auth/install.hash)" ]
}

@test "app_create_admin fails without a recorded password, before it touches MariaDB" {
  app_prepare
  printf 'Password: not-a-generated-one\n' >"$CRED"
  : >"$STUB_TMP/docker.log"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  grep -qF 'mariadb: no generated admin password in the credentials file' "$INSTALL_LOG"
  refute_grep -qF ' exec ' "$STUB_TMP/docker.log"
}

@test "mariadb_wait_ready waits for the socket, and fails, bounded, when MariaDB never answers" {
  app_prepare
  echo 3 >"$DB/not_ready"
  mariadb_wait_ready
  [ "$(cat "$DB/not_ready")" = 0 ]
  [ "$(grep -cF "$READY_CHECK" "$STUB_TMP/docker.log")" -eq 4 ]
  echo 999999 >"$DB/not_ready"
  run mariadb_wait_ready
  [ "$status" -ne 0 ]
  grep -qF 'mariadb: not ready on its socket' "$INSTALL_LOG"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  [ ! -s "$DB/sql" ]
}

@test "mariadb_socket_login refuses a password of any other shape without running anything" {
  app_prepare
  : >"$STUB_TMP/docker.log"
  run mariadb_socket_login "x' OR '1"
  [ "$status" -ne 0 ]
  [ ! -s "$STUB_TMP/docker.log" ]
}

@test "page_set_install_password is called for a root without a password" {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  app_prepare
  app_create_admin "$PWF"
  h="$(cat "$(p /etc/vps-apps-auth/install.hash)")"
  [[ "$h" == '$y$'* ]]
  run python3 -I -B -c 'import sys; sys.path.insert(0, sys.argv[1]); import auth
sys.exit(0 if auth.Crypt().matches(sys.argv[2].encode(), sys.argv[3]) else 1)' "$ROOT_DIR/apps/_page-common" "$KEY32" "$h"
  [ "$status" -eq 0 ]
  # The order password is read for that hash only: it is never the database password and lands in
  # no SQL, credentials file or log.
  refute_grep -qF "$KEY32" "$DB/sql" "$CRED" "$DATA/page-key/password" "$STUB_TMP/docker.log"
  [ ! -e "$INSTALL_LOG" ] || refute_grep -qF "$KEY32" "$INSTALL_LOG"
  # With a root password set, no install hash is kept.
  root_shadow '$y$j9T$abc$def'
  app_create_admin "$PWF"
  [ ! -e "$(p /etc/vps-apps-auth/install.hash)" ]
}

# --- The certificate (certsync.sh and its timer) ------------------------------------------------

@test "certsync: no certificate for the host yet: exit 1, the TLS dir untouched" {
  app_prepare
  # The proxy has stored nothing yet.
  run mariadb_cert_sync
  [ "$status" -eq 1 ]
  # The proxy has a certificate for another name only.
  caddy_pair acme-v02.api.letsencrypt.org-directory other.example.com 60
  run mariadb_cert_sync
  [ "$status" -eq 1 ]
  [ -z "$(ls -A "$DATA/tls")" ]
  [ "$(reloads)" -eq 0 ]
  [ ! -e "$DATA/page-status/cert-expiry" ]
  grep -qF "mariadb: no certificate for db.example.com in the proxy's storage yet" "$INSTALL_LOG"
  run mariadb_cert_expiry
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "certsync: a certificate for the host is staged in a root-only directory, renamed into tls/, key first, then MariaDB is reloaded" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory db.example.com 60
  src="$(caddy_crt acme-v02.api.letsencrypt.org-directory)"
  log_mv
  : >"$STUB_TMP/calls.log"
  run mariadb_cert_sync
  [ "$status" -eq 0 ]
  cmp "$src" "$DATA/tls/server.crt"
  cmp "${src%.crt}.key" "$DATA/tls/server.key"
  [ "$(stat -c %a "$DATA/tls/server.key")" = 600 ]
  [ "$(stat -c %a "$DATA/tls/server.crt")" = 644 ]
  # Only the pair is left: no temp file, in tls/ or where the copies were staged.
  [ "$(ls -A "$DATA/tls" | tr '\n' ' ')" = 'server.crt server.key ' ]
  [ -z "$(ls -A "$DATA/tls-stage")" ]
  # The copies are staged beside tls/, in a directory only root can enter, never inside tls/, which
  # belongs to MariaDB's uid: a process with that uid cannot touch a copy before it is renamed.
  [ "$(stat -c %a "$DATA/tls-stage")" = 700 ]
  grep -qxF "chown root:root $DATA/tls-stage" "$STUB_TMP/calls.log"
  # Each file is a staged copy that gets MARIADB_UID and its mode, then the rename into tls/ (never into
  # a directory that took the file's name); the key is renamed before the certificate.
  mapfile -t mvs < <(grep "^mv -fT $DATA/tls-stage/\.new\.[A-Za-z0-9]* $DATA/tls/server\.\(key\|crt\)$" "$STUB_TMP/calls.log")
  [ "${#mvs[@]}" -eq 2 ]
  [[ "${mvs[0]}" == *" $DATA/tls/server.key" ]]
  [[ "${mvs[1]}" == *" $DATA/tls/server.crt" ]]
  for m in "${mvs[@]}"; do
    tmp="$(cut -d' ' -f3 <<<"$m")"
    chown_line="$(grep -nxF "chown 999 $tmp" "$STUB_TMP/calls.log" | cut -d: -f1)"
    mv_line="$(grep -nxF "$m" "$STUB_TMP/calls.log" | cut -d: -f1)"
    [ -n "$chown_line" ] && [ "$chown_line" -lt "$mv_line" ]
  done
  # One reload, through the superuser's socket session.
  [ "$(reloads)" -eq 1 ]
  [ "$(session_with 'FLUSH SSL')" = $'--- root\nFLUSH SSL;' ]
  # The expiry, for rc status and the page.
  [ "$(cat "$DATA/page-status/cert-expiry")" = "$(end_date "$src")" ]
  [ "$(stat -c %a "$DATA/page-status/cert-expiry")" = 644 ]
  run mariadb_cert_expiry
  [ "$status" -eq 0 ]
  [ "$output" = "$(end_date "$src")" ]
  # The key is on no command line and in no log.
  keyline="$(sed -n 2p "${src%.crt}.key")"
  refute_grep -qF "$keyline" "$STUB_TMP/docker.log" "$STUB_TMP/calls.log" "$INSTALL_LOG"
}

@test "certsync: the same certificate again: no write, no reload" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory db.example.com 60
  mariadb_cert_sync
  before="$(tls_state)"
  expiry_before="$(stat -c '%i %Y' "$DATA/page-status/cert-expiry")"
  : >"$DB/sql"
  log_mv
  : >"$STUB_TMP/calls.log"
  sleep 1
  run mariadb_cert_sync
  [ "$status" -eq 0 ]
  [ "$(tls_state)" = "$before" ]
  [ "$(stat -c '%i %Y' "$DATA/page-status/cert-expiry")" = "$expiry_before" ]
  [ "$(reloads)" -eq 0 ]
  refute_grep -q '^\(mv\|chown\) ' "$STUB_TMP/calls.log"
}

@test "certsync: two certificates for the host under two issuers: the latest notAfter wins, and a renewal follows" {
  app_prepare
  le=acme-v02.api.letsencrypt.org-directory
  zs=acme.zerossl.com-v2-dv90
  caddy_pair "$le" db.example.com 80
  caddy_pair "$zs" db.example.com 30
  mariadb_cert_sync
  cmp "$(caddy_crt "$le")" "$DATA/tls/server.crt"
  cmp "$(caddy_crt "$le" | sed 's/\.crt$/.key/')" "$DATA/tls/server.key"
  # The other issuer now holds the later one.
  caddy_pair "$zs" db.example.com 90
  mariadb_cert_sync
  cmp "$(caddy_crt "$zs")" "$DATA/tls/server.crt"
  cmp "$(caddy_crt "$zs" | sed 's/\.crt$/.key/')" "$DATA/tls/server.key"
  [ "$(cat "$DATA/page-status/cert-expiry")" = "$(end_date "$(caddy_crt "$zs")")" ]
  [ "$(reloads)" -eq 2 ]
}

@test "certsync: a key that does not match its certificate is skipped" {
  app_prepare
  le=acme-v02.api.letsencrypt.org-directory
  zs=acme.zerossl.com-v2-dv90
  # The later certificate, with a key that is not its own.
  caddy_pair "$le" db.example.com 90
  make_pair "$BATS_TEST_TMPDIR/other" db.example.com 90
  cp "$BATS_TEST_TMPDIR/other/db.example.com.key" "$(caddy_crt "$le" | sed 's/\.crt$/.key/')"
  run mariadb_cert_sync
  [ "$status" -eq 1 ]
  [ -z "$(ls -A "$DATA/tls")" ]
  grep -qF "mariadb: skipped the certificate in $le: its key does not match it" "$INSTALL_LOG"
  # A valid one under the other issuer is taken instead.
  caddy_pair "$zs" db.example.com 30
  run mariadb_cert_sync
  [ "$status" -eq 0 ]
  cmp "$(caddy_crt "$zs")" "$DATA/tls/server.crt"
  # A key that is no key at all is skipped too.
  rm -rf "$CADDY/caddy/certificates/$zs"
  printf 'not a key\n' >"$(caddy_crt "$le" | sed 's/\.crt$/.key/')"
  : >"$DB/sql"
  run mariadb_cert_sync
  [ "$status" -eq 1 ]
  [ "$(reloads)" -eq 0 ]
  # What was installed stays.
  [ -s "$DATA/tls/server.crt" ]
}

@test "certsync: a certificate for an extra domain is never taken, only VA_HOST's, by its exact name" {
  app_prepare
  le=acme-v02.api.letsencrypt.org-directory
  # The extra domain's own certificate, as Caddy keeps it for the page.
  caddy_pair "$le" db.example.org 90
  # In the host's directory, certificates that do not name the host exactly.
  caddy_pair "$le" db.example.com 90 db.example.org
  run mariadb_cert_sync
  [ "$status" -eq 1 ]
  grep -qF "mariadb: skipped the certificate in $le: it is not for db.example.com" "$INSTALL_LOG"
  caddy_pair "$le" db.example.com 90 '*.example.com'
  run mariadb_cert_sync
  [ "$status" -eq 1 ]
  caddy_pair "$le" db.example.com 90 db.example.com.evil.test
  run mariadb_cert_sync
  [ "$status" -eq 1 ]
  [ -z "$(ls -A "$DATA/tls")" ]
  [ "$(reloads)" -eq 0 ]
}

@test "certsync: an expired certificate is skipped" {
  app_prepare
  expired_pair "$CADDY/caddy/certificates/acme-v02.api.letsencrypt.org-directory/db.example.com" db.example.com
  [ "$(end_date "$(caddy_crt acme-v02.api.letsencrypt.org-directory)")" = 2020-02-01 ]
  run mariadb_cert_sync
  [ "$status" -eq 1 ]
  grep -qF "mariadb: skipped the certificate in acme-v02.api.letsencrypt.org-directory: it has expired" "$INSTALL_LOG"
  [ -z "$(ls -A "$DATA/tls")" ]
}

@test "certsync: a file that leaves Caddy's storage through a link is refused" {
  app_prepare
  le=acme-v02.api.letsencrypt.org-directory
  caddy_pair "$le" db.example.com 90
  key="$(caddy_crt "$le" | sed 's/\.crt$/.key/')"
  mv "$key" "$BATS_TEST_TMPDIR/outside.key"
  ln -s "$BATS_TEST_TMPDIR/outside.key" "$key"
  run mariadb_cert_sync
  [ "$status" -eq 1 ]
  grep -qF "mariadb: skipped the certificate in $le: a file is missing, outside the proxy's storage or not a regular file" "$INSTALL_LOG"
  [ -z "$(ls -A "$DATA/tls")" ]
}

@test "certsync: a certificate for the host that no CA in the system's bundle issued is skipped" {
  app_prepare
  le=acme-v02.api.letsencrypt.org-directory
  zs=acme.zerossl.com-v2-dv90
  # One that signs itself, for the host, with its own key: everything else about it is right.
  self_signed_pair "$CADDY/caddy/certificates/$le/db.example.com" db.example.com 90
  run mariadb_cert_sync
  [ "$status" -eq 1 ]
  grep -qF "mariadb: skipped the certificate in $le: it does not verify against the system's CA certificates" "$INSTALL_LOG"
  [ -z "$(ls -A "$DATA/tls")" ]
  # One a CA issued that is in no bundle of this system, chain and all.
  make_pair "$CADDY/caddy/certificates/$zs/db.example.com" db.example.com 90 db.example.com rogue
  : >"$INSTALL_LOG"
  run mariadb_cert_sync
  [ "$status" -eq 1 ]
  grep -qF "mariadb: skipped the certificate in $zs: it does not verify against the system's CA certificates" "$INSTALL_LOG"
  [ -z "$(ls -A "$DATA/tls")" ]
  [ "$(reloads)" -eq 0 ]
  # The fixture CA's own, beside them, is taken.
  caddy_pair "$le" db.example.com 30
  run mariadb_cert_sync
  [ "$status" -eq 0 ]
  cmp "$(caddy_crt "$le")" "$DATA/tls/server.crt"
}

@test "certsync: the intermediate in the stored chain is what lets the certificate verify" {
  app_prepare
  le=acme-v02.api.letsencrypt.org-directory
  caddy_pair "$le" db.example.com 60
  crt="$(caddy_crt "$le")"
  # The certificate alone, without the intermediate the CA sent with it: the bundle has the root only.
  openssl x509 -in "$crt" -out "$BATS_TEST_TMPDIR/leaf-only.crt"
  cp "$BATS_TEST_TMPDIR/leaf-only.crt" "$crt"
  run mariadb_cert_sync
  [ "$status" -eq 1 ]
  grep -qF "mariadb: skipped the certificate in $le: it does not verify against the system's CA certificates" "$INSTALL_LOG"
}

@test "certsync: the copies get MariaDB's uid and their mode only after every check passed" {
  app_prepare
  le=acme-v02.api.letsencrypt.org-directory
  caddy_pair "$le" db.example.com 60
  # The proxy's file changes between the check of the source and the check of the copy.
  eval "real_$(declare -f mariadb_cert_check)"
  mariadb_cert_check() {
    case "$1" in
      "$DATA/tls-stage/"*) echo "it is not for db.example.com"; return 1 ;;
    esac
    real_mariadb_cert_check "$@"
  }
  : >"$STUB_TMP/calls.log"
  run mariadb_cert_sync
  [ "$status" -eq 2 ]
  grep -qF "mariadb: the certificate changed while it was copied (it is not for db.example.com): the next run takes it" "$INSTALL_LOG"
  # Nothing was handed to MariaDB's uid, and no copy is left.
  refute_grep -q '^chown [0-9]' "$STUB_TMP/calls.log"
  [ -z "$(ls -A "$DATA/tls")" ]
  [ -z "$(ls -A "$DATA/tls-stage")" ]
  [ ! -e "$DATA/cert-reload-pending" ]
}

@test "certsync: copies a cut run left, in tls/ by an older release or in the staging directory, are removed" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory db.example.com 60
  mkdir -p "$DATA/tls-stage"
  : >"$DATA/tls/.new.old1"
  : >"$DATA/tls-stage/.new.old2"
  run mariadb_cert_sync
  [ "$status" -eq 0 ]
  [ "$(ls -A "$DATA/tls" | tr '\n' ' ')" = 'server.crt server.key ' ]
  [ -z "$(ls -A "$DATA/tls-stage")" ]
}

@test "certsync: copies a cut run left are removed when the pair in tls/ is already the proxy's, with nothing else written or reloaded" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory db.example.com 60
  mariadb_cert_sync
  before="$(tls_state)"
  : >"$DATA/tls-stage/.new.old1"
  : >"$DATA/tls/.new.old2"
  : >"$DB/sql"
  run mariadb_cert_sync
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$DATA/tls-stage")" ]
  [ "$(tls_state)" = "$before" ]
  [ "$(reloads)" -eq 0 ]
  # Only the staged copies' names are removed: any other file is left where it is.
  : >"$DATA/tls-stage/other"
  : >"$DATA/tls-stage/.new.old3"
  run mariadb_cert_sync
  [ "$status" -eq 0 ]
  [ -e "$DATA/tls-stage/other" ]
  [ ! -e "$DATA/tls-stage/.new.old3" ]
}

@test "certsync: with the pair unchanged, a staging path that became a link is refused and nothing behind it is removed" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory db.example.com 60
  mariadb_cert_sync
  rm -rf "$DATA/tls-stage"
  mkdir -p "$BATS_TEST_TMPDIR/elsewhere"
  : >"$BATS_TEST_TMPDIR/elsewhere/.new.keep"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$DATA/tls-stage"
  run mariadb_cert_sync
  [ "$status" -eq 2 ]
  grep -qF "mariadb: cannot prepare the staging directory for the certificate" "$INSTALL_LOG"
  [ -e "$BATS_TEST_TMPDIR/elsewhere/.new.keep" ]
  [ "$(ls -A "$DATA/tls" | tr '
' ' ')" = 'server.crt server.key ' ]
}

@test "certsync: a staging path that is a link, or on another file system than tls/, is refused before anything is copied" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory db.example.com 60
  mkdir -p "$BATS_TEST_TMPDIR/elsewhere"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$DATA/tls-stage"
  run mariadb_cert_sync
  [ "$status" -eq 2 ]
  grep -qF "mariadb: cannot prepare the staging directory for the certificate" "$INSTALL_LOG"
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/elsewhere")" ]
  [ -z "$(ls -A "$DATA/tls")" ]
  rm -f "$DATA/tls-stage"
  # A rename across file systems would be a copy, not one atomic step.
  stat() {
    if [ "${1:-} ${2:-}" = "-c %d" ] && [ "${*: -1}" = "$DATA/tls-stage" ]; then
      echo 4242
      return 0
    fi
    command stat "$@"
  }
  run mariadb_cert_sync
  [ "$status" -eq 2 ]
  grep -qF "mariadb: the staging directory is not on the TLS directory's file system" "$INSTALL_LOG"
  [ -z "$(ls -A "$DATA/tls")" ]
  [ ! -e "$DATA/cert-reload-pending" ]
}

@test "certsync: a source that grows past the size limit while it is copied is not installed" {
  app_prepare
  le=acme-v02.api.letsencrypt.org-directory
  caddy_pair "$le" db.example.com 60
  # The size is checked on the source; a file swapped in after that check is copied only up to the
  # limit and refused.
  eval "real_$(declare -f mariadb_cert_source_ok)"
  mariadb_cert_source_ok() {
    real_mariadb_cert_source_ok "$@" || return 1
    case "$2" in
      *.key) head -c $((VA_MARIADB_CERT_MAX * 2)) /dev/zero >>"$2" ;;
    esac
  }
  : >"$STUB_TMP/calls.log"
  run mariadb_cert_sync
  [ "$status" -eq 2 ]
  grep -qF "mariadb: the certificate changed while it was copied" "$INSTALL_LOG"
  refute_grep -q '^chown [0-9]' "$STUB_TMP/calls.log"
  [ -z "$(ls -A "$DATA/tls")" ]
}

@test "certsync: with the MariaDB container not running the pair is installed, nothing is reloaded, exit 0" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory db.example.com 60
  : >"$DB/stopped"
  run mariadb_cert_sync
  [ "$status" -eq 0 ]
  cmp "$(caddy_crt acme-v02.api.letsencrypt.org-directory)" "$DATA/tls/server.crt"
  [ "$(reloads)" -eq 0 ]
  [ -s "$DATA/page-status/cert-expiry" ]
  # Its next start reads the files: nothing is left to reload.
  [ ! -e "$DATA/cert-reload-pending" ]
  # The state comes from the container, not from a readiness check.
  grep -q ' ps --status running --quiet mariadb$' "$STUB_TMP/docker.log"
  refute_grep -q 'mariadb-admin' "$STUB_TMP/docker.log"
  # A later run, with the container running, has nothing to reload.
  rm -f "$DB/stopped"
  run mariadb_cert_sync
  [ "$status" -eq 0 ]
  [ "$(reloads)" -eq 0 ]
}

@test "certsync: a failed reload is exit 2 and kept pending; the next run reloads exactly once" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory db.example.com 60
  # The container runs, but the reload's exec fails.
  : >"$DB/sql_fail"
  run mariadb_cert_sync
  [ "$status" -eq 2 ]
  cmp "$(caddy_crt acme-v02.api.letsencrypt.org-directory)" "$DATA/tls/server.crt"
  grep -qF 'mariadb: MariaDB did not load the certificate (FLUSH SSL): the next run tries again' "$INSTALL_LOG"
  [ -e "$DATA/cert-reload-pending" ]
  # The marker is kept outside tls/, which holds only the pair.
  [ "$(ls -A "$DATA/tls" | tr '\n' ' ')" = 'server.crt server.key ' ]
  rm -f "$DB/sql_fail"
  : >"$DB/sql"
  run mariadb_cert_sync
  [ "$status" -eq 0 ]
  [ "$(reloads)" -eq 1 ]
  [ ! -e "$DATA/cert-reload-pending" ]
  # Then nothing more.
  run mariadb_cert_sync
  [ "$status" -eq 0 ]
  [ "$(reloads)" -eq 1 ]
}

@test "certsync: a pending reload is done even when the proxy's storage has no usable certificate any more" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory db.example.com 60
  : >"$DB/ps_fail"
  run mariadb_cert_sync
  [ "$status" -eq 2 ]
  [ -e "$DATA/cert-reload-pending" ]
  rm -f "$DB/ps_fail"
  # The proxy's storage loses the pair before the next run: the pair in tls/ is still the one
  # MariaDB must load.
  rm -rf "$CADDY/caddy/certificates"
  run mariadb_cert_sync
  [ "$status" -eq 1 ]
  [ "$(reloads)" -eq 1 ]
  [ ! -e "$DATA/cert-reload-pending" ]
  # A reload that fails there is an error, and stays pending.
  : >"$DATA/cert-reload-pending"
  : >"$DB/ps_fail"
  run mariadb_cert_sync
  [ "$status" -eq 2 ]
  [ -e "$DATA/cert-reload-pending" ]
}

@test "certsync: an issuer directory that is a link out of Caddy's storage is refused" {
  app_prepare
  le=acme-v02.api.letsencrypt.org-directory
  caddy_pair "$le" db.example.com 90
  mv "$CADDY/caddy/certificates/$le" "$BATS_TEST_TMPDIR/outside-issuer"
  ln -s "$BATS_TEST_TMPDIR/outside-issuer" "$CADDY/caddy/certificates/$le"
  run mariadb_cert_sync
  [ "$status" -eq 1 ]
  grep -qF "mariadb: skipped the certificate in $le: a file is missing, outside the proxy's storage or not a regular file" "$INSTALL_LOG"
  [ -z "$(ls -A "$DATA/tls")" ]
}

@test "certsync: when the container's state cannot be read, it is exit 2 and the reload stays pending" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory db.example.com 60
  : >"$DB/ps_fail"
  run mariadb_cert_sync
  [ "$status" -eq 2 ]
  [ "$(reloads)" -eq 0 ]
  [ -e "$DATA/cert-reload-pending" ]
  rm -f "$DB/ps_fail"
  run mariadb_cert_sync
  [ "$status" -eq 0 ]
  [ "$(reloads)" -eq 1 ]
  [ ! -e "$DATA/cert-reload-pending" ]
}

@test "certsync: the reload comes before the page's expiry, so a failed expiry write misses no reload" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory db.example.com 60
  chmod 0555 "$DATA/page-status"
  run mariadb_cert_sync
  chmod 0755 "$DATA/page-status"
  [ "$status" -eq 2 ]
  grep -qF "mariadb: cannot write the certificate's expiry for the page" "$INSTALL_LOG"
  [ "$(reloads)" -eq 1 ]
  [ ! -e "$DATA/cert-reload-pending" ]
  [ ! -e "$DATA/page-status/cert-expiry" ]
  # The next run writes the expiry and reloads nothing more.
  run mariadb_cert_sync
  [ "$status" -eq 0 ]
  [ "$(cat "$DATA/page-status/cert-expiry")" = "$(end_date "$(caddy_crt acme-v02.api.letsencrypt.org-directory)")" ]
  [ "$(reloads)" -eq 1 ]
}

@test "certsync: the pending marker is written before the first rename" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory db.example.com 60
  # A rename that records whether the marker is already there.
  mv() {
    if [[ "${*: -1}" == "$DATA/tls/server."* ]]; then
      if [ -e "$DATA/cert-reload-pending" ]; then
        echo "rename marker=present" >>"$STUB_TMP/calls.log"
      else
        echo "rename marker=missing" >>"$STUB_TMP/calls.log"
      fi
    fi
    command mv "$@"
  }
  : >"$STUB_TMP/calls.log"
  run mariadb_cert_sync
  [ "$status" -eq 0 ]
  [ "$(grep '^rename marker=' "$STUB_TMP/calls.log" | sort -u)" = 'rename marker=present' ]
  [ ! -e "$DATA/cert-reload-pending" ]
}

@test "certsync: without the proxy's volume or the app's MARIADB_UID it is exit 2, and nothing is written" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory db.example.com 60
  : >"$STUB_TMP/no_caddy"
  run mariadb_cert_sync
  [ "$status" -eq 2 ]
  rm -f "$STUB_TMP/no_caddy"
  sed -i '/^MARIADB_UID=/d' "$DATA/.env"
  run mariadb_cert_sync
  [ "$status" -eq 2 ]
  [ -z "$(ls -A "$DATA/tls")" ]
}

@test "certsync.sh runs only on a MariaDB server, and passes the exit codes on" {
  app_prepare
  mkdir -p "$(p /etc/vps-apps)"
  printf 'APP=qdrant\nVA_HOST=db.example.com\nVA_IP=203.0.113.7\n' >"$(p /etc/vps-apps/app.env)"
  run bash "$APP_DIR/certsync.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"mariadb is not the app installed on this server"* ]]
  printf 'APP=mariadb\nVA_HOST=db.example.com\nVA_IP=203.0.113.7\n' >"$(p /etc/vps-apps/app.env)"
  # The fakes, for the script's own bash.
  export -f docker fake_caddy_docker fake_mariadb_docker fake_image_id_docker chown id
  export DB CADDY NET IMAGE_DB_UID USERS ME_UID ME_GID ROOT_CLIENT ADMIN_LOGIN READY_CHECK
  # No certificate yet: mariadb_cert_sync's 1 becomes 75 (EX_TEMPFAIL), the one exit the unit
  # counts as a success, so a 1 from anything else in the script still fails the unit.
  run bash "$APP_DIR/certsync.sh"
  [ "$status" -eq 75 ]
  caddy_pair acme-v02.api.letsencrypt.org-directory db.example.com 60
  run bash "$APP_DIR/certsync.sh"
  [ "$status" -eq 0 ]
  cmp "$(caddy_crt acme-v02.api.letsencrypt.org-directory)" "$DATA/tls/server.crt"
  [ "$(reloads)" -eq 1 ]
  # An error is passed on as it is.
  sed -i '/^MARIADB_UID=/d' "$DATA/.env"
  run bash "$APP_DIR/certsync.sh"
  [ "$status" -eq 2 ]
  [ -x "$APP_DIR/certsync.sh" ] || [ "$(git -C "$ROOT_DIR" ls-files -s apps/mariadb/certsync.sh | cut -d' ' -f1)" = 100755 ]
}

@test "certsync.sh: a failure of the script itself, such as a library it cannot load, is never exit 75 and fails the unit" {
  mkdir -p "$BATS_TEST_TMPDIR/broken/apps/mariadb"
  cp "$APP_DIR/certsync.sh" "$BATS_TEST_TMPDIR/broken/apps/mariadb/"
  run bash "$BATS_TEST_TMPDIR/broken/apps/mariadb/certsync.sh"
  [ "$status" -ne 0 ]
  [ "$status" -ne 75 ]
}

@test "the certificate units are written, the timers enabled, and needrestart has a decision for the service" {
  app_prepare
  svc="$(p /etc/systemd/system/vps-apps-mariadb-cert.service)"
  timer="$(p /etc/systemd/system/vps-apps-mariadb-cert.timer)"
  boot="$(p /etc/systemd/system/vps-apps-mariadb-cert-boot.timer)"
  grep -qxF 'Type=oneshot' "$svc"
  # No certificate yet (certsync.sh's exit 75) is not a failure of the unit: the proxy simply has
  # none to give. An error (exit 2), or any other failure of the script (exit 1 included), still is.
  [ "$(grep -c '^SuccessExitStatus=' "$svc")" -eq 1 ]
  grep -qxF 'SuccessExitStatus=75' "$svc"
  grep -qxF 'After=docker.service' "$svc"
  grep -qxF 'ExecStart=/bin/bash /opt/vps-apps/current/apps/mariadb/certsync.sh' "$svc"
  grep -qxF 'UMask=0077' "$svc"
  refute_grep -q '^User=' "$svc"
  # Started by its timer only.
  refute_grep -q '^\[Install\]' "$svc"
  grep -qxF 'OnCalendar=*-*-* 00/12:00:00' "$timer"
  grep -qxF 'RandomizedDelaySec=1h' "$timer"
  grep -qxF 'Persistent=true' "$timer"
  # The random delay applies to every trigger of a timer, so the run after boot is not here.
  refute_grep -q '^OnBootSec=' "$timer"
  grep -qxF 'Unit=vps-apps-mariadb-cert.service' "$timer"
  grep -qxF 'WantedBy=timers.target' "$timer"
  # A run two minutes after every boot, with no random delay, so a pair a cut run left unmatched is
  # put right within minutes: a timer of its own, for the same service.
  grep -qxF 'OnBootSec=2min' "$boot"
  grep -qxF 'Unit=vps-apps-mariadb-cert.service' "$boot"
  grep -qxF 'WantedBy=timers.target' "$boot"
  refute_grep -qE '^(RandomizedDelaySec|OnCalendar|Persistent|OnUnitActiveSec|OnActiveSec)=' "$boot"
  [ "$(stat -c %a "$svc")" = 644 ]
  [ "$(stat -c %a "$timer")" = 644 ]
  [ "$(stat -c %a "$boot")" = 644 ]
  grep -qxF 'daemon-reload' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-mariadb-cert.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-mariadb-cert-boot.timer' "$STUB_TMP/systemctl.log"
  refute_grep -qF 'enable vps-apps-mariadb-cert.service' "$STUB_TMP/systemctl.log"
  # needrestart never restarts the sync after a package upgrade (tests/needrestart.bats has the
  # inventory).
  grep -qF '$nrconf{override_rc}->{qr(^vps-apps-mariadb-cert\.service$)} = 0;' "$ROOT_DIR/base/files/needrestart-vps-apps.conf"
}

# --- Exposure: the page, the certificate, the proofs, then the port -----------------------------

EXPOSED="marker=yes files=compose.yml,compose.expose.yml mariadb=expose page=expose ports=3306/tcp mode=app"
BACK_TO_SETUP="marker=no files=compose.yml,compose.setup.yml mariadb=setup page=setup ports= mode=failed"

# ready_to_expose: the server as install.sh leaves it before app_expose: the setup stack up, admin
# made with its password, the host's CA bundle, and the proxy holding a certificate for the host.
ready_to_expose() {
  app_prepare
  app_up_setup
  app_create_admin "$PWF"
  fixture_ca >/dev/null
  caddy_pair acme-v02.api.letsencrypt.org-directory db.example.com 60
  : >"$STUB_TMP/docker.log"
}

# trace_steps: set_site_mode and firewall_apply, logged in order with the docker calls, then run.
trace_steps() {
  eval "traced_$(declare -f set_site_mode)"
  eval "traced_$(declare -f firewall_apply)"
  set_site_mode() {
    printf 'set_site_mode %s\n' "$*" >>"$STUB_TMP/docker.log"
    traced_set_site_mode "$@"
  }
  firewall_apply() {
    printf 'firewall_apply\n' >>"$STUB_TMP/docker.log"
    traced_firewall_apply "$@"
  }
}

# line_of <text>: the number of the first docker.log line that holds the text; line_is <line>: of
# the first line that is exactly it. 0 without one.
line_of() {
  local n
  n="$(grep -nF -- "$1" "$STUB_TMP/docker.log" | head -n 1 | cut -d: -f1)"
  echo "${n:-0}"
}

line_is() {
  local n
  n="$(grep -nxF -- "$1" "$STUB_TMP/docker.log" | head -n 1 | cut -d: -f1)"
  echo "${n:-0}"
}

# compose_line <setup|expose> <args>: a compose call with the app's files and its .env.
compose_line() {
  printf 'compose -f %s/compose.yml -f %s/compose.%s.yml --env-file %s/.env %s' "$APP_DIR" "$APP_DIR" "$1" "$DATA" "$2"
}

# stack_state: the marker, the compose files rc uses, what runs, the open ports and the site mode.
stack_state() {
  local ports="" mode=""
  [ ! -f "$(p /etc/vps-apps/open-ports)" ] || ports="$(paste -sd, "$(p /etc/vps-apps/open-ports)")"
  [ ! -f "$(p /var/lib/vps-apps/site-mode)" ] || mode="$(cat "$(p /var/lib/vps-apps/site-mode)")"
  printf 'marker=%s files=%s mariadb=%s page=%s ports=%s mode=%s\n' \
    "$([ -e "$DATA/exposed" ] && echo yes || echo no)" "$(app_compose_files | xargs -n1 basename | paste -sd,)" \
    "$(cat "$NET/mariadb")" "$(cat "$NET/page")" "$ports" "$mode"
}

@test "app_expose in order: the page check, the page exposed, the certificate, MariaDB with the expose file, the TLS login, the plain refusal, then the port" {
  ready_to_expose
  trace_steps
  app_expose
  [ "$(stack_state)" = "$EXPOSED" ]
  ping="$(line_is auth-ping)"
  setup="$(line_is "$(compose_line setup 'up -d')")"
  inside="$(line_of ' exec -T page python3 -I -c ')"
  mode="$(line_is 'set_site_mode app')"
  page="$(line_is "$(compose_line expose 'up -d page')")"
  cert="$(line_is 'volume inspect --format {{.Mountpoint}} vps-apps-proxy_caddy_data')"
  pg="$(line_is "$(compose_line expose 'up -d mariadb')")"
  ready="$(grep -n ' exec -T mariadb sh -c mariadb-admin' "$STUB_TMP/docker.log" | tail -n 1 | cut -d: -f1)"
  tls="$(line_of ' --ssl-verify-server-cert ')"
  plain="$(line_of ' --protocol=tcp --user=admin --skip-ssl ')"
  root="$(grep -nF " exec -T mariadb $ROOT_CLIENT" "$STUB_TMP/docker.log" | tail -n 1 | cut -d: -f1)"
  fw="$(line_is firewall_apply)"
  [ "$ping" -gt 0 ]
  [ "$ping" -lt "$setup" ]
  [ "$setup" -lt "$inside" ]
  [ "$inside" -lt "$mode" ]
  [ "$mode" -lt "$page" ]
  [ "$page" -lt "$cert" ]
  [ "$cert" -lt "$pg" ]
  [ "$pg" -lt "$ready" ]
  [ "$ready" -lt "$tls" ]
  [ "$tls" -lt "$plain" ]
  [ "$plain" -lt "$root" ]
  [ "$root" -lt "$fw" ]
  # The last root session read the root accounts, and only that.
  [ "$(awk '/^--- /{buf=""} {buf=buf $0 "\n"} END{printf "%s", buf}' "$DB/sql")" = "--- root
$(mariadb_root_accounts_sql)" ]
  # The port is the last thing done, and each service gets one exposed start.
  [ "$fw" -eq "$(wc -l <"$STUB_TMP/docker.log")" ]
  [ "$(grep -c 'compose.expose.yml.* up -d' "$STUB_TMP/docker.log")" -eq 2 ]
  # MariaDB was recreated with the certificate already in tls/.
  cmp "$(caddy_crt acme-v02.api.letsencrypt.org-directory)" "$DATA/tls/server.crt"
  # Both layers of the firewall let 3306 in.
  grep -qxF '    tcp dport 3306 accept' "$(p /etc/vps-apps/vps-apps.nft)"
  grep -qF -- '--ctorigdstport 3306 -j RETURN' "$(p /etc/vps-apps/docker-user.v4)"
}

@test "the proofs run in a one-off container of the pinned image on the host network, unprivileged, with the password by name only" {
  ready_to_expose
  pw="$(mariadb_password)"
  image="$(mariadb_env_get MARIADB_IMAGE)"
  [[ "$image" =~ ^mariadb@sha256:[0-9a-f]{64}$ ]]
  app_expose
  ca="$(p /etc/ssl/certs/ca-certificates.crt)"
  flags="run --rm --pull never --network host --add-host db.example.com:203.0.113.10 --read-only --cap-drop ALL --security-opt no-new-privileges --user 999"
  mount="--mount type=bind,source=$ca,target=/etc/vps-apps/ca.crt,readonly"
  conn="--no-defaults --host=db.example.com --port=3306 --protocol=tcp --user=admin"
  opts="--connect-timeout=10 --batch --skip-column-names -e SELECT 1 app"
  grep -qxF "$flags -e MYSQL_PWD $mount --entrypoint mariadb $image $conn --ssl-verify-server-cert --ssl-ca=/etc/vps-apps/ca.crt $opts" "$STUB_TMP/docker.log"
  # The plain attempt gets no password at all: MariaDB refuses its transport before one is checked.
  grep -qxF "$flags $mount --entrypoint mariadb $image $conn --skip-ssl $opts" "$STUB_TMP/docker.log"
  [ "$(cat "$NET/run_pw")" = "$(printf '%s\n' "$pw" '')" ]
  refute_grep -qF "$pw" "$STUB_TMP/docker.log" "$INSTALL_LOG"
  [ ! -e "$STUB_TMP/calls.log" ] || refute_grep -qF "$pw" "$STUB_TMP/calls.log"
  # Never inside the MariaDB container: its own traffic to the public address is dropped.
  refute_grep -qE 'exec .*mariadb mariadb .*(--host=|--ssl)' "$STUB_TMP/docker.log"
}

@test "mariadb_tls_login and mariadb_plain_refused refuse to run without a password of the generated shape, the pinned image, MariaDB's uid, a valid address or the CA bundle" {
  ready_to_expose
  echo expose >"$NET/mariadb"
  mariadb_cert_sync
  pw="$(mariadb_password)"
  mariadb_tls_login "$pw"
  mariadb_plain_refused
  : >"$STUB_TMP/docker.log"
  for bad in '' short "${pw^^}" "$pw$pw"; do
    run mariadb_tls_login "$bad"
    [ "$status" -ne 0 ]
  done
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/env"
  sed -i 's|^MARIADB_IMAGE=.*|MARIADB_IMAGE=mariadb:12.3|' "$DATA/.env"
  run mariadb_tls_login "$pw"
  [ "$status" -ne 0 ]
  run mariadb_plain_refused
  [ "$status" -ne 0 ]
  cp "$BATS_TEST_TMPDIR/env" "$DATA/.env"
  sed -i 's|^MARIADB_UID=.*|MARIADB_UID=0|' "$DATA/.env"
  run mariadb_tls_login "$pw"
  [ "$status" -ne 0 ]
  cp "$BATS_TEST_TMPDIR/env" "$DATA/.env"
  VA_IP=203.0.113 run mariadb_tls_login "$pw"
  [ "$status" -ne 0 ]
  mv "$(p /etc/ssl/certs/ca-certificates.crt)" "$BATS_TEST_TMPDIR/ca.moved"
  run mariadb_tls_login "$pw"
  [ "$status" -ne 0 ]
  refute_grep -q 'entrypoint mariadb' "$STUB_TMP/docker.log"
}

@test "mariadb_plain_refused holds only for MariaDB's refusal of a connection without TLS for its transport" {
  ready_to_expose
  # Nothing answers on 3306: refused, but not by MariaDB's rule.
  run mariadb_plain_refused
  [ "$status" -ne 0 ]
  echo expose >"$NET/mariadb"
  mariadb_plain_refused
  : >"$NET/plain_nopw"
  run mariadb_plain_refused
  [ "$status" -ne 0 ]
  mv "$NET/plain_nopw" "$NET/plain_in"
  run mariadb_plain_refused
  [ "$status" -ne 0 ]
}

@test "no certificate in time: the step fails after 60 tries 5 seconds apart, MariaDB stays on the setup file, the port is not opened" {
  ready_to_expose
  mv "$CADDY/caddy" "$BATS_TEST_TMPDIR/caddy.moved"
  sleep() { printf 'sleep %s\n' "$*" >>"$STUB_TMP/calls.log"; }
  trace_steps
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(grep -c 'volume inspect --format' "$STUB_TMP/docker.log")" -eq 60 ]
  [ "$(grep -cx 'sleep 5' "$STUB_TMP/calls.log")" -eq 59 ]
  [ "$(stack_state)" = "$BACK_TO_SETUP" ]
  [ "$(line_is "$(compose_line expose 'up -d mariadb')")" -eq 0 ]
  refute_grep -q 'entrypoint mariadb' "$STUB_TMP/docker.log"
  refute_grep -qx firewall_apply "$STUB_TMP/docker.log"
  [ -z "$(ls -A "$DATA/tls")" ]
  grep -qF 'mariadb: no certificate for db.example.com from the proxy after 60 tries' "$INSTALL_LOG"
}

@test "a certificate that comes during the wait is installed, and the exposure goes on" {
  ready_to_expose
  mv "$CADDY/caddy" "$BATS_TEST_TMPDIR/caddy.moved"
  sleep() {
    printf 'sleep %s\n' "$*" >>"$STUB_TMP/calls.log"
    if [ "$(grep -cx 'sleep 5' "$STUB_TMP/calls.log")" -eq 2 ]; then
      caddy_pair acme-v02.api.letsencrypt.org-directory db.example.com 60
    fi
  }
  app_expose
  [ "$(grep -c 'volume inspect --format' "$STUB_TMP/docker.log")" -eq 3 ]
  [ "$(stack_state)" = "$EXPOSED" ]
}

@test "a certificate sync that errors fails the step at once, back on the setup file" {
  ready_to_expose
  : >"$STUB_TMP/no_caddy"
  sleep() { printf 'sleep %s\n' "$*" >>"$STUB_TMP/calls.log"; }
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(grep -c 'volume inspect --format' "$STUB_TMP/docker.log")" -eq 1 ]
  refute_grep -qx 'sleep 5' "$STUB_TMP/calls.log"
  [ "$(stack_state)" = "$BACK_TO_SETUP" ]
  grep -qF 'mariadb: the certificate for db.example.com could not be installed' "$INSTALL_LOG"
}

@test "TLS proof fails: the stack goes back to setup, the marker is removed, the port is not opened" {
  ready_to_expose
  trace_steps
  : >"$NET/tls_fail"
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(stack_state)" = "$BACK_TO_SETUP" ]
  # MariaDB had been recreated with the expose file; the setup start after the proof takes the
  # published port away, then the failed page is shown.
  tls="$(line_of ' --ssl-verify-server-cert ')"
  back="$(grep -nxF "$(compose_line setup 'up -d')" "$STUB_TMP/docker.log" | tail -n 1 | cut -d: -f1)"
  failed="$(line_is 'set_site_mode failed')"
  [ "$(line_is "$(compose_line expose 'up -d mariadb')")" -lt "$tls" ]
  [ "$tls" -lt "$back" ]
  [ "$back" -lt "$failed" ]
  refute_grep -qF ' --protocol=tcp --user=admin --skip-ssl ' "$STUB_TMP/docker.log"
  refute_grep -qx firewall_apply "$STUB_TMP/docker.log"
  grep -qF 'mariadb: refusing to expose, admin cannot log in over TLS on db.example.com:3306' "$INSTALL_LOG"
}

@test "a plain connection that MariaDB does not refuse for its transport stops the exposure, back on the setup file" {
  ready_to_expose
  : >"$NET/plain_in"
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(stack_state)" = "$BACK_TO_SETUP" ]
  mv "$NET/plain_in" "$NET/plain_nopw"
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(stack_state)" = "$BACK_TO_SETUP" ]
  refute_grep -qx firewall_apply "$STUB_TMP/docker.log"
  grep -qF 'mariadb: refusing to expose, a connection without TLS is not refused for its transport' "$INSTALL_LOG"
}

@test "a failed start of the exposed page or of MariaDB goes back to the setup file, the port closed" {
  ready_to_expose
  for step in 'up -d page' 'up -d mariadb'; do
    compose_line expose "$step" >"$NET/up_fail"
    run app_expose
    [ "$status" -ne 0 ]
    [ "$(stack_state)" = "$BACK_TO_SETUP" ]
  done
  refute_grep -q 'entrypoint mariadb' "$STUB_TMP/docker.log"
}

@test "a setup start that fails while going back takes the stack down" {
  ready_to_expose
  : >"$NET/tls_fail"
  eval "outer_$(declare -f docker)"
  docker() {
    if [[ " $* " == *" --ssl-verify-server-cert "* ]]; then
      compose_line setup 'up -d' >"$NET/up_fail"
    fi
    outer_docker "$@"
  }
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(cat "$NET/mariadb") $(cat "$NET/page")" = "down down" ]
  [ ! -e "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = failed ]
}

@test "the root accounts are read with their plugin, and an alternative plugin shows" {
  # One row per root account, user@host=plugin, with a + when the account takes two plugins or more.
  # An account with several keeps one of them in plugin and lists them all in auth_or, with {} for
  # the one in plugin; ALTER USER back to one plugin leaves auth_or as [{}]. So only an auth_or of
  # two entries or more counts. On 12.3.4 this query gave:
  #   unix_socket, made so:                                  root@localhost=unix_socket
  #   mysql_native_password OR unix_socket, then ALTER USER
  #     IDENTIFIED VIA unix_socket (auth_or [{}]):           root@localhost=unix_socket
  #   mysql_native_password OR unix_socket (2 entries):      root@localhost=mysql_native_password+
  #   unix_socket OR mysql_native_password (2 entries):      root@localhost=mysql_native_password+
  #   three plugins (3 entries):                             root@localhost=mysql_native_password+
  grep -qxF "SELECT CONCAT(user, '@', host, '=', JSON_VALUE(priv, '\$.plugin'), IF(IFNULL(JSON_LENGTH(priv, '\$.auth_or'), 0) > 1, '+', '')) FROM mysql.global_priv WHERE user = 'root';" \
    <(mariadb_root_accounts_sql)
  # The smoke test proves the same expression on the real server with three probe accounts.
  grep -qF "IF(IFNULL(JSON_LENGTH(priv, '\$.auth_or'), 0) > 1, '+', '')" "$ROOT_DIR/tests/e2e/vps-smoke.sh"
  refute_grep -qF 'JSON_EXISTS' "$APP_DIR/app.sh" "$ROOT_DIR/tests/e2e/vps-smoke.sh"
}

@test "app_expose refuses to open 3306 unless root is root@localhost by unix_socket alone, back on the setup file" {
  local rows
  for rows in 'root@localhost=unix_socket
root@%=mysql_native_password' 'root@localhost=mysql_native_password' 'root@localhost=unix_socket+' \
    'root@127.0.0.1=unix_socket' ''; do
    ready_to_expose
    printf '%s' "$rows" >"$DB/root_rows"
    rm -f "$INSTALL_LOG"
    run app_expose
    [ "$status" -ne 0 ]
    [ "$(stack_state)" = "$BACK_TO_SETUP" ]
    grep -qF 'mariadb: refusing to expose, root is not root@localhost by unix_socket alone' "$INSTALL_LOG"
  done
  grep -qF 'mariadb: refusing to expose, root is not root@localhost by unix_socket alone: no root account' "$INSTALL_LOG"
  # A root session that fails refuses too.
  ready_to_expose
  rm -f "$DB/root_rows"
  : >"$DB/root_rows_fail"
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(stack_state)" = "$BACK_TO_SETUP" ]
  grep -qF "mariadb: refusing to expose, cannot read the root accounts (ERROR 2013 (HY000): Lost connection to server during query)" "$INSTALL_LOG"
}

@test "a firewall that cannot open 3306 stops the exposure, back on the setup file" {
  ready_to_expose
  : >"$STUB_TMP/fail_nft_check"
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(stack_state)" = "$BACK_TO_SETUP" ]
  [ "$(find "$(p /etc/vps-apps)" -name '.open-ports.*' | wc -l)" -eq 0 ]
}

@test "app_expose refuses, and changes nothing, while the password check does not answer or the page shows anything without a session" {
  ready_to_expose
  export VA_PAGE_CHECK_TRIES=2 VA_PAGE_CHECK_INTERVAL=0 VA_PAGE_AUTH_WAIT=0
  : >"$DB/auth_down"
  run app_expose
  [ "$status" -ne 0 ]
  grep -qF 'mariadb: refusing to expose, the password check does not answer' "$INSTALL_LOG"
  mv "$DB/auth_down" "$NET/page_open"
  run app_expose
  [ "$status" -ne 0 ]
  grep -qF 'mariadb: refusing to expose, the server page does not enforce its login' "$INSTALL_LOG"
  [ ! -e "$DATA/exposed" ]
  [ ! -e "$(p /var/lib/vps-apps/site-mode)" ]
  [ "$(cat "$NET/page")" != expose ]
  refute_grep -q 'compose.expose.yml' "$STUB_TMP/docker.log"
  [ ! -e "$(p /etc/vps-apps/open-ports)" ]
}

@test "app_expose refuses without a valid server address or a recorded password, before it touches the stack" {
  ready_to_expose
  VA_IP=not-an-ip run app_expose
  [ "$status" -ne 0 ]
  grep -qF 'mariadb: refusing to expose, no valid server address' "$INSTALL_LOG"
  sed -i 's/^Password: .*/Password: x/' "$CRED"
  run app_expose
  [ "$status" -ne 0 ]
  grep -qF 'mariadb: refusing to expose, no generated admin password in the credentials file' "$INSTALL_LOG"
  refute_grep -q 'compose' "$STUB_TMP/docker.log"
  [ ! -e "$DATA/exposed" ]
}

@test "a retry after a failure half way ends in the same state as a clean run" {
  ready_to_expose
  : >"$NET/tls_fail"
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(stack_state)" = "$BACK_TO_SETUP" ]
  mv "$NET/tls_fail" "$BATS_TEST_TMPDIR/tls_fail.moved"
  app_expose
  [ "$(stack_state)" = "$EXPOSED" ]
  cmp "$(caddy_crt acme-v02.api.letsencrypt.org-directory)" "$DATA/tls/server.crt"
}

@test "an earlier run's 3306 stays listed through a failure, with nothing published, and is never listed twice" {
  ready_to_expose
  mkdir -p "$(p /etc/vps-apps)"
  printf '8443/tcp\n3306/tcp\n' >"$(p /etc/vps-apps/open-ports)"
  : >"$NET/plain_in"
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(cat "$(p /etc/vps-apps/open-ports)")" = $'8443/tcp\n3306/tcp' ]
  [ "$(cat "$NET/mariadb")" = setup ]
  mv "$NET/plain_in" "$BATS_TEST_TMPDIR/plain_in.moved"
  app_expose
  [ "$(cat "$(p /etc/vps-apps/open-ports)")" = $'8443/tcp\n3306/tcp' ]
  [ "$(cat "$NET/mariadb") $(cat "$NET/page")" = "expose expose" ]
  [ -e "$DATA/exposed" ]
}

# fake_https: curl as a browser on https://<host> through the proxy: /_server/ sends to the login
# (303) and /_server/login is the form; NET/https_open makes /_server/ show a page without a session.
fake_https() {
  curl() {
    printf '%s\n' "$*" >>"$STUB_TMP/curl.log"
    case " $* " in
      *" --resolve db.example.com:443:127.0.0.1 https://db.example.com/_server/ ")
        if [ -e "$NET/https_open" ]; then
          printf 'HTTP/2 200\r\n\r\n'
        else
          printf 'HTTP/2 303\r\nlocation: /_server/login\r\n\r\n'
        fi
        ;;
      *" --resolve db.example.com:443:127.0.0.1 https://db.example.com/_server/login ")
        printf '<form method="post" action="/_server/login"><input name="password" type="password"></form>'
        ;;
      *) return 7 ;;
    esac
  }
}

@test "app_ready_check needs the page login over HTTPS and the TLS login" {
  ready_to_expose
  app_expose
  fake_https
  app_ready_check
  grep -qF 'https://db.example.com/_server/login' "$STUB_TMP/curl.log"
  [ "$(grep -c ' --ssl-verify-server-cert ' "$STUB_TMP/docker.log")" -eq 2 ]
  : >"$NET/https_open"
  run app_ready_check
  [ "$status" -ne 0 ]
  mv "$NET/https_open" "$DB/auth_down"
  run app_ready_check
  [ "$status" -ne 0 ]
  mv "$DB/auth_down" "$NET/tls_fail"
  run app_ready_check
  [ "$status" -ne 0 ]
  mv "$NET/tls_fail" "$BATS_TEST_TMPDIR/tls_fail.moved"
  echo setup >"$NET/mariadb"
  run app_ready_check
  [ "$status" -ne 0 ]
  echo expose >"$NET/mariadb"
  app_ready_check
}

@test "app_domain_added updates VA_SITE_ADDRS and recreates the page only" {
  ready_to_expose
  app_expose
  mkdir -p "$(p /etc/vps-apps)"
  printf 'db.example.org\n' >"$(p /etc/vps-apps/domains)"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
  before="$(tls_state)"
  sql_before="$(cat "$DB/sql")"
  : >"$STUB_TMP/docker.log"
  app_domain_added db.example.org
  grep -qxF 'VA_SITE_ADDRS="db.example.com db.example.org"' "$DATA/.env"
  [ "$(grep -v '^VA_SITE_ADDRS=' "$DATA/.env")" = "$(grep -v '^VA_SITE_ADDRS=' "$BATS_TEST_TMPDIR/env.before")" ]
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  # One compose call: the page, recreated with the expose file. MariaDB is not restarted, and
  # the certificate is not touched.
  [ "$(cat "$STUB_TMP/docker.log")" = "$(compose_line expose 'up -d page')" ]
  [ "$(tls_state)" = "$before" ]
  [ "$(cat "$DB/sql")" = "$sql_before" ]
}

# --- The server page ---------------------------------------------------------------------------

teardown() {
  if [ -n "${PAGE_PID:-}" ]; then
    kill "$PAGE_PID" 2>/dev/null || true
    wait "$PAGE_PID" 2>/dev/null || true
  fi
  stop_auth
}

# real_curl: the system curl (the stub is first on PATH).
real_curl() {
  local d
  while IFS= read -r d; do
    [ "$d" = "$BATS_TEST_DIRNAME/stubs" ] && continue
    [ -x "$d/curl" ] && { "$d/curl" "$@"; return; }
  done < <(tr ':' '\n' <<<"$PATH")
  return 127
}

py_class() {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  run bash -c 'cd "$1" && python3 -B -m unittest "$2"' _ "$ROOT_DIR/tests/py" "$1"
  [ "$status" -eq 0 ] || printf '%s\n' "$output"
  [ "$status" -eq 0 ]
}

@test "page.py: after the login it shows the connection details, the password behind a show control, and examples that read it from the environment" {
  py_class test_mariadb_page.WhatItShows
}

@test "page.py: Make a new password asks to confirm, then drops one empty request and shows it waiting" {
  py_class test_mariadb_page.TheNewPassword
}

@test "the real page, after a login with the root password, shows the password and the name the install recorded" {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  app_prepare
  pw="$(mariadb_password)"
  printf '2027-03-01\n' >"$DATA/page-status/cert-expiry"
  start_auth "$(p /run/vps-apps-auth/auth.sock)"
  PAGE_LOG="$BATS_TEST_TMPDIR/page.log"
  MARIADB_PAGE_PASSWORD="$DATA/page-key/password" MARIADB_PAGE_STATUS_DIR="$DATA/page-status" \
    MARIADB_PAGE_INBOX="$(p /run/vps-apps-mariadb/inbox)" MARIADB_PAGE_BIND=127.0.0.1 MARIADB_PAGE_PORT=0 \
    PAGE_AUTH_SOCKET="$(p /run/vps-apps-auth/auth.sock)" python3 -I "$APP_DIR/page.py" 2>"$PAGE_LOG" 3>&- &
  PAGE_PID=$!
  wait_listening "$PAGE_LOG"
  PAGE_URL="http://127.0.0.1:$PAGE_PORT"
  # Asked on an extra domain, it still names the server's own name.
  PAGE_HOST=db.example.org
  head="$(real_curl -sS -D - -o /dev/null -H "Host: $PAGE_HOST" "$PAGE_URL/_server/")"
  [[ "$head" == "HTTP/1.0 303 "* ]]
  page_login "$PAGE_URL" /_server
  [ "$LOGIN_CODE" = 303 ]
  real_curl -sS -o "$BATS_TEST_TMPDIR/page.html" -b "$COOKIE" -H "Host: $PAGE_HOST" "$PAGE_URL/_server/"
  grep -qF "<code id=\"password\">$pw</code>" "$BATS_TEST_TMPDIR/page.html"
  grep -qF '<code id="host">db.example.com</code>' "$BATS_TEST_TMPDIR/page.html"
  grep -qF '2027-03-01' "$BATS_TEST_TMPDIR/page.html"
  refute_grep -qF 'db.example.org:3306' "$BATS_TEST_TMPDIR/page.html"
  refute_grep -qF "$pw" "$PAGE_LOG" "$BATS_TEST_TMPDIR/auth.log"
}

# --- A new password (newpass.sh and its units) --------------------------------------------------

# exposed_mariadb: installed and exposed, admin's recorded password in force; OLD is it. The
# logs start empty.
exposed_mariadb() {
  ready_to_expose
  app_expose
  OLD="$(mariadb_password)"
  PENDING="$DATA/password.pending"
  : >"$STUB_TMP/docker.log"
  : >"$STUB_TMP/calls.log"
  : >"$DB/sql"
  : >"$DB/login_pw"
  : >"$NET/run_pw"
}

# new_pass_request: what the page leaves in the inbox, as the page user (the test's own uid).
new_pass_request() {
  (
    umask 077
    : >"$(p /run/vps-apps-mariadb/inbox)/request"
  )
}

# trace_writes: every write_atomic and page_install_file, logged with its target in order with the
# docker calls, then run.
trace_writes() {
  eval "traced_$(declare -f write_atomic)"
  eval "traced_$(declare -f page_install_file)"
  write_atomic() {
    printf 'write %s\n' "$1" >>"$STUB_TMP/docker.log"
    traced_write_atomic "$@"
  }
  page_install_file() {
    printf 'write %s\n' "$1" >>"$STUB_TMP/docker.log"
    traced_page_install_file "$@"
  }
}

# pending_is <password>: the pending file, 0600, with the password alone.
pending_is() {
  printf '%s\n' "$1" >"$PENDING"
  chmod 0600 "$PENDING"
}

DONE_MSG='The new password is in force. Apps still connected keep their session; give the others the new password.'
FAILED_MSG='The password was not changed. The old one still works.'

@test "a new password: pending written first, ALTER USER over the socket, new proved over TLS, old refused, then the credentials and page copy rewritten and pending removed" {
  exposed_mariadb
  trace_writes
  new_pass_request
  run mariadb_newpass_request
  [ "$status" -eq 0 ]
  new="$(mariadb_password)"
  [[ "$new" =~ ^[0-9a-f]{64}$ ]]
  [ "$new" != "$OLD" ]
  [ "$(cat "$DB/admin_pw")" = "$new" ]
  [ "$(cat "$DATA/page-key/password")" = "$new" ]
  [ "$(stat -c %a "$CRED")" = 600 ]
  [ "$(stat -c %a "$DATA/page-key/password")" = 640 ]
  grep -qxF "Connection string: mysql://admin:$new@db.example.com:3306/app?ssl-mode=VERIFY_IDENTITY" "$CRED"
  [ ! -e "$PENDING" ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = done ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$DONE_MSG" ]
  [ -z "$(ls -A "$(p /run/vps-apps-mariadb/inbox)")" ]
  # In this order: the pending file, the ALTER USER as root over the socket, the TLS login
  # with the new password, the TLS login with the old one, then the credentials and the page copy.
  pending="$(line_is "write $PENDING")"
  alter="$(line_of " exec -T mariadb $ROOT_CLIENT")"
  tls_new="$(grep -n ' --ssl-verify-server-cert ' "$STUB_TMP/docker.log" | sed -n 1p | cut -d: -f1)"
  tls_old="$(grep -n ' --ssl-verify-server-cert ' "$STUB_TMP/docker.log" | sed -n 2p | cut -d: -f1)"
  cred="$(line_is "write $CRED")"
  copy="$(line_is "write $DATA/page-key/password")"
  [ "$pending" -gt 0 ] && [ "$pending" -lt "$alter" ] && [ "$alter" -lt "$tls_new" ] && [ "$tls_new" -lt "$tls_old" ]
  [ "$tls_old" -lt "$cred" ] && [ "$cred" -lt "$copy" ]
  [ "$(grep -c ' --ssl-verify-server-cert ' "$STUB_TMP/docker.log")" -eq 2 ]
  [ "$(cat "$NET/run_pw")" = "$(printf '%s\n' "$new" "$OLD")" ]
  # The ALTER USER ran as root over the socket with the query logs off.
  s="$(session_with "IDENTIFIED BY '$new';")"
  [ "$(head -n 1 <<<"$s")" = '--- root' ]
  grep -qxF 'SET SESSION sql_log_off = 1;' <<<"$s"
  for k in "$OLD" "$new"; do
    refute_grep -qF "$k" "$STUB_TMP/docker.log" "$STUB_TMP/calls.log" "$DATA/page-status/status.json"
    [[ "$output" != *"$k"* ]]
  done
}

@test "the new password is not proved: ALTER USER back to the old one, files unchanged, pending removed, status failed" {
  exposed_mariadb
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  cp "$DATA/page-key/password" "$BATS_TEST_TMPDIR/copy"
  : >"$NET/tls_fail"
  new_pass_request
  run mariadb_newpass_request
  [ "$status" -ne 0 ]
  [ "$(cat "$DB/admin_pw")" = "$OLD" ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  cmp "$DATA/page-key/password" "$BATS_TEST_TMPDIR/copy"
  [ ! -e "$PENDING" ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$FAILED_MSG" ]
  # Two password sessions: the new one, then the old one back; the old one proved over the socket.
  [ "$(grep -c "^ALTER USER 'admin'@'%' IDENTIFIED BY " "$DB/sql")" -eq 2 ]
  [ "$(grep "^ALTER USER 'admin'@'%' IDENTIFIED BY " "$DB/sql" | tail -n 1)" = "ALTER USER 'admin'@'%' IDENTIFIED BY '$OLD';" ]
  [ "$(tail -n 1 "$DB/login_pw")" = "$OLD" ]
  [[ "$output" == *"the new password could not be proved"* ]]
  [[ "$output" != *"$OLD"* ]]
}

@test "a new password the old one still opens is not proved, and the old one comes back" {
  exposed_mariadb
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  # MariaDB lets any password in over TLS: the old one is not refused.
  : >"$NET/tls_any"
  new_pass_request
  run mariadb_newpass_request
  [ "$status" -ne 0 ]
  [ "$(cat "$DB/admin_pw")" = "$OLD" ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  [ ! -e "$PENDING" ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$FAILED_MSG" ]
}

@test "the old password failing by a network error does not count as refused" {
  exposed_mariadb
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  new_pass_request
  # The new password gets in; then the server stops answering, so the old one is never refused by
  # its password.
  eval "net_$(declare -f docker)"
  docker() {
    if [[ " $* " == *" --ssl-verify-server-cert "* ]] && [ "$(grep -c ' --ssl-verify-server-cert ' "$STUB_TMP/docker.log")" -ge 1 ]; then
      : >"$NET/tls_down"
    fi
    net_docker "$@"
  }
  run mariadb_newpass_request
  [ "$status" -ne 0 ]
  [ "$(cat "$DB/admin_pw")" = "$OLD" ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
}

@test "the old password cannot be put back: the pending file stays for the next run, and the page says so" {
  exposed_mariadb
  : >"$NET/tls_fail"
  new_pass_request
  # The first password session (the new one) works; every later one fails.
  eval "inner_$(declare -f docker)"
  docker() {
    if [[ " $* " == *" exec -T mariadb $ROOT_CLIENT "* ]] && grep -q "^ALTER USER 'admin'" "$DB/sql"; then
      : >"$DB/pw_sql_fail"
    fi
    inner_docker "$@"
  }
  run mariadb_newpass_request
  [ "$status" -ne 0 ]
  new="$(cat "$DB/admin_pw")"
  [ "$new" != "$OLD" ]
  [ "$(cat "$PENDING")" = "$new" ]
  [ "$(stat -c %a "$PENDING")" = 600 ]
  [ "$(mariadb_password)" = "$OLD" ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
  [[ "$(jq -r .message "$DATA/page-status/status.json")" == "The password was not changed, and the old one could not be put back yet."* ]]
  # The next run makes the files agree with the password that works.
  rm -f "$DB/pw_sql_fail" "$NET/tls_fail"
  eval "$(declare -f inner_docker | sed '1s/^inner_docker/docker/')"
  run mariadb_newpass_recover
  [ "$status" -eq 0 ]
  [ "$(mariadb_password)" = "$new" ]
  [ "$(cat "$DATA/page-key/password")" = "$new" ]
  [ ! -e "$PENDING" ]
}

@test "interrupted after ALTER USER: --recover finds the pending password works and the recorded one does not, and rewrites the files to the pending one" {
  exposed_mariadb
  new="$(printf 'd%.0s' {1..64})"
  pending_is "$new"
  mariadb_set_admin_password "$new"
  mariadb_write_status working "The new password is being set and checked."
  : >"$STUB_TMP/docker.log"
  : >"$DB/sql"
  run mariadb_newpass_recover
  [ "$status" -eq 0 ]
  [ "$(mariadb_password)" = "$new" ]
  [ "$(cat "$DATA/page-key/password")" = "$new" ]
  [ "$(cat "$DB/admin_pw")" = "$new" ]
  [ ! -e "$PENDING" ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = done ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$DONE_MSG" ]
  # Decided over the socket: no password was set, no client went over the network.
  [ ! -s "$DB/sql" ]
  refute_grep -qF ' --ssl' "$STUB_TMP/docker.log"
  [[ "$output" == *"the pending password"* ]]
  for k in "$OLD" "$new"; do
    refute_grep -qF "$k" "$STUB_TMP/docker.log"
    [[ "$output" != *"$k"* ]]
  done
}

@test "interrupted before ALTER USER: --recover finds the recorded password works and drops the pending one" {
  exposed_mariadb
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  new="$(printf 'd%.0s' {1..64})"
  pending_is "$new"
  mariadb_write_status working "The new password is being set and checked."
  run mariadb_newpass_recover
  [ "$status" -eq 0 ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  [ "$(cat "$DATA/page-key/password")" = "$OLD" ]
  [ "$(cat "$DB/admin_pw")" = "$OLD" ]
  [ ! -e "$PENDING" ]
  [ ! -s "$DB/sql" ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$FAILED_MSG" ]
}

@test "--recover when neither the pending nor the recorded password works: admin gets the recorded one again, proved" {
  exposed_mariadb
  new="$(printf 'd%.0s' {1..64})"
  pending_is "$new"
  # A password neither file holds, as after a credentials line that app_prepare had to make again.
  printf 'e%.0s' {1..64} >"$DB/admin_pw"
  run mariadb_newpass_recover
  [ "$status" -eq 0 ]
  [ "$(cat "$DB/admin_pw")" = "$OLD" ]
  [ "$(mariadb_password)" = "$OLD" ]
  [ "$(cat "$DATA/page-key/password")" = "$OLD" ]
  [ ! -e "$PENDING" ]
  [ "$(tail -n 1 "$DB/login_pw")" = "$OLD" ]
  s="$(session_with 'IDENTIFIED BY')"
  grep -qxF 'SET SESSION sql_log_off = 1;' <<<"$s"
  [[ "$output" == *"neither the pending nor the recorded password opens app"* ]]
  [[ "$output" != *"$OLD"* && "$output" != *"$new"* ]]
}

CHANGED_MSG='The password shown here no longer opens the database: it was changed outside this page. Make a new password to get one that works again.'

@test "--recover with no pending file: the recorded password is proved and the page copy follows it" {
  exposed_mariadb
  printf '%s\n' "$(printf 'f%.0s' {1..64})" >"$DATA/page-key/password"
  run mariadb_newpass_recover
  [ "$status" -eq 0 ]
  [ "$(cat "$DATA/page-key/password")" = "$OLD" ]
  [ ! -s "$DB/sql" ]
  # An admin whose password is not the recorded one, with no change of ours in flight, is the
  # customer's own: it is left alone, and so are the files.
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  printf 'e%.0s' {1..64} >"$DB/admin_pw"
  run mariadb_newpass_recover
  [ "$status" -eq 0 ]
  [ "$(cat "$DB/admin_pw")" = "$(printf 'e%.0s' {1..64})" ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  [ "$(cat "$DATA/page-key/password")" = "$OLD" ]
  [ ! -s "$DB/sql" ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$CHANGED_MSG" ]
}

@test "a password the customer set themselves survives every reboot, the page says so, and a new password still works" {
  exposed_mariadb
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  # The customer ran SET PASSWORD in a client: MariaDB has their own password now.
  mine="$(printf '7%.0s' {1..64})"
  printf '%s' "$mine" >"$DB/admin_pw"
  # Two reboots: the check at boot runs as its unit does, newpass.sh --recover.
  for boot in 1 2; do
    run mariadb_newpass_recover
    [ "$status" -eq 0 ]
    [ "$(cat "$DB/admin_pw")" = "$mine" ]
    cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
    refute_grep -qF 'IDENTIFIED BY' "$DB/sql"
    [ "$(jq -r .message "$DATA/page-status/status.json")" = "$CHANGED_MSG" ]
    [[ "$output" == *"changed outside the page, and is left as it is"* ]]
    [[ "$output" != *"$mine"* && "$output" != *"$OLD"* ]]
  done
  # Make a new password: set as root over the socket, proved, and the files follow.
  new_pass_request
  run mariadb_newpass_request
  [ "$status" -eq 0 ]
  new="$(mariadb_password)"
  [ "$new" != "$OLD" ] && [ "$new" != "$mine" ]
  [ "$(cat "$DB/admin_pw")" = "$new" ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$DONE_MSG" ]
}

@test "the warning about a password changed outside the page goes once the recorded one opens app again" {
  exposed_mariadb
  printf 'e%.0s' {1..64} >"$DB/admin_pw"
  mariadb_newpass_recover
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$CHANGED_MSG" ]
  printf '%s' "$OLD" >"$DB/admin_pw"
  mariadb_newpass_recover
  [ "$(jq -r .state "$DATA/page-status/status.json")" = none ]
}

@test "--recover at boot leaves a stack with no MariaDB container, or one stopped on purpose, alone and waits for nothing" {
  exposed_mariadb
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  new="$(printf 'd%.0s' {1..64})"
  pending_is "$new"
  echo 999999 >"$DB/not_ready"
  echo down >"$NET/mariadb"
  SECONDS=0
  run mariadb_newpass_recover
  [ "$status" -eq 0 ]
  [[ "$output" == *"there is no MariaDB container"* ]]
  for state in exited dead paused; do
    echo "$state" >"$DB/container_state"
    run mariadb_newpass_recover
    [ "$status" -eq 0 ]
    [[ "$output" == *"MariaDB is stopped ($state)"* ]]
  done
  # Nothing waited for, nothing checked, nothing changed.
  [ "$SECONDS" -lt 2 ]
  refute_grep -qF 'mariadb-admin' "$STUB_TMP/docker.log"
  [ "$(cat "$PENDING")" = "$new" ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  # A state compose cannot report is not taken for a stopped stack.
  : >"$DB/ps_fail"
  run mariadb_newpass_recover
  [ "$status" -ne 0 ]
  [ "$(cat "$PENDING")" = "$new" ]
  # A container that is starting gets the bounded wait.
  rm -f "$DB/ps_fail"
  echo restarting >"$DB/container_state"
  run mariadb_newpass_recover
  [ "$status" -ne 0 ]
  grep -qF 'mariadb-admin' "$STUB_TMP/docker.log"
}

@test "app_prepare writes the credentials under the new-password lock" {
  command -v flock >/dev/null || skip "no flock on this machine"
  app_prepare
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  flock "$DATA/.newpass.lock" sleep 4 &
  holder=$!
  sleep 0.5
  rm -f "$CRED"
  VA_MARIADB_NEWPASS_LOCK_WAIT=1 run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$CRED" ]
  grep -qF 'mariadb: cannot write the credentials file and the page' "$INSTALL_LOG"
  wait "$holder"
  cp "$BATS_TEST_TMPDIR/cred" "$CRED"
  app_prepare
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
}

@test "--recover before exposure with no pending file leaves the install alone" {
  app_prepare
  app_up_setup
  app_create_admin "$PWF"
  printf 'e%.0s' {1..64} >"$DB/admin_pw"
  : >"$STUB_TMP/docker.log"
  run mariadb_newpass_recover
  [ "$status" -eq 0 ]
  [ ! -s "$STUB_TMP/docker.log" ]
  [ "$(cat "$DB/admin_pw")" = "$(printf 'e%.0s' {1..64})" ]
}

@test "--recover waits, bounded, for MariaDB, then fails without touching anything" {
  exposed_mariadb
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  new="$(printf 'd%.0s' {1..64})"
  pending_is "$new"
  echo 999999 >"$DB/not_ready"
  run mariadb_newpass_recover
  [ "$status" -ne 0 ]
  [ "$(cat "$PENDING")" = "$new" ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  [ ! -s "$DB/sql" ]
  [[ "$output" == *"not ready"* ]]
}

@test "--recover that cannot tell whether a password works changes nothing" {
  exposed_mariadb
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  new="$(printf 'd%.0s' {1..64})"
  pending_is "$new"
  : >"$DB/login_fail"
  run mariadb_newpass_recover
  [ "$status" -ne 0 ]
  [ "$(cat "$PENDING")" = "$new" ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  [ ! -s "$DB/sql" ]
}

@test "a pending file that holds no generated password is dropped" {
  exposed_mariadb
  printf 'not a password\n' >"$PENDING"
  run mariadb_newpass_recover
  [ "$status" -eq 0 ]
  [ ! -e "$PENDING" ]
  [ "$(mariadb_password)" = "$OLD" ]
}

@test "a run with a request first finishes an earlier interrupted change, then makes the new password" {
  exposed_mariadb
  cut="$(printf 'd%.0s' {1..64})"
  pending_is "$cut"
  mariadb_set_admin_password "$cut"
  : >"$NET/run_pw"
  eval "traced_$(declare -f mariadb_write_status)"
  mariadb_write_status() {
    printf '%s\n' "$1" >>"$BATS_TEST_TMPDIR/states"
    traced_mariadb_write_status "$@"
  }
  new_pass_request
  run mariadb_newpass_request
  [ "$status" -eq 0 ]
  new="$(mariadb_password)"
  [ "$new" != "$cut" ] && [ "$new" != "$OLD" ]
  [ "$(cat "$DB/admin_pw")" = "$new" ]
  [ ! -e "$PENDING" ]
  # Settling the cut change wrote its own "done"; the page shows this change in progress again
  # until it ends, so no second request is asked for from a "done" page meanwhile.
  [ "$(paste -sd' ' "$BATS_TEST_TMPDIR/states")" = "working done working done" ]
  # The old password proved refused is the one that was in force: the cut run's.
  [ "$(cat "$NET/run_pw")" = "$(printf '%s\n' "$new" "$cut")" ]
}

@test "the password never appears in argv" {
  exposed_mariadb
  new_pass_request
  mariadb_newpass_request
  new="$(mariadb_password)"
  cut="$(printf 'd%.0s' {1..64})"
  pending_is "$cut"
  printf 'e%.0s' {1..64} >"$DB/admin_pw"
  mariadb_newpass_recover
  : >"$NET/tls_fail"
  new_pass_request
  mariadb_newpass_request || true
  # Every docker call (compose exec, the one-off clients) and every recorded command line.
  [ -s "$STUB_TMP/docker.log" ]
  for k in "$OLD" "$new" "$cut"; do
    refute_grep -qF "$k" "$STUB_TMP/docker.log" "$STUB_TMP/calls.log" "$DATA/page-status/status.json"
    [ ! -e "$INSTALL_LOG" ] || refute_grep -qF "$k" "$INSTALL_LOG"
  done
  # The passwords reached the clients through MYSQL_PWD, named on their command lines only.
  grep -qF ' -e MYSQL_PWD ' "$STUB_TMP/docker.log"
}

@test "a request that is not an empty file of the page user is dropped without a new password" {
  exposed_mariadb
  inbox="$(p /run/vps-apps-mariadb/inbox)"
  for kind in symlink dir big hardlink other-user; do
    rm -rf "${inbox:?}/request" "$BATS_TEST_TMPDIR/target"
    case "$kind" in
      symlink) : >"$BATS_TEST_TMPDIR/target" && ln -s "$BATS_TEST_TMPDIR/target" "$inbox/request" ;;
      dir) mkdir "$inbox/request" ;;
      big) head -c 65 /dev/zero >"$inbox/request" ;;
      hardlink) : >"$BATS_TEST_TMPDIR/target" && ln "$BATS_TEST_TMPDIR/target" "$inbox/request" ;;
      other-user) new_pass_request ;;
    esac
    if [ "$kind" = other-user ]; then
      id() {
        if [ "$#" -eq 2 ] && [ "$1" = -u ] && [ "$2" = vps-apps-page ]; then echo 12345; return 0; fi
        command id "$@"
      }
    fi
    run mariadb_newpass_request
    [ "$status" -ne 0 ] || { echo "taken: $kind"; return 1; }
    [ ! -e "$inbox/request" ] && [ ! -L "$inbox/request" ]
    [ "$(mariadb_password)" = "$OLD" ]
    [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
  done
  # No password session ran, and nothing is left in the work directory.
  [ ! -s "$DB/sql" ]
  [ -z "$(ls -A "$(p /run/vps-apps-mariadb/work)")" ]
}

@test "no request: nothing changes" {
  exposed_mariadb
  cp "$DATA/page-status/status.json" "$BATS_TEST_TMPDIR/before"
  run mariadb_newpass_request
  [ "$status" -eq 0 ]
  cmp "$DATA/page-status/status.json" "$BATS_TEST_TMPDIR/before"
  [ ! -s "$STUB_TMP/docker.log" ]
}

@test "before exposure a request changes nothing and says so" {
  app_prepare
  app_up_setup
  app_create_admin "$PWF"
  pw="$(mariadb_password)"
  : >"$DB/sql"
  new_pass_request
  run mariadb_newpass_request
  [ "$status" -ne 0 ]
  [ "$(mariadb_password)" = "$pw" ]
  [ ! -s "$DB/sql" ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
}

@test "one change at a time: a request that comes while another run holds the lock waits for it" {
  command -v flock >/dev/null || skip "no flock on this machine"
  exposed_mariadb
  new_pass_request
  : >>"$DATA/.newpass.lock"
  flock "$DATA/.newpass.lock" sleep 4 &
  holder=$!
  sleep 0.5
  VA_MARIADB_NEWPASS_LOCK_WAIT=1 run mariadb_newpass_request
  [ "$status" -ne 0 ]
  # The request is left for the run after the one that holds the lock; nothing changed.
  [ -e "$(p /run/vps-apps-mariadb/inbox)/request" ]
  [ "$(mariadb_password)" = "$OLD" ]
  [ ! -s "$DB/sql" ]
  wait "$holder"
  run mariadb_newpass_request
  [ "$status" -eq 0 ]
  [ "$(mariadb_password)" != "$OLD" ]
  # By default a run waits 300 seconds for the lock, well inside the units' 10 minute timeout.
  grep -qF 'flock -w "${VA_MARIADB_NEWPASS_LOCK_WAIT:-300}" 8' "$APP_DIR/app.sh"
  grep -qxF 'TimeoutStartSec=10min' "$(p /etc/systemd/system/vps-apps-mariadb-newpass.service)"
}

@test "a run that dies while working leaves the status failed, not working" {
  exposed_mariadb
  mariadb_write_status working "The new password is being set and checked."
  mariadb_newpass_interrupted
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "Setting the new password was interrupted. Make a new password again." ]
  mariadb_write_status done "$DONE_MSG"
  mariadb_newpass_interrupted
  [ "$(jq -r .state "$DATA/page-status/status.json")" = done ]
}

@test "--recover at boot marks a run that was cut before it wrote its pending file as failed" {
  exposed_mariadb
  mariadb_write_status working "The new password is being set and checked."
  run mariadb_newpass_recover
  [ "$status" -eq 0 ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
}

@test "the new-password units: the path unit on the inbox, its service, and the recovery at boot; needrestart has a decision for both services" {
  app_prepare
  path="$(p /etc/systemd/system/vps-apps-mariadb-newpass.path)"
  svc="$(p /etc/systemd/system/vps-apps-mariadb-newpass.service)"
  rec="$(p /etc/systemd/system/vps-apps-mariadb-recover.service)"
  grep -qxF 'PathExists=/run/vps-apps-mariadb/inbox/request' "$path"
  grep -qxF 'Unit=vps-apps-mariadb-newpass.service' "$path"
  grep -qxF 'WantedBy=multi-user.target' "$path"
  grep -qxF 'Type=oneshot' "$svc"
  grep -qxF 'After=docker.service' "$svc"
  grep -qxF 'ExecStart=/bin/bash /opt/vps-apps/current/apps/mariadb/newpass.sh' "$svc"
  grep -qxF 'Environment=TMPDIR=/run/vps-apps-mariadb/work' "$svc"
  grep -qxF 'UMask=0077' "$svc"
  refute_grep -q '^User=' "$svc"
  # Started by the path unit only.
  refute_grep -q '^\[Install\]' "$svc"
  grep -qxF 'Type=oneshot' "$rec"
  grep -qxF 'After=docker.service' "$rec"
  grep -qxF 'ExecStart=/bin/bash /opt/vps-apps/current/apps/mariadb/newpass.sh --recover' "$rec"
  grep -qxF 'UMask=0077' "$rec"
  grep -qxF 'WantedBy=multi-user.target' "$rec"
  refute_grep -q '^User=' "$rec"
  for f in "$path" "$svc" "$rec"; do [ "$(stat -c %a "$f")" = 644 ]; done
  grep -qxF 'enable --now vps-apps-mariadb-newpass.path' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable vps-apps-mariadb-recover.service' "$STUB_TMP/systemctl.log"
  refute_grep -qF 'enable --now vps-apps-mariadb-recover.service' "$STUB_TMP/systemctl.log"
  grep -qF '$nrconf{override_rc}->{qr(^vps-apps-mariadb-newpass\.service$)} = 0;' "$ROOT_DIR/base/files/needrestart-vps-apps.conf"
  grep -qF '$nrconf{override_rc}->{qr(^vps-apps-mariadb-recover\.service$)} = 0;' "$ROOT_DIR/base/files/needrestart-vps-apps.conf"
  [ -x "$APP_DIR/newpass.sh" ] || [ "$(git -C "$ROOT_DIR" ls-files -s apps/mariadb/newpass.sh | cut -d' ' -f1)" = 100755 ]
}

@test "newpass.sh runs only on a MariaDB server; with no request it exits 0, and it takes --recover and nothing else" {
  mkdir -p "$(p /etc/vps-apps)"
  printf 'APP=qdrant\nVA_HOST=db.example.com\nVA_IP=203.0.113.10\n' >"$(p /etc/vps-apps/app.env)"
  run bash "$APP_DIR/newpass.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"mariadb is not the app installed on this server"* ]]
  printf 'APP=mariadb\nVA_HOST=db.example.com\nVA_IP=203.0.113.10\n' >"$(p /etc/vps-apps/app.env)"
  app_prepare
  run bash "$APP_DIR/newpass.sh"
  [ "$status" -eq 0 ]
  run bash "$APP_DIR/newpass.sh" --other
  [ "$status" -eq 2 ]
  # Not exposed and nothing pending: the boot check has nothing to do.
  run bash "$APP_DIR/newpass.sh" --recover
  [ "$status" -eq 0 ]
}

# --- rc status, rc update -----------------------------------------------------------------------

@test "app_status: the certificate's expiry, a warning under 14 days, and an expired one said plainly" {
  run app_status
  [ "$status" -eq 0 ]
  [ "$output" = "TLS certificate: not installed yet" ]
  make_pair "$DATA/tls" server 30 db.example.com
  run app_status
  [ "$output" = "TLS certificate: valid until $(end_date "$DATA/tls/server.crt")" ]
  make_pair "$DATA/tls" server 1 db.example.com
  run app_status
  [ "$(sed -n 2p <<<"$output")" = "Warning: the certificate expires in 1 day; check that the server's name still points here." ]
  expired_pair "$DATA/tls" server
  run app_status
  [ "$status" -eq 0 ]
  [ "$(sed -n 1p <<<"$output")" = "TLS certificate: expired on 2020-02-01" ]
  [ "$(sed -n 2p <<<"$output")" = "Warning: MariaDB serves an expired certificate; check that the server's name still points here." ]
}

# fake_images: on top of fake_net's docker, images by digest: IMG/<hex> holds the MARIADB_VERSION
# of an image the registry serves (as the official image sets it, for example 1:12.3.4+maria~ubu2404),
# IMG/<hex>.local marks one on the server. "image inspect" (with --format, the image config's Env)
# answers for an image on the server only, and "pull -q" puts a registry image on the server.
fake_images() {
  IMG="$BATS_TEST_TMPDIR/images"
  mkdir -p "$IMG"
  eval "fake_images_$(declare -f docker)"
  docker() {
    local ref hex
    if [ "${1:-} ${2:-}" = "image inspect" ] || [ "${1:-} ${2:-}" = "pull -q" ]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      ref="${*: -1}"
      hex="${ref##*@sha256:}"
      if [ "$1" = pull ]; then
        [ -f "$IMG/$hex" ] || return 1
        : >"$IMG/$hex.local"
        return 0
      fi
      [ -f "$IMG/$hex.local" ] || return 1
      [[ "$*" != *Config.Env* ]] || printf 'PATH=/usr/bin\nGOSU_VERSION=1.17\nMARIADB_VERSION=%s\n\n' "$(cat "$IMG/$hex")"
      return 0
    fi
    fake_images_docker "$@"
  }
}

# update_server <running version> <newest version>: the .env pinned to an older image of the tag
# that is on the server, and the registry's newest digest of the tag, each with its MARIADB_VERSION
# ("" for the newest: an image the registry does not serve).
update_server() {
  # One fake_images for the whole test: it wraps the docker it finds.
  [ -n "${IMG:-}" ] || fake_images
  config_env
  OLD="$(digest_of old-image)"
  NEW="$(digest_of "$VA_MARIADB_IMAGE_REF")"
  sed -i "s|^MARIADB_IMAGE=.*|MARIADB_IMAGE=mariadb@sha256:$OLD|" "$DATA/.env"
  printf '%s\n' "$1" >"$IMG/$OLD"
  : >"$IMG/$OLD.local"
  [ -z "$2" ] || printf '%s\n' "$2" >"$IMG/$NEW"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
  : >"$STUB_TMP/docker.log"
}

@test "mariadb_image_line reads the release line from the image's MARIADB_VERSION, with or without an epoch" {
  fake_images
  img="mariadb@sha256:$(digest_of x)"
  for v in '1:12.3.4+maria~ubu2404' '12.3.4' '1:12.3.10+maria~ubu2404'; do
    printf '%s\n' "$v" >"$IMG/$(digest_of x)"
    : >"$IMG/$(digest_of x).local"
    [ "$(mariadb_image_line "$img")" = 12.3 ]
  done
  printf '1:11.8.5+maria~ubu2404\n' >"$IMG/$(digest_of x)"
  [ "$(mariadb_image_line "$img")" = 11.8 ]
  for v in 'twelve' '12' ''; do
    printf '%s\n' "$v" >"$IMG/$(digest_of x)"
    run mariadb_image_line "$img"
    [ "$status" -ne 0 ]
    [ -z "$output" ]
  done
  # Only an image pinned by digest is looked at.
  run mariadb_image_line mariadb:12.3
  [ "$status" -ne 0 ]
}

@test "app_update_env moves MariaDB to the tag's newest digest when it is the same 12.3 release line" {
  update_server '1:12.3.4+maria~ubu2404' '1:12.3.5+maria~ubu2404'
  out="$BATS_TEST_TMPDIR/out"
  run app_update_env "$DATA/.env" "$out"
  [ "$status" -eq 0 ]
  grep -qxF "MARIADB_IMAGE=mariadb@sha256:$NEW" "$out"
  grep -qxF "MARIADB_IMAGE_REF=$VA_MARIADB_IMAGE_REF" "$out"
  grep -qxF "PAGE_IMAGE=python@sha256:$(digest_of python:3.14-alpine)" "$out"
  [[ "$output" == *"still MariaDB 12.3"* ]]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
  # The candidate is pulled by digest to be looked at.
  grep -qxF "pull -q mariadb@sha256:$NEW" "$STUB_TMP/docker.log"
}

@test "app_update_env refuses, and the .env stays, when the tag's newest digest is another release line" {
  for pair in '1:12.3.4+maria~ubu2404 1:12.4.1+maria~ubu2404' '1:12.3.4+maria~ubu2404 1:13.0.1+maria~ubu2404' \
    '1:11.8.5+maria~ubu2404 1:11.8.6+maria~ubu2404'; do
    update_server "${pair% *}" "${pair#* }"
    run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 1 ]
    [[ "$output" == *"nothing changed"* ]]
    [[ "$output" == *"rc update stays on MariaDB 12.3"* ]]
    [[ "$output" == *"backup (mariadb-dump) first"* ]]
    cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
  done
  grep -qF "the newest mariadb:12.3 is MariaDB 12.4, and this server runs MariaDB 12.3" "$INSTALL_LOG"
  grep -qF "is MariaDB 13.0" "$INSTALL_LOG"
}

@test "app_update_env refuses when it cannot tell the release line of either image" {
  update_server '1:12.3.4+maria~ubu2404' ""
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"nothing changed"* ]]
  printf 'x\n' >"$IMG/$NEW"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  # The running image is gone from the server and from the registry.
  printf '1:12.3.5+maria~ubu2404\n' >"$IMG/$NEW"
  rm -f "${IMG:?}/${OLD:?}" "${IMG:?}/${OLD:?}.local"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot tell the MariaDB release line of the image this server runs"* ]]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
}

@test "app_update_env with the tag still on the running digest checks nothing and keeps it" {
  fake_images
  config_env
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qxF "MARIADB_IMAGE=mariadb@sha256:$(digest_of "$VA_MARIADB_IMAGE_REF")" "$BATS_TEST_TMPDIR/out"
  refute_grep -qE '^(pull|image inspect|run) ' "$STUB_TMP/docker.log"
}

# unit_files: the six units with their inode, mtime and mode, to tell a write.
unit_files() {
  local u
  for u in cert.service cert.timer cert-boot.timer newpass.path newpass.service recover.service; do
    stat -c '%n %i %Y %a' "$(p "/etc/systemd/system/vps-apps-mariadb-$u")" || return 1
  done
}

@test "app_update_host on a server without the units writes and enables them, and leaves the password and the account alone" {
  ready_to_expose
  app_expose
  for u in cert.service cert.timer cert-boot.timer newpass.path newpass.service recover.service; do
    rm -f "$(p "/etc/systemd/system/vps-apps-mariadb-$u")"
  done
  printf 'old.example.com\n' >"$DATA/page-status/host"
  cp "$CRED" "$BATS_TEST_TMPDIR/cred.before"
  cp "$DATA/page-key/password" "$BATS_TEST_TMPDIR/copy.before"
  : >"$STUB_TMP/systemctl.log"
  : >"$DB/sql"
  app_update_host
  unit_files >/dev/null
  grep -qxF 'daemon-reload' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-mariadb-cert.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-mariadb-cert-boot.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-mariadb-newpass.path' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable vps-apps-mariadb-recover.service' "$STUB_TMP/systemctl.log"
  # The page's files follow the server's name.
  [ "$(cat "$DATA/page-status/host")" = db.example.com ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred.before"
  cmp "$DATA/page-key/password" "$BATS_TEST_TMPDIR/copy.before"
  [ ! -s "$DB/sql" ]
}

@test "app_update_host closes a data directory an older release left open: root's, 0700, so no account on the host reaches tls/" {
  ready_to_expose
  app_expose
  # As a release before the data directory was closed left it.
  chmod 0755 "$DATA"
  : >"$STUB_TMP/calls.log"
  app_update_host
  [ "$(stat -c %a "$DATA")" = 700 ]
  grep -qxF "chown root:root $DATA" "$STUB_TMP/calls.log"
}

@test "app_update_host on a server that has the units, enabled, changes none of them" {
  ready_to_expose
  app_expose
  before="$(unit_files)"
  # The page's shared password check reloads systemd on every run (page_auth_prepare): that many
  # reloads, and no more.
  : >"$STUB_TMP/systemctl.log"
  mariadb_prepare_page
  shared="$(grep -cx daemon-reload "$STUB_TMP/systemctl.log" || true)"
  : >"$STUB_TMP/systemctl.log"
  : >"$DB/sql"
  sleep 1
  app_update_host
  [ "$(unit_files)" = "$before" ]
  [ "$(grep -cx daemon-reload "$STUB_TMP/systemctl.log" || true)" -eq "$shared" ]
  refute_grep -qE '^enable .*vps-apps-mariadb' "$STUB_TMP/systemctl.log"
  # The certificate in tls/ is the proxy's already: nothing to reload.
  [ "$(reloads)" -eq 0 ]
}

@test "app_update_host replaces the units an older release wrote, reloads systemd and keeps the timers enabled" {
  ready_to_expose
  app_expose
  svc="$(p /etc/systemd/system/vps-apps-mariadb-cert.service)"
  timer="$(p /etc/systemd/system/vps-apps-mariadb-cert.timer)"
  boot="$(p /etc/systemd/system/vps-apps-mariadb-cert-boot.timer)"
  # The units as the first release wrote them: the run after boot on the calendar timer, under its
  # random delay; no boot timer; a run without a certificate yet counted as a failure.
  sed -i 's/^Persistent=true$/OnBootSec=2min\nPersistent=true/' "$timer"
  sed -i '/^SuccessExitStatus=/d' "$svc"
  rm -f "$boot"
  : >"$STUB_TMP/systemctl.log"
  sleep 1
  app_update_host
  refute_grep -q '^OnBootSec=' "$timer"
  grep -qxF 'OnBootSec=2min' "$boot"
  grep -qxF 'SuccessExitStatus=75' "$svc"
  [ "$(stat -c %a "$timer")" = 644 ]
  [ "$(stat -c %a "$boot")" = 644 ]
  # systemd is reloaded so it takes the new text, and both timers are enabled.
  grep -qxF 'daemon-reload' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-mariadb-cert.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-mariadb-cert-boot.timer' "$STUB_TMP/systemctl.log"
}

@test "app_update_host enables a unit that is there but not enabled, and reloads systemd when it still needs it" {
  ready_to_expose
  systemctl() {
    printf '%s\n' "$*" >>"$STUB_TMP/systemctl.log"
    case "$*" in
      "is-enabled --quiet vps-apps-mariadb-recover.service") return 1 ;;
      "show --property=NeedDaemonReload --value vps-apps-mariadb-cert.service") echo yes ;;
    esac
    return 0
  }
  : >"$STUB_TMP/systemctl.log"
  app_update_host
  grep -qxF 'daemon-reload' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-mariadb-cert.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable vps-apps-mariadb-recover.service' "$STUB_TMP/systemctl.log"
}

@test "app_update_host enables the boot timer when it is there but not enabled" {
  ready_to_expose
  app_expose
  systemctl() {
    printf '%s\n' "$*" >>"$STUB_TMP/systemctl.log"
    [ "$*" != "is-enabled --quiet vps-apps-mariadb-cert-boot.timer" ] || return 1
    return 0
  }
  : >"$STUB_TMP/systemctl.log"
  app_update_host
  grep -qxF 'enable --now vps-apps-mariadb-cert-boot.timer' "$STUB_TMP/systemctl.log"
}

@test "app_update_check: the page's login over HTTPS and a TLS login, retried; a page that shows anything without a session is stopped" {
  ready_to_expose
  app_expose
  fake_https
  export VA_PAGE_CHECK_TRIES=2 VA_PAGE_CHECK_INTERVAL=0
  app_update_check
  grep -qF 'https://db.example.com/_server/login' "$STUB_TMP/curl.log"
  grep -qF ' --ssl-verify-server-cert ' "$STUB_TMP/docker.log"
  : >"$NET/https_open"
  : >"$STUB_TMP/docker.log"
  run app_update_check
  [ "$status" -ne 0 ]
  grep -qE ' stop page$' "$STUB_TMP/docker.log"
}

@test "app_update_check: MariaDB that does not answer over TLS fails it and leaves the page up" {
  ready_to_expose
  app_expose
  fake_https
  export VA_PAGE_CHECK_TRIES=2 VA_PAGE_CHECK_INTERVAL=0
  : >"$NET/tls_down"
  : >"$STUB_TMP/docker.log"
  run app_update_check
  [ "$status" -ne 0 ]
  refute_grep -qE ' stop page$' "$STUB_TMP/docker.log"
  grep -qF 'does not answer over TLS' "$INSTALL_LOG"
}

@test "app_update_check passes when the customer changed admin's password outside the page: MariaDB refusing it over verified TLS proves TLS" {
  ready_to_expose
  app_expose
  fake_https
  export VA_PAGE_CHECK_TRIES=2 VA_PAGE_CHECK_INTERVAL=0
  printf '%s' "$(printf 'c%.0s' $(seq 64))" >"$DB/admin_pw"
  app_update_check
  grep -qF ' --ssl-verify-server-cert ' "$STUB_TMP/docker.log"
}

# The answers the mariadb client gives before any password when TLS cannot be trusted or is not
# there, as the 12.3.4 client prints them with --ssl-verify-server-cert and --ssl-ca: a certificate
# no CA in the bundle issued, one for another name, an expired one, and a server without TLS.
TLS_ERRORS=(
  'ERROR 2026 (HY000): TLS/SSL error: unable to get local issuer certificate'
  'ERROR 2026 (HY000): TLS/SSL error: Hostname verification failed'
  'ERROR 2026 (HY000): TLS/SSL error: certificate has expired'
  'ERROR 2026 (HY000): TLS/SSL error: SSL is required, but the server does not support it'
)

@test "app_update_check and app_restart_check fail on every TLS error before the password, with the recorded password and with one the customer set" {
  ready_to_expose
  app_expose
  fake_https
  export VA_PAGE_CHECK_TRIES=2 VA_PAGE_CHECK_INTERVAL=0
  recorded="$(cat "$DB/admin_pw")"
  for pw in "$recorded" "$(printf 'c%.0s' $(seq 64))"; do
    printf '%s' "$pw" >"$DB/admin_pw"
    for e in "${TLS_ERRORS[@]}"; do
      printf '%s\n' "$e" >"$NET/tls_badcert"
      run app_update_check
      [ "$status" -ne 0 ]
      grep -qF "$e" "$INSTALL_LOG"
      run app_restart_check
      [ "$status" -ne 0 ]
    done
    rm -f "$NET/tls_badcert"
    app_update_check
    app_restart_check
  done
  # No certificate in tls/: the fake answers that server without TLS, before any password.
  rm -f "$DATA/tls/server.crt"
  run app_update_check
  [ "$status" -ne 0 ]
  run app_restart_check
  [ "$status" -ne 0 ]
}

@test "app_update_check runs the TLS client once per try and logs the reason of the last one" {
  ready_to_expose
  app_expose
  fake_https
  export VA_PAGE_CHECK_TRIES=3 VA_PAGE_CHECK_INTERVAL=0
  printf '%s\n' 'ERROR 2026 (HY000): TLS/SSL error: unable to get local issuer certificate' >"$NET/tls_badcert"
  : >"$STUB_TMP/docker.log"
  run app_update_check
  [ "$status" -ne 0 ]
  [ "$(grep -c ' --ssl-verify-server-cert ' "$STUB_TMP/docker.log")" -eq 3 ]
  grep -qF 'does not answer over TLS on db.example.com:3306 after rc update (' "$INSTALL_LOG"
}

@test "rc restart's check on MariaDB: the page's login over HTTPS and TLS, and a password the customer set does not make it fail" {
  ready_to_expose
  app_expose
  fake_https
  declare -F app_restart_check
  app_restart_check
  printf '%s' "$(printf 'c%.0s' $(seq 64))" >"$DB/admin_pw"
  app_restart_check
  # app_ready_check, which rc restart would wait for otherwise, fails there.
  run app_ready_check
  [ "$status" -ne 0 ]
  : >"$NET/https_open"
  : >"$STUB_TMP/docker.log"
  run app_restart_check
  [ "$status" -ne 0 ]
  # One try, and it closes nothing.
  refute_grep -qE ' stop page$' "$STUB_TMP/docker.log"
  rm -f "$NET/https_open"
  : >"$NET/tls_down"
  run app_restart_check
  [ "$status" -ne 0 ]
}

@test "app_update_host starts the timer and the path unit when they are enabled but not active, and writes no file" {
  ready_to_expose
  app_expose
  before="$(unit_files)"
  systemctl() {
    printf '%s\n' "$*" >>"$STUB_TMP/systemctl.log"
    case "$*" in
      "is-active --quiet vps-apps-mariadb-cert.timer" | "is-active --quiet vps-apps-mariadb-cert-boot.timer" | \
        "is-active --quiet vps-apps-mariadb-newpass.path") return 3 ;;
    esac
    return 0
  }
  : >"$STUB_TMP/systemctl.log"
  sleep 1
  app_update_host
  [ "$(unit_files)" = "$before" ]
  grep -qxF 'reset-failed vps-apps-mariadb-newpass.path' "$STUB_TMP/systemctl.log"
  grep -qxF 'start vps-apps-mariadb-newpass.path' "$STUB_TMP/systemctl.log"
  grep -qxF 'reset-failed vps-apps-mariadb-cert.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'start vps-apps-mariadb-cert.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'start vps-apps-mariadb-cert-boot.timer' "$STUB_TMP/systemctl.log"
  refute_grep -qE '^enable .*vps-apps-mariadb' "$STUB_TMP/systemctl.log"
  # A start that fails stops rc update.
  eval "inactive_$(declare -f systemctl)"
  systemctl() {
    [ "$*" != "start vps-apps-mariadb-newpass.path" ] || return 1
    inactive_systemctl "$@"
  }
  run app_update_host
  [ "$status" -ne 0 ]
}

@test "app_update_host leaves running units alone: nothing is started" {
  ready_to_expose
  app_expose
  : >"$STUB_TMP/systemctl.log"
  app_update_host
  refute_grep -qE '^(start|reset-failed) vps-apps-mariadb' "$STUB_TMP/systemctl.log"
}
