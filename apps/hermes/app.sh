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
#      its own (agent, the bridge vps-hermes0), with no proxy label; it accepts no incoming
#      connection and only connects out: to the AI provider, the chat platforms, and the web pages
#      and services its tools use. The host firewall fences that bridge
#      (fenced_bridges, base/50-firewall.sh): the agent reaches no port of the host itself (its SSH,
#      the page, Docker's published ports), no link-local address, so not the cloud's metadata
#      service at 169.254.169.254 either (DNS there stays open, for the clouds that serve it there),
#      and no interface but the external one (no VPN, WireGuard or private network).
#      The web app (port 9120) and the OpenAI-compatible API server (8642) are off, and stay off:
#      hermesctl.py, the container's entrypoint, writes the lock-down settings into config.yaml at
#      every start and refuses to start Hermes when a setting turns either one on, lets everyone
#      in, answers strangers, or turns on a way in Hermes does not check against an allow-list (the
#      relay, A2A, a trusted_inbound plugin platform). It reads the settings twice: config.yaml and .env as written, every
#      spelling of a key it knows of (top level, gateway, platforms, a platform's extra, a
#      top-level platform block, the environment), and the settings as Hermes's own loader
#      resolves them (gateway.config.load_gateway_config), for every platform, in every profile
#      (hermesctl.py, LOCKDOWN and check). What it does not judge is who the customer chose to let
#      in: the users on an allow-list, Discord roles, a pairing an operator approved over SSH.
#   2. Only allowed users. Hermes refuses everyone not on a platform's allow-list (default deny,
#      gateway/authz_mixin.py), and with no allow-list it answers nobody, since allow-all stays off.
#      Strangers get no pairing code either (unauthorized_dm_behavior: ignore). The page takes a chat
#      platform only with at least one allowed user id.
#   3. The container is the boundary for the agent's shell: the official image, pinned by digest,
#      without the Docker socket, with no capabilities but the few its init needs to drop to the user
#      hermes (uid 10000) and no new privileges. The image's own init (s6-overlay) must start as root:
#      it sets up the data volume and then runs every Hermes process as hermes (docker/stage2-hook.sh;
#      a non-root --user skips that setup). Its data lives in a named volume, mounted at /opt/data.
#      It may use the server's RAM but 512 MB (HERMES_MEM_LIMIT) and 1024 processes, with 1 GB of
#      /dev/shm for its browser (compose.yml says why).
#   4. The page (page.py, the shared server page) takes the server's root password, like the runner
#      apps' page. A form becomes one 0600 request in the page's inbox on /run; the root unit
#      vps-apps-hermes-apply (apply.sh) hands it to hermesctl.py in the agent's running container
#      (docker exec, as hermes) on stdin, which checks it again and saves it through Hermes's own
#      code, then restarts the agent. The settings are checked before the agent restarts, the agent
#      is waited for until its start guard passed, and after a chat platform's change the page says
#      whether Hermes connected it (the gateway's own record, never its words). A secret is never on
#      a command line, in a log, in the status file or on the page.
#      A start guard that refuses says why in the container's /opt/vps-apps-state/guard, and waits a
#      few minutes before Docker starts it again: rc restart stops waiting and says why, rc status
#      says why too.
#   5. Updates: rc update follows the v1 release line (the highest vX.Y.Z tag Docker Hub lists;
#      it has no v1 tag that moves), takes a backup with Hermes's own "hermes backup" before the
#      image changes, checks the new release against the agent's own settings before the agent
#      restarts (and stays on the old one when it does not pass, skipping that release until a newer
#      one is out, while rc update goes on with the rest), and never moves to v2 on its own.
#      Hermes's own update check, plugin updates and installs at start are off.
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
# The agent network's bridge (compose.yml, networks.agent), fenced by the host firewall.
VA_HERMES_BRIDGE=vps-hermes0
# What the host and the page keep of the RAM; the agent gets the rest, at least VA_HERMES_MIN_MEM_MB.
VA_HERMES_HOST_MEM_MB=512
VA_HERMES_MIN_MEM_MB=256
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

# hermes_env_set <file> <key> <value> [<key> <value>...]: every line of each key set to its value,
# the others kept, the file replaced whole in one write (write_atomic), mode 0600, so a reader
# never sees one key changed and the next one not. Fails on an odd count of key and value.
hermes_env_set() {
  local file="$1" line out="" i
  shift
  [ $# -gt 0 ] && [ $(($# % 2)) -eq 0 ] || return 1
  local -a kv=("$@")
  while IFS= read -r line || [ -n "$line" ]; do
    for ((i = 0; i < ${#kv[@]}; i += 2)); do
      [[ "$line" != "${kv[i]}="* ]] || line="${kv[i]}=${kv[i + 1]}"
    done
    out+="$line"$'\n'
  done <"$file" || return 1
  printf '%s' "$out" | write_atomic "$file" 0600
}

# hermes_tags <repo>: the tags of the repository whose name has "v1." in it, one per line, from
# Docker Hub's tags API, every page (VA_HERMES_TAG_PAGES, 10, of 100 at most). Fails when a page
# cannot be read or is not the API's answer, or a next page is not on Docker Hub.
hermes_tags() {
  local url="https://hub.docker.com/v2/repositories/$1/tags?page_size=100&name=v1." page i
  for ((i = 0; i < ${VA_HERMES_TAG_PAGES:-10}; i++)); do
    page="$(curl -fsS --max-time 20 "$url" 2>/dev/null)" || return 1
    # shellcheck disable=SC2016 # a jq program, not shell
    jq -r 'if (.results | type) == "array" then .results[].name | strings else error("not the tags API") end' \
      <<<"$page" 2>/dev/null || return 1
    url="$(jq -r '.next // "" | strings' <<<"$page" 2>/dev/null)" || return 1
    [ -n "$url" ] || return 0
    [[ "$url" == https://hub.docker.com/v2/* ]] || return 1
  done
}

# hermes_newest <repo:v1.Y.Z>: print "<repo:v1.Y'.Z'> <image>", the highest v1 release Docker Hub
# lists (a vX.Y.Z tag, so no pre-release, latest or stable), never lower than the one given, and
# its digest-pinned image. Docker Hub has no tag that follows the v1 line. When the releases cannot
# be listed, or the highest one cannot be resolved, it stays at the one given and says so on stderr.
# Never v2. Fails only when the release it stays at cannot be resolved.
hermes_newest() {
  local ref="$1" repo best tags image
  [[ "$ref" =~ ^(.+):(v1\.[0-9]+\.[0-9]+)$ ]] || return 1
  repo="${BASH_REMATCH[1]}" best="${BASH_REMATCH[2]}"
  if tags="$(hermes_tags "$repo")"; then
    best="$(printf '%s\n%s\n' "$best" "$tags" | grep -xE 'v1\.[0-9]+\.[0-9]+' | sort -t. -k2,2n -k3,3n | tail -n 1)"
  else
    echo "hermes: could not list Hermes Agent's releases on Docker Hub, so it stays at $ref" >&2
  fi
  if [ "$repo:$best" != "$ref" ] && ! image="$(resolve_image_digest "$repo:$best" 2>/dev/null)"; then
    echo "hermes: Hermes Agent's release $repo:$best cannot be resolved, so it stays at $ref" >&2
    best="${ref##*:}"
  fi
  if [ "$repo:$best" = "$ref" ]; then
    image="$(resolve_image_digest "$ref")" || return 1
  fi
  printf '%s:%s %s\n' "$repo" "$best" "$image"
}

# hermes_mem_limit: the agent's memory limit for compose ("<n>m"): the server's RAM less
# VA_HERMES_HOST_MEM_MB, at least VA_HERMES_MIN_MEM_MB. Fails when the RAM cannot be read.
hermes_mem_limit() {
  local kb mb
  kb="$(awk '$1 == "MemTotal:" { print $2 }' "$(p /proc/meminfo)" 2>/dev/null)"
  [[ "$kb" =~ ^[0-9]+$ ]] || return 1
  mb=$((kb / 1024 - VA_HERMES_HOST_MEM_MB))
  [ "$mb" -ge "$VA_HERMES_MIN_MEM_MB" ] || mb="$VA_HERMES_MIN_MEM_MB"
  printf '%sm\n' "$mb"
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

# hermes_prepare_page: the page user, the password check (page_auth_prepare), the host side, and the
# agent's bridge fenced by the host firewall (fence_bridge, then the rules written and loaded again;
# they are kept across reboots and Docker restarts as every rule of base/50-firewall.sh).
hermes_prepare_page() {
  local uid gid
  page_auth_prepare || return 1
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  hermes_prepare_host "$uid" "$gid" || return 1
  if ! fence_bridge "$VA_HERMES_BRIDGE" || ! firewall_apply; then
    log "hermes: cannot fence the agent's network ($VA_HERMES_BRIDGE) in the host firewall"
    return 1
  fi
}

# app_prepare: the page's user and host side, then the .env, created once, mode 0600: the newest v1
# release of Hermes and the page's image, each pinned by digest, the page's user, the site names and
# the agent's memory limit. An existing .env is kept as it is, so a re-run resolves nothing.
app_prepare() {
  local data found page_image uid gid mem line key out=""
  data="$(app_data_dir)"
  mkdir -p "$data" || return 1
  hermes_prepare_page || return 1
  [ ! -f "$data/.env" ] || return 0
  mem="$(hermes_mem_limit)" || return 1
  found="$(hermes_newest "$VA_HERMES_IMAGE_REF")" || return 1
  page_image="$(resolve_image_digest "$VA_PAGE_IMAGE_REF")" || return 1
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  local -A vars=(
    [HERMES_IMAGE]="${found#* }" [HERMES_IMAGE_REF]="${found%% *}"
    [PAGE_IMAGE]="$page_image" [PAGE_IMAGE_REF]="$VA_PAGE_IMAGE_REF" [PAGE_UID]="$uid" [PAGE_GID]="$gid"
    [VA_SITE_ADDRS]="$(app_site_addrs)" [HERMES_MEM_LIMIT]="$mem"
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

# hermes_ctl <command>: hermesctl.py <command> as the user hermes, in the agent's running container
# (docker exec), or, when it is down, in a container of its own from the agent's image with its data
# volume. stdin is passed on (apply reads its request there). In the running agent it starts in
# seconds and needs no second copy of the agent in memory; the agent already holds every secret it
# would read.
hermes_ctl() {
  if hermes_running; then
    app_compose exec -T --user "$VA_HERMES_UID:$VA_HERMES_UID" -e HOME=/opt/data hermes \
      /opt/hermes/.venv/bin/python -I /opt/vps-apps/hermesctl.py "$1"
  else
    hermes_ctl_image "$1"
  fi
}

# hermes_ctl_image <command>: hermesctl.py <command> in a container of its own from the image the
# .env names now, as the user hermes, with the agent's data volume (rc update checks a new release
# so, before the agent runs it).
hermes_ctl_image() {
  app_compose run --rm --no-deps -T --user "$VA_HERMES_UID:$VA_HERMES_UID" -e HOME=/opt/data \
    --entrypoint /opt/hermes/.venv/bin/python hermes -I /opt/vps-apps/hermesctl.py "$1"
}

# hermes_guard_state: the start guard's state (hermesctl.py, start): checking, passed, or refused and
# its reasons, one a line. Fails when the agent's container does not run.
hermes_guard_state() {
  app_compose exec -T hermes cat /opt/vps-apps-state/guard 2>/dev/null
}

# hermes_refusal <guard-state>: the refusal's reasons as rc says them.
hermes_refusal() {
  echo "Hermes Agent does not start with its settings; change them (rc hermes setup, or the server page), then run rc restart:"
  printf '%s\n' "$1" | sed -n '2,$s/^/  - /p'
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
# start guard passed (its container running alone says nothing: the guard checks for about 15 s).
app_ready_check() {
  local body
  body="$(curl -fsS --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/healthz")" || return 1
  [ "$body" = ok ] || return 1
  page_login_enforced_https "" || return 1
  [ "$(hermes_guard_state | head -n 1)" = passed ]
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
# "hermes import <zip>" (website/docs/user-guide/backup-and-transfer.md). What it says (counts,
# paths and an error, never a file's content: hermes_cli/backup.py, run_backup) goes to the install
# log, its last 20 lines.
hermes_backup() {
  local out rc=0
  out="$(app_compose run --rm --no-deps -T --user "$VA_HERMES_UID:$VA_HERMES_UID" -e HOME=/opt/data \
    --entrypoint /opt/hermes/.venv/bin/hermes hermes backup -k 3 </dev/null 2>&1)" || rc=$?
  out="$(printf '%s\n' "$out" | tr -cd '[:print:]\n' | grep . | tail -n 20 | tr '\n' ' ')"
  if [ "$rc" -ne 0 ]; then
    log "hermes: hermes backup failed (exit $rc): ${out% }"
    return 1
  fi
  log "hermes: hermes backup: ${out% }"
}

hermes_update_record() {
  printf '%s/update-previous\n' "$(app_data_dir)"
}

# hermes_rejected_record: the release app_update_config refused on this server (its image, pinned
# by digest, and its tag), so app_update_env does not move to it again; a newer one is tried.
hermes_rejected_record() {
  printf '%s/rejected-release\n' "$(app_data_dir)"
}

# app_update_env <env-file> <out-file>: rc update's hook. Every image re-resolved from its tag
# (lib/images.sh), then the newest v1 release of Hermes from the one the .env names (hermes_newest).
# When Hermes's image changes, its backup is taken first, from the image it runs now: a backup that
# fails refuses the update, so nothing changes. Then the image it replaces is recorded for
# app_update_config (hermes_update_record, root's only). A release app_update_config refused here
# before (hermes_rejected_record, the same image) is not moved to again: Hermes stays where it is
# until a newer release is out. Says what it did on stdout. A tag that is not a v1 release (latest
# or stable, set by hand) is re-resolved as it is, so it follows that tag, to v2 too;
# app_update_config checks whatever it brings.
app_update_env() {
  local ref found cur new record rejected
  record="$(hermes_update_record)"
  rejected="$(hermes_rejected_record)"
  rm -f -- "$record"
  resolve_env_images "$1" "$2" || return 1
  ref="$(hermes_env_get "$2" HERMES_IMAGE_REF)"
  if [[ "$ref" =~ ^.+:v1\.[0-9]+\.[0-9]+$ ]]; then
    found="$(hermes_newest "$ref")" || return 1
    hermes_env_set "$2" HERMES_IMAGE_REF "${found%% *}" HERMES_IMAGE "${found#* }" || return 1
  fi
  cur="$(hermes_env_get "$1" HERMES_IMAGE)"
  new="$(hermes_env_get "$2" HERMES_IMAGE)"
  [ "$new" != "$cur" ] || return 0
  if [ -f "$rejected" ] && [ "$new" = "$(hermes_env_get "$rejected" HERMES_IMAGE)" ]; then
    echo "rc update: Hermes Agent's release $(hermes_env_get "$2" HERMES_IMAGE_REF) did not pass its check on this server before, so it stays on $(hermes_env_get "$1" HERMES_IMAGE_REF) until a newer release is out"
    hermes_env_set "$2" HERMES_IMAGE "$cur" HERMES_IMAGE_REF "$(hermes_env_get "$1" HERMES_IMAGE_REF)" || return 1
    return 0
  fi
  if ! hermes_backup; then
    echo "rc update: Hermes Agent's backup (hermes backup) failed, so its image stays as it is; what it said is in $(p /var/log/vps-apps-install.log)" >&2
    return 1
  fi
  printf 'HERMES_IMAGE=%s\nHERMES_IMAGE_REF=%s\nHERMES_IMAGE_NEW=%s\n' "$cur" "$(hermes_env_get "$1" HERMES_IMAGE_REF)" "$new" |
    write_atomic "$record" 0600 || return 1
  echo "rc update: Hermes Agent moves to $(hermes_env_get "$2" HERMES_IMAGE_REF); its data was backed up first, to /opt/data/hermes-backup-<time>.zip in its volume (the newest three are kept)"
}

# app_update_config: rc update's hook once the new images are pulled, before anything restarts. When
# app_update_env moved Hermes to a new image (its record names the image the .env names now), the
# check and the settings the page shows run in throwaway containers of the new image with the
# agent's own volume, then, once both pass, the lock-down (which writes config.yaml). When one fails:
#   - the .env gets the image it replaced back, so the agent keeps running the old image and a later
#     start uses it too;
#   - the new release is remembered (hermes_rejected_record), so rc update does not try it again;
#   - what the check said goes to the install log (the reasons name settings, never a value);
#   - it returns 3: rc update goes on with everything else and fails at the end with its message.
# A record that names another image (an update that stopped before the .env changed) is dropped.
app_update_config() {
  local record env new new_ref old old_ref said="" ok=no
  record="$(hermes_update_record)"
  env="$(app_data_dir)/.env"
  [ -f "$record" ] || return 0
  new="$(hermes_env_get "$env" HERMES_IMAGE)"
  if [ "$(hermes_env_get "$record" HERMES_IMAGE_NEW)" != "$new" ]; then
    rm -f -- "$record"
    return 0
  fi
  if said="$(hermes_ctl_image check </dev/null 2>&1)" &&
    hermes_ctl_image describe </dev/null 2>/dev/null | jq -e 'type == "object"' >/dev/null 2>&1 &&
    hermes_ctl_image harden </dev/null >/dev/null 2>&1; then
    ok=yes
  fi
  if [ "$ok" = yes ]; then
    rm -f -- "$record" "$(hermes_rejected_record)"
    return 0
  fi
  old="$(hermes_env_get "$record" HERMES_IMAGE)"
  old_ref="$(hermes_env_get "$record" HERMES_IMAGE_REF)"
  new_ref="$(hermes_env_get "$env" HERMES_IMAGE_REF)"
  if [ -z "$old" ] || ! hermes_env_set "$env" HERMES_IMAGE "$old" HERMES_IMAGE_REF "$old_ref"; then
    echo "rc update: Hermes Agent's new release $new_ref does not pass its check with this server's settings, and the image it replaced could not be put back in $env" >&2
    return 1
  fi
  rm -f -- "$record"
  printf 'HERMES_IMAGE=%s\nHERMES_IMAGE_REF=%s\n' "$new" "$new_ref" | write_atomic "$(hermes_rejected_record)" 0600 || true
  said="$(printf '%s\n' "$said" | grep '^vps-apps: ' | tr -cd '[:print:]\n' | tail -n 20 | tr '\n' ' ')"
  log "hermes: the new release $new_ref did not pass: ${said:-hermesctl.py check, describe or harden failed}; back on $old_ref"
  echo "rc update: Hermes Agent's new release $new_ref does not pass its check with this server's settings, so it stays on $old_ref; rc update tries it again only once a newer release is out. What the check said is in $(p /var/log/vps-apps-install.log)" >&2
  return 3
}

# app_fill_env <env-file>: rc update's hook for a server installed before the agent had a memory
# limit: HERMES_MEM_LIMIT added, from the server's RAM, when missing. Every other line is kept.
app_fill_env() {
  local mem
  ! grep -q '^HERMES_MEM_LIMIT=' "$1" || return 0
  mem="$(hermes_mem_limit)" || return 1
  {
    cat "$1"
    [ -z "$(tail -c 1 "$1")" ] || printf '\n'
    printf 'HERMES_MEM_LIMIT=%s\n' "$mem"
  } | write_atomic "$1" 0600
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

# app_restart_check: rc restart waits for the page and the agent, as app_ready_check; a start guard
# that refused ends the wait at once (3), with its reasons.
app_restart_check() {
  local g
  g="$(hermes_guard_state)" || g=""
  if [ "$(head -n 1 <<<"$g")" = refused ]; then
    echo "rc restart: $(hermes_refusal "$g")" >&2
    return 3
  fi
  app_ready_check
}

# app_status: rc status's last lines: the agent's settings and whether the gateway connected each chat
# platform, asked of the running agent once its start guard passed, else what the page last read
# (without connections); and why the agent does not start, when its guard refused.
app_status() {
  local f g settings=""
  f="$(hermes_status_file)"
  g="$(hermes_guard_state)" || g=""
  if [ "$(head -n 1 <<<"$g")" = passed ]; then
    settings="$(hermes_ctl describe </dev/null 2>/dev/null)" || settings=""
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$settings" || settings=""
  fi
  if [ -z "$settings" ] && [ -r "$f" ]; then
    settings="$(jq -c '.settings // {} | del(.connections)' "$f" 2>/dev/null)" || settings=""
  fi
  if [ -n "$settings" ]; then
    # shellcheck disable=SC2016 # a jq program, not shell
    jq -r '
      (.provider // {}) as $p | (.connections // {}) as $c
      | "Hermes Agent: " + (if ($p.model // "") != "" then "model " + $p.model + " (" + ($p.name // "") + ")" else "no AI provider set" end),
        ((.platforms // {}) | to_entries[]
          | select(.value | to_entries | map(select(.key | endswith("_set")) | .value) | any)
          | "  " + .key + ": " + ((.value.allowed_users // []) | length | tostring) + " allowed user(s)"
            + (($c[.key] // {}) as $k
               | if $k.state == "connected" then ", connected"
                 elif $k.state == "connecting" then ", connecting"
                 elif $k.state == "retrying" then ", not connected yet, retrying"
                 elif $k.state == "failed" and $k.reason == "token" then ", could not connect: the token was refused"
                 elif $k.state == "failed" and $k.reason == "missing" then ", could not connect: a token it needs is not saved"
                 elif $k.state == "failed" then ", could not connect (rc logs hermes says why)"
                 else "" end))' <<<"$settings" 2>/dev/null || true
  fi
  if [ "$(head -n 1 <<<"$g")" = refused ]; then
    hermes_refusal "$g"
  fi
}

# hermes_setup: rc hermes setup. Hermes's own interactive setup in a container of its own as the user
# hermes, then the lock-down settings again and the check (the setup may turn on what this app keeps
# off, as WhatsApp's pairing default), then the agent restarted and the page's status read again.
# Settings the check refuses are not restarted into: the agent keeps running with the ones it had,
# the check's lines say what to change, and the page shows the failure.
hermes_setup() {
  local rc=0
  app_compose run --rm --no-deps --user "$VA_HERMES_UID:$VA_HERMES_UID" -e HOME=/opt/data \
    --entrypoint /opt/hermes/.venv/bin/hermes hermes setup || rc=$?
  hermes_ctl harden </dev/null || return 1
  if ! hermes_ctl check </dev/null; then
    echo "rc hermes setup: Hermes Agent would not start with these settings, so it was not restarted and keeps running with the ones it had. The lines above say which setting to change and to what; run rc hermes setup again and change it there. Until then it would not start after a reboot either." >&2
    hermes_write_status failed "Changed over SSH (rc hermes setup), to settings Hermes Agent would not start with; it keeps running with the ones before." \
      "$(hermes_ctl describe </dev/null 2>/dev/null)"
    return 1
  fi
  hermes_restart_agent || rc=$?
  if [ "$rc" -eq 3 ]; then
    echo "rc hermes setup: $(hermes_refusal "refused"$'\n'"$HERMES_REFUSED")" >&2
    rc=1
  elif [ "$rc" -ne 0 ]; then
    echo "rc hermes setup: Hermes Agent did not keep running after its restart: rc logs hermes says why" >&2
    rc=1
  fi
  hermes_refresh_status "Changed over SSH (rc hermes setup)."
  return "$rc"
}

# hermes_agent_state: "<running> <restarting> <restart count>" of the agent's container.
hermes_agent_state() {
  local id
  id="$(app_compose ps -q hermes 2>/dev/null | head -n 1)"
  [ -n "$id" ] || return 1
  docker inspect --format '{{.State.Running}} {{.State.Restarting}} {{.RestartCount}}' "$id" 2>/dev/null
}

# hermes_restart_agent: the agent restarted, its start guard waited for (VA_HERMES_START_TRIES checks,
# 60, every VA_HERMES_POLL seconds, 3) until it passed, then, VA_HERMES_SETTLE seconds (10) later,
# its container still running and not restarted by Docker since (the image's init failing exits at
# once, and Docker starts it again and again). The gateway inside is supervised by the image's s6,
# which restarts it in place when it crashes, so that shows in rc logs hermes, not here; a chat
# platform it cannot connect to is parked (hermes_wait_connection). 2 when the restart itself failed;
# 3 when the guard refused, its reasons in HERMES_REFUSED; 1 otherwise.
hermes_restart_agent() {
  local i g="" first state running restarting count
  HERMES_REFUSED=""
  app_compose restart hermes >/dev/null 2>&1 || return 2
  for ((i = 0; i < ${VA_HERMES_START_TRIES:-60}; i++)); do
    [ "$i" -eq 0 ] || sleep "${VA_HERMES_POLL:-3}"
    g="$(hermes_guard_state)" || g=""
    case "$(head -n 1 <<<"$g")" in
      passed) break ;;
      refused)
        HERMES_REFUSED="$(sed -n '2,$p' <<<"$g")"
        return 3
        ;;
    esac
  done
  [ "$(head -n 1 <<<"$g")" = passed ] || return 1
  first="$(hermes_agent_state)" || return 1
  sleep "${VA_HERMES_SETTLE:-10}"
  state="$(hermes_agent_state)" || return 1
  read -r running restarting count <<<"$state"
  [ "$running" = true ] && [ "$restarting" = false ] && [ "$count" = "${first##* }" ]
}

# hermes_wait_connection <platform> <since>: whether the gateway connected the platform, from its own
# record (hermesctl.py describe, connections): asked every VA_HERMES_CONNECT_INTERVAL seconds (5), at
# most VA_HERMES_CONNECT_TRIES times (18), until an entry written at or after <since> (UTC,
# YYYY-MM-DDTHH:MM:SS) says connected or failed. Sets HERMES_CONNECTION to "<state> <reason>"
# (connecting when none came) and HERMES_SETTINGS to the last settings read, when one was.
hermes_wait_connection() {
  local i out="connecting " s
  for ((i = 0; i < ${VA_HERMES_CONNECT_TRIES:-18}; i++)); do
    [ "$i" -eq 0 ] || sleep "${VA_HERMES_CONNECT_INTERVAL:-5}"
    s="$(hermes_ctl describe </dev/null 2>/dev/null)" || continue
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$s" || continue
    HERMES_SETTINGS="$s"
    # shellcheck disable=SC2016 # a jq program, not shell
    out="$(jq -r --arg p "$1" --arg t "$2" '.connections[$p] // {} | select((.at // "") >= $t)
      | select(.state == "connected" or .state == "failed") | .state + " " + (.reason // "")' <<<"$s" 2>/dev/null)"
    [ -z "$out" ] || break
    out="connecting "
  done
  HERMES_CONNECTION="$out"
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
  local rc=0 section out msg settings since conn label inbox
  flock -w 300 8 || return 1
  # Working before the request leaves the inbox: the page shows a request waiting while it is there,
  # and would otherwise show the last outcome as this one's for a moment.
  inbox="$(hermes_run_dir)/inbox/request"
  if [ -e "$inbox" ] || [ -L "$inbox" ]; then
    hermes_write_status working "Applying the settings."
  fi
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
    hermes_write_status failed "${msg:-The settings could not all be saved, so they may be partly applied. Send the form again.}" "$settings"
    return 1
  fi
  if ! hermes_ctl check </dev/null >/dev/null 2>&1; then
    hermes_say "the $section settings were saved, the agent would not start with them and was not restarted"
    hermes_write_status failed "${msg:-Saved.} Hermes Agent would not start with these settings, so it was not restarted and runs with the ones before. Change them and send the form again." "$settings"
    return 1
  fi
  since="$(date -u +%Y-%m-%dT%H:%M:%S)"
  hermes_restart_agent || rc=$?
  if [ "$rc" -eq 2 ]; then
    hermes_say "the $section settings were saved, the agent did not restart"
    hermes_write_status failed "${msg:-Saved.} The agent did not restart: rc status and rc logs hermes say why." "$settings"
    return 1
  elif [ "$rc" -eq 3 ]; then
    hermes_say "the $section settings were saved, the agent's start guard refused them"
    hermes_write_status failed "${msg:-Saved.} Hermes Agent refuses to start with these settings: $(head -n 1 <<<"$HERMES_REFUSED"). rc status lists every reason." "$settings"
    return 1
  elif [ "$rc" -ne 0 ]; then
    hermes_say "the $section settings were saved, the agent did not keep running after its restart"
    hermes_write_status failed "${msg:-Saved.} The agent did not keep running after its restart: rc status and rc logs hermes say why." "$settings"
    return 1
  fi
  case "$section" in
    telegram | discord | slack) ;;
    *)
      hermes_say "the $section settings were applied and the agent restarted"
      hermes_write_status "done" "${msg:-Saved.} The agent restarted with it." "$settings"
      return 0
      ;;
  esac
  # A chat platform Hermes cannot connect to (a wrong token) is parked while the agent keeps running:
  # the page says so, in words of its own.
  label="${section^}"
  HERMES_SETTINGS="$settings"
  hermes_wait_connection "$section" "$since"
  conn="$HERMES_CONNECTION"
  settings="$HERMES_SETTINGS"
  case "$conn" in
    "connected "*)
      hermes_say "the $section settings were applied, the agent restarted and connected"
      hermes_write_status "done" "${msg:-Saved.} The agent restarted with it and is connected to $label." "$settings"
      ;;
    "failed token")
      hermes_say "the $section settings were applied; Hermes could not connect: the token was refused"
      hermes_write_status failed "${msg:-Saved.} The agent restarted, but Hermes could not connect to $label: the token was refused. Paste the bot's token again." "$settings"
      return 1
      ;;
    "failed missing")
      hermes_say "the $section settings were applied; Hermes could not connect: a token is missing"
      hermes_write_status failed "${msg:-Saved.} The agent restarted, but Hermes could not connect to $label: a token it needs is not saved." "$settings"
      return 1
      ;;
    "failed "*)
      hermes_say "the $section settings were applied; Hermes could not connect"
      hermes_write_status failed "${msg:-Saved.} The agent restarted, but Hermes could not connect to $label: rc logs hermes says why." "$settings"
      return 1
      ;;
    *)
      hermes_say "the $section settings were applied and the agent restarted; not connected yet"
      hermes_write_status "done" "${msg:-Saved.} The agent restarted with it; it has not connected to $label yet (rc status says when it does)." "$settings"
      ;;
  esac
}

# hermes_finish_interrupted: apply.sh's exit trap. Nothing of a request is left in the work
# directory, and a run that died while the status said "working" says so, so the page does not
# wait for ever.
hermes_finish_interrupted() {
  local state
  rm -f -- "$(hermes_run_dir)/work/request" "$(hermes_run_dir)/work/out"
  state="$(jq -r '.state // ""' "$(hermes_status_file)" 2>/dev/null)" || return 0
  if [ "$state" = working ]; then
    hermes_write_status failed "Applying the settings was interrupted. Send the form again."
  fi
}
