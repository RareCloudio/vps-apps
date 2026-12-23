#!/usr/bin/env bash
# The "openwebui" app: Open WebUI, a chat interface for language models, on its embedded SQLite
# database, without a bundled Ollama. Sourced by install.sh and by rc, never executed. It implements
# the hook contract described in apps/docker/app.sh.
#
# The order that matters: the stack starts with Open WebUI published on 127.0.0.1 only
# (compose.setup.yml). Open WebUI makes the first account that signs up its admin, so
# app_create_admin signs up there, through Open WebUI's own sign-up call, with the customer's email
# (VA_ADMIN_EMAIL, the login, as for n8n) and the password, and then logs in with them to prove the
# account works. Only then does app_expose swap in compose.expose.yml (the caddy labels, no
# published port), and it refuses while Open WebUI still offers its first-run onboarding or while a
# second sign-up is not refused. Nobody else can reach the sign-up before the admin exists.
#
# The password: Open WebUI can make its admin from WEBUI_ADMIN_EMAIL and WEBUI_ADMIN_PASSWORD, but
# that puts the password in the container environment, so it is not used. The password is read from
# the password file by jq (--rawfile) and sent in the request body on curl's stdin; it is in no
# command line, compose file, env file, container environment or log line.
#
# What Open WebUI 0.13.5 does, from its source (https://github.com/open-webui/open-webui, tag
# v0.13.5) and https://docs.openwebui.com/reference/env-configuration:
#   - POST /api/v1/auths/signup makes the first account an admin whatever ENABLE_SIGNUP says, then
#     turns sign-up off in its database; with an account there and sign-up off it answers 403 before
#     it reads the request (backend/open_webui/routers/auths.py, signup and signup_handler).
#   - GET /api/config says "onboarding": true while there is no account, and features.enable_signup
#     (main.py, get_app_config). POST /api/v1/auths/signin answers the session with the role.
#   - Settings such as ENABLE_SIGNUP, DEFAULT_USER_ROLE and WEBUI_URL are copied from the
#     environment into the database on the first start and read from there afterwards
#     (models/config.py, seed_defaults), so a later change of the environment does nothing to them.
#     ENABLE_SIGNUP false and DEFAULT_USER_ROLE pending are therefore set from the first start.
#     WEBUI_URL is not set: once stored it would never follow rc domain add, and the two-factor
#     sign-in checks the browser's origin against it (routers/mfa.py); without it Open WebUI takes
#     each request's own address, which the proxy passes (start.sh runs uvicorn with
#     --forwarded-allow-ips). CORS_ALLOW_ORIGIN is read from the environment on every start, so it
#     follows the domains.
#   - Passwords are hashed with bcrypt, and a password over 72 bytes is refused (utils/auth.py,
#     validate_password). There is no other rule by default.
#
# The image is the official ghcr.io/open-webui/open-webui on a release line tag: its CI publishes
# {{major}}.{{minor}} (0.13, the newest 0.13.x) and {{version}} for every release, while latest
# follows the main branch (.github/workflows/docker.yaml). The plain image has no Ollama and no CUDA
# (the -ollama and -cuda variants do), and it carries the embedding model, so nothing is downloaded
# on the first start. Open WebUI is still on major version 0, and its database migrations only go
# forward: app_prepare and rc update move to the newest 0.x line the registry has (owui_newest_minor),
# never to another major.

VA_APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The release line this code takes at least; app_prepare and rc update move to the newest 0.x line.
VA_OPENWEBUI_IMAGE_REF="ghcr.io/open-webui/open-webui:0.13"
VA_OWUI_URL="http://127.0.0.1:8080"
# The data path of the official image, the volume's mount point: DATA_DIR defaults to
# BACKEND_DIR/data, /app/backend/data, and the database to sqlite:///DATA_DIR/webui.db, in WAL mode
# (backend/open_webui/env.py, DATA_DIR, DATABASE_URL and DATABASE_ENABLE_SQLITE_WAL, in 0.13.5).
# compose.yml sets none of them.
VA_OWUI_DATA_PATH=/app/backend/data
VA_OWUI_VOLUME=vps-apps-openwebui_openwebui_data

# OWUI_DB_COPY_PY: run by the container's own python3 (owui_db_copy), with the data directory and
# the release line the copy is named after. SQLite's backup API makes a consistent copy while Open
# WebUI keeps writing (it reads through the WAL), into a temporary file that is checked
# (PRAGMA quick_check) and then renamed to vps-apps-backups/webui-<line>.db. It stops before it
# starts when the backup directory has less free space than webui.db and webui.db-wal together, and
# a copy that fails for any reason removes its temporary file and that file's journal, so it leaves
# nothing behind. Only after the rename are the copies of other lines removed, so the latest copy is
# the only one. Prints the copy's path.
OWUI_DB_COPY_PY='import glob, os, shutil, sqlite3, sys
data, line = sys.argv[1], sys.argv[2]
src = os.path.join(data, "webui.db")
if not os.path.isfile(src):
    sys.exit("no database at " + src)
bdir = os.path.join(data, "vps-apps-backups")
os.makedirs(bdir, exist_ok=True)
dst = os.path.join(bdir, "webui-" + line + ".db")
tmp = dst + ".tmp"
def clean():
    for f in (tmp, tmp + "-journal"):
        if os.path.exists(f):
            os.remove(f)
clean()
need = sum(os.path.getsize(f) for f in (src, src + "-wal") if os.path.isfile(f))
free = shutil.disk_usage(bdir).free
if free < need:
    sys.exit("not enough free space for the copy: it needs %d bytes, %d are free" % (need, free))
s = t = None
try:
    s = sqlite3.connect(src)
    t = sqlite3.connect(tmp)
    s.backup(t)
    ok = t.execute("PRAGMA quick_check").fetchone()[0]
    if ok != "ok":
        raise RuntimeError("the copy fails its check: " + ok)
    t.close()
    t = None
    os.replace(tmp, dst)
except BaseException as e:
    for c in (s, t):
        try:
            if c is not None:
                c.close()
        except Exception:
            pass
    clean()
    sys.exit("the copy failed: %s" % e)
s.close()
for f in glob.glob(os.path.join(bdir, "webui-*.db")):
    if f != dst:
        os.remove(f)
print(dst)'

app_data_dir() {
  p /opt/vps-apps-data/openwebui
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

# owui_cors_origins: the same names as browser origins, https:// each, separated by ";" as
# CORS_ALLOW_ORIGIN takes them.
owui_cors_origins() {
  local name out=""
  for name in $(app_site_addrs); do
    out+="${out:+;}https://$name"
  done
  printf '%s' "$out"
}

# owui_probe_digest <repo:tag>: like resolve_image_digest, but quiet: a tag that does not exist is
# an expected answer here, not an error for the install log.
owui_probe_digest() {
  local digest
  digest="$(docker buildx imagetools inspect "$1" --format '{{json .Manifest}}' 2>/dev/null | jq -r '.digest' 2>/dev/null)" ||
    return 1
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s@%s\n' "${1%:*}" "$digest"
}

# owui_newest_minor <repo:X.Y> [<image>]: print "<repo:X.Z> <image>", the newest X.Z line the
# registry has, Z >= Y, and its digest-pinned image. Open WebUI publishes its release lines one
# after the other, so the lookup goes up from Y and stops at the first line that does not resolve,
# after VA_OWUI_MINOR_PROBES (20) lines at most. The major X never changes. The image of X.Y is
# resolved unless given; fails only when it cannot be.
owui_newest_minor() {
  local ref="$1" image="${2:-}" repo major minor next found i
  [[ "$ref" =~ ^(.+):([0-9]+)\.([0-9]+)$ ]] || return 1
  repo="${BASH_REMATCH[1]}" major="${BASH_REMATCH[2]}" minor="${BASH_REMATCH[3]}"
  if [ -z "$image" ]; then
    image="$(resolve_image_digest "$ref")" || return 1
  fi
  for ((i = 0; i < ${VA_OWUI_MINOR_PROBES:-20}; i++)); do
    next="$repo:$major.$((minor + 1))"
    found="$(owui_probe_digest "$next")" || break
    ref="$next" image="$found" minor=$((minor + 1))
  done
  printf '%s %s\n' "$ref" "$image"
}

# app_prepare: the .env, created once, mode 0600. An existing .env is kept as it is, so the pinned
# digest and the secret key stay byte-identical on a re-run. The image is resolved before the secret
# is made or anything written.
app_prepare() {
  local data found ref image secret line out="" key
  data="$(app_data_dir)"
  mkdir -p "$data"
  [ ! -f "$data/.env" ] || return 0

  found="$(owui_newest_minor "$VA_OPENWEBUI_IMAGE_REF")" || return 1
  ref="${found%% *}" image="${found#* }"
  secret="$(openssl rand -hex 32)" || return 1
  [[ "$secret" =~ ^[0-9a-f]{64}$ ]] || return 1
  local -A vars=(
    [OPENWEBUI_IMAGE]="$image" [OPENWEBUI_IMAGE_REF]="$ref"
    [OPENWEBUI_SECRET_KEY]="$secret"
    [OPENWEBUI_CORS_ORIGINS]="$(owui_cors_origins)"
    [VA_SITE_ADDRS]="$(app_site_addrs)"
  )
  while IFS= read -r line || [ -n "$line" ]; do
    for key in "${!vars[@]}"; do
      line="${line//@${key}@/"${vars[$key]}"}"
    done
    out+="$line"$'\n'
  done <"$VA_APP_DIR/env.tmpl"
  printf '%s' "$out" | write_atomic "$data/.env" 0600
}

app_up_setup() {
  app_compose up -d
}

# owui_call <method> <path> <body-out> [-]: one loopback API call; with a fourth argument "-", a JSON
# body from stdin. Prints the HTTP status, 000 when nothing answered.
owui_call() {
  local code
  local -a extra=()
  if [ "${4:-}" = - ]; then
    extra+=(-H 'Content-Type: application/json' --data-binary @-)
  fi
  code="$(curl -sS --max-time 30 -o "$3" -w '%{http_code}' -X "$1" "${extra[@]}" "$VA_OWUI_URL$2")" || code=000
  printf '%s' "${code:-000}"
}

# owui_ready: Open WebUI's /ready on the loopback port says it is ready: it answers 200 only once its
# start-up work is done and its database answers (main.py, readiness_check).
owui_ready() {
  local body
  body="$(curl -fsS --max-time 30 "$VA_OWUI_URL/ready" 2>/dev/null)" || return 1
  [ "$(jq -r '.status // empty' <<<"$body" 2>/dev/null)" = true ]
}

# owui_wait_for_api: wait, bounded, until Open WebUI is ready on the loopback port. Its first start
# migrates the database and loads the embedding model, which takes a while on a small server.
owui_wait_for_api() {
  local deadline
  deadline=$((SECONDS + ${VA_OWUI_WAIT:-600}))
  until owui_ready; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "openwebui: not ready on 127.0.0.1:8080"
      return 1
    fi
    sleep "${VA_OWUI_INTERVAL:-3}"
  done
}

# owui_admin_email: the admin's login install.sh settled on (VA_ADMIN_EMAIL: the customer's email,
# or admin@<host>).
owui_admin_email() {
  printf '%s' "${VA_ADMIN_EMAIL:-admin@$VA_HOST}"
}

# owui_password_ok <file>: the rule, judged on the exact bytes of the file: 8 to 72 printable ASCII
# characters. 72 is bcrypt's limit, which Open WebUI enforces; 8 is the shortest password this app
# puts on the internet, and every order-form password has at least that. Only printable ASCII is
# accepted, so the password is one the customer can type in the login form; anything else
# deterministically takes the generated fallback.
owui_password_ok() {
  local LC_ALL=C pw
  pw="$(
    cat "$1"
    printf x
  )"
  pw="${pw%x}"
  [[ "$pw" =~ ^[[:print:]]+$ ]] || return 1
  [ "${#pw}" -ge 8 ] && [ "${#pw}" -le 72 ]
}

# owui_cred_password: the generated password in /root/vps-apps-credentials.txt, empty without one.
owui_cred_password() {
  local f
  f="$(p /root/vps-apps-credentials.txt)"
  [ -f "$f" ] || return 0
  sed -n 's/^Password: //p' "$f" | head -n 1 | tr -d '\n'
}

# owui_fallback_password_file <file>: write a generated password into <file>: the one already in the
# credentials file (a retry), or a new one, then kept there with the login, mode 0600.
owui_fallback_password_file() {
  local gen cred
  gen="$(owui_cred_password)"
  if [ -z "$gen" ]; then
    gen="$(openssl rand -hex 16)" || return 1
    [[ "$gen" =~ ^[0-9a-f]{32}$ ]] || return 1
    gen="Rc9$gen"
    cred="$(p /root/vps-apps-credentials.txt)"
    (
      umask 077
      mkdir -p "$(dirname "$cred")"
      printf 'Open WebUI admin login, generated because the password you chose does not meet the password rule\nEmail: %s\nPassword: %s\n' \
        "$(owui_admin_email)" "$gen" | write_atomic "$cred" 0600
    ) || return 1
  fi
  printf '%s' "$gen" >"$1"
}

# owui_onboarding <work-dir>: 0 when Open WebUI offers its first-run onboarding (it has no account
# yet), 1 when it readably does not, 2 when its config cannot be read.
owui_onboarding() {
  local code
  code="$(owui_call GET /api/config "$1/config")"
  if [ "$code" != 200 ] || ! jq -e '.status == true' "$1/config" >/dev/null 2>&1; then
    log "openwebui: the config answers HTTP $code, not a config"
    return 2
  fi
  if jq -e '.onboarding == true' "$1/config" >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

# owui_signup <work-dir> <password-file>: the first account, signed up on the loopback port with the
# admin's email and the password; the body is built by jq from the file and sent on stdin. 0 when
# the answer is that account's session as the admin, 2 when Open WebUI refuses the password, 1 for
# anything else.
owui_signup() {
  local code email
  email="$(owui_admin_email)"
  code="$(jq -cn --rawfile pw "$2" --arg email "$email" '{name: "Admin", email: $email, password: $pw}' |
    owui_call POST /api/v1/auths/signup "$1/body" -)"
  if [ "$code" = 200 ] &&
    jq -e --arg e "$email" '.role == "admin" and .email == $e' "$1/body" >/dev/null 2>&1; then
    return 0
  fi
  if [ "$code" = 400 ] && jq -e '.detail | type == "string" and test("password"; "i")' "$1/body" >/dev/null 2>&1; then
    return 2
  fi
  log "openwebui: the sign-up answers HTTP $code: $(jq -r '.detail // empty' "$1/body" 2>/dev/null | head -c 200)"
  return 1
}

# owui_login_ok <work-dir> <password-file>: the admin's email and the password log in on the loopback
# port, and the session is the admin's.
owui_login_ok() {
  local code email
  email="$(owui_admin_email)"
  code="$(jq -cn --rawfile pw "$2" --arg email "$email" '{email: $email, password: $pw}' |
    owui_call POST /api/v1/auths/signin "$1/body" -)"
  [ "$code" = 200 ] &&
    jq -e --arg e "$email" '.role == "admin" and .email == $e and (.token | type == "string" and length > 0)' \
      "$1/body" >/dev/null 2>&1
}

# owui_make_admin <work-dir> <password-file>: the admin step itself (see app_create_admin).
owui_make_admin() {
  local work="$1" pwfile="$2" rc=0
  if [ -n "$(owui_cred_password)" ]; then
    log "openwebui: using the generated password from an earlier attempt"
    owui_fallback_password_file "$work/pw" || return 1
    pwfile="$work/pw"
  elif ! owui_password_ok "$pwfile"; then
    log "openwebui: the chosen password does not meet the password rule, using a generated one"
    owui_fallback_password_file "$work/pw" || return 1
    pwfile="$work/pw"
  fi
  owui_wait_for_api || return 1
  owui_onboarding "$work" || rc=$?
  case "$rc" in
    0)
      rc=0
      owui_signup "$work" "$pwfile" || rc=$?
      if [ "$rc" -eq 2 ] && [ "$pwfile" != "$work/pw" ]; then
        log "openwebui: Open WebUI refused the chosen password, using a generated one"
        owui_fallback_password_file "$work/pw" || return 1
        pwfile="$work/pw"
        rc=0
        owui_signup "$work" "$pwfile" || rc=$?
      fi
      [ "$rc" -eq 0 ] || return 1
      ;;
    1) log "openwebui: the account exists already, checking that the password logs in" ;;
    *) return 1 ;;
  esac
  if ! owui_login_ok "$work" "$pwfile"; then
    log "openwebui: the admin cannot log in with the password"
    return 1
  fi
}

# app_create_admin <password-file>: the admin account through Open WebUI's own sign-up on the
# loopback port, then a login with the same email and password, so a retry after the account was
# made passes only when the password opens it. A password that breaks the rule (by our check or by
# Open WebUI's own answer) is replaced by a generated one in /root/vps-apps-credentials.txt; once
# that file holds one, a retry uses it. The work files (the answers) live in a 0700 directory removed
# at the end; one a killed run left is removed first.
app_create_admin() {
  local work rc=0
  rm -rf "$(app_data_dir)"/.admin.*
  work="$(mktemp -d "$(app_data_dir)/.admin.XXXXXX")" || return 1
  (
    umask 077
    owui_make_admin "$work" "$1"
  ) || rc=$?
  rm -rf "$work"
  [ "$rc" -eq 0 ] || return 1
}

# owui_exposable <work-dir>: Open WebUI may face the internet: its config no longer offers the
# onboarding and says sign-up is off, and a sign-up call is refused with 403. The sign-up call sends
# an address that is not one: with sign-up closed Open WebUI answers 403 before it reads it, and
# with sign-up open the address is refused, so the check itself never creates an account.
owui_exposable() {
  local code rc=0
  owui_onboarding "$1" || rc=$?
  if [ "$rc" -ne 1 ]; then
    log "openwebui: the first-run onboarding is still offered, or the config cannot be read"
    return 1
  fi
  if ! jq -e '.features.enable_signup == false' "$1/config" >/dev/null 2>&1; then
    log "openwebui: the config does not say that sign-up is off"
    return 1
  fi
  code="$(printf '{"name":"vps-apps","email":"vps-apps-signup-check","password":""}' |
    owui_call POST /api/v1/auths/signup "$1/body" -)"
  if [ "$code" != 403 ]; then
    log "openwebui: a sign-up call answers HTTP $code, not 403"
    return 1
  fi
}

# app_expose: first puts the stack back into setup state (marker removed, Open WebUI on the loopback
# port only) and waits for it. That makes a retry after a failed or interrupted expose recover on its
# own, and it is where the checks can be made. Then it refuses unless owui_exposable holds, so an
# Open WebUI without its admin or with an open sign-up is never put on the internet.
app_expose() {
  local work rc=0
  rm -f "$(app_data_dir)/exposed"
  if ! app_compose up -d; then
    log "openwebui: cannot bring the setup stack up before exposing"
    return 1
  fi
  owui_wait_for_api || return 1
  rm -rf "$(app_data_dir)"/.expose.*
  work="$(mktemp -d "$(app_data_dir)/.expose.XXXXXX")" || return 1
  (
    umask 077
    owui_exposable "$work"
  ) || rc=$?
  rm -rf "$work"
  if [ "$rc" -ne 0 ]; then
    log "openwebui: refusing to expose, the onboarding or sign-up is open or unreadable"
    return 1
  fi
  : >"$(app_data_dir)/exposed"
  set_site_mode app
  if ! app_compose up -d; then
    log "openwebui: starting the exposed stack failed"
    # Stop whatever came up, drop the marker (so rc names the setup file again) and show the failed
    # page instead of leaving a half-exposed server.
    app_compose down || true
    rm -f "$(app_data_dir)/exposed"
    set_site_mode failed
    return 1
  fi
}

# Open WebUI's /health must answer over HTTPS on the server's own name with a valid certificate. The
# body is captured first: a pipe into a reader can fail curl with error 23 under pipefail.
app_ready_check() {
  local body
  body="$(curl -fsS --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/health")" || return 1
  [ "$(jq -r '.status // empty' <<<"$body" 2>/dev/null)" = true ]
}

# app_domain_added <domain>: rewrite the address list from the host and /etc/vps-apps/domains, so
# every name stays served, and the CORS origins with it, so the browser's API calls and websocket
# work on every name. Then recreate Open WebUI.
app_domain_added() {
  local env_file line key out="" site_addrs origins
  env_file="$(app_data_dir)/.env"
  site_addrs="$(app_site_addrs)"
  origins="$(owui_cors_origins)"
  while IFS= read -r line || [ -n "$line" ]; do
    key="${line%%=*}"
    case "$key" in
      VA_SITE_ADDRS) line="VA_SITE_ADDRS=\"$site_addrs\"" ;;
      OPENWEBUI_CORS_ORIGINS) line="OPENWEBUI_CORS_ORIGINS=\"$origins\"" ;;
    esac
    out+="$line"$'\n'
  done <"$env_file"
  printf '%s' "$out" | write_atomic "$env_file" 0600
  app_compose up -d
}

# owui_env_set <file> <key> <value>: every line of the key set to the value, the others kept.
owui_env_set() {
  local line out=""
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" != "$2="* ]] || line="$2=$3"
    out+="$line"$'\n'
  done <"$1"
  printf '%s' "$out" >"$1"
}

# owui_db_copy <line>: the database copied inside the data volume, as
# vps-apps-backups/webui-<line>.db, by the running container (OWUI_DB_COPY_PY). Fails, with the
# reason on stderr, unless the copy was made and checked.
owui_db_copy() {
  local out want
  want="$VA_OWUI_DATA_PATH/vps-apps-backups/webui-$1.db"
  if ! out="$(app_compose exec -T openwebui python3 -c "$OWUI_DB_COPY_PY" "$VA_OWUI_DATA_PATH" "$1" 2>&1)" ||
    [ "$(printf '%s' "$out" | tail -n 1 | tr -d '\r')" != "$want" ]; then
    echo "rc update: could not copy the Open WebUI database before the move from the $1 release line, nothing changed: $(printf '%s' "$out" | tail -n 1 | head -c 200)" >&2
    return 1
  fi
}

# owui_running_image: the image the running Open WebUI container was created from, as compose gave
# it: the OPENWEBUI_IMAGE of the .env it was started with, repo@sha256:<digest>, byte for byte
# (compose.yml takes the image from it as it is). Fails when no Open WebUI container runs.
owui_running_image() {
  local id
  id="$(app_compose ps -q openwebui 2>/dev/null | head -n 1)"
  [ -n "$id" ] || return 1
  docker inspect --format '{{.Config.Image}}' "$id" 2>/dev/null
}

# app_update_env <env-file> <out-file>: rc update's hook. Writes to <out-file> what the app .env
# becomes: the image re-resolved from its tag (lib/images.sh), then Open WebUI moved to the newest
# release line of its major the registry has (owui_newest_minor), and never to another major. A tag
# that is not a release line (set by hand) stays as it resolved. <env-file> itself is not written.
# Fails when the image cannot be resolved; a failed lookup of a newer line keeps the line.
# Before a move to another line (not for a patch inside the line), the database is copied
# (owui_db_copy), because a new line migrates it and the migrations only go forward: the copy and
# the old image are the way back. When the copy fails, so does the hook, and nothing changes.
# A move starts only from the release line Open WebUI really runs: the running container must have
# been created from the OPENWEBUI_IMAGE of <env-file>. When it was not (an earlier rc update wrote
# the .env but did not finish, so the database is still the old line's), the line of <env-file> is
# applied again, with no further move and no new copy, and the copy the earlier update made is
# kept. When no Open WebUI container runs, the hook fails: it cannot tell.
app_update_env() {
  local ref image found new line old old_image running
  resolve_env_images "$1" "$2" || return 1
  ref="$(sed -n 's/^OPENWEBUI_IMAGE_REF=//p' "$2" | tail -n 1)"
  image="$(sed -n 's/^OPENWEBUI_IMAGE=//p' "$2" | tail -n 1)"
  [[ "$ref" =~ ^.+:[0-9]+\.[0-9]+$ ]] || return 0
  found="$(owui_newest_minor "$ref" "$image")" || return 0
  new="${found%% *}"
  if [ "$new" != "$ref" ]; then
    old="${ref##*:}"
    old_image="$(sed -n 's/^OPENWEBUI_IMAGE=//p' "$1" | tail -n 1)"
    if ! running="$(owui_running_image)" || [ -z "$running" ]; then
      echo "rc update: Open WebUI is not running, so rc update cannot tell which release line its database is on, nothing changed; start it first, then run rc update again" >&2
      return 1
    fi
    if [ "$running" != "$old_image" ]; then
      echo "rc update: an earlier rc update did not finish: Open WebUI still runs $running, not the OPENWEBUI_IMAGE in $1. The $old release line in $1 is applied again, without a move to a further line and with no new database copy; the copy that update made in vps-apps-backups in the $VA_OWUI_VOLUME volume is kept"
      return 0
    fi
    owui_db_copy "$old" || return 1
    # Done already, whatever comes of the move (a pull that fails): on stderr, which rc update prints
    # in every case. The way back, only once the move happened: on stdout.
    echo "rc update: the Open WebUI database was copied first, to vps-apps-backups/webui-$old.db in the $VA_OWUI_VOLUME volume (/var/lib/docker/volumes/$VA_OWUI_VOLUME/_data/vps-apps-backups/webui-$old.db)" >&2
    echo "rc update: the way back to $old: stop Open WebUI, put the copy vps-apps-backups/webui-$old.db back as webui.db (and remove webui.db-wal and webui.db-shm), set OPENWEBUI_IMAGE_REF=$ref and OPENWEBUI_IMAGE=$old_image in $1, and start it"
    owui_env_set "$2" OPENWEBUI_IMAGE_REF "$new" || return 1
    owui_env_set "$2" OPENWEBUI_IMAGE "${found#* }" || return 1
    line="${new##*:}"
    echo "rc update: Open WebUI moves to the $line release line, the newest of Open WebUI ${line%%.*}.x"
  fi
}
