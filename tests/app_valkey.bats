#!/usr/bin/env bats
# The valkey app: Valkey, TLS only on port 6379, and the server page beside it (apps/valkey/page.py,
# on the shared login of apps/_page-common). It follows the mariadb app, and so does this file
# (tests/app_mariadb.bats), where Valkey works the same. The tests at the end run the real Valkey
# image with the command line and the ACL file this app writes, when the machine has a real docker.
load test_helper
load page_helper

setup() {
  root_shadow '!'
  ROOT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  APP_DIR="$ROOT_DIR/apps/valkey"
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
  # shellcheck source=../apps/valkey/app.sh
  . "$APP_DIR/app.sh"
  VA_HOST=cache.example.com
  # The server's address, from the documentation range.
  VA_IP=203.0.113.10
  export VA_HOST VA_IP
  DATA="$(p /opt/vps-apps-data/valkey)"
  CRED="$(p /root/vps-apps-credentials.txt)"
  INSTALL_LOG="$(p /var/log/vps-apps-install.log)"
  # The ids of the user valkey in the image, as the one-off container answers them.
  IMAGE_UID=999
  IMAGE_GID=998
  mem_total 4194304
  PWF="$BATS_TEST_TMPDIR/password"
  printf '%s' 'Kq7!x#Order-Pass_for:Valkey=2026' >"$PWF"
  export VA_VALKEY_WAIT=2 VA_VALKEY_INTERVAL=0 VA_VALKEY_CERT_TRIES=2 VA_VALKEY_CERT_INTERVAL=0
  fake_host
  fake_valkey
  # The password check's ping (page.sh), logged in order with the docker calls; V/auth_down makes
  # it fail.
  page_auth_answers() {
    printf 'auth-ping\n' >>"$STUB_TMP/docker.log"
    [ ! -e "$V/auth_down" ]
  }
  # timeout runs the command it is given in this shell, so the fake openssl below answers.
  timeout() {
    shift
    "$@"
  }
}

teardown() {
  if [ -n "${REAL_VK:-}" ]; then
    "$(real_docker)" rm -f "$REAL_VK" >/dev/null 2>&1 || true
    "$(real_docker)" volume rm -f "$REAL_VK-data" >/dev/null 2>&1 || true
    "$(real_docker)" network rm "$REAL_VK-net" >/dev/null 2>&1 || true
  fi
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

# hash_of <password>: the hash Valkey keeps for it.
hash_of() {
  printf '%s' "$1" | sha256sum | cut -c1-64
}

# loaded_hash <user>: the hash of <user>'s password in the rules the fake Valkey runs with.
loaded_hash() {
  sed -n "s/^user $1 on #\([0-9a-f]\{64\}\) .*/\1/p" "$V/acl" 2>/dev/null | head -n 1
}

WRONGPASS='AUTH failed: WRONGPASS invalid username-password pair or user is disabled.'
NOAUTH='(error) NOAUTH Authentication required.'

# fake_valkey: docker as the host's Valkey would answer, on top of the docker stub. Its state, in V:
#   - V/valkey and V/page: down, setup or expose, as the compose calls leave them ("up -d" with the
#     setup or the expose file sets each service it names, all of them when it names none; "down"
#     sets both down). A compose call that is exactly the line in V/up_fail fails and changes nothing.
#   - V/acl: the rules Valkey runs with, read from the ACL file when Valkey starts and at ACL LOAD.
#   - Every valkey-cli runs under timeout 15 in its container; a call without it gets no answer.
#   - Over the socket (exec ... valkey-cli -s ... --user <u> -e <cmd>): the password (REDISCLI_AUTH)
#     must match <u>'s hash in V/acl, else Valkey's WRONGPASS. vps-apps runs INFO persistence and
#     ACL LOAD only (V/not_ready: that many readiness checks fail first; V/acl_load_fail fails ACL
#     LOAD); app runs anything but CONFIG SET and ACL DELUSER, NOPERM unless V/unfenced exists. A
#     client that does not log in gets NOAUTH, PONG with V/default_open. V/sock_hang_<u>: <u>'s
#     client gets no answer, and its timeout ends it (124).
#   - On the server's address (run ... --entrypoint timeout <image> 15 valkey-cli): V/tls_hang, no
#     answer, and the client's timeout ends it (124). Otherwise Valkey answers only while it runs
#     with the expose file. Over TLS (--tls), with tls/server.crt in place: app with its password
#     gets PONG, a wrong one WRONGPASS (V/tls_any: any password gets in; V/tls_down: no answer); a
#     client that does not log in gets NOAUTH (PONG with V/noauth_open). Without TLS the connection
#     is reset (NOAUTH with V/plain_open). Every run's REDISCLI_AUTH goes to V/run_pw.
#   - openssl s_client to the server's address verifies the name, unless V/name_bad exists.
#   - "docker run ... --entrypoint sh <image> -c id -u valkey; id -g valkey" answers IMAGE_UID and
#     IMAGE_GID (fails with V/id_fail); "volume inspect" of Caddy's volume answers CADDY (fails with
#     V/no_caddy); "ps --all --format {{.State}} valkey" the container's state (V/container_state
#     when it exists, else running unless the stack is down; fails with V/ps_fail).
fake_valkey() {
  V="$BATS_TEST_TMPDIR/valkey"
  CADDY="$BATS_TEST_TMPDIR/caddy-data"
  mkdir -p "$V" "$CADDY"
  echo down >"$V/valkey"
  echo down >"$V/page"
  : >"$V/acl"
  docker() {
    local mode svc rest all="$*" user cmd want
    printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
    case " $* " in
      *" --entrypoint sh "*" -c id -u valkey; id -g valkey ")
        [ ! -e "$V/id_fail" ] || return 1
        printf '%s\n%s\n' "$IMAGE_UID" "$IMAGE_GID"
        return 0
        ;;
      " volume inspect --format {{.Mountpoint}} vps-apps-proxy_caddy_data ")
        [ ! -e "$V/no_caddy" ] || return 1
        printf '%s\n' "$CADDY"
        return 0
        ;;
    esac
    if [ "${1:-}" = compose ]; then
      if [[ " $* " == *" ps --all --format {{.State}} valkey "* ]]; then
        [ ! -e "$V/ps_fail" ] || return 1
        if [ -e "$V/container_state" ]; then
          cat "$V/container_state"
        elif [ "$(cat "$V/valkey")" != down ]; then
          echo running
        fi
        return 0
      fi
      if [[ " $* " == *" up -d"* || " $* " == *" down "* ]]; then
        if [ -s "$V/up_fail" ] && [ "$*" = "$(cat "$V/up_fail")" ]; then
          return 1
        fi
        if [[ " $* " == *" down "* ]]; then
          echo down >"$V/valkey"
          echo down >"$V/page"
          return 0
        fi
        mode=setup
        [[ "$*" != *compose.expose.yml* ]] || mode=expose
        rest="${all##* up -d}"
        [ -n "${rest// /}" ] || rest="valkey page"
        for svc in $rest; do
          echo "$mode" >"$V/$svc"
          [ "$svc" != valkey ] || cp "$DATA/conf/users.acl" "$V/acl" 2>/dev/null || : >"$V/acl"
        done
        return 0
      fi
      if [[ " $* " == *" exec -T page python3 "* ]]; then
        if [ -e "$V/page_open" ]; then
          printf 'HTTP/1.1 200 x\nLocation: \n\n<p>password</p>'
        else
          printf 'HTTP/1.1 303 x\nLocation: /_server/login\n\n<form method="post" action="/_server/login"><input name="password" type="password"></form>'
        fi
        return 0
      fi
      if [[ " $* " == *" exec -T valkey timeout 15 valkey-cli -s $VA_VALKEY_SOCKET -e PING " ]]; then
        [ "$(cat "$V/valkey")" != down ] || { echo 'service "valkey" is not running' >&2; return 1; }
        if [ -e "$V/default_open" ]; then echo PONG; return 0; fi
        echo "$NOAUTH"
        return 1
      fi
      if [[ "$*" =~ exec\ -T\ -e\ REDISCLI_AUTH\ valkey\ timeout\ 15\ valkey-cli\ -s\ [^\ ]+\ --user\ ([^\ ]+)\ -e\ (.*)$ ]]; then
        user="${BASH_REMATCH[1]}"
        cmd="${BASH_REMATCH[2]}"
        printf '%s %s\n' "$user" "${REDISCLI_AUTH:-}" >>"$V/sock_pw"
        [ "$(cat "$V/valkey")" != down ] || { echo 'service "valkey" is not running' >&2; return 1; }
        # The client's timeout ended it: no answer at all.
        [ ! -e "$V/sock_hang_$user" ] || return 124
        want="$(loaded_hash "$user")"
        if [ -z "${REDISCLI_AUTH:-}" ] || [ -z "$want" ] || [ "$(hash_of "$REDISCLI_AUTH")" != "$want" ]; then
          echo "$WRONGPASS"
          return 1
        fi
        if [ "$user" = vps-apps ]; then
          case "$cmd" in
            "INFO persistence")
              n="$(cat "$V/not_ready" 2>/dev/null || echo 0)"
              if [ "$n" -gt 0 ]; then
                echo "$((n - 1))" >"$V/not_ready"
                echo 'LOADING Valkey is loading the dataset in memory'
                return 1
              fi
              printf '# Persistence\r\nloading:0\r\naof_enabled:1\r\n'
              ;;
            "ACL LOAD")
              printf 'acl-load\n' >>"$STUB_TMP/docker.log"
              if [ -e "$V/acl_load_fail" ]; then
                echo 'ERR /etc/vps-apps/conf/users.acl:2: Error in user declaration'
                return 1
              fi
              cp "$DATA/conf/users.acl" "$V/acl"
              echo OK
              ;;
            *)
              echo "(error) NOPERM User vps-apps has no permissions to run the '${cmd%% *}' command"
              return 1
              ;;
          esac
          return 0
        fi
        case "$cmd" in
          PING) echo PONG ;;
          "CONFIG SET appendonly yes" | "ACL DELUSER vps-apps-probe")
            if [ -e "$V/unfenced" ]; then echo OK; return 0; fi
            echo "(error) NOPERM User app has no permissions to run the '${cmd%% *}' command"
            return 1
            ;;
          *) echo OK ;;
        esac
        return 0
      fi
      command docker "$@"
      return
    fi
    if [ "${1:-}" = run ] && [[ " $* " == *" --entrypoint timeout "*" 15 valkey-cli "* ]]; then
      printf '%s\n' "${REDISCLI_AUTH:-}" >>"$V/run_pw"
      [ ! -e "$V/tls_hang" ] || return 124
      if [ "$(cat "$V/valkey")" != expose ]; then
        echo "Could not connect to Valkey at $VA_HOST:6379: Connection refused"
        return 1
      fi
      if [[ " $* " != *" --tls "* ]]; then
        if [ -e "$V/plain_open" ]; then echo "$NOAUTH"; return 1; fi
        echo 'Error: Connection reset by peer'
        return 1
      fi
      if [ -e "$V/tls_down" ]; then
        echo "Could not connect to Valkey at $VA_HOST:6379: Connection timed out"
        return 1
      fi
      if [ ! -f "$DATA/tls/server.crt" ]; then
        echo 'Could not negotiate a TLS connection: Connection reset by peer'
        return 1
      fi
      if [[ " $* " == *" --user app "* ]]; then
        if [ -e "$V/tls_any" ]; then echo PONG; return 0; fi
        if [ -z "${REDISCLI_AUTH:-}" ] || [ "$(hash_of "$REDISCLI_AUTH")" != "$(loaded_hash app)" ]; then
          echo "$WRONGPASS"
          return 1
        fi
        echo PONG
        return 0
      fi
      if [ -e "$V/noauth_open" ]; then echo PONG; return 0; fi
      echo "$NOAUTH"
      return 1
    fi
    command docker "$@"
  }
  openssl() {
    if [ "${1:-}" != s_client ]; then
      command openssl "$@"
      return
    fi
    printf 'openssl %s\n' "$*" >>"$STUB_TMP/docker.log"
    if [ "$(cat "$V/valkey")" != expose ]; then
      echo "connect:errno=111"
      return 1
    fi
    if [ -e "$V/name_bad" ]; then
      echo 'Verify return code: 62 (hostname mismatch)'
      return 1
    fi
    echo 'Verify return code: 0 (ok)'
  }
}

# fixture_ca: a test certificate authority, a root and an intermediate it signs, made once; its
# root is the host's CA bundle (valkey_ca_bundle). Prints the directory.
fixture_ca() {
  local d="$BATS_TEST_TMPDIR/ca-fixture"
  if [ ! -f "$d/int.crt" ]; then
    mkdir -p "$d"
    command openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$d/root.key" \
      -out "$d/root.crt" -subj "/CN=Test Root" -days 3650 2>/dev/null || return 1
    command openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$d/int.key" \
      -out "$d/int.csr" -subj "/CN=Test Intermediate" 2>/dev/null || return 1
    printf 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n' >"$d/int.ext"
    command openssl x509 -req -in "$d/int.csr" -CA "$d/root.crt" -CAkey "$d/root.key" \
      -set_serial "0x$(command openssl rand -hex 8)" -days 3650 -extfile "$d/int.ext" -out "$d/int.crt" 2>/dev/null || return 1
    mkdir -p "$(dirname "$(valkey_ca_bundle)")"
    cp "$d/root.crt" "$(valkey_ca_bundle)"
  fi
  printf '%s\n' "$d"
}

# make_pair <dir> <base> <days> [<san>]: <dir>/<base>.crt (the certificate, then the intermediate)
# and <dir>/<base>.key, issued by fixture_ca's intermediate for the one SAN <san> (the base by
# default).
make_pair() {
  local san="${4:-$2}" ca
  ca="$(fixture_ca)" || return 1
  mkdir -p "$1"
  command openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$1/$2.key" \
    -out "$BATS_TEST_TMPDIR/leaf.csr" -subj "/CN=$san" 2>/dev/null || return 1
  printf 'subjectAltName=DNS:%s\nbasicConstraints=CA:FALSE\n' "$san" >"$BATS_TEST_TMPDIR/leaf.ext"
  command openssl x509 -req -in "$BATS_TEST_TMPDIR/leaf.csr" -CA "$ca/int.crt" -CAkey "$ca/int.key" \
    -set_serial "0x$(command openssl rand -hex 8)" -days "$3" -extfile "$BATS_TEST_TMPDIR/leaf.ext" \
    -out "$BATS_TEST_TMPDIR/leaf.crt" 2>/dev/null || return 1
  cat "$BATS_TEST_TMPDIR/leaf.crt" "$ca/int.crt" >"$1/$2.crt"
}

# caddy_pair <host> <days> [<san>]: a pair where Caddy keeps it, under the Let's Encrypt issuer.
caddy_pair() {
  make_pair "$CADDY/caddy/certificates/acme-v02.api.letsencrypt.org-directory/$1" "$1" "$2" "${3:-}"
}

caddy_crt() {
  printf '%s/caddy/certificates/acme-v02.api.letsencrypt.org-directory/%s/%s.crt' "$CADDY" "$VA_HOST" "$VA_HOST"
}

# digest_of <ref>: the digest the docker stub answers for a tag.
digest_of() {
  printf '%s' "$1" | sha256sum | cut -d' ' -f1
}

# config_env: the app's .env from env.tmpl with the values app_prepare puts in it, so compose can
# render the files without app_prepare.
config_env() {
  mkdir -p "$DATA"
  sed -e "s|@VALKEY_IMAGE@|valkey/valkey@sha256:$(digest_of "$VA_VALKEY_IMAGE_REF")|" \
    -e "s|@VALKEY_IMAGE_REF@|$VA_VALKEY_IMAGE_REF|" \
    -e "s|@PAGE_IMAGE@|python@sha256:$(digest_of python:3.14-alpine)|" \
    -e 's|@PAGE_IMAGE_REF@|python:3.14-alpine|' \
    -e "s|@PAGE_UID@|$ME_UID|" -e "s|@PAGE_GID@|$ME_GID|" \
    -e "s|@VALKEY_UID@|$IMAGE_UID|" -e "s|@VALKEY_GID@|$IMAGE_GID|" \
    -e 's|@VALKEY_MAXMEMORY@|1920mb|' -e 's|@VALKEY_MAXMEMORY_POLICY@|noeviction|' \
    -e "s|@VA_SITE_ADDRS@|$VA_HOST|" "$APP_DIR/env.tmpl" >"$DATA/.env"
}

# native_path <path>: the path as the real docker reads it (a Windows path for a Windows docker
# driven from WSL).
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
  printf 'marker=%s files=%s valkey=%s page=%s ports=%s mode=%s\n' \
    "$([ -e "$DATA/exposed" ] && echo yes || echo no)" "$(app_compose_files | xargs -n1 basename | paste -sd,)" \
    "$(cat "$V/valkey")" "$(cat "$V/page")" "$ports" "$mode"
}

EXPOSED="marker=yes files=compose.yml,compose.expose.yml valkey=expose page=expose ports=6379/tcp mode=app"
BACK_TO_SETUP="marker=no files=compose.yml,compose.setup.yml valkey=setup page=setup ports= mode=failed"

# ready_to_expose: the server as install.sh leaves it before app_expose: the setup stack up, the
# ACL file loaded, the host's CA bundle, and the proxy holding a certificate for the host.
ready_to_expose() {
  app_prepare
  app_up_setup
  app_create_admin "$PWF"
  fixture_ca >/dev/null
  caddy_pair "$VA_HOST" 60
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

# exposed_valkey: installed and exposed; OLD is the recorded password. The logs start empty.
exposed_valkey() {
  ready_to_expose
  app_expose
  OLD="$(valkey_password)"
  PENDING="$DATA/password.pending"
  : >"$STUB_TMP/docker.log"
  : >"$V/run_pw"
  : >"$V/sock_pw"
}

# new_pass_request: what the page leaves in the inbox, as the page user (the test's own uid).
new_pass_request() {
  (
    umask 077
    : >"$(p /run/vps-apps-valkey/inbox)/request"
  )
}

pending_is() {
  printf '%s\n' "$1" >"$PENDING"
  chmod 0600 "$PENDING"
}

status_state() {
  jq -r .state "$DATA/page-status/status.json"
}

# --- The files, the image and the compose stack ----------------------------------------------

@test "the slug's paths: the data directory and the compose project" {
  [ "$(app_data_dir)" = "$(p /opt/vps-apps-data/valkey)" ]
  grep -qx 'name: vps-apps-valkey' "$APP_DIR/compose.yml"
}

@test "the compose files are the base and setup ones, then the base and expose ones once the marker exists" {
  mkdir -p "$DATA"
  run app_compose_files
  [ "${lines[*]}" = "$APP_DIR/compose.yml $APP_DIR/compose.setup.yml" ]
  : >"$DATA/exposed"
  run app_compose_files
  [ "${lines[*]}" = "$APP_DIR/compose.yml $APP_DIR/compose.expose.yml" ]
}

@test "the image is the official Valkey image on the tag of major 9, never latest" {
  [ "$VA_VALKEY_IMAGE_REF" = valkey/valkey:9 ]
  [ "$VA_VALKEY_MAJOR" = 9 ]
  grep -qF 'image: ${VALKEY_IMAGE:-valkey/valkey:9}' "$APP_DIR/compose.yml"
  refute_grep -rn 'latest' "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl"
}

@test "the .env template carries the image pairs, the page's user, Valkey's ids, the site names and the memory settings, and nothing else" {
  [ "$(grep -o '@[A-Z_]*@' "$APP_DIR/env.tmpl" | sort -u | paste -sd' ')" = \
    "@PAGE_GID@ @PAGE_IMAGE@ @PAGE_IMAGE_REF@ @PAGE_UID@ @VALKEY_GID@ @VALKEY_IMAGE@ @VALKEY_IMAGE_REF@ @VALKEY_MAXMEMORY@ @VALKEY_MAXMEMORY_POLICY@ @VALKEY_UID@ @VA_SITE_ADDRS@" ]
}

@test "before exposure Valkey publishes nothing and listens on no TCP port, its socket only" {
  need_real_docker
  config_env
  cfg="$(merged_config compose.yml compose.setup.yml)"
  [ "$(jq '[.services[] | .ports // [] | length] | add' <<<"$cfg")" -eq 0 ]
  jq -e '.services.valkey.command | index("--port") as $i | .[$i + 1] == "0"' <<<"$cfg" >/dev/null
  refute_grep -q 'tls' <<<"$(jq -r '.services.valkey.command[]' <<<"$cfg")"
  [ "$(jq '.services.page.networks // {} | has("web")' <<<"$cfg")" = false ]
  [ "$(jq '[.services[] | .labels // {} | keys[] | select(startswith("caddy"))] | length' <<<"$cfg")" -eq 0 ]
}

@test "after exposure Valkey publishes 6379 on every address, TLS only, with the server's certificate" {
  need_real_docker
  config_env
  cfg="$(merged_config compose.yml compose.expose.yml)"
  [ "$(jq -c '.services.valkey.ports' <<<"$cfg")" = '[{"mode":"ingress","target":6379,"published":"6379","protocol":"tcp"}]' ]
  [ "$(jq '.services.page.ports // [] | length' <<<"$cfg")" -eq 0 ]
  cmd="$(jq -r '.services.valkey.command | join("\n")' <<<"$cfg")"
  # The plain port off, the TLS port on 6379; no client certificate asked for; TLS 1.2 and 1.3 only.
  grep -qxF -- '--port' <<<"$cmd"
  [ "$(grep -A1 -xF -- '--port' <<<"$cmd" | tail -n 1)" = 0 ]
  [ "$(grep -A1 -xF -- '--tls-port' <<<"$cmd" | tail -n 1)" = 6379 ]
  [ "$(grep -A1 -xF -- '--tls-auth-clients' <<<"$cmd" | tail -n 1)" = no ]
  [ "$(grep -A1 -xF -- '--tls-protocols' <<<"$cmd" | tail -n 1)" = 'TLSv1.2 TLSv1.3' ]
  [ "$(grep -A1 -xF -- '--tls-cert-file' <<<"$cmd" | tail -n 1)" = /etc/vps-apps/tls/server.crt ]
  [ "$(grep -A1 -xF -- '--tls-key-file' <<<"$cmd" | tail -n 1)" = /etc/vps-apps/tls/server.key ]
  # Valkey reads the certificate again by itself when certsync replaces it.
  [ "$(grep -A1 -xF -- '--tls-auto-reload-interval' <<<"$cmd" | tail -n 1)" = 300 ]
  # TLS 1.2 takes only forward-secret AEAD ciphers.
  ciphers="$(grep -A1 -xF -- '--tls-ciphers' <<<"$cmd" | tail -n 1)"
  [ -n "$ciphers" ]
  refute_grep -qE 'RSA-AES|CBC|SHA:|^AES|:AES|3DES|RC4' <<<"$(tr ':' '\n' <<<"$ciphers" | grep -v '^ECDHE-')"
  # The page on the proxy's network, with its labels for the site names only.
  [ "$(jq -r '.services.page.labels.caddy' <<<"$cfg")" = "$VA_HOST" ]
  [ "$(jq '[.services.valkey.labels // {} | keys[] | select(startswith("caddy"))] | length' <<<"$cfg")" -eq 0 ]
}

@test "both stages: the same server settings, the ACL file, persistence and the protected commands off" {
  need_real_docker
  config_env
  for overlay in compose.setup.yml compose.expose.yml; do
    cfg="$(merged_config compose.yml "$overlay")"
    cmd="$(jq -r '.services.valkey.command | join("\n")' <<<"$cfg")"
    [ "$(jq -r '.services.valkey.command[0]' <<<"$cfg")" = valkey-server ]
    for kv in '--aclfile /etc/vps-apps/conf/users.acl' '--dir /data' '--appendonly yes' '--appendfsync everysec' \
      '--save 3600 1 300 100 60 10000' '--maxmemory 1920mb' '--maxmemory-policy noeviction' \
      '--unixsocket /run/valkey/valkey.sock' '--unixsocketperm 700' '--sanitize-dump-payload yes' \
      '--enable-protected-configs no' '--enable-debug-command no' '--enable-module-command no'; do
      [ "$(grep -A1 -xF -- "${kv%% *}" <<<"$cmd" | tail -n 1)" = "${kv#* }" ] || { echo "$overlay: $kv"; return 1; }
    done
    # No password on Valkey's command line: the accounts are in the ACL file alone.
    refute_grep -qiE 'requirepass|masterauth|--user' <<<"$cmd"
  done
}

@test "Valkey runs unprivileged and read-only, as the image's valkey user, with its data in a volume and its files read-only" {
  need_real_docker
  config_env
  cfg="$(merged_config compose.yml compose.expose.yml)"
  [ "$(jq -r '.services.valkey.user' <<<"$cfg")" = "$IMAGE_UID:$IMAGE_GID" ]
  [ "$(jq -r '.services.valkey.read_only' <<<"$cfg")" = true ]
  [ "$(jq -r '.services.valkey.cap_drop[0]' <<<"$cfg")" = ALL ]
  jq -e '.services.valkey.security_opt | index("no-new-privileges:true")' <<<"$cfg" >/dev/null
  [ "$(jq -r '[.services.valkey.volumes[] | select(.target == "/data")][0].type' <<<"$cfg")" = volume ]
  for t in /etc/vps-apps/conf /etc/vps-apps/tls; do
    [ "$(jq -r --arg t "$t" '[.services.valkey.volumes[] | select(.target == $t)][0].read_only' <<<"$cfg")" = true ]
  done
  [ "$(jq -r '[.services.valkey.volumes[] | select(.target == "/etc/vps-apps/conf")][0].source' <<<"$cfg")" = /opt/vps-apps-data/valkey/conf ]
  [ "$(jq -r '[.services.valkey.volumes[] | select(.target == "/etc/vps-apps/tls")][0].source' <<<"$cfg")" = /opt/vps-apps-data/valkey/tls ]
  jq -e '.services.valkey.tmpfs[] | select(startswith("/run/valkey:"))' <<<"$cfg" >/dev/null
}

@test "the page runs unprivileged, with the password's copy, the status and the auth socket read-only, and the inbox" {
  need_real_docker
  config_env
  cfg="$(merged_config compose.yml compose.expose.yml)"
  [ "$(jq -r '.services.page.user' <<<"$cfg")" = "$ME_UID:$ME_GID" ]
  [ "$(jq -r '.services.page.read_only' <<<"$cfg")" = true ]
  [ "$(jq -r '.services.page.cap_drop[0]' <<<"$cfg")" = ALL ]
  for src in /opt/vps-apps-data/valkey/page-key /opt/vps-apps-data/valkey/page-status /run/vps-apps-auth; do
    [ "$(jq -r --arg s "$src" '[.services.page.volumes[] | select(.source == $s)][0].read_only' <<<"$cfg")" = true ]
  done
  [ "$(jq -r '[.services.page.volumes[] | select(.source == "/run/vps-apps-valkey/inbox")][0].target' <<<"$cfg")" = /inbox ]
  [ "$(jq '.services.page.depends_on // {} | length' <<<"$cfg")" -eq 0 ]
}

@test "no secret in any compose file or the .env template, read as text" {
  refute_grep -iE 'pass(word)?[:=]|requirepass|REDISCLI_AUTH=' "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl"
}

# --- app_prepare: the passwords, the ACL file, the .env ----------------------------------------

@test "the app password is 64 hex, in the credentials file (0600, with the rediss URL) and the page copy (0640), and nowhere else" {
  app_prepare
  pw="$(valkey_password)"
  [[ "$pw" =~ ^[0-9a-f]{64}$ ]]
  [ "$(stat -c %a "$CRED")" = 600 ]
  grep -qxF "Host: $VA_HOST" "$CRED"
  grep -qxF 'Port: 6379' "$CRED"
  grep -qxF 'User: app' "$CRED"
  grep -qxF "URL: rediss://app:$pw@$VA_HOST:6379" "$CRED"
  [ "$(cat "$DATA/page-key/password")" = "$pw" ]
  [ "$(stat -c %a "$DATA/page-key/password")" = 640 ]
  grep -qxF "chown root:vps-apps-page $DATA/page-key" "$STUB_TMP/calls.log"
  # Never in the ACL file, the .env, a log or a docker call: Valkey gets its hash.
  refute_grep -rqF "$pw" "$DATA/conf" "$DATA/.env" "$DATA/internal-password" "$STUB_TMP/docker.log" "$STUB_TMP/calls.log"
  [ ! -e "$INSTALL_LOG" ] || refute_grep -qF "$pw" "$INSTALL_LOG"
}

@test "the ACL file: default off, app with its hash and every command but the ones that take the server over, vps-apps for ACL LOAD and INFO only" {
  app_prepare
  pw="$(valkey_password)"
  ipw="$(valkey_internal_password)"
  acl="$DATA/conf/users.acl"
  [ "$(stat -c %a "$acl")" = 600 ]
  grep -qxF "chown $IMAGE_UID:$IMAGE_GID $DATA/conf" "$STUB_TMP/calls.log"
  [ "$(cat "$acl")" = "user default off resetpass resetkeys resetchannels -@all
user app on #$(hash_of "$pw") ~* &* +@all -acl +acl|whoami -config|set -config|rewrite -module -debug -shutdown -replicaof -slaveof -sync -psync -replconf -failover -migrate -pfdebug -pfselftest -script|debug -client|pause -client|unpause
user vps-apps on #$(hash_of "$ipw") resetkeys resetchannels -@all +acl|load +info" ]
  refute_grep -qF "$pw" "$acl"
  refute_grep -qF "$ipw" "$acl"
}

@test "the internal password is 64 hex, root's 0600, and differs from the app password" {
  app_prepare
  ipw="$(valkey_internal_password)"
  [[ "$ipw" =~ ^[0-9a-f]{64}$ ]]
  [ "$ipw" != "$(valkey_password)" ]
  [ "$(stat -c %a "$DATA/internal-password")" = 600 ]
}

@test "a rerun keeps the same .env, password, internal password and ACL file" {
  app_prepare
  for f in .env internal-password conf/users.acl page-key/password; do cp "$DATA/$f" "$BATS_TEST_TMPDIR/${f//\//_}"; done
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  app_prepare
  for f in .env internal-password conf/users.acl page-key/password; do cmp "$DATA/$f" "$BATS_TEST_TMPDIR/${f//\//_}"; done
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
}

@test "the .env pins both images by digest, with the tags, the image's valkey ids and noeviction, 0600" {
  app_prepare
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  grep -qxF "VALKEY_IMAGE=valkey/valkey@sha256:$(digest_of valkey/valkey:9)" "$DATA/.env"
  grep -qxF 'VALKEY_IMAGE_REF=valkey/valkey:9' "$DATA/.env"
  grep -qE '^PAGE_IMAGE=[a-z0-9./_-]+@sha256:[0-9a-f]{64}$' "$DATA/.env"
  grep -qxF "VALKEY_UID=$IMAGE_UID" "$DATA/.env"
  grep -qxF "VALKEY_GID=$IMAGE_GID" "$DATA/.env"
  grep -qxF 'VALKEY_MAXMEMORY_POLICY=noeviction' "$DATA/.env"
  grep -qxF "VA_SITE_ADDRS=\"$VA_HOST\"" "$DATA/.env"
  refute_grep -q '@[A-Z_]*@' "$DATA/.env"
}

@test "maxmemory is half the RAM less 128 MB, in whole MB, and never under 64 MB" {
  for pair in '4194304 1920mb' '1009100 364mb' '2041260 868mb' '262144 64mb' '393216 64mb'; do
    mem_total "${pair% *}"
    [ "$(valkey_memory)" = "${pair#* }" ] || { echo "${pair% *} kB: $(valkey_memory)"; return 1; }
  done
}

@test "app_prepare fails and leaves no .env when the RAM or the image's valkey ids cannot be read" {
  printf 'nothing\n' >"$(p /proc/meminfo)"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/.env" ]
  mem_total 4194304
  : >"$V/id_fail"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/.env" ]
  rm "$V/id_fail"
  IMAGE_UID=0
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/.env" ]
}

@test "the data directory is root's, 0700; conf/ and tls/ belong to the image's valkey user, 0700" {
  app_prepare
  [ "$(stat -c %a "$DATA")" = 700 ]
  grep -qxF "chown root:root $DATA" "$STUB_TMP/calls.log"
  for d in conf tls; do
    [ "$(stat -c %a "$DATA/$d")" = 700 ]
    grep -qxF "chown $IMAGE_UID:$IMAGE_GID $DATA/$d" "$STUB_TMP/calls.log"
  done
}

@test "app_prepare makes the page's paths, the policy for the page, now and at boot" {
  app_prepare
  [ "$(stat -c %a "$(p /run/vps-apps-valkey/inbox)")" = 700 ]
  [ "$(cat "$DATA/page-status/host")" = "$VA_HOST" ]
  [ "$(cat "$DATA/page-status/policy")" = noeviction ]
  [ "$(status_state)" = none ]
  grep -qxF 'd /run/vps-apps-valkey/inbox 0700 vps-apps-page vps-apps-page -' "$(p /etc/tmpfiles.d/vps-apps-valkey.conf)"
}

@test "valkey_acl_text and valkey_write_credentials refuse a password that is not of the generated shape" {
  app_prepare
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  for bad in '' short "$(printf 'A%.0s' $(seq 64))" "$(printf 'a%.0s' $(seq 65))"; do
    run valkey_acl_text "$bad"
    [ "$status" -ne 0 ]
    run valkey_write_credentials "$bad"
    [ "$status" -ne 0 ]
  done
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
}

# --- The accounts: app_up_setup and app_create_admin --------------------------------------------

@test "app_up_setup starts Valkey alone with the setup file, and exposes nothing" {
  app_prepare
  : >"$STUB_TMP/docker.log"
  app_up_setup
  [ "$(cat "$STUB_TMP/docker.log")" = "$(compose_line setup 'up -d valkey')" ]
  [ "$(cat "$V/valkey")" = setup ]
  [ "$(cat "$V/page")" = down ]
}

@test "app_create_admin: Valkey reads the ACL file, app logs in over the socket, a client that does not log in is refused" {
  app_prepare
  app_up_setup
  : >"$STUB_TMP/docker.log"
  app_create_admin "$PWF"
  pw="$(valkey_password)"
  ipw="$(valkey_internal_password)"
  load="$(line_is acl-load)"
  login="$(line_of '--user app -e PING')"
  noauth="$(line_of "exec -T valkey timeout 15 valkey-cli -s $VA_VALKEY_SOCKET -e PING")"
  [ "$load" -gt 0 ] && [ "$load" -lt "$login" ] && [ "$login" -lt "$noauth" ]
  # The passwords reach the client in its environment only, never on a command line.
  grep -qxF "app $pw" "$V/sock_pw"
  grep -qxF "vps-apps $ipw" "$V/sock_pw"
  refute_grep -qF "$pw" "$STUB_TMP/docker.log"
  refute_grep -qF "$ipw" "$STUB_TMP/docker.log"
  # Every socket call names REDISCLI_AUTH without a value.
  [ "$(grep -c -- ' --user ' "$STUB_TMP/docker.log")" -eq "$(grep -c -- 'exec -T -e REDISCLI_AUTH valkey timeout 15 valkey-cli ' "$STUB_TMP/docker.log")" ]
}

@test "app_create_admin fails when ACL LOAD fails, when app does not log in, when the default user answers, or without a password" {
  app_prepare
  app_up_setup
  : >"$V/acl_load_fail"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  grep -qF 'ACL LOAD failed' "$INSTALL_LOG"
  rm "$V/acl_load_fail"
  # The rules Valkey runs with hold another password for app.
  sed -i "s/^user app on #[0-9a-f]*/user app on #$(hash_of other)/" "$DATA/conf/users.acl"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  grep -qF 'the app password does not log in over the socket' "$INSTALL_LOG"
  app_prepare
  : >"$V/default_open"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  grep -qF 'a client that does not log in is not refused' "$INSTALL_LOG"
  rm "$V/default_open" "$CRED"
  : >"$STUB_TMP/docker.log"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  [ ! -s "$STUB_TMP/docker.log" ]
}

@test "valkey_wait_ready waits for the socket, and fails, bounded, when Valkey never answers" {
  app_prepare
  app_up_setup
  echo 3 >"$V/not_ready"
  VA_VALKEY_WAIT=30 valkey_wait_ready
  echo 1000 >"$V/not_ready"
  VA_VALKEY_WAIT=0 run valkey_wait_ready
  [ "$status" -ne 0 ]
  grep -qF 'not ready on its socket' "$INSTALL_LOG"
}

@test "page_set_install_password is called for a root without a password" {
  app_prepare
  app_up_setup
  app_create_admin "$PWF"
  h="$(cat "$(p /etc/vps-apps-auth/install.hash)")"
  [[ "$h" == '$y$'* ]]
  # The order password is read for that hash only: it is never Valkey's password.
  refute_grep -qF "$(cat "$PWF")" "$CRED" "$DATA/page-key/password" "$DATA/conf/users.acl" "$STUB_TMP/docker.log"
  root_shadow '$y$j9T$abc$def'
  app_create_admin "$PWF"
  [ ! -e "$(p /etc/vps-apps-auth/install.hash)" ]
}

# --- Exposure -----------------------------------------------------------------------------------

@test "app_expose in order: the page check, the page exposed, the certificate, Valkey with TLS, the proofs, then the port" {
  ready_to_expose
  trace_steps
  app_expose
  [ "$(stack_state)" = "$EXPOSED" ]
  ping="$(line_is auth-ping)"
  setup="$(line_is "$(compose_line setup 'up -d')")"
  inside="$(line_of ' exec -T page python3 ')"
  mode="$(line_is 'set_site_mode app')"
  page="$(line_is "$(compose_line expose 'up -d page')")"
  cert="$(line_is 'volume inspect --format {{.Mountpoint}} vps-apps-proxy_caddy_data')"
  vk="$(line_is "$(compose_line expose 'up -d valkey')")"
  name="$(line_of 'openssl s_client ')"
  tls="$(line_of ' --tls --cacert /etc/vps-apps/ca.crt --sni cache.example.com --user app -e PING')"
  noauth="$(line_of ' --tls --cacert /etc/vps-apps/ca.crt --sni cache.example.com -e PING')"
  plain="$(line_of ' -h cache.example.com -p 6379 -e PING')"
  fenced="$(line_of ' --user app -e CONFIG SET appendonly yes')"
  fw="$(line_is firewall_apply)"
  [ "$ping" -gt 0 ] && [ "$ping" -lt "$setup" ] && [ "$setup" -lt "$inside" ] && [ "$inside" -lt "$mode" ]
  [ "$mode" -lt "$page" ] && [ "$page" -lt "$cert" ] && [ "$cert" -lt "$vk" ] && [ "$vk" -lt "$name" ]
  [ "$name" -lt "$tls" ] && [ "$tls" -lt "$noauth" ] && [ "$noauth" -lt "$plain" ] && [ "$plain" -lt "$fenced" ]
  [ "$fenced" -lt "$fw" ]
  [ "$fw" -eq "$(wc -l <"$STUB_TMP/docker.log")" ]
  # Valkey was recreated with the certificate already in tls/.
  cmp "$(caddy_crt)" "$DATA/tls/server.crt"
  # Both layers of the firewall let 6379 in.
  grep -qxF '    tcp dport 6379 accept' "$(p /etc/vps-apps/vps-apps.nft)"
  grep -qF -- '--ctorigdstport 6379 -j RETURN' "$(p /etc/vps-apps/docker-user.v4)"
}

@test "the proofs run in a one-off container of the pinned image on the host network, unprivileged, with the password by name only" {
  ready_to_expose
  pw="$(valkey_password)"
  image="$(valkey_env_get VALKEY_IMAGE)"
  app_expose
  ca="$(p /etc/ssl/certs/ca-certificates.crt)"
  want="run --rm --pull never --network host --add-host $VA_HOST:$VA_IP --read-only --cap-drop ALL --security-opt no-new-privileges --user $IMAGE_UID -e REDISCLI_AUTH --mount type=bind,source=$ca,target=/etc/vps-apps/ca.crt,readonly --entrypoint timeout $image 15 valkey-cli -h $VA_HOST -p 6379 --tls --cacert /etc/vps-apps/ca.crt --sni $VA_HOST --user app -e PING"
  grep -qxF "$want" "$STUB_TMP/docker.log"
  grep -qxF "$pw" "$V/run_pw"
  refute_grep -qF "$pw" "$STUB_TMP/docker.log"
  # The name check reads the certificate for VA_HOST against the CA bundle alone.
  grep -qxF "openssl s_client -connect $VA_IP:6379 -servername $VA_HOST -verify_hostname $VA_HOST -verify_return_error -no-CApath -no-CAstore -CAfile $ca" "$STUB_TMP/docker.log"
}

@test "a certificate that is not for the name stops the exposure, back on the setup file, 6379 closed" {
  ready_to_expose
  : >"$V/name_bad"
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(stack_state)" = "$BACK_TO_SETUP" ]
  grep -qF 'hostname mismatch' "$INSTALL_LOG"
}

# proof_stops <flag>: with V/<flag>, app_expose fails and goes back to the setup file, 6379 closed.
proof_stops() {
  ready_to_expose
  : >"$V/$1"
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(stack_state)" = "$BACK_TO_SETUP" ]
}

@test "Valkey that does not answer over TLS stops the exposure, back on the setup file, 6379 closed" {
  proof_stops tls_down
  grep -qF 'app cannot log in over TLS' "$INSTALL_LOG"
}

@test "a client that does not log in and gets an answer stops the exposure, back on the setup file" {
  proof_stops noauth_open
  grep -qF 'a client that does not log in is not refused' "$INSTALL_LOG"
}

@test "a connection without TLS that is not closed stops the exposure, back on the setup file" {
  proof_stops plain_open
  grep -qF 'a connection without TLS is not closed' "$INSTALL_LOG"
}

@test "app allowed CONFIG SET or ACL stops the exposure, back on the setup file" {
  proof_stops unfenced
  grep -qF 'app is not refused CONFIG SET and ACL' "$INSTALL_LOG"
}

@test "a wrong password over TLS stops the exposure and logs Valkey's refusal, never the password" {
  ready_to_expose
  pw="$(valkey_password)"
  sed -i "s/^user app on #[0-9a-f]*/user app on #$(hash_of other)/" "$DATA/conf/users.acl"
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(stack_state)" = "$BACK_TO_SETUP" ]
  grep -qF 'app cannot log in over TLS' "$INSTALL_LOG"
  grep -qF 'WRONGPASS' "$INSTALL_LOG"
  refute_grep -qF "$pw" "$INSTALL_LOG"
}

@test "no certificate in time: the step fails after its tries, Valkey stays on the setup file, the port is not opened" {
  app_prepare
  app_up_setup
  app_create_admin "$PWF"
  fixture_ca >/dev/null
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(stack_state)" = "$BACK_TO_SETUP" ]
  grep -qF "no certificate for $VA_HOST from the proxy after 2 tries" "$INSTALL_LOG"
  [ ! -e "$DATA/tls/server.crt" ]
}

@test "app_expose refuses, and changes nothing, while the password check does not answer or the page shows anything without a session" {
  ready_to_expose
  : >"$V/auth_down"
  run app_expose
  [ "$status" -ne 0 ]
  [ "$(cat "$V/page")" = down ]
  rm "$V/auth_down"
  : >"$V/page_open"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  [ ! -e "$(p /etc/vps-apps/open-ports)" ]
}

@test "app_expose refuses without a valid server address or a recorded password, before it touches the stack" {
  ready_to_expose
  VA_IP=nope run app_expose
  [ "$status" -ne 0 ]
  rm "$CRED"
  run app_expose
  [ "$status" -ne 0 ]
  refute_grep -q 'compose' "$STUB_TMP/docker.log"
}

@test "a retry after a failure half way ends in the same state as a clean run" {
  ready_to_expose
  : >"$V/plain_open"
  run app_expose
  [ "$status" -ne 0 ]
  rm "$V/plain_open"
  app_expose
  [ "$(stack_state)" = "$EXPOSED" ]
  [ "$(grep -c '^6379/tcp$' "$(p /etc/vps-apps/open-ports)")" -eq 1 ]
}

@test "app_ready_check and app_restart_check need the page's login over HTTPS and Valkey over verified TLS" {
  exposed_valkey
  page_login_enforced_https() { [ ! -e "$V/https_open" ]; }
  app_ready_check
  app_restart_check
  : >"$V/https_open"
  run app_ready_check
  [ "$status" -ne 0 ]
  rm "$V/https_open"
  : >"$V/name_bad"
  run app_restart_check
  [ "$status" -ne 0 ]
}

@test "app_update_check and app_restart_check pass when the customer changed app's password outside the page: WRONGPASS over verified TLS proves TLS" {
  exposed_valkey
  page_login_enforced_https() { :; }
  page_retry() { "$@"; }
  sed -i "s/^user app on #[0-9a-f]*/user app on #$(hash_of other)/" "$V/acl"
  app_update_check
  app_restart_check
  : >"$V/tls_down"
  run app_update_check
  [ "$status" -ne 0 ]
  grep -qF 'does not answer over TLS' "$INSTALL_LOG"
}

@test "app_update_check: a page whose login cannot be proven over HTTPS is stopped, and Valkey is not checked; Valkey failing over TLS leaves the page up" {
  exposed_valkey
  page_retry() { "$@"; }
  page_login_enforced_https() { [ ! -e "$V/https_open" ]; }
  : >"$V/https_open"
  run app_update_check
  [ "$status" -ne 0 ]
  grep -qxF "$(compose_line expose 'stop page')" "$STUB_TMP/docker.log"
  [ ! -s "$V/run_pw" ]
  grep -qF 'the page is stopped' "$INSTALL_LOG"
  rm "$V/https_open"
  : >"$STUB_TMP/docker.log"
  : >"$V/tls_down"
  run app_update_check
  [ "$status" -ne 0 ]
  refute_grep -qE ' stop page$' "$STUB_TMP/docker.log"
}

@test "app_domain_added updates VA_SITE_ADDRS and recreates the page only" {
  exposed_valkey
  mkdir -p "$(p /etc/vps-apps)"
  printf 'cache.example.org\nbad name\n' >"$(p /etc/vps-apps/domains)"
  app_domain_added cache.example.org
  grep -qxF 'VA_SITE_ADDRS="cache.example.com cache.example.org"' "$DATA/.env"
  [ "$(cat "$STUB_TMP/docker.log")" = "$(compose_line expose 'up -d page')" ]
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
}

# --- The certificate ----------------------------------------------------------------------------

@test "certsync: no certificate for the host yet: exit 1, the TLS dir untouched" {
  app_prepare
  fixture_ca >/dev/null
  run valkey_cert_sync
  [ "$status" -eq 1 ]
  [ -z "$(ls -A "$DATA/tls")" ]
}

@test "certsync: the proxy's certificate for the host is installed in tls/ with its key, and its expiry goes to the page" {
  app_prepare
  caddy_pair "$VA_HOST" 60
  run valkey_cert_sync
  [ "$status" -eq 0 ]
  cmp "$(caddy_crt)" "$DATA/tls/server.crt"
  cmp "$(dirname "$(caddy_crt)")/$VA_HOST.key" "$DATA/tls/server.key"
  [ "$(cat "$DATA/page-status/cert-expiry")" = "$(date -u -d '+60 days' +%F)" ]
  # The same certificate again writes nothing.
  before="$(stat -c '%i %Y' "$DATA/tls/server.crt")"
  run valkey_cert_sync
  [ "$status" -eq 0 ]
  [ "$(stat -c '%i %Y' "$DATA/tls/server.crt")" = "$before" ]
}

@test "certsync: a certificate for another name, or one no CA in the bundle issued, is never taken" {
  app_prepare
  caddy_pair "$VA_HOST" 60 cache.example.org
  run valkey_cert_sync
  [ "$status" -eq 1 ]
  [ ! -e "$DATA/tls/server.crt" ]
  rm -rf "$CADDY/caddy"
  d="$CADDY/caddy/certificates/acme-v02.api.letsencrypt.org-directory/$VA_HOST"
  mkdir -p "$d"
  command openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$d/$VA_HOST.key" \
    -out "$d/$VA_HOST.crt" -subj "/CN=$VA_HOST" -addext "subjectAltName=DNS:$VA_HOST" -days 30 2>/dev/null
  run valkey_cert_sync
  [ "$status" -eq 1 ]
  [ ! -e "$DATA/tls/server.crt" ]
}

@test "certsync: Valkey picks the new certificate up by itself, so certsync sends Valkey nothing" {
  exposed_valkey
  caddy_pair "$VA_HOST" 80
  run valkey_cert_sync
  [ "$status" -eq 0 ]
  cmp "$(caddy_crt)" "$DATA/tls/server.crt"
  refute_grep -q 'exec' "$STUB_TMP/docker.log"
}

@test "certsync.sh and newpass.sh run only on a Valkey server and pass the exit codes on" {
  for s in certsync.sh newpass.sh; do
    [ -x "$APP_DIR/$s" ]
    grep -qF 'valkey' "$APP_DIR/$s"
    refute_grep -qi 'mariadb' "$APP_DIR/$s"
  done
  grep -qF 'valkey_cert_sync' "$APP_DIR/certsync.sh"
  grep -qF 'valkey_newpass_request' "$APP_DIR/newpass.sh"
  grep -qF 'valkey_newpass_recover' "$APP_DIR/newpass.sh"
}

@test "the certificate and new-password units are written and enabled, and needrestart never restarts them" {
  app_prepare
  u="$(p /etc/systemd/system)"
  for f in vps-apps-valkey-cert.service vps-apps-valkey-cert.timer vps-apps-valkey-cert-boot.timer \
    vps-apps-valkey-newpass.path vps-apps-valkey-newpass.service vps-apps-valkey-recover.service; do
    [ "$(stat -c %a "$u/$f")" = 644 ]
  done
  grep -qxF 'ExecStart=/bin/bash /opt/vps-apps/current/apps/valkey/newpass.sh' "$u/vps-apps-valkey-newpass.service"
  grep -qxF 'ExecStart=/bin/bash /opt/vps-apps/current/apps/valkey/newpass.sh --recover' "$u/vps-apps-valkey-recover.service"
  grep -qxF 'PathExists=/run/vps-apps-valkey/inbox/request' "$u/vps-apps-valkey-newpass.path"
  grep -qxF 'enable --now vps-apps-valkey-cert.timer' "$STUB_TMP/systemctl.log"
  for s in cert newpass recover; do
    grep -qF "\$nrconf{override_rc}->{qr(^vps-apps-valkey-$s\\.service\$)} = 0;" "$ROOT_DIR/base/files/needrestart-vps-apps.conf"
  done
}

# --- A new password -----------------------------------------------------------------------------

@test "a new password: pending first, the ACL file and ACL LOAD, new proved over TLS, old refused, then the files and pending removed" {
  exposed_valkey
  new_pass_request
  run valkey_newpass_request
  [ "$status" -eq 0 ]
  new="$(valkey_password)"
  [[ "$new" =~ ^[0-9a-f]{64}$ ]]
  [ "$new" != "$OLD" ]
  [ "$(loaded_hash app)" = "$(hash_of "$new")" ]
  [ "$(valkey_acl_app_hash)" = "$(hash_of "$new")" ]
  [ "$(cat "$DATA/page-key/password")" = "$new" ]
  grep -qxF "URL: rediss://app:$new@$VA_HOST:6379" "$CRED"
  [ ! -e "$PENDING" ]
  [ "$(status_state)" = done ]
  [ -z "$(ls -A "$(p /run/vps-apps-valkey/inbox)")" ]
  # Over TLS: the new password, then the old one.
  [ "$(cat "$V/run_pw")" = "$(printf '%s\n' "$new" "$OLD")" ]
  for k in "$OLD" "$new"; do
    refute_grep -qF "$k" "$STUB_TMP/docker.log" "$DATA/page-status/status.json"
    [[ "$output" != *"$k"* ]]
  done
}

# new_in_force: the password Valkey takes is the one the page and the credentials file show, the new
# one, and nothing is pending.
new_in_force() {
  new="$(valkey_password)"
  [ "$new" != "$OLD" ]
  [ "$(loaded_hash app)" = "$(hash_of "$new")" ]
  [ "$(valkey_acl_app_hash)" = "$(hash_of "$new")" ]
  [ "$(cat "$DATA/page-key/password")" = "$new" ]
  [ ! -e "$PENDING" ]
}

# old_in_force: the old password is the one Valkey takes and the one shown, the credentials file
# unchanged, and nothing is pending.
old_in_force() {
  [ "$(valkey_password)" = "$OLD" ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  [ "$(loaded_hash app)" = "$(hash_of "$OLD")" ]
  [ "$(valkey_acl_app_hash)" = "$(hash_of "$OLD")" ]
  [ "$(cat "$DATA/page-key/password")" = "$OLD" ]
  [ ! -e "$PENDING" ]
}

@test "Valkey loaded the new password but does not answer over TLS: the new one stays in force and is shown, and the page says the network check failed" {
  exposed_valkey
  : >"$V/tls_hang"
  new_pass_request
  run valkey_newpass_request
  [ "$status" -eq 0 ]
  new_in_force
  [ "$(status_state)" = done ]
  jq -r .message "$DATA/page-status/status.json" | grep -qF 'the check over TLS on the server'"'"'s address did not pass'
}

@test "the old password still answering over TLS does not roll back a new password Valkey enforces on its socket" {
  exposed_valkey
  # Any password gets in over TLS: the old one is not refused there.
  : >"$V/tls_any"
  new_pass_request
  run valkey_newpass_request
  [ "$status" -eq 0 ]
  new_in_force
  jq -r .message "$DATA/page-status/status.json" | grep -qF 'did not pass'
}

@test "Valkey does not take the new password (ACL LOAD fails): the ACL file gets the old one back, the files unchanged, pending removed, status failed" {
  exposed_valkey
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  new_pass_request
  # ACL LOAD fails once the change is pending (the check before it loads the file as it is).
  eval "pend_$(declare -f docker)"
  docker() {
    [ ! -e "$PENDING" ] || : >"$V/acl_load_fail"
    pend_docker "$@"
  }
  run valkey_newpass_request
  [ "$status" -ne 0 ]
  old_in_force
  [ "$(status_state)" = failed ]
  [[ "$output" == *"Valkey did not take the new password"* ]]
}

@test "Valkey does not answer after ACL LOAD: nothing is rolled back, the pending file stays, and the next run settles the new password from the ACL file" {
  exposed_valkey
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  new_pass_request
  # app's client gets no answer from the moment the change's ACL LOAD ran (once).
  eval "hang_$(declare -f docker)"
  docker() {
    hang_docker "$@" || return
    if [ -e "$PENDING" ] && [ ! -e "$V/hung_once" ] && [[ "$*" == *"--user vps-apps -e ACL LOAD"* ]]; then
      : >"$V/sock_hang_app"
      : >"$V/hung_once"
    fi
  }
  run valkey_newpass_request
  [ "$status" -ne 0 ]
  [ "$(status_state)" = failed ]
  # The ACL file keeps the new password, which Valkey loaded; the page still shows the old one
  # until a run proves which one Valkey takes.
  [ -f "$PENDING" ]
  [ "$(valkey_acl_app_hash)" = "$(hash_of "$(cat "$PENDING")")" ]
  [ "$(loaded_hash app)" = "$(hash_of "$(cat "$PENDING")")" ]
  [ "$(valkey_password)" = "$OLD" ]
  # Valkey answers again: the check at boot (or the next request) makes the files follow it.
  rm "$V/sock_hang_app"
  run valkey_newpass_recover
  [ "$status" -eq 0 ]
  new_in_force
}

@test "the old password cannot be put back and proved: the pending file stays for the next run" {
  exposed_valkey
  new_pass_request
  # Once the change is pending: ACL LOAD fails, so app's check of the new password is answered
  # WRONGPASS; then app's client gets no answer, so the old one cannot be proved.
  eval "once_$(declare -f docker)"
  docker() {
    if [ -e "$PENDING" ]; then
      : >"$V/acl_load_fail"
      if [[ "$*" == *"--user app -e PING"* ]] && [ -e "$V/checked_once" ]; then
        : >"$V/sock_hang_app"
      fi
      [[ "$*" != *"--user app -e PING"* ]] || : >"$V/checked_once"
    fi
    once_docker "$@"
  }
  run valkey_newpass_request
  [ "$status" -ne 0 ]
  [ -f "$PENDING" ]
  [ "$(valkey_password)" = "$OLD" ]
  [ "$(status_state)" = failed ]
}

@test "every valkey-cli this app runs is bounded by timeout in its container, so a client that gets no answer ends, and --rm removes it" {
  app_prepare
  app_up_setup
  app_create_admin "$PWF"
  fixture_ca >/dev/null
  caddy_pair "$VA_HOST" 60
  app_expose
  OLD="$(valkey_password)"
  new_pass_request
  valkey_newpass_request
  app_update_host
  grep -q 'valkey-cli' "$STUB_TMP/docker.log"
  grep -q -- '--entrypoint timeout ' "$STUB_TMP/docker.log"
  refute_grep -vE ' valkey timeout 15 valkey-cli | --entrypoint timeout [^ ]+ 15 valkey-cli ' <(grep 'valkey-cli' "$STUB_TMP/docker.log")
  # A client that gets no answer: the readiness wait ends, bounded, and app_create_admin fails.
  : >"$V/sock_hang_vps-apps"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
}

@test "--recover: the ACL file holds the pending password, so the files follow it" {
  exposed_valkey
  new="$(printf 'b%.0s' $(seq 64))"
  pending_is "$new"
  valkey_write_acl "$new"
  run valkey_newpass_recover
  [ "$status" -eq 0 ]
  [ "$(valkey_password)" = "$new" ]
  [ "$(cat "$DATA/page-key/password")" = "$new" ]
  [ "$(loaded_hash app)" = "$(hash_of "$new")" ]
  [ ! -e "$PENDING" ]
  [ "$(status_state)" = done ]
}

@test "--recover: the ACL file holds the recorded password, so the pending one is dropped" {
  exposed_valkey
  pending_is "$(printf 'b%.0s' $(seq 64))"
  run valkey_newpass_recover
  [ "$status" -eq 0 ]
  [ "$(valkey_password)" = "$OLD" ]
  [ ! -e "$PENDING" ]
  [ "$(status_state)" = failed ]
}

@test "--recover: neither password in the ACL file gives app the recorded one again, proved" {
  exposed_valkey
  pending_is "$(printf 'b%.0s' $(seq 64))"
  sed -i "s/^user app on #[0-9a-f]*/user app on #$(hash_of other)/" "$DATA/conf/users.acl"
  run valkey_newpass_recover
  [ "$status" -eq 0 ]
  [ "$(valkey_acl_app_hash)" = "$(hash_of "$OLD")" ]
  [ "$(loaded_hash app)" = "$(hash_of "$OLD")" ]
  [ ! -e "$PENDING" ]
}

@test "--recover without a pending file: an ACL file changed outside the page is left alone, and the page says so" {
  exposed_valkey
  sed -i "s/^user app on #[0-9a-f]*/user app on #$(hash_of other)/" "$DATA/conf/users.acl"
  cp "$DATA/conf/users.acl" "$BATS_TEST_TMPDIR/acl"
  run valkey_newpass_recover
  [ "$status" -eq 0 ]
  cmp "$DATA/conf/users.acl" "$BATS_TEST_TMPDIR/acl"
  [ "$(status_state)" = failed ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$VA_VALKEY_CHANGED_OUTSIDE" ]
  # Once the recorded password is in the file again, the warning goes.
  valkey_write_acl "$OLD"
  run valkey_newpass_recover
  [ "$status" -eq 0 ]
  [ "$(status_state)" = none ]
}

@test "--recover at boot leaves a stack with no Valkey container, or one stopped on purpose, alone" {
  exposed_valkey
  pending_is "$(printf 'b%.0s' $(seq 64))"
  for state in "" exited; do
    printf '%s' "$state" >"$V/container_state"
    : >"$V/sock_pw"
    run valkey_newpass_recover
    [ "$status" -eq 0 ]
    [ -f "$PENDING" ]
    [ ! -s "$V/sock_pw" ]
  done
}

@test "before exposure a request changes nothing and says so; with no request nothing happens" {
  app_prepare
  app_up_setup
  app_create_admin "$PWF"
  old="$(valkey_password)"
  run valkey_newpass_request
  [ "$status" -eq 0 ]
  [ "$(status_state)" = none ]
  new_pass_request
  run valkey_newpass_request
  [ "$status" -ne 0 ]
  [ "$(valkey_password)" = "$old" ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "The password was not changed: the server is not ready yet." ]
}

@test "a request that is not an empty file of the page user is dropped without a new password" {
  exposed_valkey
  inbox="$(p /run/vps-apps-valkey/inbox)"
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
    run valkey_newpass_request
    [ "$status" -ne 0 ] || { echo "taken: $kind"; return 1; }
    [ ! -e "$inbox/request" ] && [ ! -L "$inbox/request" ]
    [ "$(valkey_password)" = "$OLD" ]
    [ "$(status_state)" = failed ]
  done
  # No ACL LOAD ran, and nothing is left in the work directory.
  [ "$(line_is acl-load)" -eq 0 ]
  [ -z "$(ls -A "$(p /run/vps-apps-valkey/work)")" ]
}

@test "a run that dies while working leaves the status failed, not working" {
  app_prepare
  valkey_write_status working "x"
  valkey_newpass_interrupted
  [ "$(status_state)" = failed ]
}

# --- The eviction policy ------------------------------------------------------------------------

@test "valkey_set_policy writes the policy in the .env, keeps every other line, and restarts Valkey with it" {
  exposed_valkey
  grep -v '^VALKEY_MAXMEMORY_POLICY=' "$DATA/.env" >"$BATS_TEST_TMPDIR/rest"
  valkey_set_policy allkeys-lru
  grep -qxF 'VALKEY_MAXMEMORY_POLICY=allkeys-lru' "$DATA/.env"
  [ "$(grep -c '^VALKEY_MAXMEMORY_POLICY=' "$DATA/.env")" -eq 1 ]
  diff <(grep -v '^VALKEY_MAXMEMORY_POLICY=' "$DATA/.env") "$BATS_TEST_TMPDIR/rest"
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  [ "$(valkey_policy)" = allkeys-lru ]
  [ "$(cat "$DATA/page-status/policy")" = allkeys-lru ]
  grep -qxF "$(compose_line expose 'up -d valkey')" "$STUB_TMP/docker.log"
}

@test "valkey_set_policy refuses a name Valkey does not have, and changes nothing" {
  exposed_valkey
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/env"
  for bad in '' allkeys noeviction2 'allkeys-lru x' '$(id)'; do
    run valkey_set_policy "$bad"
    [ "$status" -eq 2 ]
  done
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env"
  [ ! -s "$STUB_TMP/docker.log" ]
}

@test "valkey_set_policy without a .env (an install that failed before writing it) fails and writes none" {
  exposed_valkey
  rm "$DATA/.env"
  run valkey_set_policy allkeys-lru
  [ "$status" -eq 1 ]
  [ ! -e "$DATA/.env" ]
  [ "$(cat "$DATA/page-status/policy")" = noeviction ]
  [ ! -s "$STUB_TMP/docker.log" ]
}

@test "valkey_set_policy: the page shows the new policy only once Valkey was recreated with it" {
  exposed_valkey
  compose_line expose 'up -d valkey' >"$V/up_fail"
  run valkey_set_policy allkeys-lru
  [ "$status" -eq 1 ]
  [ "$(cat "$DATA/page-status/policy")" = noeviction ]
}

# --- rc status and rc update ----------------------------------------------------------------------

@test "app_status: the memory limit and the policy, the certificate's expiry, a warning under 14 days" {
  app_prepare
  run app_status
  [ "${lines[0]}" = 'Memory limit: 1920mb, eviction policy: noeviction (rc valkey policy changes it)' ]
  [ "${lines[1]}" = 'TLS certificate: not installed yet' ]
  make_pair "$DATA/tls" server 10 "$VA_HOST"
  run app_status
  [ "${lines[1]}" = "TLS certificate: valid until $(date -u -d '+10 days' +%F)" ]
  [ "${lines[2]}" = "Warning: the certificate expires in 10 days; check that the server's name still points here." ]
}

# fake_images: "image inspect" and "pull -q" of an image by digest, from IMG/<hex> (its
# VALKEY_VERSION; .local when it is on the server), on top of fake_valkey's docker.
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
      [[ "$*" != *Config.Env* ]] || printf 'PATH=/usr/bin\nGOSU_VERSION=1.17\nVALKEY_VERSION=%s\n\n' "$(cat "$IMG/$hex")"
      return 0
    fi
    fake_images_docker "$@"
  }
}

# update_server <running version> <newest version>: the .env pinned to an older image of the tag
# that is on the server, and the registry's newest digest of the tag ("" for one it does not serve).
update_server() {
  [ -n "${IMG:-}" ] || fake_images
  config_env
  OLD="$(digest_of old-image)"
  NEW="$(digest_of "$VA_VALKEY_IMAGE_REF")"
  sed -i "s|^VALKEY_IMAGE=.*|VALKEY_IMAGE=valkey/valkey@sha256:$OLD|" "$DATA/.env"
  printf '%s\n' "$1" >"$IMG/$OLD"
  : >"$IMG/$OLD.local"
  [ -z "$2" ] || printf '%s\n' "$2" >"$IMG/$NEW"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
  : >"$STUB_TMP/docker.log"
}

@test "valkey_image_major reads the major version from the image's VALKEY_VERSION" {
  fake_images
  img="valkey/valkey@sha256:$(digest_of x)"
  : >"$IMG/$(digest_of x).local"
  for v in 9.0.1 9.2.2 9.10.0; do
    printf '%s\n' "$v" >"$IMG/$(digest_of x)"
    [ "$(valkey_image_major "$img")" = 9 ]
  done
  printf '10.0.0\n' >"$IMG/$(digest_of x)"
  [ "$(valkey_image_major "$img")" = 10 ]
  for v in nine 9 ''; do
    printf '%s\n' "$v" >"$IMG/$(digest_of x)"
    run valkey_image_major "$img"
    [ "$status" -ne 0 ]
  done
  run valkey_image_major valkey/valkey:9
  [ "$status" -ne 0 ]
}

@test "app_update_env moves Valkey to the tag's newest digest within major 9" {
  update_server 9.2.2 9.2.3
  out="$BATS_TEST_TMPDIR/out"
  run app_update_env "$DATA/.env" "$out"
  [ "$status" -eq 0 ]
  grep -qxF "VALKEY_IMAGE=valkey/valkey@sha256:$NEW" "$out"
  grep -qxF 'VALKEY_IMAGE_REF=valkey/valkey:9' "$out"
  [[ "$output" == *"still Valkey 9"* ]]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
}

@test "app_update_env refuses another major, or an image it cannot read, and the .env stays" {
  for pair in '9.2.2 10.0.0' '8.1.4 9.0.0' '9.2.2 nine'; do
    rm -f "$IMG"/* 2>/dev/null || true
    update_server "${pair% *}" "${pair#* }"
    run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 1 ] || { echo "$pair"; return 1; }
    [[ "$output" == *"nothing changed"* ]]
    cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
  done
  grep -qF 'the newest valkey/valkey:9 is Valkey 10, and this server runs Valkey 9' "$INSTALL_LOG"
}

@test "app_update_env with the tag still on the running digest checks nothing" {
  fake_images
  config_env
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  refute_grep -q 'image inspect\|pull -q' "$STUB_TMP/docker.log"
}

@test "app_update_host writes the ACL file again with a newer release's rules and loads it, keeping the password" {
  exposed_valkey
  # An older release's rules: app could run DEBUG.
  sed -i 's/ -debug//' "$DATA/conf/users.acl"
  docker compose -f "$APP_DIR/compose.yml" -f "$APP_DIR/compose.expose.yml" --env-file "$DATA/.env" up -d valkey
  : >"$STUB_TMP/docker.log"
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  app_update_host
  grep -qF ' -debug ' "$DATA/conf/users.acl"
  grep -qF ' -debug ' "$V/acl"
  [ "$(line_is acl-load)" -gt 0 ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  # A second run finds nothing to change in the file, and still has Valkey load it: what Valkey
  # holds in memory may differ from the file.
  cp "$DATA/conf/users.acl" "$BATS_TEST_TMPDIR/acl"
  : >"$STUB_TMP/docker.log"
  app_update_host
  cmp "$DATA/conf/users.acl" "$BATS_TEST_TMPDIR/acl"
  [ "$(line_is acl-load)" -gt 0 ]
}

@test "app_update_host has Valkey load a hash set by hand in the file but not loaded, and the banner says what Valkey enforces" {
  exposed_valkey
  other="$(hash_of "$(printf 'd%.0s' $(seq 64))")"
  # Edited by hand on this release's rules, never loaded: Valkey still takes the shown password.
  sed -i "s/^user app on #[0-9a-f]\{64\} /user app on #$other /" "$DATA/conf/users.acl"
  [ "$(loaded_hash app)" = "$(hash_of "$OLD")" ]
  app_update_host
  [ "$(line_is acl-load)" -gt 0 ]
  [ "$(loaded_hash app)" = "$other" ]
  [ "$(status_state)" = failed ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$VA_VALKEY_CHANGED_OUTSIDE" ]
}

@test "app_update_host clears the banner once Valkey, having loaded the file, takes the shown password, even when it ran with another one" {
  exposed_valkey
  other="$(hash_of "$(printf 'd%.0s' $(seq 64))")"
  # Valkey runs with a hash loaded earlier; the file holds the shown password's again.
  sed -i "s/^user app on #[0-9a-f]\{64\} /user app on #$other /" "$V/acl"
  valkey_write_status failed "$VA_VALKEY_CHANGED_OUTSIDE"
  app_update_host
  [ "$(line_is acl-load)" -gt 0 ]
  [ "$(loaded_hash app)" = "$(hash_of "$OLD")" ]
  [ "$(status_state)" = none ]
}

@test "app_update_host leaves the banner as it is when Valkey does not answer app's check: the file says nothing about what Valkey takes" {
  exposed_valkey
  valkey_write_status failed "$VA_VALKEY_CHANGED_OUTSIDE"
  : >"$V/sock_hang_app"
  app_update_host
  [ "$(status_state)" = failed ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$VA_VALKEY_CHANGED_OUTSIDE" ]
  rm "$V/sock_hang_app"
  # And the other way: no banner is set on a check that got no answer.
  valkey_write_status none ""
  other="$(hash_of "$(printf 'd%.0s' $(seq 64))")"
  sed -i "s/^user app on #[0-9a-f]\{64\} /user app on #$other /" "$DATA/conf/users.acl"
  : >"$V/sock_hang_app"
  app_update_host
  [ "$(status_state)" = none ]
}

@test "valkey_acl_app_hash finds app's hash anywhere on its line, in either case, in lowercase; a plaintext password or another user's line is no hash" {
  exposed_valkey
  acl="$DATA/conf/users.acl"
  h="$(hash_of x)"
  printf 'user default off\nuser app on >plain ~* &* #%s +@all\n' "$(tr a-f A-F <<<"$h")" >"$acl"
  [ "$(valkey_acl_app_hash)" = "$h" ]
  printf '  user   app on resetpass #%s ~*\n' "$h" >"$acl"
  [ "$(valkey_acl_app_hash)" = "$h" ]
  printf 'user app on >plain ~* +@all\n' >"$acl"
  [ -z "$(valkey_acl_app_hash)" ]
  printf 'user apple on #%s ~*\nuser app on #%s0 ~*\n' "$h" "$h" >"$acl"
  [ -z "$(valkey_acl_app_hash)" ]
  rm "$acl"
  run valkey_acl_app_hash
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "app_update_host keeps a hand-set hash written in uppercase or after other rules, in the app's own form, and loads it" {
  exposed_valkey
  h="$(hash_of x)"
  sed -i "s/^user app on #[0-9a-f]\{64\} /user app on >plain ~* #$(tr a-f A-F <<<"$h") /" "$DATA/conf/users.acl"
  app_update_host
  grep -q "^user app on #$h " "$DATA/conf/users.acl"
  refute_grep -qF '>plain' "$DATA/conf/users.acl"
  [ "$(loaded_hash app)" = "$h" ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$VA_VALKEY_CHANGED_OUTSIDE" ]
}

@test "app_update_host keeps a password changed outside the page in the ACL file, takes the newer rules, and the page keeps saying so" {
  exposed_valkey
  other="$(hash_of "$(printf 'd%.0s' $(seq 64))")"
  # The customer's own hash in the ACL file, on an older release's rules.
  sed -i -e "s/^user app on #[0-9a-f]\{64\} /user app on #$other /" -e 's/ -debug//' "$DATA/conf/users.acl"
  docker compose -f "$APP_DIR/compose.yml" -f "$APP_DIR/compose.expose.yml" --env-file "$DATA/.env" up -d valkey
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  app_update_host
  [ "$(valkey_acl_app_hash)" = "$other" ]
  [ "$(loaded_hash app)" = "$other" ]
  grep -qF ' -debug ' "$DATA/conf/users.acl"
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  [ "$(status_state)" = failed ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "$VA_VALKEY_CHANGED_OUTSIDE" ]
}

@test "app_update_host with the shown password in force clears the changed-outside banner" {
  exposed_valkey
  valkey_write_status failed "$VA_VALKEY_CHANGED_OUTSIDE"
  app_update_host
  [ "$(valkey_acl_app_hash)" = "$(hash_of "$OLD")" ]
  [ "$(status_state)" = none ]
}

@test "app_update_host on an ACL file whose app line is not the app's own shape writes the recorded password's hash" {
  exposed_valkey
  sed -i 's/^user app on #[0-9a-f]*/user app on >plaintext/' "$DATA/conf/users.acl"
  app_update_host
  [ "$(valkey_acl_app_hash)" = "$(hash_of "$OLD")" ]
}

# --- The server page ------------------------------------------------------------------------------

py_class() {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  run bash -c 'cd "$1" && python3 -B -m unittest "$2"' _ "$ROOT_DIR/tests/py" "$1"
  [ "$status" -eq 0 ] || printf '%s\n' "$output"
  [ "$status" -eq 0 ]
}

@test "page.py: after the login it shows the connection details, the password behind a show control, and examples that read it from the environment" {
  py_class test_valkey_page.WhatItShows
}

@test "page.py: Make a new password asks to confirm, then drops one empty request and shows it waiting" {
  py_class test_valkey_page.TheNewPassword
}

# --- The real Valkey image --------------------------------------------------------------------------

# real_start <overlay>: the real valkey/valkey:9 image with the command line the merged compose files
# give (the .env from app_prepare), the ACL file app_prepare wrote and, for the expose overlay, a
# certificate for valkey.test from the test CA, as the compose service runs it (its user, read-only,
# no capabilities, the socket on a tmpfs, the data in a volume), on a network of its own by the name
# valkey.test. Port 6379 is also published on 127.0.0.1 at RPORT, for the host's openssl. Waits until Valkey answers on its socket.
real_start() {
  local docker cfg conf tls i
  local -a cmd=()
  docker="$(real_docker)"
  "$docker" image inspect valkey/valkey:9 >/dev/null 2>&1 || "$docker" pull -q valkey/valkey:9 >/dev/null
  app_prepare
  cfg="$(merged_config compose.yml "$1")"
  mapfile -t cmd < <(jq -r '.services.valkey.command[]' <<<"$cfg")
  # The files as the container's user reads them (the tests cannot chown them to it).
  conf="$BATS_TEST_TMPDIR/real-conf"
  tls="$BATS_TEST_TMPDIR/real-tls"
  mkdir -p "$conf" "$tls"
  cp "$DATA/conf/users.acl" "$conf/users.acl"
  make_pair "$tls" server 30 valkey.test
  chmod 0755 "$conf" "$tls"
  chmod 0644 "$conf/users.acl" "$tls/server.crt" "$tls/server.key"
  REAL_VK="vps-apps-valkey-test-$$-$BATS_TEST_NUMBER"
  "$docker" network create "$REAL_VK-net" >/dev/null
  "$docker" run -d --name "$REAL_VK" --network "$REAL_VK-net" --network-alias valkey.test --user "$IMAGE_UID:$IMAGE_GID" --read-only --cap-drop ALL \
    --security-opt no-new-privileges --tmpfs "/run/valkey:uid=$IMAGE_UID,gid=$IMAGE_GID,mode=0700" \
    -v "$REAL_VK-data:/data" -v "$(native_path "$conf"):/etc/vps-apps/conf:ro" \
    -v "$(native_path "$tls"):/etc/vps-apps/tls:ro" -p 127.0.0.1::6379 valkey/valkey:9 "${cmd[@]}" >/dev/null
  RPORT="$("$docker" port "$REAL_VK" 6379/tcp | head -n 1 | sed 's/.*://')"
  for i in $(seq 1 60); do
    real_sock vps-apps "$(valkey_internal_password)" INFO persistence 2>/dev/null | grep -q '^loading:0' && return 0
    sleep 0.5
  done
  "$docker" logs "$REAL_VK" >&2
  return 1
}

# real_sock <user> <password> <args...>: valkey-cli on the container's socket as <user>.
real_sock() {
  local user="$1" pw="$2"
  shift 2
  REDISCLI_AUTH="$pw" "$(real_docker)" exec -e REDISCLI_AUTH "$REAL_VK" valkey-cli -s /run/valkey/valkey.sock \
    --user "$user" -e "$@" 2>&1
}

# real_net <tls|tls-noauth|plain> <password or ""> <args...>: valkey-cli from another container on
# Valkey's network to valkey.test:6379, verifying the test CA.
real_net() {
  local mode="$1" pw="${2:-}"
  local -a opts=()
  shift 2
  case "$mode" in
    tls) opts=(--tls --cacert /ca.crt --user app) ;;
    tls-noauth) opts=(--tls --cacert /ca.crt) ;;
    plain) opts=() ;;
  esac
  REDISCLI_AUTH="$pw" "$(real_docker)" run --rm --network "$REAL_VK-net" -e REDISCLI_AUTH \
    -v "$(native_path "$BATS_TEST_TMPDIR/ca-fixture/root.crt"):/ca.crt:ro" --entrypoint valkey-cli valkey/valkey:9 \
    -h valkey.test -p 6379 "${opts[@]}" -e "$@" 2>&1
}

@test "real Valkey 9, exposed: TLS with app's password works; plain, no login, the default user and a wrong password are refused" {
  need_real_docker
  real_start compose.expose.yml
  pw="$(valkey_password)"
  run real_net tls "$pw" PING
  [ "$status" -eq 0 ]
  [ "$output" = PONG ]
  run real_net tls "$(printf 'f%.0s' $(seq 64))" PING
  [ "$status" -ne 0 ]
  [[ "$output" == *WRONGPASS* ]]
  run real_net tls-noauth "" PING
  [ "$status" -ne 0 ]
  [[ "$output" == *NOAUTH* ]]
  # The default user is off: AUTH as default fails whatever the password.
  run real_net tls-noauth "" AUTH default "$pw"
  [ "$status" -ne 0 ]
  [[ "$output" == *WRONGPASS* ]]
  run real_net plain "" PING
  [ "$status" -ne 0 ]
  [[ "$output" == *"Connection reset by peer"* || "$output" == *"Server closed the connection"* ]]
  # TLS 1.1 is refused; 1.3 works.
  run command openssl s_client -connect "127.0.0.1:$RPORT" -tls1_1 </dev/null
  [ "$status" -ne 0 ]
  run command openssl s_client -connect "127.0.0.1:$RPORT" -tls1_3 -servername valkey.test \
    -CAfile "$BATS_TEST_TMPDIR/ca-fixture/root.crt" -verify_return_error </dev/null
  [ "$status" -eq 0 ]
}

@test "real Valkey 9: app runs what BullMQ, Horizon and session stores need, and is refused the commands that take the server over" {
  need_real_docker
  real_start compose.expose.yml
  pw="$(valkey_password)"
  # Lua: EVAL, SCRIPT LOAD and EVALSHA, as BullMQ and Horizon run their scripts.
  run real_net tls "$pw" EVAL "redis.call('SET', KEYS[1], ARGV[1]); return redis.call('GET', KEYS[1])" 1 bull:k v1
  [ "$output" = v1 ]
  sha="$(real_net tls "$pw" SCRIPT LOAD "return redis.call('INCR', KEYS[1])")"
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]]
  run real_net tls "$pw" EVALSHA "$sha" 1 counter
  [ "$output" = 1 ]
  for c in 'SET session:1 data EX 60' 'XADD bull:events 1-1 event added' 'ZADD bull:delayed 1 job' \
    'HSET bull:job:1 name x' 'CLIENT SETNAME worker' 'INFO server' 'CONFIG GET maxmemory-policy' \
    'ACL WHOAMI' 'FUNCTION LIST' 'MULTI' 'BGSAVE' 'LASTSAVE' 'PUBLISH bull:chan msg' "SCRIPT EXISTS $sha" \
    'SCRIPT FLUSH' 'CLIENT LIST'; do
    # shellcheck disable=SC2086 # one word per argument
    run real_net tls "$pw" $c
    [ "$status" -eq 0 ] || { echo "$c: $output"; return 1; }
  done
  # SCRIPT KILL is allowed: with no script running Valkey answers NOTBUSY, not NOPERM.
  run real_net tls "$pw" SCRIPT KILL
  [[ "$output" == *NOTBUSY* ]]
  for c in 'CONFIG SET maxmemory 1' 'CONFIG REWRITE' 'ACL SETUSER x on' 'ACL LIST' 'ACL LOAD' 'SHUTDOWN NOSAVE' \
    'MODULE LIST' 'REPLICAOF NO ONE' 'SLAVEOF NO ONE' 'FAILOVER ABORT' 'SYNC' 'PFDEBUG GETREG x' \
    'SCRIPT DEBUG SYNC' 'CLIENT PAUSE 1000' 'CLIENT UNPAUSE'; do
    # shellcheck disable=SC2086
    run real_net tls "$pw" $c
    [ "$status" -ne 0 ] || { echo "$c ran: $output"; return 1; }
    [[ "$output" == *NOPERM* ]] || { echo "$c: $output"; return 1; }
  done
  # DEBUG is refused before the ACL is read: enable-debug-command no refuses it to every client.
  run real_net tls "$pw" DEBUG SLEEP 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"DEBUG command not allowed"* ]]
  # The internal account loads the ACL file and reads INFO, and nothing else.
  ipw="$(valkey_internal_password)"
  [ "$(real_sock vps-apps "$ipw" ACL LOAD)" = OK ]
  run real_sock vps-apps "$ipw" GET session:1
  [[ "$output" == *NOPERM* ]]
  # The image has the timeout every probe of this app runs valkey-cli under.
  run "$(real_docker)" run --rm --network none --entrypoint timeout valkey/valkey:9 5 valkey-cli --version
  [ "$status" -eq 0 ]
  [[ "$output" == "valkey-cli 9."* ]]
}

@test "real Valkey 9: data survives a restart, and a new password by ACL LOAD lets the new one in and the old one out" {
  need_real_docker
  real_start compose.expose.yml
  pw="$(valkey_password)"
  real_net tls "$pw" SET kept yes
  "$(real_docker)" restart "$REAL_VK" >/dev/null
  for i in $(seq 1 60); do
    real_sock vps-apps "$(valkey_internal_password)" INFO persistence | grep -q '^loading:0' && break
    sleep 0.5
  done
  run real_net tls "$pw" GET kept
  [ "$output" = yes ]
  new="$(printf 'c%.0s' $(seq 64))"
  valkey_acl_text "$new" >"$BATS_TEST_TMPDIR/real-conf/users.acl"
  [ "$(real_sock vps-apps "$(valkey_internal_password)" ACL LOAD)" = OK ]
  run real_net tls "$new" GET kept
  [ "$output" = yes ]
  run real_net tls "$pw" PING
  [[ "$output" == *WRONGPASS* ]]
  # A file Valkey cannot take changes nothing: the rules it had stay.
  printf 'user app on nonsense\n' >"$BATS_TEST_TMPDIR/real-conf/users.acl"
  run real_sock vps-apps "$(valkey_internal_password)" ACL LOAD
  [ "$status" -ne 0 ]
  run real_net tls "$new" PING
  [ "$output" = PONG ]
}

@test "real Valkey 9, before exposure: it starts from the setup command line with its settings, and listens on no TCP port" {
  need_real_docker
  real_start compose.setup.yml
  pw="$(valkey_password)"
  [ "$(real_sock app "$pw" CONFIG GET port | tail -n 1)" = 0 ]
  [ "$(real_sock app "$pw" CONFIG GET save | tail -n 1)" = '3600 1 300 100 60 10000' ]
  [ "$(real_sock app "$pw" CONFIG GET maxmemory | tail -n 1)" = $((1920 * 1024 * 1024)) ]
  [ "$(real_sock app "$pw" CONFIG GET maxmemory-policy | tail -n 1)" = noeviction ]
  [ "$(real_sock app "$pw" CONFIG GET appendonly | tail -n 1)" = yes ]
  run real_net plain "" PING
  [ "$status" -ne 0 ]
  refute_grep -q PONG <<<"$output"
  real_sock app "$pw" INFO server | grep -q '^valkey_version:9\.'
}
