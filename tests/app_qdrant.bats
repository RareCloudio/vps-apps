#!/usr/bin/env bats
# The qdrant app, and its server page (apps/qdrant/page.py, on the shared login of apps/_page-common).
load test_helper
load page_helper

setup() {
  root_shadow '!'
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
  F="$BATS_TEST_TMPDIR"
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
  fake_host
  fake_qdrant
  PAGE_HOST=q.example.com
}

teardown() {
  if [ -n "${PAGE_PID:-}" ]; then
    kill "$PAGE_PID" 2>/dev/null || true
    wait "$PAGE_PID" 2>/dev/null || true
  fi
  stop_auth
}

# fake_host: users and ownership as functions, since the tests do not run as root (every user gets
# the test's own uid and gid, so the files a test writes belong to "the page user"). The password
# check answers unless Q/auth_down exists.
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
      if [ "$1" = -u ]; then echo "${PAGE_UID_OVERRIDE:-$ME_UID}"; else echo "$ME_GID"; fi
      return 0
    fi
    command id "$@"
  }
  page_auth_answers() { [ ! -e "$Q/auth_down" ]; }
}

# fake_page_exec <docker args...>: what "docker compose ... exec -T page <probe>" answers: the page
# without a session sends to its login, or with Q/page_open shows its content; with Q/page_real the
# probe runs here, against the page start_qdrant_page started.
fake_page_exec() {
  local -a rest=("$@")
  printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
  if [ -e "$Q/page_real" ]; then
    while [ "${#rest[@]}" -gt 0 ] && [ "${rest[0]}" != page ]; do rest=("${rest[@]:1}"); done
    "${rest[@]:1}"
    return
  fi
  if [ -e "$Q/page_open" ]; then
    printf 'HTTP/1.1 200 x\nLocation: \n\n<form method="post" action="/_server/login"><input name="password"></form>'
  else
    printf 'HTTP/1.1 303 x\nLocation: /_server/login\n\n<form method="post" action="/_server/login"><input name="password" type="password"></form>'
  fi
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
    if [[ " $* " == *" exec -T page "* ]]; then
      fake_page_exec "$@"
      return
    fi
    if [ "${1:-}" = compose ] && [[ " $* " == *" up "* ]] && [ ! -e "$Q/ignore_reload" ]; then
      yaml_key "$CONF" >"$Q/loaded_key"
    fi
    # "compose ... ps -q qdrant" prints the container's id (nothing with Q/no_container), and
    # "inspect --format {{.Config.Image}} <id>" the image it was made from: Q/running_image, or by
    # default the QDRANT_IMAGE of the .env.
    if [ "${1:-}" = compose ] && [[ " $* " == *" ps -q qdrant "* || "$*" == *" ps -q qdrant" ]]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      [ -e "$Q/no_container" ] || echo 0123456789ab
      return 0
    fi
    if [ "$*" = 'inspect --format {{.Config.Image}} 0123456789ab' ]; then
      if [ -e "$Q/running_image" ]; then cat "$Q/running_image"; else sed -n 's/^QDRANT_IMAGE=//p' "$DATA/.env" | tail -n 1; fi
      return 0
    fi
    command docker "$@"
  }
  curl() {
    local a out="" url="" hdr="" code=200 prev="" body head="" dump="" accept="" mode=""
    for a in "$@"; do
      printf '%s\n' "$a" >>"$CURL_ARGV"
      case "$prev" in
        -o) out="$a" ;;
        -D) dump="$a" ;;
        -H)
          if [[ "$a" == @* ]]; then
            hdr="$(cat "${a#@}")"
          elif [[ "$a" == Accept:* ]]; then
            accept="$a"
          elif [[ "$a" == Sec-Fetch-Mode:* ]]; then
            mode="$a"
          fi
          ;;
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
        # A browser (Sec-Fetch-Mode: navigate) is sent to the server page by the proxy, unless
        # Q/no_redirect; an API client gets Qdrant's version. Both answers carry Vary, unless
        # Q/no_vary. Q/accept_redirect is a proxy that redirects on Accept instead (the old rule).
        local vary=$'vary: Sec-Fetch-Mode\r\n'
        [ ! -e "$Q/no_vary" ] || vary=""
        if { [ "$mode" = "Sec-Fetch-Mode: navigate" ] || { [ -e "$Q/accept_redirect" ] && [[ "$accept" == *text/html* ]]; }; } &&
          [ ! -e "$Q/no_redirect" ]; then
          head=$'HTTP/2 302 \r\nlocation: /_server/\r\n'"$vary"$'\r\n' body=''
        else
          [ ! -e "$Q/down" ] || return 7
          head=$'HTTP/2 200 \r\ncontent-type: application/json\r\n'"$vary"$'\r\n'
          body="{\"title\":\"qdrant - vector search engine\",\"version\":\"$(cat "$Q/version" 2>/dev/null || echo 1.20.2)\",\"commit\":\"0\"}"
        fi
        ;;
      https://q.example.com/_server/)
        if [ -e "$Q/page_open" ]; then
          head=$'HTTP/2 200 \r\ncontent-type: text/html\r\n\r\n' body='<h1>Qdrant</h1>'
        else
          head=$'HTTP/2 303 \r\nlocation: /_server/login\r\n\r\n' body=''
        fi
        ;;
      https://q.example.com/_server/login)
        body='<form method="post" action="/_server/login"><input id="password" name="password" type="password"></form>'
        ;;
      *) code=404 body='' ;;
    esac
    [ -n "$head" ] || head="HTTP/2 $code "$'\r\n\r\n'
    if [ "$dump" = - ]; then printf '%s' "$head"; fi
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
  grep -qxF "PAGE_IMAGE=python@sha256:$(digest_of python:3.14-alpine)" "$DATA/.env"
  grep -qxF 'PAGE_IMAGE_REF=python:3.14-alpine' "$DATA/.env"
  grep -qxF "PAGE_UID=$ME_UID" "$DATA/.env"
  grep -qxF "PAGE_GID=$ME_GID" "$DATA/.env"
  refute_grep -q '@[A-Z_]*@' "$DATA/.env"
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
  # Comments aside: they name the password check the server page asks. The key check of the exposed
  # file names the setting it looks for, in its pattern and its message, and holds no key.
  refute_grep -qiE 'API_KEY|api-key|jwt|password' <(cat "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl" | grep -v '^\s*#' |
    grep -vF -e 'case "$$line" in "  api_key: '"'"'"$$h"'"'"'") ok=yes ;; esac' \
      -e 'without its API key: $${f:-the settings file} has no api_key of 64 hex characters, the form the install writes')
  [ "$(grep -ciE 'api_key' "$APP_DIR/compose.expose.yml" | head -n 1)" -le 3 ]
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
  # The server page too: no port, no label, not on the proxy network.
  [ "$(jq -r '.services.page.ports // [] | length' <<<"$cfg")" = 0 ]
  [ "$(jq -r '.services.page.labels // {} | length' <<<"$cfg")" = 0 ]
  [ "$(jq -r '.services.page.networks | keys | join(",")' <<<"$cfg")" = default ]
}

@test "the expose override joins web, labels exactly the names for the REST port and the page, and publishes no port" {
  grep -qF 'caddy: ${VA_SITE_ADDRS:?VA_SITE_ADDRS is not set}' "$APP_DIR/compose.expose.yml"
  grep -qF 'caddy.reverse_proxy: "{{upstreams 6333}}"' "$APP_DIR/compose.expose.yml"
  refute_grep -qE '^[^#]*(https?://|:443)' "$APP_DIR/compose.expose.yml"
  mkdir -p "$(p /etc/vps-apps)"
  printf 'vectors.example.org\n' >"$(p /etc/vps-apps/domains)"
  app_prepare
  cfg="$(merged_config compose.yml compose.expose.yml)"
  [ "$(jq -r '.services.qdrant.networks | keys | join(",")' <<<"$cfg")" = "default,web" ]
  [ "$(jq -r '.services.qdrant.labels.caddy' <<<"$cfg")" = "q.example.com vectors.example.org" ]
  [ "$(jq -r '.services.qdrant.labels["caddy.reverse_proxy"]' <<<"$cfg")" = "{{upstreams 6333}}" ]
  [ "$(jq -r '.services.qdrant.ports // [] | length' <<<"$cfg")" = 0 ]
  # A browser opening / (a top-level navigation) goes to the page; an API client asking / still
  # reaches Qdrant, whatever its Accept header; the answer at / says it varies on that. The page's
  # session cookie never reaches Qdrant.
  [ "$(jq -r '.services.qdrant.labels | keys | join(" ")' <<<"$cfg")" = \
    "caddy caddy.@vps_apps_browser.header caddy.@vps_apps_browser.path caddy.@vps_apps_root.path caddy.header caddy.redir caddy.reverse_proxy caddy.reverse_proxy.header_up" ]
  [ "$(jq -r '.services.qdrant.labels["caddy.@vps_apps_browser.path"]' <<<"$cfg")" = / ]
  [ "$(jq -r '.services.qdrant.labels["caddy.@vps_apps_browser.header"]' <<<"$cfg")" = "Sec-Fetch-Mode navigate" ]
  [ "$(jq -r '.services.qdrant.labels["caddy.redir"]' <<<"$cfg")" = "@vps_apps_browser /_server/ 302" ]
  [ "$(jq -r '.services.qdrant.labels["caddy.@vps_apps_root.path"]' <<<"$cfg")" = / ]
  [ "$(jq -r '.services.qdrant.labels["caddy.header"]' <<<"$cfg")" = "@vps_apps_root +Vary Sec-Fetch-Mode" ]
  [ "$(jq -r '.services.qdrant.labels["caddy.reverse_proxy.header_up"]' <<<"$cfg")" = "-Cookie" ]
  refute_grep -qiE '^[^#]*accept' "$APP_DIR/compose.expose.yml"
  # The page: /_server* only, its request bodies buffered by the proxy, on the proxy network alone,
  # no port.
  [ "$(jq -r '.services.page.labels | keys | join(" ")' <<<"$cfg")" = \
    "caddy caddy.handle caddy.handle.reverse_proxy caddy.handle.reverse_proxy.request_buffers" ]
  [ "$(jq -r '.services.page.labels.caddy' <<<"$cfg")" = "q.example.com vectors.example.org" ]
  [ "$(jq -r '.services.page.labels["caddy.handle"]' <<<"$cfg")" = "/_server*" ]
  [ "$(jq -r '.services.page.labels["caddy.handle.reverse_proxy"]' <<<"$cfg")" = "{{upstreams 8080}}" ]
  [ "$(jq -r '.services.page.labels["caddy.handle.reverse_proxy.request_buffers"]' <<<"$cfg")" = 16KiB ]
  # Qdrant's own API is not buffered: uploads and snapshots stream.
  [ "$(jq -r '.services.qdrant.labels | keys | map(select(test("request_buffers"))) | length' <<<"$cfg")" = 0 ]
  [ "$(jq -r '.services.page.networks | keys | join(",")' <<<"$cfg")" = web ]
  [ "$(jq -r '.services.page.ports // [] | length' <<<"$cfg")" = 0 ]
}

@test "exposed, Qdrant refuses to start unless its settings file has an api_key of 64 hex characters, then runs the image's command" {
  app_prepare
  cfg="$(merged_config compose.yml compose.expose.yml)"
  [ "$(jq -r '.services.qdrant.entrypoint[0:2] | join(" ")' <<<"$cfg")" = "/bin/sh -c" ]
  [ "$(jq -r '.services.qdrant.entrypoint[3]' <<<"$cfg")" = vps-apps-key-check ]
  [ "$(jq -r '.services.qdrant.command | join(" ")' <<<"$cfg")" = "./entrypoint.sh --config-path /qdrant/config/vps-apps/vps-apps.yaml" ]
  script="$(jq -r '.services.qdrant.entrypoint[2] | gsub("\\$\\$"; "$")' <<<"$cfg")"
  # Before exposure nothing checks: the setup state runs the image's command as it is.
  [ "$(merged_config compose.yml compose.setup.yml | jq -r '.services.qdrant.entrypoint // [] | length')" = 0 ]
  # Run by the shell the image has (dash on Debian, as /bin/sh is on Ubuntu), with the command's own
  # arguments: echo stands in for ./entrypoint.sh.
  f="$BATS_TEST_TMPDIR/vps-apps.yaml"
  key_check() { sh -c "$script" vps-apps-key-check echo started --config-path "$f"; }
  run key_check
  [ "$status" -eq 78 ]
  [[ "$output" == *"Qdrant is not started on the internet without its API key: $f has no api_key of 64 hex characters, the form the install writes"* ]]
  qdrant_config_body >"$f"
  run key_check
  [ "$status" -eq 78 ]
  printf "log_level: INFO\nservice:\n  api_key: ''\n" >"$f"
  run key_check
  [ "$status" -eq 78 ]
  printf "log_level: INFO\n# api_key: 'x'\n api_key: 'x'\n" >"$f"
  run key_check
  [ "$status" -eq 78 ]
  # Only the form the install writes (32 random bytes in hex) starts Qdrant: not any other value.
  hex="$(printf '0123456789abcdef%.0s' 1 2 3 4)"
  for bad in x "$KEY32" "${hex%?}" "${hex}0" "${hex%?}A" "${hex%?} " "${hex%?}'"; do
    printf "service:\n  api_key: '%s'\n" "$bad" >"$f"
    run key_check
    [ "$status" -eq 78 ] || { echo "started with: $bad"; return 1; }
  done
  printf '%s' "$hex" >"$BATS_TEST_TMPDIR/key"
  qdrant_config_body "$BATS_TEST_TMPDIR/key" >"$f"
  run key_check
  [ "$status" -eq 0 ]
  [ "$output" = "started --config-path $f" ]
  [[ "$output" != *"$hex"* ]]
  # Without --config-path there is no file to check.
  run sh -c "$script" vps-apps-key-check echo started
  [ "$status" -eq 78 ]
}

@test "the server page runs unprivileged, with the key's copy, the status and the auth socket read-only, and the inbox" {
  app_prepare
  cfg="$(merged_config compose.yml compose.setup.yml)"
  [ "$(jq -r .services.page.user <<<"$cfg")" = "$ME_UID:$ME_GID" ]
  [ "$(jq -r .services.page.read_only <<<"$cfg")" = true ]
  [ "$(jq -r '.services.page.cap_drop | join(",")' <<<"$cfg")" = ALL ]
  [ "$(jq -r '.services.page.security_opt | join(",")' <<<"$cfg")" = no-new-privileges:true ]
  [ "$(jq -r .services.page.mem_limit <<<"$cfg")" = 67108864 ]
  [ "$(jq -r .services.page.pids_limit <<<"$cfg")" = 32 ]
  [ "$(jq -r '.services.page.command | join(" ")' <<<"$cfg")" = "python3 -I /app/qdrant/page.py" ]
  [ "$(jq -r '.services.page.image' <<<"$cfg")" = "python@sha256:$(digest_of python:3.14-alpine)" ]
  [ "$(jq -r '.services.page.volumes | length' <<<"$cfg")" = 6 ]
  [ "$(jq -r '[.services.page.volumes[] | "\(.target) \(.read_only // false)"] | join(",")' <<<"$cfg")" = \
    "/app/qdrant/page.py true,/app/_page-common/pagelib.py true,/inbox false,/key true,/status true,/auth true" ]
  [ "$(jq -r '[.services.page.volumes[2:][] | .source] | join(",")' <<<"$cfg")" = \
    "/run/vps-apps-qdrant/inbox,/opt/vps-apps-data/qdrant/page-key,/opt/vps-apps-data/qdrant/page-status,/run/vps-apps-auth" ]
  [ "$(jq -r '[.services.page.volumes[].bind.create_host_path // false] | unique | join(",")' <<<"$cfg")" = false ]
  # Never the Docker socket, the settings file, the credentials file or the shadow file.
  refute_grep -qE 'docker\.sock|/qdrant/config|credentials|/etc/shadow' <(sed -n '/^  page:/,/^volumes:/p' "$APP_DIR/compose.yml")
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
  grep -qxF "Server page: https://q.example.com/_server/ (log in with the server's root password)" "$CRED"
  # The page's copy: the key alone, for root and the page user only.
  [ "$(cat "$DATA/page-key/api-key")" = "$key" ]
  [ "$(stat -c %a "$DATA/page-key/api-key")" = 440 ]
  grep -qE "^chown root:vps-apps-page $DATA/page-key/.new.[A-Za-z0-9]+$" "$STUB_TMP/calls.log"
  [ "$(stat -c %a "$DATA/page-key")" = 750 ]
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
  command -v python3 >/dev/null || skip "no python3 on this machine"
  app_prepare
  for pw in "$KEY32" "$(printf 'k%.0s' $(seq 64))" "$(openssl rand -hex 32)" short 'has a space in it and is long enough'; do
    rm -f "$CRED"
    printf '%s' "$pw" >"$PWF"
    app_create_admin "$PWF"
    key="$(yaml_key "$CONF")"
    [[ "$key" =~ ^[0-9a-f]{64}$ ]]
    [ "$key" != "$pw" ]
    grep -qxF "API key: $key" "$CRED"
    refute_grep -qF "$pw" "$CONF" "$CRED" "$DATA/.env" "$CURL_ARGV" "$STUB_TMP/docker.log" "$DATA/page-key/api-key" \
      "$(p /etc/vps-apps-auth/install.hash)"
    [ ! -e "$INSTALL_LOG" ] || refute_grep -qF "$pw" "$INSTALL_LOG"
  done
}

@test "app_create_admin reads the password file only for the page's fallback hash; without one the key is still made" {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  app_prepare
  app_create_admin "$PWF"
  h="$(cat "$(p /etc/vps-apps-auth/install.hash)")"
  [[ "$h" == '$y$'* ]]
  run python3 -I -B -c 'import sys; sys.path.insert(0, sys.argv[1]); import auth
sys.exit(0 if auth.Crypt().matches(sys.argv[2].encode(), sys.argv[3]) else 1)' "$ROOT_DIR/apps/_page-common" "$KEY32" "$h"
  [ "$status" -eq 0 ]
  rm -f "$CRED"
  app_create_admin "$BATS_TEST_TMPDIR/no-such-file"
  [[ "$(yaml_key "$CONF")" =~ ^[0-9a-f]{64}$ ]]
  [ ! -e "$(p /etc/vps-apps-auth/install.hash)" ]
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

@test "app_expose refuses while the server page shows anything without a session, or the password check does not answer" {
  app_prepare
  app_create_admin "$PWF"
  export VA_PAGE_CHECK_TRIES=2 VA_PAGE_CHECK_INTERVAL=0
  : >"$Q/page_open"
  : >"$STUB_TMP/docker.log"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  refute_grep -q 'compose.expose.yml.* up' "$STUB_TMP/docker.log"
  grep -qF 'qdrant: refusing to expose, the server page does not enforce its login' "$INSTALL_LOG"
  rm "$Q/page_open"
  : >"$Q/auth_down"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  rm "$Q/auth_down"
  app_expose
  [ -f "$DATA/exposed" ]
  grep -qF "exec -T page python3 -I -c" "$STUB_TMP/docker.log"
}

@test "app_expose proves the real server page closed under /_server, with the real password check" {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  app_prepare
  app_create_admin "$PWF"
  start_qdrant_page
  unset -f page_auth_answers
  . "$ROOT_DIR/apps/_page-common/page.sh"
  : >"$Q/page_real"
  app_expose
  [ -f "$DATA/exposed" ]
  # Without the password check behind it, the same page is refused.
  rm -f "$DATA/exposed"
  stop_auth
  export VA_PAGE_CHECK_TRIES=1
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
    if [[ " $* " == *" exec -T page "* ]]; then
      fake_page_exec "$@"
      return
    fi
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

@test "app_ready_check needs the server page closed, its password check, the browser sent to it, and / still Qdrant's" {
  printf '%s' "$KEY32" >"$Q/loaded_key"
  app_ready_check
  grep -qxF 'https://q.example.com/_server/' "$CURL_ARGV"
  grep -qxF 'https://q.example.com/_server/login' "$CURL_ARGV"
  grep -qxF 'Sec-Fetch-Mode: navigate' "$CURL_ARGV"
  # A proxy that sends a browser on by its Accept header (Java's default holds text/html), or whose
  # answer at / does not say it varies, is not ready.
  for flag in page_open no_redirect auth_down down accept_redirect no_vary; do
    : >"$Q/$flag"
    run app_ready_check
    [ "$status" -ne 0 ] || { echo "ready with $flag"; return 1; }
    rm "$Q/$flag"
  done
  app_ready_check
  refute_grep -qF "$KEY32" "$CURL_ARGV"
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

@test "rc update does not take the next line after a failed pull of a patch: Qdrant must run the .env's image first" {
  app_prepare
  printf '%s' 'nothing-matches-this' >"$STUB_TMP/inspect_fail_match"
  # An earlier rc update moved QDRANT_IMAGE to the newest v1.20 patch, then its pull failed: the
  # container still runs the older patch, which reports the same line.
  printf '%s' "$QDRANT_REPO@sha256:$(digest_of older-patch)" >"$Q/running_image"
  printf '%s' 1.20.1 >"$Q/version"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qxF "QDRANT_IMAGE_REF=$QDRANT_REPO:v1.20" "$BATS_TEST_TMPDIR/out"
  grep -qxF "QDRANT_IMAGE=$QDRANT_REPO@sha256:$(digest_of "$QDRANT_REPO:v1.20")" "$BATS_TEST_TMPDIR/out"
  [[ "$output" == *"Qdrant does not run the QDRANT_IMAGE in $DATA/.env"*"applies the v1.20 release line again"* ]]
  # Once the container runs it, the next line comes.
  rm "$Q/running_image"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  grep -qxF "QDRANT_IMAGE_REF=$QDRANT_REPO:v1.21" "$BATS_TEST_TMPDIR/out"
  # No Qdrant container at all: no step either.
  : >"$Q/no_container"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qxF "QDRANT_IMAGE_REF=$QDRANT_REPO:v1.20" "$BATS_TEST_TMPDIR/out"
}

@test "rc update fails on a newer line before it asks whether Qdrant is ready" {
  app_prepare
  printf '%s' 'nothing-matches-this' >"$STUB_TMP/inspect_fail_match"
  : >"$Q/not_readyz"
  printf '%s' 1.21.0 >"$Q/version"
  : >"$Q/events"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Qdrant runs 1.21.0, newer than the v1.20 release line"* ]]
  refute_grep -qF 'GET https://q.example.com/readyz' "$Q/events"
}

@test "rc update fails when Qdrant runs more than one line behind the .env, so no line is skipped" {
  app_prepare
  printf '%s' 'nothing-matches-this' >"$STUB_TMP/inspect_fail_match"
  sed -i -e "s#^QDRANT_IMAGE_REF=.*#QDRANT_IMAGE_REF=$QDRANT_REPO:v1.22#" \
    -e "s#^QDRANT_IMAGE=.*#QDRANT_IMAGE=$QDRANT_REPO@sha256:$(digest_of "$QDRANT_REPO:v1.22")#" "$DATA/.env"
  printf '%s' 1.20.2 >"$Q/version"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Qdrant runs 1.20.2, more than one release line behind the v1.22"*"QDRANT_IMAGE_REF in $DATA/.env to $QDRANT_REPO:v1.21"* ]]
}

@test "rc update fails when Qdrant reports a version it cannot read" {
  app_prepare
  printf '%s' 'nothing-matches-this' >"$STUB_TMP/inspect_fail_match"
  for v in dev 1.20 'v1.20.2' '1.x.2'; do
    printf '%s' "$v" >"$Q/version"
    run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
    [ "$status" -ne 0 ] || { echo "taken: $v"; return 1; }
    [[ "$output" == *"Qdrant reports a version that is not of the form X.Y.Z"* ]]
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

# --- The server page ---------------------------------------------------------------------------

# real_curl: the system curl (the fake is a function, the stub is first on PATH).
real_curl() {
  local d
  while IFS= read -r d; do
    [ "$d" = "$BATS_TEST_DIRNAME/stubs" ] && continue
    [ -x "$d/curl" ] && { "$d/curl" "$@"; return; }
  done < <(tr ':' '\n' <<<"$PATH")
  return 127
}

# start_qdrant_page: the password check on the test root's socket and apps/qdrant/page.py on a free
# loopback port, reading the test root's key copy, status and inbox. PAGE_URL is its address,
# VA_PAGE_PORT its port.
start_qdrant_page() {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  start_auth "$(p /run/vps-apps-auth/auth.sock)"
  PAGE_LOG="$BATS_TEST_TMPDIR/page.log"
  QDRANT_PAGE_KEY="$DATA/page-key/api-key" QDRANT_PAGE_STATUS="$DATA/page-status/status.json" \
    QDRANT_PAGE_INBOX="$(p /run/vps-apps-qdrant/inbox)" QDRANT_PAGE_BIND=127.0.0.1 QDRANT_PAGE_PORT=0 \
    PAGE_AUTH_SOCKET="$(p /run/vps-apps-auth/auth.sock)" python3 -I "$APP_DIR/page.py" 2>"$PAGE_LOG" 3>&- &
  PAGE_PID=$!
  wait_listening "$PAGE_LOG"
  PAGE_URL="http://127.0.0.1:$PAGE_PORT"
  VA_PAGE_PORT="$PAGE_PORT"
  export VA_PAGE_PORT
}

py_class() {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  run bash -c 'cd "$1" && python3 -B -m unittest "$2"' _ "$ROOT_DIR/tests/py" "$1"
  [ "$status" -eq 0 ] || printf '%s\n' "$output"
  [ "$status" -eq 0 ]
}

@test "page.py: after the login it shows the address, the key once with a copy button, examples with a placeholder, the dashboard" {
  py_class test_qdrant_page.WhatItShows
}

@test "page.py: Make a new API key asks to confirm, then drops one empty request and shows it waiting" {
  py_class test_qdrant_page.TheNewKey
}

@test "the real page, after a login with the root password, shows the key the install published" {
  app_prepare
  app_create_admin "$PWF"
  key="$(yaml_key "$CONF")"
  start_qdrant_page
  head="$(real_curl -sS -D - -o /dev/null -H "Host: $PAGE_HOST" "$PAGE_URL/_server/")"
  [[ "$head" == "HTTP/1.0 303 "* ]]
  page_login "$PAGE_URL" /_server
  [ "$LOGIN_CODE" = 303 ]
  real_curl -sS -o "$F/page.html" -b "$COOKIE" -H "Host: $PAGE_HOST" "$PAGE_URL/_server/"
  grep -qF "<code id=\"api-key\">$key</code>" "$F/page.html"
  grep -qF '<code>https://q.example.com:443</code>' "$F/page.html"
  # The install password does not open the page while root has a password.
  page_login "$PAGE_URL" /_server "$KEY32"
  [ "$LOGIN_CODE" = 401 ]
  # Nor once root's password is removed: root has had one, so the page takes no install password.
  fake_shadow '!'
  page_login "$PAGE_URL" /_server "$KEY32"
  [ "$LOGIN_CODE" = 503 ]
  [ -e "$BATS_TEST_TMPDIR/root-had-password" ]
  refute_grep -qF "$key" "$PAGE_LOG" "$BATS_TEST_TMPDIR/auth.log"
}

@test "app_prepare sets up the page's host side: its user, the password check, the inbox, the key's directory, the new-key units" {
  app_prepare
  grep -qxF 'useradd --system --user-group --shell /usr/sbin/nologin --no-create-home --home-dir /nonexistent vps-apps-page' "$STUB_TMP/calls.log"
  grep -qxF 'enable --now vps-apps-auth.socket' "$STUB_TMP/systemctl.log"
  run_dir="$(p /run/vps-apps-qdrant)"
  [ "$(stat -c %a "$run_dir")" = 755 ]
  [ "$(stat -c %a "$run_dir/inbox")" = 700 ]
  [ "$(stat -c %a "$run_dir/work")" = 700 ]
  grep -qxF "chown $ME_UID:$ME_GID $run_dir/inbox" "$STUB_TMP/calls.log"
  conf="$(p /etc/tmpfiles.d/vps-apps-qdrant.conf)"
  grep -qxF 'd /run/vps-apps-qdrant/inbox 0700 vps-apps-page vps-apps-page -' "$conf"
  grep -qxF 'd /run/vps-apps-qdrant/work 0700 root root -' "$conf"
  [ "$(stat -c %a "$DATA/page-key")" = 750 ]
  grep -qxF "chown root:vps-apps-page $DATA/page-key" "$STUB_TMP/calls.log"
  [ "$(jq -r .state "$DATA/page-status/status.json")" = none ]
  path="$(p /etc/systemd/system/vps-apps-qdrant-newkey.path)"
  svc="$(p /etc/systemd/system/vps-apps-qdrant-newkey.service)"
  grep -qxF 'PathExists=/run/vps-apps-qdrant/inbox/request' "$path"
  grep -qxF 'Unit=vps-apps-qdrant-newkey.service' "$path"
  grep -qxF 'Type=oneshot' "$svc"
  grep -qxF 'ExecStart=/bin/bash /opt/vps-apps/current/apps/qdrant/newkey.sh' "$svc"
  grep -qxF 'Environment=TMPDIR=/run/vps-apps-qdrant/work' "$svc"
  grep -qxF 'UMask=0077' "$svc"
  refute_grep -q '^User=' "$svc"
  grep -qxF 'enable --now vps-apps-qdrant-newkey.path' "$STUB_TMP/systemctl.log"
  # The service runs at boot as well, to write the page's key and the credentials from the settings.
  grep -qxF 'WantedBy=multi-user.target' "$svc"
  grep -qxF 'enable vps-apps-qdrant-newkey.service' "$STUB_TMP/systemctl.log"
  [ -x "$APP_DIR/newkey.sh" ] || [ "$(git -C "$ROOT_DIR" ls-files -s apps/qdrant/newkey.sh | cut -d' ' -f1)" = 100755 ]
}

# --- A new API key (newkey.sh) ------------------------------------------------------------------

# exposed_qdrant: installed and exposed, its key in force; OLD is that key.
exposed_qdrant() {
  app_prepare
  app_create_admin "$PWF"
  : >"$DATA/exposed"
  OLD="$(yaml_key "$CONF")"
  : >"$STUB_TMP/docker.log"
  : >"$Q/events"
  : >"$CURL_ARGV"
}

# new_key_request: what the page leaves in the inbox, as the page user (the test's own uid).
new_key_request() {
  (
    umask 077
    : >"$(p /run/vps-apps-qdrant/inbox)/request"
  )
}

@test "no request: nothing changes" {
  exposed_qdrant
  cp "$DATA/page-status/status.json" "$BATS_TEST_TMPDIR/before"
  qdrant_newkey_request
  cmp "$DATA/page-status/status.json" "$BATS_TEST_TMPDIR/before"
  [ "$(yaml_key "$CONF")" = "$OLD" ]
  [ ! -s "$STUB_TMP/docker.log" ]
}

@test "every run, and so every boot, writes the page's key and the credentials again from the settings file" {
  exposed_qdrant
  # A run cut off after it wrote the settings file with a new key, before the page's copy and the
  # credentials file: Qdrant takes the settings file's key at its next start.
  new="$(printf 'ab%.0s' $(seq 32))"
  printf '%s' "$new" >"$BATS_TEST_TMPDIR/new"
  qdrant_write_config "$BATS_TEST_TMPDIR/new"
  [ "$(cat "$DATA/page-key/api-key")" = "$OLD" ]
  grep -qxF "API key: $OLD" "$CRED"
  printf '{"state":"working","message":"Qdrant restarts with a new API key.","updated":"2026-11-28T10:00:00Z"}' \
    >"$DATA/page-status/status.json"
  # What newkey.sh runs, and its exit trap.
  newkey_run() {
    local rc=0
    qdrant_newkey_request || rc=$?
    qdrant_newkey_interrupted
    return "$rc"
  }
  run newkey_run
  [ "$status" -eq 0 ]
  [ "$(cat "$DATA/page-key/api-key")" = "$new" ]
  [ "$(stat -c %a "$DATA/page-key/api-key")" = 440 ]
  grep -qxF "API key: $new" "$CRED"
  [ "$(grep -c '^API key: ' "$CRED")" -eq 1 ]
  [ "$(stat -c %a "$CRED")" = 600 ]
  # The cut-off run shows as failed; nothing was recreated and no new key was made.
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
  [ "$(yaml_key "$CONF")" = "$new" ]
  refute_grep -q 'force-recreate' "$STUB_TMP/docker.log"
  [ -z "$(ls -A "$(p /run/vps-apps-qdrant/work)" | grep -v '^\.lock$')" ]
  [[ "$output" != *"$new"* && "$output" != *"$OLD"* ]]
}

@test "before the admin step, a run has no key to write and changes nothing" {
  app_prepare
  run qdrant_newkey_request
  [ "$status" -eq 0 ]
  [ ! -e "$DATA/page-key/api-key" ]
  [ ! -e "$CRED" ]
}

@test "a request makes a new key, puts it in force everywhere, and proves the old one refused and the new one answered" {
  exposed_qdrant
  new_key_request
  run qdrant_newkey_request
  [ "$status" -eq 0 ]
  new="$(yaml_key "$CONF")"
  [[ "$new" =~ ^[0-9a-f]{64}$ ]]
  [ "$new" != "$OLD" ]
  grep -qx '  jwt_rbac: true' "$CONF"
  [ "$(stat -c %a "$CONF")" = 600 ]
  grep -qxF "API key: $new" "$CRED"
  [ "$(grep -c '^API key: ' "$CRED")" -eq 1 ]
  [ "$(stat -c %a "$CRED")" = 600 ]
  [ "$(cat "$DATA/page-key/api-key")" = "$new" ]
  [ "$(stat -c %a "$DATA/page-key/api-key")" = 440 ]
  # Qdrant recreated with the exposed files, then the proof over HTTPS through the proxy.
  grep -qxF "compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.expose.yml --env-file $DATA/.env up -d --force-recreate qdrant" "$STUB_TMP/docker.log"
  [ "$(grep -c '^GET https://q.example.com/collections key=yes$' "$Q/events")" -eq 2 ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = done ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "A new API key is in force. The old key, and every access token made with it, no longer work." ]
  # The request is gone; neither key is on an argv, in a log, in the status or in the work dir.
  [ -z "$(ls -A "$(p /run/vps-apps-qdrant/inbox)")" ]
  [ "$(ls -A "$(p /run/vps-apps-qdrant/work)")" = .lock ]
  for k in "$OLD" "$new"; do
    refute_grep -qF "$k" "$CURL_ARGV" "$STUB_TMP/docker.log" "$DATA/page-status/status.json" "$DATA/.env"
    [ ! -e "$INSTALL_LOG" ] || refute_grep -qF "$k" "$INSTALL_LOG"
    [[ "$output" != *"$k"* ]]
  done
}

@test "a new key Qdrant does not take puts the old one back everywhere, and says so" {
  exposed_qdrant
  cp "$CRED" "$BATS_TEST_TMPDIR/cred"
  : >"$Q/ignore_reload"
  new_key_request
  run qdrant_newkey_request
  [ "$status" -ne 0 ]
  [ "$(yaml_key "$CONF")" = "$OLD" ]
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred"
  [ "$(cat "$DATA/page-key/api-key")" = "$OLD" ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
  [[ "$(jq -r .message "$DATA/page-status/status.json")" == "Qdrant did not take the new key, so it keeps the old one."* ]]
  [ "$(grep -c 'up -d --force-recreate qdrant' "$STUB_TMP/docker.log")" -eq 2 ]
}

@test "a new key that Qdrant answers but the old one still opens is not proven, and the old key comes back" {
  exposed_qdrant
  # Qdrant open to any key: the old key is not refused.
  : >"$Q/open"
  new_key_request
  run qdrant_newkey_request
  [ "$status" -ne 0 ]
  [ "$(yaml_key "$CONF")" = "$OLD" ]
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
}

@test "a request that is not an empty file of the page user is dropped without a new key" {
  exposed_qdrant
  inbox="$(p /run/vps-apps-qdrant/inbox)"
  for kind in symlink dir big hardlink other-user; do
    rm -rf "${inbox:?}/request" "$BATS_TEST_TMPDIR/target"
    case "$kind" in
      symlink) printf x >"$BATS_TEST_TMPDIR/target" && ln -s "$BATS_TEST_TMPDIR/target" "$inbox/request" ;;
      dir) mkdir "$inbox/request" ;;
      big) head -c 65 /dev/zero >"$inbox/request" ;;
      hardlink) : >"$BATS_TEST_TMPDIR/target" && ln "$BATS_TEST_TMPDIR/target" "$inbox/request" ;;
      other-user) new_key_request ;;
    esac
    if [ "$kind" = other-user ]; then
      PAGE_UID_OVERRIDE=12345 run qdrant_newkey_request
    else
      run qdrant_newkey_request
    fi
    [ "$status" -ne 0 ] || { echo "taken: $kind"; return 1; }
    [ ! -e "$inbox/request" ] && [ ! -L "$inbox/request" ]
    [ "$(yaml_key "$CONF")" = "$OLD" ]
    [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
  done
  # The symlink's target was never followed.
  [ -z "$(ls -A "$(p /run/vps-apps-qdrant/work)" | grep -v '^\.lock$')" ]
  refute_grep -q 'force-recreate' "$STUB_TMP/docker.log"
}

@test "a run that dies while working leaves the status failed, not working" {
  exposed_qdrant
  qdrant_write_status working "Qdrant restarts with a new API key."
  qdrant_newkey_interrupted
  [ "$(jq -r .state "$DATA/page-status/status.json")" = failed ]
  [ "$(jq -r .message "$DATA/page-status/status.json")" = "Making the new key was interrupted. Make a new API key again." ]
  qdrant_write_status done "A new API key is in force."
  qdrant_newkey_interrupted
  [ "$(jq -r .state "$DATA/page-status/status.json")" = done ]
}

@test "newkey.sh runs only on a Qdrant server, and with no request exits 0 and changes nothing" {
  mkdir -p "$(p /etc/vps-apps)"
  printf 'APP=docker\nVA_HOST=q.example.com\nVA_IP=203.0.113.7\n' >"$(p /etc/vps-apps/app.env)"
  run bash "$APP_DIR/newkey.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"qdrant is not the app installed on this server"* ]]
  printf 'APP=qdrant\nVA_HOST=q.example.com\nVA_IP=203.0.113.7\n' >"$(p /etc/vps-apps/app.env)"
  mkdir -p "$(p /run/vps-apps-qdrant/inbox)" "$DATA/page-status"
  run bash "$APP_DIR/newkey.sh"
  [ "$status" -eq 0 ]
}

# --- rc update on a server installed before the server page -------------------------------------

# pre_page_server: a Qdrant server as the release before the page installed it: the key in force,
# and nothing of the page (no directories, units, key copy, password check, .env keys).
pre_page_server() {
  app_prepare
  app_create_admin "$PWF"
  : >"$DATA/exposed"
  rm -rf "$DATA/page-key" "$DATA/page-status" "$(p /run/vps-apps-qdrant)" "$(p /run/vps-apps-auth)" \
    "$(p /etc/systemd/system)"/vps-apps-* "$(p /etc/vps-apps-auth)"
  grep -v '^PAGE_' "$DATA/.env" >"$BATS_TEST_TMPDIR/env" && cat "$BATS_TEST_TMPDIR/env" >"$DATA/.env"
  : >"$STUB_TMP/systemctl.log"
}

@test "rc update gives a server from before the page its host side and the key's copy" {
  pre_page_server
  app_update_host
  [ -f "$(p /etc/systemd/system/vps-apps-auth.socket)" ]
  [ -f "$(p /etc/systemd/system/vps-apps-qdrant-newkey.path)" ]
  grep -qxF 'enable --now vps-apps-auth.socket' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-qdrant-newkey.path' "$STUB_TMP/systemctl.log"
  [ "$(cat "$DATA/page-key/api-key")" = "$(yaml_key "$CONF")" ]
  # No password file is left on such a server: the page takes the root password only.
  [ ! -e "$(p /etc/vps-apps-auth/install.hash)" ]
}

@test "rc update adds the page's keys to an older .env, keeps every other line, and resolves the page image" {
  pre_page_server
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/before"
  app_fill_env "$DATA/.env"
  grep -qxF 'PAGE_IMAGE_REF=python:3.14-alpine' "$DATA/.env"
  grep -qxF "PAGE_UID=$ME_UID" "$DATA/.env"
  grep -qxF "PAGE_GID=$ME_GID" "$DATA/.env"
  diff "$BATS_TEST_TMPDIR/before" <(grep -v '^PAGE_' "$DATA/.env")
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/filled"
  app_fill_env "$DATA/.env"
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/filled"
  resolve_env_images "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  grep -qxF "PAGE_IMAGE=python@sha256:$(digest_of python:3.14-alpine)" "$BATS_TEST_TMPDIR/out"
}

@test "after rc update the page is proven closed over HTTPS, or stopped" {
  pre_page_server
  app_update_host
  export VA_PAGE_CHECK_TRIES=2 VA_PAGE_CHECK_INTERVAL=0
  : >"$STUB_TMP/docker.log"
  app_update_check
  refute_grep -q ' stop page' "$STUB_TMP/docker.log"
  for flag in page_open auth_down no_redirect; do
    : >"$Q/$flag"
    : >"$STUB_TMP/docker.log"
    run app_update_check
    [ "$status" -ne 0 ] || { echo "passed with $flag"; return 1; }
    grep -qxF "compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.expose.yml --env-file $DATA/.env stop page" "$STUB_TMP/docker.log"
    rm "$Q/$flag"
  done
}
