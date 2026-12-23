#!/usr/bin/env bash
# A host app: one that runs on the server itself, not in a container (nodejs, python, laravel), behind the same
# HTTPS proxy as every other app. Sourced by such an app's app.sh (after lib/common.sh,
# base/50-firewall.sh and base/60-proxy.sh), and run as a program by its sync unit:
#   bash lib/host-app.sh sync
#
# How the proxy reaches it. The proxy (caddy-docker-proxy) runs in a container on the external
# network `web`. The app listens on its port on every address of the host, and the host answers
# the proxy on the web network's gateway, the host's own address on that bridge. So:
#   - /etc/vps-apps/host-app records the port and the web network as Docker reports it: the bridge
#     interface, the IPv4 subnet and the gateway (host_app_sync writes it, host_app_read in
#     lib/common.sh reads it back and checks every value).
#   - base/50-firewall.sh renders one rule from it, and no other rule names the port:
#       iifname "<bridge>" ip saddr <subnet> tcp dport <port> accept
#     The input policy is drop, so the port answers only the containers on the web network, never
#     the internet (rp_filter, base/30-sysctl.sh, drops a packet that claims a web network source
#     on another interface).
#   - base/60-proxy.sh, in app mode, renders the site block for the server's name and every domain
#     added with rc domain add, proxied to <gateway>:<port>.
# Docker keeps a network's subnet for its life, but a network made again (a reinstalled Docker, a
# removed network) can get another one. The sync unit runs after every start of Docker and every
# five minutes, and follows such a change; when nothing changed it changes nothing.

# host_app_web_net: print "<bridge> <subnet> <gateway>" for the web network: the bridge interface
# (the network's bridge-name option, else br- and the first 12 characters of its ID, as Docker names
# it), its first IPv4 subnet and that subnet's gateway. Fails with a message when the network cannot
# be read or a value is not of its shape.
host_app_web_net() {
  local json out bridge subnet gateway
  if ! json="$(docker network inspect web --format '{{json .}}' 2>/dev/null)"; then
    echo "host app: cannot read the web network (docker network inspect web)" >&2
    return 1
  fi
  if ! out="$(jq -r '
      (.Options["com.docker.network.bridge.name"] // ("br-" + (.Id // "")[0:12])) as $bridge
      | ([.IPAM.Config[]? | select((.Subnet // "") | test("^[0-9.]+/[0-9]+$"))][0] // {}) as $v4
      | "\($bridge) \($v4.Subnet // "") \($v4.Gateway // "")"' <<<"$json" 2>/dev/null)"; then
    echo "host app: cannot parse the web network" >&2
    return 1
  fi
  read -r bridge subnet gateway <<<"$out"
  if ! host_app_valid 1 "${bridge:-}" "${subnet:-}" "${gateway:-}"; then
    echo "host app: the web network has no bridge, IPv4 subnet and gateway of their shape: '$out'" >&2
    return 1
  fi
  printf '%s %s %s\n' "$bridge" "$subnet" "$gateway"
}

# host_app_applied <port> <bridge> <subnet> <gateway> <site mode>: what the record says is in force:
# the rule in the boot file and in the rules the kernel has loaded, and, in app mode, the proxy's site
# as host_app_site renders it from the record now: its names line (VA_HOST and every domain) and the
# gateway and port it sends the app's visitors to.
host_app_applied() {
  local rule="iifname \"$2\" ip saddr $3 tcp dport $1 accept" chain site caddy
  grep -qxF "    $rule" "$(p /etc/vps-apps/vps-apps.nft)" 2>/dev/null || return 1
  chain="$(nft list chain inet vps_apps input 2>/dev/null)" || return 1
  grep -qF "$rule" <<<"$chain" || return 1
  [ "$5" = app ] || return 0
  grep -qxF "	reverse_proxy $4:$1" "$(p /etc/vps-apps/caddy/Caddyfile)" 2>/dev/null || return 1
  site="$(host_app_site 2>/dev/null)" || return 1
  caddy="$(cat "$(p /etc/vps-apps/caddy/Caddyfile)" 2>/dev/null)" || return 1
  [[ "$caddy" == *"$site"* ]]
}

# host_app_sync [port]: record the port (or the one already recorded) with the web network as it is
# now, and apply it: the firewall, and the site block when the site mode is app. Without a port and
# without a record there is no host app here: nothing is done and Docker is not asked. When the
# record would not change and the rule and the site are in force, nothing is written or applied;
# when one of them is gone or stale (a flushed ruleset, a Caddyfile written by hand), both are
# applied again. When the firewall refuses the new rules, or the site cannot be written, the earlier
# record and its rules are put back (or none, on a first sync) and it fails. It runs in a subshell
# of its own, so the firewall lock it takes is let go when it ends.
# shellcheck disable=SC2119,SC2120 # the port is passed by the app (apps/nodejs/app.sh, apps/python/app.sh, apps/laravel/app.sh)
host_app_sync() (
  port="${1:-}" backup="" mode="" same=no
  file="$(host_app_file)"
  if [ -z "$port" ]; then
    [ -e "$file" ] || exit 0
    host_app_read || exit 1
    port="$HOST_APP_PORT"
  fi
  net="$(host_app_web_net)" || exit 1
  read -r bridge subnet gateway <<<"$net"
  if ! host_app_valid "$port" "$bridge" "$subnet" "$gateway"; then
    echo "host app: '$port' is not a port from 1 to 65535" >&2
    exit 1
  fi
  port="$((10#$port))"
  content="$(printf 'PORT=%s\nBRIDGE=%s\nSUBNET=%s\nGATEWAY=%s' "$port" "$bridge" "$subnet" "$gateway")"

  # rc port and every other sync wait here, so the record and the loaded rules always match. The site
  # mode is read once the lock is held: app_expose may change it while this waits.
  fw_lock
  [ ! -r "$(p /var/lib/vps-apps/site-mode)" ] || mode="$(cat "$(p /var/lib/vps-apps/site-mode)")"
  if [ -e "$file" ] && [ "$(cat "$file")" = "$content" ]; then
    host_app_applied "$port" "$bridge" "$subnet" "$gateway" "$mode" && exit 0
    log "host app: the rule or the proxy's site for port $port is not in force, applied again"
    same=yes
  fi
  mkdir -p "$(dirname "$file")" || exit 1
  if [ "$same" = no ] && [ -e "$file" ]; then
    backup="$(mktemp "$(dirname "$file")/.host-app.XXXXXX")" || exit 1
    cp "$file" "$backup" || {
      rm -f "$backup"
      exit 1
    }
  fi
  # host_app_undo <message>: the earlier record back (none on a first sync) and its rules loaded.
  host_app_undo() {
    if [ "$same" = no ]; then
      if [ -n "$backup" ]; then
        mv -f "$backup" "$file"
      else
        rm -f "$file"
      fi
    fi
    echo "host app: $1" >&2
  }
  if [ "$same" = no ] && ! printf '%s\n' "$content" | write_atomic "$file" 0644; then
    host_app_undo "cannot write $file, nothing changed"
    exit 1
  fi
  if ! firewall_apply; then
    host_app_undo "the firewall refused the rule for the web network $subnet, nothing changed"
    exit 1
  fi
  if [ "$mode" = app ] && ! set_site_mode app; then
    host_app_undo "the proxy's site for the web network $subnet cannot be written, the earlier rule is put back"
    firewall_apply || true
    exit 1
  fi
  rm -f "$backup"
  [ "$same" = yes ] || log "host app: port $port from the web network $subnet on $bridge, gateway $gateway"
)

# host_app_remove: no host app here any more: the record goes, and the firewall without its rule. In
# a subshell of its own, like host_app_sync, so the firewall lock is let go when it ends.
host_app_remove() (
  fw_lock
  rm -f "$(host_app_file)"
  firewall_apply
)

# host_app_install_units: the sync unit, run after every start of Docker (WantedBy docker.service,
# so a restart of Docker runs it again), and its timer, every five minutes. The unit is a oneshot
# without RemainAfterExit: it is inactive between runs, so each start of Docker starts it again.
host_app_install_units() {
  local dir
  dir="$(p /etc/systemd/system)"
  mkdir -p "$dir" || return 1
  write_atomic "$dir/vps-apps-host-app.service" 0644 <<'EOF' || return 1
# Managed by vps-apps: keeps the firewall rule and the proxy's site of the app that runs on this
# server on the web network as Docker has it now (lib/host-app.sh).
[Unit]
Description=vps-apps: follow the web network for the app on this server
After=docker.service

[Service]
Type=oneshot
ExecStart=/bin/bash /opt/vps-apps/current/lib/host-app.sh sync

[Install]
WantedBy=docker.service
EOF
  write_atomic "$dir/vps-apps-host-app.timer" 0644 <<'EOF' || return 1
# Managed by vps-apps: runs vps-apps-host-app.service every five minutes.
[Unit]
Description=vps-apps: follow the web network for the app on this server, every five minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
Unit=vps-apps-host-app.service

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload || return 1
  systemctl enable vps-apps-host-app.service || return 1
  systemctl enable --now vps-apps-host-app.timer
}

# host_app_dport_has <dport expression> <port>: true when the expression after "tcp dport" in a rule
# as nft lists it (one port, a range, or a set of either) takes the port.
host_app_dport_has() {
  local expr="$1" port="$2" item lo hi
  expr="${expr#\{}"
  expr="${expr%\}}"
  for item in ${expr//,/ }; do
    if [[ "$item" =~ ^([0-9]+)-([0-9]+)$ ]]; then
      lo="${BASH_REMATCH[1]}" hi="${BASH_REMATCH[2]}"
      if [ "$port" -ge "$lo" ] && [ "$port" -le "$hi" ]; then
        return 0
      fi
    elif [ "$item" = "$port" ]; then
      return 0
    fi
  done
  return 1
}

# host_app_closed_outside: true when the loaded rules let the app's port in from the web network
# alone: it is not in open-ports, the input chain's policy is drop, the one rule for the web network
# is loaded, and every rule that takes the port carries both of its conditions.
host_app_closed_outside() {
  local chain line expr found=no entry
  host_app_read || return 1
  while IFS= read -r entry; do
    if [ "$entry" = "$HOST_APP_PORT/tcp" ]; then
      echo "host app: port $HOST_APP_PORT is open to everyone in $(p /etc/vps-apps/open-ports)" >&2
      return 1
    fi
  done < <(fw_open_ports "$(p /etc/vps-apps/open-ports)")
  if ! chain="$(nft list chain inet vps_apps input)"; then
    echo "host app: cannot list the firewall's input chain" >&2
    return 1
  fi
  if ! grep -qE 'hook input .*policy drop;' <<<"$chain"; then
    echo "host app: the firewall's input policy is not drop" >&2
    return 1
  fi
  while IFS= read -r line; do
    [[ "$line" == *"tcp dport "* ]] || continue
    expr="${line#*tcp dport }"
    if [[ "$expr" == "{"* ]]; then
      expr="${expr%%\}*}}"
    else
      expr="${expr%% *}"
    fi
    host_app_dport_has "$expr" "$HOST_APP_PORT" || continue
    if [[ "$line" != *"iifname \"$HOST_APP_BRIDGE\" "* ]] || [[ "$line" != *"ip saddr $HOST_APP_SUBNET "* ]]; then
      echo "host app: a rule lets port $HOST_APP_PORT in from outside the web network: $line" >&2
      return 1
    fi
    found=yes
  done <<<"$chain"
  if [ "$found" != yes ]; then
    echo "host app: no rule lets the proxy reach port $HOST_APP_PORT" >&2
    return 1
  fi
}

# Run as a program (the sync unit): the libraries it needs, the server's name for the site block,
# then the sync.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -o pipefail
  VA_HOST_APP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  # shellcheck source=lib/common.sh
  . "$VA_HOST_APP_ROOT/lib/common.sh"
  # shellcheck source=base/50-firewall.sh
  . "$VA_HOST_APP_ROOT/base/50-firewall.sh"
  # shellcheck source=base/60-proxy.sh
  . "$VA_HOST_APP_ROOT/base/60-proxy.sh"
  case "${1:-}" in
    sync)
      [ -e "$(host_app_file)" ] || exit 0
      # The server's name goes into the proxy's site: checked as install.sh and rc check it.
      if ! read_app_env || ! valid_hostname "$VA_HOST"; then
        echo "host app: no valid server name in $(p /etc/vps-apps/app.env)" >&2
        exit 1
      fi
      # shellcheck disable=SC2119 # no port: the one recorded
      host_app_sync || exit 1
      ;;
    *)
      echo "usage: host-app.sh sync" >&2
      exit 2
      ;;
  esac
fi
