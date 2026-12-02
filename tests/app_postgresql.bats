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
  # shellcheck source=../apps/postgresql/app.sh
  . "$APP_DIR/app.sh"
  VA_HOST=pg.example.com
  export VA_HOST
  DATA="$(p /opt/vps-apps-data/postgresql)"
  CRED="$(p /root/vps-apps-credentials.txt)"
  INSTALL_LOG="$(p /var/log/vps-apps-install.log)"
  # The uid of the user postgres in the image, as the one-off container answers it.
  IMAGE_PG_UID=999
  mem_total 4194304
  fake_host
  fake_image_id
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

@test "PostgreSQL keeps its data in a volume and mounts the hba directory, the TLS directory and the CA bundle read-only" {
  need_real_docker
  config_env
  for over in compose.setup.yml compose.expose.yml; do
    cfg="$(merged_config compose.yml "$over")"
    [ "$(jq -r '[.services.postgres.volumes[] | select(.type == "volume")] | map("\(.source) \(.target)") | join(",")' <<<"$cfg")" = \
      "postgres_data /var/lib/postgresql" ]
    [ "$(jq -r '[.services.postgres.volumes[] | select(.type == "bind") | "\(.source) \(.target) \(.read_only // false)"] | join(",")' <<<"$cfg")" = \
      "/opt/vps-apps-data/postgresql/hba /etc/vps-apps/hba true,/opt/vps-apps-data/postgresql/tls /etc/vps-apps/tls true,/etc/ssl/certs/ca-certificates.crt /etc/vps-apps/ca.crt true,/opt/vps-apps-data/postgresql/superuser-password /etc/vps-apps/superuser-password true" ]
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
  # A plan sold as 2 GB reports a little less than 2 GiB.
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
  # The password check the page logs in through.
  [ -f "$(p /etc/systemd/system/vps-apps-auth.socket)" ]
}

@test "VA_SITE_ADDRS has the host, then the valid extra domains; invalid ones are dropped" {
  mkdir -p "$(p /etc/vps-apps)"
  printf 'db.example.org\nnot a domain\n$(id).example.net\npg.example.com\n' >"$(p /etc/vps-apps/domains)"
  app_prepare
  grep -qxF 'VA_SITE_ADDRS="pg.example.com db.example.org"' "$DATA/.env"
}
