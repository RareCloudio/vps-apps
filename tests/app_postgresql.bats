#!/usr/bin/env bats
# The postgresql app: PostgreSQL with pgvector, TLS only on port 5432, and the server page beside it
# (apps/postgresql/page.py, on the shared login of apps/_page-common).
load test_helper
load page_helper

setup() {
  root_shadow '!'
  ROOT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  APP_DIR="$ROOT_DIR/apps/postgresql"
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
  # shellcheck source=../apps/postgresql/app.sh
  . "$APP_DIR/app.sh"
  VA_HOST=pg.example.com
  # The server's address, from the documentation range.
  VA_IP=203.0.113.10
  export VA_HOST VA_IP
  DATA="$(p /opt/vps-apps-data/postgresql)"
  CRED="$(p /root/vps-apps-credentials.txt)"
  INSTALL_LOG="$(p /var/log/vps-apps-install.log)"
  # The uid of the user postgres in the image, as the one-off container answers it.
  IMAGE_PG_UID=999
  mem_total 4194304
  PWF="$BATS_TEST_TMPDIR/password"
  KEY32='Kq7!x#Order-Pass_for:Postgres=26'
  printf '%s' "$KEY32" >"$PWF"
  export VA_POSTGRESQL_WAIT=2 VA_POSTGRESQL_INTERVAL=0
  fake_host
  fake_image_id
  fake_postgres
  fake_caddy
  fake_net
  # The password check's ping (page.sh), logged in order with the docker calls; PG/auth_down makes
  # it fail.
  page_auth_answers() {
    printf 'auth-ping\n' >>"$STUB_TMP/docker.log"
    [ ! -e "$PG/auth_down" ]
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

# fake_image_id: "docker run ... --entrypoint id <image> -u postgres" answers IMAGE_PG_UID (fails
# when STUB_TMP/id_fail exists); every other docker call goes to the stub.
fake_image_id() {
  docker() {
    if [ "${1:-}" = run ]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      [ ! -e "$STUB_TMP/id_fail" ] || return 1
      case " $* " in
        *" --entrypoint id "*" -u postgres ") printf '%s\n' "$IMAGE_PG_UID" ;;
      esac
      return 0
    fi
    command docker "$@"
  }
}

# fake_postgres: "docker compose ... exec" answers as the running PostgreSQL would, on top of
# fake_image_id's docker. The fake's state, in PG: sql (every superuser session: a "--- <db>" line,
# then the SQL it read on stdin), role_pw (the admin password the last ALTER ROLE set, empty
# without one), login_pw (the PGPASSWORD of every admin login, one per line), not_ready (the number
# of readiness checks that fail first). Failure injection: PG/sql_fail fails every superuser
# session, PG/pw_sql_fail only a session that holds PASSWORD (it changes nothing), PG/login_fail
# every admin login with an error that is not about the password. A login with a wrong password
# fails with PostgreSQL's own line for it.
fake_postgres() {
  PG="$BATS_TEST_TMPDIR/pg"
  mkdir -p "$PG"
  : >"$PG/sql"
  : >"$PG/role_pw"
  : >"$PG/login_pw"
  eval "fake_image_id_$(declare -f docker)"
  docker() {
    if [ "${1:-}" != compose ] || [[ " $* " != *" exec "* ]]; then
      fake_image_id_docker "$@"
      return
    fi
    printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
    local n db pw
    case " $* " in
      *" exec -T postgres sh -c pg_isready "*)
        n="$(cat "$PG/not_ready" 2>/dev/null || echo 0)"
        if [ "$n" -gt 0 ]; then
          echo "$((n - 1))" >"$PG/not_ready"
          return 1
        fi
        ;;
      *" exec -T -u postgres postgres psql -X -q -v ON_ERROR_STOP=1 -d "*)
        db="$(sed -n 's/.* -d \([a-z]*\)$/\1/p' <<<"$*")"
        printf -- '--- %s\n' "$db" >>"$PG/sql"
        cat >"$PG/stdin"
        cat "$PG/stdin" >>"$PG/sql"
        [ ! -e "$PG/sql_fail" ] || return 3
        if [ -e "$PG/pw_sql_fail" ] && grep -qF PASSWORD "$PG/stdin"; then
          echo 'psql:<stdin>:9: ERROR:  could not set the password' >&2
          return 3
        fi
        pw="$(sed -n "s/^ALTER ROLE admin PASSWORD '\([0-9a-f]*\)';\$/\1/p" "$PG/stdin")"
        [ -z "$pw" ] || printf '%s' "$pw" >"$PG/role_pw"
        ;;
      *" exec -T -e PGPASSWORD postgres psql -X -w -U admin -d app -tA -c SELECT 1 ")
        printf '%s\n' "${PGPASSWORD:-}" >>"$PG/login_pw"
        if [ -e "$PG/login_fail" ]; then
          echo 'psql: error: connection to server on socket "/var/run/postgresql/.s.PGSQL.5432" failed: No such file or directory' >&2
          return 2
        fi
        if [ -z "${PGPASSWORD:-}" ] || [ "$PGPASSWORD" != "$(cat "$PG/role_pw")" ]; then
          echo 'psql: error: connection to server on socket "/var/run/postgresql/.s.PGSQL.5432" failed: FATAL:  password authentication failed for user "admin"' >&2
          return 2
        fi
        echo 1
        ;;
      *) return 99 ;;
    esac
  }
}

# session_with <text>: the superuser session (its "--- <db>" line and its SQL) that holds the text.
session_with() {
  awk -v t="$1" '/^--- / { if (hit) exit; buf = "" } { buf = buf $0 "\n" } index($0, t) { hit = 1 }
    END { if (hit) printf "%s", buf }' "$PG/sql"
}

# fake_caddy: "docker volume inspect --format {{.Mountpoint}} vps-apps-proxy_caddy_data" answers
# CADDY, a directory that stands for the proxy's Caddy data volume (fails when STUB_TMP/no_caddy
# exists). "docker compose ... ps --status running --quiet postgres" answers the container's state:
# a container id while it runs, nothing once PG/stopped exists, a failure when PG/ps_fail exists.
# Every other docker call goes to fake_postgres's docker.
fake_caddy() {
  CADDY="$BATS_TEST_TMPDIR/caddy-data"
  mkdir -p "$CADDY"
  eval "fake_postgres_$(declare -f docker)"
  docker() {
    if [ "$*" = "volume inspect --format {{.Mountpoint}} vps-apps-proxy_caddy_data" ]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      [ ! -e "$STUB_TMP/no_caddy" ] || return 1
      printf '%s\n' "$CADDY"
      return 0
    fi
    if [ "${1:-}" = compose ] && [[ " $* " == *" ps --status running --quiet postgres " ]]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      [ ! -e "$PG/ps_fail" ] || return 1
      [ -e "$PG/stopped" ] || echo 0123456789ab
      return 0
    fi
    # The container's state: PG/container_state when it exists, else none while fake_net's stack
    # is down, running otherwise.
    if [ "${1:-}" = compose ] && [[ " $* " == *" ps --all --format {{.State}} postgres " ]]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      [ ! -e "$PG/ps_fail" ] || return 1
      if [ -e "$PG/container_state" ]; then
        cat "$PG/container_state"
      elif [ "$(cat "$NET/postgres" 2>/dev/null)" != down ]; then
        echo running
      fi
      return 0
    fi
    fake_postgres_docker "$@"
  }
}

# fake_net: on top of fake_caddy's docker, the stack's state as the compose calls leave it, and the
# answers a client gets on the server's address:
#   - NET/postgres and NET/page hold setup, expose or down: "up -d" with the setup or the expose
#     file sets every service it names (all of them when it names none), "down" sets both down. A
#     compose call that is exactly the line in NET/up_fail fails and changes nothing;
#   - "exec -T page python3 ..." (page_login_enforced_inside) answers the page's closed answers:
#     the 303 to the login and the login form; NET/page_open makes it show a page without a session;
#   - "run ... --entrypoint psql ..." is a client on the host network. PostgreSQL answers on 5432
#     only while it runs with the expose file: a TLS login (sslmode=verify-full) gets in when tls/
#     holds the pair and PGPASSWORD is admin's password, and gets PostgreSQL's refusal of the
#     password otherwise; a plain one (sslmode=disable) gets the hba refusal before any password.
#     Without tls/server.crt a TLS login gets libpq's "server does not support SSL" error, before any
#     password; NET/tls_badcert makes it get libpq's line in that file (a certificate that does not
#     verify or does not match the name), before any password too. NET/tls_fail refuses the password
#     of every TLS login; NET/tls_any lets any password in over TLS; NET/tls_down answers every TLS
#     login as a server that does not answer;
#     NET/plain_in lets a plain one in; NET/plain_nopw lets a plain one reach the password stage.
#     Every run's PGPASSWORD is appended to NET/run_pw.
fake_net() {
  NET="$BATS_TEST_TMPDIR/net"
  mkdir -p "$NET"
  echo down >"$NET/postgres"
  echo down >"$NET/page"
  eval "fake_caddy_$(declare -f docker)"
  docker() {
    local mode svc rest refused all="$*"
    if [ "${1:-}" = compose ] && [[ " $* " == *" up -d"* || " $* " == *" down "* ]]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      if [ -s "$NET/up_fail" ] && [ "$*" = "$(cat "$NET/up_fail")" ]; then
        return 1
      fi
      if [[ " $* " == *" down "* ]]; then
        echo down >"$NET/postgres"
        echo down >"$NET/page"
        return 0
      fi
      mode=setup
      [[ "$*" != *compose.expose.yml* ]] || mode=expose
      rest="${all##* up -d}"
      if [ -z "${rest// /}" ]; then
        rest="postgres page"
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
    if [ "${1:-}" = run ] && [[ " $* " == *" --entrypoint psql "* ]]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      printf '%s\n' "${PGPASSWORD:-}" >>"$NET/run_pw"
      refused="psql: error: connection to server at \"$VA_HOST\" ($VA_IP), port 5432 failed"
      if [ "$(cat "$NET/postgres")" != expose ]; then
        echo "$refused: Connection refused" >&2
        return 2
      fi
      case " $* " in
        *" sslmode=verify-full "*)
          if [ -e "$NET/tls_down" ]; then
            echo "$refused: Connection timed out" >&2
            return 2
          fi
          if [ ! -f "$DATA/tls/server.crt" ]; then
            echo "$refused: server does not support SSL, but SSL was required" >&2
            return 2
          fi
          if [ -s "$NET/tls_badcert" ]; then
            echo "$refused: $(cat "$NET/tls_badcert")" >&2
            return 2
          fi
          if [ -e "$NET/tls_any" ]; then
            echo 1
            return 0
          fi
          if [ -e "$NET/tls_fail" ] || [ -z "${PGPASSWORD:-}" ] ||
            [ "$PGPASSWORD" != "$(cat "$PG/role_pw")" ]; then
            echo "$refused: FATAL:  password authentication failed for user \"admin\"" >&2
            return 2
          fi
          echo 1
          ;;
        *" sslmode=disable "*)
          if [ -e "$NET/plain_in" ]; then
            echo 1
            return 0
          fi
          if [ -e "$NET/plain_nopw" ]; then
            echo "$refused: fe_sendauth: no password supplied" >&2
            return 2
          fi
          echo "$refused: FATAL:  pg_hba.conf rejects connection for host \"$VA_IP\", user \"admin\", database \"app\", no encryption" >&2
          return 2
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
# root is the host's CA bundle (postgresql_ca_bundle), the system trust store the certificate sync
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
      mkdir -p "$(dirname "$(postgresql_ca_bundle)")"
      cp "$d/root.crt" "$(postgresql_ca_bundle)"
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

# reloads: the number of pg_reload_conf() calls PostgreSQL got.
reloads() {
  grep -c 'pg_reload_conf' "$PG/sql" || true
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
  sed -e "s|@POSTGRES_IMAGE@|pgvector/pgvector@sha256:$(digest_of "$VA_POSTGRESQL_IMAGE_REF")|" \
    -e "s|@POSTGRES_IMAGE_REF@|$VA_POSTGRESQL_IMAGE_REF|" \
    -e "s|@PAGE_IMAGE@|python@sha256:$(digest_of python:3.14-alpine)|" \
    -e 's|@PAGE_IMAGE_REF@|python:3.14-alpine|' \
    -e "s|@PAGE_UID@|$ME_UID|" -e "s|@PAGE_GID@|$ME_GID|" -e "s|@PG_UID@|$IMAGE_PG_UID|" \
    -e 's|@PG_SHARED_BUFFERS@|256MB|' -e 's|@PG_EFFECTIVE_CACHE_SIZE@|768MB|' \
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

# setting <config> <key=value>: the postgres command line sets key to value with a -c flag.
setting() {
  jq -e --arg kv "$2" '.services.postgres.command as $c |
    [range(1; $c | length) | select($c[. - 1] == "-c" and $c[.] == $kv)] | length == 1' <<<"$1" >/dev/null
}

# setting_named <config> <key>: the number of -c flags that set key, whatever the value.
setting_named() {
  jq -r --arg k "$2=" '.services.postgres.command as $c |
    [range(1; $c | length) | select($c[. - 1] == "-c" and ($c[.] | startswith($k)))] | length' <<<"$1"
}

@test "the slug's paths: the data directory and the compose project" {
  [ "$(app_data_dir)" = "$(p /opt/vps-apps-data/postgresql)" ]
  grep -qx 'name: vps-apps-postgresql' "$APP_DIR/compose.yml"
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

@test "the image is pgvector's, on a tag that pins the PostgreSQL major and the Debian release, never latest" {
  [ "$VA_POSTGRESQL_IMAGE_REF" = "pgvector/pgvector:pg18-trixie" ]
  [[ "$VA_POSTGRESQL_IMAGE_REF" =~ ^pgvector/pgvector:pg[0-9]+-(trixie|bookworm)$ ]]
  grep -qF "image: \${POSTGRES_IMAGE:-$VA_POSTGRESQL_IMAGE_REF}" "$APP_DIR/compose.yml"
  grep -qF 'image: ${PAGE_IMAGE:-python:3.14-alpine}' "$APP_DIR/compose.yml"
  refute_grep -qiE 'latest|beta|rc[0-9]|nightly' "$APP_DIR"/compose*.yml
}

@test "the .env template carries the image pairs, the page's user, PostgreSQL's uid, the site names and the memory settings, and nothing else" {
  run sed -n 's/=.*//p' "$APP_DIR/env.tmpl"
  [ "$output" = "$(printf '%s\n' POSTGRES_IMAGE POSTGRES_IMAGE_REF PAGE_IMAGE PAGE_IMAGE_REF PAGE_UID PAGE_GID \
    PG_UID VA_SITE_ADDRS PG_SHARED_BUFFERS PG_EFFECTIVE_CACHE_SIZE)" ]
  grep -qxF 'VA_SITE_ADDRS="@VA_SITE_ADDRS@"' "$APP_DIR/env.tmpl"
  grep -qxF 'POSTGRES_IMAGE=@POSTGRES_IMAGE@' "$APP_DIR/env.tmpl"
  grep -qxF 'POSTGRES_IMAGE_REF=@POSTGRES_IMAGE_REF@' "$APP_DIR/env.tmpl"
}

@test "before exposure no compose file in use names the proxy, its network or a port, read as text" {
  refute_grep -qi 'caddy' "$APP_DIR/compose.yml" "$APP_DIR/compose.setup.yml"
  refute_grep -qE '^\s+- web$|external: true' "$APP_DIR/compose.yml" "$APP_DIR/compose.setup.yml"
  refute_grep -qE '^\s+ports:' "$APP_DIR/compose.yml" "$APP_DIR/compose.setup.yml"
}

@test "before exposure PostgreSQL publishes nothing and runs with ssl off" {
  need_real_docker
  config_env
  cfg="$(merged_config compose.yml compose.setup.yml)"
  [ "$(jq -r '[.services[] | .ports // [] | length] | add' <<<"$cfg")" = 0 ]
  setting "$cfg" ssl=off
  [ "$(setting_named "$cfg" ssl)" = 1 ]
  [ "$(setting_named "$cfg" ssl_cert_file)" = 0 ]
  [ "$(setting_named "$cfg" ssl_key_file)" = 0 ]
  # It listens on no TCP address at all, only on its socket inside the container.
  setting "$cfg" listen_addresses=
  setting "$cfg" hba_file=/etc/vps-apps/hba/pg_hba.conf
  setting "$cfg" authentication_timeout=10s
  setting "$cfg" password_encryption=scram-sha-256
  setting "$cfg" shared_buffers=256MB
  setting "$cfg" effective_cache_size=768MB
  [ "$(jq -r '.services.postgres.command[0]' <<<"$cfg")" = postgres ]
  [ "$(jq -r '.services.postgres.networks | keys | join(",")' <<<"$cfg")" = default ]
  [ "$(jq -r '.services.postgres.labels // {} | length' <<<"$cfg")" = 0 ]
  # The server page is not on the proxy network, and carries no label.
  [ "$(jq -r '.services.page.networks // {} | keys | map(select(. == "web")) | length' <<<"$cfg")" = 0 ]
  [ "$(jq -r '.services.page.labels // {} | length' <<<"$cfg")" = 0 ]
  [ "$(jq -r '.networks.web // empty' <<<"$cfg")" = "" ]
}

@test "after exposure the expose file publishes 5432 and gives PostgreSQL no caddy label, read as text" {
  refute_grep -qi 'caddy' <(sed -n '/^  postgres:/,/^  page:/p' "$APP_DIR/compose.expose.yml")
  grep -qF -- '- "5432:5432"' "$APP_DIR/compose.expose.yml"
}

@test "after exposure TLS 1.2 takes only forward-secret AEAD ciphers, read as text" {
  grep -qxF -- '      - ssl_ciphers=ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305' \
    "$APP_DIR/compose.expose.yml"
}

@test "the page depends on no service: starting it alone never starts or recreates PostgreSQL" {
  refute_grep -q 'depends_on' "$APP_DIR/compose.yml" "$APP_DIR/compose.setup.yml" "$APP_DIR/compose.expose.yml"
}

@test "after exposure PostgreSQL publishes 5432 on every address with ssl on" {
  need_real_docker
  config_env
  cfg="$(merged_config compose.yml compose.expose.yml)"
  [ "$(jq -r '.services.postgres.ports | length' <<<"$cfg")" = 1 ]
  [ "$(jq -r '.services.postgres.ports[0] | "\(.host_ip // ""):\(.published):\(.target):\(.protocol)"' <<<"$cfg")" = ":5432:5432:tcp" ]
  setting "$cfg" ssl=on
  [ "$(setting_named "$cfg" ssl)" = 1 ]
  setting "$cfg" ssl_cert_file=/etc/vps-apps/tls/server.crt
  setting "$cfg" ssl_key_file=/etc/vps-apps/tls/server.key
  setting "$cfg" ssl_min_protocol_version=TLSv1.2
  setting "$cfg" ssl_ciphers=ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305
  setting "$cfg" listen_addresses=*
  setting "$cfg" hba_file=/etc/vps-apps/hba/pg_hba.conf
  setting "$cfg" authentication_timeout=10s
  setting "$cfg" password_encryption=scram-sha-256
  setting "$cfg" shared_buffers=256MB
  setting "$cfg" effective_cache_size=768MB
  [ "$(jq -r '.services.postgres.command[0]' <<<"$cfg")" = postgres ]
  # PostgreSQL is never on the proxy network and carries no caddy label; only the page publishes
  # nothing and joins web.
  [ "$(jq -r '.services.postgres.networks | keys | join(",")' <<<"$cfg")" = default ]
  [ "$(jq -r '.services.postgres.labels // {} | length' <<<"$cfg")" = 0 ]
  [ "$(jq -r '.services.page.ports // [] | length' <<<"$cfg")" = 0 ]
}

@test "PostgreSQL is never published with ssl off: only the expose file publishes, always with ssl on, its certificate and key" {
  need_real_docker
  config_env
  published=""
  for files in "compose.yml" "compose.yml compose.setup.yml" "compose.yml compose.expose.yml"; do
    # shellcheck disable=SC2086 # the file names, one word each
    cfg="$(merged_config $files)"
    [ "$(jq -r '[.services[] | select(has("ports"))] | map(.ports | length) | add // 0' <<<"$cfg")" = \
      "$(jq -r '.services.postgres.ports // [] | length' <<<"$cfg")" ]
    if [ "$(jq -r '.services.postgres.ports // [] | length' <<<"$cfg")" != 0 ]; then
      published+="$files;"
      # PostgreSQL with ssl = on does not start without these files, so it cannot answer there
      # without TLS.
      setting "$cfg" ssl=on
      [ "$(setting_named "$cfg" ssl)" = 1 ]
      setting "$cfg" ssl_cert_file=/etc/vps-apps/tls/server.crt
      setting "$cfg" ssl_key_file=/etc/vps-apps/tls/server.key
      [ "$(jq -r '[.services.postgres.volumes[] | select(.target == "/etc/vps-apps/tls")] | length' <<<"$cfg")" = 1 ]
    fi
  done
  [ "$published" = "compose.yml compose.expose.yml;" ]
}

@test "PostgreSQL keeps its data in a volume and mounts the hba directory and the TLS directory read-only" {
  need_real_docker
  config_env
  for over in compose.setup.yml compose.expose.yml; do
    cfg="$(merged_config compose.yml "$over")"
    [ "$(jq -r '[.services.postgres.volumes[] | select(.type == "volume")] | map("\(.source) \(.target)") | join(",")' <<<"$cfg")" = \
      "postgres_data /var/lib/postgresql" ]
    [ "$(jq -r '[.services.postgres.volumes[] | select(.type == "bind") | "\(.source) \(.target) \(.read_only // false)"] | join(",")' <<<"$cfg")" = \
      "/opt/vps-apps-data/postgresql/hba /etc/vps-apps/hba true,/opt/vps-apps-data/postgresql/tls /etc/vps-apps/tls true,/opt/vps-apps-data/postgresql/superuser-password /etc/vps-apps/superuser-password true" ]
    # Nothing in the container reads the host's CA bundle: the TLS proofs run in a container of
    # their own (postgresql_net_psql).
    refute_grep -qF ca-certificates <<<"$cfg"
    # A missing host path fails the start: Docker never makes an empty directory in its place.
    [ "$(jq -r '[.services.postgres.volumes[] | select(.type == "bind") | .bind.create_host_path // false] | unique | join(",")' <<<"$cfg")" = false ]
    [ "$(jq -r '.volumes | keys | join(",")' <<<"$cfg")" = postgres_data ]
    # The hba file is read through its mounted directory, so a file replaced by rename is seen by a
    # reload, without recreating the container.
    setting "$cfg" hba_file=/etc/vps-apps/hba/pg_hba.conf
  done
}

@test "the cluster is made with the builtin locale provider, which does not depend on glibc" {
  need_real_docker
  config_env
  cfg="$(merged_config compose.yml compose.setup.yml)"
  [ "$(jq -r '.services.postgres.environment.POSTGRES_INITDB_ARGS' <<<"$cfg")" = "--locale-provider=builtin --builtin-locale=C.UTF-8" ]
}

@test "no secret in any compose file or the .env template, read as text" {
  refute_grep -qE 'POSTGRES_PASSWORD=|POSTGRES_PASSWORD:' "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl"
  refute_grep -qiE '(password|secret|key)\s*[:=]\s*\S' <(cat "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl" | grep -v '^\s*#' |
    grep -vE '^\s+POSTGRES_PASSWORD_FILE: /etc/vps-apps/superuser-password$|ssl_key_file=')
  refute_grep -qiE 'password|secret' "$APP_DIR/env.tmpl"
}

@test "no secret in the merged compose files: the superuser password comes from a read-only mounted file" {
  need_real_docker
  config_env
  for over in compose.setup.yml compose.expose.yml; do
    cfg="$(merged_config compose.yml "$over")"
    [ "$(jq -r '.services.postgres.environment | keys | join(",")' <<<"$cfg")" = "POSTGRES_INITDB_ARGS,POSTGRES_PASSWORD_FILE" ]
    f="$(jq -r '.services.postgres.environment.POSTGRES_PASSWORD_FILE' <<<"$cfg")"
    [ "$f" = /etc/vps-apps/superuser-password ]
    [ "$(jq -r --arg f "$f" '[.services.postgres.volumes[] | select(.target == $f) | .read_only] | join(",")' <<<"$cfg")" = true ]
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
  [ "$(jq -r '.services.page.command | join(" ")' <<<"$cfg")" = "python3 -I /app/postgresql/page.py" ]
  [ "$(jq -r '.services.page.image' <<<"$cfg")" = "python@sha256:$(digest_of python:3.14-alpine)" ]
  [ "$(jq -r '.services.page.volumes | length' <<<"$cfg")" = 6 ]
  [ "$(jq -r '[.services.page.volumes[] | "\(.target) \(.read_only // false)"] | join(",")' <<<"$cfg")" = \
    "/app/postgresql/page.py true,/app/_page-common/pagelib.py true,/inbox false,/key true,/status true,/auth true" ]
  [ "$(jq -r '[.services.page.volumes[2:][] | .source] | join(",")' <<<"$cfg")" = \
    "/run/vps-apps-postgresql/inbox,/opt/vps-apps-data/postgresql/page-key,/opt/vps-apps-data/postgresql/page-status,/run/vps-apps-auth" ]
  [ "$(jq -r '[.services.page.volumes[].bind.create_host_path // false] | unique | join(",")' <<<"$cfg")" = false ]
  # Never the Docker socket, the credentials file, the shadow file or anything of PostgreSQL's.
  refute_grep -qE 'docker\.sock|credentials|/etc/shadow|superuser-password|tls|hba|postgres_data' \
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
  config_env "pg.example.com db.example.org"
  cfg="$(merged_config compose.yml compose.expose.yml)"
  [ "$(jq -r '.services.page.labels | keys | join(" ")' <<<"$cfg")" = \
    "caddy caddy.redir caddy.reverse_proxy caddy.reverse_proxy.request_buffers" ]
  [ "$(jq -r '.services.page.labels.caddy' <<<"$cfg")" = "pg.example.com db.example.org" ]
  # / goes to the page for every client: nothing else answers on this name.
  [ "$(jq -r '.services.page.labels["caddy.redir"]' <<<"$cfg")" = "/ /_server/ 302" ]
  # Every other path, /_server* included, goes to the page, which answers 404 outside /_server.
  [ "$(jq -r '.services.page.labels["caddy.reverse_proxy"]' <<<"$cfg")" = "{{upstreams 8080}}" ]
  [ "$(jq -r '.services.page.labels["caddy.reverse_proxy.request_buffers"]' <<<"$cfg")" = 16KiB ]
  [ "$(jq -r '.services.page.networks | keys | join(",")' <<<"$cfg")" = web ]
  [ "$(jq -r '.networks.web.external' <<<"$cfg")" = true ]
}

@test "app_prepare writes pg_hba.conf with exactly the five rules, in order" {
  app_prepare
  printf '%s\n' 'local all postgres peer' 'local all all scram-sha-256' \
    'hostnossl all all 0.0.0.0/0 reject' 'hostnossl all all ::/0 reject' \
    'hostssl all postgres 0.0.0.0/0 reject' 'hostssl all postgres ::/0 reject' \
    'hostssl all all 0.0.0.0/0 scram-sha-256' 'hostssl all all ::/0 scram-sha-256' >"$BATS_TEST_TMPDIR/hba.expected"
  diff <(grep -vE '^[[:space:]]*(#|$)' "$DATA/hba/pg_hba.conf") "$BATS_TEST_TMPDIR/hba.expected"
  diff <(postgresql_hba_body | grep -vE '^[[:space:]]*(#|$)') "$BATS_TEST_TMPDIR/hba.expected"
  # Root writes it; PostgreSQL (the image's postgres uid) reads it through the read-only mount.
  [ "$(stat -c %a "$DATA/hba")" = 755 ]
  [ "$(stat -c %a "$DATA/hba/pg_hba.conf")" = 644 ]
  grep -qxF "chown root:root $DATA/hba" "$STUB_TMP/calls.log"
  grep -qE "^chown root:root $DATA/hba/(\.new\.[A-Za-z0-9]+|pg_hba\.conf)$" "$STUB_TMP/calls.log"
  [ "$(ls -A "$DATA/hba")" = pg_hba.conf ]
}

@test "a rerun leaves an unchanged pg_hba.conf in place, and puts back one that was edited" {
  app_prepare
  inode="$(stat -c %i "$DATA/hba/pg_hba.conf")"
  app_prepare
  [ "$(stat -c %i "$DATA/hba/pg_hba.conf")" = "$inode" ]
  printf 'host all all 0.0.0.0/0 trust\n' >>"$DATA/hba/pg_hba.conf"
  app_prepare
  diff "$DATA/hba/pg_hba.conf" <(postgresql_hba_body)
}

@test "the admin password is 64 lowercase hex characters, in the credentials file (0600) and the page copy (root and the page group only, 0640), and nowhere else under /opt/vps-apps-data/postgresql" {
  app_prepare
  pw="$(postgresql_password)"
  [[ "$pw" =~ ^[0-9a-f]{64}$ ]]
  [ "$(stat -c %a "$CRED")" = 600 ]
  grep -qxF "Password: $pw" "$CRED"
  grep -qxF "Host: pg.example.com" "$CRED"
  grep -qxF "Port: 5432" "$CRED"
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
  [ "$su" != "$(postgresql_password)" ]
  refute_grep -qF "$su" "$CRED" "$DATA/page-key/password" "$DATA/.env"
}

@test "a rerun keeps the same .env, password and superuser password" {
  app_prepare
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  grep -qxF "POSTGRES_IMAGE=pgvector/pgvector@sha256:$(digest_of pgvector/pgvector:pg18-trixie)" "$DATA/.env"
  grep -qxF 'POSTGRES_IMAGE_REF=pgvector/pgvector:pg18-trixie' "$DATA/.env"
  grep -qxF "PAGE_IMAGE=python@sha256:$(digest_of python:3.14-alpine)" "$DATA/.env"
  grep -qxF 'PAGE_IMAGE_REF=python:3.14-alpine' "$DATA/.env"
  grep -qxF "PAGE_UID=$ME_UID" "$DATA/.env"
  grep -qxF "PAGE_GID=$ME_GID" "$DATA/.env"
  grep -qxF 'PG_UID=999' "$DATA/.env"
  grep -qxF 'VA_SITE_ADDRS="pg.example.com"' "$DATA/.env"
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

@test "postgresql_password prints the recorded password, and fails without one of the generated shape" {
  run postgresql_password
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  mkdir -p "$(dirname "$CRED")"
  printf 'Password: not-a-generated-one\n' >"$CRED"
  run postgresql_password
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  # app_prepare replaces it with a generated one.
  app_prepare
  [[ "$(postgresql_password)" =~ ^[0-9a-f]{64}$ ]]
}

@test "postgresql_write_credentials refuses a password that is not of the generated shape, and changes nothing" {
  app_prepare
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  cp "$DATA/page-key/password" "$BATS_TEST_TMPDIR/page-copy"
  run postgresql_write_credentials short
  [ "$status" -ne 0 ]
  run postgresql_write_credentials "$(printf 'A%.0s' {1..64})"
  [ "$status" -ne 0 ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  cmp "$DATA/page-key/password" "$BATS_TEST_TMPDIR/page-copy"
  new="$(printf 'b%.0s' {1..64})"
  postgresql_write_credentials "$new"
  [ "$(postgresql_password)" = "$new" ]
  [ "$(cat "$DATA/page-key/password")" = "$new" ]
  [ "$(stat -c %a "$CRED")" = 600 ]
  [ "$(stat -c %a "$DATA/page-key/password")" = 640 ]
}

@test "memory settings follow the RAM" {
  mem_total 1048576
  app_prepare
  grep -qxF 'PG_SHARED_BUFFERS=256MB' "$DATA/.env"
  grep -qxF 'PG_EFFECTIVE_CACHE_SIZE=768MB' "$DATA/.env"
}

@test "memory settings round down to whole MB" {
  # A server sold as 2 GB reports a little less than 2 GiB.
  mem_total 2014352
  app_prepare
  grep -qxF 'PG_SHARED_BUFFERS=491MB' "$DATA/.env"
  grep -qxF 'PG_EFFECTIVE_CACHE_SIZE=1475MB' "$DATA/.env"
}

@test "app_prepare fails and leaves no .env when the RAM cannot be read" {
  rm -f "$(p /proc/meminfo)"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/.env" ]
}

@test "the data directory is root's, 0700: no account on the host reaches tls/, one with the image's postgres uid included" {
  mkdir -p "$DATA"
  chmod 0755 "$DATA"
  app_prepare
  [ "$(stat -c %a "$DATA")" = 700 ]
  grep -qxF "chown root:root $DATA" "$STUB_TMP/calls.log"
}

@test "the TLS dir exists, owned by the image's postgres uid, 0700, empty" {
  app_prepare
  [ -d "$DATA/tls" ]
  [ "$(stat -c %a "$DATA/tls")" = 700 ]
  grep -qxF "chown 999 $DATA/tls" "$STUB_TMP/calls.log"
  [ -z "$(ls -A "$DATA/tls")" ]
  # The uid is read from the image itself, in a one-off container with no network.
  grep -qxF "run --rm --network none --entrypoint id pgvector/pgvector@sha256:$(digest_of pgvector/pgvector:pg18-trixie) -u postgres" \
    "$STUB_TMP/docker.log"
}

@test "the image's postgres uid is read once: a rerun takes it from the .env" {
  app_prepare
  IMAGE_PG_UID=1234
  : >"$STUB_TMP/calls.log"
  app_prepare
  grep -qxF "chown 999 $DATA/tls" "$STUB_TMP/calls.log"
  grep -qxF 'PG_UID=999' "$DATA/.env"
}

@test "app_prepare fails and leaves no .env when the image's postgres uid cannot be read, or is root or not a number" {
  : >"$STUB_TMP/id_fail"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/.env" ]
  rm -f "$STUB_TMP/id_fail"
  for bad in 0 '' postgres '99 9'; do
    IMAGE_PG_UID="$bad"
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
  run_dir="$(p /run/vps-apps-postgresql)"
  [ "$(stat -c %a "$run_dir")" = 755 ]
  [ "$(stat -c %a "$run_dir/inbox")" = 700 ]
  grep -qxF "chown $ME_UID:$ME_GID $run_dir/inbox" "$STUB_TMP/calls.log"
  [ "$(stat -c %a "$DATA/page-status")" = 755 ]
  grep -qxF 'd /run/vps-apps-postgresql/inbox 0700 vps-apps-page vps-apps-page -' "$(p /etc/tmpfiles.d/vps-apps-postgresql.conf)"
  # The root unit's work directory, where it takes the request.
  [ "$(stat -c %a "$run_dir/work")" = 700 ]
  grep -qxF 'd /run/vps-apps-postgresql/work 0700 root root -' "$(p /etc/tmpfiles.d/vps-apps-postgresql.conf)"
  # The server's own name for the page (the certificate's name), and no status yet.
  [ "$(cat "$DATA/page-status/host")" = pg.example.com ]
  [ "$(stat -c %a "$DATA/page-status/host")" = 644 ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = none ]
  # The password check the page logs in through.
  [ -f "$(p /etc/systemd/system/vps-apps-auth.socket)" ]
}

@test "VA_SITE_ADDRS has the host, then the valid extra domains; invalid ones are dropped" {
  mkdir -p "$(p /etc/vps-apps)"
  printf 'db.example.org\nnot a domain\n$(id).example.net\npg.example.com\n' >"$(p /etc/vps-apps/domains)"
  app_prepare
  grep -qxF 'VA_SITE_ADDRS="pg.example.com db.example.org"' "$DATA/.env"
}

@test "app_up_setup starts PostgreSQL alone with the setup file, and exposes nothing" {
  app_prepare
  : >"$STUB_TMP/docker.log"
  app_up_setup
  [ "$(cat "$STUB_TMP/docker.log")" = "compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.setup.yml --env-file $DATA/.env up -d postgres" ]
  [ ! -e "$DATA/exposed" ]
  [ ! -e "$(p /var/lib/vps-apps/site-mode)" ]
}

@test "app_create_admin creates admin without superuser, the app database owned by admin, and the vector extension in app" {
  app_prepare
  pw="$(postgresql_password)"
  app_up_setup
  : >"$STUB_TMP/docker.log"
  app_create_admin "$PWF"
  # The role and the database, made in the maintenance database: the role in a DO block that checks
  # pg_roles, the database as a statement of its own (CREATE DATABASE runs in no block or
  # transaction), only when pg_database has no app.
  roles="$(session_with 'CREATE ROLE admin')"
  [ "$(head -n 1 <<<"$roles")" = '--- postgres' ]
  grep -qF 'CREATE ROLE admin LOGIN CREATEDB CREATEROLE NOSUPERUSER' <<<"$roles"
  grep -qF "FROM pg_roles WHERE rolname = 'admin'" <<<"$roles"
  grep -qxF "SELECT 'CREATE DATABASE app OWNER admin' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'app')\\gexec" <<<"$roles"
  refute_grep -qE 'SUPERUSER' <(grep -vF 'NOSUPERUSER' <<<"$roles")
  # The extension, in app.
  ext="$(session_with 'CREATE EXTENSION')"
  [ "$(head -n 1 <<<"$ext")" = '--- app' ]
  grep -qxF 'CREATE EXTENSION IF NOT EXISTS vector;' <<<"$ext"
  # The password reached psql on stdin only, as an ALTER ROLE ... PASSWORD.
  grep -qxF "ALTER ROLE admin PASSWORD '$pw';" "$PG/sql"
  [ "$(cat "$PG/role_pw")" = "$pw" ]
  refute_grep -qF "$pw" "$STUB_TMP/docker.log" "$STUB_TMP/calls.log"
  [ ! -e "$INSTALL_LOG" ] || refute_grep -qF "$pw" "$INSTALL_LOG"
  # Then proven: admin opens app over the socket with it, through PGPASSWORD named on the command
  # line and valued from the environment.
  [ "$(tail -n 1 "$PG/login_pw")" = "$pw" ]
  grep -qxF "compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.setup.yml --env-file $DATA/.env exec -T -e PGPASSWORD postgres psql -X -w -U admin -d app -tA -c SELECT 1" \
    "$STUB_TMP/docker.log"
  # Every superuser session goes through the setup files, as the OS user postgres (peer).
  refute_grep -qF 'compose.expose.yml' "$STUB_TMP/docker.log"
  [ "$(grep -c ' exec -T -u postgres postgres psql ' "$STUB_TMP/docker.log")" -eq "$(grep -c '^--- ' "$PG/sql")" ]
}

@test "the session that sends the password turns statement logging off before the ALTER ROLE" {
  app_prepare
  pw="$(postgresql_password)"
  app_create_admin "$PWF"
  s="$(session_with 'PASSWORD')"
  [ "$(head -n 1 <<<"$s")" = '--- postgres' ]
  at() { grep -nxF "$1" <<<"$s" | head -n 1 | cut -d: -f1; }
  a="$(at "SET log_statement = 'none';")"
  b="$(at "SET log_min_error_statement = 'panic';")"
  c="$(at 'SET log_min_duration_statement = -1;')"
  e="$(at 'SET pg_stat_statements.track_utility = off;')"
  d="$(at "ALTER ROLE admin PASSWORD '$pw';")"
  [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ] && [ -n "$d" ] && [ -n "$e" ]
  [ "$a" -lt "$d" ] && [ "$b" -lt "$d" ] && [ "$c" -lt "$d" ] && [ "$e" -lt "$d" ]
  # psql itself prints an error without the statement's text, from the session's first line on.
  [ "$(at '\set VERBOSITY terse')" = 2 ]
  # psql runs quietly (no command tags) and stops at the first error.
  grep -qF ' exec -T -u postgres postgres psql -X -q -v ON_ERROR_STOP=1 -d postgres' "$STUB_TMP/docker.log"
  # The helper the new-password flow reuses gives the same SQL, and refuses a password of any other
  # shape before building any.
  [ "$(postgresql_password_sql "$pw")" = "$(tail -n +2 <<<"$s")" ]
  run postgresql_password_sql "x'; DROP ROLE admin; --"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  run postgresql_password_sql "$(printf 'A%.0s' {1..64})"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

@test "a rerun after the role exists changes nothing and still proves the login" {
  app_prepare
  pw="$(postgresql_password)"
  app_create_admin "$PWF"
  : >"$PG/sql"
  : >"$PG/login_pw"
  app_create_admin "$PWF"
  [ "$(cat "$PG/role_pw")" = "$pw" ]
  # The role and the database statements are guarded, so a rerun makes nothing twice; the password
  # already opens app, so it is not set again.
  grep -qF "IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'admin')" "$PG/sql"
  grep -qF "WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'app')\\gexec" "$PG/sql"
  grep -qxF 'CREATE EXTENSION IF NOT EXISTS vector;' "$PG/sql"
  refute_grep -qF 'PASSWORD' "$PG/sql"
  [ "$(cat "$PG/login_pw")" = "$pw" ]
}

@test "a rerun sets the recorded password again when it does not open app" {
  app_prepare
  pw="$(postgresql_password)"
  app_create_admin "$PWF"
  printf 'c%.0s' {1..64} >"$PG/role_pw"
  app_create_admin "$PWF"
  [ "$(cat "$PG/role_pw")" = "$pw" ]
  [ "$(tail -n 1 "$PG/login_pw")" = "$pw" ]
}

@test "app_create_admin fails when the socket login with the recorded password fails" {
  app_prepare
  : >"$PG/login_fail"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  grep -qF 'postgresql: the admin password does not open the app database over the socket' "$INSTALL_LOG"
  refute_grep -qF "$(postgresql_password)" "$INSTALL_LOG"
  # No page fallback hash is written for a step that failed.
  [ ! -e "$(p /etc/vps-apps-auth/install.hash)" ]
}

@test "app_create_admin fails when a superuser statement fails, and sets no password" {
  app_prepare
  : >"$PG/sql_fail"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  grep -qF 'postgresql: cannot create the admin role and the app database' "$INSTALL_LOG"
  [ -z "$(cat "$PG/role_pw")" ]
}

@test "app_create_admin fails with its own line when only the session that sets the password fails" {
  app_prepare
  pw="$(postgresql_password)"
  : >"$PG/pw_sql_fail"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  # The role, the database and the extension were made; the password session alone failed.
  grep -qF 'CREATE ROLE admin' "$PG/sql"
  grep -qxF 'CREATE EXTENSION IF NOT EXISTS vector;' "$PG/sql"
  grep -qF 'postgresql: cannot set the admin password' "$INSTALL_LOG"
  refute_grep -qF 'postgresql: cannot create' "$INSTALL_LOG"
  [ -z "$(cat "$PG/role_pw")" ]
  refute_grep -qF "$pw" "$INSTALL_LOG" "$STUB_TMP/docker.log"
  [[ "$output" != *"$pw"* ]]
  [ ! -e "$(p /etc/vps-apps-auth/install.hash)" ]
}

@test "app_create_admin fails without a recorded password, before it touches PostgreSQL" {
  app_prepare
  printf 'Password: not-a-generated-one\n' >"$CRED"
  : >"$STUB_TMP/docker.log"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  grep -qF 'postgresql: no generated admin password in the credentials file' "$INSTALL_LOG"
  refute_grep -qF ' exec ' "$STUB_TMP/docker.log"
}

@test "postgresql_wait_ready waits for the socket, and fails, bounded, when PostgreSQL never answers" {
  app_prepare
  echo 3 >"$PG/not_ready"
  postgresql_wait_ready
  [ "$(cat "$PG/not_ready")" = 0 ]
  [ "$(grep -c 'exec -T postgres sh -c pg_isready' "$STUB_TMP/docker.log")" -eq 4 ]
  echo 999999 >"$PG/not_ready"
  run postgresql_wait_ready
  [ "$status" -ne 0 ]
  grep -qF 'postgresql: not ready on its socket' "$INSTALL_LOG"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  [ ! -s "$PG/sql" ]
}

@test "postgresql_socket_login refuses a password of any other shape without running anything" {
  app_prepare
  : >"$STUB_TMP/docker.log"
  run postgresql_socket_login "x' OR '1"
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
  refute_grep -qF "$KEY32" "$PG/sql" "$CRED" "$DATA/page-key/password" "$STUB_TMP/docker.log"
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
  run postgresql_cert_sync
  [ "$status" -eq 1 ]
  # The proxy has a certificate for another name only.
  caddy_pair acme-v02.api.letsencrypt.org-directory other.example.com 60
  run postgresql_cert_sync
  [ "$status" -eq 1 ]
  [ -z "$(ls -A "$DATA/tls")" ]
  [ "$(reloads)" -eq 0 ]
  [ ! -e "$DATA/page-status/cert-expiry" ]
  grep -qF "postgresql: no certificate for pg.example.com in the proxy's storage yet" "$INSTALL_LOG"
  run postgresql_cert_expiry
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "certsync: a certificate for the host is staged in a root-only directory, renamed into tls/, key first, then PostgreSQL is reloaded" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory pg.example.com 60
  src="$(caddy_crt acme-v02.api.letsencrypt.org-directory)"
  log_mv
  : >"$STUB_TMP/calls.log"
  run postgresql_cert_sync
  [ "$status" -eq 0 ]
  cmp "$src" "$DATA/tls/server.crt"
  cmp "${src%.crt}.key" "$DATA/tls/server.key"
  [ "$(stat -c %a "$DATA/tls/server.key")" = 600 ]
  [ "$(stat -c %a "$DATA/tls/server.crt")" = 644 ]
  # Only the pair is left: no temp file, in tls/ or where the copies were staged.
  [ "$(ls -A "$DATA/tls" | tr '\n' ' ')" = 'server.crt server.key ' ]
  [ -z "$(ls -A "$DATA/tls-stage")" ]
  # The copies are staged beside tls/, in a directory only root can enter, never inside tls/, which
  # belongs to PostgreSQL's uid: a process with that uid cannot touch a copy before it is renamed.
  [ "$(stat -c %a "$DATA/tls-stage")" = 700 ]
  grep -qxF "chown root:root $DATA/tls-stage" "$STUB_TMP/calls.log"
  # Each file is a staged copy that gets PG_UID and its mode, then the rename into tls/ (never into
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
  [ "$(session_with pg_reload_conf)" = $'--- postgres\nSELECT pg_reload_conf();' ]
  # The expiry, for rc status and the page.
  [ "$(cat "$DATA/page-status/cert-expiry")" = "$(end_date "$src")" ]
  [ "$(stat -c %a "$DATA/page-status/cert-expiry")" = 644 ]
  run postgresql_cert_expiry
  [ "$status" -eq 0 ]
  [ "$output" = "$(end_date "$src")" ]
  # The key is on no command line and in no log.
  keyline="$(sed -n 2p "${src%.crt}.key")"
  refute_grep -qF "$keyline" "$STUB_TMP/docker.log" "$STUB_TMP/calls.log" "$INSTALL_LOG"
}

@test "certsync: the same certificate again: no write, no reload" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory pg.example.com 60
  postgresql_cert_sync
  before="$(tls_state)"
  expiry_before="$(stat -c '%i %Y' "$DATA/page-status/cert-expiry")"
  : >"$PG/sql"
  log_mv
  : >"$STUB_TMP/calls.log"
  sleep 1
  run postgresql_cert_sync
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
  caddy_pair "$le" pg.example.com 80
  caddy_pair "$zs" pg.example.com 30
  postgresql_cert_sync
  cmp "$(caddy_crt "$le")" "$DATA/tls/server.crt"
  cmp "$(caddy_crt "$le" | sed 's/\.crt$/.key/')" "$DATA/tls/server.key"
  # The other issuer now holds the later one.
  caddy_pair "$zs" pg.example.com 90
  postgresql_cert_sync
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
  caddy_pair "$le" pg.example.com 90
  make_pair "$BATS_TEST_TMPDIR/other" pg.example.com 90
  cp "$BATS_TEST_TMPDIR/other/pg.example.com.key" "$(caddy_crt "$le" | sed 's/\.crt$/.key/')"
  run postgresql_cert_sync
  [ "$status" -eq 1 ]
  [ -z "$(ls -A "$DATA/tls")" ]
  grep -qF "postgresql: skipped the certificate in $le: its key does not match it" "$INSTALL_LOG"
  # A valid one under the other issuer is taken instead.
  caddy_pair "$zs" pg.example.com 30
  run postgresql_cert_sync
  [ "$status" -eq 0 ]
  cmp "$(caddy_crt "$zs")" "$DATA/tls/server.crt"
  # A key that is no key at all is skipped too.
  rm -rf "$CADDY/caddy/certificates/$zs"
  printf 'not a key\n' >"$(caddy_crt "$le" | sed 's/\.crt$/.key/')"
  : >"$PG/sql"
  run postgresql_cert_sync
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
  caddy_pair "$le" pg.example.com 90 db.example.org
  run postgresql_cert_sync
  [ "$status" -eq 1 ]
  grep -qF "postgresql: skipped the certificate in $le: it is not for pg.example.com" "$INSTALL_LOG"
  caddy_pair "$le" pg.example.com 90 '*.example.com'
  run postgresql_cert_sync
  [ "$status" -eq 1 ]
  caddy_pair "$le" pg.example.com 90 pg.example.com.evil.test
  run postgresql_cert_sync
  [ "$status" -eq 1 ]
  [ -z "$(ls -A "$DATA/tls")" ]
  [ "$(reloads)" -eq 0 ]
}

@test "certsync: an expired certificate is skipped" {
  app_prepare
  expired_pair "$CADDY/caddy/certificates/acme-v02.api.letsencrypt.org-directory/pg.example.com" pg.example.com
  [ "$(end_date "$(caddy_crt acme-v02.api.letsencrypt.org-directory)")" = 2020-02-01 ]
  run postgresql_cert_sync
  [ "$status" -eq 1 ]
  grep -qF "postgresql: skipped the certificate in acme-v02.api.letsencrypt.org-directory: it has expired" "$INSTALL_LOG"
  [ -z "$(ls -A "$DATA/tls")" ]
}

@test "certsync: a file that leaves Caddy's storage through a link is refused" {
  app_prepare
  le=acme-v02.api.letsencrypt.org-directory
  caddy_pair "$le" pg.example.com 90
  key="$(caddy_crt "$le" | sed 's/\.crt$/.key/')"
  mv "$key" "$BATS_TEST_TMPDIR/outside.key"
  ln -s "$BATS_TEST_TMPDIR/outside.key" "$key"
  run postgresql_cert_sync
  [ "$status" -eq 1 ]
  grep -qF "postgresql: skipped the certificate in $le: a file is missing, outside the proxy's storage or not a regular file" "$INSTALL_LOG"
  [ -z "$(ls -A "$DATA/tls")" ]
}

@test "certsync: a certificate for the host that no CA in the system's bundle issued is skipped" {
  app_prepare
  le=acme-v02.api.letsencrypt.org-directory
  zs=acme.zerossl.com-v2-dv90
  # One that signs itself, for the host, with its own key: everything else about it is right.
  self_signed_pair "$CADDY/caddy/certificates/$le/pg.example.com" pg.example.com 90
  run postgresql_cert_sync
  [ "$status" -eq 1 ]
  grep -qF "postgresql: skipped the certificate in $le: it does not verify against the system's CA certificates" "$INSTALL_LOG"
  [ -z "$(ls -A "$DATA/tls")" ]
  # One a CA issued that is in no bundle of this system, chain and all.
  make_pair "$CADDY/caddy/certificates/$zs/pg.example.com" pg.example.com 90 pg.example.com rogue
  : >"$INSTALL_LOG"
  run postgresql_cert_sync
  [ "$status" -eq 1 ]
  grep -qF "postgresql: skipped the certificate in $zs: it does not verify against the system's CA certificates" "$INSTALL_LOG"
  [ -z "$(ls -A "$DATA/tls")" ]
  [ "$(reloads)" -eq 0 ]
  # The fixture CA's own, beside them, is taken.
  caddy_pair "$le" pg.example.com 30
  run postgresql_cert_sync
  [ "$status" -eq 0 ]
  cmp "$(caddy_crt "$le")" "$DATA/tls/server.crt"
}

@test "certsync: the intermediate in the stored chain is what lets the certificate verify" {
  app_prepare
  le=acme-v02.api.letsencrypt.org-directory
  caddy_pair "$le" pg.example.com 60
  crt="$(caddy_crt "$le")"
  # The certificate alone, without the intermediate the CA sent with it: the bundle has the root only.
  openssl x509 -in "$crt" -out "$BATS_TEST_TMPDIR/leaf-only.crt"
  cp "$BATS_TEST_TMPDIR/leaf-only.crt" "$crt"
  run postgresql_cert_sync
  [ "$status" -eq 1 ]
  grep -qF "postgresql: skipped the certificate in $le: it does not verify against the system's CA certificates" "$INSTALL_LOG"
}

@test "certsync: the copies get PostgreSQL's uid and their mode only after every check passed" {
  app_prepare
  le=acme-v02.api.letsencrypt.org-directory
  caddy_pair "$le" pg.example.com 60
  # The proxy's file changes between the check of the source and the check of the copy.
  eval "real_$(declare -f postgresql_cert_check)"
  postgresql_cert_check() {
    case "$1" in
      "$DATA/tls-stage/"*) echo "it is not for pg.example.com"; return 1 ;;
    esac
    real_postgresql_cert_check "$@"
  }
  : >"$STUB_TMP/calls.log"
  run postgresql_cert_sync
  [ "$status" -eq 2 ]
  grep -qF "postgresql: the certificate changed while it was copied (it is not for pg.example.com): the next run takes it" "$INSTALL_LOG"
  # Nothing was handed to PostgreSQL's uid, and no copy is left.
  refute_grep -q '^chown [0-9]' "$STUB_TMP/calls.log"
  [ -z "$(ls -A "$DATA/tls")" ]
  [ -z "$(ls -A "$DATA/tls-stage")" ]
  [ ! -e "$DATA/cert-reload-pending" ]
}

@test "certsync: copies a cut run left, in tls/ by an older release or in the staging directory, are removed" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory pg.example.com 60
  mkdir -p "$DATA/tls-stage"
  : >"$DATA/tls/.new.old1"
  : >"$DATA/tls-stage/.new.old2"
  run postgresql_cert_sync
  [ "$status" -eq 0 ]
  [ "$(ls -A "$DATA/tls" | tr '\n' ' ')" = 'server.crt server.key ' ]
  [ -z "$(ls -A "$DATA/tls-stage")" ]
}

@test "certsync: copies a cut run left are removed when the pair in tls/ is already the proxy's, with nothing else written or reloaded" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory pg.example.com 60
  postgresql_cert_sync
  before="$(tls_state)"
  : >"$DATA/tls-stage/.new.old1"
  : >"$DATA/tls/.new.old2"
  : >"$PG/sql"
  run postgresql_cert_sync
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$DATA/tls-stage")" ]
  [ "$(tls_state)" = "$before" ]
  [ "$(reloads)" -eq 0 ]
  # Only the staged copies' names are removed: any other file is left where it is.
  : >"$DATA/tls-stage/other"
  : >"$DATA/tls-stage/.new.old3"
  run postgresql_cert_sync
  [ "$status" -eq 0 ]
  [ -e "$DATA/tls-stage/other" ]
  [ ! -e "$DATA/tls-stage/.new.old3" ]
}

@test "certsync: with the pair unchanged, a staging path that became a link is refused and nothing behind it is removed" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory pg.example.com 60
  postgresql_cert_sync
  rm -rf "$DATA/tls-stage"
  mkdir -p "$BATS_TEST_TMPDIR/elsewhere"
  : >"$BATS_TEST_TMPDIR/elsewhere/.new.keep"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$DATA/tls-stage"
  run postgresql_cert_sync
  [ "$status" -eq 2 ]
  grep -qF "postgresql: cannot prepare the staging directory for the certificate" "$INSTALL_LOG"
  [ -e "$BATS_TEST_TMPDIR/elsewhere/.new.keep" ]
  [ "$(ls -A "$DATA/tls" | tr '
' ' ')" = 'server.crt server.key ' ]
}

@test "certsync: a staging path that is a link, or on another file system than tls/, is refused before anything is copied" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory pg.example.com 60
  mkdir -p "$BATS_TEST_TMPDIR/elsewhere"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$DATA/tls-stage"
  run postgresql_cert_sync
  [ "$status" -eq 2 ]
  grep -qF "postgresql: cannot prepare the staging directory for the certificate" "$INSTALL_LOG"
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
  run postgresql_cert_sync
  [ "$status" -eq 2 ]
  grep -qF "postgresql: the staging directory is not on the TLS directory's file system" "$INSTALL_LOG"
  [ -z "$(ls -A "$DATA/tls")" ]
  [ ! -e "$DATA/cert-reload-pending" ]
}

@test "certsync: a source that grows past the size limit while it is copied is not installed" {
  app_prepare
  le=acme-v02.api.letsencrypt.org-directory
  caddy_pair "$le" pg.example.com 60
  # The size is checked on the source; a file swapped in after that check is copied only up to the
  # limit and refused.
  eval "real_$(declare -f postgresql_cert_source_ok)"
  postgresql_cert_source_ok() {
    real_postgresql_cert_source_ok "$@" || return 1
    case "$2" in
      *.key) head -c $((VA_POSTGRESQL_CERT_MAX * 2)) /dev/zero >>"$2" ;;
    esac
  }
  : >"$STUB_TMP/calls.log"
  run postgresql_cert_sync
  [ "$status" -eq 2 ]
  grep -qF "postgresql: the certificate changed while it was copied" "$INSTALL_LOG"
  refute_grep -q '^chown [0-9]' "$STUB_TMP/calls.log"
  [ -z "$(ls -A "$DATA/tls")" ]
}

@test "certsync: with the PostgreSQL container not running the pair is installed, nothing is reloaded, exit 0" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory pg.example.com 60
  : >"$PG/stopped"
  run postgresql_cert_sync
  [ "$status" -eq 0 ]
  cmp "$(caddy_crt acme-v02.api.letsencrypt.org-directory)" "$DATA/tls/server.crt"
  [ "$(reloads)" -eq 0 ]
  [ -s "$DATA/page-status/cert-expiry" ]
  # Its next start reads the files: nothing is left to reload.
  [ ! -e "$DATA/cert-reload-pending" ]
  # The state comes from the container, not from a readiness check.
  grep -q ' ps --status running --quiet postgres$' "$STUB_TMP/docker.log"
  refute_grep -q 'pg_isready' "$STUB_TMP/docker.log"
  # A later run, with the container running, has nothing to reload.
  rm -f "$PG/stopped"
  run postgresql_cert_sync
  [ "$status" -eq 0 ]
  [ "$(reloads)" -eq 0 ]
}

@test "certsync: a failed reload is exit 2 and kept pending; the next run reloads exactly once" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory pg.example.com 60
  # The container runs, but the reload's exec fails.
  : >"$PG/sql_fail"
  run postgresql_cert_sync
  [ "$status" -eq 2 ]
  cmp "$(caddy_crt acme-v02.api.letsencrypt.org-directory)" "$DATA/tls/server.crt"
  grep -qF 'postgresql: PostgreSQL did not reload its configuration' "$INSTALL_LOG"
  [ -e "$DATA/cert-reload-pending" ]
  # The marker is kept outside tls/, which holds only the pair.
  [ "$(ls -A "$DATA/tls" | tr '\n' ' ')" = 'server.crt server.key ' ]
  rm -f "$PG/sql_fail"
  : >"$PG/sql"
  run postgresql_cert_sync
  [ "$status" -eq 0 ]
  [ "$(reloads)" -eq 1 ]
  [ ! -e "$DATA/cert-reload-pending" ]
  # Then nothing more.
  run postgresql_cert_sync
  [ "$status" -eq 0 ]
  [ "$(reloads)" -eq 1 ]
}

@test "certsync: a pending reload is done even when the proxy's storage has no usable certificate any more" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory pg.example.com 60
  : >"$PG/ps_fail"
  run postgresql_cert_sync
  [ "$status" -eq 2 ]
  [ -e "$DATA/cert-reload-pending" ]
  rm -f "$PG/ps_fail"
  # The proxy's storage loses the pair before the next run: the pair in tls/ is still the one
  # PostgreSQL must load.
  rm -rf "$CADDY/caddy/certificates"
  run postgresql_cert_sync
  [ "$status" -eq 1 ]
  [ "$(reloads)" -eq 1 ]
  [ ! -e "$DATA/cert-reload-pending" ]
  # A reload that fails there is an error, and stays pending.
  : >"$DATA/cert-reload-pending"
  : >"$PG/ps_fail"
  run postgresql_cert_sync
  [ "$status" -eq 2 ]
  [ -e "$DATA/cert-reload-pending" ]
}

@test "certsync: an issuer directory that is a link out of Caddy's storage is refused" {
  app_prepare
  le=acme-v02.api.letsencrypt.org-directory
  caddy_pair "$le" pg.example.com 90
  mv "$CADDY/caddy/certificates/$le" "$BATS_TEST_TMPDIR/outside-issuer"
  ln -s "$BATS_TEST_TMPDIR/outside-issuer" "$CADDY/caddy/certificates/$le"
  run postgresql_cert_sync
  [ "$status" -eq 1 ]
  grep -qF "postgresql: skipped the certificate in $le: a file is missing, outside the proxy's storage or not a regular file" "$INSTALL_LOG"
  [ -z "$(ls -A "$DATA/tls")" ]
}

@test "certsync: when the container's state cannot be read, it is exit 2 and the reload stays pending" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory pg.example.com 60
  : >"$PG/ps_fail"
  run postgresql_cert_sync
  [ "$status" -eq 2 ]
  [ "$(reloads)" -eq 0 ]
  [ -e "$DATA/cert-reload-pending" ]
  rm -f "$PG/ps_fail"
  run postgresql_cert_sync
  [ "$status" -eq 0 ]
  [ "$(reloads)" -eq 1 ]
  [ ! -e "$DATA/cert-reload-pending" ]
}

@test "certsync: the reload comes before the page's expiry, so a failed expiry write misses no reload" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory pg.example.com 60
  chmod 0555 "$DATA/page-status"
  run postgresql_cert_sync
  chmod 0755 "$DATA/page-status"
  [ "$status" -eq 2 ]
  grep -qF "postgresql: cannot write the certificate's expiry for the page" "$INSTALL_LOG"
  [ "$(reloads)" -eq 1 ]
  [ ! -e "$DATA/cert-reload-pending" ]
  [ ! -e "$DATA/page-status/cert-expiry" ]
  # The next run writes the expiry and reloads nothing more.
  run postgresql_cert_sync
  [ "$status" -eq 0 ]
  [ "$(cat "$DATA/page-status/cert-expiry")" = "$(end_date "$(caddy_crt acme-v02.api.letsencrypt.org-directory)")" ]
  [ "$(reloads)" -eq 1 ]
}

@test "certsync: the pending marker is written before the first rename" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory pg.example.com 60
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
  run postgresql_cert_sync
  [ "$status" -eq 0 ]
  [ "$(grep '^rename marker=' "$STUB_TMP/calls.log" | sort -u)" = 'rename marker=present' ]
  [ ! -e "$DATA/cert-reload-pending" ]
}

@test "certsync: without the proxy's volume or the app's PG_UID it is exit 2, and nothing is written" {
  app_prepare
  caddy_pair acme-v02.api.letsencrypt.org-directory pg.example.com 60
  : >"$STUB_TMP/no_caddy"
  run postgresql_cert_sync
  [ "$status" -eq 2 ]
  rm -f "$STUB_TMP/no_caddy"
  sed -i '/^PG_UID=/d' "$DATA/.env"
  run postgresql_cert_sync
  [ "$status" -eq 2 ]
  [ -z "$(ls -A "$DATA/tls")" ]
}

@test "certsync.sh runs only on a PostgreSQL server, and passes the exit codes on" {
  app_prepare
  mkdir -p "$(p /etc/vps-apps)"
  printf 'APP=qdrant\nVA_HOST=pg.example.com\nVA_IP=203.0.113.7\n' >"$(p /etc/vps-apps/app.env)"
  run bash "$APP_DIR/certsync.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"postgresql is not the app installed on this server"* ]]
  printf 'APP=postgresql\nVA_HOST=pg.example.com\nVA_IP=203.0.113.7\n' >"$(p /etc/vps-apps/app.env)"
  # The fakes, for the script's own bash.
  export -f docker fake_caddy_docker fake_postgres_docker fake_image_id_docker chown id
  export PG CADDY NET IMAGE_PG_UID USERS ME_UID ME_GID
  # No certificate yet: postgresql_cert_sync's 1 becomes 75 (EX_TEMPFAIL), the one exit the unit
  # counts as a success, so a 1 from anything else in the script still fails the unit.
  run bash "$APP_DIR/certsync.sh"
  [ "$status" -eq 75 ]
  caddy_pair acme-v02.api.letsencrypt.org-directory pg.example.com 60
  run bash "$APP_DIR/certsync.sh"
  [ "$status" -eq 0 ]
  cmp "$(caddy_crt acme-v02.api.letsencrypt.org-directory)" "$DATA/tls/server.crt"
  [ "$(reloads)" -eq 1 ]
  # An error is passed on as it is.
  sed -i '/^PG_UID=/d' "$DATA/.env"
  run bash "$APP_DIR/certsync.sh"
  [ "$status" -eq 2 ]
  [ -x "$APP_DIR/certsync.sh" ] || [ "$(git -C "$ROOT_DIR" ls-files -s apps/postgresql/certsync.sh | cut -d' ' -f1)" = 100755 ]
}

@test "certsync.sh: a failure of the script itself, such as a library it cannot load, is never exit 75 and fails the unit" {
  mkdir -p "$BATS_TEST_TMPDIR/broken/apps/postgresql"
  cp "$APP_DIR/certsync.sh" "$BATS_TEST_TMPDIR/broken/apps/postgresql/"
  run bash "$BATS_TEST_TMPDIR/broken/apps/postgresql/certsync.sh"
  [ "$status" -ne 0 ]
  [ "$status" -ne 75 ]
}

@test "the certificate units are written, the timers enabled, and needrestart has a decision for the service" {
  app_prepare
  svc="$(p /etc/systemd/system/vps-apps-postgresql-cert.service)"
  timer="$(p /etc/systemd/system/vps-apps-postgresql-cert.timer)"
  boot="$(p /etc/systemd/system/vps-apps-postgresql-cert-boot.timer)"
  grep -qxF 'Type=oneshot' "$svc"
  # No certificate yet (certsync.sh's exit 75) is not a failure of the unit: the proxy simply has
  # none to give. An error (exit 2), or any other failure of the script (exit 1 included), still is.
  [ "$(grep -c '^SuccessExitStatus=' "$svc")" -eq 1 ]
  grep -qxF 'SuccessExitStatus=75' "$svc"
  grep -qxF 'After=docker.service' "$svc"
  grep -qxF 'ExecStart=/bin/bash /opt/vps-apps/current/apps/postgresql/certsync.sh' "$svc"
  grep -qxF 'UMask=0077' "$svc"
  refute_grep -q '^User=' "$svc"
  # Started by its timer only.
  refute_grep -q '^\[Install\]' "$svc"
  grep -qxF 'OnCalendar=*-*-* 00/12:00:00' "$timer"
  grep -qxF 'RandomizedDelaySec=1h' "$timer"
  grep -qxF 'Persistent=true' "$timer"
  # The random delay applies to every trigger of a timer, so the run after boot is not here.
  refute_grep -q '^OnBootSec=' "$timer"
  grep -qxF 'Unit=vps-apps-postgresql-cert.service' "$timer"
  grep -qxF 'WantedBy=timers.target' "$timer"
  # A run two minutes after every boot, with no random delay, so a pair a cut run left unmatched is
  # put right within minutes: a timer of its own, for the same service.
  grep -qxF 'OnBootSec=2min' "$boot"
  grep -qxF 'Unit=vps-apps-postgresql-cert.service' "$boot"
  grep -qxF 'WantedBy=timers.target' "$boot"
  refute_grep -qE '^(RandomizedDelaySec|OnCalendar|Persistent|OnUnitActiveSec|OnActiveSec)=' "$boot"
  [ "$(stat -c %a "$svc")" = 644 ]
  [ "$(stat -c %a "$timer")" = 644 ]
  [ "$(stat -c %a "$boot")" = 644 ]
  grep -qxF 'daemon-reload' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-postgresql-cert.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-postgresql-cert-boot.timer' "$STUB_TMP/systemctl.log"
  refute_grep -qF 'enable vps-apps-postgresql-cert.service' "$STUB_TMP/systemctl.log"
  # needrestart never restarts the sync after a package upgrade (tests/needrestart.bats has the
  # inventory).
  grep -qF '$nrconf{override_rc}->{qr(^vps-apps-postgresql-cert\.service$)} = 0;' "$ROOT_DIR/base/files/needrestart-vps-apps.conf"
}

# --- Exposure: the page, the certificate, the proofs, then the port -----------------------------

EXPOSED="marker=yes files=compose.yml,compose.expose.yml postgres=expose page=expose ports=5432/tcp mode=app"
BACK_TO_SETUP="marker=no files=compose.yml,compose.setup.yml postgres=setup page=setup ports= mode=failed"

# ready_to_expose: the server as install.sh leaves it before app_expose: the setup stack up, admin
# made with its password, the host's CA bundle, and the proxy holding a certificate for the host.
ready_to_expose() {
  app_prepare
  app_up_setup
  app_create_admin "$PWF"
  fixture_ca >/dev/null
  caddy_pair acme-v02.api.letsencrypt.org-directory pg.example.com 60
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
  printf 'marker=%s files=%s postgres=%s page=%s ports=%s mode=%s\n' \
    "$([ -e "$DATA/exposed" ] && echo yes || echo no)" "$(app_compose_files | xargs -n1 basename | paste -sd,)" \
    "$(cat "$NET/postgres")" "$(cat "$NET/page")" "$ports" "$mode"
}

@test "app_expose in order: the page check, the page exposed, the certificate, PostgreSQL with the expose file, the TLS login, the plain refusal, then the port" {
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
  pg="$(line_is "$(compose_line expose 'up -d postgres')")"
  ready="$(grep -n ' exec -T postgres sh -c pg_isready' "$STUB_TMP/docker.log" | tail -n 1 | cut -d: -f1)"
  tls="$(line_of ' sslmode=verify-full ')"
  plain="$(line_of ' sslmode=disable ')"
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
  [ "$plain" -lt "$fw" ]
  # The port is the last thing done, and each service gets one exposed start.
  [ "$fw" -eq "$(wc -l <"$STUB_TMP/docker.log")" ]
  [ "$(grep -c 'compose.expose.yml.* up -d' "$STUB_TMP/docker.log")" -eq 2 ]
  # PostgreSQL was recreated with the certificate already in tls/.
  cmp "$(caddy_crt acme-v02.api.letsencrypt.org-directory)" "$DATA/tls/server.crt"
  # Both layers of the firewall let 5432 in.
  grep -qxF '    tcp dport 5432 accept' "$(p /etc/vps-apps/vps-apps.nft)"
  grep -qF -- '--ctorigdstport 5432 -j RETURN' "$(p /etc/vps-apps/docker-user.v4)"
}

@test "the proofs run in a one-off container of the pinned image on the host network, unprivileged, with the password by name only" {
  ready_to_expose
  pw="$(postgresql_password)"
  image="$(postgresql_env_get POSTGRES_IMAGE)"
  [[ "$image" =~ ^pgvector/pgvector@sha256:[0-9a-f]{64}$ ]]
  app_expose
  ca="$(p /etc/ssl/certs/ca-certificates.crt)"
  flags="run --rm --pull never --network host --read-only --cap-drop ALL --security-opt no-new-privileges --user 999"
  mount="--mount type=bind,source=$ca,target=/etc/vps-apps/ca.crt,readonly"
  conn="host=pg.example.com hostaddr=203.0.113.10 port=5432 dbname=app user=admin"
  opts="sslrootcert=/etc/vps-apps/ca.crt gssencmode=disable connect_timeout=10"
  grep -qxF "$flags -e PGPASSWORD $mount --entrypoint psql $image $conn sslmode=verify-full $opts -X -w -tA -c SELECT 1" "$STUB_TMP/docker.log"
  # The plain attempt gets no password at all: the hba rule refuses it before one is asked.
  grep -qxF "$flags $mount --entrypoint psql $image $conn sslmode=disable $opts -X -w -tA -c SELECT 1" "$STUB_TMP/docker.log"
  [ "$(cat "$NET/run_pw")" = "$(printf '%s\n' "$pw" '')" ]
  refute_grep -qF "$pw" "$STUB_TMP/docker.log" "$INSTALL_LOG"
  [ ! -e "$STUB_TMP/calls.log" ] || refute_grep -qF "$pw" "$STUB_TMP/calls.log"
  # Never inside the PostgreSQL container: its own traffic to the public address is dropped.
  refute_grep -qE 'exec .*postgres psql .*(sslmode|hostaddr)' "$STUB_TMP/docker.log"
}

@test "postgresql_tls_login and postgresql_plain_refused refuse to run without a password of the generated shape, the pinned image, PostgreSQL's uid, a valid address or the CA bundle" {
  ready_to_expose
  echo expose >"$NET/postgres"
  postgresql_cert_sync
  pw="$(postgresql_password)"
  postgresql_tls_login "$pw"
  postgresql_plain_refused
  : >"$STUB_TMP/docker.log"
  for bad in '' short "${pw^^}" "$pw$pw"; do
    run postgresql_tls_login "$bad"
    [ "$status" -ne 0 ]
  done
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/env"
  sed -i 's|^POSTGRES_IMAGE=.*|POSTGRES_IMAGE=pgvector/pgvector:pg18-trixie|' "$DATA/.env"
  run postgresql_tls_login "$pw"
  [ "$status" -ne 0 ]
  run postgresql_plain_refused
  [ "$status" -ne 0 ]
  cp "$BATS_TEST_TMPDIR/env" "$DATA/.env"
  sed -i 's|^PG_UID=.*|PG_UID=0|' "$DATA/.env"
  run postgresql_tls_login "$pw"
  [ "$status" -ne 0 ]
  cp "$BATS_TEST_TMPDIR/env" "$DATA/.env"
  VA_IP=203.0.113 run postgresql_tls_login "$pw"
  [ "$status" -ne 0 ]
  mv "$(p /etc/ssl/certs/ca-certificates.crt)" "$BATS_TEST_TMPDIR/ca.moved"
  run postgresql_tls_login "$pw"
  [ "$status" -ne 0 ]
  refute_grep -q 'entrypoint psql' "$STUB_TMP/docker.log"
}

@test "postgresql_plain_refused holds only for PostgreSQL's hba refusal of a connection without encryption" {
  ready_to_expose
  # Nothing answers on 5432: refused, but not by PostgreSQL's rule.
  run postgresql_plain_refused
  [ "$status" -ne 0 ]
  echo expose >"$NET/postgres"
  postgresql_plain_refused
  : >"$NET/plain_nopw"
  run postgresql_plain_refused
  [ "$status" -ne 0 ]
  mv "$NET/plain_nopw" "$NET/plain_in"
  run postgresql_plain_refused
  [ "$status" -ne 0 ]
}

@test "no certificate in time: the step fails after 60 tries 5 seconds apart, PostgreSQL stays on the setup file, the port is not opened" {
  ready_to_expose
  mv "$CADDY/caddy" "$BATS_TEST_TMPDIR/caddy.moved"
  sleep() { printf 'sleep %s\n' "$*" >>"$STUB_TMP/calls.log"; }
  trace_steps
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(grep -c 'volume inspect --format' "$STUB_TMP/docker.log")" -eq 60 ]
  [ "$(grep -cx 'sleep 5' "$STUB_TMP/calls.log")" -eq 59 ]
  [ "$(stack_state)" = "$BACK_TO_SETUP" ]
  [ "$(line_is "$(compose_line expose 'up -d postgres')")" -eq 0 ]
  refute_grep -q 'entrypoint psql' "$STUB_TMP/docker.log"
  refute_grep -qx firewall_apply "$STUB_TMP/docker.log"
  [ -z "$(ls -A "$DATA/tls")" ]
  grep -qF 'postgresql: no certificate for pg.example.com from the proxy after 60 tries' "$INSTALL_LOG"
}

@test "a certificate that comes during the wait is installed, and the exposure goes on" {
  ready_to_expose
  mv "$CADDY/caddy" "$BATS_TEST_TMPDIR/caddy.moved"
  sleep() {
    printf 'sleep %s\n' "$*" >>"$STUB_TMP/calls.log"
    if [ "$(grep -cx 'sleep 5' "$STUB_TMP/calls.log")" -eq 2 ]; then
      caddy_pair acme-v02.api.letsencrypt.org-directory pg.example.com 60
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
  grep -qF 'postgresql: the certificate for pg.example.com could not be installed' "$INSTALL_LOG"
}

@test "TLS proof fails: the stack goes back to setup, the marker is removed, the port is not opened" {
  ready_to_expose
  trace_steps
  : >"$NET/tls_fail"
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(stack_state)" = "$BACK_TO_SETUP" ]
  # PostgreSQL had been recreated with the expose file; the setup start after the proof takes the
  # published port away, then the failed page is shown.
  tls="$(line_of ' sslmode=verify-full ')"
  back="$(grep -nxF "$(compose_line setup 'up -d')" "$STUB_TMP/docker.log" | tail -n 1 | cut -d: -f1)"
  failed="$(line_is 'set_site_mode failed')"
  [ "$(line_is "$(compose_line expose 'up -d postgres')")" -lt "$tls" ]
  [ "$tls" -lt "$back" ]
  [ "$back" -lt "$failed" ]
  refute_grep -qF ' sslmode=disable ' "$STUB_TMP/docker.log"
  refute_grep -qx firewall_apply "$STUB_TMP/docker.log"
  grep -qF 'postgresql: refusing to expose, admin cannot log in over TLS on pg.example.com:5432' "$INSTALL_LOG"
}

@test "a plain connection that is not refused by PostgreSQL's hba rule stops the exposure, back on the setup file" {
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
  grep -qF 'postgresql: refusing to expose, a connection without TLS is not refused by the hba rules' "$INSTALL_LOG"
}

@test "a failed start of the exposed page or of PostgreSQL goes back to the setup file, the port closed" {
  ready_to_expose
  for step in 'up -d page' 'up -d postgres'; do
    compose_line expose "$step" >"$NET/up_fail"
    run app_expose
    [ "$status" -ne 0 ]
    [ "$(stack_state)" = "$BACK_TO_SETUP" ]
  done
  refute_grep -q 'entrypoint psql' "$STUB_TMP/docker.log"
}

@test "a setup start that fails while going back takes the stack down" {
  ready_to_expose
  : >"$NET/tls_fail"
  eval "outer_$(declare -f docker)"
  docker() {
    if [[ " $* " == *" sslmode=verify-full "* ]]; then
      compose_line setup 'up -d' >"$NET/up_fail"
    fi
    outer_docker "$@"
  }
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(cat "$NET/postgres") $(cat "$NET/page")" = "down down" ]
  [ ! -e "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = failed ]
}

@test "a firewall that cannot open 5432 stops the exposure, back on the setup file" {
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
  : >"$PG/auth_down"
  run app_expose
  [ "$status" -ne 0 ]
  grep -qF 'postgresql: refusing to expose, the password check does not answer' "$INSTALL_LOG"
  mv "$PG/auth_down" "$NET/page_open"
  run app_expose
  [ "$status" -ne 0 ]
  grep -qF 'postgresql: refusing to expose, the server page does not enforce its login' "$INSTALL_LOG"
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
  grep -qF 'postgresql: refusing to expose, no valid server address' "$INSTALL_LOG"
  sed -i 's/^Password: .*/Password: x/' "$CRED"
  run app_expose
  [ "$status" -ne 0 ]
  grep -qF 'postgresql: refusing to expose, no generated admin password in the credentials file' "$INSTALL_LOG"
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

@test "an earlier run's 5432 stays listed through a failure, with nothing published, and is never listed twice" {
  ready_to_expose
  mkdir -p "$(p /etc/vps-apps)"
  printf '8443/tcp\n5432/tcp\n' >"$(p /etc/vps-apps/open-ports)"
  : >"$NET/plain_in"
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(cat "$(p /etc/vps-apps/open-ports)")" = $'8443/tcp\n5432/tcp' ]
  [ "$(cat "$NET/postgres")" = setup ]
  mv "$NET/plain_in" "$BATS_TEST_TMPDIR/plain_in.moved"
  app_expose
  [ "$(cat "$(p /etc/vps-apps/open-ports)")" = $'8443/tcp\n5432/tcp' ]
  [ "$(cat "$NET/postgres") $(cat "$NET/page")" = "expose expose" ]
  [ -e "$DATA/exposed" ]
}

# fake_https: curl as a browser on https://<host> through the proxy: /_server/ sends to the login
# (303) and /_server/login is the form; NET/https_open makes /_server/ show a page without a session.
fake_https() {
  curl() {
    printf '%s\n' "$*" >>"$STUB_TMP/curl.log"
    case " $* " in
      *" --resolve pg.example.com:443:127.0.0.1 https://pg.example.com/_server/ ")
        if [ -e "$NET/https_open" ]; then
          printf 'HTTP/2 200\r\n\r\n'
        else
          printf 'HTTP/2 303\r\nlocation: /_server/login\r\n\r\n'
        fi
        ;;
      *" --resolve pg.example.com:443:127.0.0.1 https://pg.example.com/_server/login ")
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
  grep -qF 'https://pg.example.com/_server/login' "$STUB_TMP/curl.log"
  [ "$(grep -c ' sslmode=verify-full ' "$STUB_TMP/docker.log")" -eq 2 ]
  : >"$NET/https_open"
  run app_ready_check
  [ "$status" -ne 0 ]
  mv "$NET/https_open" "$PG/auth_down"
  run app_ready_check
  [ "$status" -ne 0 ]
  mv "$PG/auth_down" "$NET/tls_fail"
  run app_ready_check
  [ "$status" -ne 0 ]
  mv "$NET/tls_fail" "$BATS_TEST_TMPDIR/tls_fail.moved"
  echo setup >"$NET/postgres"
  run app_ready_check
  [ "$status" -ne 0 ]
  echo expose >"$NET/postgres"
  app_ready_check
}

@test "app_domain_added updates VA_SITE_ADDRS and recreates the page only" {
  ready_to_expose
  app_expose
  mkdir -p "$(p /etc/vps-apps)"
  printf 'db.example.org\n' >"$(p /etc/vps-apps/domains)"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
  before="$(tls_state)"
  sql_before="$(cat "$PG/sql")"
  : >"$STUB_TMP/docker.log"
  app_domain_added db.example.org
  grep -qxF 'VA_SITE_ADDRS="pg.example.com db.example.org"' "$DATA/.env"
  [ "$(grep -v '^VA_SITE_ADDRS=' "$DATA/.env")" = "$(grep -v '^VA_SITE_ADDRS=' "$BATS_TEST_TMPDIR/env.before")" ]
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  # One compose call: the page, recreated with the expose file. PostgreSQL is not restarted, and
  # the certificate is not touched.
  [ "$(cat "$STUB_TMP/docker.log")" = "$(compose_line expose 'up -d page')" ]
  [ "$(tls_state)" = "$before" ]
  [ "$(cat "$PG/sql")" = "$sql_before" ]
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
  py_class test_postgresql_page.WhatItShows
}

@test "page.py: Make a new password asks to confirm, then drops one empty request and shows it waiting" {
  py_class test_postgresql_page.TheNewPassword
}

@test "the real page, after a login with the root password, shows the password and the name the install recorded" {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  app_prepare
  pw="$(postgresql_password)"
  printf '2027-03-01\n' >"$DATA/page-status/cert-expiry"
  start_auth "$(p /run/vps-apps-auth/auth.sock)"
  PAGE_LOG="$BATS_TEST_TMPDIR/page.log"
  POSTGRESQL_PAGE_PASSWORD="$DATA/page-key/password" POSTGRESQL_PAGE_STATUS_DIR="$DATA/page-status" \
    POSTGRESQL_PAGE_INBOX="$(p /run/vps-apps-postgresql/inbox)" POSTGRESQL_PAGE_BIND=127.0.0.1 POSTGRESQL_PAGE_PORT=0 \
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
  grep -qF '<code id="host">pg.example.com</code>' "$BATS_TEST_TMPDIR/page.html"
  grep -qF '2027-03-01' "$BATS_TEST_TMPDIR/page.html"
  refute_grep -qF 'db.example.org:5432' "$BATS_TEST_TMPDIR/page.html"
  refute_grep -qF "$pw" "$PAGE_LOG" "$BATS_TEST_TMPDIR/auth.log"
}

# --- A new password (newpass.sh and its units) --------------------------------------------------

# exposed_postgresql: installed and exposed, admin's recorded password in force; OLD is it. The
# logs start empty.
exposed_postgresql() {
  ready_to_expose
  app_expose
  OLD="$(postgresql_password)"
  PENDING="$DATA/password.pending"
  : >"$STUB_TMP/docker.log"
  : >"$STUB_TMP/calls.log"
  : >"$PG/sql"
  : >"$PG/login_pw"
  : >"$NET/run_pw"
}

# new_pass_request: what the page leaves in the inbox, as the page user (the test's own uid).
new_pass_request() {
  (
    umask 077
    : >"$(p /run/vps-apps-postgresql/inbox)/request"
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

@test "a new password: pending written first, ALTER ROLE over the socket, new proved over TLS, old refused, then the credentials and page copy rewritten and pending removed" {
  exposed_postgresql
  trace_writes
  new_pass_request
  run postgresql_newpass_request
  [ "$status" -eq 0 ]
  new="$(postgresql_password)"
  [[ "$new" =~ ^[0-9a-f]{64}$ ]]
  [ "$new" != "$OLD" ]
  [ "$(cat "$PG/role_pw")" = "$new" ]
  [ "$(cat "$DATA/page-key/password")" = "$new" ]
  [ "$(stat -c %a "$CRED")" = 600 ]
  [ "$(stat -c %a "$DATA/page-key/password")" = 640 ]
  grep -qxF "Connection string: postgresql://admin:$new@pg.example.com:5432/app?sslmode=verify-full&sslrootcert=system" "$CRED"
  [ ! -e "$PENDING" ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = done ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$DONE_MSG" ]
  [ -z "$(ls -A "$(p /run/vps-apps-postgresql/inbox)")" ]
  # In this order: the pending file, the ALTER ROLE as the superuser over the socket, the TLS login
  # with the new password, the TLS login with the old one, then the credentials and the page copy.
  pending="$(line_is "write $PENDING")"
  alter="$(line_of ' exec -T -u postgres postgres psql ')"
  tls_new="$(grep -n ' sslmode=verify-full ' "$STUB_TMP/docker.log" | sed -n 1p | cut -d: -f1)"
  tls_old="$(grep -n ' sslmode=verify-full ' "$STUB_TMP/docker.log" | sed -n 2p | cut -d: -f1)"
  cred="$(line_is "write $CRED")"
  copy="$(line_is "write $DATA/page-key/password")"
  [ "$pending" -gt 0 ] && [ "$pending" -lt "$alter" ] && [ "$alter" -lt "$tls_new" ] && [ "$tls_new" -lt "$tls_old" ]
  [ "$tls_old" -lt "$cred" ] && [ "$cred" -lt "$copy" ]
  [ "$(grep -c ' sslmode=verify-full ' "$STUB_TMP/docker.log")" -eq 2 ]
  [ "$(cat "$NET/run_pw")" = "$(printf '%s\n' "$new" "$OLD")" ]
  # The ALTER ROLE ran in the maintenance database with statement logging off.
  s="$(session_with "ALTER ROLE admin PASSWORD '$new';")"
  [ "$(head -n 1 <<<"$s")" = '--- postgres' ]
  grep -qxF "SET log_statement = 'none';" <<<"$s"
  for k in "$OLD" "$new"; do
    refute_grep -qF "$k" "$STUB_TMP/docker.log" "$STUB_TMP/calls.log" "$DATA/page-status/status.json"
    [[ "$output" != *"$k"* ]]
  done
}

@test "the new password is not proved: ALTER ROLE back to the old one, files unchanged, pending removed, status failed" {
  exposed_postgresql
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  cp "$DATA/page-key/password" "$BATS_TEST_TMPDIR/copy"
  : >"$NET/tls_fail"
  new_pass_request
  run postgresql_newpass_request
  [ "$status" -ne 0 ]
  [ "$(cat "$PG/role_pw")" = "$OLD" ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  cmp "$DATA/page-key/password" "$BATS_TEST_TMPDIR/copy"
  [ ! -e "$PENDING" ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$FAILED_MSG" ]
  # Two password sessions: the new one, then the old one back; the old one proved over the socket.
  [ "$(grep -c '^ALTER ROLE admin PASSWORD ' "$PG/sql")" -eq 2 ]
  [ "$(grep '^ALTER ROLE admin PASSWORD ' "$PG/sql" | tail -n 1)" = "ALTER ROLE admin PASSWORD '$OLD';" ]
  [ "$(tail -n 1 "$PG/login_pw")" = "$OLD" ]
  [[ "$output" == *"the new password could not be proved"* ]]
  [[ "$output" != *"$OLD"* ]]
}

@test "a new password the old one still opens is not proved, and the old one comes back" {
  exposed_postgresql
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  # PostgreSQL lets any password in over TLS: the old one is not refused.
  : >"$NET/tls_any"
  new_pass_request
  run postgresql_newpass_request
  [ "$status" -ne 0 ]
  [ "$(cat "$PG/role_pw")" = "$OLD" ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  [ ! -e "$PENDING" ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$FAILED_MSG" ]
}

@test "the old password failing by a network error does not count as refused" {
  exposed_postgresql
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  new_pass_request
  # The new password gets in; then the server stops answering, so the old one is never refused by
  # its password.
  eval "net_$(declare -f docker)"
  docker() {
    if [[ " $* " == *" sslmode=verify-full "* ]] && [ "$(grep -c ' sslmode=verify-full ' "$STUB_TMP/docker.log")" -ge 1 ]; then
      : >"$NET/tls_down"
    fi
    net_docker "$@"
  }
  run postgresql_newpass_request
  [ "$status" -ne 0 ]
  [ "$(cat "$PG/role_pw")" = "$OLD" ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
}

@test "the old password cannot be put back: the pending file stays for the next run, and the page says so" {
  exposed_postgresql
  : >"$NET/tls_fail"
  new_pass_request
  # The first password session (the new one) works; every later one fails.
  eval "pg_$(declare -f docker)"
  docker() {
    if [[ " $* " == *" exec -T -u postgres postgres psql "* ]] && grep -q '^ALTER ROLE' "$PG/sql"; then
      : >"$PG/pw_sql_fail"
    fi
    pg_docker "$@"
  }
  run postgresql_newpass_request
  [ "$status" -ne 0 ]
  new="$(cat "$PG/role_pw")"
  [ "$new" != "$OLD" ]
  [ "$(cat "$PENDING")" = "$new" ]
  [ "$(stat -c %a "$PENDING")" = 600 ]
  [ "$(postgresql_password)" = "$OLD" ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
  [[ "$(jq -r .message "$DATA/page-status/status.json")" == "The password was not changed, and the old one could not be put back yet."* ]]
  # The next run makes the files agree with the password that works.
  rm -f "$PG/pw_sql_fail" "$NET/tls_fail"
  eval "$(declare -f pg_docker | sed '1s/^pg_docker/docker/')"
  run postgresql_newpass_recover
  [ "$status" -eq 0 ]
  [ "$(postgresql_password)" = "$new" ]
  [ "$(cat "$DATA/page-key/password")" = "$new" ]
  [ ! -e "$PENDING" ]
}

@test "interrupted after ALTER ROLE: --recover finds the pending password works and the recorded one does not, and rewrites the files to the pending one" {
  exposed_postgresql
  new="$(printf 'd%.0s' {1..64})"
  pending_is "$new"
  postgresql_set_admin_password "$new"
  postgresql_write_status working "The new password is being set and checked."
  : >"$STUB_TMP/docker.log"
  : >"$PG/sql"
  run postgresql_newpass_recover
  [ "$status" -eq 0 ]
  [ "$(postgresql_password)" = "$new" ]
  [ "$(cat "$DATA/page-key/password")" = "$new" ]
  [ "$(cat "$PG/role_pw")" = "$new" ]
  [ ! -e "$PENDING" ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = done ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$DONE_MSG" ]
  # Decided over the socket: no password was set, no client went over the network.
  [ ! -s "$PG/sql" ]
  refute_grep -qF ' sslmode=' "$STUB_TMP/docker.log"
  [[ "$output" == *"the pending password"* ]]
  for k in "$OLD" "$new"; do
    refute_grep -qF "$k" "$STUB_TMP/docker.log"
    [[ "$output" != *"$k"* ]]
  done
}

@test "interrupted before ALTER ROLE: --recover finds the recorded password works and drops the pending one" {
  exposed_postgresql
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  new="$(printf 'd%.0s' {1..64})"
  pending_is "$new"
  postgresql_write_status working "The new password is being set and checked."
  run postgresql_newpass_recover
  [ "$status" -eq 0 ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  [ "$(cat "$DATA/page-key/password")" = "$OLD" ]
  [ "$(cat "$PG/role_pw")" = "$OLD" ]
  [ ! -e "$PENDING" ]
  [ ! -s "$PG/sql" ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$FAILED_MSG" ]
}

@test "--recover when neither the pending nor the recorded password works: admin gets the recorded one again, proved" {
  exposed_postgresql
  new="$(printf 'd%.0s' {1..64})"
  pending_is "$new"
  # A password neither file holds, as after a credentials line that app_prepare had to make again.
  printf 'e%.0s' {1..64} >"$PG/role_pw"
  run postgresql_newpass_recover
  [ "$status" -eq 0 ]
  [ "$(cat "$PG/role_pw")" = "$OLD" ]
  [ "$(postgresql_password)" = "$OLD" ]
  [ "$(cat "$DATA/page-key/password")" = "$OLD" ]
  [ ! -e "$PENDING" ]
  [ "$(tail -n 1 "$PG/login_pw")" = "$OLD" ]
  s="$(session_with 'PASSWORD')"
  grep -qxF "SET log_statement = 'none';" <<<"$s"
  [[ "$output" == *"neither the pending nor the recorded password opens app"* ]]
  [[ "$output" != *"$OLD"* && "$output" != *"$new"* ]]
}

CHANGED_MSG='The password shown here no longer opens the database: it was changed outside this page. Make a new password to get one that works again.'

@test "--recover with no pending file: the recorded password is proved and the page copy follows it" {
  exposed_postgresql
  printf '%s\n' "$(printf 'f%.0s' {1..64})" >"$DATA/page-key/password"
  run postgresql_newpass_recover
  [ "$status" -eq 0 ]
  [ "$(cat "$DATA/page-key/password")" = "$OLD" ]
  [ ! -s "$PG/sql" ]
  # A role whose password is not the recorded one, with no change of ours in flight, is the
  # customer's own: it is left alone, and so are the files.
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  printf 'e%.0s' {1..64} >"$PG/role_pw"
  run postgresql_newpass_recover
  [ "$status" -eq 0 ]
  [ "$(cat "$PG/role_pw")" = "$(printf 'e%.0s' {1..64})" ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  [ "$(cat "$DATA/page-key/password")" = "$OLD" ]
  [ ! -s "$PG/sql" ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$CHANGED_MSG" ]
}

@test "a password the customer set themselves survives every reboot, the page says so, and a new password still works" {
  exposed_postgresql
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  # The customer ran \password in psql: PostgreSQL has their own password now.
  mine="$(printf '7%.0s' {1..64})"
  printf '%s' "$mine" >"$PG/role_pw"
  # Two reboots: the check at boot runs as its unit does, newpass.sh --recover.
  for boot in 1 2; do
    run postgresql_newpass_recover
    [ "$status" -eq 0 ]
    [ "$(cat "$PG/role_pw")" = "$mine" ]
    cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
    refute_grep -qF PASSWORD "$PG/sql"
    [ "$(jq -r .message "$DATA/page-status/status.json")" = "$CHANGED_MSG" ]
    [[ "$output" == *"changed outside the page, and is left as it is"* ]]
    [[ "$output" != *"$mine"* && "$output" != *"$OLD"* ]]
  done
  # Make a new password: set as the superuser over the socket, proved, and the files follow.
  new_pass_request
  run postgresql_newpass_request
  [ "$status" -eq 0 ]
  new="$(postgresql_password)"
  [ "$new" != "$OLD" ] && [ "$new" != "$mine" ]
  [ "$(cat "$PG/role_pw")" = "$new" ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$DONE_MSG" ]
}

@test "the warning about a password changed outside the page goes once the recorded one opens app again" {
  exposed_postgresql
  printf 'e%.0s' {1..64} >"$PG/role_pw"
  postgresql_newpass_recover
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$CHANGED_MSG" ]
  printf '%s' "$OLD" >"$PG/role_pw"
  postgresql_newpass_recover
  [ "$(jq -r .state "$DATA/page-status/status.json")" = none ]
}

@test "--recover at boot leaves a stack with no PostgreSQL container, or one stopped on purpose, alone and waits for nothing" {
  exposed_postgresql
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  new="$(printf 'd%.0s' {1..64})"
  pending_is "$new"
  echo 999999 >"$PG/not_ready"
  echo down >"$NET/postgres"
  SECONDS=0
  run postgresql_newpass_recover
  [ "$status" -eq 0 ]
  [[ "$output" == *"there is no PostgreSQL container"* ]]
  for state in exited dead paused; do
    echo "$state" >"$PG/container_state"
    run postgresql_newpass_recover
    [ "$status" -eq 0 ]
    [[ "$output" == *"PostgreSQL is stopped ($state)"* ]]
  done
  # Nothing waited for, nothing checked, nothing changed.
  [ "$SECONDS" -lt 2 ]
  refute_grep -qF 'pg_isready' "$STUB_TMP/docker.log"
  [ "$(cat "$PENDING")" = "$new" ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  # A state compose cannot report is not taken for a stopped stack.
  : >"$PG/ps_fail"
  run postgresql_newpass_recover
  [ "$status" -ne 0 ]
  [ "$(cat "$PENDING")" = "$new" ]
  # A container that is starting gets the bounded wait.
  rm -f "$PG/ps_fail"
  echo restarting >"$PG/container_state"
  run postgresql_newpass_recover
  [ "$status" -ne 0 ]
  grep -qF 'pg_isready' "$STUB_TMP/docker.log"
}

@test "app_prepare writes the credentials under the new-password lock" {
  command -v flock >/dev/null || skip "no flock on this machine"
  app_prepare
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  flock "$DATA/.newpass.lock" sleep 4 &
  holder=$!
  sleep 0.5
  rm -f "$CRED"
  VA_POSTGRESQL_NEWPASS_LOCK_WAIT=1 run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$CRED" ]
  grep -qF 'postgresql: cannot write the credentials file and the page' "$INSTALL_LOG"
  wait "$holder"
  cp "$BATS_TEST_TMPDIR/cred" "$CRED"
  app_prepare
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
}

@test "--recover before exposure with no pending file leaves the install alone" {
  app_prepare
  app_up_setup
  app_create_admin "$PWF"
  printf 'e%.0s' {1..64} >"$PG/role_pw"
  : >"$STUB_TMP/docker.log"
  run postgresql_newpass_recover
  [ "$status" -eq 0 ]
  [ ! -s "$STUB_TMP/docker.log" ]
  [ "$(cat "$PG/role_pw")" = "$(printf 'e%.0s' {1..64})" ]
}

@test "--recover waits, bounded, for PostgreSQL, then fails without touching anything" {
  exposed_postgresql
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  new="$(printf 'd%.0s' {1..64})"
  pending_is "$new"
  echo 999999 >"$PG/not_ready"
  run postgresql_newpass_recover
  [ "$status" -ne 0 ]
  [ "$(cat "$PENDING")" = "$new" ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  [ ! -s "$PG/sql" ]
  [[ "$output" == *"not ready"* ]]
}

@test "--recover that cannot tell whether a password works changes nothing" {
  exposed_postgresql
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  new="$(printf 'd%.0s' {1..64})"
  pending_is "$new"
  : >"$PG/login_fail"
  run postgresql_newpass_recover
  [ "$status" -ne 0 ]
  [ "$(cat "$PENDING")" = "$new" ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  [ ! -s "$PG/sql" ]
}

@test "a pending file that holds no generated password is dropped" {
  exposed_postgresql
  printf 'not a password\n' >"$PENDING"
  run postgresql_newpass_recover
  [ "$status" -eq 0 ]
  [ ! -e "$PENDING" ]
  [ "$(postgresql_password)" = "$OLD" ]
}

@test "a run with a request first finishes an earlier interrupted change, then makes the new password" {
  exposed_postgresql
  cut="$(printf 'd%.0s' {1..64})"
  pending_is "$cut"
  postgresql_set_admin_password "$cut"
  : >"$NET/run_pw"
  eval "traced_$(declare -f postgresql_write_status)"
  postgresql_write_status() {
    printf '%s\n' "$1" >>"$BATS_TEST_TMPDIR/states"
    traced_postgresql_write_status "$@"
  }
  new_pass_request
  run postgresql_newpass_request
  [ "$status" -eq 0 ]
  new="$(postgresql_password)"
  [ "$new" != "$cut" ] && [ "$new" != "$OLD" ]
  [ "$(cat "$PG/role_pw")" = "$new" ]
  [ ! -e "$PENDING" ]
  # Settling the cut change wrote its own "done"; the page shows this change in progress again
  # until it ends, so no second request is asked for from a "done" page meanwhile.
  [ "$(paste -sd' ' "$BATS_TEST_TMPDIR/states")" = "working done working done" ]
  # The old password proved refused is the one that was in force: the cut run's.
  [ "$(cat "$NET/run_pw")" = "$(printf '%s\n' "$new" "$cut")" ]
}

@test "the password never appears in argv" {
  exposed_postgresql
  new_pass_request
  postgresql_newpass_request
  new="$(postgresql_password)"
  cut="$(printf 'd%.0s' {1..64})"
  pending_is "$cut"
  printf 'e%.0s' {1..64} >"$PG/role_pw"
  postgresql_newpass_recover
  : >"$NET/tls_fail"
  new_pass_request
  postgresql_newpass_request || true
  # Every docker call (compose exec, the one-off clients) and every recorded command line.
  [ -s "$STUB_TMP/docker.log" ]
  for k in "$OLD" "$new" "$cut"; do
    refute_grep -qF "$k" "$STUB_TMP/docker.log" "$STUB_TMP/calls.log" "$DATA/page-status/status.json"
    [ ! -e "$INSTALL_LOG" ] || refute_grep -qF "$k" "$INSTALL_LOG"
  done
  # The passwords reached the clients through PGPASSWORD, named on their command lines only.
  grep -qF ' -e PGPASSWORD ' "$STUB_TMP/docker.log"
}

@test "a request that is not an empty file of the page user is dropped without a new password" {
  exposed_postgresql
  inbox="$(p /run/vps-apps-postgresql/inbox)"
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
    run postgresql_newpass_request
    [ "$status" -ne 0 ] || { echo "taken: $kind"; return 1; }
    [ ! -e "$inbox/request" ] && [ ! -L "$inbox/request" ]
    [ "$(postgresql_password)" = "$OLD" ]
    [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
  done
  # No password session ran, and nothing is left in the work directory.
  [ ! -s "$PG/sql" ]
  [ -z "$(ls -A "$(p /run/vps-apps-postgresql/work)")" ]
}

@test "no request: nothing changes" {
  exposed_postgresql
  cp "$DATA/page-status/status.json" "$BATS_TEST_TMPDIR/before"
  run postgresql_newpass_request
  [ "$status" -eq 0 ]
  cmp "$DATA/page-status/status.json" "$BATS_TEST_TMPDIR/before"
  [ ! -s "$STUB_TMP/docker.log" ]
}

@test "before exposure a request changes nothing and says so" {
  app_prepare
  app_up_setup
  app_create_admin "$PWF"
  pw="$(postgresql_password)"
  : >"$PG/sql"
  new_pass_request
  run postgresql_newpass_request
  [ "$status" -ne 0 ]
  [ "$(postgresql_password)" = "$pw" ]
  [ ! -s "$PG/sql" ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
}

@test "one change at a time: a request that comes while another run holds the lock waits for it" {
  command -v flock >/dev/null || skip "no flock on this machine"
  exposed_postgresql
  new_pass_request
  : >>"$DATA/.newpass.lock"
  flock "$DATA/.newpass.lock" sleep 4 &
  holder=$!
  sleep 0.5
  VA_POSTGRESQL_NEWPASS_LOCK_WAIT=1 run postgresql_newpass_request
  [ "$status" -ne 0 ]
  # The request is left for the run after the one that holds the lock; nothing changed.
  [ -e "$(p /run/vps-apps-postgresql/inbox)/request" ]
  [ "$(postgresql_password)" = "$OLD" ]
  [ ! -s "$PG/sql" ]
  wait "$holder"
  run postgresql_newpass_request
  [ "$status" -eq 0 ]
  [ "$(postgresql_password)" != "$OLD" ]
  # By default a run waits 300 seconds for the lock, well inside the units' 10 minute timeout.
  grep -qF 'flock -w "${VA_POSTGRESQL_NEWPASS_LOCK_WAIT:-300}" 8' "$APP_DIR/app.sh"
  grep -qxF 'TimeoutStartSec=10min' "$(p /etc/systemd/system/vps-apps-postgresql-newpass.service)"
}

@test "a run that dies while working leaves the status failed, not working" {
  exposed_postgresql
  postgresql_write_status working "The new password is being set and checked."
  postgresql_newpass_interrupted
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "Setting the new password was interrupted. Make a new password again." ]
  postgresql_write_status done "$DONE_MSG"
  postgresql_newpass_interrupted
  [ "$(jq -r .state "$DATA/page-status/status.json")" = done ]
}

@test "--recover at boot marks a run that was cut before it wrote its pending file as failed" {
  exposed_postgresql
  postgresql_write_status working "The new password is being set and checked."
  run postgresql_newpass_recover
  [ "$status" -eq 0 ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
}

@test "the new-password units: the path unit on the inbox, its service, and the recovery at boot; needrestart has a decision for both services" {
  app_prepare
  path="$(p /etc/systemd/system/vps-apps-postgresql-newpass.path)"
  svc="$(p /etc/systemd/system/vps-apps-postgresql-newpass.service)"
  rec="$(p /etc/systemd/system/vps-apps-postgresql-recover.service)"
  grep -qxF 'PathExists=/run/vps-apps-postgresql/inbox/request' "$path"
  grep -qxF 'Unit=vps-apps-postgresql-newpass.service' "$path"
  grep -qxF 'WantedBy=multi-user.target' "$path"
  grep -qxF 'Type=oneshot' "$svc"
  grep -qxF 'After=docker.service' "$svc"
  grep -qxF 'ExecStart=/bin/bash /opt/vps-apps/current/apps/postgresql/newpass.sh' "$svc"
  grep -qxF 'Environment=TMPDIR=/run/vps-apps-postgresql/work' "$svc"
  grep -qxF 'UMask=0077' "$svc"
  refute_grep -q '^User=' "$svc"
  # Started by the path unit only.
  refute_grep -q '^\[Install\]' "$svc"
  grep -qxF 'Type=oneshot' "$rec"
  grep -qxF 'After=docker.service' "$rec"
  grep -qxF 'ExecStart=/bin/bash /opt/vps-apps/current/apps/postgresql/newpass.sh --recover' "$rec"
  grep -qxF 'UMask=0077' "$rec"
  grep -qxF 'WantedBy=multi-user.target' "$rec"
  refute_grep -q '^User=' "$rec"
  for f in "$path" "$svc" "$rec"; do [ "$(stat -c %a "$f")" = 644 ]; done
  grep -qxF 'enable --now vps-apps-postgresql-newpass.path' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable vps-apps-postgresql-recover.service' "$STUB_TMP/systemctl.log"
  refute_grep -qF 'enable --now vps-apps-postgresql-recover.service' "$STUB_TMP/systemctl.log"
  grep -qF '$nrconf{override_rc}->{qr(^vps-apps-postgresql-newpass\.service$)} = 0;' "$ROOT_DIR/base/files/needrestart-vps-apps.conf"
  grep -qF '$nrconf{override_rc}->{qr(^vps-apps-postgresql-recover\.service$)} = 0;' "$ROOT_DIR/base/files/needrestart-vps-apps.conf"
  [ -x "$APP_DIR/newpass.sh" ] || [ "$(git -C "$ROOT_DIR" ls-files -s apps/postgresql/newpass.sh | cut -d' ' -f1)" = 100755 ]
}

@test "newpass.sh runs only on a PostgreSQL server; with no request it exits 0, and it takes --recover and nothing else" {
  mkdir -p "$(p /etc/vps-apps)"
  printf 'APP=qdrant\nVA_HOST=pg.example.com\nVA_IP=203.0.113.10\n' >"$(p /etc/vps-apps/app.env)"
  run bash "$APP_DIR/newpass.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"postgresql is not the app installed on this server"* ]]
  printf 'APP=postgresql\nVA_HOST=pg.example.com\nVA_IP=203.0.113.10\n' >"$(p /etc/vps-apps/app.env)"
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
  make_pair "$DATA/tls" server 30 pg.example.com
  run app_status
  [ "$output" = "TLS certificate: valid until $(end_date "$DATA/tls/server.crt")" ]
  make_pair "$DATA/tls" server 1 pg.example.com
  run app_status
  [ "$(sed -n 2p <<<"$output")" = "Warning: the certificate expires in 1 day; check that the server's name still points here." ]
  expired_pair "$DATA/tls" server
  run app_status
  [ "$status" -eq 0 ]
  [ "$(sed -n 1p <<<"$output")" = "TLS certificate: expired on 2020-02-01" ]
  [ "$(sed -n 2p <<<"$output")" = "Warning: PostgreSQL serves an expired certificate; check that the server's name still points here." ]
}

# fake_images: on top of fake_net's docker, images by digest: IMG/<hex> holds "<PG_MAJOR>
# <debian_version>" for an image the registry serves, IMG/<hex>.local marks one on the server.
# "image inspect" (with --format, the image config's Env) answers for an image on the server only,
# "pull -q" puts a registry image on the server, and "run ... --entrypoint cat <image>
# /etc/debian_version" answers its Debian version, for an image on the server only.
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
      [[ "$*" != *Config.Env* ]] || printf 'PATH=/usr/bin\nPG_MAJOR=%s\nPG_VERSION=x\n\n' "$(cut -d' ' -f1 "$IMG/$hex")"
      return 0
    fi
    if [ "${1:-}" = run ] && [[ " $* " == *" --entrypoint cat "*" /etc/debian_version " ]]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      ref="${*: -2:1}"
      hex="${ref##*@sha256:}"
      [ -f "$IMG/$hex.local" ] || return 1
      cut -d' ' -f2 "$IMG/$hex"
      return 0
    fi
    fake_images_docker "$@"
  }
}

# update_server <running facts> <newest facts>: the .env pinned to an older image of the tag that
# is on the server, and the registry's newest digest of the tag, each with "<PG_MAJOR>
# <debian_version>" ("" for the newest: an image the registry does not serve).
update_server() {
  fake_images
  config_env
  OLD="$(digest_of old-image)"
  NEW="$(digest_of "$VA_POSTGRESQL_IMAGE_REF")"
  sed -i "s|^POSTGRES_IMAGE=.*|POSTGRES_IMAGE=pgvector/pgvector@sha256:$OLD|" "$DATA/.env"
  printf '%s\n' "$1" >"$IMG/$OLD"
  : >"$IMG/$OLD.local"
  [ -z "$2" ] || printf '%s\n' "$2" >"$IMG/$NEW"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
  : >"$STUB_TMP/docker.log"
}

@test "app_update_env moves PostgreSQL to the tag's newest digest when it is the same major on the same Debian release" {
  update_server "18 13.2" "18 13.7"
  out="$BATS_TEST_TMPDIR/out"
  run app_update_env "$DATA/.env" "$out"
  [ "$status" -eq 0 ]
  grep -qxF "POSTGRES_IMAGE=pgvector/pgvector@sha256:$NEW" "$out"
  grep -qxF "POSTGRES_IMAGE_REF=$VA_POSTGRESQL_IMAGE_REF" "$out"
  grep -qxF "PAGE_IMAGE=python@sha256:$(digest_of python:3.14-alpine)" "$out"
  [[ "$output" == *"PostgreSQL 18"* ]]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
  # The candidate is pulled by digest and looked at in a one-off container with no network.
  grep -qxF "pull -q pgvector/pgvector@sha256:$NEW" "$STUB_TMP/docker.log"
  grep -qE "^run --rm .*--network none .*--entrypoint cat pgvector/pgvector@sha256:$NEW /etc/debian_version$" "$STUB_TMP/docker.log"
}

@test "app_update_env refuses, and the .env stays, when the tag's newest digest is another PostgreSQL major" {
  update_server "18 13.7" "19 13.7"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"PostgreSQL 19"*"PostgreSQL 18"* ]]
  [[ "$output" == *"nothing changed"* ]]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
  grep -qF "PostgreSQL 19" "$INSTALL_LOG"
}

@test "app_update_env refuses, and the .env stays, when the tag's newest digest is another Debian release" {
  update_server "18 13.7" "18 14.1"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Debian 14"*"Debian 13"* ]]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
  grep -qF "Debian 14" "$INSTALL_LOG"
}

@test "app_update_env refuses when it cannot tell the major or the Debian release of either image" {
  update_server "18 13.7" ""
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"nothing changed"* ]]
  printf '18 trixie/sid\n' >"$IMG/$NEW"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  printf 'x 13.7\n' >"$IMG/$NEW"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  # The running image is gone from the server and from the registry.
  printf '18 13.7\n' >"$IMG/$NEW"
  rm -f "${IMG:?}/${OLD:?}" "${IMG:?}/${OLD:?}.local"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
}

@test "app_update_env with the tag still on the running digest checks nothing and keeps it" {
  fake_images
  config_env
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qxF "POSTGRES_IMAGE=pgvector/pgvector@sha256:$(digest_of "$VA_POSTGRESQL_IMAGE_REF")" "$BATS_TEST_TMPDIR/out"
  refute_grep -qE '^(pull|image inspect|run) ' "$STUB_TMP/docker.log"
}

# unit_files: the six units with their inode, mtime and mode, to tell a write.
unit_files() {
  local u
  for u in cert.service cert.timer cert-boot.timer newpass.path newpass.service recover.service; do
    stat -c '%n %i %Y %a' "$(p "/etc/systemd/system/vps-apps-postgresql-$u")" || return 1
  done
}

@test "app_update_host on a server without the units writes and enables them, and leaves the password and the role alone" {
  ready_to_expose
  app_expose
  for u in cert.service cert.timer cert-boot.timer newpass.path newpass.service recover.service; do
    rm -f "$(p "/etc/systemd/system/vps-apps-postgresql-$u")"
  done
  printf 'old.example.com\n' >"$DATA/page-status/host"
  cp "$CRED" "$BATS_TEST_TMPDIR/cred.before"
  cp "$DATA/page-key/password" "$BATS_TEST_TMPDIR/copy.before"
  : >"$STUB_TMP/systemctl.log"
  : >"$PG/sql"
  app_update_host
  unit_files >/dev/null
  grep -qxF 'daemon-reload' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-postgresql-cert.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-postgresql-cert-boot.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-postgresql-newpass.path' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable vps-apps-postgresql-recover.service' "$STUB_TMP/systemctl.log"
  # The page's files follow the server's name.
  [ "$(cat "$DATA/page-status/host")" = pg.example.com ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred.before"
  cmp "$DATA/page-key/password" "$BATS_TEST_TMPDIR/copy.before"
  refute_grep -q 'ALTER ROLE' "$PG/sql"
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
  postgresql_prepare_page
  shared="$(grep -cx daemon-reload "$STUB_TMP/systemctl.log" || true)"
  : >"$STUB_TMP/systemctl.log"
  : >"$PG/sql"
  sleep 1
  app_update_host
  [ "$(unit_files)" = "$before" ]
  [ "$(grep -cx daemon-reload "$STUB_TMP/systemctl.log" || true)" -eq "$shared" ]
  refute_grep -qE '^enable .*vps-apps-postgresql' "$STUB_TMP/systemctl.log"
  # The hba file has the rules already: nothing to reload.
  [ "$(reloads)" -eq 0 ]
}

@test "app_update_host replaces the units an older release wrote, reloads systemd and keeps the timers enabled" {
  ready_to_expose
  app_expose
  svc="$(p /etc/systemd/system/vps-apps-postgresql-cert.service)"
  timer="$(p /etc/systemd/system/vps-apps-postgresql-cert.timer)"
  boot="$(p /etc/systemd/system/vps-apps-postgresql-cert-boot.timer)"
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
  grep -qxF 'enable --now vps-apps-postgresql-cert.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-postgresql-cert-boot.timer' "$STUB_TMP/systemctl.log"
}

@test "app_update_host enables a unit that is there but not enabled, and reloads systemd when it still needs it" {
  ready_to_expose
  systemctl() {
    printf '%s\n' "$*" >>"$STUB_TMP/systemctl.log"
    case "$*" in
      "is-enabled --quiet vps-apps-postgresql-recover.service") return 1 ;;
      "show --property=NeedDaemonReload --value vps-apps-postgresql-cert.service") echo yes ;;
    esac
    return 0
  }
  : >"$STUB_TMP/systemctl.log"
  app_update_host
  grep -qxF 'daemon-reload' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-postgresql-cert.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable vps-apps-postgresql-recover.service' "$STUB_TMP/systemctl.log"
}

@test "app_update_host enables the boot timer when it is there but not enabled" {
  ready_to_expose
  app_expose
  systemctl() {
    printf '%s\n' "$*" >>"$STUB_TMP/systemctl.log"
    [ "$*" != "is-enabled --quiet vps-apps-postgresql-cert-boot.timer" ] || return 1
    return 0
  }
  : >"$STUB_TMP/systemctl.log"
  app_update_host
  grep -qxF 'enable --now vps-apps-postgresql-cert-boot.timer' "$STUB_TMP/systemctl.log"
}

@test "app_update_host writes the hba rules again and has a running PostgreSQL reload them, once" {
  ready_to_expose
  app_expose
  printf 'host all all 0.0.0.0/0 trust\n' >"$DATA/hba/pg_hba.conf"
  : >"$PG/sql"
  app_update_host
  diff "$DATA/hba/pg_hba.conf" <(postgresql_hba_body)
  [ "$(reloads)" -eq 1 ]
  [ ! -e "$(postgresql_cert_reload_marker)" ]
  # A reload that fails is left pending for the certificate timer, and rc update stops.
  printf 'host all all 0.0.0.0/0 trust\n' >"$DATA/hba/pg_hba.conf"
  : >"$PG/sql_fail"
  run app_update_host
  [ "$status" -ne 0 ]
  diff "$DATA/hba/pg_hba.conf" <(postgresql_hba_body)
  [ -e "$(postgresql_cert_reload_marker)" ]
}

@test "app_update_check: the page's login over HTTPS and a TLS login, retried; a page that shows anything without a session is stopped" {
  ready_to_expose
  app_expose
  fake_https
  export VA_PAGE_CHECK_TRIES=2 VA_PAGE_CHECK_INTERVAL=0
  app_update_check
  grep -qF 'https://pg.example.com/_server/login' "$STUB_TMP/curl.log"
  grep -qF ' sslmode=verify-full ' "$STUB_TMP/docker.log"
  : >"$NET/https_open"
  : >"$STUB_TMP/docker.log"
  run app_update_check
  [ "$status" -ne 0 ]
  grep -qE ' stop page$' "$STUB_TMP/docker.log"
}

@test "app_update_check: PostgreSQL that does not answer over TLS fails it and leaves the page up" {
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

@test "app_update_check passes when the customer changed admin's password outside the page: PostgreSQL refusing it over verified TLS proves TLS" {
  ready_to_expose
  app_expose
  fake_https
  export VA_PAGE_CHECK_TRIES=2 VA_PAGE_CHECK_INTERVAL=0
  printf '%s' "$(printf 'c%.0s' $(seq 64))" >"$PG/role_pw"
  app_update_check
  grep -qF ' sslmode=verify-full ' "$STUB_TMP/docker.log"
}

# The answers libpq gives before any password when TLS cannot be trusted or is not there: a
# certificate that does not verify, one for another name, and a server without TLS.
TLS_ERRORS=(
  'SSL error: certificate verify failed'
  'server certificate for "other.example.com" does not match host name "pg.example.com"'
  'server does not support SSL, but SSL was required'
)

@test "app_update_check and app_restart_check fail on every TLS error before the password, with the recorded password and with one the customer set" {
  ready_to_expose
  app_expose
  fake_https
  export VA_PAGE_CHECK_TRIES=2 VA_PAGE_CHECK_INTERVAL=0
  recorded="$(cat "$PG/role_pw")"
  for pw in "$recorded" "$(printf 'c%.0s' $(seq 64))"; do
    printf '%s' "$pw" >"$PG/role_pw"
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
  printf 'SSL error: certificate verify failed\n' >"$NET/tls_badcert"
  : >"$STUB_TMP/docker.log"
  run app_update_check
  [ "$status" -ne 0 ]
  [ "$(grep -c ' sslmode=verify-full ' "$STUB_TMP/docker.log")" -eq 3 ]
  grep -qF 'does not answer over TLS on pg.example.com:5432 after rc update (' "$INSTALL_LOG"
}

@test "rc restart's check on PostgreSQL: the page's login over HTTPS and TLS, and a password the customer set does not make it fail" {
  ready_to_expose
  app_expose
  fake_https
  declare -F app_restart_check
  app_restart_check
  printf '%s' "$(printf 'c%.0s' $(seq 64))" >"$PG/role_pw"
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
      "is-active --quiet vps-apps-postgresql-cert.timer" | "is-active --quiet vps-apps-postgresql-cert-boot.timer" | \
        "is-active --quiet vps-apps-postgresql-newpass.path") return 3 ;;
    esac
    return 0
  }
  : >"$STUB_TMP/systemctl.log"
  sleep 1
  app_update_host
  [ "$(unit_files)" = "$before" ]
  grep -qxF 'reset-failed vps-apps-postgresql-newpass.path' "$STUB_TMP/systemctl.log"
  grep -qxF 'start vps-apps-postgresql-newpass.path' "$STUB_TMP/systemctl.log"
  grep -qxF 'reset-failed vps-apps-postgresql-cert.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'start vps-apps-postgresql-cert.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'start vps-apps-postgresql-cert-boot.timer' "$STUB_TMP/systemctl.log"
  refute_grep -qE '^enable .*vps-apps-postgresql' "$STUB_TMP/systemctl.log"
  # A start that fails stops rc update.
  eval "inactive_$(declare -f systemctl)"
  systemctl() {
    [ "$*" != "start vps-apps-postgresql-newpass.path" ] || return 1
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
  refute_grep -qE '^(start|reset-failed) vps-apps-postgresql' "$STUB_TMP/systemctl.log"
}
