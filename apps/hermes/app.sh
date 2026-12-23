#!/usr/bin/env bash
# The "hermes" app: Hermes Agent (https://github.com/NousResearch/hermes-agent, MIT), an AI agent the
# customer talks to from its Webapp at https://<server>/app/ and from Telegram, Discord or Slack, set up
# from a page on the server (https://<server>/_server/). Sourced by install.sh, by rc and by the apply
# unit, never executed. It implements the hook contract described in apps/docker/app.sh.
#
# Why it is guarded: in June 2026 scanners found Hermes web dashboards and API servers open on the
# internet and made the agents plant SSH keys. Upstream says its Webapp's password login is not for
# the public internet (website/docs/user-guide/features/webapp-auth.md, v1.0.8), and the agent runs
# shell commands by default, so anyone who can talk to it can run commands. So:
#   1. Hermes faces the internet only through the server's proxy, and only its Webapp, only with a
#      sign-in through Nous Portal or the customer's own OIDC provider. Its container publishes no
#      port. It is on two networks of its own:
#        - agent (the bridge vps-hermes0), for what it connects out to: the AI provider, the chat
#          platforms, and the web pages and services its tools use. The host firewall fences that
#          bridge (fenced_bridges, base/50-firewall.sh): the agent reaches no port of the host
#          itself (its SSH, the page, Docker's published ports), no link-local address, so not the
#          cloud's metadata service at 169.254.169.254 either (DNS there stays open, for the clouds
#          that serve it there), and no interface but the external one (no VPN, WireGuard or private
#          network); nothing reaches the agent over it;
#        - webapp (vps-apps-hermes-web, 172.30.255.0/29, the bridge vps-hermes1), which this file
#          makes (hermes_web_network) and the host firewall seals (sealed_bridges): its members reach
#          each other and nothing else, not the host either. The agent is at 172.30.255.2, where its
#          Webapp listens on 9120; the proxy joins it at 172.30.255.3 while the Webapp is public
#          (hermes_proxy_join), and nothing else does, so nothing but the proxy reaches the Webapp.
#      The Webapp has three modes (HERMES_WEBAPP in the .env): public, the default, at
#      https://<server>/app/ through the proxy (its public_url is https://<server>/app), once a way to
#      sign in through Nous Portal or OIDC is set up (until then the page answers there too:
#      hermes_sync_route); private, without the proxy,
#      through an SSH tunnel to 172.30.255.2:9120, where a password sign-in is allowed too; or off.
#      The API server (8642) stays off unless the customer turns it on over SSH, and then it listens
#      on loopback in the container only, with a key of 32 characters or more. The legacy dashboard
#      (9119) and the webhook platforms stay off.
#      hermesctl.py, the container's entrypoint, writes the Webapp's settings for its mode and the
#      lock-down settings into config.yaml at every start, and refuses to start Hermes when the Webapp
#      would be served any other way (another address or port, another trusted proxy than the
#      proxy's own address, a password or a token on the public address), when the API server would
#      listen beyond loopback or with a short key, when a setting lets everyone in, answers
#      strangers, or turns on a way in Hermes does not check against an allow-list (the relay, A2A,
#      a trusted_inbound plugin platform). It reads the settings twice: config.yaml and .env as written, every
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
#   4. The page (page.py, the shared server page, at /_server/) takes the server's root password,
#      like the runner apps' page, until the Webapp is first served at the server's address: the
#      two share one origin, so a page in the Webapp could fake the page's login. From then on
#      (hermes_close_root_login, a marker nothing takes away) it opens only with a single-use link
#      root makes over SSH (rc hermes page, hermes_page_link). It is also how the customer gets back
#      in when the Webapp does not let them (its mode, its sign-in, signing every browser out). The
#      page's own cookies are taken out of every request the proxy passes to the Webapp, and the
#      Webapp's answers cannot set them (compose.expose.yml). A form becomes one 0600 request in the page's inbox on /run; the root unit
#      vps-apps-hermes-apply (apply.sh) hands it to hermesctl.py in the agent's running container
#      (docker exec, as hermes) on stdin, which checks it again and saves it through Hermes's own
#      code, then restarts the agent. The settings are checked before the agent restarts, the agent
#      is waited for until its start guard passed, and after a chat platform's change the page says
#      whether Hermes connected it (the gateway's own record, never its words). A secret is never on
#      a command line, in a log, in the status file or on the page.
#      A start guard that refuses says why in the container's /opt/vps-apps-state/guard, and waits a
#      few minutes before Docker starts it again: rc restart stops waiting and says why, rc status
#      says why too.
#   5. Updates: rc update, and a daily timer for Hermes's image alone (rc hermes update,
#      vps-apps-hermes-update.timer), follow the v1 release line (the highest vX.Y.Z tag Docker Hub lists;
#      it has no v1 tag that moves), takes a backup with Hermes's own "hermes backup" before the
#      image changes, checks the new release against the agent's own settings before the agent
#      restarts (and stays on the old one when it does not pass, skipping that release until a newer
#      one is out, while rc update goes on with the rest), and never moves to v2 on its own.
#      Hermes's own update check, plugin updates and installs at start are off.
#   6. A watch every fifteen minutes (rc hermes watch, vps-apps-hermes-watch.timer) runs the start
#      guard's check in the running agent, in one process: settings changed behind the guard's back
#      (over SSH, or by the agent itself in its own data) take the Webapp off the internet at once
#      and restart the agent, whose lock-down puts some right (it then runs again) and whose guard
#      refuses the rest; otherwise it puts the Webapp's route where it belongs (hermes_sync_route).
#      It catches settings that drifted, not an agent that turned hostile: the check runs in the
#      agent's own container.
#
# The minimum plan is 2 vCPU, 4 GB RAM and 25 GB of disk (RareCloud's VPS Plus and up). The image is
# 4.2 GB unpacked, with a browser for the agent's web tools. Memory is not what limits it: a whole
# install peaked at about 1.05 GB. One vCPU is: on it, the first change from the page took 5 to 12
# minutes and later ones 2 to 5, with about half of the CPU stolen while busy (live test, 2026-12-22).

# The automatic upgrades the install paused start again an hour after ready, not at once (lib/apt.sh):
# the customer's first changes from the page each restart the agent, and an upgrade run beside them
# took most of the CPU of a small server (live test, 2026-12-22: the first change took 5 to 12 minutes
# on 1 vCPU).
# shellcheck disable=SC2034 # read by lib/apt.sh, which install.sh loads with this file
VA_APT_RESUME_DELAY=3600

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
# The sections a page request may have (rules.py, FIELDS), and those the root unit runs itself
# (rules.py, HOST_SECTIONS).
VA_HERMES_SECTIONS="provider telegram discord slack remove webapp nous nous_cancel signout oidc password signin_remove"
VA_HERMES_HOST_SECTIONS="webapp nous nous_cancel signout password"
# The Webapp's network (compose.yml, networks.webapp): made here, sealed by the host firewall. Its
# subnet holds the bridge (.1), the agent (.2) and the proxy (.3).
VA_HERMES_WEB_NETWORK=vps-apps-hermes-web
VA_HERMES_WEB_BRIDGE=vps-hermes1
VA_HERMES_WEB_SUBNET=172.30.255.0/29
VA_HERMES_WEB_GATEWAY=172.30.255.1
VA_HERMES_WEB_ADDRESS=172.30.255.2
VA_HERMES_WEB_PROXY=172.30.255.3
VA_HERMES_WEBAPP_PORT=9120
# The page's path; the Webapp's paths go to the Webapp or to the page (hermes_sync_route).
VA_HERMES_PAGE_PREFIX=/_server
# The Webapp's path on the server's own name (compose.expose.yml): its public_url is
# https://<server>/app (HERMES_WEBAPP_URL).
VA_HERMES_WEBAPP_PATH=/app
# How the start guard's first reason begins when the check could not run at all (hermesctl.py,
# UNCHECKED): not a verdict on the settings.
VA_HERMES_UNCHECKED="the settings could not be checked"
# What the page and the status say while the watch cannot check the running agent
# (hermes_watch_unchecked_marker), whatever else was written since.
VA_HERMES_WATCH_UNCHECKED_NOTE="The Webapp is off the internet: the running agent's settings could not be checked. The agent keeps running."
# How long a link from rc hermes page opens the page (page.py, LINK_TTL, takes no longer one).
VA_HERMES_LINK_TTL=600
# How long a change that put the Webapp on the internet waits for it to answer (hermes_webapp_note).
VA_HERMES_WEBAPP_WAIT="${VA_HERMES_WEBAPP_WAIT:-240}"
# How long a change waits for the one before it (seconds): a change from the page restarts the agent,
# whose start guard alone takes minutes on a busy server.
VA_HERMES_LOCK_WAIT="${VA_HERMES_LOCK_WAIT:-900}"
# How long a Nous Portal sign-in waits to take the lock again after the customer's wait
# (hermes_nous_wait): shorter, so the apply unit's worst case fits its TimeoutStartSec.
VA_HERMES_RELOCK_WAIT="${VA_HERMES_RELOCK_WAIT:-300}"
# The watch checks the agent's settings in full at least this often (seconds), and whenever what the
# check reads changed (hermes_watch).
VA_HERMES_WATCH_FULL_EVERY="${VA_HERMES_WATCH_FULL_EVERY:-86400}"
# The base proxy's container (base/proxy/compose.yml).
VA_HERMES_PROXY_PROJECT=vps-apps-proxy
VA_HERMES_PROXY_SERVICE=caddy

app_data_dir() {
  p /opt/vps-apps-data/hermes
}

# The server's pinned settings (the managed layer, review rounds 14 and 15): a managed .env and a
# managed config.yaml in /opt/vps-apps-data/hermes/managed, which compose.yml mounts read-only at
# /opt/vps-apps-managed (HERMES_MANAGED_DIR). Hermes applies the .env over the agent's own .env, its
# .op.env, config.yaml's scalars and every secrets: source, and merges the config.yaml over the
# agent's at every load, in the main home and every profile; its writers refuse a managed name or key.
# Root writes both here, from values this code decides; the agent only reports which access names its
# registry declares (hermesctl.py names), and root keeps those of VA_HERMES_ACCESS_NAME.
#
# The values root pins whatever else is set (hermesctl.py, MANAGED_FIXED, which tests/py/test_hermes.py
# keeps equal to this). Not among them: the Nous Portal client id and the portal and public addresses,
# which Hermes's own "dashboard register" writes into the agent's .env, and the session token, which
# a secrets: source sets past any pin (the managed config.yaml turns its sign-in off instead).
declare -gA VA_HERMES_PINNED=(
  [GATEWAY_ALLOW_ALL_USERS]="false"
  [GATEWAY_RELAY_URL]=""
  [HERMES_IGNORE_USER_CONFIG]=""
  [HERMES_CONFIG_BACKEND]="file"
  [HERMES_REDACT_SECRETS]="true"
  [HERMES_DISABLE_LAZY_INSTALLS]="1"
  [API_SERVER_HOST]="127.0.0.1"
  [WEBHOOK_ENABLED]="false"
  [MSGRAPH_WEBHOOK_ENABLED]="false"
  [HERMES_DASHBOARD]=""
  [HERMES_DASHBOARD_WS_HOST]=""
  [HERMES_DASHBOARD_FILES_ROOT]=""
  [HERMES_DASHBOARD_OIDC_ISSUER]=""
  [HERMES_DASHBOARD_OIDC_CLIENT_ID]=""
  [HERMES_DASHBOARD_DRAIN_SECRET]=""
)
# The Webapp's password sign-in (hermesctl.py, MANAGED_PASSWORD): all four empty, or in private mode
# the user name, the scrypt hash of the password (VA_HERMES_PASSWORD_HASH, as Hermes's basic provider
# checks it), no plain password and a session secret of 64 hex characters kept across writes.
VA_HERMES_PASSWORD_KEYS=(HERMES_DASHBOARD_BASIC_AUTH_USERNAME HERMES_DASHBOARD_BASIC_AUTH_PASSWORD
  HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH HERMES_DASHBOARD_BASIC_AUTH_SECRET)
# shellcheck disable=SC2016 # a pattern: each \$ is a literal dollar sign
VA_HERMES_PASSWORD_HASH='^scrypt\$16384\$8\$1\$[A-Za-z0-9+/]{22}==\$[A-Za-z0-9+/]{43}=$'
# A user name of the password sign-in (rules.py, USERNAME).
VA_HERMES_USERNAME='^[A-Za-z0-9._-]{1,32}$'
# The access names root pins on every server (hermesctl.py, MANAGED_FLOOR), whatever the agent reports.
VA_HERMES_ACCESS_FLOOR=(
  A2A_ALLOWED_USERS A2A_ALLOW_ALL_USERS BLUEBUBBLES_ALLOWED_USERS
  BLUEBUBBLES_ALLOW_ALL_USERS BUZZ_ALLOWED_USERS BUZZ_ALLOW_ALL_USERS DINGTALK_ALLOWED_USERS
  DISCORD_ALLOWED_ROLES DISCORD_ALLOWED_USERS DISCORD_ALLOW_ALL_USERS DISCORD_ALLOW_BOTS
  EMAIL_ALLOWED_USERS EMAIL_ALLOW_ALL_USERS FEISHU_ALLOWED_USERS FEISHU_ALLOW_ALL_USERS
  GATEWAY_ALLOWED_USERS GOOGLE_CHAT_ALLOWED_USERS GOOGLE_CHAT_ALLOW_ALL_USERS
  IRC_ALLOWED_USERS IRC_ALLOW_ALL_USERS LINE_ALLOWED_USERS LINE_ALLOW_ALL_USERS
  MATRIX_ALLOWED_USERS MATRIX_ALLOW_ALL_USERS MATTERMOST_ALLOWED_USERS
  MATTERMOST_ALLOW_ALL_USERS MATTERMOST_ALLOW_BOTS NTFY_ALLOWED_USERS NTFY_ALLOW_ALL_USERS
  PHOTON_ALLOWED_USERS PHOTON_ALLOW_ALL_USERS QQ_ALLOWED_USERS QQ_ALLOW_ALL_USERS
  QQ_GROUP_ALLOWED_USERS SIGNAL_ALLOWED_USERS SIGNAL_ALLOW_ALL_USERS
  SIGNAL_GROUP_ALLOWED_USERS SIMPLEX_ALLOWED_USERS SIMPLEX_ALLOW_ALL_USERS
  SLACK_ALLOWED_USERS SLACK_ALLOW_ALL_USERS SLACK_ALLOW_BOTS SMS_ALLOWED_USERS
  SMS_ALLOW_ALL_USERS TEAMS_ALLOWED_USERS TEAMS_ALLOW_ALL_USERS TELEGRAM_ALLOWED_CHATS
  TELEGRAM_ALLOWED_USERS TELEGRAM_ALLOW_ALL_USERS TELEGRAM_ALLOW_BOTS
  TELEGRAM_GROUP_ALLOWED_CHATS TELEGRAM_GROUP_ALLOWED_USERS WECOM_ALLOWED_USERS
  WEIXIN_ALLOWED_USERS WEIXIN_ALLOW_ALL_USERS WEIXIN_DM_POLICY WEIXIN_GROUP_ALLOWED_USERS
  WEIXIN_GROUP_POLICY WHATSAPP_ALLOWED_USERS WHATSAPP_ALLOW_ALL_USERS WHATSAPP_ALLOW_FROM
  WHATSAPP_CLOUD_ALLOWED_USERS WHATSAPP_CLOUD_ALLOW_ALL_USERS WHATSAPP_CLOUD_ALLOW_FROM
  WHATSAPP_CLOUD_DM_POLICY WHATSAPP_CLOUD_GROUP_ALLOW_FROM WHATSAPP_CLOUD_GROUP_POLICY
  WHATSAPP_DM_POLICY WHATSAPP_GROUP_ALLOWED_USERS WHATSAPP_GROUP_ALLOW_FROM
  WHATSAPP_GROUP_POLICY YUANBAO_ALLOWED_USERS YUANBAO_ALLOW_ALL_USERS YUANBAO_DM_ALLOW_FROM
  YUANBAO_DM_POLICY YUANBAO_GROUP_ALLOW_FROM YUANBAO_GROUP_POLICY
)
# The platforms the managed config.yaml pins under platforms.<p>.extra (hermesctl.py, MANAGED_PLATFORMS):
# every platform Hermes v1.0.8 knows but whatsapp, which any managed block turns on.
VA_HERMES_PINNED_PLATFORMS=(
  a2a api_server bluebubbles buzz discord email google_chat irc line local matrix mattermost msgraph_webhook
  ntfy photon raft relay signal simplex slack sms teams telegram webhook whatsapp_cloud
)
# A name root pins as an access name (hermesctl.py, ACCESS_NAME); its value comes from its kind alone
# (hermes_access_kind), an allow-list's from the page or rc hermes allow.
VA_HERMES_ACCESS_NAME='^[A-Z][A-Z0-9_]{0,63}_(ALLOWED_USERS|ALLOWED_CHATS|ALLOWED_ROLES|ALLOW_ALL_USERS|ALLOW_BOTS|ALLOW_FROM|DM_POLICY|GROUP_POLICY)$'
# A pinned allow-list (hermesctl.py, LIST_VALUE): 1 to VA_HERMES_LIST_MAX entries of
# VA_HERMES_LIST_ITEM, each of at most VA_HERMES_LIST_ITEM_MAX characters, comma-separated; checked by
# parts (hermes_list_ok): bash compiles the whole pattern's nested bounded repeats in a fifth of a
# second each time.
VA_HERMES_LIST_ITEM='^[A-Za-z0-9@:.+_=/-]+$'
VA_HERMES_LIST_ITEM_MAX=256
VA_HERMES_LIST_MAX=100
# The ids the page and rc hermes allow take for its three platforms (rules.py, USER_RULES), and how many.
declare -gA VA_HERMES_USER_RULES=(
  [telegram]='^[1-9][0-9]{4,14}$'
  [discord]='^[1-9][0-9]{16,19}$'
  [slack]='^[UW][A-Z0-9]{8,12}$'
)
VA_HERMES_MAX_USERS=20
# The first line of the managed .env this code writes (hermesctl.py, MANAGED_MARKER): a file without it
# is round 14's, whose lists rc update takes over once (hermes_managed_migrate).
VA_HERMES_MANAGED_MARKER='# vps-apps managed v2'
# The agent's data volume (compose.yml, volumes.data), where rc update reads the agent's .env once.
VA_HERMES_VOLUME=vps-apps-hermes_data
# The largest agent .env rc update reads (hermes_managed_migrate).
VA_HERMES_ENV_MAX=65536
# The one line in the server's pairing lock (hermes_pairing_lock).
VA_HERMES_PAIRING_README="Pairing is off on this server: allow-lists are set on the server page or with rc hermes allow."

# hermes_managed_dir: the folder of the server's pinned settings (compose.yml mounts it read-only at
# /opt/vps-apps-managed, HERMES_MANAGED_DIR): root's, 0755, its files 0644.
hermes_managed_dir() {
  printf '%s/managed\n' "$(app_data_dir)"
}

# hermes_pairing_lock: the server's pairing lock, /opt/vps-apps-data/hermes/pairing (root's, 0755,
# holding one README, 0644), which compose.yml mounts read-only at the agent's /opt/data/pairing: Hermes
# takes that folder as its pairing store, so no approval can be written there, and hermesctl.py's check
# refuses the agent without it. Made before the agent is (install, rc update).
hermes_pairing_lock() {
  local dir
  dir="$(app_data_dir)/pairing"
  if [ -L "$dir" ] || ! { mkdir -p "$dir" && chown 0:0 "$dir" && chmod 0755 "$dir"; }; then
    log "hermes: cannot make the pairing lock $dir"
    return 1
  fi
  if [ "$(cat "$dir/README" 2>/dev/null)" != "$VA_HERMES_PAIRING_README" ] &&
    ! printf '%s\n' "$VA_HERMES_PAIRING_README" | write_atomic "$dir/README" 0644; then
    log "hermes: cannot write $dir/README"
    return 1
  fi
}

# hermes_access_kind <name>: how root pins an access name: allow_all, bots, policy or list.
hermes_access_kind() {
  case "$1" in
    *_ALLOW_ALL_USERS) echo allow_all ;;
    *_ALLOW_BOTS) echo bots ;;
    *_DM_POLICY | *_GROUP_POLICY) echo policy ;;
    *) echo list ;;
  esac
}

# hermes_list_ok <value>: whether value is an allow-list root pins (hermesctl.py, LIST_VALUE), or empty.
hermes_list_ok() {
  local item
  local -a items=()
  [ -n "$1" ] || return 0
  [[ "$1" =~ ^[A-Za-z0-9@:.+_=/,-]+$ ]] && [[ "$1" != ,* && "$1" != *, && "$1" != *,,* ]] || return 1
  IFS=, read -ra items <<<"$1"
  [ "${#items[@]}" -le "$VA_HERMES_LIST_MAX" ] || return 1
  for item in "${items[@]}"; do
    [[ "$item" =~ $VA_HERMES_LIST_ITEM ]] && [ "${#item}" -le "$VA_HERMES_LIST_ITEM_MAX" ] || return 1
  done
}

# hermes_ids_valid <platform> <ids>: whether ids (comma-separated) are an allow-list root takes for
# platform from the page or rc hermes allow: for telegram, discord and slack the page's own rules
# (VA_HERMES_USER_RULES, 1 to VA_HERMES_MAX_USERS ids), for another platform entries of
# VA_HERMES_LIST_ITEM (1 to VA_HERMES_LIST_MAX); no id twice. Says why not on stdout.
hermes_ids_valid() {
  local platform="$1" id max="$VA_HERMES_LIST_MAX" rule="${VA_HERMES_USER_RULES[$1]:-}"
  local -a ids=()
  local -A seen=()
  [ -z "$rule" ] || max="$VA_HERMES_MAX_USERS"
  if [ -z "$2" ] || [[ "$2" == *$'\n'* ]]; then
    echo "no id"
    return 1
  fi
  IFS=, read -ra ids <<<"$2"
  if [ "${#ids[@]}" -gt "$max" ]; then
    echo "more than $max ids"
    return 1
  fi
  for id in "${ids[@]}"; do
    if [ -n "$rule" ] && ! [[ "$id" =~ $rule ]]; then
      echo "$(printf '%s' "$id" | tr -cd '[:print:]' | head -c 80) is not a $platform user id"
      return 1
    fi
    if [ -z "$rule" ] && ! { [[ "$id" =~ $VA_HERMES_LIST_ITEM ]] && [ "${#id}" -le "$VA_HERMES_LIST_ITEM_MAX" ]; }; then
      echo "$(printf '%s' "$id" | tr -cd '[:print:]' | head -c 80) is not an id the server takes"
      return 1
    fi
    if [ -n "${seen[$id]+x}" ]; then
      echo "$id twice"
      return 1
    fi
    seen[$id]=1
  done
}

# hermes_managed_load <file>: the managed .env's NAME=value lines into HERMES_PINS, read as data with
# the shapes root writes (a line of any other shape is skipped); HERMES_PINS_V2 says whether its first
# line is VA_HERMES_MANAGED_MARKER (a file this code wrote). Empty when the file is missing or a link.
hermes_managed_load() {
  local line first=yes
  declare -gA HERMES_PINS=()
  HERMES_PINS_V2=no
  [ -f "$1" ] && [ ! -L "$1" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$first" = yes ]; then
      first=no
      if [ "$line" = "$VA_HERMES_MANAGED_MARKER" ]; then
        HERMES_PINS_V2=yes
        continue
      fi
    fi
    case "$line" in '' | '#'*) continue ;; esac
    if [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=([A-Za-z0-9@:.+_,=/-]*)$ ]] ||
      [[ "$line" =~ ^(HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH)=(scrypt[A-Za-z0-9+/=$]*)$ ]]; then
      HERMES_PINS[${BASH_REMATCH[1]}]="${BASH_REMATCH[2]}"
    fi
  done <"$1"
}

# hermes_managed_valid: whether stdin is a managed .env root writes: VA_HERMES_MANAGED_MARKER first,
# then NAME=value lines (and comments) of nothing Hermes's dotenv parser would expand or unquote, no
# name twice; every VA_HERMES_PINNED key with its value; every VA_HERMES_ACCESS_FLOOR name; each other
# name an access name (VA_HERMES_ACCESS_NAME) with its kind's value (allow-all false, other bots none,
# a policy empty, an allow-list hermes_list_ok); the four password keys, empty or a password sign-in
# (VA_HERMES_USERNAME, VA_HERMES_PASSWORD_HASH, no plain password, a 64-hex secret). Says the first
# fault on stdout.
hermes_managed_valid() {
  local line name value first=yes
  local -A seen=()
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$first" = yes ]; then
      first=no
      if [ "$line" != "$VA_HERMES_MANAGED_MARKER" ]; then
        echo "its first line is not $VA_HERMES_MANAGED_MARKER"
        return 1
      fi
      continue
    fi
    case "$line" in '' | '#'*) continue ;; esac
    if [ "${#line}" -gt 26000 ] || ! { [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=([A-Za-z0-9@:.+_,=/-]*)$ ]] ||
      [[ "$line" =~ ^(HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH)=(scrypt[A-Za-z0-9+/=$]*)$ ]]; }; then
      echo "a line that is not NAME=value"
      return 1
    fi
    name="${BASH_REMATCH[1]}" value="${BASH_REMATCH[2]}"
    if [ -n "${seen[$name]+x}" ]; then
      echo "$name twice"
      return 1
    fi
    seen[$name]="$value"
    if [ -n "${VA_HERMES_PINNED[$name]+x}" ]; then
      [ "$value" = "${VA_HERMES_PINNED[$name]}" ] || {
        echo "$name is not ${VA_HERMES_PINNED[$name]:-empty}"
        return 1
      }
    elif [[ " ${VA_HERMES_PASSWORD_KEYS[*]} " == *" $name "* ]]; then
      continue
    elif [[ "$name" =~ $VA_HERMES_ACCESS_NAME ]]; then
      case "$(hermes_access_kind "$name")" in
        allow_all) [ "$value" = false ] || { echo "$name is not false"; return 1; } ;;
        bots) [ "$value" = none ] || { echo "$name is not none"; return 1; } ;;
        policy) [ -z "$value" ] || { echo "$name is not empty"; return 1; } ;;
        list) hermes_list_ok "$value" || { echo "$name is not an allow-list the server writes"; return 1; } ;;
      esac
    else
      echo "$name is not a name the server pins"
      return 1
    fi
  done
  for name in "${!VA_HERMES_PINNED[@]}" "${VA_HERMES_ACCESS_FLOOR[@]}" "${VA_HERMES_PASSWORD_KEYS[@]}"; do
    if [ -z "${seen[$name]+x}" ]; then
      echo "$name is missing"
      return 1
    fi
  done
  if [ -n "${seen[HERMES_DASHBOARD_BASIC_AUTH_USERNAME]}${seen[HERMES_DASHBOARD_BASIC_AUTH_PASSWORD]}${seen[HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH]}${seen[HERMES_DASHBOARD_BASIC_AUTH_SECRET]}" ] &&
    ! { [[ "${seen[HERMES_DASHBOARD_BASIC_AUTH_USERNAME]}" =~ $VA_HERMES_USERNAME ]] &&
      [ -z "${seen[HERMES_DASHBOARD_BASIC_AUTH_PASSWORD]}" ] &&
      [[ "${seen[HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH]}" =~ $VA_HERMES_PASSWORD_HASH ]] &&
      [[ "${seen[HERMES_DASHBOARD_BASIC_AUTH_SECRET]}" =~ ^[0-9a-f]{64}$ ]]; }; then
    echo "the password sign-in is not a user name, a hash and a secret"
    return 1
  fi
}

# hermes_yaml_ids <ids>: a YAML flow list of the comma-separated ids, each single-quoted (an id of
# VA_HERMES_LIST_ITEM holds no quote): ['1', '2'], or [].
hermes_yaml_ids() {
  local id out="" sep=""
  local -a ids=()
  [ -n "$1" ] && IFS=, read -ra ids <<<"$1"
  for id in "${ids[@]}"; do
    out+="$sep'$id'"
    sep=", "
  done
  printf '[%s]' "$out"
}

# hermes_managed_config: the managed config.yaml for the pins in HERMES_OUT, on stdout: every value a
# literal of this code's but the allow-lists, which are the managed .env's (hermesctl.py, managed_config
# and managed_extra, which the check holds it to).
hermes_managed_config() {
  local platform up
  cat <<'EOF'
# Hermes Agent's pinned settings, written by the server (vps-apps) as root, with the .env beside it.
# Hermes merges this file over its own config.yaml at every load, in every profile, and its writers
# refuse the keys it holds. Allow-lists are set on the server page or with rc hermes allow.
updates:
  check: false
plugins:
  auto_update_check_hours: 0
  auto_apply: false
security:
  allow_lazy_installs: false
  redact_secrets: true
gateway:
  allow_all_users: false
allow_all_users: false
unauthorized_dm_behavior: 'ignore'
dashboard:
  session_token_auth:
    # Off: HERMES_DASHBOARD_SESSION_TOKEN is a spawn credential, which a secrets: source sets past
    # any pin of the .env, so the Webapp takes no session token at all; nobody signs in with one.
    enabled: false
platforms:
EOF
  for platform in "${VA_HERMES_PINNED_PLATFORMS[@]}"; do
    up="${platform^^}"
    printf '  %s:\n    extra:\n' "$platform"
    printf '      allow_from: %s\n' "$(hermes_yaml_ids "${HERMES_OUT[${up}_ALLOWED_USERS]:-}")"
    printf '      group_allow_from: %s\n' "$(hermes_yaml_ids "${HERMES_OUT[${up}_GROUP_ALLOWED_USERS]:-}")"
    printf '      group_allowed_chats: %s\n' "$(hermes_yaml_ids "${HERMES_OUT[${up}_GROUP_ALLOWED_CHATS]:-}")"
    printf '      allowed_chats: %s\n' "$(hermes_yaml_ids "${HERMES_OUT[${up}_ALLOWED_CHATS]:-}")"
    printf '      allowed_users: %s\n' "$(hermes_yaml_ids "${HERMES_OUT[${up}_ALLOWED_USERS]:-}")"
    printf "      allow_bots: 'none'\n      unauthorized_dm_behavior: 'ignore'\n"
  done
}

# hermes_managed_names <agent|image>: the access names hermesctl.py names reports (in the agent's
# container, or with "image" in one of its own from the image the .env names) into HERMES_REPORTED, the
# ones of VA_HERMES_ACCESS_NAME only: any other line is dropped and logged, and a platform it reports
# that the managed config.yaml does not pin is logged (the check judges that platform's YAML). Fails
# with names' exit.
hermes_managed_names() {
  local out rc=0 line shown
  declare -gA HERMES_REPORTED=()
  out="$(mktemp)" || return 1
  if [ "$1" = image ]; then
    hermes_ctl_image names </dev/null >"$out" 2>/dev/null || rc=$?
  else
    hermes_ctl names </dev/null >"$out" 2>/dev/null || rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    rm -f -- "$out"
    log "hermes: hermesctl.py names failed (exit $rc), so the server's pinned settings stay as they were"
    return "$rc"
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    shown="$(printf '%s' "$line" | tr -cd '[:print:]' | head -c 80)"
    case "$line" in
      platform:*)
        line="${line#platform:}"
        if [[ "$line" =~ ^[a-z][a-z0-9_]{0,31}$ ]] && [[ " ${VA_HERMES_PINNED_PLATFORMS[*]} " != *" $line "* ]]; then
          log "hermes: Hermes Agent knows the platform $line, which the server's pinned config.yaml does not pin; the check refuses an allow-list in its YAML"
        fi
        ;;
      *)
        if [[ "$line" =~ $VA_HERMES_ACCESS_NAME ]]; then
          HERMES_REPORTED[$line]=1
        else
          log "hermes: hermesctl.py names reported $shown, which is not an access name: dropped"
        fi
        ;;
    esac
  done < <(head -c 262144 "$out")
  rm -f -- "$out"
}

# hermes_managed_write [floor|agent|image] [NAME=value...]: the server's pinned settings (the managed
# .env and config.yaml) written as root, from values this code decides, never from an agent's output:
# the fixed values (VA_HERMES_PINNED); the password keys, kept, or as given (a user name and a hash,
# its secret kept or made; an empty user name empties all four); every access name with its kind's
# value: VA_HERMES_ACCESS_FLOOR, the access names the current file has, those given, and with "agent"
# or "image" those hermesctl.py names reports (hermes_managed_names); an allow-list keeps the current
# file's ids unless NAME=value gives new ones (the caller checked them; hermes_managed_valid checks the
# whole again). Each file written whole (write_atomic), 0644 in a 0755 folder. Fails, writing nothing,
# with names' exit (70: Hermes's code is not what it knows) or 1.
hermes_managed_write() {
  local what="${1:-floor}" dir tmp cfg name kv user hash secret rc=0
  local -A names=() change=()
  [ "$#" -eq 0 ] || shift
  dir="$(hermes_managed_dir)"
  if [ -L "$dir" ] || ! { mkdir -p "$dir" && chmod 0755 "$dir"; }; then
    log "hermes: cannot make $dir"
    return 1
  fi
  for kv in "$@"; do
    name="${kv%%=*}"
    if [[ "$name" =~ $VA_HERMES_ACCESS_NAME ]] && [ "$(hermes_access_kind "$name")" = list ] && ! hermes_list_ok "${kv#*=}"; then
      log "hermes: the server's pinned settings were not written: $name is not an allow-list the server writes"
      return 1
    fi
    change[$name]="${kv#*=}"
  done
  if [ "$what" = agent ] || [ "$what" = image ]; then
    hermes_managed_names "$what" || return
  else
    declare -gA HERMES_REPORTED=()
  fi
  hermes_managed_load "$dir/.env"
  for name in "${VA_HERMES_ACCESS_FLOOR[@]}" "${!HERMES_PINS[@]}" "${!change[@]}" "${!HERMES_REPORTED[@]}"; do
    [[ "$name" =~ $VA_HERMES_ACCESS_NAME ]] && names[$name]=1
  done
  declare -gA HERMES_OUT=()
  for name in "${!VA_HERMES_PINNED[@]}"; do
    HERMES_OUT[$name]="${VA_HERMES_PINNED[$name]}"
  done
  for name in "${!names[@]}"; do
    case "$(hermes_access_kind "$name")" in
      allow_all) HERMES_OUT[$name]=false ;;
      bots) HERMES_OUT[$name]=none ;;
      policy) HERMES_OUT[$name]="" ;;
      list)
        if [ -n "${change[$name]+x}" ]; then
          HERMES_OUT[$name]="${change[$name]}"
        elif hermes_list_ok "${HERMES_PINS[$name]:-}"; then
          HERMES_OUT[$name]="${HERMES_PINS[$name]:-}"
        else
          HERMES_OUT[$name]=""
        fi
        ;;
    esac
  done
  user="${HERMES_PINS[HERMES_DASHBOARD_BASIC_AUTH_USERNAME]:-}"
  hash="${HERMES_PINS[HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH]:-}"
  secret="${HERMES_PINS[HERMES_DASHBOARD_BASIC_AUTH_SECRET]:-}"
  if [ -n "${change[HERMES_DASHBOARD_BASIC_AUTH_USERNAME]+x}" ]; then
    user="${change[HERMES_DASHBOARD_BASIC_AUTH_USERNAME]}"
    hash="${change[HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH]:-}"
  fi
  if [ -z "$user" ] || [ -z "$hash" ]; then
    user="" hash="" secret=""
  elif ! [[ "$secret" =~ ^[0-9a-f]{64}$ ]]; then
    secret="$(openssl rand -hex 32)" || return 1
  fi
  HERMES_OUT[HERMES_DASHBOARD_BASIC_AUTH_USERNAME]="$user"
  HERMES_OUT[HERMES_DASHBOARD_BASIC_AUTH_PASSWORD]=""
  HERMES_OUT[HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH]="$hash"
  HERMES_OUT[HERMES_DASHBOARD_BASIC_AUTH_SECRET]="$secret"
  tmp="$(mktemp)" || return 1
  {
    printf '%s\n' "$VA_HERMES_MANAGED_MARKER"
    printf '%s\n' "# Hermes Agent's pinned settings, written by the server (vps-apps) as root. Hermes reads this file" \
      "# last (HERMES_MANAGED_DIR), over its own .env and every secrets: source, for every profile." \
      "# Allow-lists are set on the server page or with rc hermes allow."
    while IFS= read -r name; do
      printf '%s=%s\n' "$name" "${HERMES_OUT[$name]}"
    done < <(printf '%s\n' "${!HERMES_OUT[@]}" | LC_ALL=C sort)
  } >"$tmp" || rc=1
  if [ "$rc" -eq 0 ] && ! kv="$(hermes_managed_valid <"$tmp")"; then
    log "hermes: the server's pinned settings were not written: $kv"
    rc=1
  fi
  cfg="$(mktemp)" || { rm -f -- "$tmp"; return 1; }
  if [ "$rc" -eq 0 ] && ! hermes_managed_config >"$cfg"; then
    rc=1
  fi
  if [ "$rc" -eq 0 ] && ! { write_atomic "$dir/.env" 0644 <"$tmp" && write_atomic "$dir/config.yaml" 0644 <"$cfg"; }; then
    log "hermes: cannot write the server's pinned settings in $dir"
    rc=1
  fi
  rm -f -- "$tmp" "$cfg"
  [ "$rc" -eq 0 ] || return 1
  log "hermes: the server's pinned settings for Hermes Agent were written ($dir, ${#names[@]} access names)"
}

# hermes_env_list <file> <name>: the value of name in an .env Hermes wrote, as python-dotenv reads it
# for the shapes Hermes writes: NAME=value (or export NAME=value), one pair of matching quotes around
# it stripped; the last line of it wins.
hermes_env_list() {
  local line value="" found=1
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$ ]] &&
      [ "${BASH_REMATCH[2]}" = "$2" ]; then
      value="${BASH_REMATCH[3]}"
      value="${value%"${value##*[![:space:]]}"}"
      if [[ "$value" =~ ^\'(.*)\'$ ]] || [[ "$value" =~ ^\"(.*)\"$ ]]; then
        value="${BASH_REMATCH[1]}"
      fi
      found=0
    fi
  done <"$1"
  printf '%s' "$value"
  return "$found"
}

# hermes_env_names <file>: the access names (VA_HERMES_ACCESS_NAME) an .env Hermes wrote sets, one a
# line, each once.
hermes_env_names() {
  local line name
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Z][A-Z0-9_]*)[[:space:]]*= ]] || continue
    name="${BASH_REMATCH[2]}"
    [[ "$name" =~ $VA_HERMES_ACCESS_NAME ]] && printf '%s\n' "$name"
  done <"$1" | LC_ALL=C sort -u
}

# hermes_agent_env_file: the agent's .env on the host, in its data volume, when it is one rc update
# reads: a regular file (no link) of the user hermes (VA_HERMES_UID) of at most VA_HERMES_ENV_MAX
# bytes. Nothing (0) when there is none; 1, saying why on stdout, when it is not one.
hermes_agent_env_file() {
  local mount file info
  mount="$(docker volume inspect -f '{{.Mountpoint}}' "$VA_HERMES_VOLUME" 2>/dev/null)" || return 0
  [ -n "$mount" ] || return 0
  file="$mount/.env"
  [ -e "$file" ] || [ -L "$file" ] || return 0
  info="$(stat -c '%F|%u|%s' -- "$file" 2>/dev/null)" || info=""
  case "$info" in
    "regular file|$VA_HERMES_UID|"*) ;;
    "symbolic link|"*) echo "the agent's .env is a link"; return 1 ;;
    "regular file|"*) echo "the agent's .env is not the user hermes's"; return 1 ;;
    *) echo "the agent's .env is not a regular file"; return 1 ;;
  esac
  if [ "${info##*|}" -gt "$VA_HERMES_ENV_MAX" ]; then
    echo "the agent's .env is larger than $VA_HERMES_ENV_MAX bytes"
    return 1
  fi
  printf '%s\n' "$file"
}

# hermes_env_drop <file> <names...>: the lines of an .env that set one of names taken out, every other
# line kept byte for byte: a new file made beside it (mktemp, O_EXCL), the user hermes's, 0600, moved
# over it (a rename, which never follows a link).
hermes_env_drop() {
  local file="$1" dir tmp alt
  shift
  dir="$(dirname -- "$file")"
  alt="$(printf '%s|' "$@")"
  alt="${alt%|}"
  tmp="$(mktemp "$dir/.env.vps-apps.XXXXXX")" || return 1
  if ! { sed -E "/^[[:space:]]*(export[[:space:]]+)?($alt)[[:space:]]*=/d" -- "$file" >"$tmp" &&
    chown "$VA_HERMES_UID:$VA_HERMES_UID" "$tmp" && chmod 0600 "$tmp" && mv -fT -- "$tmp" "$file"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

# hermes_managed_migrate: rc update's first write of the managed layer this code writes (app_update_host).
# A managed .env with VA_HERMES_MANAGED_MARKER is written again with its own lists. Without it (a server
# before the pins, or one round 14 pinned), the allow-lists are taken over once: from round 14's
# managed .env where it pinned one, else from the agent's .env in its data volume
# (hermes_agent_env_file), where each entry must be an id the server takes: a * or another entry is not
# dropped, it stops the take-over, named in the log and on the screen. With a managed .env from before,
# rc update then stops and that file stays (the agent keeps the lists it had); with none, those lists are
# pinned empty and the rest written. Then the access names are taken out of the agent's .env
# (hermes_env_drop): they have no effect there, and the check notes each.
hermes_managed_migrate() {
  local dir env file why="" name value had=no refused="" item
  local -a changes=() names=() items=()
  dir="$(hermes_managed_dir)"
  hermes_managed_load "$dir/.env"
  if [ "$HERMES_PINS_V2" = yes ]; then
    hermes_managed_write floor
    return
  fi
  [ -f "$dir/.env" ] && had=yes
  declare -A old=()
  for name in "${!HERMES_PINS[@]}"; do
    old[$name]="${HERMES_PINS[$name]}"
  done
  file="$(hermes_agent_env_file)" || { why="$file"; file=""; }
  if [ -n "$why" ]; then
    refused="$why, so its allow-lists were not read"
  elif [ -n "$file" ]; then
    mapfile -t names < <(hermes_env_names "$file")
    for name in "${names[@]}"; do
      [ "$(hermes_access_kind "$name")" = list ] || continue
      [ -z "${old[$name]:-}" ] || continue
      value="$(hermes_env_list "$file" "$name")" || continue
      items=()
      IFS=, read -ra items <<<"$value"
      value=""
      for item in "${items[@]}"; do
        item="${item#"${item%%[![:space:]]*}"}"
        item="${item%"${item##*[![:space:]]}"}"
        [ -n "$item" ] || continue
        if [ "$item" = '*' ] || ! [[ "$item" =~ $VA_HERMES_LIST_ITEM ]] || [ "${#item}" -gt "$VA_HERMES_LIST_ITEM_MAX" ]; then
          refused+="${refused:+; }$name in the agent's .env holds $(printf '%s' "$item" | tr -cd '[:print:]' | head -c 80), which is not an id the server takes"
          value=""
          continue 2
        fi
        value+="${value:+,}$item"
      done
      [ -n "$value" ] && hermes_list_ok "$value" && changes+=("$name=$value")
    done
  fi
  for name in "${!old[@]}"; do
    if [[ "$name" =~ $VA_HERMES_ACCESS_NAME ]] && [ "$(hermes_access_kind "$name")" = list ] && [ -n "${old[$name]}" ] &&
      hermes_list_ok "${old[$name]}"; then
      changes+=("$name=${old[$name]}")
    fi
  done
  if [ -n "$refused" ]; then
    log "hermes: the allow-lists were not taken over: $refused"
    if [ "$had" = yes ]; then
      echo "rc update: Hermes Agent's allow-lists were not taken over ($refused), so nothing changed; set each list on the server page or with rc hermes allow <platform> <ids>, or fix the agent's .env (rc hermes setup), then run rc update again" >&2
      return 1
    fi
    echo "rc update: these allow-lists of Hermes Agent were not taken over and are empty now ($refused); set them on the server page or with rc hermes allow <platform> <ids>" >&2
  fi
  hermes_managed_write floor "${changes[@]}" || return 1
  log "hermes: the server pins Hermes Agent's access settings from now on; ${#changes[@]} allow-list(s) taken over"
  [ -n "$file" ] || return 0
  mapfile -t names < <(hermes_env_names "$file")
  [ "${#names[@]}" -gt 0 ] || return 0
  if ! hermes_env_drop "$file" "${names[@]}"; then
    log "hermes: the access names could not be taken out of the agent's .env; they have no effect there"
    return 0
  fi
  log "hermes: taken out of the agent's .env, where they have no effect: ${names[*]}"
}

# hermes_password_hash <password-file>: the scrypt hash of the password in the file (its one line), as
# Hermes's basic provider checks it, made by this code in the page's container (python -I, hashlib,
# the password on stdin), never in the agent's; checked against rules.py's PASSWORD there and against
# VA_HERMES_PASSWORD_HASH here. On stdout.
hermes_password_hash() {
  local hash
  # shellcheck disable=SC2016 # Python, not shell
  hash="$(hermes_page_exec python3 -I -c '
import base64, hashlib, os, sys
sys.path.insert(0, "/app/hermes")
import rules
pw = sys.stdin.buffer.read(1024).decode("utf-8", "strict").rstrip("\n")
if not rules.PASSWORD.fullmatch(pw):
    sys.exit(3)
salt = os.urandom(16)
dk = hashlib.scrypt(pw.encode("utf-8"), salt=salt, n=16384, r=8, p=1, dklen=32, maxmem=0)
print("scrypt$16384$8$1$" + base64.b64encode(salt).decode() + "$" + base64.b64encode(dk).decode())
' <"$1" 2>/dev/null)" || return 1
  [[ "$hash" =~ $VA_HERMES_PASSWORD_HASH ]] || return 1
  printf '%s\n' "$hash"
}

# hermes_password_pin <user> <password-file>: the password sign-in pinned (private mode only): its hash
# made (hermes_password_hash), then the managed .env written with the user name and the hash. Sets
# HERMES_MESSAGE when it fails.
hermes_password_pin() {
  local hash
  if [ "$(hermes_env_get "$(app_data_dir)/.env" HERMES_WEBAPP)" != private ]; then
    HERMES_MESSAGE="A password sign-in works only in private mode, through an SSH tunnel: switch the Webapp to private first."
    return 1
  fi
  if ! [[ "$1" =~ $VA_HERMES_USERNAME ]]; then
    HERMES_MESSAGE="Enter a user name of letters, digits, dots, dashes and underscores."
    return 1
  fi
  if ! hash="$(hermes_password_hash "$2")"; then
    HERMES_MESSAGE="The password could not be set (12 to 128 characters, no line breaks)."
    return 1
  fi
  if ! hermes_managed_write floor "HERMES_DASHBOARD_BASIC_AUTH_USERNAME=$1" "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH=$hash"; then
    HERMES_MESSAGE="The server could not pin the password sign-in; /var/log/vps-apps-install.log says why."
    return 1
  fi
}

# hermes_password_set <user> <password-file>: the page's password form and rc hermes webapp password,
# under the root unit's lock: the password sign-in pinned (hermes_password_pin), then the check as the
# next start runs it and the agent restarted with it (hermes_apply_restart). Sets HERMES_MESSAGE (and
# HERMES_RESTART_WHY when the agent does not run).
hermes_password_set() {
  hermes_password_pin "$1" "$2" || return 1
  hermes_apply_restart "The password sign-in is set: open the Webapp through an SSH tunnel and sign in with $1."
}

# hermes_password_clear: the pinned password sign-in emptied (public and off modes take none). 0 when
# there was none.
hermes_password_clear() {
  hermes_managed_load "$(hermes_managed_dir)/.env"
  [ -n "${HERMES_PINS[HERMES_DASHBOARD_BASIC_AUTH_USERNAME]:-}${HERMES_PINS[HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH]:-}" ] || return 0
  hermes_managed_write floor "HERMES_DASHBOARD_BASIC_AUTH_USERNAME="
}

# hermes_allow <platform> <ids>: rc hermes allow. The platform's allow-list (<PLATFORM>_ALLOWED_USERS,
# comma-separated ids, empty to empty it) pinned by root: telegram, discord and slack by the page's own
# rules, another platform only when its list is among the pinned names, by the generic id rule
# (hermes_ids_valid); then the check and the restart (hermes_apply_restart). Sets HERMES_MESSAGE; 2
# when the input is refused (nothing changed), 1 when something failed.
hermes_allow() {
  local platform="$1" list="$2" name why msg
  local -a ids=()
  name="${platform^^}_ALLOWED_USERS"
  hermes_managed_load "$(hermes_managed_dir)/.env"
  if ! [[ "$platform" =~ ^[a-z][a-z0-9_]{0,31}$ ]] ||
    { [ -z "${VA_HERMES_USER_RULES[$platform]:-}" ] && [ -z "${HERMES_PINS[$name]+x}" ]; }; then
    HERMES_MESSAGE="The server pins no allow-list for $(printf '%s' "$platform" | tr -cd '[:print:]' | head -c 40); the platforms are named as Hermes names them (telegram, discord, slack, matrix...)."
    return 2
  fi
  if [ -n "$list" ] && ! why="$(hermes_ids_valid "$platform" "$list")"; then
    HERMES_MESSAGE="The allow-list is not one the server takes: $why. Nothing changed."
    return 2
  fi
  if ! hermes_managed_write floor "$name=$list"; then
    HERMES_MESSAGE="The server could not pin the allow-list, so nothing changed; /var/log/vps-apps-install.log says why."
    return 1
  fi
  if [ -n "$list" ]; then
    IFS=, read -ra ids <<<"$list"
    msg="The allow-list of $platform is set (${#ids[@]} id(s))."
  else
    msg="The allow-list of $platform is empty: nobody can talk to the agent there."
  fi
  hermes_apply_restart "$msg"
}

hermes_run_dir() {
  p /run/vps-apps-hermes
}

hermes_status_file() {
  printf '%s/status/status.json\n' "$(app_data_dir)"
}

# hermes_root_login_marker: the marker beside the status (page.py, ROOT_LOGIN_CLOSED): once it
# exists the page never takes the root password again.
hermes_root_login_marker() {
  printf '%s/status/root-login-closed\n' "$(app_data_dir)"
}

# hermes_close_root_login: the marker written, once, before the site's root first goes to the
# Webapp; nothing removes it, turning the Webapp off included: a service worker or a cookie the
# Webapp left in a browser outlives it.
hermes_close_root_login() {
  local f
  f="$(hermes_root_login_marker)"
  [ ! -e "$f" ] || return 0
  if ! { mkdir -p "$(dirname "$f")" && date -u +%Y-%m-%dT%H:%M:%SZ | write_atomic "$f" 0644; }; then
    log "hermes: cannot write $f, so the site's root stays on the page"
    return 1
  fi
  log "hermes: the Webapp is served at this address from now on, so the page no longer takes the root password (rc hermes page makes a link that opens it)"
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
# a key without a line added at the end, the others kept, the file replaced whole in one write
# (write_atomic), mode 0600, so a reader never sees one key changed and the next one not. Fails on an
# odd count of key and value.
hermes_env_set() {
  local file="$1" line out="" i
  shift
  [ $# -gt 0 ] && [ $(($# % 2)) -eq 0 ] || return 1
  local -a kv=("$@")
  local -A seen=()
  while IFS= read -r line || [ -n "$line" ]; do
    for ((i = 0; i < ${#kv[@]}; i += 2)); do
      if [[ "$line" == "${kv[i]}="* ]]; then
        line="${kv[i]}=${kv[i + 1]}"
        seen["${kv[i]}"]=1
      fi
    done
    out+="$line"$'\n'
  done <"$file" || return 1
  for ((i = 0; i < ${#kv[@]}; i += 2)); do
    [ -n "${seen[${kv[i]}]+x}" ] || out+="${kv[i]}=${kv[i + 1]}"$'\n'
  done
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
# Never v2. Fails only when the release it stays at cannot be resolved. <image>, when given, is the
# one the given release resolved to already in this run (rc update's resolve_env_images): it is not
# asked of the registry again.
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
    [ -n "${2:-}" ] && image="$2" || image="$(resolve_image_digest "$ref")" || return 1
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

# hermes_write_status <state> <message> [<settings-json>] [<extra-json>]: the status the page shows,
# replaced atomically, mode 0644 (the page reads it). state is none, working, done or failed. settings
# is hermesctl.py's describe output, which holds no secret; without it the last settings are kept.
# extra is an object whose keys go at the top of the status (nous: the link and code of a Nous
# Portal sign-in the root unit waits for); the next status drops them. Drops both markers of a
# status that said the agent does not run.
hermes_write_status() {
  local f settings="${3:-}" extra="${4:-}" state="$1" message="$2"
  f="$(hermes_status_file)"
  # Any newer status replaces the one that said the agent was down (hermes_status_agent_down writes
  # the marker again after it), so the watch never says it runs again over a newer one.
  rm -f -- "$(hermes_agent_down_marker)" "$(hermes_agent_pending_marker)"
  # While the watch cannot check the running agent, every outcome says so: a later change does not
  # hide that the Webapp is off (hermes_watch_unchecked).
  case "$state" in
    done | failed | checking)
      if [ -e "$(hermes_watch_unchecked_marker)" ] && [[ "$message" != *"$VA_HERMES_WATCH_UNCHECKED_NOTE"* ]]; then
        [ "$state" = checking ] || state=failed
        message="${message:+$message }$VA_HERMES_WATCH_UNCHECKED_NOTE"
      fi
      ;;
  esac
  mkdir -p "$(dirname "$f")"
  if [ -z "$settings" ] || ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"$settings"; then
    settings="$(jq -c '.settings // {} | objects' "$f" 2>/dev/null)" || settings=""
    [ -n "$settings" ] || settings='{}'
  fi
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$extra" || extra='{}'
  # source: who wrote it when no change did (watch: the timer's check, HERMES_STATUS_SOURCE), so the
  # page heads it as the server's check, not as a change that failed.
  jq -n --arg s "$state" --arg m "$message" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson st "$settings" \
    --argjson x "$extra" --arg src "${HERMES_STATUS_SOURCE:-}" \
    '$x + {state: $s, message: $m, updated: $t, settings: $st} + (if $src == "" then {} else {source: $src} end)' |
    write_atomic "$f" 0644
}

# hermes_prepare_host <page-uid> <page-gid>: what the host keeps for the page and the root unit.
#   - /run/vps-apps-hermes/inbox and /run/vps-apps-hermes/links, the page user's (0700), and
#     /run/vps-apps-hermes/work, root's (0700), made now and at every boot by tmpfiles.d (before
#     Docker starts the page);
#   - the status directory (root, 0755, mounted read-only into the page) with "nothing set up yet";
#   - the path unit and the root service that applies a request, the daily update's timer, the
#     watch's (every fifteen minutes), enabled.
# Rewritten whole on every run; an existing status is kept. Every step checks its result, since the
# callers run it inside a condition, where errexit is off.
hermes_prepare_host() {
  local uid="$1" gid="$2" run unit_dir tmpfiles status_dir
  run="$(hermes_run_dir)"
  status_dir="$(dirname "$(hermes_status_file)")"
  if ! { mkdir -p "$run/inbox" "$run/links" "$run/work" "$status_dir" && chmod 0755 "$run" "$status_dir" &&
    chown "$uid:$gid" "$run/inbox" "$run/links" && chmod 0700 "$run/inbox" "$run/links" "$run/work"; }; then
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
# vps-apps hermes: the setup page's inbox and links, and the root unit's work directory (tmpfs).
d /run/vps-apps-hermes 0755 root root -
d /run/vps-apps-hermes/inbox 0700 $VA_PAGE_USER $VA_PAGE_USER -
d /run/vps-apps-hermes/links 0700 $VA_PAGE_USER $VA_PAGE_USER -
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
# The worst case, about 72 minutes: a change waits up to 15 minutes for the one before
# (VA_HERMES_LOCK_WAIT), a Nous Portal sign-in up to 15 minutes for the customer (hermes_nous_signin)
# and 5 more for the lock again (VA_HERMES_RELOCK_WAIT), hermesctl.py's apply and describe (5 each)
# and its precheck (up to 13, CHECK_TIMEOUT_MAX: 5 and 2 a profile), then the agent's restart (up to
# about 10) and the Webapp's first answer (VA_HERMES_WEBAPP_WAIT, 4).
TimeoutStartSec=80min
UNIT
  # Hermes's image follows its v1 line every day, alone (rc hermes update): a security release does
  # not wait for the customer's rc update. Persistent: a server that was off runs it when it starts.
  write_atomic "$unit_dir/vps-apps-hermes-update.service" 0644 <<UNIT || return 1
[Unit]
Description=vps-apps: Hermes Agent's image to the newest v1 release (rc hermes update)
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/opt/vps-apps/current/bin/rc hermes update
TimeoutStartSec=2h
UNIT
  write_atomic "$unit_dir/vps-apps-hermes-update.timer" 0644 <<UNIT || return 1
[Unit]
Description=vps-apps: Hermes Agent's image to the newest v1 release, daily

[Timer]
OnCalendar=daily
RandomizedDelaySec=4h
Persistent=true

[Install]
WantedBy=timers.target
UNIT
  # The watch (hermes_watch): the start guard's check in the running agent, every fifteen minutes (one
  # check costs a few seconds of CPU: Hermes's gateway code is imported to read the settings as it
  # does).
  write_atomic "$unit_dir/vps-apps-hermes-watch.service" 0644 <<UNIT || return 1
[Unit]
Description=vps-apps: Hermes Agent's settings checked while it runs (rc hermes watch)
After=docker.service

[Service]
Type=oneshot
Environment=VA_HERMES_WATCH_TIMER=yes
ExecStart=/opt/vps-apps/current/bin/rc hermes watch
# The longest check hermesctl.py allows (13 minutes, CHECK_TIMEOUT_MAX), then the Webapp's route
# taken away, the agent's restart and its start guard waited for (up to 3), and the status.
TimeoutStartSec=20min
UNIT
  write_atomic "$unit_dir/vps-apps-hermes-watch.timer" 0644 <<UNIT || return 1
[Unit]
Description=vps-apps: Hermes Agent's settings checked while it runs, every fifteen minutes

[Timer]
OnBootSec=5min
OnUnitActiveSec=15min

[Install]
WantedBy=timers.target
UNIT
  systemctl daemon-reload || return 1
  systemctl enable --now vps-apps-hermes-apply.path || return 1
  systemctl enable --now vps-apps-hermes-update.timer || return 1
  systemctl enable --now vps-apps-hermes-watch.timer
}

# hermes_prepare_page: the page user, the password check (page_auth_prepare), the host side, the
# Webapp's network (hermes_web_network), the agent's bridge fenced and the Webapp's sealed by the host
# firewall (fence_bridge, seal_bridge, then the rules written and loaded again; they are kept across
# reboots and Docker restarts as every rule of base/50-firewall.sh).
hermes_prepare_page() {
  local uid gid
  page_auth_prepare || return 1
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  hermes_prepare_host "$uid" "$gid" || return 1
  if ! fence_bridge "$VA_HERMES_BRIDGE" || ! seal_bridge "$VA_HERMES_WEB_BRIDGE" || ! firewall_apply; then
    log "hermes: cannot fence the agent's network ($VA_HERMES_BRIDGE) and seal the Webapp's ($VA_HERMES_WEB_BRIDGE) in the host firewall"
    return 1
  fi
  hermes_web_network
}

# hermes_web_network: the Webapp's network, made once: internal (no route out, no published port),
# its fixed subnet and gateway, and the bridge name the firewall seals. One that exists is checked to
# be exactly that and never changed or removed: when it is not, this fails and says so.
hermes_web_network() {
  local want got
  want="true $VA_HERMES_WEB_SUBNET $VA_HERMES_WEB_GATEWAY $VA_HERMES_WEB_BRIDGE"
  if got="$(docker network inspect --format '{{.Internal}} {{range .IPAM.Config}}{{.Subnet}} {{.Gateway}}{{end}} {{index .Options "com.docker.network.bridge.name"}}' \
    "$VA_HERMES_WEB_NETWORK" 2>/dev/null)"; then
    [ "$got" = "$want" ] && return 0
    log "hermes: the network $VA_HERMES_WEB_NETWORK exists as \"$got\", not \"$want\"; remove it (docker network rm $VA_HERMES_WEB_NETWORK) and run this again"
    return 1
  fi
  if ! docker network create --internal --subnet "$VA_HERMES_WEB_SUBNET" --gateway "$VA_HERMES_WEB_GATEWAY" \
    -o "com.docker.network.bridge.name=$VA_HERMES_WEB_BRIDGE" --label vps-apps=hermes "$VA_HERMES_WEB_NETWORK" >/dev/null; then
    log "hermes: cannot make the Webapp's network $VA_HERMES_WEB_NETWORK ($VA_HERMES_WEB_SUBNET): another network may use that range"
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
    [VA_SITE_ADDRS]="$(app_site_addrs)" [HERMES_MEM_LIMIT]="$mem" [VA_HOST]="$VA_HOST"
    [HERMES_CODE]="$(hermes_check_code)" [PAGE_CODE]="$(hermes_page_code)"
  )
  while IFS= read -r line || [ -n "$line" ]; do
    for key in "${!vars[@]}"; do
      line="${line//@${key}@/"${vars[$key]}"}"
    done
    out+="$line"$'\n'
  done <"$VA_APP_DIR/env.tmpl"
  printf '%s' "$out" | write_atomic "$data/.env" 0600
}

# app_up_setup: the agent and the page, the page without exposure, the server's pairing lock and pinned
# settings made first (hermes_pairing_lock, hermes_managed_write: the agent's start guard refuses
# without them; no agent runs yet, so the floor's names alone). The agent starts with nothing to talk
# to until the page sets a provider and a chat platform.
app_up_setup() {
  hermes_pairing_lock || return 1
  hermes_managed_write floor || return 1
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
    hermes_ctl_exec "$1"
  else
    hermes_ctl_image "$1"
  fi
}

# hermes_ctl_exec <command>: hermesctl.py <command> in the agent's running container only (fails when
# it does not run).
hermes_ctl_exec() {
  app_compose exec -T --user "$VA_HERMES_UID:$VA_HERMES_UID" -e HOME=/opt/data hermes \
    /opt/hermes/.venv/bin/python -I /opt/vps-apps/hermesctl.py "$1"
}

# hermes_ctl_image <command>: hermesctl.py <command> in a container of its own from the image the
# .env names now, as the user hermes, with the agent's data volume (rc update checks a new release
# so, before the agent runs it).
hermes_ctl_image() {
  app_compose run --rm --no-deps -T --user "$VA_HERMES_UID:$VA_HERMES_UID" -e HOME=/opt/data \
    --entrypoint /opt/hermes/.venv/bin/python hermes-run -I /opt/vps-apps/hermesctl.py "$1"
}

# hermes_cli <args...>: Hermes's own command line (hermes <args...>) as the user hermes in the agent's
# running container, stdin passed on.
hermes_cli() {
  app_compose exec -T --user "$VA_HERMES_UID:$VA_HERMES_UID" -e HOME=/opt/data -e PYTHONUNBUFFERED=1 hermes \
    /opt/hermes/bin/hermes "$@"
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
  hermes_route_down
  if ! app_compose up -d; then
    log "hermes: cannot bring the setup stack up before exposing"
    return 1
  fi
  if ! page_retry page_login_enforced_inside hermes_page_exec "$VA_HERMES_PAGE_PREFIX"; then
    log "hermes: refusing to expose, the page does not enforce its login or the password check does not answer"
    return 1
  fi
  : >"$(app_data_dir)/exposed"
  set_site_mode app
  if ! app_compose up -d; then
    log "hermes: starting the exposed stack failed"
    hermes_route_down
    app_compose down || true
    rm -f "$(app_data_dir)/exposed"
    set_site_mode failed
    return 1
  fi
  hermes_sync_route || log "hermes: the site's root stays on the page for now (hermes_sync_route)"
}

# app_ready_check: over HTTPS on the server's own name, the page answers /_server/healthz and shows a
# visitor without a session the login and nothing else (its password form, or once the Webapp was
# served here the closed login that names rc hermes page: page_closed_answer), the password check
# answers, and the agent's start guard passed (its container running alone says nothing: the guard
# checks for about 15 s).
app_ready_check() {
  local body
  body="$(curl -fsS --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST$VA_HERMES_PAGE_PREFIX/healthz")" || return 1
  [ "$body" = ok ] || return 1
  page_login_enforced_https "$VA_HERMES_PAGE_PREFIX" || return 1
  [ "$(hermes_guard_state | head -n 1)" = passed ]
}

# app_domain_added <domain>: rewrite the address list from the host and /etc/vps-apps/domains and
# recreate the page with the new labels, then the root's route (hermes_sync_route), whose labels name
# the same sites: the proxy merges the two only while both list the same names. The Webapp stays on
# the server's own name alone (its public_url, which its sign-in's callback is registered for); an
# extra domain serves the page, whose / leads to /_server/. Holds the lock (hermes_hold_lock).
app_domain_added() {
  # With the lock until rc domain add ends: the .env is written whole, and a change of the Webapp's
  # mode from the page meanwhile would be lost.
  hermes_hold_lock "rc domain add" || return 1
  hermes_env_set "$(app_data_dir)/.env" VA_SITE_ADDRS "\"$(app_site_addrs)\"" || return 1
  # The agent on the image it runs (hermes_from): one the .env names that never ran here starts only
  # through an update's check.
  hermes_from "$(app_data_dir)/.env"
  HERMES_IMAGE="$HERMES_FROM" HERMES_IMAGE_REF="$HERMES_FROM_REF" app_compose up -d || return 1
  hermes_sync_route || log "hermes: the site's root stays on the page for now (hermes_sync_route)"
}

# hermes_backup <image>: "hermes backup" as the user hermes, from <image> (the one the agent runs now:
# the .env may already name the new one), with its data volume (hermesctl.py backup): a zip of the
# whole of /opt/data (settings, secrets, sessions, skills) in /opt/data/backups
# (hermes-backup-<time>.zip, mode 0600), the newest three kept (-k 3). Hermes leaves that folder out
# of every archive, so no backup holds an earlier one (live test 8: each held all the earlier ones,
# 9.5 MB, then 17.8, 28.4, 57); the zips an earlier version left at the top of /opt/data are moved
# there first, and an older one the newest holds is removed. Restore with "hermes import <zip>"
# (website/docs/user-guide/backup-and-transfer.md). What it says (counts, paths and an error, never a
# file's content: hermes_cli/backup.py, run_backup) goes to the install log, its last 20 lines. Sets
# HERMES_BACKUP_NAME to the archive it says it completed (nothing for one it calls incomplete).
hermes_backup() {
  local raw out rc=0
  HERMES_BACKUP_NAME=""
  [ -n "${1:-}" ] || return 1
  raw="$(HERMES_IMAGE="$1" app_compose run --rm --no-deps -T --user "$VA_HERMES_UID:$VA_HERMES_UID" -e HOME=/opt/data \
    --entrypoint /opt/hermes/.venv/bin/python hermes-run -I /opt/vps-apps/hermesctl.py backup </dev/null 2>&1)" || rc=$?
  raw="$(printf '%s\n' "$raw" | tr -cd '[:print:]\n')"
  out="$(printf '%s\n' "$raw" | grep . | tail -n 20 | tr '\n' ' ')"
  if [ "$rc" -ne 0 ]; then
    log "hermes: hermes backup failed (exit $rc): ${out% }"
    return 1
  fi
  log "hermes: hermes backup: ${out% }"
  # The archive it made, from the one line that names it (hermes_cli/backup.py, run_backup: "Backup
  # complete: <path>"); the prune line after it gives a count, never a name, and no other line counts.
  HERMES_BACKUP_NAME="$(sed -n 's#^Backup complete: /opt/data/backups/\(hermes-backup-[A-Za-z0-9._-]*\.zip\)$#\1#p' <<<"$raw" | tail -n 1)"
  [ -n "$HERMES_BACKUP_NAME" ] || log "hermes: hermes backup did not say it completed an archive; no earlier try's backup is replaced by name"
}

# hermes_move_backup_record: the move the last backup before a move was made for (its new image) and
# that backup's name in the agent's volume. Only a try that did not complete keeps it: a move that
# completed removes it (app_update_config for rc update, hermes_update_image once the new release
# runs), so a later move to the same release never takes that move's backup for an earlier try's.
hermes_move_backup_record() {
  printf '%s/update-backup\n' "$(app_data_dir)"
}

# hermes_move_backup <new-image> <old-image>: the backup before a move to <new-image>, made from
# <old-image> (hermes_backup). The one an earlier try of the same move made (a check that could not
# run, a release that did not keep running) is removed first: it holds less than the new one, and
# tries that fail day after day would otherwise push every older backup out of the newest three. A
# move to another release keeps it, and so does one after a move that completed (its record is gone).
hermes_move_backup() {
  local rec prev
  rec="$(hermes_move_backup_record)"
  if [ "$(hermes_env_get "$rec" HERMES_IMAGE_NEW 2>/dev/null)" = "$1" ]; then
    prev="$(hermes_env_get "$rec" HERMES_BACKUP 2>/dev/null)"
    if [[ "$prev" =~ ^hermes-backup-[A-Za-z0-9._-]+\.zip$ ]] &&
      ! HERMES_IMAGE="$2" app_compose run --rm --no-deps -T --user "$VA_HERMES_UID:$VA_HERMES_UID" \
        --entrypoint rm hermes-run -f -- "/opt/data/backups/$prev" </dev/null >/dev/null 2>&1; then
      log "hermes: the backup an earlier try of this move made ($prev) could not be removed"
    fi
  fi
  rm -f -- "$rec"
  hermes_backup "$2" || return 1
  [ -z "$HERMES_BACKUP_NAME" ] ||
    printf 'HERMES_IMAGE_NEW=%s\nHERMES_BACKUP=%s\n' "$1" "$HERMES_BACKUP_NAME" | write_atomic "$rec" 0600 || true
}

hermes_update_record() {
  printf '%s/update-previous\n' "$(app_data_dir)"
}

# hermes_rejected_record: the release app_update_config refused on this server (its image, pinned
# by digest, and its tag) and the check that refused it (hermes_check_code), so app_update_env does
# not move to it again; a newer one is tried, and the same one again once the check changed.
hermes_rejected_record() {
  printf '%s/rejected-release\n' "$(app_data_dir)"
}

# hermes_check_code: the SHA-256 of the check's own code (hermesctl.py and rules.py, as this code of
# vps-apps has them).
hermes_check_code() {
  cat "$VA_APP_DIR/hermesctl.py" "$VA_APP_DIR/rules.py" | sha256sum | cut -d ' ' -f 1
}

# hermes_page_code: the SHA-256 of the code the page's container mounts (compose.yml).
hermes_page_code() {
  cat "$VA_APP_DIR/page.py" "$VA_APP_DIR/rules.py" "$VA_APP_DIR/../_page-common/pagelib.py" | sha256sum | cut -d ' ' -f 1
}

# hermes_running_code <hermes|page>: the SHA-256 of the code the running container of the agent or
# the page mounts, counted as hermes_check_code and hermes_page_code count this code's. Fails when it
# cannot be read: the container does not run, or nothing came back (the empty input's SHA-256).
hermes_running_code() {
  local code
  local -a files
  case "$1" in
    hermes) files=(/opt/vps-apps/hermesctl.py /opt/vps-apps/rules.py) ;;
    page) files=(/app/hermes/page.py /app/hermes/rules.py /app/_page-common/pagelib.py) ;;
    *) return 1 ;;
  esac
  code="$(
    set -o pipefail
    app_compose exec -T "$1" cat "${files[@]}" </dev/null 2>/dev/null | sha256sum | cut -d ' ' -f 1
  )" || return 1
  [[ "$code" =~ ^[0-9a-f]{64}$ ]] && [ "$code" != e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 ] || return 1
  printf '%s\n' "$code"
}

# hermes_stale_code: one line for each running container whose code is not this code's ("the
# agent", "the server page"): the code link moved and the container was not made again since (an rc
# update that stopped before its compose up). Nothing for one whose code cannot be read.
hermes_stale_code() {
  local code
  if code="$(hermes_running_code hermes)" && [ "$code" != "$(hermes_check_code)" ]; then
    echo "the agent"
  fi
  if code="$(hermes_running_code page)" && [ "$code" != "$(hermes_page_code)" ]; then
    echo "the server page"
  fi
}

# hermes_reject_release <image> <ref>: the release recorded as refused here (hermes_rejected_record).
hermes_reject_release() {
  printf 'HERMES_IMAGE=%s\nHERMES_IMAGE_REF=%s\nHERMES_CHECK_CODE=%s\n' "$1" "$2" "$(hermes_check_code)" |
    write_atomic "$(hermes_rejected_record)" 0600
}

# hermes_unchecked_record: the release whose check could not run on this server (hermesctl.py exit 70,
# in the pre-flight or at its start), with its tag, the check's code and since when (UTC): it is
# tried again at the next update, backed up only once its check passed, right before its start (the
# agent ran the old release meanwhile, so an older backup would miss what changed since; a check that
# keeps failing makes none), and the daily update does not fail again for it. rc status names it. Any
# other outcome of its pre-flight check drops it (app_update_config); a start guard that could not run
# marks it again (hermes_update_image), and a start rc update saw pass drops it (app_update_check).
hermes_unchecked_record() {
  printf '%s/unchecked-release\n' "$(app_data_dir)"
}

# hermes_mark_unchecked <image> <ref> [<since>]: the release recorded as one whose check could not run
# here, since <since>, or since the time the record already has for the same image, or now.
hermes_mark_unchecked() {
  local f since="${3:-}"
  f="$(hermes_unchecked_record)"
  if [ -z "$since" ] && [ -f "$f" ] && [ "$(hermes_env_get "$f" HERMES_IMAGE)" = "$1" ]; then
    since="$(hermes_env_get "$f" HERMES_SINCE)"
  fi
  [ -n "$since" ] || since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf 'HERMES_IMAGE=%s\nHERMES_IMAGE_REF=%s\nHERMES_CHECK_CODE=%s\nHERMES_SINCE=%s\n' \
    "$1" "$2" "$(hermes_check_code)" "$since" | write_atomic "$f" 0600
}

# hermes_retried_unchecked <image>: the image is the one recorded as unchecked, by this same check.
hermes_retried_unchecked() {
  local f
  f="$(hermes_unchecked_record)"
  [ -f "$f" ] && [ "$(hermes_env_get "$f" HERMES_IMAGE)" = "$1" ] &&
    [ "$(hermes_env_get "$f" HERMES_CHECK_CODE)" = "$(hermes_check_code)" ]
}

# VA_HERMES_LATER_MAX: how many checks in a row that could not run this time (hermesctl.py exit 75)
# are taken as a fault that repeats: the update says so in rc status (hermes_mark_later), the watch
# restarts the agent so its start guard decides (hermes_watch).
VA_HERMES_LATER_MAX=3

# hermes_later_record: the release whose pre-flight check could not run this time (75), the update's
# runs in a row that said so and since when.
hermes_later_record() {
  printf '%s/update-later\n' "$(app_data_dir)"
}

# hermes_mark_later <image> <ref>: one more update in a row whose check of <image> could not run this
# time; said in the install log once it reaches VA_HERMES_LATER_MAX.
hermes_mark_later() {
  local f n=0 since
  f="$(hermes_later_record)"
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if [ "$(hermes_env_get "$f" HERMES_IMAGE 2>/dev/null)" = "$1" ]; then
    n="$(hermes_env_get "$f" HERMES_LATER 2>/dev/null)"
    [[ "$n" =~ ^[0-9]{1,6}$ ]] || n=0
    since="$(hermes_env_get "$f" HERMES_SINCE 2>/dev/null)"
  fi
  n=$((n + 1))
  printf 'HERMES_IMAGE=%s\nHERMES_IMAGE_REF=%s\nHERMES_LATER=%s\nHERMES_SINCE=%s\n' "$1" "$2" "$n" "$since" |
    write_atomic "$f" 0600 || return 1
  [ "$n" -ne "$VA_HERMES_LATER_MAX" ] ||
    log "hermes: the check of $2 could not run $n times in a row; rc status says so"
}

# hermes_unchecked <reasons>: the start guard's reasons say its check could not run at all (hermesctl.py,
# UNCHECKED), which says nothing of the settings.
hermes_unchecked() {
  [[ "$1" == "$VA_HERMES_UNCHECKED"* ]]
}

# hermes_hold_lock <command>: the lock every change of this app takes (hermes_with_lock, the apply
# unit, the watch), taken on fd 8 and held until <command> (rc update, rc restart, rc domain add)
# ends, so no page request, rc hermes command or timer changes the .env or the agent meanwhile, and
# the watch skips its turn. Nothing those commands run takes the lock again. Says when it waits, and
# fails when another change does not end within VA_HERMES_LOCK_WAIT seconds.
hermes_hold_lock() {
  local work
  work="$(hermes_run_dir)/work"
  mkdir -p "$work" && chmod 0700 "$work" || return 1
  exec 8>"$work/.lock" || return 1
  flock -n 8 && return 0
  echo "$1: waiting for another change of Hermes Agent to end (the server page, rc hermes or its timers), up to $(((VA_HERMES_LOCK_WAIT + 59) / 60)) minutes" >&2
  if ! flock -w "$VA_HERMES_LOCK_WAIT" 8; then
    echo "$1: another change of Hermes Agent is being applied (the server page, rc hermes or its timers); run $1 again when it is done" >&2
    return 1
  fi
}

# app_update_lock: rc update's first hook: the lock, until rc update ends (hermes_hold_lock).
app_update_lock() {
  hermes_hold_lock "rc update"
}

# app_restart: rc restart's restart for this app: the stack stopped and started, as rc restart does
# for an app without this hook, with the lock held until rc restart ends (hermes_hold_lock), so the
# watch and the page's changes wait while the agent restarts and rc restart waits for it.
app_restart() {
  hermes_hold_lock "rc restart" || return 1
  app_compose stop && app_compose start
}

# app_apply_env <env-file> <resolved-file>: rc update's hook in place of apply_env_images: only the
# image lines (<NAME>_IMAGE and <NAME>_IMAGE_REF) of the resolved file go into the .env, each set in
# one write (hermes_env_set); every other line stays as the .env has it now, never as it was when
# rc update read it. With them, the code the containers mount, by its SHA-256 (HERMES_CODE and
# PAGE_CODE, compose.yml's VPS_APPS_CODE): a bind mount of a file through the current link keeps the
# file it found when its container started, so rc update's compose up recreates a container only
# when this changed, and it then runs the new code. Written here, past every step that can stop rc
# update before anything changes, never earlier.
app_apply_env() {
  local line code page
  local -a kv=()
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" =~ ^([A-Za-z0-9_]+_IMAGE(_REF)?)=(.*)$ ]]; then
      kv+=("${BASH_REMATCH[1]}" "${BASH_REMATCH[3]}")
    fi
  done <"$2"
  if code="$(hermes_check_code)" && page="$(hermes_page_code)"; then
    [ "$(hermes_env_get "$1" HERMES_CODE)" = "$code" ] || kv+=(HERMES_CODE "$code")
    [ "$(hermes_env_get "$1" PAGE_CODE)" = "$page" ] || kv+=(PAGE_CODE "$page")
  else
    log "hermes: the SHA-256 of the code the containers mount could not be read, so they may keep the code they started with until rc restart"
  fi
  [ "${#kv[@]}" -gt 0 ] || return 0
  hermes_env_set "$1" "${kv[@]}"
}

# app_update_code <env-file>: rc update's hook when it can change no image (a digest that could not
# be resolved, as at Docker Hub's pull limit, or a release the app refused). A server moved to newer
# code runs rc update right after the move, and the agent and the page would keep the hermesctl.py
# and page.py they started with (app_apply_env says why) while rc status reads the new ones. So the
# codes are written as app_apply_env writes them, and when they changed, or a running container's
# code is not this code's (hermes_stale_code), the stack comes up on the images it has (nothing is
# pulled), which makes those containers again, and app_update_check proves the page's login. A failure
# of either fails the hook. Unless the running agent runs another image than the .env names: rc update
# puts the image lines back when its pull fails, so this is an update that stopped some other way, or
# a hand edit, and that image's check (app_update_config's precheck) never ran here. compose up would
# start it anyway, and a release whose settings check refuses it would take the agent down, which the
# precheck exists to prevent. So nothing is made again, and the hook fails saying why. The image is
# read from the agent's container, a stopped one too (hermes_agent_image): a stopped agent that ran
# another image is not started on the .env's either. Only with no container of the agent at all is
# there nothing to keep: the stack comes up as before (its start guard checks it).
app_update_code() {
  local before running want
  before="$(hermes_env_get "$1" HERMES_CODE) $(hermes_env_get "$1" PAGE_CODE)"
  app_apply_env "$1" /dev/null || return 1
  if [ "$(hermes_env_get "$1" HERMES_CODE) $(hermes_env_get "$1" PAGE_CODE)" = "$before" ] &&
    [ -z "$(hermes_stale_code)" ]; then
    return 0
  fi
  want="$(hermes_env_get "$1" HERMES_IMAGE)"
  running="$(hermes_agent_image)"
  if [ -n "$running" ] && [ "$running" != "$want" ]; then
    log "hermes: the agent was not made again for this server's code: it runs $running and $1 names $want, whose check has not run here"
    echo "rc update: Hermes Agent runs another image than $1 names, one whose check has not run on this server, so it is not started from here; the next rc update that can pull checks it first" >&2
    return 1
  fi
  log "hermes: rc update changes no image; the agent and the page are made again on the images they have, for this server's code"
  app_compose up -d && app_update_check
}

# app_update_env <env-file> <out-file>: rc update's hook. Every image re-resolved from its tag
# (lib/images.sh), then the newest v1 release of Hermes from the one the .env names (hermes_newest).
# When Hermes's image changes, the image it replaces is recorded for app_update_config
# (hermes_update_record, root's only), which backs the agent's data up from it once the new image is
# pulled, before its check. A release app_update_config refused here
# before (hermes_rejected_record, the same image) is not moved to again: Hermes stays where it is
# until a newer release is out. Says on stdout what rc update prints once the move happened. A tag that is not a v1 release (latest
# or stable, set by hand) is re-resolved as it is, so it follows that tag, to v2 too;
# app_update_config checks whatever it brings. The image it moves from, and its tag, are the ones the
# agent runs (hermes_from) when the .env names another, one whose check never ran here.
app_update_env() {
  local ref found cur cur_ref new record rejected named
  record="$(hermes_update_record)"
  rejected="$(hermes_rejected_record)"
  rm -f -- "$record" "$(hermes_env_named_note)"
  resolve_env_images "$1" "$2" || return 1
  ref="$(hermes_env_get "$2" HERMES_IMAGE_REF)"
  if [[ "$ref" =~ ^.+:v1\.[0-9]+\.[0-9]+$ ]]; then
    found="$(hermes_newest "$ref" "$(hermes_env_get "$2" HERMES_IMAGE)")" || return 1
    hermes_env_set "$2" HERMES_IMAGE_REF "${found%% *}" HERMES_IMAGE "${found#* }" || return 1
  fi
  new="$(hermes_env_get "$2" HERMES_IMAGE)"
  hermes_from "$1"
  cur="$HERMES_FROM" cur_ref="$HERMES_FROM_REF"
  if [ "$cur" != "$(hermes_env_get "$1" HERMES_IMAGE)" ]; then
    # The .env names an image the agent never ran (app_update_code says how): the move is from the
    # image it runs, so the one the .env names is backed up for and checked like any new release.
    log "hermes: the agent runs $cur, not the image $1 names ($(hermes_env_get "$1" HERMES_IMAGE)); the update moves from the one it runs"
  fi
  [ "$new" != "$cur" ] || return 0
  if [ -f "$rejected" ] && [ "$(hermes_env_get "$rejected" HERMES_CHECK_CODE)" != "$(hermes_check_code)" ]; then
    # Refused by a check that has changed since (a newer vps-apps): that release is tried again.
    rm -f -- "$rejected"
  fi
  if [ -f "$rejected" ] && [ "$new" = "$(hermes_env_get "$rejected" HERMES_IMAGE)" ]; then
    echo "rc update: Hermes Agent's release $(hermes_env_get "$2" HERMES_IMAGE_REF) did not pass its check on this server before, so it stays on $cur_ref until a newer release is out"
    hermes_env_set "$2" HERMES_IMAGE "$cur" HERMES_IMAGE_REF "$cur_ref" || return 1
    # Said once rc update applied the out file, after its pull (app_update_config), never before.
    named="$(hermes_env_named_words "$1" "$(hermes_env_get "$1" HERMES_IMAGE)" "$(hermes_env_get "$1" HERMES_IMAGE_REF)" "$cur" "$cur_ref")"
    if [ -n "$named" ]; then
      mkdir -p "$(dirname "$(hermes_env_named_note)")"
      printf '%s\n' "$named" | write_atomic "$(hermes_env_named_note)" 0600 || true
    fi
    return 0
  fi
  if hermes_retried_unchecked "$new"; then
    log "hermes: $(hermes_env_get "$2" HERMES_IMAGE_REF) is tried again after its check could not run"
  fi
  # The record of the same release is kept for its date (rc status), and dropped by its check's
  # outcome.
  if [ "$(hermes_env_get "$(hermes_unchecked_record)" HERMES_IMAGE 2>/dev/null)" != "$new" ]; then
    rm -f -- "$(hermes_unchecked_record)"
  fi
  # The backup waits until the new image is pulled, right before its check (app_update_config): a
  # pull that fails makes none, and the one made holds what the agent did until then.
  # With what the .env named before rc update wrote it: a rollback that names another says so.
  printf 'HERMES_IMAGE=%s\nHERMES_IMAGE_REF=%s\nHERMES_IMAGE_NEW=%s\nHERMES_BACKUP_PENDING=yes\nHERMES_ENV_IMAGE=%s\nHERMES_ENV_REF=%s\n' \
    "$cur" "$cur_ref" "$new" "$(hermes_env_get "$1" HERMES_IMAGE)" "$(hermes_env_get "$1" HERMES_IMAGE_REF)" |
    write_atomic "$record" 0600 || return 1
  # Printed by rc update only once the move happened (bin/rc.d/update.sh).
  echo "rc update: Hermes Agent moved to $(hermes_env_get "$2" HERMES_IMAGE_REF); its data was backed up first, to /opt/data/backups/hermes-backup-<time>.zip in its volume (the newest three are kept)"
}

# app_update_config: rc update's hook once the new images are pulled, before anything restarts. When
# app_update_env moved Hermes to a new image (its record names the image the .env names now), first
# the backup (HERMES_BACKUP_PENDING, taken from the image it replaces: hermes_move_backup), before
# anything of the new release writes the agent's volume; then the check as the next start runs it (hermesctl.py
# precheck, in a throwaway container of the new image with the agent's own volume: the lock-down
# keys written back first, as the start does, so one changed over SSH never refuses a release), and
# the settings the page shows (describe). The precheck's harden is the start's, so nothing writes
# the lock-down again here. Sets HERMES_PREFLIGHT_RC to the check's exit (0 when it passed or did not
# run). When one fails:
#   - the .env gets the image it replaced back, so the agent keeps running the old image and a later
#     start uses it too;
#   - when the check refused the settings (its exit 78: a setting, or a config.yaml Hermes's writer
#     refused), the new release is remembered (hermes_rejected_record), so it is not tried again;
#     anything else (a container that could not run, a describe or backup that failed, a check that
#     could not run this time, its exit 75) is tried again at the next update;
#   - what the check said goes to the install log (the reasons name settings, never a value);
#   - it returns VA_UPDATE_KEPT: rc update goes on with everything else and fails at the end with
#     its message.
# A check that could not run at all (hermesctl.py exit 70, EX_SOFTWARE: a name of Hermes's own code
# it uses does not resolve) is recorded (hermes_mark_unchecked) and tried again at the next update,
# backed up again first; any other outcome of the check but 75 (it could not run this time, which
# says nothing of the record's cause) drops that record, since the check did run.
# A check that could not run this time (75) is counted (hermes_mark_later): rc status says so once it
# happened VA_HERMES_LATER_MAX times in a row for the same release; any other outcome drops the count.
# A record that names another image (an update that stopped before the .env changed) is dropped.
app_update_config() {
  local record env new new_ref old old_ref said="" ok=no check_rc=0 step=backup named
  HERMES_PREFLIGHT_RC=0
  record="$(hermes_update_record)"
  env="$(app_data_dir)/.env"
  # What app_update_env changed in the .env's image lines, now that rc update applied it.
  if [ -f "$(hermes_env_named_note)" ]; then
    named="$(head -n 1 "$(hermes_env_named_note)" | tr -cd '[:print:]')"
    rm -f -- "$(hermes_env_named_note)"
    log "hermes: $named"
    echo "rc update: $named" >&2
  fi
  [ -f "$record" ] || return 0
  new="$(hermes_env_get "$env" HERMES_IMAGE)"
  if [ "$(hermes_env_get "$record" HERMES_IMAGE_NEW)" != "$new" ]; then
    rm -f -- "$record"
    return 0
  fi
  old="$(hermes_env_get "$record" HERMES_IMAGE)"
  old_ref="$(hermes_env_get "$record" HERMES_IMAGE_REF)"
  new_ref="$(hermes_env_get "$env" HERMES_IMAGE_REF)"
  if [ "$(hermes_env_get "$record" HERMES_BACKUP_PENDING)" != yes ] || hermes_move_backup "$new" "$old"; then
    step=check
    # The pins with the names the new release reports (its registry: hermesctl.py names in a
    # container of the new image), the values root's own, before its check, which refuses a name they
    # miss. Names that cannot be read are a check that could not run: 70 when Hermes's code is not what
    # hermesctl.py knows, else 75 (tried again).
    hermes_managed_write image || check_rc=$?
    if [ "$check_rc" -ne 0 ]; then
      [ "$check_rc" -eq 70 ] || check_rc=75
      said="vps-apps: the server's pinned settings could not be written with the names the new release reports"
    else
      said="$(hermes_ctl_image precheck </dev/null 2>&1)" || check_rc=$?
    fi
    HERMES_PREFLIGHT_RC="$check_rc"
    if [ "$check_rc" -eq 0 ] && hermes_ctl_image describe </dev/null 2>/dev/null | jq -e 'type == "object"' >/dev/null 2>&1; then
      ok=yes
    fi
    if [ "$check_rc" -eq 70 ]; then
      hermes_mark_unchecked "$new" "$new_ref" || true
    elif [ "$check_rc" -ne 75 ]; then
      # 75 (EX_TEMPFAIL): it could not check this time, which says nothing of the record's cause.
      rm -f -- "$(hermes_unchecked_record)"
    fi
    if [ "$check_rc" -eq 75 ]; then
      hermes_mark_later "$new" "$new_ref" || true
    else
      rm -f -- "$(hermes_later_record)"
    fi
  fi
  if [ "$ok" = yes ]; then
    rm -f -- "$record" "$(hermes_rejected_record)"
    # rc update keeps the new release from here, so the move completed; the daily update completes it
    # only once the release runs (hermes_update_image).
    [ -n "${HERMES_MOVE_COMPLETES_LATER:-}" ] || rm -f -- "$(hermes_move_backup_record)"
    return 0
  fi
  if [ -z "$old" ] || ! hermes_env_set "$env" HERMES_IMAGE "$old" HERMES_IMAGE_REF "$old_ref"; then
    echo "rc update: Hermes Agent's new release $new_ref does not pass its check with this server's settings, and the image it replaced could not be put back in $env" >&2
    return 1
  fi
  hermes_env_named "rc update" "$env" "$(hermes_env_get "$record" HERMES_ENV_IMAGE)" "$(hermes_env_get "$record" HERMES_ENV_REF)" \
    "$old" "$old_ref" >&2
  rm -f -- "$record"
  if [ "$step" = backup ]; then
    log "hermes: the new release $new_ref was not tried again: its backup failed; back on $old_ref, and tried again at the next update"
    echo "rc update: Hermes Agent's backup (hermes backup) failed, so it stays on $old_ref; the next update tries $new_ref again. What it said is in $(p /var/log/vps-apps-install.log)" >&2
    return "$VA_UPDATE_KEPT"
  fi
  if [ "$check_rc" -ne 78 ]; then
    said="$(printf '%s\n' "$said" | tr -cd '[:print:]\n' | grep . | tail -n 5 | tr '\n' ' ')"
    log "hermes: the new release $new_ref could not be checked (hermesctl.py precheck exit $check_rc, or describe failed): ${said:-nothing said}; back on $old_ref, and tried again at the next update"
    echo "rc update: Hermes Agent's new release $new_ref could not be checked against this server's settings, so it stays on $old_ref; the next update tries it again. What went wrong is in $(p /var/log/vps-apps-install.log)" >&2
    return "$VA_UPDATE_KEPT"
  fi
  hermes_reject_release "$new" "$new_ref" || true
  said="$(printf '%s\n' "$said" | grep '^vps-apps: ' | tr -cd '[:print:]\n' | tail -n 20 | tr '\n' ' ')"
  log "hermes: the new release $new_ref did not pass: ${said:-hermesctl.py check refused}; back on $old_ref"
  echo "rc update: Hermes Agent's new release $new_ref does not pass its check with this server's settings, so it stays on $old_ref; rc update tries it again only once a newer release is out. What the check said is in $(p /var/log/vps-apps-install.log)" >&2
  return "$VA_UPDATE_KEPT"
}

# app_fill_env <env-file>: rc update's hook for a server installed before these keys: the agent's
# memory limit (HERMES_MEM_LIMIT, from the server's RAM), the Webapp's mode (public) and its address,
# each added when missing, and VA_HOST, which the root's route names; an address at the site's root
# (before the Webapp moved under /app) moved to https://<server>/app. Every other line is kept. A
# server whose .env still says the site's root went to the Webapp (HERMES_ROOT_UPSTREAM, before the
# route had a container of its own) served it here already, so the page's root login is closed.
app_fill_env() {
  local mem add=""
  if grep -qxF "HERMES_ROOT_UPSTREAM=$VA_HERMES_WEB_ADDRESS:$VA_HERMES_WEBAPP_PORT" "$1"; then
    hermes_close_root_login || return 1
  fi
  if [ "$(hermes_env_get "$1" HERMES_WEBAPP_URL)" = "https://$VA_HOST" ]; then
    # The Webapp was at the site's root before it moved under /app (compose.expose.yml).
    hermes_env_set "$1" HERMES_WEBAPP_URL "https://$VA_HOST$VA_HERMES_WEBAPP_PATH" || return 1
  fi
  if ! grep -q '^HERMES_MEM_LIMIT=' "$1"; then
    mem="$(hermes_mem_limit)" || return 1
    add+="HERMES_MEM_LIMIT=$mem"$'\n'
  fi
  grep -q '^HERMES_WEBAPP=' "$1" || add+="HERMES_WEBAPP=public"$'\n'
  grep -q '^HERMES_WEBAPP_URL=' "$1" || add+="HERMES_WEBAPP_URL=https://$VA_HOST$VA_HERMES_WEBAPP_PATH"$'\n'
  grep -q '^VA_HOST=' "$1" || add+="VA_HOST=$VA_HOST"$'\n'
  [ -n "$add" ] || return 0
  {
    cat "$1"
    [ -z "$(tail -c 1 "$1")" ] || printf '\n'
    printf '%s' "$add"
  } | write_atomic "$1" 0600
}

# app_update_host: rc update's first hook, under its lock: the page's host side and the apply unit,
# as this code writes them, then the server's pairing lock and pinned settings (hermes_pairing_lock,
# hermes_managed_migrate), before anything makes the agent again: a server pinned before this code
# gets its allow-lists taken over once. A take-over that refuses an entry stops rc update here, before
# anything changed (hermes_managed_migrate says why).
app_update_host() {
  hermes_prepare_page || return 1
  hermes_pairing_lock || return 1
  hermes_managed_migrate
}

# app_update_check: rc update's last hook: the proxy back on the Webapp's network and the site's root
# where it belongs (rc update may have made a new proxy container: hermes_sync_route), then the page's
# login proven over HTTPS (page_retry, while the proxy reads the new labels). When it cannot be
# proven, the page is stopped and the Webapp's route taken away, so the site stays closed. Once the
# agent started (its start guard passed), a record that its release's check could not run
# (hermes_unchecked_record) is dropped: that check ran.
app_update_check() {
  hermes_sync_route || log "hermes: the site's root stays on the page for now (hermes_sync_route)"
  if page_retry app_ready_check; then
    if [ "$(hermes_env_get "$(hermes_unchecked_record)" HERMES_IMAGE 2>/dev/null)" = "$(hermes_env_get "$(app_data_dir)/.env" HERMES_IMAGE)" ]; then
      rm -f -- "$(hermes_unchecked_record)"
    fi
    return 0
  fi
  log "hermes: the page login cannot be proven after rc update, or the agent does not run; the page is stopped"
  hermes_route_down || true
  app_compose stop page || true
  return 1
}

# app_restart_check: rc restart waits for the page and the agent, as app_ready_check; a start guard
# that refused ends the wait at once (VA_RESTART_REFUSED), with its reasons. Once it passes, a page
# that says the agent does not run or does not start (hermes_agent_down_marker) is told it runs again,
# by rc restart, which did it (the watch would otherwise say so as the guard's own next try).
app_restart_check() {
  local g
  g="$(hermes_guard_state)" || g=""
  if [ "$(head -n 1 <<<"$g")" = refused ]; then
    echo "rc restart: $(hermes_refusal "$g")" >&2
    return "$VA_RESTART_REFUSED"
  fi
  app_ready_check || return
  if [ -e "$(hermes_agent_down_marker)" ]; then
    log "hermes: rc restart restarted the agent, and it runs again"
    hermes_refresh_status "The agent was restarted over SSH (rc restart), and it runs again."
  fi
  return 0
}

# app_status: rc status's last lines: the agent's settings and whether the gateway connected each chat
# platform, asked of the running agent once its start guard passed, else what the page last read
# (without connections); a running container whose code is not this server's (hermes_stale_code);
# and why the agent does not start, when its guard refused. When the running agent's settings cannot
# be read, the Webapp's mode is the one the .env names (HERMES_WEBAPP, which rc and the page write),
# said as configured: what the page last read may be older than the last change.
app_status() {
  local f g settings="" held="" u configured="" running=yes
  f="$(hermes_status_file)"
  [ ! -e "$(hermes_watch_unchecked_marker)" ] || held=yes
  [ -n "$(hermes_agent_id)" ] || running=no
  g="$(hermes_guard_state)" || g=""
  if [ "$(head -n 1 <<<"$g")" = passed ]; then
    settings="$(hermes_ctl describe </dev/null 2>/dev/null)" || settings=""
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$settings" || settings=""
  fi
  if [ -z "$settings" ]; then
    configured="$(hermes_env_get "$(app_data_dir)/.env" HERMES_WEBAPP)"
    case "$configured" in public | private | off) ;; *) configured="" ;; esac
    if [ -r "$f" ]; then
      settings="$(jq -c '.settings // {} | del(.connections)' "$f" 2>/dev/null)" || settings=""
    fi
    if [ -z "$settings" ] && [ -n "$configured" ]; then settings='{}'; fi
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
                 else "" end)),
        ((.webapp // {}) as $w
          | if $held == "yes" and ($w.mode // "") != "private" and ($w.mode // "") != "off" and $configured != "private" and $configured != "off"
              then (if $running == "yes" then "  Webapp: off the internet, because the settings of the running agent could not be checked; the agent keeps running"
                    else "  Webapp: off the internet, because the settings of the agent could not be checked; the agent is not running" end)
            elif $configured == "public" then "  Webapp: public, as configured " + $unread
            elif $configured == "private" then "  Webapp: private, through an SSH tunnel to " + $addr + ":9120, as configured " + $unread
            elif $configured == "off" then "  Webapp: off, as configured " + $unread
            elif ($w.mode // "") == "" then empty
            elif $w.mode == "public" and $w.enabled then "  Webapp: on at " + $url + "/app/ (sign-in: " + (($w.signin // []) | map(select(. == "nous" or . == "oidc")) | join(", ")) + ")"
            elif $w.mode == "public" then "  Webapp: public, and off until a sign-in through Nous Portal or OIDC is set up (the server page, " + $url + "/_server/)"
            elif $w.mode == "private" then "  Webapp: private, through an SSH tunnel to " + $addr + ":9120" + (if $w.enabled then "" else ", off until a sign-in is set up" end)
            else "  Webapp: off" end)' --arg url "https://$VA_HOST" --arg addr "$VA_HERMES_WEB_ADDRESS" --arg held "$held" \
      --arg running "$running" --arg configured "$configured" --arg unread "(the agent's settings cannot be read right now)" \
      <<<"$settings" 2>/dev/null || true
  fi
  u="$(hermes_unchecked_record)"
  if [ -f "$u" ]; then
    printf '  Update: %s is tried again every day; its check could not run on this server since %s\n' \
      "$(hermes_env_get "$u" HERMES_IMAGE_REF | tr -cd '[:print:]')" "$(hermes_env_get "$u" HERMES_SINCE | tr -cd '[:print:]')"
  fi
  u="$(hermes_later_record)"
  if [ -f "$u" ] && [ "$(hermes_env_get "$u" HERMES_LATER)" -ge "$VA_HERMES_LATER_MAX" ] 2>/dev/null; then
    printf '  Update: the check of %s could not run on this server the last %s times (since %s); rc logs hermes says why\n' \
      "$(hermes_env_get "$u" HERMES_IMAGE_REF | tr -cd '[:print:]')" "$(hermes_env_get "$u" HERMES_LATER | tr -cd '0-9')" \
      "$(hermes_env_get "$u" HERMES_SINCE | tr -cd '[:print:]')"
  fi
  if [ "$(cat "$(hermes_watch_later_restart_record)" 2>/dev/null)" = held ]; then
    printf '  Watch: the check could not run %s times in a row, even after one restart of the agent; it is not restarted again, and the Webapp stays off the internet until a check passes (%s says why)\n' \
      "$VA_HERMES_LATER_MAX" "$(p /var/log/vps-apps-install.log)"
  fi
  case "$(hermes_stale_code | paste -sd ' ' -)" in
    "the agent the server page") echo "  Code: the agent and the server page run other code than this server's (/opt/vps-apps/current); run rc update" ;;
    "the agent") echo "  Code: the agent runs other code than this server's (/opt/vps-apps/current); run rc update" ;;
    "the server page") echo "  Code: the server page runs other code than this server's (/opt/vps-apps/current); run rc update" ;;
  esac
  if [ "$(head -n 1 <<<"$g")" = refused ]; then
    hermes_refusal "$g"
  fi
}

# hermes_setup: rc hermes setup. Hermes's own interactive setup in a container of its own as the user
# hermes, then harden again, the server's pins written with the names the agent reports now
# (hermes_managed_write agent: a platform the setup turned on gets its access names pinned; an
# allow-list the setup wrote into the agent's .env is not taken, it has no effect and the check notes
# it: allow-lists are set on the page or with rc hermes allow) and the check (the setup may turn on what
# this app keeps off, as WhatsApp's pairing default), then the agent restarted and the page's status
# read again.
# Settings the check refuses are not restarted into: the agent keeps running with the ones it had,
# the check's lines say what to change, and the page shows the failure.
hermes_setup() {
  local rc=0
  HERMES_RESTART_WHY=""
  app_compose run --rm --no-deps --user "$VA_HERMES_UID:$VA_HERMES_UID" -e HOME=/opt/data \
    --entrypoint /opt/hermes/.venv/bin/hermes hermes-run setup || rc=$?
  hermes_ctl harden </dev/null || return 1
  if ! hermes_managed_write agent; then
    echo "rc hermes setup: the server could not pin the settings for Hermes Agent, so it was not restarted and keeps running with the ones it had; $(p /var/log/vps-apps-install.log) says why" >&2
    hermes_write_status failed "Changed over SSH (rc hermes setup), but the server could not pin the settings, so the agent keeps running with the ones before." \
      "$(hermes_ctl describe </dev/null 2>/dev/null)"
    return 1
  fi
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
  elif [ "$HERMES_RESTART_WHY" = checking ]; then
    echo "rc hermes setup: Hermes Agent restarted, and its start guard is still checking its settings: rc status says what came of it" >&2
    rc=1
  elif [ "$rc" -ne 0 ]; then
    echo "rc hermes setup: Hermes Agent did not keep running after its restart: rc logs hermes says why" >&2
    rc=1
  fi
  hermes_sync_route || true
  hermes_status_changed "Changed over SSH (rc hermes setup)."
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
# 3 when the guard refused, its reasons in HERMES_REFUSED; 1 otherwise. HERMES_RESTART_WHY says which
# for the page (hermes_restart_words): empty when it passed, else failed, refused, checking (the
# guard had not finished at the end of the wait) or stopped. With "recreate", the container
# is made again from the .env (compose up -d), for a change of its image (an update); with "remake",
# made again on the image it runs (hermes_from), for a change of the Webapp's mode.
hermes_restart_agent() {
  local r=0
  HERMES_RESTART_WHY=""
  hermes_restart_agent_run "$@" || r=$?
  case "$r" in
    0) ;;
    2) HERMES_RESTART_WHY=failed ;;
    3) HERMES_RESTART_WHY=refused ;;
    *) [ "$HERMES_RESTART_WHY" = checking ] || HERMES_RESTART_WHY=stopped ;;
  esac
  return "$r"
}

hermes_restart_agent_run() {
  local i g="" first state running restarting count
  HERMES_REFUSED=""
  if [ "${1:-}" = recreate ]; then
    app_compose up -d hermes >/dev/null 2>&1 || return 2
  elif [ "${1:-}" = remake ]; then
    hermes_from "$(app_data_dir)/.env"
    HERMES_IMAGE="$HERMES_FROM" HERMES_IMAGE_REF="$HERMES_FROM_REF" app_compose up -d hermes >/dev/null 2>&1 || return 2
  else
    app_compose restart hermes >/dev/null 2>&1 || return 2
  fi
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
  if [ "$(head -n 1 <<<"$g")" != passed ]; then
    [ "$(head -n 1 <<<"$g")" != checking ] || HERMES_RESTART_WHY=checking
    return 1
  fi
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

# --- The Webapp's route, mode and sign-in ----------------------------------------------------------

# hermes_proxy_container: the base proxy's running container.
hermes_proxy_container() {
  docker ps -q --filter "label=com.docker.compose.project=$VA_HERMES_PROXY_PROJECT" \
    --filter "label=com.docker.compose.service=$VA_HERMES_PROXY_SERVICE" 2>/dev/null | head -n 1
}

# hermes_proxy_join <mode>: the proxy on the Webapp's network at VA_HERMES_WEB_PROXY, the one address
# the Webapp trusts, in public mode; off it in the others. A proxy container made again (rc update)
# has left it, so every caller that may follow one runs this again.
hermes_proxy_join() {
  local id ip
  id="$(hermes_proxy_container)"
  if [ -z "$id" ]; then
    [ "$1" != public ] && return 0
    log "hermes: the proxy's container does not run, so it cannot reach the Webapp"
    return 1
  fi
  ip="$(docker inspect --format "{{with index .NetworkSettings.Networks \"$VA_HERMES_WEB_NETWORK\"}}{{.IPAddress}}{{end}}" "$id" 2>/dev/null)" || return 1
  if [ "$1" = public ]; then
    [ "$ip" != "$VA_HERMES_WEB_PROXY" ] || return 0
    [ -z "$ip" ] || docker network disconnect -f "$VA_HERMES_WEB_NETWORK" "$id" >/dev/null 2>&1 || true
    if ! docker network connect --ip "$VA_HERMES_WEB_PROXY" "$VA_HERMES_WEB_NETWORK" "$id" >/dev/null; then
      log "hermes: cannot connect the proxy to the Webapp's network at $VA_HERMES_WEB_PROXY"
      return 1
    fi
    return 0
  fi
  [ -z "$ip" ] || docker network disconnect -f "$VA_HERMES_WEB_NETWORK" "$id" >/dev/null
}

# hermes_guard_settled: the agent's start guard once it is done checking (passed or refused), waited
# for as hermes_restart_agent does; empty when the agent does not run.
hermes_guard_settled() {
  local i g=""
  hermes_running || return 0
  for ((i = 0; i < ${VA_HERMES_START_TRIES:-60}; i++)); do
    [ "$i" -eq 0 ] || sleep "${VA_HERMES_POLL:-3}"
    g="$(hermes_guard_state | head -n 1)" || g=""
    case "$g" in passed | refused) break ;; esac
  done
  printf '%s\n' "$g"
}

# hermes_route_running: the root's route container (compose.expose.yml, route) runs.
hermes_route_running() {
  [ -n "$(docker ps -q --filter "label=com.docker.compose.project=vps-apps-hermes" \
    --filter label=com.docker.compose.service=route 2>/dev/null)" ]
}

# hermes_route_down: the root's route container removed, by its compose labels, so whichever compose
# files apply now (before exposure, the service does not exist), its labels leave the proxy at once.
hermes_route_down() {
  local -a ids=()
  mapfile -t ids < <(docker ps -aq --filter "label=com.docker.compose.project=vps-apps-hermes" \
    --filter label=com.docker.compose.service=route 2>/dev/null)
  [ "${#ids[@]}" -eq 0 ] || docker rm -f "${ids[@]}" >/dev/null
}

# hermes_sync_route: the proxy joined or left as the Webapp's mode wants (hermes_proxy_join), then
# the site's root: the Webapp when it is public and on (the agent's start guard passed and hermesctl.py
# describe says so: a sign-in through Nous Portal or OIDC is set up), the page otherwise. The Webapp
# is served by the labels of a container of its own (compose.expose.yml, route), started or removed
# here: the page and its sessions are never recreated for it. Before the root first goes to the
# Webapp, the page's root login is closed for good (hermes_close_root_login). Fails when the proxy
# could not join or the route could not change; the root then stays on the page. With <want> (page or
# webapp, from the watch, which asked the agent itself), the agent is not asked again, and a route
# that runs is left as it is. Without it, while the watch cannot check the running agent
# (hermes_watch_unchecked_marker), the page keeps the root and the proxy stays off the Webapp's
# network: only a watch whose check passed again brings them back.
hermes_sync_route() {
  local env mode want=page given="${1:-}" settings rc=0
  env="$(app_data_dir)/.env"
  mode="$(hermes_env_get "$env" HERMES_WEBAPP)"
  if [ -z "$given" ] && [ -e "$(hermes_watch_unchecked_marker)" ]; then
    given=held
    mode=off
  fi
  hermes_proxy_join "${mode:-off}" || rc=1
  if [ -n "$given" ]; then
    [ "$mode" != public ] || [ "$rc" -ne 0 ] || [ "$given" != webapp ] || want=webapp
  elif [ "$mode" = public ] && [ "$rc" -eq 0 ] && [ "$(hermes_guard_settled)" = passed ]; then
    settings="$(hermes_ctl describe </dev/null 2>/dev/null)" || settings=""
    if jq -e '.webapp.mode == "public" and .webapp.enabled == true' >/dev/null 2>&1 <<<"$settings"; then
      want=webapp
    fi
  fi
  if [ "$want" = page ] || [ ! -f "$(app_data_dir)/exposed" ]; then
    if hermes_route_running; then
      hermes_route_down || { log "hermes: cannot take the Webapp's route away"; return 1; }
      log "hermes: the site's root goes to the page"
    fi
    return "$rc"
  fi
  hermes_close_root_login || return 1
  if hermes_route_running; then
    [ -z "$given" ] || return "$rc"
    # Made again only when its labels changed (the site's names, the page's image).
    app_compose up -d route >/dev/null 2>&1 || { log "hermes: cannot update the Webapp's route"; return 1; }
    return "$rc"
  fi
  if ! app_compose up -d route >/dev/null 2>&1; then
    log "hermes: cannot start the Webapp's route, so the site's root stays on the page"
    hermes_route_down || true
    return 1
  fi
  log "hermes: the site's root goes to the Webapp"
  return "$rc"
}

# hermes_webapp_note: once the site's root went to the Webapp (its route runs), waits up to
# VA_HERMES_WEBAPP_WAIT seconds for the Webapp to answer in the agent (hermesctl.py webapp-ready), so
# the page says done when a visitor gets the Webapp, not the proxy's 502 while it starts. Asks the
# running agent only (hermes_ctl_exec), and stops as soon as it is not running: nothing to wait for,
# and never a container of the agent's image started again and again with the lock held. Prints the
# sentence the page adds when it did not answer in time or the agent stopped; nothing otherwise.
hermes_webapp_note() {
  local deadline
  hermes_route_running || return 0
  deadline=$((SECONDS + VA_HERMES_WEBAPP_WAIT))
  while :; do
    if ! hermes_running; then
      log "hermes: the agent stopped while its Webapp was starting"
      printf ' The agent stopped after its restart: rc status says why.'
      return 0
    fi
    hermes_ctl_exec webapp-ready </dev/null >/dev/null 2>&1 && return 0
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "hermes: the Webapp did not answer within $VA_HERMES_WEBAPP_WAIT seconds of the agent's start"
      printf ' The Webapp is still starting: it answers in a minute or two.'
      return 0
    fi
    sleep "${VA_HERMES_POLL:-3}"
  done
}

# hermes_set_mode <public|private|off>: the Webapp's mode. Public and off take a password sign-in away
# first: the pinned one (hermes_password_clear: a password is private mode's alone), and with public one
# config.yaml or the agent's .env still holds from before (the public address never takes one). Leaving public, the site's root goes back to the page and the
# proxy leaves the Webapp's network before the agent restarts. The agent is made again with the new
# mode (its start guard writes the settings for it) and waited for, then the route follows. Sets
# HERMES_MESSAGE; 0, or 1 when something failed (HERMES_RESTART_WHY set when the agent does not run).
hermes_set_mode() {
  local env mode="$1" settings rc=0
  HERMES_RESTART_WHY=""
  env="$(app_data_dir)/.env"
  case "$mode" in public | private | off) ;; *) return 1 ;; esac
  if [ "$mode" != private ] && ! hermes_password_clear; then
    HERMES_MESSAGE="The password sign-in could not be taken away, so the Webapp stays as it was."
    return 1
  fi
  if [ "$mode" = public ]; then
    settings="$(hermes_ctl describe </dev/null 2>/dev/null)" || settings=""
    if jq -e '.webapp.signin | index("password")' >/dev/null 2>&1 <<<"$settings" &&
      ! printf '%s' '{"section":"signin_remove","provider":"password"}' | hermes_ctl apply >/dev/null 2>&1; then
      HERMES_MESSAGE="The password sign-in could not be taken away, so the Webapp stays as it was."
      return 1
    fi
  fi
  if ! hermes_env_set "$env" HERMES_WEBAPP "$mode"; then
    HERMES_MESSAGE="The Webapp's mode could not be saved."
    return 1
  fi
  hermes_sync_route || true
  hermes_restart_agent remake || rc=$?
  hermes_sync_route || true
  if [ "$rc" -eq 0 ]; then
    HERMES_MESSAGE="The Webapp is $mode.$(hermes_webapp_note)"
    return 0
  fi
  HERMES_MESSAGE="The Webapp is $mode. $(hermes_restart_words)"
  return 1
}

# hermes_signout: every browser signed out of the Webapp (hermes webapp --sign-out, which also
# rotates its browser credential). Sets HERMES_MESSAGE.
hermes_signout() {
  if hermes_cli webapp --sign-out </dev/null >/dev/null 2>&1; then
    HERMES_MESSAGE="Every browser is signed out of the Webapp."
    return 0
  fi
  HERMES_MESSAGE="The Webapp could not sign every browser out: rc logs hermes says why."
  return 1
}

# The script hermes_stop_nous runs in the agent's container: every process whose command line has
# "auth add nous" in it is stopped, never the script's own shell (its pid, $$), nor the grep that
# looks, whose pattern ([a]uth) does not match its own command line.
# shellcheck disable=SC2016 # a script for the container's shell
VA_HERMES_STOP_NOUS_SH='for p in /proc/[0-9]*; do n="${p#/proc/}"; [ "$n" = "$$" ] && continue; tr "\0" " " <"$p/cmdline" 2>/dev/null | grep -q "[a]uth add nous" && kill "$n" 2>/dev/null; done; true'

# hermes_stop_nous: the Nous Portal sign-in that waits in the agent's container (its own process, which
# outlives the docker exec that started it), stopped.
hermes_stop_nous() {
  app_compose exec -T --user "$VA_HERMES_UID:$VA_HERMES_UID" hermes sh -c "$VA_HERMES_STOP_NOUS_SH" \
    >/dev/null 2>&1 || true
}

# hermes_nous_cancel_marker: rc hermes webapp cancel's word to a Nous Portal sign-in that waits.
hermes_nous_cancel_marker() {
  printf '%s/work/nous-cancel\n' "$(hermes_run_dir)"
}

# hermes_now_us: the time now in microseconds (EPOCHREALTIME, whatever the locale's decimal point).
hermes_now_us() {
  printf '%s\n' "${EPOCHREALTIME//[!0-9]/}"
}

# hermes_us <seconds>: <seconds> (whole, or with up to six decimals) in microseconds; fails on
# anything else.
hermes_us() {
  local frac
  [[ "$1" =~ ^([0-9]{1,9})(\.([0-9]{1,6}))?$ ]] || return 1
  frac="${BASH_REMATCH[3]}000000"
  printf '%s\n' "$((10#${BASH_REMATCH[1]} * 1000000 + 10#${frac:0:6}))"
}

# hermes_nous_wait <pid>: waits until the sign-in's process <pid> ends, at most VA_HERMES_NOUS_WAIT
# seconds (900, decimals taken) of real time (the clock, to the microsecond), looking every
# VA_HERMES_NOUS_POLL seconds (3). It ends early, with the process stopped, when rc hermes webapp
# cancel asked (its marker) or a request from the page is waiting (the page's Stop button, or any
# other change: the agent may restart for it). Prints why it ended: finished, timeout, cancelled or
# request. Runs without the lock (fd 8), which the caller let go before it showed the link, so the
# page's other requests, rc and the timers are not held up for a quarter of an hour; takes it again
# before it returns, waiting up to VA_HERMES_RELOCK_WAIT seconds, and prints "lock" when it cannot be
# had again.
hermes_nous_wait() {
  local pid="$1" why=timeout inbox end
  inbox="$(hermes_run_dir)/inbox/request"
  end="$(hermes_us "${VA_HERMES_NOUS_WAIT:-900}")" || end=900000000
  end=$(($(hermes_now_us) + end))
  while [ "$(hermes_now_us)" -lt "$end" ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
      why=finished
      break
    fi
    if [ -e "$(hermes_nous_cancel_marker)" ]; then
      why=cancelled
      break
    fi
    if [ -e "$inbox" ] || [ -L "$inbox" ]; then
      why=request
      break
    fi
    sleep "${VA_HERMES_NOUS_POLL:-3}"
  done
  rm -f -- "$(hermes_nous_cancel_marker)"
  if [ "$why" != finished ] && kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    hermes_stop_nous
  fi
  if ! flock -w "$VA_HERMES_RELOCK_WAIT" 8; then
    echo lock
    return
  fi
  echo "$why"
}

# hermes_nous_signin: the Webapp's sign-in through Nous Portal, in two steps of Hermes's own:
#   1. "hermes auth add nous --type oauth --no-browser" signs this agent in to the customer's Nous
#      account with a device code: the link and the code it prints go to the page's status (nous),
#      checked to be Nous Portal's, and it waits up to VA_HERMES_NOUS_WAIT seconds (900) for the
#      customer to open the link;
#   2. "hermes webapp register --public-url https://<server>/app" registers the Webapp's own sign-in
#      client on Nous Portal, with https://<server>/app/auth/callback, and writes the registration.
# Then the agent restarts (the start guard turns the Webapp on) and the route follows. Hermes's own
# words go to the install log only, printable and short. Public mode only. Sets HERMES_MESSAGE.
# The sign-in signs the agent itself in to Nous Portal, and Hermes may then switch the agent's AI
# provider to Nous Portal's models: the provider as it was is kept before (hermesctl.py model-save)
# and put back after (model-restore), whatever the outcome, so the Webapp's sign-in never changes who
# answers the chat platforms. The wait (hermes_nous_wait) holds no lock, and can be stopped from the
# page or rc hermes webapp cancel. Run with the lock held on fd 8.
hermes_nous_signin() {
  local env url out pid i alive link="" code="" rc=0 said why
  HERMES_RESTART_WHY=""
  env="$(app_data_dir)/.env"
  url="$(hermes_env_get "$env" HERMES_WEBAPP_URL)"
  if [ "$(hermes_env_get "$env" HERMES_WEBAPP)" != public ]; then
    HERMES_MESSAGE="Nous Portal signs you in on the public address only: switch the Webapp to public first."
    return 1
  fi
  if [ "$(hermes_guard_state | head -n 1)" != passed ]; then
    HERMES_MESSAGE="The agent is not running, so it cannot sign in to Nous Portal: rc status says why."
    return 1
  fi
  if ! hermes_ctl model-save </dev/null >/dev/null 2>&1; then
    HERMES_MESSAGE="The agent's AI provider could not be kept aside before the Nous Portal sign-in, so it did not start. Try again in a minute."
    return 1
  fi
  out="$(hermes_run_dir)/work/nous"
  rm -f -- "$out" "$(hermes_nous_cancel_marker)"
  # Without the lock's descriptor: the sign-in outlives the lock while it waits (hermes_nous_wait).
  hermes_cli auth add nous --type oauth --no-browser </dev/null >"$out" 2>&1 8>&- &
  pid=$!
  for ((i = 1; ; i++)); do
    # Whether it still runs is asked before its output is read, so the output of one that has just
    # ended is read whole once more.
    alive=yes
    kill -0 "$pid" 2>/dev/null || alive=no
    link="$(sed -n 's/^ *1\. Open: *//p' "$out" 2>/dev/null | head -n 1 | tr -d '\r')"
    code="$(sed -n 's/^ *2\. If prompted, enter code: *//p' "$out" 2>/dev/null | head -n 1 | tr -d '\r')"
    [ -z "$link" ] || break
    if [ "$alive" = no ] || [ "$i" -ge "${VA_HERMES_NOUS_LINK_TRIES:-60}" ]; then
      break
    fi
    sleep 1
  done
  if ! [[ "$link" =~ ^https://portal\.nousresearch\.com/[A-Za-z0-9/?=\&._%-]{0,300}$ ]] || ! [[ "$code" =~ ^[A-Za-z0-9-]{4,16}$ ]]; then
    kill "$pid" 2>/dev/null || true
    hermes_stop_nous
    said="$(tr -cd '[:print:]\n' <"$out" 2>/dev/null | grep . | tail -n 5 | tr '\n' ' ')"
    rm -f -- "$out"
    hermes_restore_model
    log "hermes: Nous Portal gave no sign-in link: ${said:-nothing}"
    HERMES_MESSAGE="Nous Portal did not start a sign-in. Try again in a few minutes."
    return 1
  fi
  # The lock goes before the link is shown: whoever sees the link can make another change meanwhile.
  flock -u 8 2>/dev/null || true
  hermes_write_status working "Waiting for you to sign in to Nous Portal." "" \
    "$(jq -cn --arg l "$link" --arg c "$code" '{nous: {link: $l, code: $c}}')"
  why="$(hermes_nous_wait "$pid")"
  # Its exit code is not the verdict: it may ask a question after the sign-in, on a stdin that is
  # empty. The registration says whether the account is signed in.
  wait "$pid" 2>/dev/null || true
  rm -f -- "$out"
  case "$why" in
    finished) ;;
    lock)
      hermes_restore_model
      HERMES_MESSAGE="The Nous Portal sign-in ended, but another change held the agent for too long. Start the sign-in again."
      return 1
      ;;
    cancelled | request)
      hermes_restore_model
      HERMES_MESSAGE="The Nous Portal sign-in was stopped."
      return 1
      ;;
    *)
      hermes_restore_model
      HERMES_MESSAGE="The Nous Portal sign-in was not finished in time. Start it again when you are ready."
      return 1
      ;;
  esac
  hermes_restore_model
  # The lock was free while it waited: the Webapp's mode may have changed meanwhile.
  if [ "$(hermes_env_get "$env" HERMES_WEBAPP)" != public ]; then
    HERMES_MESSAGE="The Webapp left public mode during the Nous Portal sign-in, so its sign-in was not registered."
    return 1
  fi
  hermes_write_status working "Registering the Webapp's sign-in on Nous Portal."
  said="$(hermes_cli webapp register --public-url "$url" </dev/null 2>&1)" || rc=$?
  said="$(printf '%s\n' "$said" | tr -cd '[:print:]\n' | grep . | tail -n 5 | tr '\n' ' ')"
  log "hermes: hermes webapp register (exit $rc): ${said:0:600}"
  if [ "$rc" -ne 0 ]; then
    # Hermes's own words (hermes_cli/webapp_access.py): "You're not logged into Nous Portal." when the
    # device sign-in did not finish; "Couldn't register Nous sign-in: <why>" when Nous Portal refused.
    if grep -qi "not logged into" <<<"$said"; then
      HERMES_MESSAGE="The Nous Portal sign-in did not finish. Start it again."
    else
      HERMES_MESSAGE="Nous Portal did not register the Webapp's sign-in. Try again in a few minutes, or use your own OIDC provider."
    fi
    return 1
  fi
  hermes_restart_agent || rc=$?
  hermes_sync_route || true
  if [ "$rc" -ne 0 ]; then
    HERMES_MESSAGE="The sign-in through Nous Portal is registered. $(hermes_restart_words)"
    return 1
  fi
  HERMES_MESSAGE="Sign-in through Nous Portal is set up: open $url/ and sign in.$(hermes_webapp_note)"
}

# hermes_restore_model: the agent's AI provider put back as model-save kept it, and said in the install
# log when the Nous Portal sign-in had changed it.
hermes_restore_model() {
  local said rc=0
  said="$(hermes_ctl model-restore </dev/null 2>&1)" || rc=$?
  said="$(printf '%s\n' "$said" | sed -n 's/^hermesctl: //p' | tr -cd '[:print:]' | head -c 300)"
  if [ "$rc" -ne 0 ]; then
    log "hermes: the agent's AI provider could not be put back after the Nous Portal sign-in (exit $rc): ${said:-nothing said}"
  elif [ -n "$said" ]; then
    log "hermes: the Nous Portal sign-in had changed the agent's AI provider; $said"
  fi
}

# hermes_host_request <section>: a request of the sections the root unit runs itself
# (VA_HERMES_HOST_SECTIONS): the Webapp's mode, the Nous Portal sign-in and stopping it, signing
# everyone out. Writes the outcome to the page's status.
hermes_host_request() {
  local mode="" rc=0 user="" pwfile=""
  if [ "$1" = password ]; then
    # The user name and the password (rules.py checked both on the page; root checks them again):
    # the password into a root-only file of the work directory, never on a command line or in the log.
    pwfile="$(hermes_run_dir)/work/password"
    # shellcheck disable=SC2016 # jq programs, not shell
    if ! user="$(jq -er '.username | strings' "$HERMES_REQUEST_FILE" 2>/dev/null)" ||
      ! (umask 077 && jq -j '.password | strings' "$HERMES_REQUEST_FILE" >"$pwfile" 2>/dev/null); then
      rm -f -- "$HERMES_REQUEST_FILE" "$pwfile"
      hermes_say "a request that is not one of the page's was dropped"
      hermes_write_status failed "The request is not valid. Send the form again."
      return 1
    fi
  fi
  if [ "$1" = webapp ]; then
    mode="$(jq -r '.mode | strings' "$HERMES_REQUEST_FILE" 2>/dev/null)" || mode=""
    case "$mode" in public | private | off) ;; *)
      # Dropped as any request that is not the page's: the agent is not touched.
      rm -f -- "$HERMES_REQUEST_FILE"
      hermes_say "a request that is not one of the page's was dropped"
      hermes_write_status failed "The request is not valid. Send the form again."
      return 1
      ;;
    esac
  fi
  rm -f -- "$HERMES_REQUEST_FILE"
  HERMES_MESSAGE="" HERMES_RESTART_WHY=""
  case "$1" in
    webapp) hermes_set_mode "$mode" || rc=$? ;;
    nous) hermes_nous_signin || rc=$? ;;
    nous_cancel)
      # The sign-in that waited has ended by now (a request in the inbox ends its wait); one still
      # running in the agent is stopped too.
      hermes_stop_nous
      HERMES_MESSAGE="The Nous Portal sign-in is stopped."
      ;;
    signout) hermes_signout || rc=$? ;;
    password)
      hermes_password_set "$user" "$pwfile" || rc=$?
      rm -f -- "$pwfile"
      ;;
  esac
  hermes_say "the $1 request: ${HERMES_MESSAGE:-done}"
  local state=failed
  [ "$rc" -ne 0 ] || state="done"
  if [ "$rc" -ne 0 ] && [ -n "$HERMES_RESTART_WHY" ]; then
    # Its restart left the agent down: said as every such status (the note, the watch's marker).
    hermes_status_restart_failed "$HERMES_MESSAGE" "$(hermes_ctl describe </dev/null 2>/dev/null)"
  else
    hermes_write_status "$state" "$HERMES_MESSAGE" "$(hermes_ctl describe </dev/null 2>/dev/null)"
  fi
  [ "$rc" -eq 0 ]
}

# hermes_with_lock <command...>: the command while it holds the root unit's lock (one change at a
# time, from the page or rc).
hermes_with_lock() {
  local work
  work="$(hermes_run_dir)/work"
  mkdir -p "$work" && chmod 0700 "$work" || return 1
  {
    if ! flock -w "$VA_HERMES_LOCK_WAIT" 8; then
      echo "hermes: another change is being applied; try again when it is done" >&2
      return 1
    fi
    "$@"
  } 8>"$work/.lock"
}

# hermes_with_lock_now <command...>: rc hermes watch's lock. The command with the lock, or nothing
# when another change holds it. The timer's run (its unit sets VA_HERMES_WATCH_TIMER=yes) skips its
# turn (0), saying so in one line: it runs again in fifteen minutes. Run by hand, nothing was checked,
# and it says so and fails.
hermes_with_lock_now() {
  local work
  work="$(hermes_run_dir)/work"
  mkdir -p "$work" && chmod 0700 "$work" || return 1
  {
    if ! flock -n 8; then
      if [ "${VA_HERMES_WATCH_TIMER:-}" = yes ]; then
        echo "rc hermes watch: another change of Hermes Agent is being applied, so this turn was skipped; the next one runs in fifteen minutes"
        return 0
      fi
      echo "rc hermes watch: another change of Hermes Agent is being applied (the server page, rc hermes, rc update or rc restart), so nothing was checked; run it again when that is done" >&2
      return 1
    fi
    "$@"
  } 8>"$work/.lock"
}

# hermes_new_token: 32 random bytes, base64url without padding (43 characters).
hermes_new_token() {
  head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=\n'
}

# hermes_page_link: rc hermes page. A single-use link that opens the server page (page.py, /link):
# a token of 32 random bytes, of which only its SHA-256 is kept, as a file in the page's links
# directory holding when it expires (VA_HERMES_LINK_TTL seconds from now). The page uses it up at the
# first visit that opens a session with it. Expired links are cleared first. Prints the link. A later
# "Open setup page" button of the RareCloud console would make its link here too (not built: the
# console has no way into the server today).
hermes_page_link() {
  local dir token name now f work tmp
  dir="$(hermes_run_dir)/links"
  if [ ! -d "$dir" ]; then
    echo "rc hermes page: $dir is missing; rc update makes it again" >&2
    return 1
  fi
  now="$(date +%s)"
  for f in "$dir"/*; do
    # The directory is the page user's: what is not a plain file of root's is not a link of ours.
    if [ -L "$f" ] || ! [ -f "$f" ] || ! [ -O "$f" ]; then
      rm -f -- "$f" 2>/dev/null || true
      continue
    fi
    if ! [[ "$(head -c 32 "$f" 2>/dev/null)" =~ ^([0-9]+) ]] || [ "${BASH_REMATCH[1]}" -le "$now" ]; then
      rm -f -- "$f"
    fi
  done
  token="$(hermes_new_token)"
  if ! [[ "$token" =~ ^[A-Za-z0-9_-]{43}$ ]]; then
    echo "rc hermes page: could not make a link" >&2
    return 1
  fi
  name="$(printf '%s' "$token" | sha256sum | cut -d ' ' -f 1)"
  # Written in root's own work directory, then renamed into the page's (the same tmpfs): nothing the
  # page user put in its directory under any name is opened or followed (mv -T replaces a link
  # itself, and fails on a directory).
  work="$(hermes_run_dir)/work"
  mkdir -p "$work" && chmod 0700 "$work" || return 1
  tmp="$(mktemp "$work/link.XXXXXX")" || return 1
  if ! { printf '%s\n' "$((now + VA_HERMES_LINK_TTL))" >"$tmp" && chmod 0644 "$tmp" && mv -T -- "$tmp" "$dir/$name"; }; then
    rm -f -- "$tmp"
    echo "rc hermes page: could not make a link" >&2
    return 1
  fi
  printf 'https://%s%s/link?t=%s\n' "$VA_HOST" "$VA_HERMES_PAGE_PREFIX" "$token"
}

# hermes_agent_id: the agent's running container, by its compose labels (the docker CLI alone: the
# watch asks it every fifteen minutes, and docker compose costs more).
hermes_agent_id() {
  docker ps -q --filter label=com.docker.compose.project=vps-apps-hermes \
    --filter label=com.docker.compose.service=hermes 2>/dev/null | head -n 1
}

# hermes_agent_start_mark <id>: when the container <id> last started and how often Docker restarted
# it ("<State.StartedAt> <RestartCount>"), read before the watch's check.
hermes_agent_start_mark() {
  docker inspect --format '{{.State.StartedAt}} {{.RestartCount}}' "$1" 2>/dev/null
}

# hermes_agent_still_runs <id> <start mark>: <id> is still the agent's running container, neither
# stopped nor restarting nor replaced, and not started again since the mark (hermes_agent_start_mark:
# a restart between two looks shows in its start time and restart count, not in its state). The watch:
# a docker exec that failed with it is not a check that ran.
hermes_agent_still_runs() {
  [ -n "$1" ] && [ -n "${2:-}" ] && [ "$(hermes_agent_id)" = "$1" ] || return 1
  case "$(docker inspect --format '{{.State.Running}} {{.State.Restarting}} {{.State.StartedAt}} {{.RestartCount}}' "$1" 2>/dev/null)" in
    "true false $2") return 0 ;;
  esac
  return 1
}

# hermes_agent_container: the agent's container, running or stopped (its start guard refused and
# Docker gave up, or it was stopped): the image it ran is still the one it was started from.
hermes_agent_container() {
  docker ps -aq --filter label=com.docker.compose.project=vps-apps-hermes \
    --filter label=com.docker.compose.service=hermes 2>/dev/null | head -n 1
}

# hermes_agent_image: the image the agent's container was started from, as compose named it (the
# .env's HERMES_IMAGE when it started), stopped or not. Nothing when there is no container or it
# cannot be read.
hermes_agent_image() {
  local id
  id="$(hermes_agent_container)"
  [ -n "$id" ] || return 0
  docker inspect --format '{{.Config.Image}}' "$id" 2>/dev/null || true
}

# hermes_agent_ref: the tag the agent's image was resolved from (its container's label
# vps-apps.image-ref, compose.yml), stopped or not. Nothing when there is no container, or it was made
# before the label.
hermes_agent_ref() {
  local id ref
  id="$(hermes_agent_container)"
  [ -n "$id" ] || return 0
  ref="$(docker inspect --format '{{index .Config.Labels "vps-apps.image-ref"}}' "$id" 2>/dev/null)" || return 0
  [ "$ref" = "<no value>" ] || printf '%s\n' "$ref"
}

# hermes_env_named <prefix> <env-file> <had-image> <had-tag> <image> <tag>: when an update or its
# rollback wrote another image or tag into <env-file> than it named before the update (one set by
# hand, or a move that stopped half-way), the line that says so, printed with <prefix> and logged.
# Called once the write is applied. hermes_env_named_words gives the words alone.
hermes_env_named() {
  local msg
  msg="$(hermes_env_named_words "${@:2}")"
  [ -n "$msg" ] || return 0
  log "hermes: $msg"
  printf '%s: %s\n' "$1" "$msg"
}

hermes_env_named_words() {
  [ "$2" != "$4" ] || [ "$3" != "$5" ] || return 0
  [ -n "$2$3" ] || return 0
  if [ "$3" != "$5" ]; then
    echo "$1 named $3, an image the agent does not run; it now names $5, the one it runs"
  else
    echo "$1 named another image by $5 than the one the agent runs; it now names the one it runs"
  fi
}

# hermes_env_named_note: what app_update_env's out file changed in the .env's image lines (a tag set by
# hand), to be said once rc update applied it: app_update_config, after the pull, says it and drops
# it; the next app_update_env drops one a failed pull left. Root's, 0600.
hermes_env_named_note() {
  printf '%s/work/env-named\n' "$(hermes_run_dir)"
}

# hermes_from <env-file>: the image Hermes runs, and its tag, in HERMES_FROM and HERMES_FROM_REF: the
# one the agent runs (hermes_agent_image, its tag from hermes_agent_ref) when <env-file> names
# another, one whose check never ran here (an rc update that stopped between its .env and its check,
# or a hand edit); else the one <env-file> names. An update moves from it and rolls back onto it,
# and nothing but an update's check starts the other one. A container made before the label has
# the tag <env-file> names. A stopped container counts (hermes_agent_container); with none at all,
# the one <env-file> names, said in the log.
hermes_from() {
  local running ref
  HERMES_FROM="$(hermes_env_get "$1" HERMES_IMAGE)"
  HERMES_FROM_REF="$(hermes_env_get "$1" HERMES_IMAGE_REF)"
  running="$(hermes_agent_image)"
  if [ -z "$running" ]; then
    log "hermes: no container of the agent to read the image it runs from; the one $1 names ($HERMES_FROM_REF) is taken"
    return 0
  fi
  [ "$running" != "$HERMES_FROM" ] || return 0
  HERMES_FROM="$running"
  ref="$(hermes_agent_ref)"
  [ -z "$ref" ] || HERMES_FROM_REF="$ref"
}

# hermes_watch: rc hermes watch, every fifteen minutes (vps-apps-hermes-watch.timer), with the lock
# when it is free (the page's changes, rc hermes, rc update, rc restart and rc domain add hold it:
# the watch then skips its turn). One docker exec into the running agent, one Python process
# (hermesctl.py watch): the start guard's state, and once it passed, the check and the Webapp's mode.
# The check imports Hermes's gateway code, about 20 s of CPU on one vCPU, so a routine run checks only
# what changed: when the last full check passed on this same container less than
# VA_HERMES_WATCH_FULL_EVERY seconds ago (hermes_watch_record) and the guard's state and what the check
# reads are what they were then (hermesctl.py fingerprint, no Hermes code), the route is put where that
# check put it, and nothing else is done. Anything else, or a failed fingerprint, runs the full check;
# so does a record from the future (the clock set back) and rc hermes watch run by hand (only the
# timer's run, VA_HERMES_WATCH_TIMER=yes, takes the routine path).
#   - No agent running: nothing to check; the route goes and the page keeps the root.
#   - The guard still checking: nothing is done; the next turn looks again. A restart whose guard was
#     still checking left the page saying so (hermes_agent_pending_marker): the turn that finds it
#     refused says so, and the one that finds it passed says the agent runs again.
#   - The guard refused at the agent's start: it said why (rc status, the page), and the agent waits
#     for its next try; the route is taken away, and nothing is restarted or said again.
#   - The guard passed, but the check cannot run against the agent's code (70: a module or name it
#     uses is gone), or could not run this time (75: it took longer than its bound, a full disk, no
#     memory; hermesctl.py stops itself well under the unit's timeout): the route is taken away, the
#     agent keeps running (nothing says its settings are wrong), and the log and the page say why,
#     once (hermes_watch_unchecked_marker). Until a later check passes, nothing else brings the
#     route back (hermes_sync_route), every status the page shows keeps saying so
#     (hermes_write_status) and so does rc status; the check that passes brings the route back and
#     says so. A 75 that repeats, VA_HERMES_LATER_MAX turns in a row (hermes_watch_later_record), is
#     a fault that does not go away: the agent restarts as for a refusal (below), and its start
#     guard, whose check refuses what it cannot check in time, decides. Once: when checks still
#     cannot run VA_HERMES_LATER_MAX turns in a row after that restart
#     (hermes_watch_later_restart_record), the agent is not restarted again and the Webapp stays off
#     until a check passes, said on the page and in rc status.
#   - The check refuses (78): settings changed while the agent ran that it must not run with. The
#     Webapp's route goes and the proxy leaves its network at once, then the agent restarts; its
#     lock-down may put them right (then it runs again and the route comes back at once), or its
#     guard refuses them. What happened goes to the install log and the page.
#   - The check passes: the route is put where it belongs (after a reboot, a new proxy container),
#     and a page that still says the agent does not start (hermes_agent_down_marker: its guard
#     refused, then passed at its own next try) says it runs again.
#   - A check that ends any other way (no JSON, any other exit: 137 when the kernel killed it, 1) in an
#     agent that still runs is taken as one that could not run this time (75): nothing says the
#     settings are fine. Its log line is said when it begins or its exit changes, not every turn.
#     When the agent's container stopped, restarted or was replaced meanwhile (docker exec could not
#     start the check, or lost it), nothing is counted: the route follows the agent as when none
#     runs, and the next turn looks again. Only the last line of what the check prints is read.
# It catches settings that drifted, not an agent that turned hostile: it runs in the agent's container.
# Every turn ends with one line on stdout, "rc hermes watch: <what it did>" (the watch unit's journal
# for the timer, the terminal by hand), the turns that change nothing too; the install log keeps one
# line for each change of state, said once.
hermes_watch() {
  local HERMES_WATCH_SAID="" rc=0
  hermes_watch_turn || rc=$?
  printf 'rc hermes watch: %s\n' "${HERMES_WATCH_SAID:-the turn ended with exit $rc}"
  return "$rc"
}

# hermes_watch_log <text>: a change of state the watch found: the install log's line (hermes: <text>),
# and the turn's own line (hermes_watch).
hermes_watch_log() {
  log "hermes: $*"
  HERMES_WATCH_SAID="$*"
}

# hermes_watch_turn: one turn of the watch (hermes_watch), which sets HERMES_WATCH_SAID.
hermes_watch_turn() {
  local id out rc=0 guard why rec fp want r_fp r_id r_at r_want later restarted forced n=0 down=no pending=no started
  # Every status it writes is the server's check, not a change (hermes_write_status).
  local HERMES_STATUS_SOURCE=watch
  id="$(hermes_agent_id)"
  if [ -z "$id" ]; then
    hermes_sync_route page || true
    # A page that says the agent restarted and is being checked, or does not start, while no
    # container of it runs: it says the agent does not run, once.
    if { [ -e "$(hermes_agent_pending_marker)" ] || [ -e "$(hermes_agent_down_marker)" ]; } &&
      [[ "$(jq -r '.message // ""' "$(hermes_status_file)" 2>/dev/null)" != "$VA_HERMES_AGENT_GONE"* ]]; then
      hermes_status_agent_gone
    fi
    HERMES_WATCH_SAID="no container of the agent runs, so nothing was checked; the Webapp is off the internet"
    return 0
  fi
  rec="$(hermes_watch_record)"
  if [ "${VA_HERMES_WATCH_TIMER:-}" = yes ] && [ -f "$rec" ] && [ ! -e "$(hermes_watch_unchecked_marker)" ] &&
    [ ! -e "$(hermes_agent_down_marker)" ] &&
    read -r r_fp r_id r_at r_want <"$rec" && [ "$r_id" = "$id" ] && [[ "$r_at" =~ ^[0-9]{1,12}$ ]] &&
    [ $(($(date +%s) - r_at)) -ge 0 ] && [ $(($(date +%s) - r_at)) -lt "$VA_HERMES_WATCH_FULL_EVERY" ]; then
    out="$(docker exec --user "$VA_HERMES_UID:$VA_HERMES_UID" -e HOME=/opt/data "$id" \
      /opt/hermes/.venv/bin/python -I /opt/vps-apps/hermesctl.py fingerprint </dev/null 2>/dev/null)" || out=""
    # Only the last line is the JSON: a line Hermes's code printed before it is not parsed.
    out="${out##*$'\n'}"
    if [ "$(jq -r '"\(.guard) \(.fingerprint)"' <<<"$out" 2>/dev/null)" = "passed $r_fp" ]; then
      HERMES_WATCH_SAID="nothing the check reads changed since its last full check, which passed; the Webapp stays where that check put it"
      hermes_sync_route "$r_want" || {
        HERMES_WATCH_SAID+=", though the route could not be put there this time"
        return 1
      }
      return 0
    fi
  fi
  rm -f -- "$rec"
  started="$(hermes_agent_start_mark "$id")" || started=""
  out="$(docker exec --user "$VA_HERMES_UID:$VA_HERMES_UID" -e HOME=/opt/data "$id" \
    /opt/hermes/.venv/bin/python -I /opt/vps-apps/hermesctl.py watch </dev/null 2>/dev/null)" || rc=$?
  # Only the last line is the JSON: a line Hermes's code printed before it is not parsed.
  out="${out##*$'\n'}"
  forced="$(hermes_watch_forced_record)"
  if { [ "$rc" -ne 0 ] && [ "$rc" -ne 78 ] && [ "$rc" -ne 70 ] && [ "$rc" -ne 75 ]; } ||
    ! guard="$(jq -er '.guard | strings' <<<"$out" 2>/dev/null)"; then
    if ! hermes_agent_still_runs "$id" "$started"; then
      # The container stopped, restarted or was replaced while the check ran (docker exec could not
      # start the check, or lost it): nothing of the settings is known, and it is no check that
      # could not run, so nothing is counted; the route follows the agent as when none runs, and
      # the next turn looks again (a new start passes its own guard first).
      hermes_sync_route page || true
      HERMES_WATCH_SAID="the agent's container stopped or restarted while it was checked, so nothing was checked; the Webapp is off the internet until a turn finds it running and checks it"
      return 0
    fi
    # Killed (137, the OOM killer), a traceback (1), or no outcome at all, in an agent that still
    # runs: nothing says the settings are fine, so the Webapp does not stay on. Taken as a check that
    # could not run this time (75): off the internet, the agent left running, counted toward the one
    # restart. Logged when it begins, or when its exit changes, never every turn.
    if [ "$(cat "$forced" 2>/dev/null)" != "$rc" ]; then
      log "hermes: the watch's check ended with exit $rc and said nothing of the settings; taken as a check that could not run this time"
      printf '%s\n' "$rc" | write_atomic "$forced" 0600 || true
    fi
    rc=75 guard=passed out='{}'
  else
    rm -f -- "$forced"
  fi
  later="$(hermes_watch_later_record)"
  restarted="$(hermes_watch_later_restart_record)"
  if [ "$rc" -eq 75 ]; then
    n="$(cat "$later" 2>/dev/null)" || n=0
    [[ "$n" =~ ^[0-9]{1,6}$ ]] || n=0
    n=$((n + 1))
    printf '%s\n' "$n" | write_atomic "$later" 0600 || true
  else
    rm -f -- "$later" "$restarted"
  fi
  why="$(jq -r '.unchecked // "" | strings' <<<"$out" 2>/dev/null | tr -cd '[:print:]' | head -c 300)"
  if [ "$rc" -eq 75 ] && [ "$n" -ge "$VA_HERMES_LATER_MAX" ] && [ -e "$restarted" ]; then
    # One restart for it did not cure it (a fault only this check meets, a fresh start's passes):
    # no restart again; the Webapp stays off as for a check that cannot run, said once.
    if [ "$(cat "$restarted" 2>/dev/null)" != held ]; then
      printf 'held\n' | write_atomic "$restarted" 0600 || true
      hermes_route_down || true
      hermes_proxy_join off || true
      mkdir -p "$(dirname "$(hermes_watch_unchecked_marker)")" && : >"$(hermes_watch_unchecked_marker)"
      hermes_watch_log "the watch could not check the running agent's settings $n times in a row, even after one restart of the agent; it is not restarted again, and the Webapp is off the internet until a check passes (${why:-$VA_HERMES_UNCHECKED this time})"
      hermes_write_status failed "The watch could not check the agent's settings $n times in a row, even after it restarted the agent once, so it does not restart it again."
      return 1
    fi
    hermes_watch_unchecked "$why"
    return 1
  fi
  if [ "$rc" -eq 75 ] && [ "$n" -ge "$VA_HERMES_LATER_MAX" ]; then
    # A fault that repeats (a file that never answers, a disk that stays full): the agent restarts,
    # once, and its start guard, whose check refuses what it cannot check in time, decides.
    rm -f -- "$later" "$(hermes_watch_unchecked_marker)"
    printf 'restarted\n' | write_atomic "$restarted" 0600 || true
    hermes_watch_restart later "the watch could not check the running agent's settings $n times in a row (${why:-$VA_HERMES_UNCHECKED this time})" \
      "The watch could not check the agent's settings $n times in a row"
    return
  fi
  if [ "$rc" -eq 70 ] || [ "$rc" -eq 75 ]; then
    hermes_watch_unchecked "$why"
    return 1
  fi
  [ ! -e "$(hermes_agent_pending_marker)" ] || pending=yes
  case "$guard" in
    passed) ;;
    refused)
      hermes_sync_route page || true
      HERMES_WATCH_SAID="the agent's start guard refused its settings at its start, so it waits for its next try and the Webapp is off the internet; rc status says why"
      if [ "$pending" = yes ]; then
        # The page said the guard was still checking after a restart: it has refused since.
        why="$(hermes_guard_state | sed -n '2p' | tr -cd '[:print:]')"
        hermes_watch_log "the agent's start guard finished checking its settings and refuses them: ${why:-no reason given}"
        hermes_status_agent_down "The agent's start guard finished checking its settings and refuses them: ${why:-rc status says why}. rc status lists every reason."
      fi
      return 0
      ;;
    *)
      HERMES_WATCH_SAID="the agent's start guard is still checking its settings; the next turn looks again"
      return 0
      ;;
  esac
  if [ "$rc" -eq 0 ]; then
    want=page
    if jq -e '.webapp.mode == "public" and .webapp.enabled == true' >/dev/null 2>&1 <<<"$out"; then
      want=webapp
    fi
    hermes_sync_route "$want"
    rc=$?
    if [ "$want" = webapp ]; then
      HERMES_WATCH_SAID="the agent's settings pass; the Webapp is on at https://$VA_HOST$VA_HERMES_WEBAPP_PATH/"
    else
      HERMES_WATCH_SAID="the agent's settings pass; the Webapp is not on the internet (its mode, or no sign-in set up)"
    fi
    [ "$rc" -eq 0 ] || HERMES_WATCH_SAID+=", though the route could not be put where it belongs this time"
    fp="$(jq -r '.fingerprint // "" | strings' <<<"$out" 2>/dev/null)"
    if [[ "$fp" =~ ^[0-9a-f]{64}$ ]]; then
      printf '%s %s %s %s\n' "$fp" "$id" "$(date +%s)" "$want" | write_atomic "$rec" 0600 || rm -f -- "$rec"
    fi
    # Read before any status is written: each one drops the marker (hermes_write_status).
    [ ! -e "$(hermes_agent_down_marker)" ] || down=yes
    if [ -e "$(hermes_watch_unchecked_marker)" ]; then
      rm -f -- "$(hermes_watch_unchecked_marker)"
      log "hermes: the watch can check the running agent's settings again, and they pass"
      hermes_refresh_status "The agent's settings can be checked again and pass."
    fi
    if [ "$down" = yes ] && [ "$pending" = yes ]; then
      # The page said the guard was still checking after a restart: it has passed since.
      log "hermes: the agent's start guard finished checking its settings, and the agent runs again"
      hermes_refresh_status "The agent's start guard finished checking its settings, and the agent runs again."
    elif [ "$down" = yes ]; then
      # The page still says the agent does not start; its own next try passed (a setting fixed over
      # SSH, a FIFO removed) with nobody running rc restart.
      log "hermes: the agent's start guard passed on its own next try, and the agent runs again"
      hermes_refresh_status "The agent's start guard passed on its own next try, and the agent runs again."
    fi
    return "$rc"
  fi
  why="$(jq -r '.reasons[:5] | join("; ")' <<<"$out" 2>/dev/null | tr -cd '[:print:]')"
  hermes_watch_restart refused "the watch found settings Hermes Agent must not run with: ${why:-hermesctl.py check refused}" \
    "The watch found settings the agent must not run with"
}

# hermes_watch_later_record: how many of the watch's checks in a row could not run this time
# (hermesctl.py watch exit 75). Root's, on /run.
hermes_watch_later_record() {
  printf '%s/work/watch-later\n' "$(hermes_run_dir)"
}

# hermes_watch_forced_record: the exit of the watch's last check that ended with no outcome (taken as
# one that could not run this time), so its log line is said once, when it begins or its exit
# changes. Root's, on /run; dropped by the next check with an outcome.
hermes_watch_forced_record() {
  printf '%s/work/watch-forced\n' "$(hermes_run_dir)"
}

# hermes_watch_later_restart_record: the watch restarted the agent for checks that could not run
# (restarted), and, once checks still could not run after it, stopped restarting it (held). Root's
# (0600, in root's 0700 directory on /run, so a reboot clears it); dropped by the next check that
# runs to a verdict, or cannot run against the code (any exit but 75).
hermes_watch_later_restart_record() {
  printf '%s/work/watch-later-restart\n' "$(hermes_run_dir)"
}

# hermes_watch_restart <refused|later> <what the log says> <what the page says first>: the Webapp off
# the internet at once (its route, the proxy's network), then the agent restarted, and what came of
# it in the log and on the page. refused: the check refused the settings, and the agent's lock-down
# may put them right. later: the check could not run VA_HERMES_LATER_MAX times in a row, and the
# start guard checks them. 0 when the agent runs again.
hermes_watch_restart() {
  local r=0 msg
  hermes_route_down || true
  hermes_proxy_join off || true
  hermes_restart_agent || r=$?
  case "$r:$1" in
    0:refused)
      hermes_watch_log "$2; the agent restarted, its lock-down put them right, and it runs again"
      hermes_sync_route || true
      hermes_refresh_status "$3; it restarted, its lock-down put them right, and it runs again."
      return 0
      ;;
    0:later)
      hermes_watch_log "$2; the agent restarted, its start guard checked its settings, and it runs again"
      hermes_sync_route || true
      hermes_refresh_status "$3, so it restarted the agent; its start guard checked them, and it runs again."
      return 0
      ;;
    3:refused)
      msg="$(head -n 1 <<<"$HERMES_REFUSED" | tr -cd '[:print:]')"
      hermes_watch_log "$2; the Webapp is off the internet, and after its restart the start guard refuses them: $msg"
      hermes_status_agent_down "$3, so the Webapp is off the internet and the agent does not start: $msg. rc status lists every reason."
      ;;
    3:later)
      msg="$(head -n 1 <<<"$HERMES_REFUSED" | tr -cd '[:print:]')"
      hermes_watch_log "$2; the Webapp is off the internet, and after its restart the start guard refuses them: $msg"
      hermes_status_agent_down "$3, so the Webapp is off the internet and the agent was restarted; its start guard refuses them: $msg. rc status lists every reason."
      ;;
    *)
      if [ "$HERMES_RESTART_WHY" = checking ]; then
        hermes_watch_log "$2; the Webapp is off the internet, the agent restarted, and the agent's start guard is still checking its settings"
        hermes_status_agent_pending "$3, so the Webapp is off the internet and the agent was restarted. $VA_HERMES_STILL_CHECKING"
      else
        hermes_watch_log "$2; the Webapp is off the internet, and the agent did not keep running after its restart (restart result $r)"
        hermes_status_agent_down "$3, so the Webapp is off the internet; the agent did not keep running after its restart: rc status and rc logs hermes say why."
      fi
      ;;
  esac
  return 1
}

# hermes_watch_record: the watch's last full check that passed: what it read (hermesctl.py's
# fingerprint), the agent's container, when (seconds since the epoch) and where it put the route
# (webapp or page). Root's, on /run, so a reboot clears it.
hermes_watch_record() {
  printf '%s/work/watch-pass\n' "$(hermes_run_dir)"
}

# hermes_agent_down_marker: the page says the agent does not start, or did not keep running
# (hermes_status_agent_down); the watch that finds it running with a guard that passed says it runs
# again (hermes_watch). Any later status drops it (hermes_write_status).
hermes_agent_down_marker() {
  printf '%s/status/agent-down\n' "$(app_data_dir)"
}

# hermes_status_agent_down <message> [<settings>]: the page's status, failed, saying the agent does
# not start or did not keep running and what to do about it (VA_HERMES_AGENT_DOWN_NOTE), and the
# marker for the watch. The agent's start guard tries again on its own, and rc restart over SSH
# answers at once whether the start passes; the page says the agent runs again at the watch's next
# turn, within fifteen minutes.
VA_HERMES_AGENT_GONE="The agent does not run: rc status and rc logs hermes say why."
VA_HERMES_AGENT_DOWN_NOTE="Fix the cause, then run rc restart over SSH, or wait: the server checks again within 15 minutes."
hermes_status_agent_down() {
  local msg="$1"
  shift
  hermes_write_status failed "$msg $VA_HERMES_AGENT_DOWN_NOTE" "$@"
  mkdir -p "$(dirname "$(hermes_agent_down_marker)")" && : >"$(hermes_agent_down_marker)"
}

# hermes_status_agent_gone: the page's status when no container of the agent runs (stopped by hand,
# or its container removed): nothing tries again on its own, so the page says to run rc restart, never
# to wait. The down marker too: rc restart (app_restart_check) or the watch says it runs again.
VA_HERMES_AGENT_GONE_NOTE="Run rc restart over SSH to start it."
hermes_status_agent_gone() {
  hermes_write_status failed "$VA_HERMES_AGENT_GONE $VA_HERMES_AGENT_GONE_NOTE"
  mkdir -p "$(dirname "$(hermes_agent_down_marker)")" && : >"$(hermes_agent_down_marker)"
}

# hermes_agent_pending_marker: the page says the agent restarted and its start guard was still
# checking (hermes_status_agent_pending); the watch says what came of it, a refusal included.
hermes_agent_pending_marker() {
  printf '%s/status/agent-pending\n' "$(app_data_dir)"
}

# hermes_status_agent_pending <message> [<settings>]: the page's status, checking (a state of its own:
# nothing failed, and nothing says the agent runs yet), after a restart whose start guard had not
# finished at the end of the wait. Both markers: the watch says it runs again once its guard passed,
# that it refuses once it refused, or that it does not run once its container is gone.
VA_HERMES_STILL_CHECKING="The agent restarted, and its start guard is still checking its settings; the page says what came of it after the server's next check, within 15 minutes."
hermes_status_agent_pending() {
  hermes_write_status checking "$@"
  mkdir -p "$(dirname "$(hermes_agent_down_marker)")" &&
    : >"$(hermes_agent_down_marker)" && : >"$(hermes_agent_pending_marker)"
}

# hermes_restart_words: what the page says of a restart that did not pass (HERMES_RESTART_WHY).
hermes_restart_words() {
  case "${HERMES_RESTART_WHY:-}" in
    failed) echo "The agent did not restart: rc status and rc logs hermes say why." ;;
    refused) echo "Hermes Agent refuses to start with these settings: $(head -n 1 <<<"$HERMES_REFUSED" | tr -cd '[:print:]'). rc status lists every reason." ;;
    checking) echo "$VA_HERMES_STILL_CHECKING" ;;
    *) echo "The agent did not keep running after its restart: rc status and rc logs hermes say why." ;;
  esac
}

# hermes_status_restart_failed <message> [<settings>]: the page's status after a change whose restart
# did not pass: pending while its start guard still checks, else the agent down.
hermes_status_restart_failed() {
  if [ "${HERMES_RESTART_WHY:-}" = checking ]; then
    hermes_status_agent_pending "$@"
  else
    hermes_status_agent_down "$@"
  fi
}

# hermes_apply_restart <message>: after root changed a pin (an allow-list, the password sign-in), the
# check as the next start runs it (hermesctl.py precheck), then the agent restarted with it. Sets
# HERMES_MESSAGE: the message and that the agent restarted, or what held the restart back, or what the
# restart left (HERMES_RESTART_WHY set then). 0, or 1.
hermes_apply_restart() {
  local said rc=0
  HERMES_RESTART_WHY=""
  said="$(hermes_ctl precheck </dev/null 2>&1 >/dev/null)" || rc=$?
  case "$rc" in
    0) ;;
    70)
      HERMES_MESSAGE="$1 The settings could not be checked (Hermes Agent's code is not what the check knows), so the agent was not restarted and runs with the ones before. rc status and rc logs hermes say more."
      return 1
      ;;
    75)
      HERMES_MESSAGE="$1 The settings could not be checked this time, so the agent was not restarted and runs with the ones before. Try again; if it happens again, rc logs hermes says why."
      return 1
      ;;
    *)
      said="$(printf '%s\n' "$said" | sed -n 's/^vps-apps: refusing to start Hermes Agent: //p' | head -n 1 | tr -cd '[:print:]')"
      HERMES_MESSAGE="$1 Hermes Agent would not start with these settings${said:+ ($said)}, so it was not restarted and runs with the ones before."
      return 1
      ;;
  esac
  if ! hermes_restart_agent; then
    HERMES_MESSAGE="$1 $(hermes_restart_words)"
    return 1
  fi
  HERMES_MESSAGE="$1 The agent restarted with it."
}

# hermes_status_changed <message>: the page's status after a change over SSH: what its restart left
# when the agent does not run (hermes_status_restart_failed, the message followed by
# hermes_restart_words), else the status read again (hermes_refresh_status).
hermes_status_changed() {
  if [ -n "${HERMES_RESTART_WHY:-}" ]; then
    hermes_status_restart_failed "$1 $(hermes_restart_words)" "$(hermes_ctl describe </dev/null 2>/dev/null)"
  else
    hermes_refresh_status "$1"
  fi
}

# hermes_watch_unchecked_marker: the watch said once that it could not check the running agent.
hermes_watch_unchecked_marker() {
  printf '%s/status/watch-unchecked\n' "$(app_data_dir)"
}

# hermes_watch_unchecked <what the check said>: the watch's check could not run against the running
# agent's code (hermesctl.py watch exit 70), or could not run this time (75: it took longer than its
# bound, a full disk, no memory), after its start guard had passed: nothing is known of its
# settings now, so the Webapp leaves the internet (its route and the proxy's network); the agent is
# not restarted, since nothing says its settings are wrong. Said in the log and on the page once,
# until a check passes again; each turn after that says so in its own line only (hermes_watch).
hermes_watch_unchecked() {
  hermes_route_down || true
  hermes_proxy_join off || true
  if [ -e "$(hermes_watch_unchecked_marker)" ]; then
    HERMES_WATCH_SAID="the check still cannot run (${1:-$VA_HERMES_UNCHECKED}), so the Webapp stays off the internet and the agent keeps running; the install log said so when it began"
    return 0
  fi
  mkdir -p "$(dirname "$(hermes_watch_unchecked_marker)")" && : >"$(hermes_watch_unchecked_marker)"
  hermes_watch_log "the watch could not check the running agent's settings: ${1:-$VA_HERMES_UNCHECKED}; the Webapp is off the internet until a check passes, and the agent keeps running"
  hermes_write_status failed "$VA_HERMES_WATCH_UNCHECKED_NOTE $(p /var/log/vps-apps-install.log) says more."
}

# hermes_update_image: rc hermes update, run daily by vps-apps-hermes-update.timer: Hermes's image alone
# to the newest v1 release, the way rc update moves it (app_update_env: the release line, the backup
# first, a release refused here before skipped), pulled, checked against the agent's own settings
# before the agent runs it (app_update_config), then the agent made again and its start guard waited
# for. When the new release does not start, the .env gets the old image back, the agent is made again
# with it and the release is not tried again (hermes_rejected_record). The old image is the one the
# agent runs, with its own tag (hermes_from). Says what it did on stdout and in the install log.
# Every other image stays as it is (rc update moves them).
hermes_update_image() {
  local env tmp cur cur_ref new new_ref rc=0 said why retry=no since="" had had_ref
  env="$(app_data_dir)/.env"
  had="$(hermes_env_get "$env" HERMES_IMAGE)" had_ref="$(hermes_env_get "$env" HERMES_IMAGE_REF)"
  tmp="$(mktemp)"
  cp -p -- "$env" "$tmp" || return 1
  if ! said="$(app_update_env "$env" "$tmp" 2>&1)"; then
    rm -f -- "$tmp"
    log "hermes: the daily update could not check for a new release: $(printf '%s' "$said" | tr -cd '[:print:]\n' | tail -n 3 | tr '\n' ' ')"
    echo "rc hermes update: could not check for a new release; $(p /var/log/vps-apps-install.log) says why" >&2
    return 1
  fi
  # This run writes the .env itself and says what it changed in it (hermes_env_named) once written.
  rm -f -- "$(hermes_env_named_note)"
  # From the image the agent runs, by its own tag, when the .env names another (hermes_from): that
  # one is a move like any new release, and a rollback goes back to what ran.
  hermes_from "$env"
  cur="$HERMES_FROM" cur_ref="$HERMES_FROM_REF"
  new="$(hermes_env_get "$tmp" HERMES_IMAGE)" new_ref="$(hermes_env_get "$tmp" HERMES_IMAGE_REF)"
  rm -f -- "$tmp"
  if [ "$new" = "$cur" ]; then
    if [ "$(hermes_env_get "$env" HERMES_IMAGE)" != "$cur" ]; then
      hermes_env_set "$env" HERMES_IMAGE "$cur" HERMES_IMAGE_REF "$new_ref" || return 1
      hermes_env_named "rc hermes update" "$env" "$had" "$had_ref" "$cur" "$new_ref"
    fi
    cur_ref="$new_ref"
    log "hermes: the daily update: $cur_ref is the newest v1 release this server takes"
    echo "rc hermes update: Hermes Agent stays on $cur_ref"
    return 0
  fi
  # Its check could not run here the last time (hermes_unchecked_record): tried again, backed up right
  # before its check, and the unit does not fail again while the check still cannot run.
  if hermes_retried_unchecked "$new"; then
    retry=yes
    since="$(hermes_env_get "$(hermes_unchecked_record)" HERMES_SINCE)"
  fi
  hermes_env_set "$env" HERMES_IMAGE "$new" HERMES_IMAGE_REF "$new_ref" || return 1
  if ! app_compose pull hermes >/dev/null 2>&1; then
    ! hermes_env_set "$env" HERMES_IMAGE "$cur" HERMES_IMAGE_REF "$cur_ref" ||
      hermes_env_named "rc hermes update" "$env" "$had" "$had_ref" "$cur" "$cur_ref" >&2
    rm -f -- "$(hermes_update_record)"
    log "hermes: the daily update could not pull $new_ref; it stays on $cur_ref"
    echo "rc hermes update: could not pull $new_ref; Hermes Agent stays on $cur_ref" >&2
    return 1
  fi
  HERMES_MOVE_COMPLETES_LATER=yes app_update_config || rc=$?
  if [ "$rc" -ne 0 ]; then
    log "hermes: the daily update: $new_ref did not pass its check, or its backup or check could not run; it stays on $cur_ref"
    # The check itself, not the record, says whether it still could not run: a refusal (78), or a
    # backup or describe that failed, fails the unit.
    if [ "$retry" = yes ] && [ "${HERMES_PREFLIGHT_RC:-0}" -eq 70 ]; then
      log "hermes: the daily update: the check of $new_ref still could not run on this server; tried again tomorrow"
      return 0
    fi
    return 1
  fi
  hermes_restart_agent recreate || rc=$?
  if [ "$rc" -ne 0 ]; then
    said="$(head -n 1 <<<"$HERMES_REFUSED")" why="$HERMES_RESTART_WHY"
    # 3 with reasons that say the guard could not check at all: unchecked, not refused.
    if [ "$rc" -eq 3 ] && hermes_unchecked "$HERMES_REFUSED"; then
      rc=4
    fi
    ! hermes_env_set "$env" HERMES_IMAGE "$cur" HERMES_IMAGE_REF "$cur_ref" ||
      hermes_env_named "rc hermes update" "$env" "$had" "$had_ref" "$cur" "$cur_ref" >&2
    if [ "$rc" -eq 4 ]; then
      hermes_mark_unchecked "$new" "$new_ref" "$since" || true
    else
      # It ran (2 or 1), so a later try backs up again; or it was refused (3), and is not tried again.
      rm -f -- "$(hermes_unchecked_record)"
    fi
    if [ "$rc" -eq 3 ]; then
      # Its start guard refused this server's settings: that release is not tried again.
      hermes_reject_release "$new" "$new_ref" || true
    fi
    hermes_restart_agent recreate || true
    hermes_sync_route || true
    if [ "$rc" -eq 4 ]; then
      log "hermes: the daily update: the start guard of $new_ref could not check this server's settings (guard: $said); back on $cur_ref, and tried again tomorrow"
      echo "rc hermes update: $new_ref could not check this server's settings, so Hermes Agent is back on $cur_ref; the next run tries it again" >&2
      # Said once: the same state again does not fail the unit every day.
      [ "$retry" = no ] || return 0
    elif [ "$rc" -eq 3 ]; then
      log "hermes: the daily update: $new_ref did not start (guard: $said); back on $cur_ref"
      echo "rc hermes update: $new_ref did not start with this server's settings, so Hermes Agent is back on $cur_ref" >&2
    elif [ "$why" = checking ]; then
      # Its start guard had not finished at the end of the wait: no verdict on the release. Tried
      # again at the next run.
      log "hermes: the daily update: the start guard of $new_ref was still checking this server's settings at the end of the wait; back on $cur_ref, and tried again tomorrow"
      echo "rc hermes update: the start guard of $new_ref was still checking this server's settings at the end of the wait, so Hermes Agent is back on $cur_ref; the next run tries it again" >&2
    else
      # Not started by Docker, or stopped after its start: maybe the server, not the release. Tried
      # again at the next run.
      log "hermes: the daily update: $new_ref did not keep running (restart result $rc); back on $cur_ref, and tried again tomorrow"
      echo "rc hermes update: $new_ref did not keep running, so Hermes Agent is back on $cur_ref; the next run tries it again" >&2
    fi
    return 1
  fi
  hermes_sync_route || true
  rm -f -- "$(hermes_unchecked_record)" "$(hermes_move_backup_record)"
  log "hermes: the daily update moved Hermes Agent from $cur_ref to $new_ref (backed up first)"
  echo "rc hermes update: Hermes Agent moved to $new_ref"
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
  local rc=0 section out msg settings since conn label inbox note="" said="" pinned="" list="" old="" why=""
  flock -w "$VA_HERMES_LOCK_WAIT" 8 || return 1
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
  if [[ " $VA_HERMES_HOST_SECTIONS " == *" $section "* ]]; then
    hermes_host_request "$section"
    return
  fi
  out="$(hermes_run_dir)/work/out"
  # A chat platform's allow-list is root's (the managed .env and config.yaml): its ids checked here by
  # the page's own rules (hermes_ids_valid) and pinned FIRST; hermesctl.py apply then writes the
  # token(s) alone. A removal empties the platform's list first, then apply takes its token(s) away.
  # When apply fails, the list before is pinned again.
  case "$section" in
    telegram | discord | slack) pinned="$section" ;;
    remove) pinned="$(jq -r '.platform | strings' "$HERMES_REQUEST_FILE" 2>/dev/null)" ;;
  esac
  case "$pinned" in telegram | discord | slack) ;; *) pinned="" ;; esac
  if [ -n "$pinned" ] && [ "$section" != remove ]; then
    # shellcheck disable=SC2016 # a jq program, not shell
    list="$(jq -r --argjson max "$VA_HERMES_MAX_USERS" '.allowed_users |
      if type == "array" and length >= 1 and length <= $max and all(.[]; type == "string" and test("^[A-Za-z0-9]{1,32}$"))
      then join(",") else error("bad") end' "$HERMES_REQUEST_FILE" 2>/dev/null)" || list=""
    if ! why="$(hermes_ids_valid "$section" "$list")"; then
      rm -f -- "$HERMES_REQUEST_FILE"
      hermes_say "a $section request with an allow-list the server does not take was dropped"
      hermes_write_status failed "The allow-list is not one the server takes ($why). Send the form again."
      return 1
    fi
  fi
  if [ -n "$pinned" ]; then
    hermes_managed_load "$(hermes_managed_dir)/.env"
    old="${HERMES_PINS[${pinned^^}_ALLOWED_USERS]:-}"
    if ! hermes_managed_write floor "${pinned^^}_ALLOWED_USERS=$list"; then
      rm -f -- "$HERMES_REQUEST_FILE"
      hermes_say "the $section settings were not applied: the server could not pin the allow-list"
      hermes_write_status failed "The server could not pin the allow-list for the agent, so nothing was saved and the agent runs with the settings before. Send the form again; if it happens again, /var/log/vps-apps-install.log says why." \
        "$(hermes_ctl describe </dev/null 2>/dev/null)"
      return 1
    fi
  fi
  # The pinned password sign-in is root's to take away (hermes_password_clear); apply then takes away
  # one config.yaml or the agent's .env still holds from before.
  if [ "$section" = signin_remove ] && [ "$(jq -r '.provider | strings' "$HERMES_REQUEST_FILE" 2>/dev/null)" = password ] &&
    ! hermes_password_clear; then
    rm -f -- "$HERMES_REQUEST_FILE"
    hermes_say "the $section settings were not applied: the server could not take the password sign-in away"
    hermes_write_status failed "The server could not take the password sign-in away, so nothing was saved. Send the form again; if it happens again, /var/log/vps-apps-install.log says why." \
      "$(hermes_ctl describe </dev/null 2>/dev/null)"
    return 1
  fi
  hermes_ctl apply <"$HERMES_REQUEST_FILE" >"$out" 2>&1 || rc=$?
  rm -f -- "$HERMES_REQUEST_FILE"
  msg="$(hermes_message "$out")"
  rm -f -- "$out"
  if [ "$rc" -ne 0 ] && [ -n "$pinned" ] && ! hermes_managed_write floor "${pinned^^}_ALLOWED_USERS=$old"; then
    log "hermes: the allow-list of $pinned from before could not be pinned again after apply failed"
  fi
  settings="$(hermes_ctl describe </dev/null 2>/dev/null)" || settings=""
  if [ "$rc" -ne 0 ]; then
    hermes_say "the $section settings were not applied (exit $rc)"
    hermes_write_status failed "${msg:-The settings could not all be saved, so they may be partly applied. Send the form again.}" "$settings"
    return 1
  fi
  # The check as the next start runs it (precheck: harden first, so what harden writes and deletes
  # does not hold the restart back).
  # Its first reason goes on the page: the reasons name settings, never a value.
  said="$(hermes_ctl precheck </dev/null 2>&1 >/dev/null)" || rc=$?
  if [ "$rc" -eq 70 ]; then
    hermes_say "the $section settings were saved, they could not be checked, so the agent was not restarted"
    hermes_write_status failed "${msg:-Saved.} The settings could not be checked (Hermes Agent's code is not what the check knows), so the agent was not restarted and runs with the ones before. rc status and rc logs hermes say more." "$settings"
    return 1
  elif [ "$rc" -eq 75 ]; then
    hermes_say "the $section settings were saved, they could not be checked this time, so the agent was not restarted"
    hermes_write_status failed "${msg:-Saved.} The settings could not be checked this time, so the agent was not restarted and runs with the ones before. Send the form again; if it happens again, rc logs hermes says why." "$settings"
    return 1
  elif [ "$rc" -ne 0 ]; then
    said="$(printf '%s\n' "$said" | sed -n 's/^vps-apps: refusing to start Hermes Agent: //p' | head -n 1 | tr -cd '[:print:]')"
    hermes_say "the $section settings were saved, the agent would not start with them and was not restarted"
    hermes_write_status failed "${msg:-Saved.} Hermes Agent would not start with these settings${said:+ ($said)}, so it was not restarted and runs with the ones before. Change them and send the form again." "$settings"
    return 1
  fi
  since="$(date -u +%Y-%m-%dT%H:%M:%S)"
  hermes_restart_agent || rc=$?
  if [ "$rc" -ne 0 ]; then
    case "$HERMES_RESTART_WHY" in
      failed) hermes_say "the $section settings were saved, the agent did not restart" ;;
      refused) hermes_say "the $section settings were saved, the agent's start guard refused them" ;;
      checking) hermes_say "the $section settings were saved, the agent's start guard was still checking them" ;;
      *) hermes_say "the $section settings were saved, the agent did not keep running after its restart" ;;
    esac
    hermes_status_restart_failed "${msg:-Saved.} $(hermes_restart_words)" "$settings"
    return 1
  fi
  case "$section" in
    telegram | discord | slack) ;;
    oidc | signin_remove)
      hermes_sync_route || true
      note="$(hermes_webapp_note)"
      settings="$(hermes_ctl describe </dev/null 2>/dev/null)" || settings=""
      hermes_say "the $section settings were applied and the agent restarted"
      hermes_write_status "done" "${msg:-Saved.} The agent restarted with it.$note" "$settings"
      return 0
      ;;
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
# directory, a Nous Portal sign-in that was cut off has the AI provider put back, and a run that
# died while the status said "working" says so, so the page does not wait for ever.
hermes_finish_interrupted() {
  local state
  # A Nous Portal sign-in that was cut off: the AI provider it may have switched is put back now
  # (hermesctl.py model-restore), not left for the next sign-in to keep.
  [ ! -e "$(hermes_run_dir)/work/nous" ] || hermes_restore_model
  rm -f -- "$(hermes_run_dir)/work/request" "$(hermes_run_dir)/work/out" "$(hermes_run_dir)/work/nous"
  state="$(jq -r '.state // ""' "$(hermes_status_file)" 2>/dev/null)" || return 0
  if [ "$state" = working ]; then
    hermes_write_status failed "Applying the settings was interrupted. Send the form again."
  fi
}
