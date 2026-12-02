#!/usr/bin/env bats
# The postgresql app: PostgreSQL with pgvector, TLS only on port 5432, and the server page beside it
# (apps/postgresql/page.py, on the shared login of apps/_page-common).
load test_helper

setup() {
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
  ME_UID="$(id -u)"
  ME_GID="$(id -g)"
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
    -e "s|@PAGE_UID@|$ME_UID|" -e "s|@PAGE_GID@|$ME_GID|" \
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

@test "the .env template carries the image pairs, the page's user, the site names and the memory settings, and nothing else" {
  run sed -n 's/=.*//p' "$APP_DIR/env.tmpl"
  [ "$output" = "$(printf '%s\n' POSTGRES_IMAGE POSTGRES_IMAGE_REF PAGE_IMAGE PAGE_IMAGE_REF PAGE_UID PAGE_GID \
    VA_SITE_ADDRS PG_SHARED_BUFFERS PG_EFFECTIVE_CACHE_SIZE)" ]
  grep -qxF 'VA_SITE_ADDRS="@VA_SITE_ADDRS@"' "$APP_DIR/env.tmpl"
  grep -qxF 'POSTGRES_IMAGE=@POSTGRES_IMAGE@' "$APP_DIR/env.tmpl"
  grep -qxF 'POSTGRES_IMAGE_REF=@POSTGRES_IMAGE_REF@' "$APP_DIR/env.tmpl"
}

@test "before exposure PostgreSQL publishes nothing and runs with ssl off" {
  need_real_docker
  refute_grep -qi 'caddy' "$APP_DIR/compose.yml" "$APP_DIR/compose.setup.yml"
  refute_grep -qE '^\s+- web$|external: true' "$APP_DIR/compose.yml" "$APP_DIR/compose.setup.yml"
  refute_grep -qE '^\s+ports:' "$APP_DIR/compose.yml" "$APP_DIR/compose.setup.yml"
  config_env
  cfg="$(merged_config compose.yml compose.setup.yml)"
  [ "$(jq -r '[.services[] | .ports // [] | length] | add' <<<"$cfg")" = 0 ]
  setting "$cfg" ssl=off
  [ "$(setting_named "$cfg" ssl)" = 1 ]
  [ "$(setting_named "$cfg" ssl_cert_file)" = 0 ]
  [ "$(setting_named "$cfg" ssl_key_file)" = 0 ]
  # It listens on no TCP address at all, only on its socket inside the container.
  setting "$cfg" listen_addresses=
  setting "$cfg" hba_file=/etc/vps-apps/pg_hba.conf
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

@test "after exposure PostgreSQL publishes 5432 on every address with ssl on" {
  need_real_docker
  refute_grep -qi 'caddy' <(sed -n '/^  postgres:/,/^  page:/p' "$APP_DIR/compose.expose.yml")
  config_env
  cfg="$(merged_config compose.yml compose.expose.yml)"
  [ "$(jq -r '.services.postgres.ports | length' <<<"$cfg")" = 1 ]
  [ "$(jq -r '.services.postgres.ports[0] | "\(.host_ip // ""):\(.published):\(.target):\(.protocol)"' <<<"$cfg")" = ":5432:5432:tcp" ]
  grep -qF -- '- "5432:5432"' "$APP_DIR/compose.expose.yml"
  setting "$cfg" ssl=on
  [ "$(setting_named "$cfg" ssl)" = 1 ]
  setting "$cfg" ssl_cert_file=/etc/vps-apps/tls/server.crt
  setting "$cfg" ssl_key_file=/etc/vps-apps/tls/server.key
  setting "$cfg" ssl_min_protocol_version=TLSv1.2
  setting "$cfg" listen_addresses=*
  setting "$cfg" hba_file=/etc/vps-apps/pg_hba.conf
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

@test "PostgreSQL keeps its data in a volume and mounts the hba file, the TLS directory and the CA bundle read-only" {
  need_real_docker
  config_env
  cfg="$(merged_config compose.yml compose.expose.yml)"
  [ "$(jq -r '[.services.postgres.volumes[] | select(.type == "volume")] | map("\(.source) \(.target)") | join(",")' <<<"$cfg")" = \
    "postgres_data /var/lib/postgresql" ]
  [ "$(jq -r '[.services.postgres.volumes[] | select(.type == "bind") | "\(.source) \(.target) \(.read_only // false)"] | join(",")' <<<"$cfg")" = \
    "/opt/vps-apps-data/postgresql/hba/pg_hba.conf /etc/vps-apps/pg_hba.conf true,/opt/vps-apps-data/postgresql/tls /etc/vps-apps/tls true,/etc/ssl/certs/ca-certificates.crt /etc/vps-apps/ca.crt true,/opt/vps-apps-data/postgresql/superuser-password /etc/vps-apps/superuser-password true" ]
  # A missing host path fails the start: Docker never makes an empty directory in its place.
  [ "$(jq -r '[.services.postgres.volumes[] | select(.type == "bind") | .bind.create_host_path // false] | unique | join(",")' <<<"$cfg")" = false ]
  [ "$(jq -r '.volumes | keys | join(",")' <<<"$cfg")" = postgres_data ]
}

@test "the cluster is made with the builtin locale provider, which does not depend on glibc" {
  need_real_docker
  config_env
  cfg="$(merged_config compose.yml compose.setup.yml)"
  [ "$(jq -r '.services.postgres.environment.POSTGRES_INITDB_ARGS' <<<"$cfg")" = "--locale-provider=builtin --builtin-locale=C.UTF-8" ]
}

@test "no secret in any compose file: the superuser password comes from a read-only mounted file" {
  need_real_docker
  refute_grep -qE 'POSTGRES_PASSWORD=|POSTGRES_PASSWORD:' "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl"
  refute_grep -qiE '(password|secret|key)\s*[:=]\s*\S' <(cat "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl" | grep -v '^\s*#' |
    grep -vE '^\s+POSTGRES_PASSWORD_FILE: /etc/vps-apps/superuser-password$|ssl_key_file=')
  refute_grep -qiE 'password|secret' "$APP_DIR/env.tmpl"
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

@test "the page labels serve /_server* and redirect / to /_server/ for every request" {
  need_real_docker
  grep -qF 'caddy: ${VA_SITE_ADDRS:?VA_SITE_ADDRS is not set}' "$APP_DIR/compose.expose.yml"
  refute_grep -qE '^[^#]*(https?://|:443)' "$APP_DIR/compose.expose.yml"
  refute_grep -qiE '^[^#]*sec-fetch' "$APP_DIR/compose.expose.yml"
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
