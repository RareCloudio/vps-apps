#!/usr/bin/env bats
load test_helper

setup() {
  ROOT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  APP_DIR="$ROOT_DIR/apps/qdrant"
  # shellcheck source=../lib/common.sh
  . "$ROOT_DIR/lib/common.sh"
  # shellcheck source=../lib/compose.sh
  . "$ROOT_DIR/lib/compose.sh"
  # shellcheck source=../lib/images.sh
  . "$ROOT_DIR/lib/images.sh"
  # shellcheck source=../lib/steps.sh
  . "$ROOT_DIR/lib/steps.sh"
  # shellcheck source=../base/60-proxy.sh
  . "$ROOT_DIR/base/60-proxy.sh"
  # shellcheck source=../apps/qdrant/app.sh
  . "$APP_DIR/app.sh"
  VA_HOST=q.example.com
  export VA_HOST
  DATA="$(p /opt/vps-apps-data/qdrant)"
  CONF="$DATA/config/vps-apps.yaml"
  CRED="$(p /root/vps-apps-credentials.txt)"
  INSTALL_LOG="$(p /var/log/vps-apps-install.log)"
  PWF="$BATS_TEST_TMPDIR/password"
  KEY32='Kq7!x#Secret-Key_for:Qdrant=2026'
  printf '%s' "$KEY32" >"$PWF"
  export VA_QDRANT_WAIT=2 VA_QDRANT_INTERVAL=0
  # The registry serves every tag the stub is asked for, except those that contain this text: by
  # default v1.20 is the newest Qdrant release line.
  printf '%s' 'qdrant:v1.21' >"$STUB_TMP/inspect_fail_match"
  # The fake Qdrant's state, in Q: loaded_key (the key the running container read from the config
  # file at its last start, empty without one), not_ready (the number of /healthz calls that fail
  # first), events (every call). Failure injection through files in Q.
  Q="$BATS_TEST_TMPDIR/qdrant"
  mkdir -p "$Q"
  : >"$Q/events"
  : >"$Q/loaded_key"
  CURL_ARGV="$BATS_TEST_TMPDIR/curl_argv"
  : >"$CURL_ARGV"
  fake_qdrant
}

QDRANT_REPO=qdrant/qdrant

# digest_of <ref>: the digest the docker stub answers for a tag.
digest_of() {
  printf '%s' "$1" | sha256sum | cut -d' ' -f1
}

# yaml_key <file>: the api_key a YAML reader gets from the config file: the single-quoted scalar of
# the "  api_key: " line, with '' read as one quote.
yaml_key() {
  local k
  k="$(sed -n "s/^  api_key: '\(.*\)'\$/\1/p" "$1" 2>/dev/null)"
  printf '%s' "${k//\'\'/\'}"
}

# fake_qdrant: docker and curl as functions that behave like the stack does (per the sources of
# Qdrant 1.20.2: src/settings.rs, src/actix/mod.rs and src/actix/auth.rs):
#   - "docker compose ... up -d ...": the container (re)starts and reads the config file, so the key
#     it holds becomes the one in force (unless Q/ignore_reload); then the call goes to the stub.
#   - curl GET 127.0.0.1:6333/healthz: "healthz check passed", no key needed.
#   - curl GET 127.0.0.1:6333/collections: with no key in force, or with Q/open, 200 for anyone; with
#     a key, 200 only with the header "api-key: <key>" (read from the -H @file), else 401.
#   - curl GET https://<host>/ with --resolve: the running version (Q/version, default 1.20.2), and
#     GET https://<host>/readyz: ready unless Q/not_readyz; with Q/down neither answers.
#   - curl GET https://<host>/healthz with --resolve: the HTTPS ready check, and GET
#     https://<host>/collections like the loopback one (HTTPS_COLLECTIONS_CODE overrides its status).
fake_qdrant() {
  docker() {
    if [ "${1:-}" = compose ] && [[ " $* " == *" up "* ]] && [ ! -e "$Q/ignore_reload" ]; then
      yaml_key "$CONF" >"$Q/loaded_key"
    fi
    command docker "$@"
  }
  curl() {
    local a out="" url="" hdr="" code=200 prev="" body
    for a in "$@"; do
      printf '%s\n' "$a" >>"$CURL_ARGV"
      case "$prev" in
        -o) out="$a" ;;
        -H) [[ "$a" != @* ]] || hdr="$(cat "${a#@}")" ;;
      esac
      case "$a" in http://* | https://*) url="$a" ;; esac
      prev="$a"
    done
    printf 'GET %s key=%s\n' "$url" "$([ -n "$hdr" ] && echo yes || echo no)" >>"$Q/events"
    case "$url" in
      http://127.0.0.1:6333/healthz)
        local n
        n="$(cat "$Q/not_ready" 2>/dev/null || echo 0)"
        if [ "$n" -gt 0 ]; then
          echo $((n - 1)) >"$Q/not_ready"
          return 7
        fi
        body='healthz check passed'
        ;;
      http://127.0.0.1:6333/collections | https://q.example.com/collections)
        if [ -n "${HTTPS_COLLECTIONS_CODE:-}" ] && [[ "$url" == https://* ]]; then
          code="$HTTPS_COLLECTIONS_CODE" body=''
        elif [ ! -s "$Q/loaded_key" ] || [ -e "$Q/open" ] || [ "$hdr" = "api-key: $(cat "$Q/loaded_key")" ]; then
          body='{"result":{"collections":[]},"status":"ok","time":0.000001}'
        else
          code=401 body='Must provide an API key or an Authorization bearer token'
        fi
        ;;
      https://q.example.com/healthz)
        body="${HEALTH_BODY-healthz check passed}"
        printf '%s' "$body"
        return "${HEALTH_RC:-0}"
        ;;
      https://q.example.com/readyz)
        # curl -f on a 503: exit 22.
        [ ! -e "$Q/down" ] && [ ! -e "$Q/not_readyz" ] || return 22
        body='all shards are ready'
        ;;
      https://q.example.com/)
        [ ! -e "$Q/down" ] || return 7
        body="{\"title\":\"qdrant - vector search engine\",\"version\":\"$(cat "$Q/version" 2>/dev/null || echo 1.20.2)\",\"commit\":\"0\"}"
        ;;
      *) code=404 body='' ;;
    esac
    if [ -n "$out" ]; then printf '%s' "$body" >"$out"; else printf '%s' "$body"; fi
    if [[ " $* " == *" -w %{http_code} "* ]]; then printf '%s' "$code"; fi
    return 0
  }
}

# The real docker, when the machine has one (the stub is first on PATH): merged config checks.
real_docker() {
  local d
  while IFS= read -r d; do
    [ "$d" = "$BATS_TEST_DIRNAME/stubs" ] && continue
    [ -x "$d/docker" ] && { echo "$d/docker"; return 0; }
  done < <(tr ':' '\n' <<<"$PATH")
  return 1
}

# Docker Desktop reached from WSL is a Windows binary and wants Windows paths; elsewhere a no-op.
native_path() {
  if command -v wslpath >/dev/null; then wslpath -w "$1"; else echo "$1"; fi
}

merged_config() {
  local docker f
  local -a args=()
  docker="$(real_docker)" || skip "no real docker on this machine"
  for f in "$@"; do args+=(-f "$(native_path "$APP_DIR/$f")"); done
  "$docker" compose "${args[@]}" --env-file "$(native_path "$DATA/.env")" config --format json
}

@test "the .env is mode 600, carries the pinned image and its ref, and a second run keeps it byte-identical" {
  app_prepare
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  grep -qxF "QDRANT_IMAGE=$QDRANT_REPO@sha256:$(digest_of "$QDRANT_REPO:v1.20")" "$DATA/.env"
  grep -qxF "QDRANT_IMAGE_REF=$QDRANT_REPO:v1.20" "$DATA/.env"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/first"
  : >"$STUB_TMP/docker.log"
  app_prepare
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/first"
  # A re-run resolves nothing: the pinned digest stays the one installed.
  refute_grep -q imagetools "$STUB_TMP/docker.log"
}

@test "Qdrant is the official image on a release line tag, never latest, dev, a GPU build or v1 alone" {
  app_prepare
  [ "$VA_QDRANT_IMAGE_REF" = "$QDRANT_REPO:v1.20" ]
  grep -qxF "buildx imagetools inspect $QDRANT_REPO:v1.20 --format {{json .Manifest}}" "$STUB_TMP/docker.log"
  grep -qF 'image: ${QDRANT_IMAGE:-qdrant/qdrant:v1.20}' "$APP_DIR/compose.yml"
  refute_grep -qE 'qdrant:(latest|dev|master|v1)\b[^.]|-gpu|qdrant:v1$' "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl" "$APP_DIR/app.sh"
}

@test "at install Qdrant takes the newest v1.x release line the registry has, and never another major" {
  printf '%s' 'qdrant:v1.23' >"$STUB_TMP/inspect_fail_match"
  app_prepare
  grep -qxF "QDRANT_IMAGE_REF=$QDRANT_REPO:v1.22" "$DATA/.env"
  grep -qxF "QDRANT_IMAGE=$QDRANT_REPO@sha256:$(digest_of "$QDRANT_REPO:v1.22")" "$DATA/.env"
  refute_grep -qE "$QDRANT_REPO:v2" "$STUB_TMP/docker.log"
}

@test "the newer release line lookup at install is bounded when the registry answers every tag" {
  printf '%s' 'nothing-matches-this' >"$STUB_TMP/inspect_fail_match"
  VA_QDRANT_MINOR_PROBES=3 app_prepare
  grep -qxF "QDRANT_IMAGE_REF=$QDRANT_REPO:v1.23" "$DATA/.env"
  [ "$(grep -c "imagetools inspect $QDRANT_REPO:" "$STUB_TMP/docker.log")" -eq 4 ]
}

@test "an image that cannot be resolved fails app_prepare and leaves no .env" {
  : >"$STUB_TMP/inspect_fail"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/.env" ]
}

@test "the config directory is root only, and before the admin step its file holds no API key" {
  app_prepare
  [ "$(stat -c %a "$DATA/config")" = 700 ]
  [ "$(stat -c %a "$CONF")" = 600 ]
  refute_grep -q 'api_key' "$CONF"
  refute_grep -q 'jwt_rbac' "$CONF"
  grep -qx 'log_level: INFO' "$CONF"
}

@test "a re-run of app_prepare keeps a config file that holds the key, byte for byte" {
  app_prepare
  app_create_admin "$PWF"
  cp "$CONF" "$BATS_TEST_TMPDIR/conf1"
  app_prepare
  cmp "$CONF" "$BATS_TEST_TMPDIR/conf1"
  [ "$(stat -c %a "$CONF")" = 600 ]
}

@test "VA_SITE_ADDRS has the host, then the valid extra domains; invalid ones are dropped" {
  mkdir -p "$(p /etc/vps-apps)"
  printf 'vectors.example.org\nnot a domain\n$(id).example.net\nq.example.com\n' >"$(p /etc/vps-apps/domains)"
  app_prepare
  grep -qxF 'VA_SITE_ADDRS="q.example.com vectors.example.org"' "$DATA/.env"
}

@test "the template substitution is literal for a value with an ampersand and a backslash" {
  resolve_image_digest() { printf '%s\n' 'x/y&z\w@sha256:abc'; }
  qdrant_probe_digest() { return 1; }
  app_prepare
  grep -qxF 'QDRANT_IMAGE=x/y&z\w@sha256:abc' "$DATA/.env"
}

@test "the compose files are the base and setup ones, then the base and expose ones once the marker exists" {
  app_prepare
  run app_compose_files
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[0]}" = "$APP_DIR/compose.yml" ]
  [ "${lines[1]}" = "$APP_DIR/compose.setup.yml" ]
  : >"$DATA/exposed"
  run app_compose_files
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[1]}" = "$APP_DIR/compose.expose.yml" ]
}

@test "Qdrant loads the config file read-only with --config-path, keeps its data in volumes and sends no telemetry" {
  local f="$APP_DIR/compose.yml"
  grep -qF 'command: ["./entrypoint.sh", "--config-path", "/qdrant/config/vps-apps/vps-apps.yaml"]' "$f"
  grep -qF -- '- /opt/vps-apps-data/qdrant/config:/qdrant/config/vps-apps:ro' "$f"
  grep -qF -- '- qdrant_storage:/qdrant/storage' "$f"
  grep -qF -- '- qdrant_snapshots:/qdrant/snapshots' "$f"
  grep -qE '^\s+QDRANT__TELEMETRY_DISABLED: "true"$' "$f"
  app_prepare
  cfg="$(merged_config compose.yml compose.setup.yml)"
  [ "$(jq -r '.services.qdrant.environment.QDRANT__TELEMETRY_DISABLED' <<<"$cfg")" = true ]
  [ "$(jq -r '.services.qdrant.command | join(" ")' <<<"$cfg")" = "./entrypoint.sh --config-path /qdrant/config/vps-apps/vps-apps.yaml" ]
  [ "$(jq -r '[.services.qdrant.volumes[] | select(.target == "/qdrant/config/vps-apps")][0].read_only' <<<"$cfg")" = true ]
}

@test "no compose or env file carries the API key, and nothing turns the key off" {
  refute_grep -qiE 'API_KEY|api-key|jwt|password' "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl"
  app_prepare
  refute_grep -qi 'key' "$DATA/.env"
}

@test "the setup override publishes the REST port on loopback only, gRPC nowhere, and nothing joins the proxy network" {
  grep -qF '"127.0.0.1:6333:6333"' "$APP_DIR/compose.setup.yml"
  refute_grep -q '6334' "$APP_DIR"/compose*.yml
  refute_grep -qi 'caddy' "$APP_DIR/compose.setup.yml" "$APP_DIR/compose.yml"
  refute_grep -qE '^\s+- web$|external: true' "$APP_DIR/compose.setup.yml" "$APP_DIR/compose.yml"
  refute_grep -qE '^\s+ports:' "$APP_DIR/compose.yml" "$APP_DIR/compose.expose.yml"
  app_prepare
  cfg="$(merged_config compose.yml compose.setup.yml)"
  [ "$(jq -r '.services.qdrant.ports | length' <<<"$cfg")" = 1 ]
  [ "$(jq -r '.services.qdrant.ports[0] | "\(.host_ip):\(.published):\(.target)"' <<<"$cfg")" = "127.0.0.1:6333:6333" ]
  [ "$(jq -r '.services.qdrant.labels // {} | length' <<<"$cfg")" = 0 ]
  [ "$(jq -r '.services.qdrant.networks | keys | join(",")' <<<"$cfg")" = default ]
}

@test "the expose override joins web, labels exactly the names for the REST port and publishes no port" {
  grep -qF 'caddy: ${VA_SITE_ADDRS:?VA_SITE_ADDRS is not set}' "$APP_DIR/compose.expose.yml"
  grep -qF 'caddy.reverse_proxy: "{{upstreams 6333}}"' "$APP_DIR/compose.expose.yml"
  refute_grep -qE 'https?://|:443' "$APP_DIR/compose.expose.yml"
  mkdir -p "$(p /etc/vps-apps)"
  printf 'vectors.example.org\n' >"$(p /etc/vps-apps/domains)"
  app_prepare
  cfg="$(merged_config compose.yml compose.expose.yml)"
  [ "$(jq -r '.services.qdrant.networks | keys | join(",")' <<<"$cfg")" = "default,web" ]
  [ "$(jq -r '.services.qdrant.labels.caddy' <<<"$cfg")" = "q.example.com vectors.example.org" ]
  [ "$(jq -r '.services.qdrant.labels["caddy.reverse_proxy"]' <<<"$cfg")" = "{{upstreams 6333}}" ]
  [ "$(jq -r '.services.qdrant.ports // [] | length' <<<"$cfg")" = 0 ]
}

@test "app_up_setup starts the stack with the setup file and exposes nothing" {
  app_prepare
  app_up_setup
  grep -qxF "compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.setup.yml --env-file $DATA/.env up -d" "$STUB_TMP/docker.log"
  [ ! -e "$DATA/exposed" ]
  [ ! -e "$(p /var/lib/vps-apps/site-mode)" ]
}

@test "the key is generated on the server, kept in the credentials file and the root-only config with JWT RBAC on, loaded by a restart and proven" {
  app_prepare
  app_up_setup
  : >"$STUB_TMP/docker.log"
  app_create_admin "$PWF"
  [ "$(stat -c %a "$CONF")" = 600 ]
  key="$(yaml_key "$CONF")"
  [[ "$key" =~ ^[0-9a-f]{64}$ ]]
  grep -qx '  jwt_rbac: true' "$CONF"
  grep -qx 'service:' "$CONF"
  [ "$(stat -c %a "$CRED")" = 600 ]
  grep -qxF "API key: $key" "$CRED"
  grep -qxF 'Dashboard: https://q.example.com/dashboard' "$CRED"
  grep -qxF "compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.setup.yml --env-file $DATA/.env up -d --force-recreate qdrant" "$STUB_TMP/docker.log"
  # Proven on loopback after the restart: refused without the key, answered with it.
  grep -qxF 'GET http://127.0.0.1:6333/collections key=no' "$Q/events"
  grep -qxF 'GET http://127.0.0.1:6333/collections key=yes' "$Q/events"
  # The key reached curl in a header file only, never in an argument, the .env or the log.
  refute_grep -qF "$key" "$CURL_ARGV" "$DATA/.env" "$STUB_TMP/docker.log"
  [ ! -e "$INSTALL_LOG" ] || refute_grep -qF "$key" "$INSTALL_LOG"
  [ "$(find "$DATA" -name '.admin.*' | wc -l)" -eq 0 ]
}

@test "the password file's content is never the key and lands nowhere: not in the config, the credentials file or a log" {
  app_prepare
  for pw in "$KEY32" "$(printf 'k%.0s' $(seq 64))" "$(openssl rand -hex 32)" short 'has a space in it and is long enough'; do
    rm -f "$CRED"
    printf '%s' "$pw" >"$PWF"
    app_create_admin "$PWF"
    key="$(yaml_key "$CONF")"
    [[ "$key" =~ ^[0-9a-f]{64}$ ]]
    [ "$key" != "$pw" ]
    grep -qxF "API key: $key" "$CRED"
    refute_grep -qF "$pw" "$CONF" "$CRED" "$DATA/.env" "$CURL_ARGV" "$STUB_TMP/docker.log"
    [ ! -e "$INSTALL_LOG" ] || refute_grep -qF "$pw" "$INSTALL_LOG"
  done
}

@test "app_create_admin takes the password file argument but never reads it" {
  app_prepare
  app_create_admin "$BATS_TEST_TMPDIR/no-such-file"
  [[ "$(yaml_key "$CONF")" =~ ^[0-9a-f]{64}$ ]]
  refute_grep -q 'qdrant_key_ok' "$APP_DIR/app.sh"
}

@test "each install generates its own key" {
  app_prepare
  app_create_admin "$PWF"
  first="$(yaml_key "$CONF")"
  rm -f "$CRED"
  app_create_admin "$PWF"
  [[ "$(yaml_key "$CONF")" =~ ^[0-9a-f]{64}$ ]]
  [ "$(yaml_key "$CONF")" != "$first" ]
}

@test "a retry uses the key already in the credentials file, whatever the password file holds" {
  app_prepare
  printf '%s' short >"$PWF"
  app_create_admin "$PWF"
  cp "$CRED" "$BATS_TEST_TMPDIR/cred1"
  first="$(yaml_key "$CONF")"
  printf '%s' "$KEY32" >"$PWF"
  app_create_admin "$PWF"
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred1"
  [ "$(yaml_key "$CONF")" = "$first" ]
}

@test "a credentials file whose key is not a generated one is replaced by a new generated key" {
  app_prepare
  mkdir -p "$(dirname "$CRED")"
  printf 'API key: %s\n' "it's not 'hex'" >"$CRED"
  app_create_admin "$PWF"
  key="$(yaml_key "$CONF")"
  [[ "$key" =~ ^[0-9a-f]{64}$ ]]
  grep -qxF "API key: $key" "$CRED"
  [ "$(grep -c '^API key: ' "$CRED")" -eq 1 ]
}

@test "a retry after success writes the same key and passes" {
  app_prepare
  app_create_admin "$PWF"
  cp "$CONF" "$BATS_TEST_TMPDIR/conf1"
  app_create_admin "$PWF"
  cmp "$CONF" "$BATS_TEST_TMPDIR/conf1"
}

@test "the step fails when Qdrant does not take the key, or answers without one" {
  app_prepare
  : >"$Q/ignore_reload"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  rm "$Q/ignore_reload"
  : >"$Q/open"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  grep -qF 'qdrant: a request without the API key is not refused' "$INSTALL_LOG"
  refute_grep -qF "$KEY32" "$INSTALL_LOG"
}

@test "app_create_admin fails, bounded, when Qdrant never answers after the restart" {
  app_prepare
  echo 999 >"$Q/not_ready"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  grep -qF 'qdrant: not ready on 127.0.0.1:6333' "$INSTALL_LOG"
}

@test "app_expose brings the setup stack up, proves the key is required on loopback, then exposes" {
  app_prepare
  app_create_admin "$PWF"
  : >"$DATA/exposed"
  : >"$STUB_TMP/docker.log"
  : >"$Q/events"
  app_expose
  [ -f "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = app ]
  setup_line="$(grep -n "compose.setup.yml --env-file $DATA/.env up -d" "$STUB_TMP/docker.log" | head -n1 | cut -d: -f1)"
  expose_line="$(grep -n "compose.expose.yml --env-file $DATA/.env up -d" "$STUB_TMP/docker.log" | head -n1 | cut -d: -f1)"
  [ -n "$setup_line" ] && [ -n "$expose_line" ] && [ "$setup_line" -lt "$expose_line" ]
  grep -qxF 'GET http://127.0.0.1:6333/collections key=no' "$Q/events"
  grep -qxF 'GET http://127.0.0.1:6333/collections key=yes' "$Q/events"
  refute_grep -qF "$KEY32" "$CURL_ARGV" "$STUB_TMP/docker.log"
  [ "$(find "$DATA" -name '.expose.*' | wc -l)" -eq 0 ]
}

@test "app_expose refuses while the config holds no key, and changes nothing" {
  app_prepare
  : >"$STUB_TMP/docker.log"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  [ ! -e "$(p /var/lib/vps-apps/site-mode)" ]
  refute_grep -q compose.expose.yml "$STUB_TMP/docker.log"
}

@test "app_expose refuses when Qdrant answers without the key, or refuses the key" {
  app_prepare
  app_create_admin "$PWF"
  : >"$Q/open"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  rm "$Q/open"
  printf '%s' 'another-key-that-qdrant-runs-with-000' >"$Q/loaded_key"
  : >"$Q/ignore_reload"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
}

@test "app_expose fails without exposing when Qdrant never answers" {
  app_prepare
  app_create_admin "$PWF"
  echo 999 >"$Q/not_ready"
  : >"$STUB_TMP/docker.log"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  refute_grep -q compose.expose.yml "$STUB_TMP/docker.log"
}

@test "a failed start in app_expose takes the stack down, drops the marker and shows the failed page" {
  app_prepare
  app_create_admin "$PWF"
  docker() {
    printf '%s\n' "$*" >>"$STUB_TMP/docker_calls"
    [[ "$*" != *compose.expose.yml*" up"* ]]
  }
  run app_expose
  [ "$status" -ne 0 ]
  grep -q ' down' "$STUB_TMP/docker_calls"
  [ ! -e "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = failed ]
}

@test "a failed expose followed by a retry recovers, and the retry still refuses while the key is not required" {
  app_prepare
  app_create_admin "$PWF"
  real_fake="$(declare -f docker)"
  eval "${real_fake/docker ()/qdrant_fake_docker ()}"
  docker() {
    if [[ "$*" == *compose.expose.yml*" up"* ]] && [ ! -e "$BATS_TEST_TMPDIR/expose_failed_once" ]; then
      : >"$BATS_TEST_TMPDIR/expose_failed_once"
      return 1
    fi
    qdrant_fake_docker "$@"
  }
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = failed ]
  : >"$Q/open"
  : >"$STUB_TMP/docker.log"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  grep -q "compose.setup.yml --env-file $DATA/.env up -d" "$STUB_TMP/docker.log"
  rm "$Q/open"
  run app_expose
  [ "$status" -eq 0 ]
  [ -f "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = app ]
}

@test "app_ready_check needs Qdrant's health page over HTTPS on the server's own name" {
  printf '%s' "$KEY32" >"$Q/loaded_key"
  app_ready_check
  grep -qxF 'q.example.com:443:127.0.0.1' "$CURL_ARGV"
  grep -qxF 'https://q.example.com/healthz' "$CURL_ARGV"
  for body in 'Your Docker server is ready' ''; do
    HEALTH_BODY="$body" run app_ready_check
    [ "$status" -ne 0 ]
  done
  HEALTH_RC=60 run app_ready_check
  [ "$status" -ne 0 ]
}

@test "app_ready_check also needs the collection list refused without a key over HTTPS, so Qdrant without its settings is never ready" {
  # No key in force: Qdrant started without its settings file answers the list to anyone.
  run app_ready_check
  [ "$status" -ne 0 ]
  grep -qxF 'GET https://q.example.com/collections key=no' "$Q/events"
  printf '%s' "$KEY32" >"$Q/loaded_key"
  : >"$Q/open"
  run app_ready_check
  [ "$status" -ne 0 ]
  rm "$Q/open"
  app_ready_check
  HTTPS_COLLECTIONS_CODE=403 app_ready_check
  for code in 200 404 500 000; do
    HTTPS_COLLECTIONS_CODE="$code" run app_ready_check
    [ "$status" -ne 0 ]
  done
  # The check sends no key, and never the one in force.
  refute_grep -qF "$KEY32" "$CURL_ARGV"
  refute_grep -q 'GET https://q.example.com/collections key=yes' "$Q/events"
}

@test "app_domain_added serves every name, keeps every other line of the .env and recreates the app" {
  app_prepare
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/before"
  mkdir -p "$(p /etc/vps-apps)"
  printf 'vectors.example.org\n' >"$(p /etc/vps-apps/domains)"
  : >"$DATA/exposed"
  : >"$STUB_TMP/docker.log"
  app_domain_added vectors.example.org
  grep -qxF 'VA_SITE_ADDRS="q.example.com vectors.example.org"' "$DATA/.env"
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  diff <(grep -v '^VA_SITE_ADDRS=' "$BATS_TEST_TMPDIR/before") <(grep -v '^VA_SITE_ADDRS=' "$DATA/.env")
  grep -qxF "compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.expose.yml --env-file $DATA/.env up -d" "$STUB_TMP/docker.log"
}

@test "Qdrant defines no app_domain_check, so rc domain add accepts extra domains" {
  run declare -F app_domain_check
  [ "$status" -ne 0 ]
}

@test "rc update first takes the newest patch of the release line the server runs, and stops there" {
  app_prepare
  sed -i "s#^QDRANT_IMAGE=.*#QDRANT_IMAGE=$QDRANT_REPO@sha256:$(digest_of older-patch)#" "$DATA/.env"
  printf '%s' 'nothing-matches-this' >"$STUB_TMP/inspect_fail_match"
  : >"$STUB_TMP/docker.log"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qxF "QDRANT_IMAGE_REF=$QDRANT_REPO:v1.20" "$BATS_TEST_TMPDIR/out"
  grep -qxF "QDRANT_IMAGE=$QDRANT_REPO@sha256:$(digest_of "$QDRANT_REPO:v1.20")" "$BATS_TEST_TMPDIR/out"
  [[ "$output" == *"Qdrant moves to the newest v1.20 release"* ]]
  refute_grep -q "$QDRANT_REPO:v1.21" "$STUB_TMP/docker.log"
}

@test "rc update moves Qdrant one release line at a time, never skipping one and never to another major" {
  app_prepare
  printf '%s' 'nothing-matches-this' >"$STUB_TMP/inspect_fail_match"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  out="$BATS_TEST_TMPDIR/out"
  grep -qxF "QDRANT_IMAGE_REF=$QDRANT_REPO:v1.21" "$out"
  grep -qxF "QDRANT_IMAGE=$QDRANT_REPO@sha256:$(digest_of "$QDRANT_REPO:v1.21")" "$out"
  [[ "$output" == *"Qdrant moves to the v1.21 release line"* ]]
  [[ "$output" == *"wait until Qdrant answers"*"then run rc update again"* ]]
  # The running version was read from Qdrant itself, over HTTPS on its own name, and it was ready.
  grep -qxF 'GET https://q.example.com/ key=no' "$Q/events"
  grep -qxF 'GET https://q.example.com/readyz key=no' "$Q/events"
  grep -qxF 'q.example.com:443:127.0.0.1' "$CURL_ARGV"
  refute_grep -qE "$QDRANT_REPO:(v1.22|v2)" "$STUB_TMP/docker.log"
  # The .env itself is not written, and every other line is kept.
  grep -qxF "QDRANT_IMAGE_REF=$QDRANT_REPO:v1.20" "$DATA/.env"
  diff <(grep -v '_IMAGE' "$DATA/.env") <(grep -v '_IMAGE' "$out")
}

@test "rc update steps one line per run: the next run moves on only once Qdrant runs the line the .env names" {
  app_prepare
  printf '%s' 'qdrant:v1.23' >"$STUB_TMP/inspect_fail_match"
  out="$BATS_TEST_TMPDIR/out"
  run app_update_env "$DATA/.env" "$out"
  [ "$status" -eq 0 ]
  grep -qxF "QDRANT_IMAGE_REF=$QDRANT_REPO:v1.21" "$out"
  cp "$out" "$DATA/.env"
  # The pull and restart worked: Qdrant now runs 1.21.
  printf '%s' 1.21.0 >"$Q/version"
  run app_update_env "$DATA/.env" "$out"
  [ "$status" -eq 0 ]
  grep -qxF "QDRANT_IMAGE_REF=$QDRANT_REPO:v1.22" "$out"
  grep -qxF "QDRANT_IMAGE=$QDRANT_REPO@sha256:$(digest_of "$QDRANT_REPO:v1.22")" "$out"
  [[ "$output" == *"Qdrant moves to the v1.22 release line"* ]]
}

@test "rc update never skips a line when the pull failed after the .env moved: it applies the .env line again" {
  app_prepare
  printf '%s' 'nothing-matches-this' >"$STUB_TMP/inspect_fail_match"
  # An earlier rc update wrote the .env for v1.21, then its pull failed: Qdrant still runs 1.20.
  sed -i -e "s#^QDRANT_IMAGE_REF=.*#QDRANT_IMAGE_REF=$QDRANT_REPO:v1.21#" \
    -e "s#^QDRANT_IMAGE=.*#QDRANT_IMAGE=$QDRANT_REPO@sha256:$(digest_of "$QDRANT_REPO:v1.21")#" "$DATA/.env"
  printf '%s' 1.20.2 >"$Q/version"
  : >"$STUB_TMP/docker.log"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qxF "QDRANT_IMAGE_REF=$QDRANT_REPO:v1.21" "$BATS_TEST_TMPDIR/out"
  grep -qxF "QDRANT_IMAGE=$QDRANT_REPO@sha256:$(digest_of "$QDRANT_REPO:v1.21")" "$BATS_TEST_TMPDIR/out"
  [[ "$output" == *"Qdrant runs 1.20.2"*"applies the v1.21 release line again"* ]]
  [[ "$output" == *"wait until Qdrant answers"* ]]
  refute_grep -q "$QDRANT_REPO:v1.22" "$STUB_TMP/docker.log"
}

@test "rc update does not step while Qdrant is not ready or does not answer, and says to wait" {
  app_prepare
  printf '%s' 'nothing-matches-this' >"$STUB_TMP/inspect_fail_match"
  for state in not_readyz down; do
    rm -f "$Q/not_readyz" "$Q/down"
    : >"$Q/$state"
    : >"$STUB_TMP/docker.log"
    run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    grep -qxF "QDRANT_IMAGE_REF=$QDRANT_REPO:v1.20" "$BATS_TEST_TMPDIR/out"
    grep -qxF "QDRANT_IMAGE=$QDRANT_REPO@sha256:$(digest_of "$QDRANT_REPO:v1.20")" "$BATS_TEST_TMPDIR/out"
    [[ "$output" == *"Qdrant does not answer as ready"*"stays on the v1.20 release line"* ]]
    [[ "$output" == *"wait until Qdrant answers"* ]]
    refute_grep -q "$QDRANT_REPO:v1.21" "$STUB_TMP/docker.log"
  done
}

@test "rc update fails, so nothing is pulled or restarted, when Qdrant runs a newer line than the .env names" {
  app_prepare
  printf '%s' 'nothing-matches-this' >"$STUB_TMP/inspect_fail_match"
  for v in 1.22.1 2.0.0; do
    printf '%s' "$v" >"$Q/version"
    run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Qdrant runs $v, newer than the v1.20 release line"*"never moved back"* ]]
  done
}

@test "rc update stays on the release line when it is the newest, and says nothing" {
  app_prepare
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  grep -qxF "QDRANT_IMAGE_REF=$QDRANT_REPO:v1.20" "$BATS_TEST_TMPDIR/out"
}

@test "rc update leaves a tag set by hand as it resolved it, and fails when the image cannot be resolved" {
  app_prepare
  sed -i "s#^QDRANT_IMAGE_REF=.*#QDRANT_IMAGE_REF=$QDRANT_REPO:v1.20.2#" "$DATA/.env"
  printf '%s' 'nothing-matches-this' >"$STUB_TMP/inspect_fail_match"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qxF "QDRANT_IMAGE_REF=$QDRANT_REPO:v1.20.2" "$BATS_TEST_TMPDIR/out"
  : >"$STUB_TMP/inspect_fail"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out2"
  [ "$status" -ne 0 ]
}
