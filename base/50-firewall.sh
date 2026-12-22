#!/usr/bin/env bash
# Base step 6: host firewall (own nftables table) plus DOCKER-USER rules for container ports.
# Sourced, never executed; bin/rc sources it too for the render and apply helpers.

VA_BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The last line of files/vps-apps.nft.tmpl: a staged nft file that does not end with it was cut short.
VA_NFT_LAST_LINE="# End of the vps-apps rules."

# fw_have <command>: true when the command exists (tests override it).
fw_have() {
  command -v "$1" >/dev/null 2>&1
}

# fw_v6: true when the IPv6 layer can be used. ip6tables-restore exists on every Ubuntu, but on a
# kernel booted with ipv6.disable=1 ip6tables cannot even list its filter table, and every load fails.
# The check waits for the xtables lock (-w), so a busy Docker is not read as no IPv6. A skip is logged.
fw_v6() {
  if fw_have ip6tables-restore && fw_have ip6tables && ip6tables -w -S >/dev/null 2>&1; then
    return 0
  fi
  log "firewall: the IPv6 layer is skipped: ip6tables is missing or cannot list its table"
  return 1
}

# fw_norm_entry <port>[/tcp|/udp]: print "<port>/<proto>" with leading zeros removed (tcp when
# no protocol is given), or fail. The one validator shared by rc port and the open-ports file.
fw_norm_entry() {
  local port="${1%%/*}" proto=tcp
  if [[ "$1" == */* ]]; then
    proto="${1#*/}"
  fi
  [[ "$port" =~ ^[0-9]{1,5}$ ]] || return 1
  if [ "$((10#$port))" -lt 1 ] || [ "$((10#$port))" -gt 65535 ]; then
    return 1
  fi
  if [ "$proto" != tcp ] && [ "$proto" != udp ]; then
    return 1
  fi
  printf '%s/%s\n' "$((10#$port))" "$proto"
}

# fw_open_ports <file>: print every entry of the open-ports file as "<port>/<tcp|udp>". Blank
# lines and # comments are skipped. A malformed line fails with a message naming it, and
# nothing is printed, so callers never act on a half-read file.
fw_open_ports() {
  [ -f "$1" ] || return 0
  local raw line entry out="" n=0
  while IFS= read -r raw || [ -n "$raw" ]; do
    n=$((n + 1))
    line="${raw%%#*}"
    line="${line//[[:space:]]/}"
    [ -n "$line" ] || continue
    if ! entry="$(fw_norm_entry "$line")"; then
      echo "firewall: $1 line $n: '$raw' is not <port>/<tcp|udp> with a port from 1 to 65535" >&2
      return 1
    fi
    out+="$entry"$'\n'
  done <"$1"
  if [ -n "$out" ]; then
    printf '%s' "$out"
  fi
}

# fw_ssh_ports: every TCP port sshd listens on, from the port and listenaddress lines of sshd -T,
# plus 22 always; only 22 when sshd -T fails, which is logged. One per line, sorted. sshd -T needs
# the privilege separation directory, which a first boot may not have yet (as in base_ssh).
fw_ssh_ports() {
  local cfg=""
  { mkdir -p "$(p /run/sshd)" && chmod 0755 "$(p /run/sshd)"; } 2>/dev/null || true
  if ! cfg="$(sshd -T 2>/dev/null)"; then
    cfg=""
    log "firewall: sshd -T failed, SSH is kept open on 22 only"
  fi
  {
    echo 22
    awk '$1 == "port" { p = $2 }
      $1 == "listenaddress" { n = split($2, a, ":"); p = (n > 1) ? a[n] : "" }
      ($1 == "port" || $1 == "listenaddress") && p ~ /^[0-9]+$/ && p + 0 >= 1 && p + 0 <= 65535 { print p + 0 }' <<<"$cfg"
  } | sort -un
}

# render_nft <open-ports-file> [<ext_if>]: print the nftables file. Fails when the template cannot be
# read, or when a host app is recorded (/etc/vps-apps/host-app, see lib/host-app.sh) and its record is
# not of its shape. A host app's port is accepted only on the web network's bridge and from that
# network's subnet: the proxy reaches it there, nothing from outside does (rp_filter drops a spoofed
# source). A fenced bridge (fenced_bridges) needs <ext_if>, the IPv4 external interface, and is
# never it; a sealed bridge (sealed_bridges) is never <ext_if> nor fenced too. Without either the
# file has no forward chain.
render_nft() {
  local ext_if="${2:-}" line entry port name names sealed rules="" ssh_rules="" host_rule="" fenced="" forward=""
  local tmpl="$VA_BASE_DIR/files/vps-apps.nft.tmpl"
  if [ ! -r "$tmpl" ]; then
    echo "firewall: cannot read $tmpl" >&2
    return 1
  fi
  # A fenced bridge (fenced_bridges, lib/common.sh) reaches no port of the host: its drop comes before
  # every accept but the replies to the host's own connections. What it forwards is fenced here too,
  # as in DOCKER-USER: Docker rewrites FORWARD and DOCKER-USER when it starts, and for a few seconds
  # its own chain comes first, while it never touches this table, whose drop holds whatever Docker's
  # chains (priority 0) say. Over IPv6 nothing (Docker gives the network no IPv6), out through
  # <ext_if> only (no VPN, WireGuard or private network), no published port through a host address
  # (a DNAT'd connection), no link-local address but DNS (port 53: some clouds answer DNS on one).
  names="$(fenced_bridges)" || return 1
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if [ -z "$ext_if" ]; then
      echo "firewall: no external interface to fence the bridge $name against" >&2
      return 1
    fi
    if [ "$name" = "$ext_if" ]; then
      echo "firewall: the fenced bridge $name is the external interface, see $(fenced_bridges_file)" >&2
      return 1
    fi
    fenced+="    iifname \"$name\" drop"$'\n'
    forward+="    iifname \"$name\" meta nfproto ipv6 drop"$'\n'
    forward+="    iifname \"$name\" oifname != \"$ext_if\" drop"$'\n'
    forward+="    iifname \"$name\" ct status dnat drop"$'\n'
    forward+="    iifname \"$name\" ip daddr 169.254.0.0/16 meta l4proto != { tcp, udp } drop"$'\n'
    forward+="    iifname \"$name\" ip daddr 169.254.0.0/16 th dport != 53 drop"$'\n'
  done <<<"$names"
  # A sealed bridge (sealed_bridges) reaches no port of the host either, and its members reach each
  # other only: nothing leaves it for another interface and nothing comes in from one (traffic
  # between two of its members, bridged, is seen here with the bridge as both interfaces when the
  # kernel passes bridged traffic to the firewall, and not at all otherwise).
  sealed="$(sealed_bridges_checked "$ext_if" "$names")" || return 1
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    fenced+="    iifname \"$name\" drop"$'\n'
    forward+="    iifname \"$name\" meta nfproto ipv6 drop"$'\n'
    forward+="    iifname \"$name\" oifname != \"$name\" drop"$'\n'
    forward+="    oifname \"$name\" iifname != \"$name\" drop"$'\n'
  done <<<"$sealed"
  fenced="${fenced%$'\n'}"
  if [ -n "$forward" ]; then
    forward="  chain forward {"$'\n'"    type filter hook forward priority -10; policy accept;"$'\n'"$forward  }"
  fi
  if [ -e "$(host_app_file)" ]; then
    host_app_read || return 1
    host_rule="    iifname \"$HOST_APP_BRIDGE\" ip saddr $HOST_APP_SUBNET tcp dport $HOST_APP_PORT accept"
  fi
  while IFS= read -r entry; do
    rules+="    ${entry#*/} dport ${entry%/*} accept"$'\n'
  done < <(fw_open_ports "$1")
  rules="${rules%$'\n'}"
  # 22, 80 and 443 are on the template's fixed line; sshd may listen on other ports too.
  while IFS= read -r port; do
    case "$port" in 22 | 80 | 443) ;; *) ssh_rules+="    tcp dport $port accept"$'\n' ;; esac
  done < <(fw_ssh_ports)
  ssh_rules="${ssh_rules%$'\n'}"
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$line" = "@SSH_PORT_RULES@" ]; then
      if [ -n "$ssh_rules" ]; then
        printf '%s\n' "$ssh_rules"
      fi
    elif [ "$line" = "@OPEN_PORT_RULES@" ]; then
      if [ -n "$rules" ]; then
        printf '%s\n' "$rules"
      fi
    elif [ "$line" = "@FENCED_RULES@" ]; then
      if [ -n "$fenced" ]; then
        printf '%s\n' "$fenced"
      fi
    elif [ "$line" = "@FENCED_FORWARD_CHAIN@" ]; then
      if [ -n "$forward" ]; then
        printf '%s\n' "$forward"
      fi
    elif [ "$line" = "@HOST_APP_RULES@" ]; then
      if [ -n "$host_rule" ]; then
        printf '%s\n' "$host_rule"
      fi
    else
      printf '%s\n' "$line"
    fi
  done <"$tmpl"
}

# sealed_bridges_checked <ext_if> <fenced names>: the sealed bridges (sealed_bridges), each checked to
# be neither <ext_if> (sealing it would cut the server off) nor a fenced bridge too (the two sets of
# rules contradict each other). Fails with a message otherwise.
sealed_bridges_checked() {
  local name names
  names="$(sealed_bridges)" || return 1
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if [ -n "$1" ] && [ "$name" = "$1" ]; then
      echo "firewall: the sealed bridge $name is the external interface, see $(sealed_bridges_file)" >&2
      return 1
    fi
    if grep -qxF -- "$name" <<<"$2"; then
      echo "firewall: the bridge $name is both fenced and sealed, see $(fenced_bridges_file) and $(sealed_bridges_file)" >&2
      return 1
    fi
  done <<<"$names"
  printf '%s' "$names"
}

# fw_nft_whole <file>: the staged nft file holds our table and ends with the template's last line.
fw_nft_whole() {
  grep -qxF 'table inet vps_apps {' "$1" && [ "$(tail -n 1 "$1")" = "$VA_NFT_LAST_LINE" ]
}

# fw_docker_user_whole <file> <ext_if>: the staged DOCKER-USER file drops the outside interface and
# ends with COMMIT.
fw_docker_user_whole() {
  grep -qxF -- "-A DOCKER-USER -i $2 -j DROP" "$1" && [ "$(tail -n 1 "$1")" = COMMIT ]
}

# render_docker_user <ext_if> <open-ports-file> [4|6]: print an iptables-restore -n input, for
# iptables (4, the default) or ip6tables (6). Container ports reached from the outside interface are
# dropped unless they are 80, 443 or listed; the chain declaration flushes DOCKER-USER atomically.
# A fenced bridge (fenced_bridges) comes first: over IPv4 it reaches no link-local address but DNS
# (port 53: some clouds answer DNS on one), no published port through a host address (a DNAT'd
# connection) and no interface but <ext_if> (no VPN, WireGuard or private network); over IPv6
# nothing (Docker gives its network no IPv6). A fenced bridge named <ext_if> fails the render. A sealed
# bridge (sealed_bridges) keeps its traffic to itself: nothing leaves it for another interface or
# comes in from one; over IPv6 nothing.
render_docker_user() {
  local ext_if="$1" family="${3:-4}" entry name names sealed
  local -a entries=(80/tcp 443/tcp)
  while IFS= read -r entry; do
    entries+=("$entry")
  done < <(fw_open_ports "$2")
  names="$(fenced_bridges)" || return 1
  sealed="$(sealed_bridges_checked "$ext_if" "$names")" || return 1
  printf '*filter\n:DOCKER-USER - [0:0]\n'
  printf -- '-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN\n'
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if [ "$family" = 6 ]; then
      printf -- '-A DOCKER-USER -i %s -j DROP\n-A DOCKER-USER -o %s -j DROP\n' "$name" "$name"
    else
      printf -- '-A DOCKER-USER -i %s ! -o %s -j DROP\n-A DOCKER-USER -o %s ! -i %s -j DROP\n' "$name" "$name" "$name" "$name"
    fi
  done <<<"$sealed"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    # Fencing the external interface itself would cut the server off from everything it forwards.
    if [ "$name" = "$ext_if" ]; then
      echo "firewall: the fenced bridge $name is the external interface, see $(fenced_bridges_file)" >&2
      return 1
    fi
    if [ "$family" = 6 ]; then
      printf -- '-A DOCKER-USER -i %s -j DROP\n' "$name"
      continue
    fi
    printf -- '-A DOCKER-USER -i %s -d 169.254.0.0/16 -p udp --dport 53 -j RETURN\n' "$name"
    printf -- '-A DOCKER-USER -i %s -d 169.254.0.0/16 -p tcp --dport 53 -j RETURN\n' "$name"
    printf -- '-A DOCKER-USER -i %s -d 169.254.0.0/16 -j DROP\n' "$name"
    printf -- '-A DOCKER-USER -i %s -m conntrack --ctstate DNAT -j DROP\n' "$name"
    # Out through the external interface only: no VPN, WireGuard or private-network peer.
    printf -- '-A DOCKER-USER -i %s ! -o %s -j DROP\n' "$name" "$ext_if"
  done <<<"$names"
  for entry in "${entries[@]}"; do
    printf -- '-A DOCKER-USER -i %s -p %s -m conntrack --ctorigdstport %s -j RETURN\n' \
      "$ext_if" "${entry#*/}" "${entry%/*}"
  done
  printf -- '-A DOCKER-USER -i %s -j DROP\n' "$ext_if"
  printf -- '-A DOCKER-USER -j RETURN\nCOMMIT\n'
}

# fw_default_if <4|6>: the interface that carries the default route, empty when none.
fw_default_if() {
  local flag=-4
  if [ "$1" = 6 ]; then
    flag=-6
  fi
  ip "$flag" route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}'
}

# fw_lock: take the firewall lock for the rest of this process (rc port and firewall_apply
# must not interleave). Re-entrant within one process.
fw_lock() {
  if [ -n "${FW_LOCKED:-}" ]; then
    return 0
  fi
  local lock
  lock="$(p /etc/vps-apps/.firewall.lock)"
  mkdir -p "$(dirname "$lock")"
  exec 9>"$lock"
  flock 9
  FW_LOCKED=1
}

# fw_reload_boot_files <dir>: best effort, put the kernel back on the boot files after a
# failed load.
fw_reload_boot_files() {
  local dir="$1"
  if [ -f "$dir/vps-apps.nft" ]; then
    nft -f "$dir/vps-apps.nft" || true
  fi
  if [ -f "$dir/docker-user.v4" ]; then
    iptables-restore -n "$dir/docker-user.v4" || true
  fi
  if [ -f "$dir/docker-user.v6" ] && fw_v6; then
    ip6tables-restore -n "$dir/docker-user.v6" || true
  fi
}

# fw_apply_staged <dir> <stage-dir> <ports-file>: render into the stage dir, validate every
# layer, load, and only then move the files into place. Any failure leaves the boot files
# and open-ports exactly as they were. Callers run it inside a condition, where errexit is off,
# so every step that matters checks its own result: an empty or cut render (a full disk) must
# never replace the boot files.
fw_apply_staged() {
  local dir="$1" stage="$2" ports="$3" if4 if6 v6=no
  fw_open_ports "$ports" >/dev/null || return 1
  if4="$(fw_default_if 4)"
  if6="$(fw_default_if 6)"
  if [ -z "$if4" ]; then
    echo "firewall: no IPv4 default route, cannot pick the external interface" >&2
    return 1
  fi
  # No IPv6 default route: the IPv4 interface still names the external side.
  if [ -z "$if6" ]; then
    if6="$if4"
  fi
  render_nft "$ports" "$if4" >"$stage/vps-apps.nft" || return 1
  render_docker_user "$if4" "$ports" >"$stage/docker-user.v4" || return 1
  if fw_v6; then
    v6=yes
    render_docker_user "$if6" "$ports" 6 >"$stage/docker-user.v6" || return 1
  fi
  if ! fw_nft_whole "$stage/vps-apps.nft" || ! fw_docker_user_whole "$stage/docker-user.v4" "$if4" ||
    { [ "$v6" = yes ] && ! fw_docker_user_whole "$stage/docker-user.v6" "$if6"; }; then
    echo "firewall: the rendered rules are incomplete (is the disk full?), nothing changed" >&2
    return 1
  fi

  if ! nft -c -f "$stage/vps-apps.nft"; then
    echo "firewall: nft rejected the rules, nothing changed" >&2
    return 1
  fi
  if ! iptables-restore -t -n "$stage/docker-user.v4"; then
    echo "firewall: iptables rejected the rules, nothing changed" >&2
    return 1
  fi
  if [ "$v6" = yes ] && ! ip6tables-restore -t -n "$stage/docker-user.v6"; then
    echo "firewall: ip6tables rejected the rules, nothing changed" >&2
    return 1
  fi

  if ! nft -f "$stage/vps-apps.nft" ||
    ! iptables-restore -n "$stage/docker-user.v4" ||
    { [ "$v6" = yes ] && ! ip6tables-restore -n "$stage/docker-user.v6"; }; then
    echo "firewall: loading the rules failed, reloaded the previous rules, files unchanged" >&2
    fw_reload_boot_files "$dir"
    return 1
  fi

  mv "$stage/vps-apps.nft" "$dir/vps-apps.nft"
  mv "$stage/docker-user.v4" "$dir/docker-user.v4"
  if [ "$v6" = yes ]; then
    mv "$stage/docker-user.v6" "$dir/docker-user.v6"
  else
    rm -f "$dir/docker-user.v6"
  fi
  chmod 0644 "$dir"/vps-apps.nft "$dir"/docker-user.v[46] 2>/dev/null || true
  if [ "$ports" != "$dir/open-ports" ]; then
    chmod 0644 "$ports"
    mv "$ports" "$dir/open-ports"
  fi

  # Docker adds the FORWARD jump itself; say so when it is missing, never fail on it.
  if fw_have iptables && ! iptables -C FORWARD -j DOCKER-USER 2>/dev/null; then
    log "warning: iptables FORWARD has no jump to DOCKER-USER, container ports are not filtered yet"
  fi
  if [ "$v6" = yes ] && fw_have ip6tables && ! ip6tables -C FORWARD -j DOCKER-USER 2>/dev/null; then
    log "warning: ip6tables FORWARD has no jump to DOCKER-USER, container ports are not filtered yet"
  fi
  return 0
}

# firewall_apply [candidate-ports-file]: apply open-ports (or the candidate, which replaces
# open-ports only when everything loaded).
# shellcheck disable=SC2119,SC2120 # the optional candidate argument is passed by bin/rc.d/port.sh
firewall_apply() {
  fw_lock
  local dir stage rc=0
  dir="$(p /etc/vps-apps)"
  mkdir -p "$dir"
  if [ ! -e "$dir/open-ports" ]; then
    : >"$dir/open-ports"
    chmod 0644 "$dir/open-ports"
  fi
  if ! stage="$(mktemp -d "$dir/.apply.XXXXXX")"; then
    echo "firewall: cannot create a stage directory in $dir, nothing changed" >&2
    return 1
  fi
  fw_apply_staged "$dir" "$stage" "${1:-$dir/open-ports}" || rc=$?
  rm -rf "$stage"
  return "$rc"
}

base_firewall() {
  local unit_dir bin_dir unit
  unit_dir="$(p /etc/systemd/system)"
  bin_dir="$(p /usr/local/bin)"
  mkdir -p "$unit_dir" "$bin_dir"
  for unit in vps-apps-nft vps-apps-docker-user-early vps-apps-docker-user; do
    install -m 0644 "$VA_BASE_DIR/files/$unit.service" "$unit_dir/$unit.service"
  done
  ln -sfn /opt/vps-apps/current/bin/rc "$bin_dir/rc"
  firewall_apply
  systemctl daemon-reload
  systemctl enable vps-apps-nft.service vps-apps-docker-user-early.service vps-apps-docker-user.service
}
