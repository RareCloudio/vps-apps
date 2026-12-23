#!/usr/bin/env bats
load test_helper

setup() {
  ROOT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  APP_DIR="$ROOT_DIR/apps/openwebui"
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
  # shellcheck source=../apps/openwebui/app.sh
  . "$APP_DIR/app.sh"
  VA_HOST=w.example.com
  VA_ADMIN_EMAIL=owner@example.org
  export VA_HOST VA_ADMIN_EMAIL
  DATA="$(p /opt/vps-apps-data/openwebui)"
  CRED="$(p /root/vps-apps-credentials.txt)"
  INSTALL_LOG="$(p /var/log/vps-apps-install.log)"
  PWF="$BATS_TEST_TMPDIR/password"
  printf '%s' 'Secret123' >"$PWF"
  export VA_OWUI_WAIT=2 VA_OWUI_INTERVAL=0
  # The registry serves every tag the stub is asked for, except those that contain this text: by
  # default 0.13 is the newest Open WebUI release line.
  printf '%s' 'open-webui:0.14' >"$STUB_TMP/inspect_fail_match"
  # The fake Open WebUI's state, in O: email and pw (the one account, once made), signup_open,
  # not_ready (the number of loopback /ready calls that fail first) and events (every call).
  O="$BATS_TEST_TMPDIR/owui"
  mkdir -p "$O"
  : >"$O/events"
  CURL_ARGV="$BATS_TEST_TMPDIR/curl_argv"
  : >"$CURL_ARGV"
  fake_openwebui
}

OWUI_REPO=ghcr.io/open-webui/open-webui

# digest_of <ref>: the digest the docker stub answers for a tag.
digest_of() {
  printf '%s' "$1" | sha256sum | cut -d' ' -f1
}

# fake_openwebui: curl as a function that answers like Open WebUI 0.13.5 does on its loopback port
# (backend/open_webui/routers/auths.py and main.py):
#   GET  /ready                  {"status":true} once started (O/not_ready counts the failures first)
#   GET  /api/config             "onboarding": true while there is no account, and features.enable_signup
#   POST /api/v1/auths/signup    with an account and sign-up off: 403. A bad email: 400. A password
#                                over 72 bytes: 400 with the bcrypt message. Else the first account
#                                is made, as admin, and the answer is its session.
#   POST /api/v1/auths/signin    200 with the session for the account's own email and password, else 400
#   GET  https://<host>/health   {"status":true}, the HTTPS ready check
# Every argv entry goes to CURL_ARGV on its own line, the body of each call to O/bodies.
fake_openwebui() {
  curl() {
    local a out="" method=GET url="" body="" code=200 email pw prev=""
    for a in "$@"; do
      printf '%s\n' "$a" >>"$CURL_ARGV"
      case "$prev" in
        -o) out="$a" ;;
        -X) method="$a" ;;
      esac
      case "$a" in http://* | https://*) url="$a" ;; esac
      prev="$a"
    done
    if [[ " $* " == *" --data-binary @- "* ]]; then
      body="$(cat)"
      printf '%s\n' "$body" >>"$O/bodies"
    fi
    printf '%s %s\n' "$method" "$url" >>"$O/events"
    owui_answer() {
      if [ -n "$out" ]; then printf '%s' "$2" >"$out"; else printf '%s' "$2"; fi
      code="$1"
    }
    case "$method $url" in
      "GET http://127.0.0.1:8080/ready")
        local n
        n="$(cat "$O/not_ready" 2>/dev/null || echo 0)"
        if [ "$n" -gt 0 ]; then
          echo $((n - 1)) >"$O/not_ready"
          return 7
        fi
        owui_answer 200 '{"status":true}'
        ;;
      "GET http://127.0.0.1:8080/api/config")
        [ ! -e "$O/config_broken" ] || { owui_answer 200 'Not JSON'; return 0; }
        local signup=false onb=""
        [ ! -e "$O/signup_open" ] || signup=true
        [ -e "$O/email" ] || onb='"onboarding":true,'
        owui_answer 200 "{${onb}\"status\":true,\"name\":\"Open WebUI\",\"features\":{\"auth\":true,\"enable_signup\":$signup}}"
        ;;
      "POST http://127.0.0.1:8080/api/v1/auths/signup")
        email="$(jq -r .email <<<"$body")"
        pw="$(jq -j .password <<<"$body")"
        if [ -e "$O/signup_error" ]; then
          owui_answer 500 '{"detail":"An internal error occurred during signup."}'
        elif [ -e "$O/email" ] && [ ! -e "$O/signup_open" ]; then
          owui_answer 403 '{"detail":"You do not have permission to access this resource. Please contact your administrator for assistance."}'
        elif ! [[ "$email" =~ [^@]+@[^@]+\.[^@]+ ]]; then
          owui_answer 400 '{"detail":"The email format you entered is invalid."}'
        elif [ -e "$O/email" ] && [ "$(cat "$O/email")" = "$email" ]; then
          owui_answer 400 '{"detail":"Uh-oh! This email is already registered."}'
        elif [ "$(printf '%s' "$pw" | wc -c)" -gt 72 ] || [ -e "$O/refuse_password" ]; then
          owui_answer 400 '{"detail":"Uh-oh! The password you entered is too long. Please make sure your password is less than 72 bytes long."}'
          rm -f "$O/refuse_password"
        else
          printf '%s' "$email" >"$O/email"
          jq -j .password <<<"$body" >"$O/pw"
          owui_answer 200 "$(jq -cn --arg e "$email" '{token: "jwt", token_type: "Bearer", id: "1", name: "Admin", role: "admin", email: $e}')"
        fi
        ;;
      "POST http://127.0.0.1:8080/api/v1/auths/signin")
        if [ -e "$O/email" ] && [ "$(jq -r .email <<<"$body")" = "$(cat "$O/email")" ] &&
          [ "$(jq -j .password <<<"$body")" = "$(cat "$O/pw")" ]; then
          owui_answer 200 "$(jq -cn --arg e "$(cat "$O/email")" --arg r "$(cat "$O/role" 2>/dev/null || echo admin)" \
            '{token: "jwt", token_type: "Bearer", id: "1", name: "Admin", role: $r, email: $e}')"
        else
          owui_answer 400 '{"detail":"The email or password provided is incorrect."}'
        fi
        ;;
      "GET https://w.example.com/health")
        local hb='{"status":true}'
        [ -z "${HEALTH_BODY+x}" ] || hb="$HEALTH_BODY"
        printf '%s' "$hb"
        return "${HEALTH_RC:-0}"
        ;;
      *)
        owui_answer 404 '{"detail":"Not Found"}'
        ;;
    esac
    if [[ " $* " == *" -w %{http_code} "* ]]; then printf '%s' "$code"; fi
    return 0
  }
}

# Docker Desktop reached from WSL is a Windows binary and wants Windows paths; elsewhere a no-op.
native_path() {
  if command -v wslpath >/dev/null; then wslpath -w "$1"; else echo "$1"; fi
}

merged_config() {
  local docker f
  local -a args=()
  docker="$(real_docker)" || { echo "merged_config needs a real docker: start the test with need_real_docker" >&2; return 1; }
  for f in "$@"; do args+=(-f "$(native_path "$APP_DIR/$f")"); done
  "$docker" compose "${args[@]}" --env-file "$(native_path "$DATA/.env")" config --format json
}

# signups: the number of sign-up calls the fake saw.
signups() {
  grep -c 'auths/signup$' "$O/events" || true
}

@test "the .env is mode 600, carries the pinned image and its ref, and a second run keeps it byte-identical" {
  app_prepare
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  grep -qxF "OPENWEBUI_IMAGE=$OWUI_REPO@sha256:$(digest_of "$OWUI_REPO:0.13")" "$DATA/.env"
  grep -qxF "OPENWEBUI_IMAGE_REF=$OWUI_REPO:0.13" "$DATA/.env"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/first"
  : >"$STUB_TMP/docker.log"
  app_prepare
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/first"
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  # A re-run resolves nothing: the pinned digest and the secret stay the ones installed.
  refute_grep -q imagetools "$STUB_TMP/docker.log"
}

@test "Open WebUI is the official image without Ollama, on a release line, never latest, main, dev or a variant" {
  app_prepare
  [ "$VA_OPENWEBUI_IMAGE_REF" = "$OWUI_REPO:0.13" ]
  grep -qxF "buildx imagetools inspect $OWUI_REPO:0.13 --format {{json .Manifest}}" "$STUB_TMP/docker.log"
  grep -qF 'image: ${OPENWEBUI_IMAGE:-ghcr.io/open-webui/open-webui:0.13}' "$APP_DIR/compose.yml"
  # The one OLLAMA setting allowed turns the Ollama connection off (comments aside).
  refute_grep -qE 'open-webui:(latest|main|dev|ollama|cuda)|-(ollama|cuda|slim)\b|OLLAMA' \
    <(grep -hvE '^\s*#|^\s+ENABLE_OLLAMA_API: "false"$' "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl")
  refute_grep -qE 'open-webui:(latest|main|dev)|:0\.13-' "$APP_DIR/app.sh"
}

@test "at install Open WebUI takes the newest 0.x release line the registry has, and never another major" {
  printf '%s' 'open-webui:0.16' >"$STUB_TMP/inspect_fail_match"
  app_prepare
  grep -qxF "OPENWEBUI_IMAGE_REF=$OWUI_REPO:0.15" "$DATA/.env"
  grep -qxF "OPENWEBUI_IMAGE=$OWUI_REPO@sha256:$(digest_of "$OWUI_REPO:0.15")" "$DATA/.env"
  grep -qxF "buildx imagetools inspect $OWUI_REPO:0.14 --format {{json .Manifest}}" "$STUB_TMP/docker.log"
  refute_grep -qE "$OWUI_REPO:1\." "$STUB_TMP/docker.log"
}

@test "the newer release line lookup is bounded when the registry answers every tag" {
  printf '%s' 'nothing-matches-this' >"$STUB_TMP/inspect_fail_match"
  VA_OWUI_MINOR_PROBES=3 app_prepare
  grep -qxF "OPENWEBUI_IMAGE_REF=$OWUI_REPO:0.16" "$DATA/.env"
  [ "$(grep -c "imagetools inspect $OWUI_REPO:" "$STUB_TMP/docker.log")" -eq 4 ]
}

@test "an image that cannot be resolved fails app_prepare and leaves no .env" {
  : >"$STUB_TMP/inspect_fail"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/.env" ]
}

@test "the session signing secret is 64 hex characters made on this server, different on every install" {
  app_prepare
  s1="$(sed -n 's/^OPENWEBUI_SECRET_KEY=//p' "$DATA/.env")"
  [[ "$s1" =~ ^[0-9a-f]{64}$ ]]
  rm -f "$DATA/.env"
  app_prepare
  s2="$(sed -n 's/^OPENWEBUI_SECRET_KEY=//p' "$DATA/.env")"
  [[ "$s2" =~ ^[0-9a-f]{64}$ ]]
  [ "$s1" != "$s2" ]
  refute_grep -rqF "$s2" "$APP_DIR"
}

@test "VA_SITE_ADDRS and the CORS origins have the host, then the valid extra domains; invalid ones are dropped" {
  mkdir -p "$(p /etc/vps-apps)"
  printf 'chat.example.org\nnot a domain\n$(id).example.net\nw.example.com\n' >"$(p /etc/vps-apps/domains)"
  app_prepare
  grep -qxF 'VA_SITE_ADDRS="w.example.com chat.example.org"' "$DATA/.env"
  grep -qxF 'OPENWEBUI_CORS_ORIGINS="https://w.example.com;https://chat.example.org"' "$DATA/.env"
}

@test "the template substitution is literal for a value with an ampersand and a backslash" {
  resolve_image_digest() { printf '%s\n' 'x/y&z\w@sha256:abc'; }
  owui_probe_digest() { return 1; }
  app_prepare
  grep -qxF 'OPENWEBUI_IMAGE=x/y&z\w@sha256:abc' "$DATA/.env"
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

@test "Open WebUI's settings: sign-up off, new users pending, login on, the secret, the CORS origins, secure cookies, no telemetry" {
  need_real_docker
  local f="$APP_DIR/compose.yml"
  grep -qE '^\s+ENABLE_SIGNUP: "false"$' "$f"
  grep -qE '^\s+ENABLE_OAUTH_SIGNUP: "false"$' "$f"
  grep -qE '^\s+ENABLE_LDAP: "false"$' "$f"
  grep -qE '^\s+ENABLE_COMMUNITY_SHARING: "false"$' "$f"
  grep -qE '^\s+DEFAULT_USER_ROLE: pending$' "$f"
  grep -qE '^\s+WEBUI_AUTH: "true"$' "$f"
  grep -qF 'WEBUI_SECRET_KEY: ${OPENWEBUI_SECRET_KEY:?OPENWEBUI_SECRET_KEY is not set}' "$f"
  grep -qF 'CORS_ALLOW_ORIGIN: ${OPENWEBUI_CORS_ORIGINS:?OPENWEBUI_CORS_ORIGINS is not set}' "$f"
  grep -qE '^\s+WEBUI_SESSION_COOKIE_SECURE: "true"$' "$f"
  grep -qE '^\s+WEBUI_AUTH_COOKIE_SECURE: "true"$' "$f"
  grep -qE '^\s+SCARF_NO_ANALYTICS: "true"$' "$f"
  grep -qE '^\s+DO_NOT_TRACK: "true"$' "$f"
  grep -qE '^\s+ANONYMIZED_TELEMETRY: "false"$' "$f"
  grep -qF -- '- openwebui_data:/app/backend/data' "$f"
  app_prepare
  cfg="$(merged_config compose.yml compose.setup.yml)"
  env="$(jq -c '.services.openwebui.environment' <<<"$cfg")"
  [ "$(jq -r .ENABLE_SIGNUP <<<"$env")" = false ]
  [ "$(jq -r .ENABLE_OAUTH_SIGNUP <<<"$env")" = false ]
  [ "$(jq -r .ENABLE_LDAP <<<"$env")" = false ]
  [ "$(jq -r .ENABLE_COMMUNITY_SHARING <<<"$env")" = false ]
  [ "$(jq -r .DEFAULT_USER_ROLE <<<"$env")" = pending ]
  [ "$(jq -r .WEBUI_SECRET_KEY <<<"$env")" = "$(sed -n 's/^OPENWEBUI_SECRET_KEY=//p' "$DATA/.env")" ]
  [ "$(jq -r .CORS_ALLOW_ORIGIN <<<"$env")" = "https://w.example.com" ]
  [ "$(jq -r '.services.openwebui.volumes[0] | "\(.source):\(.target)"' <<<"$cfg")" = "openwebui_data:/app/backend/data" ]
}

@test "a new install starts with the Ollama and OpenAI connections off, so nothing calls a dead address" {
  need_real_docker
  f="$APP_DIR/compose.yml"
  grep -qE '^\s+ENABLE_OLLAMA_API: "false"$' "$f"
  grep -qE '^\s+ENABLE_OPENAI_API: "false"$' "$f"
  app_prepare
  cfg="$(merged_config compose.yml compose.expose.yml)"
  env="$(jq -c '.services.openwebui.environment' <<<"$cfg")"
  [ "$(jq -r .ENABLE_OLLAMA_API <<<"$env")" = false ]
  [ "$(jq -r .ENABLE_OPENAI_API <<<"$env")" = false ]
  # No address or key is set from here: the admin adds them in Admin Panel > Settings > Connections.
  [ "$(jq -r 'keys[] | select(test("^(OLLAMA_BASE_URLS?|OPENAI_API_(BASE_URLS?|KEYS?))$"))' <<<"$env")" = "" ]
}

@test "two-factor sign-in is left to the admin: nothing here turns it on" {
  # ENABLE_MFA requires an authenticator of every account in 0.13.5, so the installer's sign-in check
  # would get an enrollment step instead of a session, and the admin's first sign-in too.
  refute_grep -qE 'ENABLE_MFA|MFA_' <(grep -v '^\s*#' "$APP_DIR/compose.yml") "$APP_DIR/compose.setup.yml" \
    "$APP_DIR/compose.expose.yml" "$APP_DIR/env.tmpl"
  grep -qE '^\s+# .*ENABLE_MFA' "$APP_DIR/compose.yml"
}

@test "no compose or env file carries an admin password or an address that the database would keep" {
  # WEBUI_ADMIN_PASSWORD would put the password in the container environment; WEBUI_URL is copied
  # into the database on the first start and then never follows rc domain add.
  refute_grep -qE 'WEBUI_ADMIN|ADMIN_USER|PASSWORD|WEBUI_URL|ENABLE_PERSISTENT_CONFIG|ENABLE_INITIAL_ADMIN_SIGNUP' \
    "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl"
  refute_grep -qE 'ENABLE_SIGNUP: "?true|DEFAULT_USER_ROLE: (user|admin)|WEBUI_AUTH: "?false' "$APP_DIR"/compose*.yml
}

@test "the setup override publishes 8080 on loopback only, and nothing joins the proxy network before exposure" {
  need_real_docker
  grep -qF '"127.0.0.1:8080:8080"' "$APP_DIR/compose.setup.yml"
  refute_grep -qi 'caddy' "$APP_DIR/compose.setup.yml" "$APP_DIR/compose.yml"
  refute_grep -qE '^\s+- web$|external: true' "$APP_DIR/compose.setup.yml" "$APP_DIR/compose.yml"
  refute_grep -qE '^\s+ports:' "$APP_DIR/compose.yml" "$APP_DIR/compose.expose.yml"
  app_prepare
  cfg="$(merged_config compose.yml compose.setup.yml)"
  [ "$(jq -r '.services.openwebui.ports | length' <<<"$cfg")" = 1 ]
  [ "$(jq -r '.services.openwebui.ports[0] | "\(.host_ip):\(.published):\(.target)"' <<<"$cfg")" = "127.0.0.1:8080:8080" ]
  [ "$(jq -r '.services.openwebui.labels // {} | length' <<<"$cfg")" = 0 ]
  [ "$(jq -r '.services.openwebui.networks | keys | join(",")' <<<"$cfg")" = default ]
}

@test "the expose override keeps the default network, joins web, labels exactly the names and publishes no port" {
  need_real_docker
  grep -qF 'caddy: ${VA_SITE_ADDRS:?VA_SITE_ADDRS is not set}' "$APP_DIR/compose.expose.yml"
  grep -qF 'caddy.reverse_proxy: "{{upstreams 8080}}"' "$APP_DIR/compose.expose.yml"
  refute_grep -qE 'https?://|:443' "$APP_DIR/compose.expose.yml"
  mkdir -p "$(p /etc/vps-apps)"
  printf 'chat.example.org\n' >"$(p /etc/vps-apps/domains)"
  app_prepare
  cfg="$(merged_config compose.yml compose.expose.yml)"
  [ "$(jq -r '.services.openwebui.networks | keys | join(",")' <<<"$cfg")" = "default,web" ]
  [ "$(jq -r '.services.openwebui.labels.caddy' <<<"$cfg")" = "w.example.com chat.example.org" ]
  [ "$(jq -r '.services.openwebui.labels["caddy.reverse_proxy"]' <<<"$cfg")" = "{{upstreams 8080}}" ]
  [ "$(jq -r '.services.openwebui.ports // [] | length' <<<"$cfg")" = 0 ]
  [ "$(jq -r '.networks.web.external' <<<"$cfg")" = true ]
}

@test "app_up_setup starts the stack with the setup file and exposes nothing" {
  app_prepare
  app_up_setup
  grep -qxF "compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.setup.yml --env-file $DATA/.env up -d" "$STUB_TMP/docker.log"
  [ ! -e "$DATA/exposed" ]
  [ ! -e "$(p /var/lib/vps-apps/site-mode)" ]
}

@test "the admin is the first account, signed up on loopback with the email and the password in the body, then proven by a login" {
  app_prepare
  printf '%s' 'P@ss"w\0rd $x`y;1A' >"$PWF"
  app_create_admin "$PWF"
  [ "$(cat "$O/email")" = owner@example.org ]
  cmp "$O/pw" "$PWF"
  [ "$(grep -v '/ready$' "$O/events" | tr '\n' ' ')" = "GET http://127.0.0.1:8080/api/config POST http://127.0.0.1:8080/api/v1/auths/signup POST http://127.0.0.1:8080/api/v1/auths/signin " ]
  # The password went in the request bodies only: never in an argument, the .env or the log.
  refute_grep -qF 'P@ss' "$CURL_ARGV" "$DATA/.env" "$STUB_TMP/docker.log"
  [ ! -e "$INSTALL_LOG" ] || refute_grep -qF 'P@ss' "$INSTALL_LOG"
  [ ! -e "$CRED" ]
  # No work file is left behind.
  [ "$(find "$DATA" -name '.admin.*' | wc -l)" -eq 0 ]
}

@test "the password never lands in the .env, a compose file or a docker argument" {
  app_prepare
  app_create_admin "$PWF"
  refute_grep -qF 'Secret123' "$DATA/.env" "$STUB_TMP/docker.log" "$APP_DIR"/compose*.yml "$CURL_ARGV"
  grep -qF '"password":"Secret123"' "$O/bodies"
}

@test "app_create_admin waits for Open WebUI on loopback before any call" {
  app_prepare
  echo 2 >"$O/not_ready"
  app_create_admin "$PWF"
  [ "$(grep -c '^GET http://127.0.0.1:8080/ready$' "$O/events")" -eq 3 ]
  [ "$(signups)" -eq 1 ]
}

@test "app_create_admin fails, bounded, when Open WebUI never answers, and makes no sign-up call" {
  app_prepare
  echo 999 >"$O/not_ready"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  [ "$(signups)" -eq 0 ]
  grep -qF 'openwebui: not ready on 127.0.0.1:8080' "$INSTALL_LOG"
}

@test "a retry after the account was made signs up nothing, and passes when the password logs in" {
  app_prepare
  app_create_admin "$PWF"
  : >"$O/events"
  app_create_admin "$PWF"
  [ "$(signups)" -eq 0 ]
  grep -q 'auths/signin$' "$O/events"
}

@test "an account that the password does not open, or that is not an admin, fails the step" {
  app_prepare
  printf '%s' owner@example.org >"$O/email"
  printf '%s' Other123 >"$O/pw"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  printf '%s' Secret123 >"$O/pw"
  printf '%s' user >"$O/role"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  rm "$O/role"
  app_create_admin "$PWF"
}

@test "a sign-up that fails for any other reason fails the step, and a config that cannot be read signs up nothing" {
  app_prepare
  : >"$O/signup_error"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  [ ! -e "$CRED" ]
  rm "$O/signup_error"
  : >"$O/config_broken"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  [ "$(signups)" -eq 1 ]
}

@test "a password that breaks the rule falls back to a generated one in the credentials file, with the email" {
  app_prepare
  for bad in short Abc1234 "$(printf 'A1%.0s' $(seq 37))" 'Pässword1x' $'Tab\tPass1word' $'Secret123\n'; do
    rm -rf "$O" "$CRED"
    mkdir -p "$O"
    printf '%s' "$bad" >"$PWF"
    app_create_admin "$PWF"
    [ "$(stat -c %a "$CRED")" = 600 ]
    sent="$(cat "$O/pw")"
    [ "$sent" != "$bad" ]
    [[ "$sent" =~ ^Rc9[0-9a-f]{32}$ ]]
    grep -qxF "Password: $sent" "$CRED"
    grep -qxF 'Email: owner@example.org' "$CRED"
  done
}

@test "passwords the rule takes are sent as they are, from 8 printable characters to 72" {
  app_prepare
  # The e2e password (tests/e2e/README.md) is among them.
  for good in abcdefgh 'Abcdefg1' $'Ab1$"\x60\x27\\ x' "A1$(printf 'x%.0s' $(seq 70))" '!"#$%&()*+,-./:;<=>?@[\]^_`{|}~1'; do
    rm -rf "$O"
    mkdir -p "$O"
    printf '%s' "$good" >"$PWF"
    app_create_admin "$PWF"
    [ "$(cat "$O/pw")" = "$good" ]
    [ ! -e "$CRED" ]
  done
}

@test "Open WebUI refusing the password triggers the fallback and a second sign-up" {
  app_prepare
  : >"$O/refuse_password"
  app_create_admin "$PWF"
  [ "$(signups)" -eq 2 ]
  sent="$(cat "$O/pw")"
  [ "$sent" != Secret123 ]
  grep -qxF "Password: $sent" "$CRED"
}

@test "a retry after a fallback uses the generated password already in the credentials file" {
  app_prepare
  printf '%s' 'short' >"$PWF"
  app_create_admin "$PWF"
  cp "$CRED" "$BATS_TEST_TMPDIR/cred1"
  first="$(cat "$O/pw")"
  printf '%s' 'Secret123' >"$PWF"
  : >"$O/events"
  app_create_admin "$PWF"
  cmp "$CRED" "$BATS_TEST_TMPDIR/cred1"
  [ "$(signups)" -eq 0 ]
  grep -qF "\"password\":\"$first\"" <(tail -n 1 "$O/bodies")
}

@test "app_expose brings the setup stack up, proves sign-up is closed on loopback, then exposes" {
  app_prepare
  app_create_admin "$PWF"
  : >"$DATA/exposed"
  : >"$STUB_TMP/docker.log"
  : >"$O/events"
  app_expose
  [ -f "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = app ]
  setup_line="$(grep -n "compose.setup.yml --env-file $DATA/.env up -d" "$STUB_TMP/docker.log" | head -n1 | cut -d: -f1)"
  expose_line="$(grep -n "compose.expose.yml --env-file $DATA/.env up -d" "$STUB_TMP/docker.log" | head -n1 | cut -d: -f1)"
  [ -n "$setup_line" ] && [ -n "$expose_line" ] && [ "$setup_line" -lt "$expose_line" ]
  grep -qxF 'GET http://127.0.0.1:8080/api/config' "$O/events"
  # The sign-up probe sends an address that is not one, so an open sign-up could create nothing.
  [ "$(signups)" -eq 1 ]
  tail -n 1 "$O/bodies" | jq -e '.email == "vps-apps-signup-check" and (.password | length) == 0' >/dev/null
  [ "$(cat "$O/email")" = owner@example.org ]
}

@test "app_expose refuses while Open WebUI still offers its first-run onboarding, and changes nothing" {
  app_prepare
  : >"$STUB_TMP/docker.log"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  [ ! -e "$(p /var/lib/vps-apps/site-mode)" ]
  refute_grep -q compose.expose.yml "$STUB_TMP/docker.log"
  [ ! -e "$O/email" ]
}

@test "app_expose refuses when sign-up is open, and the probe creates no account" {
  app_prepare
  app_create_admin "$PWF"
  : >"$O/signup_open"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  [ "$(cat "$O/email")" = owner@example.org ]
  grep -qF 'refusing to expose' "$INSTALL_LOG"
}

@test "app_expose refuses when the config cannot be read, or Open WebUI never answers" {
  app_prepare
  app_create_admin "$PWF"
  : >"$O/config_broken"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  rm "$O/config_broken"
  echo 999 >"$O/not_ready"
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

@test "a failed expose followed by a retry recovers, and the retry still refuses while sign-up is open" {
  app_prepare
  app_create_admin "$PWF"
  docker() {
    if [[ "$*" == *compose.expose.yml*" up"* ]] && [ ! -e "$BATS_TEST_TMPDIR/expose_failed_once" ]; then
      : >"$BATS_TEST_TMPDIR/expose_failed_once"
      return 1
    fi
    command docker "$@"
  }
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = failed ]
  : >"$O/signup_open"
  : >"$STUB_TMP/docker.log"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  grep -q "compose.setup.yml --env-file $DATA/.env up -d" "$STUB_TMP/docker.log"
  rm "$O/signup_open"
  run app_expose
  [ "$status" -eq 0 ]
  [ -f "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = app ]
}

@test "app_ready_check needs Open WebUI's health over HTTPS on the server's own name" {
  app_ready_check
  grep -qxF -- '--resolve' "$CURL_ARGV"
  grep -qxF 'w.example.com:443:127.0.0.1' "$CURL_ARGV"
  grep -qxF 'https://w.example.com/health' "$CURL_ARGV"
  for body in '{"status":false}' 'Your Docker server is ready' ''; do
    HEALTH_BODY="$body" run app_ready_check
    [ "$status" -ne 0 ]
  done
  HEALTH_RC=60 run app_ready_check
  [ "$status" -ne 0 ]
}

@test "app_domain_added serves every name, allows each as a CORS origin, keeps every other line and recreates the app" {
  app_prepare
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/before"
  mkdir -p "$(p /etc/vps-apps)"
  printf 'chat.example.org\n' >"$(p /etc/vps-apps/domains)"
  : >"$DATA/exposed"
  : >"$STUB_TMP/docker.log"
  app_domain_added chat.example.org
  grep -qxF 'VA_SITE_ADDRS="w.example.com chat.example.org"' "$DATA/.env"
  grep -qxF 'OPENWEBUI_CORS_ORIGINS="https://w.example.com;https://chat.example.org"' "$DATA/.env"
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  diff <(grep -vE '^(VA_SITE_ADDRS|OPENWEBUI_CORS_ORIGINS)=' "$BATS_TEST_TMPDIR/before") \
    <(grep -vE '^(VA_SITE_ADDRS|OPENWEBUI_CORS_ORIGINS)=' "$DATA/.env")
  grep -qxF "compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.expose.yml --env-file $DATA/.env up -d" "$STUB_TMP/docker.log"
}

@test "Open WebUI defines no app_domain_check, so rc domain add accepts extra domains" {
  run declare -F app_domain_check
  [ "$status" -ne 0 ]
}

@test "rc update re-resolves the tag and moves Open WebUI to its newest 0.x release line, never to another major" {
  app_prepare
  fake_db_copy
  printf '%s' 'open-webui:0.16' >"$STUB_TMP/inspect_fail_match"
  : >"$STUB_TMP/docker.log"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  out="$BATS_TEST_TMPDIR/out"
  grep -qxF "OPENWEBUI_IMAGE_REF=$OWUI_REPO:0.15" "$out"
  grep -qxF "OPENWEBUI_IMAGE=$OWUI_REPO@sha256:$(digest_of "$OWUI_REPO:0.15")" "$out"
  [[ "$output" == *"Open WebUI moves to the 0.15 release line"* ]]
  refute_grep -qE "$OWUI_REPO:1\." "$STUB_TMP/docker.log"
  # The .env itself is not written, and every other line is kept.
  grep -qxF "OPENWEBUI_IMAGE_REF=$OWUI_REPO:0.13" "$DATA/.env"
  diff <(grep -v '_IMAGE' "$DATA/.env") <(grep -v '_IMAGE' "$out")
}

# fake_db_copy: docker as a function that answers the database copy rc update makes through
# "docker compose ... exec -T openwebui python3 -c <script> <data-dir> <line>" with the path the
# script prints, or fails with O/copy_fail. It also answers the running container: "docker compose
# ... ps -q openwebui" prints its id (nothing with O/not_running), and "docker inspect --format
# {{.Config.Image}} <id>" the image it was created from: O/running_image, or by default the
# OPENWEBUI_IMAGE of the .env. Every other call goes to the stub.
fake_db_copy() {
  docker() {
    if [ "${1:-}" = compose ] && [[ " $* " == *" ps -q openwebui "* ]]; then
      echo PS >>"$O/events"
      [ -e "$O/not_running" ] || echo 0123456789ab
      return 0
    fi
    if [ "${1:-}" = inspect ] && [ "$*" = 'inspect --format {{.Config.Image}} 0123456789ab' ]; then
      echo INSPECT >>"$O/events"
      if [ -f "$O/running_image" ]; then
        cat "$O/running_image"
      else
        sed -n 's/^OPENWEBUI_IMAGE=//p' "$DATA/.env" | tail -n 1
      fi
      return 0
    fi
    if [ "${1:-}" = compose ] && [[ " $* " == *" exec -T openwebui python3 -c "* ]]; then
      printf 'EXEC %s %s\n' "${*: -2:1}" "${*: -1}" >>"$O/events"
      if [ -e "$O/copy_fail" ]; then
        echo "no database at ${*: -2:1}/webui.db" >&2
        return 1
      fi
      printf '%s/vps-apps-backups/webui-%s.db\n' "${*: -2:1}" "${*: -1}"
      return 0
    fi
    command docker "$@"
  }
}

@test "the database copy reads the path of the official image, which compose leaves at its default" {
  # DATA_DIR defaults to BACKEND_DIR/data, /app/backend/data, and DATABASE_URL to
  # sqlite:///DATA_DIR/webui.db (backend/open_webui/env.py, v0.13.5).
  [ "$VA_OWUI_DATA_PATH" = /app/backend/data ]
  grep -qF -- '- openwebui_data:/app/backend/data' "$APP_DIR/compose.yml"
  refute_grep -qE 'DATA_DIR|DATABASE_URL|DATABASE_TYPE' "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl"
}

@test "rc update copies the database before it moves to another release line, and says where and how to go back" {
  app_prepare
  fake_db_copy
  printf '%s' 'open-webui:0.15' >"$STUB_TMP/inspect_fail_match"
  old_image="$(sed -n 's/^OPENWEBUI_IMAGE=//p' "$DATA/.env")"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qxF "OPENWEBUI_IMAGE_REF=$OWUI_REPO:0.14" "$BATS_TEST_TMPDIR/out"
  # One copy, inside the container, of the database of the old line.
  [ "$(grep -c '^EXEC ' "$O/events")" -eq 1 ]
  grep -qxF 'EXEC /app/backend/data 0.13' "$O/events"
  [[ "$output" == *"vps-apps-backups/webui-0.13.db"*"vps-apps-openwebui_openwebui_data"* ]]
  [[ "$output" == *"/var/lib/docker/volumes/vps-apps-openwebui_openwebui_data/_data/vps-apps-backups/webui-0.13.db"* ]]
  [[ "$output" == *"OPENWEBUI_IMAGE_REF=$OWUI_REPO:0.13"*"OPENWEBUI_IMAGE=$old_image"* ]]
  [[ "$output" == *"Open WebUI moves to the 0.14 release line"* ]]
  # The copy is done whatever comes of the move (a pull that fails): said on stderr, which rc update
  # prints in every case; the move and the way back, on stdout, only once the move happened.
  rm -f "$O/events"
  app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out2" >"$BATS_TEST_TMPDIR/said" 2>"$BATS_TEST_TMPDIR/why"
  grep -qF "the Open WebUI database was copied first, to vps-apps-backups/webui-0.13.db" "$BATS_TEST_TMPDIR/why"
  refute_grep -qF "copied first" "$BATS_TEST_TMPDIR/said"
  grep -qF "Open WebUI moves to the 0.14 release line" "$BATS_TEST_TMPDIR/said"
  grep -qF "the way back to 0.13" "$BATS_TEST_TMPDIR/said"
  rm -f "$O/events"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  # It first checked that the running container is the image of the .env, before the copy.
  [ "$(grep -vE '^(PS|INSPECT|EXEC )' "$O/events" | wc -l)" -eq 0 ]
  [ "$(tr '\n' ' ' <"$O/events")" = "PS INSPECT EXEC /app/backend/data 0.13 " ]
}

@test "rc update after an unfinished earlier update applies the line of the .env again, keeps the copy and makes none" {
  app_prepare
  fake_db_copy
  # An earlier rc update copied the 0.13 database and wrote 0.14 to the .env, then its pull failed:
  # Open WebUI still runs the 0.13 image. The registry now has 0.15 as well.
  sed -n 's/^OPENWEBUI_IMAGE=//p' "$DATA/.env" >"$O/running_image"
  sed -i -e "s#^OPENWEBUI_IMAGE_REF=.*#OPENWEBUI_IMAGE_REF=$OWUI_REPO:0.14#" \
    -e "s#^OPENWEBUI_IMAGE=.*#OPENWEBUI_IMAGE=$OWUI_REPO@sha256:$(digest_of "$OWUI_REPO:0.14")#" "$DATA/.env"
  printf '%s' 'open-webui:0.16' >"$STUB_TMP/inspect_fail_match"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qxF "OPENWEBUI_IMAGE_REF=$OWUI_REPO:0.14" "$BATS_TEST_TMPDIR/out"
  grep -qxF "OPENWEBUI_IMAGE=$OWUI_REPO@sha256:$(digest_of "$OWUI_REPO:0.14")" "$BATS_TEST_TMPDIR/out"
  refute_grep -q '^EXEC ' "$O/events"
  [[ "$output" == *"earlier rc update did not finish"*"$(cat "$O/running_image")"* ]]
  [[ "$output" == *"0.14 release line"*"applied again"* ]]
  [[ "$output" == *"no new database copy"* ]]
  [[ "$output" != *"moves to"* ]]
}

@test "rc update stops, without a change or a copy, when Open WebUI is not running and the line would move" {
  app_prepare
  fake_db_copy
  : >"$O/not_running"
  printf '%s' 'open-webui:0.15' >"$STUB_TMP/inspect_fail_match"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/before"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Open WebUI is not running"*"start it first"* ]]
  refute_grep -q '^EXEC ' "$O/events"
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/before"
}

@test "rc update makes no database copy for a newer patch inside the same release line" {
  app_prepare
  fake_db_copy
  sed -i "s#^OPENWEBUI_IMAGE=.*#OPENWEBUI_IMAGE=$OWUI_REPO@sha256:$(digest_of older-patch)#" "$DATA/.env"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qxF "OPENWEBUI_IMAGE=$OWUI_REPO@sha256:$(digest_of "$OWUI_REPO:0.13")" "$BATS_TEST_TMPDIR/out"
  refute_grep -q '^EXEC ' "$O/events"
  [ -z "$output" ]
}

@test "rc update stops, without a change, when the database copy fails or names another file" {
  app_prepare
  fake_db_copy
  printf '%s' 'open-webui:0.15' >"$STUB_TMP/inspect_fail_match"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/before"
  : >"$O/copy_fail"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not copy the Open WebUI database"*"nothing changed"* ]]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/before"
  rm "$O/copy_fail"
  docker() {
    if [ "${1:-}" = compose ] && [[ " $* " == *" exec -T openwebui python3 -c "* ]]; then
      echo /tmp/somewhere-else.db
      return 0
    fi
    command docker "$@"
  }
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -ne 0 ]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/before"
}

@test "the copy script makes a consistent copy with SQLite's backup API, named with the old line, keeping only the latest" {
  python3 -c 'import sqlite3' 2>/dev/null || skip "no python3 with sqlite3 on this machine"
  d="$BATS_TEST_TMPDIR/data"
  mkdir -p "$d/vps-apps-backups"
  : >"$d/vps-apps-backups/webui-0.12.db"
  # A writer like Open WebUI stays connected without a checkpoint, so the 500 chats are only in
  # webui.db-wal while the copy runs: the copy must read them through the WAL.
  run python3 -c 'import os, sqlite3, subprocess, sys
db = os.path.join(sys.argv[1], "webui.db")
c = sqlite3.connect(db)
c.execute("PRAGMA journal_mode=WAL")
c.execute("PRAGMA wal_autocheckpoint=0")
c.execute("CREATE TABLE chat (id INTEGER PRIMARY KEY, title TEXT)")
c.executemany("INSERT INTO chat (title) VALUES (?)", [("chat %d" % i,) for i in range(500)])
c.commit()
with open(db, "rb") as f:
    assert b"chat 499" not in f.read(), "the data reached webui.db"
with open(db + "-wal", "rb") as f:
    assert b"chat 499" in f.read(), "the data is not in webui.db-wal"
r = subprocess.run([sys.executable, "-c", sys.argv[2], sys.argv[1], "0.13"], capture_output=True, text=True)
sys.stdout.write(r.stdout)
sys.stderr.write(r.stderr)
c.close()
sys.exit(r.returncode)' "$d" "$OWUI_DB_COPY_PY"
  [ "$status" -eq 0 ]
  [ "$output" = "$d/vps-apps-backups/webui-0.13.db" ]
  [ "$(python3 -c 'import sqlite3, sys; print(sqlite3.connect(sys.argv[1]).execute("SELECT count(*) FROM chat").fetchone()[0])' "$output")" = 500 ]
  [ "$(python3 -c 'import sqlite3, sys; print(sqlite3.connect(sys.argv[1]).execute("PRAGMA quick_check").fetchone()[0])' "$output")" = ok ]
  [ "$(ls "$d/vps-apps-backups")" = webui-0.13.db ]
  # Without a database it fails, and makes nothing.
  rm -rf "$d"
  mkdir -p "$d"
  run python3 -c "$OWUI_DB_COPY_PY" "$d" 0.13
  [ "$status" -ne 0 ]
  [ ! -e "$d/vps-apps-backups" ]
}

@test "a copy that fails leaves no temporary file behind and keeps the earlier copy" {
  python3 -c 'import sqlite3' 2>/dev/null || skip "no python3 with sqlite3 on this machine"
  d="$BATS_TEST_TMPDIR/data"
  mkdir -p "$d/vps-apps-backups"
  # Not a database: SQLite's backup fails on it.
  head -c 8192 /dev/urandom >"$d/webui.db"
  printf 'earlier' >"$d/vps-apps-backups/webui-0.12.db"
  run python3 -c "$OWUI_DB_COPY_PY" "$d" 0.13
  [ "$status" -ne 0 ]
  [ "$(ls "$d/vps-apps-backups")" = webui-0.12.db ]
  [ "$(cat "$d/vps-apps-backups/webui-0.12.db")" = earlier ]
}

@test "the copy stops before it starts when the backup directory has less free space than the database" {
  python3 -c 'import sqlite3' 2>/dev/null || skip "no python3 with sqlite3 on this machine"
  d="$BATS_TEST_TMPDIR/data"
  mkdir -p "$d/vps-apps-backups"
  python3 -c 'import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); c.execute("CREATE TABLE chat (id INTEGER PRIMARY KEY, title TEXT)")
c.executemany("INSERT INTO chat (title) VALUES (?)", [("chat %d" % i,) for i in range(500)])
c.commit()' "$d/webui.db"
  printf 'earlier' >"$d/vps-apps-backups/webui-0.12.db"
  size="$(stat -c %s "$d/webui.db")"
  # The script runs with shutil.disk_usage answering one byte less than the database needs.
  run python3 -c 'import collections, shutil, sys
need = int(sys.argv.pop(1))
shutil.disk_usage = lambda p: collections.namedtuple("usage", "total used free")(need * 2, need + 1, need - 1)
exec(sys.argv.pop(1))' "$size" "$OWUI_DB_COPY_PY" "$d" 0.13
  [ "$status" -ne 0 ]
  [[ "$output" == *"not enough free space"* ]]
  [ "$(ls "$d/vps-apps-backups")" = webui-0.12.db ]
  # With exactly enough, it copies.
  run python3 -c 'import collections, shutil, sys
need = int(sys.argv.pop(1))
shutil.disk_usage = lambda p: collections.namedtuple("usage", "total used free")(need * 2, need, need)
exec(sys.argv.pop(1))' "$size" "$OWUI_DB_COPY_PY" "$d" 0.13
  [ "$status" -eq 0 ]
  [ "$(ls "$d/vps-apps-backups")" = webui-0.13.db ]
}

@test "rc update stays on the installed release line when there is no newer one, and says nothing" {
  app_prepare
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  grep -qxF "OPENWEBUI_IMAGE_REF=$OWUI_REPO:0.13" "$BATS_TEST_TMPDIR/out"
  grep -qxF "OPENWEBUI_IMAGE=$OWUI_REPO@sha256:$(digest_of "$OWUI_REPO:0.13")" "$BATS_TEST_TMPDIR/out"
}

@test "rc update leaves a tag set by hand as it resolved it, and fails when the image cannot be resolved" {
  app_prepare
  sed -i "s#^OPENWEBUI_IMAGE_REF=.*#OPENWEBUI_IMAGE_REF=$OWUI_REPO:0.13.5#" "$DATA/.env"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qxF "OPENWEBUI_IMAGE_REF=$OWUI_REPO:0.13.5" "$BATS_TEST_TMPDIR/out"
  : >"$STUB_TMP/inspect_fail"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out2"
  [ "$status" -ne 0 ]
}

# with_qdrant: the three lines rc vectordb writes, appended to the .env app_prepare made.
VDB_LINES='OPENWEBUI_VECTOR_DB=qdrant
OPENWEBUI_QDRANT_URI=https://qdrant.example.net:443
OPENWEBUI_QDRANT_API_KEY=k3y.Abc_9-0'
with_qdrant() {
  printf '%s\n' "$VDB_LINES" >>"$DATA/.env"
}

@test "the vector database: the built-in one unless the .env names a Qdrant, over REST, its collections pinned" {
  local f="$APP_DIR/compose.yml"
  grep -qF 'VECTOR_DB: ${OPENWEBUI_VECTOR_DB:-chroma}' "$f"
  grep -qF 'QDRANT_URI: ${OPENWEBUI_QDRANT_URI:-}' "$f"
  grep -qF 'QDRANT_API_KEY: ${OPENWEBUI_QDRANT_API_KEY:-}' "$f"
  grep -qE '^\s+QDRANT_PREFER_GRPC: "false"$' "$f"
  grep -qE '^\s+ENABLE_QDRANT_MULTITENANCY_MODE: "true"$' "$f"
  grep -qE '^\s+QDRANT_COLLECTION_PREFIX: open-webui$' "$f"
  # A new install writes none of them: it runs as before, on the built-in database.
  refute_grep -qE 'VECTOR_DB|QDRANT' "$APP_DIR/env.tmpl"
}

@test "compose renders the built-in vector database by default, and the Qdrant the .env names" {
  need_real_docker
  app_prepare
  cfg="$(merged_config compose.yml compose.expose.yml)"
  env="$(jq -c '.services.openwebui.environment' <<<"$cfg")"
  [ "$(jq -r .VECTOR_DB <<<"$env")" = chroma ]
  [ "$(jq -r .QDRANT_URI <<<"$env")" = "" ]
  [ "$(jq -r .QDRANT_API_KEY <<<"$env")" = "" ]
  [ "$(jq -r .QDRANT_PREFER_GRPC <<<"$env")" = false ]
  [ "$(jq -r .ENABLE_QDRANT_MULTITENANCY_MODE <<<"$env")" = true ]
  [ "$(jq -r .QDRANT_COLLECTION_PREFIX <<<"$env")" = open-webui ]
  with_qdrant
  cfg="$(merged_config compose.yml compose.expose.yml)"
  env="$(jq -c '.services.openwebui.environment' <<<"$cfg")"
  [ "$(jq -r .VECTOR_DB <<<"$env")" = qdrant ]
  [ "$(jq -r .QDRANT_URI <<<"$env")" = https://qdrant.example.net:443 ]
  [ "$(jq -r .QDRANT_API_KEY <<<"$env")" = k3y.Abc_9-0 ]
  [ "$(jq -r .QDRANT_COLLECTION_PREFIX <<<"$env")" = open-webui ]
}

@test "app_domain_added keeps the vector database lines" {
  app_prepare
  with_qdrant
  mkdir -p "$(p /etc/vps-apps)"
  printf 'chat.example.org\n' >"$(p /etc/vps-apps/domains)"
  : >"$DATA/exposed"
  app_domain_added chat.example.org
  [ "$(grep -E '^OPENWEBUI_(VECTOR_DB|QDRANT_)' "$DATA/.env")" = "$VDB_LINES" ]
}

@test "rc update keeps the vector database lines, on the same release line and on a move to the next" {
  app_prepare
  with_qdrant
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(grep -E '^OPENWEBUI_(VECTOR_DB|QDRANT_)' "$BATS_TEST_TMPDIR/out")" = "$VDB_LINES" ]
  fake_db_copy
  printf '%s' 'open-webui:0.15' >"$STUB_TMP/inspect_fail_match"
  run app_update_env "$DATA/.env" "$BATS_TEST_TMPDIR/out2"
  [ "$status" -eq 0 ]
  grep -qxF "OPENWEBUI_IMAGE_REF=$OWUI_REPO:0.14" "$BATS_TEST_TMPDIR/out2"
  [ "$(grep -E '^OPENWEBUI_(VECTOR_DB|QDRANT_)' "$BATS_TEST_TMPDIR/out2")" = "$VDB_LINES" ]
  # rc update writes the file it resolved as it is (apply_env_images).
  apply_env_images "$DATA/.env" "$BATS_TEST_TMPDIR/out2"
  [ "$(grep -E '^OPENWEBUI_(VECTOR_DB|QDRANT_)' "$DATA/.env")" = "$VDB_LINES" ]
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
}
