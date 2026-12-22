#!/usr/bin/env bash
# Shared helpers: path prefixing and logging. Sourced, never executed.
# Every filesystem path goes through p so tests can run in a temp root.

# p <abs-path>: echo the path under VPS_APPS_ROOT (empty on a real server).
p() {
  printf '%s%s\n' "${VPS_APPS_ROOT:-}" "$1"
}

# The results an app's hook returns on purpose, where an ordinary failure (1, 2, or a command's own
# code passed on, such as curl's 3) means something else. Rare codes, so no command passed on means
# them by chance. VA_UPDATE_KEPT: app_update_config kept the app's previous release (rc update).
# VA_RESTART_REFUSED: app_restart_check says the app will not start as it is (rc restart).
# shellcheck disable=SC2034 # read by bin/rc.d and the apps
VA_UPDATE_KEPT=75
# shellcheck disable=SC2034
VA_RESTART_REFUSED=76

# log <msg>: append "<ISO-8601 UTC> <msg>" to the install log.
log() {
  local file
  file="$(p /var/log/vps-apps-install.log)"
  mkdir -p "$(dirname "$file")"
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$file"
}

# write_atomic <dest> <mode>: store stdin as <dest> through a temp file in the destination's own
# directory (same filesystem) and a rename, so a reader never sees a partial file, including a
# container reading a mounted directory. The temp file is removed if any step fails.
write_atomic() {
  local dest="$1" mode="$2" tmp
  tmp="$(mktemp "$(dirname "$dest")/.tmp.XXXXXX")" || return 1
  if ! { cat >"$tmp" && chmod "$mode" "$tmp" && mv -f "$tmp" "$dest"; }; then
    rm -f "$tmp"
    return 1
  fi
}

# read_app_env: the installed app's settings, read as data (never sourced), into VA_APP, VA_MODE,
# VA_HOST (lowercased), VA_IP and VA_ADMIN_EMAIL, and the file's path into VA_ENV_FILE. The file is
# /etc/vps-apps/app.env, which install.sh writes from its validated arguments; a server installed
# before app.env existed only has the bootstrap's /etc/vps-apps/env. Fails when neither can be
# read. The values are not validated here.
# shellcheck disable=SC2034 # the variables are the result, read by the callers
read_app_env() {
  local key value
  VA_ENV_FILE="$(p /etc/vps-apps/app.env)"
  [ -r "$VA_ENV_FILE" ] || VA_ENV_FILE="$(p /etc/vps-apps/env)"
  [ -r "$VA_ENV_FILE" ] || return 1
  VA_APP="" VA_MODE="" VA_HOST="" VA_IP="" VA_ADMIN_EMAIL=""
  while IFS='=' read -r key value || [ -n "$key" ]; do
    case "$key" in
      APP) VA_APP="$value" ;;
      MODE) VA_MODE="$value" ;;
      VA_HOST) VA_HOST="${value,,}" ;;
      VA_IP) VA_IP="$value" ;;
      ADMIN_EMAIL) VA_ADMIN_EMAIL="$value" ;;
    esac
  done <"$VA_ENV_FILE"
}

# valid_email <address>: a conservative lowercase address that n8n accepts as its owner login: a
# local part of a-z, 0-9 and . _ % + - (no dot at either end or twice in a row, 64 characters at
# most), an @, and a DNS name whose last label is 2 to 63 letters; 254 characters in total. The
# bootstrap embedded in the recipe checks the same email_re.
valid_email() {
  local email_re='^[a-z0-9_%+-]+(\.[a-z0-9_%+-]+)*@([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'
  local local_part="${1%@*}"
  [ "${#1}" -le 254 ] && [ "${#local_part}" -le 64 ] && [[ "$1" =~ $email_re ]]
}

# valid_hostname <name>: a lowercase DNS name with at least two labels, each 1 to 63 characters of
# a-z, 0-9 and hyphen (not at either end), 253 characters in total. The one rule every entry point
# (install.sh, rc) uses.
valid_hostname() {
  local name="$1"
  local re='^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$'
  [ "${#name}" -le 253 ] && [[ "$name" =~ $re ]]
}

# valid_ipv4 <addr>: a dotted quad with every octet 0 to 255.
valid_ipv4() {
  local octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
  [[ "$1" =~ ^${octet}(\.${octet}){3}$ ]]
}

# host_app_file: the path of the host app's record. A host app runs on the server itself, not in a
# container (nodejs, python), and lib/host-app.sh writes this file: the app's port and the web network the
# proxy reaches it from. base/50-firewall.sh renders its one firewall rule from it, base/60-proxy.sh
# its site block.
host_app_file() {
  p /etc/vps-apps/host-app
}

# fenced_bridges_file: the path of the record of fenced container networks, one Linux bridge name per
# line: networks whose containers may reach the internet and nothing of the server (hermes: its agent's
# network, where an AI agent with a shell runs). base/50-firewall.sh renders, for each, a drop of
# everything the bridge sends to the host itself (the input chain: SSH, the proxy, any opened port),
# and in DOCKER-USER a drop of link-local addresses (a cloud's metadata service, 169.254.169.254) but
# DNS, of any published port reached through one of the host's addresses (a DNAT'd connection), and of
# everything over IPv6.
fenced_bridges_file() {
  p /etc/vps-apps/fenced-bridges
}

# sealed_bridges_file: the path of the record of sealed container networks, one Linux bridge name per
# line: internal networks that join two containers and nothing else (hermes: its web app's network,
# where only the proxy reaches the agent's web app). base/50-firewall.sh renders, for each, a drop of
# everything the bridge sends to the host itself (the input chain), and in the forward chain and in
# DOCKER-USER a drop of everything that would leave the bridge for another interface or come in from
# one, so its members reach each other and nothing else; over IPv6 nothing.
sealed_bridges_file() {
  p /etc/vps-apps/sealed-bridges
}

# fenced_bridges: each bridge name of the record, once, in order; nothing when there is no record.
# Fails with a message when a line is not a bridge name (1 to 15 of a-z, 0-9, ".", "_" and "-",
# starting with a letter or a digit), so a bad record never reaches a rule.
fenced_bridges() {
  bridge_record "$(fenced_bridges_file)"
}

# sealed_bridges: as fenced_bridges, for the record of sealed bridges.
sealed_bridges() {
  bridge_record "$(sealed_bridges_file)"
}

# bridge_record <file>: each bridge name of the record, once, in order (fenced_bridges).
bridge_record() {
  local f="$1" line seen=" "
  [ -e "$f" ] || return 0
  if [ ! -r "$f" ]; then
    echo "firewall: cannot read $f" >&2
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    if ! [[ "$line" =~ ^[a-z0-9][a-z0-9._-]{0,14}$ ]]; then
      echo "firewall: $f has a line that is not a bridge name: '$line'" >&2
      return 1
    fi
    [[ "$seen" != *" $line "* ]] || continue
    seen+="$line "
    printf '%s\n' "$line"
  done <"$f"
}

# fence_bridge <name>: the bridge added to the record (0644) unless it is there; the other lines kept.
fence_bridge() {
  bridge_record_add "$(fenced_bridges_file)" "$1"
}

# seal_bridge <name>: as fence_bridge, for the record of sealed bridges.
seal_bridge() {
  bridge_record_add "$(sealed_bridges_file)" "$1"
}

# bridge_record_add <file> <name>: the bridge added to the record (0644) unless it is there.
bridge_record_add() {
  local f="$1" names
  if ! [[ "$2" =~ ^[a-z0-9][a-z0-9._-]{0,14}$ ]]; then
    echo "firewall: not a bridge name: '$2'" >&2
    return 1
  fi
  names="$(bridge_record "$f")" || return 1
  ! grep -qxF -- "$2" <<<"$names" || return 0
  mkdir -p "$(dirname "$f")" || return 1
  printf '%s\n' ${names:+"$names"} "$2" | write_atomic "$f" 0644
}

# host_app_valid <port> <bridge> <subnet> <gateway>: each has its shape: a port from 1 to 65535, an
# interface name (15 characters at most, as the kernel allows), an IPv4 subnet with its prefix, an
# IPv4 address. IPv6 is refused: the web network's IPv4 side is the one the proxy uses.
host_app_valid() {
  local octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
  [[ "$1" =~ ^[0-9]{1,5}$ ]] && [ "$((10#$1))" -ge 1 ] && [ "$((10#$1))" -le 65535 ] &&
    [[ "$2" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,14}$ ]] &&
    [[ "$3" =~ ^${octet}(\.${octet}){3}/(3[0-2]|[12]?[0-9])$ ]] &&
    valid_ipv4 "$4"
}

# host_app_read: the host app's record, read as data (never sourced), into HOST_APP_PORT,
# HOST_APP_BRIDGE, HOST_APP_SUBNET and HOST_APP_GATEWAY. Every value must have its shape: a port
# from 1 to 65535, an interface name, an IPv4 subnet with its prefix, an IPv4 address. They go into
# firewall rules and the Caddyfile, so anything else fails with a message and nothing is used.
# shellcheck disable=SC2034 # the variables are the result, read by the callers
host_app_read() {
  local file key value port="" bridge="" subnet="" gateway=""
  file="$(host_app_file)"
  if [ ! -r "$file" ]; then
    echo "host app: cannot read $file" >&2
    return 1
  fi
  while IFS='=' read -r key value || [ -n "$key" ]; do
    case "$key" in
      PORT) port="$value" ;;
      BRIDGE) bridge="$value" ;;
      SUBNET) subnet="$value" ;;
      GATEWAY) gateway="$value" ;;
    esac
  done <"$file"
  if ! host_app_valid "$port" "$bridge" "$subnet" "$gateway"; then
    echo "host app: $file does not hold a port, a bridge, an IPv4 subnet and a gateway of their shape" >&2
    return 1
  fi
  HOST_APP_PORT="$((10#$port))" HOST_APP_BRIDGE="$bridge" HOST_APP_SUBNET="$subnet" HOST_APP_GATEWAY="$gateway"
}
