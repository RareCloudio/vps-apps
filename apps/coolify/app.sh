#!/usr/bin/env bash
# The "coolify" app: Coolify 4, a self-hosted PaaS (apps from Git or Docker Compose, and hundreds of
# one-click services, each with its own HTTPS). Sourced by install.sh and by rc, never executed. It
# implements the hook contract described in apps/docker/app.sh, with two hooks of its own:
# app_own_proxy (Coolify's Traefik owns ports 80 and 443, so the base proxy steps aside once the
# dashboard is exposed) and app_self_update (rc update runs Coolify's own upgrade).
#
# Coolify is installed by its own installer, the scripts/install.sh of the pinned release, downloaded
# from Coolify's repository at that release's tag and checked against the sha256 below before it
# runs (never piped from the network into a shell). It installs the version Coolify's stable channel
# names at install time, never one older than the pinned release, brings Coolify's app, PostgreSQL
# and Redis up from /data/coolify/source, and starts Coolify's proxy, Traefik, itself.
#
# Only that installer is checked against a sha256. What it fetches in turn (Coolify's compose files,
# its .env template and upgrade.sh, from Coolify's CDN, cdn.coollabs.io) and the images they name
# (from Docker Hub and GitHub's registry) are taken as Coolify publishes them, over HTTPS, the same
# way Coolify's own daily automatic update fetches them on every Coolify server.
#
# The order that matters:
#   1. The base proxy (Caddy) holds ports 80 and 443 through the whole install, so the status file
#      is served on port 80 from the first minute and the installing page on https://<host>. While it
#      does, the Traefik Coolify tries to start at its first boot cannot bind them, and nothing of
#      Coolify is on the web. Coolify's own ports (8000 for the dashboard over plain HTTP, 6001 and
#      6002 for its realtime server, 8080 for Traefik) are published by Docker on every address, and
#      the firewall drops them from the outside (DOCKER-USER, base/50-firewall.sh) until rc port
#      opens one; the hooks below reach the dashboard on 127.0.0.1:8000.
#   2. app_create_admin makes the root user with Coolify's own seeder (RootUserSeeder, the one
#      Coolify's installer runs), its email and password given in the environment of that one
#      docker exec: the password is in no file, no .env, no container environment, no argument and
#      no log. Then sign-up is turned off in Coolify's instance settings, and a login over loopback
#      proves the password opens the account.
#   3. app_expose refuses unless the root user is the only account and has the admin email, sign-up
#      is refused (the registration page sends a visitor to the login page and a registration post
#      answers 403), and the password logs in. Only then does it set Coolify's instance domain to
#      https://<host> (which writes the dashboard's Traefik route with a Let's Encrypt certificate),
#      stop the base proxy and start Coolify's Traefik on 80 and 443, with a route of ours that keeps
#      the status file on port 80 (traefik-status.yaml). A failure there puts the base proxy back and
#      shows the failed page.

VA_APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The pinned Coolify release, the stable version in https://cdn.coollabs.io/coolify/versions.json
# when this app was written: its installer is the one we run, and it is the oldest version we install.
# The installer takes the version as its first argument; we give it the stable version of the day
# (coolify_install_version), the one Coolify's CDN serves compose files for. After the install,
# Coolify updates itself (its auto-update is on), and rc update runs its upgrade at once
# (app_self_update).
VA_COOLIFY_VERSION="4.7.10"
VA_COOLIFY_INSTALLER_URL="https://raw.githubusercontent.com/coollabsio/coolify/v${VA_COOLIFY_VERSION}/scripts/install.sh"
VA_COOLIFY_INSTALLER_SHA256="e882a112d2273794fc25672737ccc1ee8a52079e6a864b503593ca7214324b3a"
# Where Coolify publishes its stable version (the file its own installer and updater read).
VA_COOLIFY_VERSIONS_URL="https://cdn.coollabs.io/coolify/versions.json"
# The dashboard on loopback: Coolify publishes it on port 8000, which the firewall keeps closed.
VA_COOLIFY_URL="http://127.0.0.1:8000"
# The status server's image (compose.yml): Caddy 2, the same image the Docker server's landing page
# uses. rc update re-resolves the tag.
VA_COOLIFY_STATUS_IMAGE_REF="caddy:2-alpine"

app_data_dir() {
  p /opt/vps-apps-data/coolify
}

app_compose_files() {
  printf '%s\n' "$VA_APP_DIR/compose.yml"
}

# app_compose <docker compose args...>
app_compose() {
  compose_run "$(app_data_dir)/.env" "$@"
}

# app_own_proxy: Coolify's Traefik owns ports 80 and 443 once the dashboard is exposed, so rc update
# leaves the base proxy stopped (bin/rc.d/update.sh).
app_own_proxy() {
  return 0
}

# coolify_source <file>: a path in Coolify's own directory.
coolify_source() {
  p "/data/coolify/source/$1"
}

coolify_dynamic_dir() {
  p /data/coolify/proxy/dynamic
}

# coolify_installer_ok <file>: the file is Coolify's installer of the pinned release, byte for byte.
coolify_installer_ok() {
  [ -f "$1" ] && [ "$(sha256sum <"$1" | cut -d' ' -f1)" = "$VA_COOLIFY_INSTALLER_SHA256" ]
}

# coolify_fetch_installer <dest>: download the pinned installer next to <dest>, check its sha256 and
# only then move it into place (0600). A download that does not match is removed.
coolify_fetch_installer() {
  local tmp
  tmp="$(mktemp "$(dirname "$1")/.installer.XXXXXX")" || return 1
  if ! curl -fsSL --max-time 120 -o "$tmp" "$VA_COOLIFY_INSTALLER_URL"; then
    rm -f "$tmp"
    log "coolify: cannot download $VA_COOLIFY_INSTALLER_URL"
    return 1
  fi
  if ! coolify_installer_ok "$tmp"; then
    rm -f "$tmp"
    log "coolify: $VA_COOLIFY_INSTALLER_URL does not have the pinned sha256, not used"
    return 1
  fi
  chmod 600 "$tmp" && mv -f "$tmp" "$1"
}

# The address pools Docker gives Coolify's networks (coolify_docker_pools): the private ranges Docker
# itself uses by default, all inside the ranges Coolify's SSH key accepts (VA_COOLIFY_SSH_OPTS).
VA_COOLIFY_DOCKER_POOLS='[{"base":"172.16.0.0/12","size":24},{"base":"192.168.0.0/16","size":24}]'

# coolify_docker_user_back: the firewall's DOCKER-USER drop rule (base/50-firewall.sh) is loaded
# again, on IPv4 (its file must exist) and, when the firewall has an IPv6 file, on IPv6. Its unit is
# PartOf docker.service, so a restart of Docker reloads it; when a rule is still missing, the unit is
# restarted once more.
coolify_docker_user_back() {
  local f cmd rule tries
  for f in docker-user.v4:iptables docker-user.v6:ip6tables; do
    cmd="${f#*:}"
    f="$(p "/etc/vps-apps/${f%%:*}")"
    if [ ! -f "$f" ]; then
      [ "$cmd" = ip6tables ] && continue
      log "coolify: $f is missing"
      return 1
    fi
    rule="$(grep -m1 -E '^-A DOCKER-USER -i [^ ]+ -j DROP$' "$f")" || return 1
    for tries in 1 2; do
      # shellcheck disable=SC2086 # the rule is split into iptables arguments on purpose
      "$cmd" -w ${rule/#-A /-C } 2>/dev/null && continue 2
      [ "$tries" -eq 2 ] || systemctl restart vps-apps-docker-user.service || true
    done
    return 1
  done
}

# coolify_docker_pools: only before Coolify is installed (no /data/coolify/source yet) and when
# Docker has no address pools set: the pools above merged into /etc/docker/daemon.json, the rest of
# it kept (an empty file counts as {}; anything but one JSON object is refused), and Docker restarted
# (its live-restore keeps the base proxy running). Without them, Coolify's installer would set
# 10.0.0.0/8 for every network on the server. Then the firewall's DOCKER-USER rules must be back,
# and the base proxy must serve again (restarted once if it does not). A marker, written before
# daemon.json and removed only once all of that passed, makes a retry do the restart and the checks
# again: Coolify must never start with the drop rule missing. The marker only forces the restart;
# daemon.json is read on every attempt, and the pools are written whenever they are missing, so an
# attempt stopped between the marker and daemon.json never restarts Docker without them.
# rc update never comes here.
coolify_docker_pools() {
  local f marker body merged
  f="$(p /etc/docker/daemon.json)"
  marker="$(app_data_dir)/.pools-restart-needed"
  [ -e "$marker" ] || [ ! -d "$(p /data/coolify/source)" ] || return 0
  body='{}'
  if [ -f "$f" ] && grep -q '[^[:space:]]' "$f"; then
    body="$(cat "$f")" || return 1
  fi
  if ! jq -e -s 'length == 1 and (.[0] | type == "object")' >/dev/null 2>&1 <<<"$body"; then
    log "coolify: $f is not a JSON object, Docker's address pools are not set"
    return 1
  fi
  if jq -e 'has("default-address-pools")' >/dev/null <<<"$body"; then
    [ -e "$marker" ] || return 0
    log "coolify: an earlier attempt set Docker's address pools without finishing Docker's restart and its checks, doing them again"
  else
    merged="$(jq --argjson pools "$VA_COOLIFY_DOCKER_POOLS" '. + {"default-address-pools": $pools}' <<<"$body")" || return 1
    mkdir -p "$(app_data_dir)" || return 1
    : >"$marker" || return 1
    printf '%s\n' "$merged" | write_atomic "$f" 0644 || return 1
    log "coolify: Docker's address pools set to $VA_COOLIFY_DOCKER_POOLS, restarting Docker"
  fi
  systemctl restart docker || return 1
  if ! coolify_docker_user_back; then
    log "coolify: the firewall's DOCKER-USER rules are not back after Docker's restart"
    return 1
  fi
  if ! proxy_wait_serving && ! { proxy_compose restart && proxy_wait_serving; }; then
    log "coolify: the base proxy does not serve after Docker's restart"
    return 1
  fi
  rm -f "$marker"
}

# coolify_write_status_caddyfile: the status server's Caddyfile, by a rename, in a directory of its
# own that compose.yml mounts at /etc/caddy: a file mounted alone would keep showing the container
# the old file after a rename. Caddy reads it when it starts.
coolify_write_status_caddyfile() {
  local dir
  dir="$(app_data_dir)/status"
  mkdir -p "$dir" || return 1
  write_atomic "$dir/Caddyfile" 0644 <"$VA_APP_DIR/status.Caddyfile"
}

# app_update_config: rc update writes the status server's Caddyfile and our Traefik route for the
# status file again, from this code. Traefik watches its route files; the status server, which reads
# its Caddyfile only when it starts, is restarted when that file changed (nothing else is).
app_update_config() {
  local changed=no
  cmp -s "$VA_APP_DIR/status.Caddyfile" "$(app_data_dir)/status/Caddyfile" || changed=yes
  coolify_write_status_caddyfile || return 1
  coolify_write_status_route || return 1
  [ "$changed" = no ] || app_compose restart status
}

# app_prepare: Docker's address pools (coolify_docker_pools), the status server's Caddyfile,
# Coolify's installer (checked), and the .env, created once, mode 0600: a re-run keeps it, so the
# pinned digest stays. There is no secret to generate here: Coolify's installer makes its own (its
# APP_KEY, database and Redis passwords) on this server.
app_prepare() {
  local data image
  coolify_docker_pools || return 1
  data="$(app_data_dir)"
  mkdir -p "$data"
  coolify_write_status_caddyfile || return 1
  coolify_installer_ok "$data/coolify-install.sh" || coolify_fetch_installer "$data/coolify-install.sh" || return 1
  [ ! -f "$data/.env" ] || return 0
  image="$(resolve_image_digest "$VA_COOLIFY_STATUS_IMAGE_REF")" || return 1
  printf 'STATUS_IMAGE=%s\nSTATUS_IMAGE_REF=%s\n' "$image" "$VA_COOLIFY_STATUS_IMAGE_REF" |
    write_atomic "$data/.env" 0600
}

# coolify_api_up: Coolify's health page answers on the loopback port.
coolify_api_up() {
  local body
  body="$(curl -fsS --max-time 10 "$VA_COOLIFY_URL/api/health" 2>/dev/null)" && [ "$body" = OK ]
}

# coolify_wait_api: wait, bounded, until Coolify answers on the loopback port.
coolify_wait_api() {
  local deadline=$((SECONDS + ${VA_COOLIFY_WAIT:-600}))
  until coolify_api_up; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "coolify: not answering on $VA_COOLIFY_URL"
      return 1
    fi
    sleep "${VA_COOLIFY_INTERVAL:-3}"
  done
}

# coolify_write_status_route: our Traefik route for the status file (traefik-status.yaml) in
# Coolify's dynamic configuration, which Traefik watches. Written by a rename, under a name Traefik
# skips until it is whole.
coolify_write_status_route() {
  local dir
  dir="$(coolify_dynamic_dir)"
  mkdir -p "$dir" || return 1
  write_atomic "$dir/vps-apps-status.yaml" 0644 <"$VA_APP_DIR/traefik-status.yaml"
}

# The options Coolify's own SSH key gets in /root/.ssh/authorized_keys (coolify_restrict_ssh_key):
# the key logs in only from loopback and the private ranges Docker gives its networks (Coolify
# connects from its container, over the coolify network, to host.docker.internal), and cannot
# forward agents, ports or X11. Coolify needs none of those: its SSH multiplexer runs with
# ClearAllForwardings=yes and ForwardAgent=no. A terminal (a pty) stays allowed.
VA_COOLIFY_SSH_OPTS='from="127.0.0.0/8,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,fc00::/7",no-agent-forwarding,no-port-forwarding,no-X11-forwarding'

# VA_COOLIFY_KEY_TYPE_RE and VA_COOLIFY_KEY_DATA_RE: the two words of a public key in an
# authorized_keys line, its type and its base64 data.
VA_COOLIFY_KEY_TYPE_RE='^(ssh-[a-z0-9-]+|ecdsa-sha2-nistp[0-9]+|sk-[a-z0-9@.-]+)$'
VA_COOLIFY_KEY_DATA_RE='^[A-Za-z0-9+/=]+$'

# coolify_ssh_pubkey: the type and base64 data ("ssh-ed25519 AAAA...") of the key Coolify logs in to
# this server with: the private key of its localhost server (server 0), as Coolify keeps it in its
# database. The file its installer makes does not stay: Coolify's first boot stores it in the
# database and writes the keys directory again as ssh_key@<uuid>. Coolify's key is found by these
# two words, never by its comment: a key of the customer's may have the comment coolify too. Fails
# when Coolify does not answer or names no such key.
coolify_ssh_pubkey() {
  local w
  # shellcheck disable=SC2016 # PHP code
  read -r -a w <<<"$(coolify_php 'echo "VA:".\App\Models\Server::find(0)?->privateKey?->getPublicKey().PHP_EOL;')"
  [[ "${w[0]:-}" =~ $VA_COOLIFY_KEY_TYPE_RE ]] && [[ "${w[1]:-}" =~ $VA_COOLIFY_KEY_DATA_RE ]] || return 1
  printf '%s %s' "${w[0]}" "${w[1]}"
}

# coolify_ssh_newline: /root/.ssh/authorized_keys, when it is not empty, ends with a newline before
# Coolify's installer appends its key (cat id.pub >> authorized_keys): otherwise the customer's last
# key and Coolify's would end up on one line.
coolify_ssh_newline() {
  local f
  f="$(p /root/.ssh/authorized_keys)"
  [ -s "$f" ] || return 0
  [ -z "$(tail -c 1 "$f")" ] || printf '\n' >>"$f"
}

# coolify_ssh_replace <file> <new file>: the file (its target, when it is a symlink) replaced by the
# new one, made in the same directory, through a rename, with the old file's owner and group and its
# mode, never a wider one (no group or world write; 600 when the mode cannot be read). The new file
# is removed when that fails.
coolify_ssh_replace() {
  local f="$1" tmp="$2" target mode owner
  mode="$(stat -Lc %a "$f" 2>/dev/null)" || mode=600
  [[ "$mode" =~ ^[0-7]{3,4}$ ]] || mode=600
  mode="$(printf '%o' $((8#$mode & 8#755)))"
  if ! target="$(readlink -f "$f")" || ! owner="$(stat -Lc %u:%g "$f")" ||
    ! chown "$owner" "$tmp" || ! chmod "$mode" "$tmp" || ! mv -f "$tmp" "$target"; then
    rm -f "$tmp"
    return 1
  fi
}

# coolify_ssh_snapshot: a copy of /root/.ssh/authorized_keys, taken before Coolify's installer, which
# deletes every line whose comment is coolify or root@coolify before it adds its own key (sed in its
# install.sh, line 1079 in v4.7.10): a key of the customer's with that comment would go, and with it
# their login. A copy an earlier attempt took stays, since it was taken before any installer ran.
coolify_ssh_snapshot() {
  local f snap
  f="$(p /root/.ssh/authorized_keys)"
  snap="$(app_data_dir)/.authorized_keys.before"
  [ ! -e "$snap" ] || return 0
  [ -f "$f" ] || return 0
  mkdir -p "$(app_data_dir)" || return 1
  (umask 077 && cp "$f" "$snap.tmp") && mv -f "$snap.tmp" "$snap"
}

# coolify_ssh_restore: the lines of the copy above that Coolify's installer removed come back, except
# a line that holds Coolify's own key: the copy's lines in their order, then the lines the installer
# added. Written only when a line is missing; the copy is removed once done.
coolify_ssh_restore() {
  local f snap target pub tmp n rc=0
  f="$(p /root/.ssh/authorized_keys)"
  snap="$(app_data_dir)/.authorized_keys.before"
  [ -e "$snap" ] || return 0
  [ -f "$f" ] || touch "$f" || return 1
  pub="$(coolify_ssh_pubkey)" || pub=""
  target="$(readlink -f "$f")" || return 1
  tmp="$(mktemp "$(dirname "$target")/.authorized_keys.XXXXXX")" || return 1
  awk -v t="${pub%% *}" -v b="${pub#* }" -v tmp="$tmp" '
    function coolify(l,   n, w, i) {
      if (t == "" || l ~ /^[[:space:]]*#/) return 0
      n = split(l, w, /[[:space:]]+/)
      for (i = 1; i < n; i++) if (w[i] == t && w[i + 1] == b) return 1
      return 0
    }
    FILENAME == ARGV[1] { now[++nn] = $0; have[$0] = 1; next }
    { snap[++ns] = $0; had[$0] = 1 }
    END {
      for (i = 1; i <= ns; i++) if (!(snap[i] in have) && !coolify(snap[i])) lost++
      if (!lost) exit 3
      for (i = 1; i <= ns; i++) if ((snap[i] in have) || !coolify(snap[i])) print snap[i] >tmp
      for (i = 1; i <= nn; i++) if (!(now[i] in had)) print now[i] >tmp
      print lost
    }' "$target" "$snap" >"$tmp.n" || rc=$?
  n="$(cat "$tmp.n" 2>/dev/null)"
  rm -f "$tmp.n"
  if [ "$rc" = 3 ]; then
    rm -f "$tmp" "$snap"
    return 0
  fi
  if [ "$rc" != 0 ] || ! coolify_ssh_replace "$f" "$tmp"; then
    rm -f "$tmp"
    log "coolify: cannot put back the lines Coolify's installer removed from $f (they are in $snap)"
    return 1
  fi
  log "coolify: Coolify's installer removed $n of the lines in $f, they are back"
  rm -f "$snap"
}

# coolify_restrict_ssh_key: the line of /root/.ssh/authorized_keys with Coolify's own key (its type and
# data, coolify_ssh_pubkey, whatever its comment) gets the options above instead of any it had, so a
# copy of that key taken from /data/coolify/ssh does not open the server from the internet. Every
# other line stays byte for byte, a key of the customer's with the comment coolify too, and comment
# lines are skipped. A line where another key comes before Coolify's (two keys joined on one line) is
# never rewritten, since that would drop the other key: the function fails and says so. Fails when
# Coolify's key cannot be read. The file is written (coolify_ssh_replace) only when a line changes,
# so a second run writes nothing. A key Coolify rotates in later copies the options of the line it
# replaces (Coolify's AuthorizedKeys::add), so it stays limited.
coolify_restrict_ssh_key() {
  local f target tmp line pub type data rest new i j changed=no joined=no
  local -a w
  f="$(p /root/.ssh/authorized_keys)"
  [ -f "$f" ] || return 0
  if ! pub="$(coolify_ssh_pubkey)"; then
    log "coolify: cannot read Coolify's SSH key (its localhost server's key) from Coolify, $f was not changed"
    return 1
  fi
  type="${pub%% *}"
  data="${pub#* }"
  target="$(readlink -f "$f")" || return 1
  tmp="$(mktemp "$(dirname "$target")/.authorized_keys.XXXXXX")" || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    if ! [[ "$line" =~ ^[[:space:]]*# ]]; then
      read -r -a w <<<"$line"
      for ((i = 0; i + 1 < ${#w[@]}; i++)); do
        [ "${w[i]}" = "$type" ] && [ "${w[i + 1]}" = "$data" ] || continue
        for ((j = 0; j + 2 <= i; j++)); do
          if [[ "${w[j]}" =~ $VA_COOLIFY_KEY_TYPE_RE ]] && [[ "${w[j + 1]}" =~ $VA_COOLIFY_KEY_DATA_RE ]]; then
            joined=yes
          fi
        done
        rest="${line#*"$data"}"
        new="$VA_COOLIFY_SSH_OPTS $type $data$rest"
        if [ "$joined" = no ] && [ "$line" != "$new" ]; then
          line="$new"
          changed=yes
        fi
        break
      done
      [ "$joined" = no ] || break
    fi
    printf '%s\n' "$line"
  done <"$target" >"$tmp" || { rm -f "$tmp"; return 1; }
  if [ "$joined" = yes ]; then
    rm -f "$tmp"
    log "coolify: a line of $f holds another key before Coolify's, it was not changed: put each key on its own line"
    return 1
  fi
  if [ "$changed" = no ]; then
    rm -f "$tmp"
    return 0
  fi
  coolify_ssh_replace "$f" "$tmp" || return 1
  log "coolify: Coolify's SSH key in $f now logs in from private addresses only, with no forwarding"
}

# app_update_host: rc update limits Coolify's SSH key again, in case its installer added it again.
# When Coolify cannot name its key, nothing changes: the install limited it already.
app_update_host() {
  if ! coolify_ssh_pubkey >/dev/null; then
    log "coolify: Coolify did not name its SSH key, /root/.ssh/authorized_keys was not changed"
    return 0
  fi
  coolify_restrict_ssh_key
}

# coolify_install_version: the version to install, the one Coolify's stable channel names now. Fails,
# so nothing is installed, when it cannot be read, is not a release (x.y.z), or is older than the
# pinned release.
coolify_install_version() {
  local v
  v="$(coolify_stable_version)"
  if ! coolify_release "$v"; then
    log "coolify: cannot read the stable version from $VA_COOLIFY_VERSIONS_URL"
    return 1
  fi
  if coolify_version_newer "$VA_COOLIFY_VERSION" "$v"; then
    log "coolify: Coolify's stable channel names $v, older than $VA_COOLIFY_VERSION: not installed"
    return 1
  fi
  printf '%s' "$v"
}

# app_up_setup: Coolify's installer, the pinned release, once it passed its sha256 check again, given
# the stable version of the day (coolify_install_version). It runs with USER and HOME set for root (it names its SSH key after $USER and adds it to
# ~/.ssh/authorized_keys, and the first-boot service sets neither) and with no ROOT_USER_* values,
# so it never writes a password anywhere: app_create_admin makes the root user. The packages it would
# install itself go in first through apt_safe, which waits for the dpkg lock. A retry after Coolify
# came up does not run it again. Its own log is /data/coolify/source/installation-<date>.log; what it
# prints for a terminal goes to installer.out here. Then the status route and the status server.
app_up_setup() {
  local data installer version
  data="$(app_data_dir)"
  installer="$data/coolify-install.sh"
  if ! coolify_installer_ok "$installer"; then
    log "coolify: $installer is missing or not the pinned installer"
    return 1
  fi
  if coolify_api_up; then
    log "coolify: Coolify already answers on $VA_COOLIFY_URL, its installer is not run again"
  else
    version="$(coolify_install_version)" || return 1
    coolify_ssh_newline || return 1
    coolify_ssh_snapshot || return 1
    apt_safe install wget git openssl || return 1
    log "coolify: running Coolify's installer for $version (its log is in $(coolify_source ''))"
    if ! USER=root HOME=/root ROOT_USERNAME='' ROOT_USER_EMAIL='' ROOT_USER_PASSWORD='' \
      bash "$installer" "$version" </dev/null >>"$data/installer.out" 2>&1; then
      log "coolify: Coolify's installer failed (see $data/installer.out)"
      coolify_ssh_restore
      return 1
    fi
  fi
  coolify_ssh_restore || return 1
  coolify_wait_api || return 1
  coolify_restrict_ssh_key || return 1
  coolify_write_status_route || return 1
  app_compose up -d
}

# coolify_php <php code>: run PHP code in Coolify's app container through artisan tinker (the way
# Coolify's own docs change an instance from the shell) and print what it echoed after "VA:", the
# last such line. The code holds no secret.
coolify_php() {
  docker exec coolify php artisan tinker --execute "$1" 2>/dev/null | tr -d '\r' | sed -n 's/^VA://p' | tail -n 1
}

# coolify_state: one line of JSON: the number of accounts, the root user's email (user 0, the one
# Coolify's seeder and its first registration make) and whether sign-up is on.
coolify_state() {
  # shellcheck disable=SC2016 # PHP code
  coolify_php 'echo "VA:".json_encode(["users" => \App\Models\User::count(), "root" => \App\Models\User::find(0)?->email, "signup" => (bool) instanceSettings()->is_registration_enabled]).PHP_EOL;'
}

# coolify_root_is_admin: the root user is the only account and has the admin email, and sign-up is
# off in the instance settings. Fails closed when the state cannot be read.
coolify_root_is_admin() {
  local state
  state="$(coolify_state)" || return 1
  jq -e --arg e "$VA_ADMIN_EMAIL" '.users == 1 and .root == $e and .signup == false' <<<"$state" >/dev/null 2>&1
}

# coolify_apply_settings: the instance settings, as Coolify's settings pages save them: sign-up off
# (even where the seeder already turned it off, so no new default can open it) and automatic updates
# on (Coolify's default, set so it cannot change).
coolify_apply_settings() {
  [ "$(coolify_php 'instanceSettings()->update(["is_registration_enabled" => false, "is_auto_update_enabled" => true]); echo "VA:ok".PHP_EOL;')" = ok ]
}

# coolify_csrf <cookie jar>: the CSRF value of Coolify's login form on the loopback port, its session
# kept in the jar. Fails when there is no login form (Coolify sends a visitor to its registration
# page instead while no account exists and sign-up is on).
coolify_csrf() {
  local body token
  body="$(curl -fsS --max-time 30 -c "$1" -b "$1" "$VA_COOLIFY_URL/login" 2>/dev/null)" || return 1
  token="$(sed -n 's/.*name="_token" value="\([^"]*\)".*/\1/p' <<<"$body" | head -n 1)"
  [ -n "$token" ] || return 1
  printf '%s' "$token"
}

# coolify_sweep_secrets: the temporary files of the hooks below that hold a password (.admin-pw.*) or a
# logged-in session (.jar.*), removed from the app's data dir.
coolify_sweep_secrets() {
  local d
  d="$(app_data_dir)"
  rm -f "$d"/.admin-pw.* "$d"/.jar.*
}

# coolify_with_cleanup <function> [args...]: run a hook that writes such files, with none left before
# or after it: the ones an interrupted run left are removed first, a TERM, INT or HUP removes them
# before the hook dies (with the shell's usual status for that signal), and the caller's own traps
# for those signals come back when it ends. The hook runs in a subshell with set -e, as run_step
# runs every step (lib/steps.sh), so its first failing command ends it. Its status is the hook's.
# A caller that runs the hook in a condition (rc update's "! app_update_check") makes bash ignore
# set -e all the same, so the hooks also end every write that matters with || return 1.
coolify_with_cleanup() {
  local rc saved errexit=0
  saved="$(trap -p TERM INT HUP)"
  coolify_sweep_secrets
  trap 'coolify_sweep_secrets; exit 143' TERM
  trap 'coolify_sweep_secrets; exit 130' INT
  trap 'coolify_sweep_secrets; exit 129' HUP
  # Not "( ... ) || rc=$?": bash ignores set -e inside a command on the left of ||.
  case $- in *e*) errexit=1 ;; esac
  set +e
  (
    set -e
    "$@"
  )
  rc=$?
  [ "$errexit" = 0 ] || set -e
  trap - TERM INT HUP
  eval "$saved"
  coolify_sweep_secrets
  return "$rc"
}

# coolify_jar: a cookie jar in the app's data dir, mode 0600.
coolify_jar() {
  local jar
  jar="$(mktemp "$(app_data_dir)/.jar.XXXXXX")" || return 1
  chmod 600 "$jar"
  printf '%s' "$jar"
}

# coolify_login_ok <password file>: the admin email and the password from the file log in through
# Coolify's login form on the loopback port: the form answers with a redirect away from the login
# page. curl reads the password from the file itself (--data-urlencode name@file), so it is on no
# command line.
coolify_login_ok() {
  local jar token out rc=1
  jar="$(coolify_jar)" || return 1
  if token="$(coolify_csrf "$jar")" &&
    out="$(curl -sS --max-time 30 -o /dev/null -w '%{http_code} %{redirect_url}' -c "$jar" -b "$jar" \
      --data-urlencode "_token=$token" --data-urlencode "email=$VA_ADMIN_EMAIL" \
      --data-urlencode "password@$1" "$VA_COOLIFY_URL/login" 2>/dev/null)"; then
    case "$out" in
      "302 "*/login | "302 "*/login?* | "302 ") ;;
      "302 http"*) rc=0 ;;
    esac
  fi
  rm -f "$jar"
  return "$rc"
}

# coolify_signup_closed: sign-up is refused, as a visitor meets it: the registration page sends a
# visitor to the login page, and a registration post answers 403 (Coolify's CreateNewUser aborts when
# its instance settings refuse registration). The post carries an address that is not one, so even
# an open sign-up would not make an account from it. The instance setting itself must say off too.
coolify_signup_closed() {
  local jar token out rc=1
  out="$(curl -sS --max-time 30 -o /dev/null -w '%{http_code} %{redirect_url}' "$VA_COOLIFY_URL/register" 2>/dev/null)" || return 1
  case "$out" in
    "302 "*/login) ;;
    *) return 1 ;;
  esac
  jar="$(coolify_jar)" || return 1
  if token="$(coolify_csrf "$jar")" &&
    out="$(curl -sS --max-time 30 -o /dev/null -w '%{http_code}' -c "$jar" -b "$jar" \
      --data-urlencode "_token=$token" --data-urlencode "name=vps-apps check" \
      --data-urlencode "email=vps-apps-check" --data-urlencode "password=not-a-password" \
      --data-urlencode "password_confirmation=not-a-password" "$VA_COOLIFY_URL/register" 2>/dev/null)" &&
    [ "$out" = 403 ]; then
    rc=0
  fi
  rm -f "$jar"
  [ "$rc" -eq 0 ] || return 1
  jq -e '.signup == false' <<<"$(coolify_state)" >/dev/null 2>&1
}

# coolify_password_ok <file>: Coolify's rule for the root user (database/seeders/RootUserSeeder.php in
# 4.7.10: 8 characters at least, upper and lower case letters, a digit and a symbol, and not in a
# known breach, which only Coolify can check), judged on the exact bytes of the file. Only printable
# ASCII is accepted, so the password is one the customer can type in the login form. Also refused,
# so the seeder stores exactly the bytes that log in: more than 72 bytes (bcrypt reads no further),
# and a password wrapped in a pair of the same quotes (Laravel's env() takes those quotes off).
coolify_password_ok() {
  local LC_ALL=C pw
  pw="$(
    cat "$1"
    printf x
  )"
  pw="${pw%x}"
  [[ "$pw" =~ ^[[:print:]]+$ ]] || return 1
  [ "${#pw}" -ge 8 ] && [ "${#pw}" -le 72 ] || return 1
  [[ "$pw" =~ [a-z] ]] && [[ "$pw" =~ [A-Z] ]] && [[ "$pw" =~ [0-9] ]] || return 1
  [[ "$pw" =~ [[:punct:]] ]] || [[ "$pw" == *" "* ]] || return 1
  ! [[ "$pw" =~ ^\".*\"$ || "$pw" =~ ^\'.*\'$ ]]
}

# coolify_fallback_password_file <file>: write a password that meets Coolify's rule into <file>, kept
# in /root/vps-apps-credentials.txt (mode 600) first: a password that could not be saved is never
# used. A retry reuses the one already there. Fails when either file cannot be written.
coolify_fallback_password_file() {
  local cred pw hex
  cred="$(p /root/vps-apps-credentials.txt)"
  if [ -f "$cred" ]; then
    sed -n 's/^Password: //p' "$cred" | head -n1 | tr -d '\n' >"$1" || return 1
  fi
  if [ ! -s "$1" ]; then
    hex="$(openssl rand -hex 16)" || return 1
    [[ "$hex" =~ ^[0-9a-f]{32}$ ]] || return 1
    pw="Rc9-$hex"
    (
      umask 077
      mkdir -p "$(dirname "$cred")" &&
        printf "Coolify admin login, generated because the password you chose does not meet Coolify's rules\nEmail: %s\nPassword: %s\n" \
          "$VA_ADMIN_EMAIL" "$pw" | write_atomic "$cred" 0600
    ) || { pw=""; return 1; }
    printf '%s' "$pw" >"$1" || { pw=""; return 1; }
    pw=""
  fi
  [ -s "$1" ]
}

# coolify_seed_root <password file>: Coolify's RootUserSeeder, with the admin email and the password
# in the environment of this one docker exec (docker exec -e NAME takes the value from its own
# environment, so it is on no command line). 0 when the root user was made or already exists, 2
# when Coolify refuses the password by its rule, 1 for anything else. The seeder's reasons go to the
# log; they never hold the password.
coolify_seed_root() {
  local out pw
  pw="$(cat "$1")" || return 1
  out="$(ROOT_USER_EMAIL="$VA_ADMIN_EMAIL" ROOT_USER_PASSWORD="$pw" docker exec -e ROOT_USER_EMAIL \
    -e ROOT_USER_PASSWORD coolify php artisan db:seed --class=RootUserSeeder --force 2>&1)" || true
  pw=""
  case "$out" in
    *"Root user created successfully"* | *"Root user already exists"*) return 0 ;;
    *"Invalid Root User Environment Variables"*)
      # Laravel's validation messages name the rule, never the value.
      log "coolify: Coolify refused the root user: $(sed -n 's/^[[:space:]]*→[[:space:]]*//p' <<<"$out" | paste -sd ';' -)"
      return 2
      ;;
  esac
  log "coolify: the root user seeder failed: $(grep -m1 -E 'ERROR|rror' <<<"$out" | head -c 300)"
  return 1
}

# app_create_admin <password-file>: the root user from the password file, with the admin email as its
# login, through Coolify's own seeder (coolify_seed_root); then sign-up off and automatic updates on
# in the instance settings; then a login with the same password, so a retry after the account was
# made counts only when the password opens it. A password that breaks Coolify's rule (by our check
# or by Coolify's own answer, which also refuses a password found in a known breach) is replaced by a
# generated one in /root/vps-apps-credentials.txt, and the seeder runs again. Once that file exists,
# a retry uses it. Run through coolify_with_cleanup.
app_create_admin() {
  coolify_with_cleanup coolify_create_admin "$@"
}

coolify_create_admin() {
  local pwfile="$1" tmp rc=0
  tmp="$(mktemp "$(app_data_dir)/.admin-pw.XXXXXX")" || return 1
  chmod 600 "$tmp" || return 1
  if [ -f "$(p /root/vps-apps-credentials.txt)" ]; then
    log "coolify: a generated password is already in /root/vps-apps-credentials.txt, using it"
    coolify_fallback_password_file "$tmp" || return 1
    pwfile="$tmp"
  elif ! coolify_password_ok "$pwfile"; then
    log "coolify: the chosen password does not meet Coolify's rule, using a generated one"
    coolify_fallback_password_file "$tmp" || return 1
    pwfile="$tmp"
  fi
  if coolify_wait_api; then
    coolify_seed_root "$pwfile" || rc=$?
    if [ "$rc" -eq 2 ] && [ "$pwfile" != "$tmp" ]; then
      log "coolify: Coolify refused the chosen password, using a generated one"
      coolify_fallback_password_file "$tmp" || return 1
      pwfile="$tmp"
      rc=0
      coolify_seed_root "$pwfile" || rc=$?
    fi
  else
    rc=1
  fi
  if [ "$rc" -eq 0 ] && ! coolify_apply_settings; then
    log "coolify: cannot turn sign-up off in the instance settings"
    rc=1
  fi
  if [ "$rc" -eq 0 ] && ! coolify_login_ok "$pwfile"; then
    log "coolify: the root user does not log in with the password"
    rc=1
  fi
  rm -f "$tmp"
  [ "$rc" -eq 0 ]
}


# coolify_set_fqdn: Coolify's instance domain https://<host>, saved and applied the way its settings
# page does (app/Livewire/Settings/Index.php: save the setting, then the localhost server's
# setupDynamicProxyConfiguration, which writes the dashboard's Traefik routes to coolify.yaml with the
# Let's Encrypt resolver). Then that file must name the host.
coolify_set_fqdn() {
  local out
  out="$(coolify_php "\$s = instanceSettings(); \$s->fqdn = 'https://$VA_HOST'; \$s->save(); \\App\\Models\\Server::findOrFail(0)->setupDynamicProxyConfiguration(); echo 'VA:'.\$s->fqdn.PHP_EOL;")"
  [ "$out" = "https://$VA_HOST" ] || return 1
  grep -qF "Host(\`$VA_HOST\`)" "$(coolify_dynamic_dir)/coolify.yaml" 2>/dev/null
}

# coolify_wait_proxy_idle: wait, bounded, until no proxy start of Coolify's own is running. Its first
# boot dispatches one (StartProxy, async), which pulls Traefik's image, removes any coolify-proxy and
# starts a new one; while it runs, Coolify marks it in its cache for at most 5 minutes
# (Server::isProxyTransitionInProgress). Starting ours meanwhile would race it. Fails, so the base
# proxy stays, when the state cannot be read or the start does not end in time.
coolify_wait_proxy_idle() {
  local deadline=$((SECONDS + ${VA_COOLIFY_WAIT:-600}))
  # shellcheck disable=SC2016 # PHP code
  until [ "$(coolify_php 'echo "VA:".(\App\Models\Server::findOrFail(0)->isProxyTransitionInProgress() ? "busy" : "idle").PHP_EOL;')" = idle ]; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "coolify: Coolify's own proxy start is still running, or its state cannot be read"
      return 1
    fi
    sleep "${VA_COOLIFY_INTERVAL:-3}"
  done
}

# coolify_pull_proxy: Traefik's image, from the compose file Coolify wrote for its proxy, pulled while
# the base proxy still serves, so the ports change hands without waiting for a download. Coolify's
# StartProxy pulls it again, which is then instant. Nothing to do before Coolify wrote that file
# (StartProxy writes it, then pulls).
coolify_pull_proxy() {
  local f
  f="$(p /data/coolify/proxy/docker-compose.yml)"
  [ -f "$f" ] || return 0
  if ! docker compose -f "$f" pull --quiet >/dev/null 2>&1; then
    log "coolify: cannot pull the image of Coolify's proxy"
    return 1
  fi
}

# coolify_start_proxy: Coolify's proxy started the way its proxy page does (StartProxy, waited for,
# forced so an earlier start that could not bind the ports is replaced), then running. The stop that
# a failed handover persisted (force_stop) is lifted first, so Coolify keeps its proxy up from then
# on.
coolify_start_proxy() {
  # shellcheck disable=SC2016 # PHP code
  [ "$(coolify_php '$s = \App\Models\Server::findOrFail(0); $s->proxy->force_stop = false; $s->save(); \App\Actions\Proxy\StartProxy::run($s, async: false, force: true); echo "VA:ok".PHP_EOL;')" = ok ] || return 1
  [ "$(docker inspect -f '{{.State.Running}}' coolify-proxy 2>/dev/null)" = true ]
}

# coolify_stop_proxy: Coolify's proxy stopped through Coolify (StopProxy with force_stop, persisted in
# the server's proxy settings), so its server check does not start it again against the base proxy.
# When Coolify cannot do it, the container is removed.
coolify_stop_proxy() {
  if [ "$(coolify_php '\App\Actions\Proxy\StopProxy::run(\App\Models\Server::findOrFail(0), forceStop: true); echo "VA:ok".PHP_EOL;')" != ok ]; then
    log "coolify: Coolify could not stop its proxy, removing the container"
  fi
  if [ "$(docker inspect -f '{{.State.Running}}' coolify-proxy 2>/dev/null)" = true ]; then
    docker rm -f coolify-proxy >/dev/null 2>&1 || true
  fi
}

# coolify_take_web_ports: once Coolify's own proxy start is over and Traefik's image is here, the base
# proxy down (its volume kept), Coolify's Traefik up on 80 and 443, and the status file served on port
# 80 through our route.
coolify_take_web_ports() {
  coolify_wait_proxy_idle || return 1
  coolify_pull_proxy || return 1
  proxy_compose down || return 1
  coolify_start_proxy || return 1
  proxy_wait_serving
}

# coolify_give_back_web_ports: Coolify's Traefik stopped and the base proxy up again, best effort. The
# caller sets the failed page first, so the base proxy comes back showing it.
coolify_give_back_web_ports() {
  coolify_stop_proxy
  proxy_compose up -d || true
}

# app_expose: refuses while Coolify is not safe to put on the internet: the root user must be the
# only account, with the admin email, sign-up must be refused, and the password must log in (the
# generated one when the install made one, else the install's password file, read where it is).
# Then the status route and server, Coolify's instance domain, and the handover of ports 80 and 443
# from the base proxy to Coolify's Traefik. Only once that worked is the marker written and the site
# mode app. A failure in the handover shows the failed page, stops Coolify's proxy and brings the
# base proxy back. Run through coolify_with_cleanup.
app_expose() {
  coolify_with_cleanup coolify_expose
}

coolify_expose() {
  local pwf="${VA_PASSWORD_FILE:-}" tmp=""
  rm -f "$(app_data_dir)/exposed"
  coolify_wait_api || return 1
  if ! coolify_root_is_admin; then
    log "coolify: refusing to expose, the root user is not the only account with the admin email, or sign-up is on, or the state is unreadable"
    return 1
  fi
  if ! coolify_signup_closed; then
    log "coolify: refusing to expose, sign-up is not refused"
    return 1
  fi
  if [ -f "$(p /root/vps-apps-credentials.txt)" ]; then
    tmp="$(mktemp "$(app_data_dir)/.admin-pw.XXXXXX")" || return 1
    chmod 600 "$tmp"
    coolify_fallback_password_file "$tmp" || return 1
    pwf="$tmp"
  fi
  if [ ! -s "$pwf" ] || ! coolify_login_ok "$pwf"; then
    [ -z "$tmp" ] || rm -f "$tmp"
    log "coolify: refusing to expose, the root user does not log in with the password"
    return 1
  fi
  [ -z "$tmp" ] || rm -f "$tmp"
  coolify_write_status_route || return 1
  app_compose up -d || return 1
  if ! coolify_set_fqdn; then
    log "coolify: cannot set the instance domain https://$VA_HOST"
    return 1
  fi
  if ! coolify_take_web_ports; then
    log "coolify: Coolify's proxy did not take ports 80 and 443, the base proxy is back"
    set_site_mode failed
    coolify_give_back_web_ports
    return 1
  fi
  : >"$(app_data_dir)/exposed" || return 1
  set_site_mode app
}

# coolify_login_page <url> <host> <port>: <url>/login, reached on this server for <host>:<port>
# (--resolve, so the certificate is checked for <host>), is Coolify's login form. The body is
# captured first: a pipe into grep -q can fail curl with error 23 under pipefail.
coolify_login_page() {
  local body
  body="$(curl -fsS --max-time 10 --resolve "$2:$3:127.0.0.1" "$1/login")" || return 1
  grep -qF 'action="/login"' <<<"$body" && grep -qF 'name="password"' <<<"$body"
}

# app_ready_check: the status file answers on port 80 (through Traefik and our route), and the
# dashboard's login page answers over HTTPS on the server's own name with a valid certificate.
app_ready_check() {
  curl -fsS --max-time 10 -o /dev/null http://127.0.0.1/.well-known/app-status || return 1
  coolify_login_page "https://$VA_HOST" "$VA_HOST" 443
}

# coolify_fqdn: the instance domain in Coolify's settings now (empty when none is set).
coolify_fqdn() {
  coolify_php 'echo "VA:".((string) instanceSettings()->fqdn).PHP_EOL;'
}

# coolify_dashboard_url: the dashboard's address: the instance domain set in Coolify's settings
# (the customer may have changed it there), else, when there is none or it cannot be read or is not
# a plain http(s)://<name>[:<port>], https://$VA_HOST.
coolify_dashboard_url() {
  local u
  u="$(coolify_fqdn)"
  u="${u%/}"
  if [[ "$u" =~ ^https?://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?$ ]]; then
    printf '%s' "$u"
  else
    printf 'https://%s' "$VA_HOST"
  fi
}

# app_restart_check: for rc restart, which has no password file: Coolify's API answers on loopback,
# the status file on port 80, and the login page on the dashboard's current address
# (coolify_dashboard_url), so a domain changed in Coolify's settings does not fail it.
app_restart_check() {
  local url hostport host port
  coolify_api_up || return 1
  curl -fsS --max-time 10 -o /dev/null http://127.0.0.1/.well-known/app-status || return 1
  url="$(coolify_dashboard_url)"
  hostport="${url#*://}"
  host="${hostport%%:*}"
  port=443
  [[ "$url" == https://* ]] || port=80
  [ "$hostport" = "$host" ] || port="${hostport##*:}"
  coolify_login_page "$url" "$host" "$port"
}

# On a Coolify server the dashboard's domain and every deployed app's domains are Coolify's: it writes
# their Traefik routes and certificates itself. rc domain add has nothing to do here.
app_domain_check() {
  echo "On a Coolify server, set domains in Coolify's dashboard: the dashboard's own under Settings, and an app's on that app's page" >&2
  return 1
}

app_domain_added() {
  app_domain_check "$@"
}

# coolify_version: the Coolify version Coolify's .env names (its upgrade writes the new one there before
# the new version runs; coolify_running_version reads the one that runs).
coolify_version() {
  sed -n 's/^LATEST_IMAGE=//p' "$(coolify_source .env)" 2>/dev/null | head -n 1
}

# app_status: the Coolify version that runs and the dashboard's current address, and Coolify's own
# containers, for rc status. While Coolify does not answer, the version its .env names. The apps
# deployed in Coolify are listed in its dashboard.
app_status() {
  local v
  v="$(coolify_running_version)"
  [ -n "$v" ] || v="$(coolify_version) (Coolify does not answer right now)"
  echo "Coolify $v, its dashboard on $(coolify_dashboard_url)"
  docker ps -a --filter 'name=^coolify' --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}'
}

# app_restart: rc restart restarts Coolify's app container (its own advice for a stuck dashboard) and
# the status server. Coolify's database, its proxy and the apps deployed in it keep running.
app_restart() {
  docker restart coolify >/dev/null || return 1
  app_compose restart || return 1
  echo "Coolify's database, its proxy and the apps you deployed in it were not restarted"
}

# app_logs [name]: rc logs on a Coolify server, where Coolify's containers are not in the app's
# compose stack. Without a name, Coolify's app container (its realtime server runs inside it since
# Coolify 4.4); with the name of one of Coolify's own containers (its database, Redis, its proxy, and
# its metrics agent Sentinel when that is on), that container; else a service of the status stack
# (status).
app_logs() {
  case "${1:-coolify}" in
    coolify | coolify-db | coolify-redis | coolify-proxy | coolify-sentinel)
      docker logs --tail 200 -f "${1:-coolify}"
      ;;
    *) app_compose logs --tail 200 -f "$1" ;;
  esac
}

# coolify_running_version: the version of the Coolify app that runs now, as it reports it itself
# (config('constants.coolify.version'), from the release.json built into its image). Not the .env:
# Coolify's upgrade.sh writes the new LATEST_IMAGE there before it replaces the container.
coolify_running_version() {
  coolify_php 'echo "VA:".config("constants.coolify.version").PHP_EOL;'
}

# coolify_update_channel: the update channel set in Coolify's settings (stable, preview, nightly or
# custom).
coolify_update_channel() {
  coolify_php 'echo "VA:".(instanceSettings()->update_channel ?: "stable").PHP_EOL;'
}

# coolify_stable_version: the newest stable Coolify on Coolify's CDN: .stable.coolify.version in its
# versions.json (what Coolify's own installer and updater read), else the older .coolify.v4.version.
coolify_stable_version() {
  curl -fsSL --max-time 30 "$VA_COOLIFY_VERSIONS_URL" 2>/dev/null |
    jq -r '.stable.coolify.version // .coolify.v4.version // empty' 2>/dev/null
}

# coolify_release <version>: a plain stable release number, x.y.z.
coolify_release() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

# coolify_version_newer <a> <b>: version a is newer than version b.
coolify_version_newer() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" = "$1" ]
}

# app_self_update: rc update's own step for Coolify: Coolify's upgrade to its newest stable release,
# when that is newer than the one running, through the same code as the upgrade button of its
# dashboard (UpdateCoolify: a database backup first when Coolify is set to make one, a lock against a
# second upgrade, never a downgrade, then Coolify's upgrade.sh). A Coolify set to another update
# channel, or running a pre-release, is left to Coolify. It waits, bounded, until the app runs the
# target version and Coolify answers again; a fresh error status from upgrade.sh fails it at once. Coolify also updates itself every day.
app_self_update() {
  local current latest channel deadline before now
  if ! coolify_wait_api; then
    echo "rc update: Coolify does not answer on $VA_COOLIFY_URL, so it was not updated" >&2
    return 1
  fi
  channel="$(coolify_update_channel)"
  if [ -z "$channel" ]; then
    echo "rc update: cannot read Coolify's update channel" >&2
    return 1
  fi
  if [ "$channel" != stable ]; then
    echo "Coolify follows its $channel update channel: rc update leaves its updates to Coolify"
    return 0
  fi
  current="$(coolify_running_version)"
  if [ -n "$current" ] && ! coolify_release "$current"; then
    echo "Coolify $current is not a stable release: rc update leaves its updates to Coolify"
    return 0
  fi
  latest="$(coolify_stable_version)" || latest=""
  if ! coolify_release "$current" || ! coolify_release "$latest"; then
    echo "rc update: cannot tell Coolify's version (running '${current}', newest stable '${latest}')" >&2
    return 1
  fi
  if ! coolify_version_newer "$latest" "$current"; then
    echo "Coolify $current is up to date (newest stable: $latest)"
    return 0
  fi
  echo "Coolify: updating from $current to $latest with Coolify's own upgrade"
  # upgrade.sh writes its progress to .upgrade-status (step|message|time); what an earlier upgrade
  # left there says nothing about this one.
  before="$(cat "$(coolify_source .upgrade-status)" 2>/dev/null || true)"
  if [ "$(coolify_php '\App\Actions\Server\UpdateCoolify::run(true); echo "VA:started".PHP_EOL;')" != started ]; then
    echo "rc update: Coolify did not start its upgrade" >&2
    return 1
  fi
  deadline=$((SECONDS + ${VA_COOLIFY_UPDATE_WAIT:-1200}))
  # The version Coolify runs decides, as for Coolify's own installer: upgrade.sh removes its status
  # file 10 seconds after step 6, so a slow check may never see step 6. Only a fresh error fails at
  # once, and the version is not asked while this upgrade reports steps 1 to 5 (the old app is still
  # up or Coolify is down).
  while :; do
    now="$(cat "$(coolify_source .upgrade-status)" 2>/dev/null || true)"
    if [ -n "$now" ] && [ "$now" != "$before" ] && [ "${now%%|*}" = error ]; then
      echo "rc update: Coolify's upgrade failed (${now#*|}), see $(coolify_source 'upgrade-*.log')" >&2
      return 1
    fi
    if { [ "$now" = "$before" ] || [[ "$now" != [1-5]\|* ]]; } &&
      [ "$(coolify_running_version)" = "$latest" ] && coolify_api_up; then
      break
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "rc update: Coolify does not run $latest yet; its upgrade may still be running (see $(coolify_source 'upgrade-*.log'))" >&2
      return 1
    fi
    sleep "${VA_COOLIFY_INTERVAL:-3}"
  done
  echo "Coolify $latest"
}

# app_update_check: after rc update, sign-up must still be refused. It first waits for Coolify to
# answer (an upgrade restarts it), then checks, turning sign-up off again when it is on, a bounded
# number of times. Only when sign-up is still not refused, or cannot be checked, at the end is the
# dashboard's route removed from Traefik (the apps deployed in Coolify keep theirs), and rc update
# fails. Coolify writes the route again when it next starts.
app_update_check() {
  coolify_with_cleanup coolify_update_check
}

coolify_update_check() {
  local n=0 tries="${VA_COOLIFY_CHECK_TRIES:-10}"
  coolify_wait_api || log "coolify: Coolify does not answer after the update"
  while [ "$n" -lt "$tries" ]; do
    if coolify_signup_closed; then
      return 0
    fi
    log "coolify: sign-up is not refused after the update, turning it off again"
    if coolify_apply_settings && coolify_signup_closed; then
      return 0
    fi
    n=$((n + 1))
    sleep "${VA_COOLIFY_INTERVAL:-3}"
  done
  rm -f "$(coolify_dynamic_dir)/coolify.yaml"
  log "coolify: sign-up is not refused after the update, or cannot be checked: the dashboard's route is removed"
  return 1
}
