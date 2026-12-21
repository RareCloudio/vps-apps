#!/usr/bin/env bash
# The "hermes" app: Hermes Agent (https://github.com/NousResearch/hermes-agent, MIT), an AI agent the
# customer talks to from Telegram, Discord or Slack, set up from a page on the server. Sourced by
# install.sh, by rc and by the apply unit, never executed. It implements the hook contract described
# in apps/docker/app.sh.
#
# Why it is locked down: in June 2026 scanners found Hermes web dashboards and API servers open on
# the internet and made the agents plant SSH keys. Upstream says its web app's password login is
# not for the public internet (website/docs/user-guide/features/webapp-auth.md, v1.0.8), and the
# agent runs shell commands by default, so anyone who can talk to it can run commands. So:
#   1. Nothing of Hermes faces the internet. Its container publishes no port and is on a network of
#      its own (agent), with no proxy label; the gateway only connects out, to the AI provider and to
#      the chat platforms. The web app (port 9120) and the OpenAI-compatible API server (8642) are
#      off, and stay off: hermesctl.py, the container's entrypoint, writes the lock-down settings
#      into config.yaml at every start and refuses to start Hermes when a setting turns either one
#      on, lets everyone in, or answers strangers (hermesctl.py, LOCKDOWN and check).
#   2. Only allowed users. Hermes refuses everyone not on a platform's allow-list (default deny,
#      gateway/authz_mixin.py), and with no allow-list it answers nobody, since allow-all stays off.
#      Strangers get no pairing code either (unauthorized_dm_behavior: ignore). The page takes a chat
#      platform only with at least one allowed user id.
#   3. The container is the boundary for the agent's shell: the official image, pinned by digest,
#      without the Docker socket, with no capabilities but the few its init needs to drop to the user
#      hermes (uid 10000) and no new privileges. The image's own init (s6-overlay) must start as root:
#      it sets up the data volume and then runs every Hermes process as hermes (docker/stage2-hook.sh;
#      a non-root --user skips that setup). Its data lives in a named volume, mounted at /opt/data.
#   4. The page (page.py, the shared server page) takes the server's root password, like the runner
#      apps' page. A form becomes one 0600 request in the page's inbox on /run; the root unit
#      vps-apps-hermes-apply (apply.sh) hands it to hermesctl.py inside the agent's container on
#      stdin, which checks it again and saves it through Hermes's own code, then restarts the agent.
#      A secret is never on a command line, in a log, in the status file or on the page.
#   5. Updates: rc update follows the v1 release line (vX.Y.Z tags; Docker Hub has no v1 tag that
#      moves), takes a backup with Hermes's own "hermes backup" before the image changes, and never
#      moves to v2. Hermes's own update check, plugin updates and installs at start are off.
#
# The minimum plan is 1 vCPU, 2 GB RAM and 25 GB of disk: the image is 4.2 GB unpacked, with a
# browser for the agent's web tools, and upstream asks for at least 2 GB of RAM with those tools.

VA_APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=apps/_page-common/page.sh
. "$VA_APP_DIR/../_page-common/page.sh"

# The official image, Docker Hub only (.github/workflows/docker.yml, v1.0.8). Its tags are vX.Y.Z,
# latest and stable; a new server starts from the newest v1 release (hermes_newest).
VA_HERMES_REPO="nousresearch/hermes-agent"
VA_HERMES_IMAGE_REF="$VA_HERMES_REPO:v1.0.8"
# The user the image runs Hermes as (Dockerfile, useradd -u 10000).
VA_HERMES_UID=10000
VA_HERMES_MAX_REQUEST=4096
# The sections a page request may have (rules.py, FIELDS).
VA_HERMES_SECTIONS="provider telegram discord slack remove"

app_data_dir() {
  p /opt/vps-apps-data/hermes
}

hermes_run_dir() {
  p /run/vps-apps-hermes
}

hermes_status_file() {
  printf '%s/status/status.json\n' "$(app_data_dir)"
}

app_compose_files() {
  printf '%s\n' "$VA_APP_DIR/compose.yml"
  if [ -f "$(app_data_dir)/exposed" ]; then
    printf '%s\n' "$VA_APP_DIR/compose.expose.yml"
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

hermes_env_get() {
  sed -n "s/^$2=//p" "$1" | tail -n 1
}

# hermes_env_set <file> <key> <value>: every line of the key set to the value, the others kept.
hermes_env_set() {
  local line out=""
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" != "$2="* ]] || line="$2=$3"
    out+="$line"$'\n'
  done <"$1"
  printf '%s' "$out" >"$1"
}

# hermes_probe_digest <repo:tag>: like resolve_image_digest, but quiet: a tag that does not exist is
# an expected answer here, not an error for the install log.
hermes_probe_digest() {
  local digest
  digest="$(docker buildx imagetools inspect "$1" --format '{{json .Manifest}}' 2>/dev/null | jq -r '.digest' 2>/dev/null)" ||
    return 1
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s@%s\n' "${1%:*}" "$digest"
}

# hermes_newest <repo:v1.Y.Z>: print "<repo:v1.Y'.Z'> <image>", the newest v1 release the registry
# has from this one on, and its digest-pinned image. Docker Hub has no tag that follows the v1 line,
# so the lookup asks for the next patch (v1.Y.Z+1), then the next minor (v1.Y+1.0), and stops at the
# first that does not resolve, after VA_HERMES_PROBES (40) steps at most. Never v2. Fails only when
# the release it starts from cannot be resolved.
hermes_newest() {
  local ref="$1" image repo minor patch found i
  [[ "$ref" =~ ^(.+):v1\.([0-9]+)\.([0-9]+)$ ]] || return 1
  repo="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}" patch="${BASH_REMATCH[3]}"
  image="$(resolve_image_digest "$ref")" || return 1
  for ((i = 0; i < ${VA_HERMES_PROBES:-40}; i++)); do
    if found="$(hermes_probe_digest "$repo:v1.$minor.$((patch + 1))")"; then
      patch=$((patch + 1))
    elif found="$(hermes_probe_digest "$repo:v1.$((minor + 1)).0")"; then
      minor=$((minor + 1)) patch=0
    else
      break
    fi
    ref="$repo:v1.$minor.$patch" image="$found"
  done
  printf '%s %s\n' "$ref" "$image"
}

# hermes_write_status <state> <message> [<settings-json>]: the status the page shows, replaced
# atomically, mode 0644 (the page reads it). state is none, working, done or failed. settings is
# hermesctl.py's describe output, which holds no secret; without it the last settings are kept.
hermes_write_status() {
  local f settings="${3:-}"
  f="$(hermes_status_file)"
  mkdir -p "$(dirname "$f")"
  if [ -z "$settings" ] || ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"$settings"; then
    settings="$(jq -c '.settings // {} | objects' "$f" 2>/dev/null)" || settings=""
    [ -n "$settings" ] || settings='{}'
  fi
  jq -n --arg s "$1" --arg m "$2" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson st "$settings" \
    '{state: $s, message: $m, updated: $t, settings: $st}' | write_atomic "$f" 0644
}

# hermes_prepare_host <page-uid> <page-gid>: what the host keeps for the page and the root unit.
#   - /run/vps-apps-hermes/inbox, the page user's (0700), and /run/vps-apps-hermes/work, root's
#     (0700), made now and at every boot by tmpfiles.d (before Docker starts the page);
#   - the status directory (root, 0755, mounted read-only into the page) with "nothing set up yet";
#   - the path unit and the root service that applies a request, enabled.
# Rewritten whole on every run; an existing status is kept. Every step checks its result, since the
# callers run it inside a condition, where errexit is off.
hermes_prepare_host() {
  local uid="$1" gid="$2" run unit_dir tmpfiles status_dir
  run="$(hermes_run_dir)"
  status_dir="$(dirname "$(hermes_status_file)")"
  if ! { mkdir -p "$run/inbox" "$run/work" "$status_dir" && chmod 0755 "$run" "$status_dir" &&
    chown "$uid:$gid" "$run/inbox" && chmod 0700 "$run/inbox" "$run/work"; }; then
    log "hermes: cannot make the page's inbox and status directories"
    return 1
  fi
  if [ ! -f "$(hermes_status_file)" ]; then
    hermes_write_status none "Nothing is set up yet." || return 1
  fi
  tmpfiles="$(p /etc/tmpfiles.d)"
  unit_dir="$(p /etc/systemd/system)"
  mkdir -p "$tmpfiles" "$unit_dir" || return 1
  write_atomic "$tmpfiles/vps-apps-hermes.conf" 0644 <<CONF || return 1
# vps-apps hermes: the setup page's inbox and the root unit's work directory (tmpfs).
d /run/vps-apps-hermes 0755 root root -
d /run/vps-apps-hermes/inbox 0700 $VA_PAGE_USER $VA_PAGE_USER -
d /run/vps-apps-hermes/work 0700 root root -
CONF
  write_atomic "$unit_dir/vps-apps-hermes-apply.path" 0644 <<UNIT || return 1
[Unit]
Description=vps-apps: a Hermes Agent settings request from the page

[Path]
PathExists=/run/vps-apps-hermes/inbox/request
Unit=vps-apps-hermes-apply.service

[Install]
WantedBy=multi-user.target
UNIT
  # Root on purpose (no User=): it reads the request out of the page's reach and runs docker. TMPDIR
  # keeps anything bash or a tool writes on the tmpfs.
  write_atomic "$unit_dir/vps-apps-hermes-apply.service" 0644 <<UNIT || return 1
[Unit]
Description=vps-apps: apply the Hermes Agent settings from the page's request
After=docker.service

[Service]
Type=oneshot
ExecStart=/bin/bash /opt/vps-apps/current/apps/hermes/apply.sh
Environment=TMPDIR=/run/vps-apps-hermes/work
UMask=0077
TimeoutStartSec=10min
UNIT
  systemctl daemon-reload || return 1
  systemctl enable --now vps-apps-hermes-apply.path
}

# hermes_prepare_page: the page user, the password check (page_auth_prepare) and the host side.
hermes_prepare_page() {
  local uid gid
  page_auth_prepare || return 1
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  hermes_prepare_host "$uid" "$gid"
}

# app_prepare: the page's user and host side, then the .env, created once, mode 0600: the newest v1
# release of Hermes and the page's image, each pinned by digest, the page's user and the site names.
# An existing .env is kept as it is, so a re-run resolves nothing.
app_prepare() {
  local data found page_image uid gid line key out=""
  data="$(app_data_dir)"
  mkdir -p "$data" || return 1
  hermes_prepare_page || return 1
  [ ! -f "$data/.env" ] || return 0
  found="$(hermes_newest "$VA_HERMES_IMAGE_REF")" || return 1
  page_image="$(resolve_image_digest "$VA_PAGE_IMAGE_REF")" || return 1
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  local -A vars=(
    [HERMES_IMAGE]="${found#* }" [HERMES_IMAGE_REF]="${found%% *}"
    [PAGE_IMAGE]="$page_image" [PAGE_IMAGE_REF]="$VA_PAGE_IMAGE_REF" [PAGE_UID]="$uid" [PAGE_GID]="$gid"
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

# app_up_setup: the agent and the page, the page without exposure. The agent starts with nothing to
# talk to until the page sets a provider and a chat platform.
app_up_setup() {
  app_compose up -d
}

# app_create_admin <password-file>: the page's login is the server's root password, so there is no
# account to make. The install password's hash is kept for a server whose root has no password
# (page_set_install_password).
app_create_admin() {
  page_set_install_password "$1"
}

hermes_page_exec() {
  app_compose exec -T page "$@"
}

# hermes_ctl <command>: hermesctl.py <command> in a container of its own from the agent's image, as
# the user hermes, with the agent's data volume, whether or not the agent runs. stdin is passed on
# (apply reads its request there).
hermes_ctl() {
  app_compose run --rm --no-deps -T --user "$VA_HERMES_UID:$VA_HERMES_UID" -e HOME=/opt/data \
    --entrypoint /opt/hermes/.venv/bin/python hermes -I /opt/vps-apps/hermesctl.py "$1"
}

# hermes_running: the agent's container runs.
hermes_running() {
  [ -n "$(app_compose ps --status running -q hermes 2>/dev/null)" ]
}

# app_expose: as the runner apps: the password check must answer, the page, asked in its own
# container, must answer a request without a session with the login and nothing else; only then the
# marker and the caddy labels. The agent itself is never exposed: compose.expose.yml names the page
# only.
app_expose() {
  if ! page_auth_ready; then
    log "hermes: refusing to expose, the password check does not answer"
    return 1
  fi
  rm -f "$(app_data_dir)/exposed"
  if ! app_compose up -d; then
    log "hermes: cannot bring the setup stack up before exposing"
    return 1
  fi
  if ! page_retry page_login_enforced_inside hermes_page_exec ""; then
    log "hermes: refusing to expose, the page does not enforce its login or the password check does not answer"
    return 1
  fi
  : >"$(app_data_dir)/exposed"
  set_site_mode app
  if ! app_compose up -d; then
    log "hermes: starting the exposed stack failed"
    app_compose down || true
    rm -f "$(app_data_dir)/exposed"
    set_site_mode failed
    return 1
  fi
}

# app_ready_check: over HTTPS on the server's own name, the page answers /healthz and shows a
# visitor without a session the login and nothing else, the password check answers, and the agent's
# container runs.
app_ready_check() {
  local body
  body="$(curl -fsS --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/healthz")" || return 1
  [ "$body" = ok ] || return 1
  page_login_enforced_https "" || return 1
  hermes_running
}

# app_domain_added <domain>: rewrite the address list from the host and /etc/vps-apps/domains and
# recreate the page with the new labels.
app_domain_added() {
  local env_file line out=""
  env_file="$(app_data_dir)/.env"
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" != VA_SITE_ADDRS=* ]] || line="VA_SITE_ADDRS=\"$(app_site_addrs)\""
    out+="$line"$'\n'
  done <"$env_file"
  printf '%s' "$out" | write_atomic "$env_file" 0600
  app_compose up -d
}

# hermes_backup: "hermes backup" as the user hermes, from the image the agent runs now, with its
# data volume: a zip of the whole of /opt/data (settings, secrets, sessions, skills) in /opt/data
# itself (hermes-backup-<time>.zip, mode 0600), the newest three kept (-k 3). Restore with
# "hermes import <zip>" (website/docs/user-guide/backup-and-transfer.md).
hermes_backup() {
  app_compose run --rm --no-deps -T --user "$VA_HERMES_UID:$VA_HERMES_UID" -e HOME=/opt/data \
    --entrypoint /opt/hermes/.venv/bin/hermes hermes backup -k 3 </dev/null >/dev/null 2>&1
}

# app_update_env <env-file> <out-file>: rc update's hook. Every image re-resolved from its tag
# (lib/images.sh), then the newest v1 release of Hermes from the one the .env names (hermes_newest).
# When Hermes's image changes, its backup is taken first, from the image it runs now: a backup that
# fails refuses the update, so nothing changes. Says what it did on stdout. A tag that is not a v1
# release (set by hand) stays as it resolved, and is never moved to another major.
app_update_env() {
  local ref found cur new
  resolve_env_images "$1" "$2" || return 1
  ref="$(hermes_env_get "$2" HERMES_IMAGE_REF)"
  if [[ "$ref" =~ ^.+:v1\.[0-9]+\.[0-9]+$ ]]; then
    found="$(hermes_newest "$ref")" || return 1
    hermes_env_set "$2" HERMES_IMAGE_REF "${found%% *}" || return 1
    hermes_env_set "$2" HERMES_IMAGE "${found#* }" || return 1
  fi
  cur="$(hermes_env_get "$1" HERMES_IMAGE)"
  new="$(hermes_env_get "$2" HERMES_IMAGE)"
  [ "$new" != "$cur" ] || return 0
  if ! hermes_backup; then
    echo "rc update: Hermes Agent's backup (hermes backup) failed, so its image stays as it is; rc logs hermes says why" >&2
    return 1
  fi
  echo "rc update: Hermes Agent moves to $(hermes_env_get "$2" HERMES_IMAGE_REF); its data was backed up first, to /opt/data/hermes-backup-<time>.zip in its volume (the newest three are kept)"
}

# app_update_host: rc update's first hook: the page's host side and the apply unit, as this code
# writes them.
app_update_host() {
  hermes_prepare_page
}

# app_update_check: rc update's last hook: the page's login proven over HTTPS (page_retry, while the
# proxy reads the new labels). When it cannot be proven, the page is stopped, so it stays closed.
app_update_check() {
  page_retry app_ready_check && return 0
  log "hermes: the page login cannot be proven after rc update, or the agent does not run; the page is stopped"
  app_compose stop page || true
  return 1
}

# app_restart_check: rc restart waits for the page and the agent, as app_ready_check.
app_restart_check() {
  app_ready_check
}

# app_status: rc status's last lines: what the page last read from the agent.
app_status() {
  local f
  f="$(hermes_status_file)"
  [ -r "$f" ] || return 0
  jq -r '
    (.settings.provider // {}) as $p
    | "Hermes Agent: " + (if ($p.model // "") != "" then "model " + $p.model + " (" + ($p.name // "") + ")" else "no AI provider set" end),
      ((.settings.platforms // {}) | to_entries[]
        | select(.value | to_entries | map(select(.key | endswith("_set")) | .value) | any)
        | "  " + .key + ": " + ((.value.allowed_users // []) | length | tostring) + " allowed user(s)")' "$f" 2>/dev/null || true
}

# hermes_setup: rc hermes setup. Hermes's own interactive setup in a container of its own as the user
# hermes, then the lock-down settings again and the check (the setup may turn on what this app keeps
# off), then the agent restarted and the page's status read again.
hermes_setup() {
  local rc=0
  app_compose run --rm --no-deps --user "$VA_HERMES_UID:$VA_HERMES_UID" -e HOME=/opt/data \
    --entrypoint /opt/hermes/.venv/bin/hermes hermes setup || rc=$?
  hermes_ctl harden </dev/null || return 1
  if ! hermes_ctl check </dev/null; then
    echo "rc hermes setup: Hermes Agent will not start with these settings (see above). Run rc hermes setup again" >&2
    rc=1
  fi
  app_compose restart hermes || rc=1
  hermes_refresh_status "Changed over SSH (rc hermes setup)."
  return "$rc"
}

# hermes_refresh_status <message>: the status written again from what the agent's settings are now.
hermes_refresh_status() {
  local settings
  settings="$(hermes_ctl describe </dev/null 2>/dev/null)" || settings=""
  hermes_write_status "done" "$1" "$settings"
}

# --- A request from the page (the root unit, apply.sh) ---------------------------------------------

hermes_say() {
  printf 'hermes: %s\n' "$*"
}

# hermes_take_request: the page's request, moved out of the inbox into the root-only work directory
# (a rename, so the page cannot change it afterwards) as HERMES_REQUEST_FILE, and checked to be what
# the page writes: a regular file of the page user with one link and at most VA_HERMES_MAX_REQUEST
# bytes. 1 when there is none; 2 when there was one that cannot be used (it is deleted). A symlink or
# a hard link the page planted is moved and deleted, never followed.
hermes_take_request() {
  local inbox work req info uid type owner links size
  inbox="$(hermes_run_dir)/inbox/request"
  work="$(hermes_run_dir)/work"
  req="$work/request"
  HERMES_REQUEST_FILE=""
  [ -e "$inbox" ] || [ -L "$inbox" ] || return 1
  if ! { mkdir -p "$work" && chmod 0700 "$work"; }; then
    return 2
  fi
  rm -rf -- "$req"
  if ! mv -fT -- "$inbox" "$req" 2>/dev/null; then
    rm -rf -- "$inbox"
    return 2
  fi
  uid="$(hermes_env_get "$(app_data_dir)/.env" PAGE_UID)"
  info="$(stat -c '%F|%u|%h|%s' -- "$req" 2>/dev/null)" || info=""
  IFS='|' read -r type owner links size <<<"$info"
  if [ "$type" != "regular file" ] || [ -z "$uid" ] || [ "$owner" != "$uid" ] || [ "$links" != 1 ] ||
    ! [[ "$size" =~ ^[0-9]+$ ]] || [ "$size" -gt "$VA_HERMES_MAX_REQUEST" ]; then
    rm -rf -- "$req"
    return 2
  fi
  HERMES_REQUEST_FILE="$req"
}

# hermes_request_section: the request's section when the file is a JSON object whose section is one
# this app has; hermesctl.py checks everything else. jq reads the file by its path: no secret on
# any command line.
hermes_request_section() {
  local s
  # shellcheck disable=SC2016 # a jq program, not shell
  s="$(jq -er 'if type == "object" and (.section | type) == "string" then .section else error("bad") end' \
    "$HERMES_REQUEST_FILE" 2>/dev/null)" || return 1
  [[ " $VA_HERMES_SECTIONS " == *" $s "* ]] || return 1
  printf '%s\n' "$s"
}

# hermes_message <output-file>: the one line hermesctl.py wrote for the page ("hermesctl: ..."), at
# most 300 characters; nothing else of the output, which is never logged or shown.
hermes_message() {
  local line
  line="$(sed -n 's/^hermesctl: //p' "$1" | tail -n 1)"
  line="${line//[^[:print:]]/}"
  printf '%s' "${line:0:300}"
}

# hermes_handle_request: one run of the apply unit. One run at a time (flock on fd 8, open only for
# the call), however the unit was started.
hermes_handle_request() {
  local work
  work="$(hermes_run_dir)/work"
  if ! { mkdir -p "$work" && chmod 0700 "$work"; }; then
    return 1
  fi
  hermes_handle_locked 8>"$work/.lock"
}

hermes_handle_locked() {
  local rc=0 section out msg settings
  flock -w 300 8 || return 1
  hermes_take_request || rc=$?
  case "$rc" in
    1) return 0 ;;
    2)
      hermes_say "a request that is not a regular file of the page user was dropped"
      hermes_write_status failed "The request could not be read. Send the form again."
      return 1
      ;;
  esac
  if ! section="$(hermes_request_section)"; then
    rm -f -- "$HERMES_REQUEST_FILE"
    hermes_say "a request that is not one of the page's was dropped"
    hermes_write_status failed "The request is not valid. Send the form again."
    return 1
  fi
  hermes_write_status working "Applying the $section settings."
  hermes_say "applying the $section settings"
  out="$(hermes_run_dir)/work/out"
  hermes_ctl apply <"$HERMES_REQUEST_FILE" >"$out" 2>&1 || rc=$?
  rm -f -- "$HERMES_REQUEST_FILE"
  msg="$(hermes_message "$out")"
  rm -f -- "$out"
  settings="$(hermes_ctl describe </dev/null 2>/dev/null)" || settings=""
  if [ "$rc" -ne 0 ]; then
    hermes_say "the $section settings were not applied (exit $rc)"
    hermes_write_status failed "${msg:-The settings could not be saved. Details: journalctl -u vps-apps-hermes-apply}" "$settings"
    return 1
  fi
  if ! app_compose restart hermes >/dev/null 2>&1; then
    hermes_say "the $section settings were saved, the agent did not restart"
    hermes_write_status failed "${msg:-Saved.} The agent did not restart: rc status and rc logs hermes say why." "$settings"
    return 1
  fi
  hermes_say "the $section settings were applied and the agent restarted"
  hermes_write_status "done" "${msg:-Saved.} The agent restarted with it." "$settings"
}

# hermes_finish_interrupted: apply.sh's exit trap. A run that died while the status said "working"
# says so, so the page does not wait for ever.
hermes_finish_interrupted() {
  local state
  state="$(jq -r '.state // ""' "$(hermes_status_file)" 2>/dev/null)" || return 0
  if [ "$state" = working ]; then
    hermes_write_status failed "Applying the settings was interrupted. Send the form again."
  fi
}
