#!/usr/bin/env bats
load test_helper

setup() {
  # shellcheck source=../lib/common.sh
  . "$BATS_TEST_DIRNAME/../lib/common.sh"
  # shellcheck source=../base/50-firewall.sh
  . "$BATS_TEST_DIRNAME/../base/50-firewall.sh"
  RC="$BATS_TEST_DIRNAME/../bin/rc"
  DIR="$(p /etc/vps-apps)"
  PORTS="$DIR/open-ports"
  mkdir -p "$DIR"
  : >"$PORTS"
  FWLOG="$BATS_TEST_TMPDIR/fw.log"
  FILES="$BATS_TEST_DIRNAME/../base/files"
}

# line_of <file> <exact line>: the line number of the first line equal to the string.
line_of() { grep -nxF -- "$2" "$1" | head -n1 | cut -d: -f1; }

# boot_state: the three boot files plus open-ports, for before/after comparisons.
boot_state() { cat "$DIR/vps-apps.nft" "$DIR/docker-user.v4" "$DIR/docker-user.v6" "$PORTS" 2>&1; }

@test "the nft file replaces only its own table" {
  render_nft "$PORTS" >"$BATS_TEST_TMPDIR/f.nft"
  [ "$(sed -n '/^table/p;/^delete/p' "$BATS_TEST_TMPDIR/f.nft" | sed -n 1p)" = "table inet vps_apps {}" ]
  [ "$(sed -n '/^table/p;/^delete/p' "$BATS_TEST_TMPDIR/f.nft" | sed -n 2p)" = "delete table inet vps_apps" ]
  run grep -c 'flush ruleset' "$BATS_TEST_TMPDIR/f.nft"
  [ "$output" = 0 ]
}

@test "the input chain order" {
  printf '5432/tcp\n51820/udp\n' >"$PORTS"
  render_nft "$PORTS" >"$BATS_TEST_TMPDIR/f.nft"
  local f="$BATS_TEST_TMPDIR/f.nft" prev=0 n pat
  grep -qF 'type filter hook input priority 0; policy drop;' "$f"
  for pat in "iif lo accept" \
    "ct state established,related accept" \
    "ct state invalid drop" \
    "ip protocol icmp accept" \
    "icmpv6 type { echo-request, nd-router-solicit, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert, mld-listener-query, destination-unreachable, packet-too-big, time-exceeded, parameter-problem } accept" \
    "ip6 saddr fe80::/10 udp sport 547 udp dport 546 accept" \
    "tcp dport { 22, 80, 443 } accept" \
    "tcp dport 5432 accept" \
    "udp dport 51820 accept"; do
    n="$(line_of "$f" "    $pat")"
    [ -n "$n" ]
    [ "$n" -gt "$prev" ]
    prev="$n"
  done
}

@test "an empty open-ports file adds no rules and no template marker survives" {
  render_nft "$PORTS" >"$BATS_TEST_TMPDIR/f.nft"
  run grep -c '@' "$BATS_TEST_TMPDIR/f.nft"
  [ "$output" = 0 ]
  run grep -c 'dport' "$BATS_TEST_TMPDIR/f.nft"
  [ "$output" = 2 ]
}

@test "the DOCKER-USER input" {
  printf '5432/tcp\n51820/udp\n' >"$PORTS"
  render_docker_user eth0 "$PORTS" >"$BATS_TEST_TMPDIR/d.rules"
  local expected
  expected='*filter
:DOCKER-USER - [0:0]
-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
-A DOCKER-USER -i eth0 -p tcp -m conntrack --ctorigdstport 80 -j RETURN
-A DOCKER-USER -i eth0 -p tcp -m conntrack --ctorigdstport 443 -j RETURN
-A DOCKER-USER -i eth0 -p tcp -m conntrack --ctorigdstport 5432 -j RETURN
-A DOCKER-USER -i eth0 -p udp -m conntrack --ctorigdstport 51820 -j RETURN
-A DOCKER-USER -i eth0 -j DROP
-A DOCKER-USER -j RETURN
COMMIT'
  [ "$(cat "$BATS_TEST_TMPDIR/d.rules")" = "$expected" ]
}

@test "the open-ports validator: comments, blanks, leading zeros, range" {
  printf '# a comment\n\n  0080/tcp  # trailing\n05432\n  51820/udp\n' >"$PORTS"
  run fw_open_ports "$PORTS"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '80/tcp\n5432/tcp\n51820/udp')" ]
  printf '5432/tcp\n70000/tcp\n' >"$PORTS"
  run fw_open_ports "$PORTS"
  [ "$status" -ne 0 ]
  [[ "$output" == *"line 2"* ]]
  [[ "$output" == *"70000/tcp"* ]]
  printf '0/tcp\n' >"$PORTS"
  run fw_open_ports "$PORTS"
  [ "$status" -ne 0 ]
  printf '22/sctp\n' >"$PORTS"
  run fw_open_ports "$PORTS"
  [ "$status" -ne 0 ]
}

@test "a malformed open-ports file refuses the apply and keeps the old rules" {
  run firewall_apply
  [ "$status" -eq 0 ]
  local v4
  v4="$(cat "$DIR/docker-user.v4")"
  : >"$FWLOG"
  printf '5432/tcp\nbogus\n' >"$PORTS"
  run firewall_apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"line 2"* ]]
  run grep -c '^nft ' "$FWLOG"
  [ "$output" = 0 ]
  [ "$(cat "$DIR/docker-user.v4")" = "$v4" ]
}

@test "the nft unit orders itself like ufw and nftables, without a boot cycle" {
  local u="$FILES/vps-apps-nft.service"
  grep -qx 'DefaultDependencies=no' "$u"
  grep -qx 'Before=network-pre.target shutdown.target' "$u"
  grep -qx 'Conflicts=shutdown.target' "$u"
  grep -qx 'After=local-fs.target' "$u"
  grep -qx 'Wants=network-pre.target' "$u"
  # Said outright too: the fence of a container network is in place before Docker starts one.
  grep -qx 'Before=docker.service' "$u"
  grep -qx 'WantedBy=sysinit.target' "$u"
  grep -qx 'ExecStart=/usr/sbin/nft -f /etc/vps-apps/vps-apps.nft' "$u"
  grep -qx 'RemainAfterExit=yes' "$u"
}

@test "the docker-user unit that runs after docker" {
  local u="$FILES/vps-apps-docker-user.service"
  grep -qx 'After=docker.service' "$u"
  grep -qx 'PartOf=docker.service' "$u"
  grep -qx 'WantedBy=docker.service' "$u"
  grep -qx 'RemainAfterExit=yes' "$u"
  grep -q '^ExecStart=/usr/sbin/iptables-restore -n ' "$u"
  grep -q '^ExecStart=.*ip6tables-restore -n ' "$u"
}

@test "the early docker-user unit closes the boot window before dockerd starts" {
  local u="$FILES/vps-apps-docker-user-early.service"
  grep -qx 'Before=docker.service' "$u"
  grep -qx 'WantedBy=docker.service' "$u"
  grep -qx 'RemainAfterExit=yes' "$u"
  grep -q '^ExecStart=/usr/sbin/iptables-restore -n /etc/vps-apps/docker-user.v4' "$u"
  grep -q '^ExecStart=.*ip6tables-restore -n ' "$u"
  run grep -c 'After=docker.service' "$u"
  [ "$output" = 0 ]
}

@test "base_firewall installs units and rc, applies both families and enables the units" {
  base_firewall
  [ -f "$(p /etc/systemd/system/vps-apps-nft.service)" ]
  [ -f "$(p /etc/systemd/system/vps-apps-docker-user.service)" ]
  [ -f "$(p /etc/systemd/system/vps-apps-docker-user-early.service)" ]
  [ "$(readlink "$(p /usr/local/bin/rc)")" = /opt/vps-apps/current/bin/rc ]
  [ -e "$PORTS" ]
  [ -f "$DIR/vps-apps.nft" ]
  grep -q '^nft -c -f ' "$FWLOG"
  grep -q '^nft -f ' "$FWLOG"
  grep -q '^iptables-restore -t -n ' "$FWLOG"
  grep -q '^iptables-restore -n ' "$FWLOG"
  grep -q '^ip6tables-restore -n ' "$FWLOG"
  grep -qxF -- '-A DOCKER-USER -i eth0 -j DROP' "$BATS_TEST_TMPDIR/ip6tables-restore.in"
  grep -qxF "enable vps-apps-nft.service vps-apps-docker-user-early.service vps-apps-docker-user.service" "$BATS_TEST_TMPDIR/systemctl.log"
}

@test "the IPv6 rules always apply, on the IPv4 interface when there is no IPv6 default route" {
  touch "$BATS_TEST_TMPDIR/ip6_none"
  base_firewall
  grep -q '^ip6tables-restore -n ' "$FWLOG"
  [ -f "$DIR/docker-user.v6" ]
  grep -qxF -- '-A DOCKER-USER -i eth0 -j DROP' "$DIR/docker-user.v6"
}

@test "the IPv6 part is skipped when ip6tables-restore is unavailable" {
  fw_have() { [ "$1" != ip6tables-restore ]; }
  base_firewall
  grep -q '^iptables-restore -n ' "$FWLOG"
  run grep -c '^ip6tables-restore ' "$FWLOG"
  [ "$output" = 0 ]
  [ ! -e "$DIR/docker-user.v6" ]
}

@test "the IPv6 part is skipped when ip6tables cannot list its table (ipv6.disable=1)" {
  base_firewall
  [ -f "$DIR/docker-user.v6" ]
  : >"$FWLOG"
  touch "$BATS_TEST_TMPDIR/fail_ip6tables_S"
  run firewall_apply
  [ "$status" -eq 0 ]
  grep -q '^iptables-restore -n ' "$FWLOG"
  run grep -c '^ip6tables-restore ' "$FWLOG"
  [ "$output" = 0 ]
  [ ! -e "$DIR/docker-user.v6" ]
  # The check waits for the xtables lock instead of failing on it, and the skip is logged.
  grep -qxF 'ip6tables -w -S' "$FWLOG"
  grep -q 'firewall: the IPv6 layer is skipped' "$(p /var/log/vps-apps-install.log)"
}

@test "fw_reload_boot_files skips the IPv6 file when ip6tables cannot list its table" {
  base_firewall
  [ -f "$DIR/docker-user.v6" ]
  touch "$BATS_TEST_TMPDIR/fail_ip6tables_S"
  : >"$FWLOG"
  fw_reload_boot_files "$DIR"
  grep -q '^iptables-restore -n ' "$FWLOG"
  run grep -c '^ip6tables-restore ' "$FWLOG"
  [ "$output" = 0 ]
  rm "$BATS_TEST_TMPDIR/fail_ip6tables_S"
  : >"$FWLOG"
  fw_reload_boot_files "$DIR"
  grep -q '^ip6tables-restore -n ' "$FWLOG"
}

@test "no IPv4 default route is a clear failure" {
  ip() { :; }
  run firewall_apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"no IPv4 default route"* ]]
}

@test "a rejected validation leaves boot files and open-ports untouched" {
  local tool before
  run firewall_apply
  [ "$status" -eq 0 ]
  "$RC" port open 5432
  before="$(boot_state)"
  for tool in nft iptables-restore ip6tables-restore; do
    touch "$BATS_TEST_TMPDIR/fail_${tool}_check"
    run "$RC" port open 6000
    [ "$status" -ne 0 ]
    [[ "$output" == *"nothing changed"* ]]
    [ "$(boot_state)" = "$before" ]
    rm -f "$BATS_TEST_TMPDIR/fail_${tool}_check"
  done
  run "$RC" port open 6000
  [ "$status" -eq 0 ]
}

@test "a failed load keeps the old boot files and open-ports" {
  local tool before
  run firewall_apply
  [ "$status" -eq 0 ]
  "$RC" port open 5432
  before="$(boot_state)"
  for tool in nft iptables-restore ip6tables-restore; do
    touch "$BATS_TEST_TMPDIR/fail_${tool}_load"
    run "$RC" port open 6000
    [ "$status" -ne 0 ]
    [ "$(boot_state)" = "$before" ]
    rm -f "$BATS_TEST_TMPDIR/fail_${tool}_load"
  done
}

# apply_once_and_open_5432: boot files in place and one opened port, for the guard tests below.
apply_once_and_open_5432() {
  run firewall_apply
  [ "$status" -eq 0 ]
  "$RC" port open 5432
}

@test "an empty nft render (empty template) leaves boot files and open-ports alone and rc port fails" {
  local copy="$BATS_TEST_TMPDIR/code" before
  apply_once_and_open_5432
  before="$(boot_state)"
  mkdir -p "$copy"
  cp -r "$BATS_TEST_DIRNAME/../bin" "$BATS_TEST_DIRNAME/../lib" "$BATS_TEST_DIRNAME/../base" "$copy/"
  : >"$copy/base/files/vps-apps.nft.tmpl"
  run "$copy/bin/rc" port open 6000
  [ "$status" -ne 0 ]
  [[ "$output" == *"nothing changed"* ]]
  [ "$(boot_state)" = "$before" ]
}

@test "render_nft fails when the template cannot be read" {
  VA_BASE_DIR="$BATS_TEST_TMPDIR/no-such-dir"
  run render_nft "$PORTS"
  [ "$status" -ne 0 ]
}

@test "an empty or cut DOCKER-USER render leaves boot files and open-ports alone" {
  local before
  apply_once_and_open_5432
  before="$(boot_state)"
  printf '5432/tcp\n6000/tcp\n' >"$BATS_TEST_TMPDIR/cand"
  render_docker_user() { :; }
  run firewall_apply "$BATS_TEST_TMPDIR/cand"
  [ "$status" -ne 0 ]
  [ "$(boot_state)" = "$before" ]
  # Everything but the COMMIT line, as a full disk would leave it.
  render_docker_user() { printf '*filter\n:DOCKER-USER - [0:0]\n-A DOCKER-USER -i %s -j DROP\n' "$1"; }
  run firewall_apply "$BATS_TEST_TMPDIR/cand"
  [ "$status" -ne 0 ]
  [ "$(boot_state)" = "$before" ]
  # A COMMIT without the DROP line is not whole either.
  render_docker_user() { printf '*filter\n:DOCKER-USER - [0:0]\n-A DOCKER-USER -j RETURN\nCOMMIT\n'; }
  run firewall_apply "$BATS_TEST_TMPDIR/cand"
  [ "$status" -ne 0 ]
  [ "$(boot_state)" = "$before" ]
}

@test "an nft render cut before its last line leaves boot files and open-ports alone" {
  local before
  apply_once_and_open_5432
  before="$(boot_state)"
  printf '5432/tcp\n6000/tcp\n' >"$BATS_TEST_TMPDIR/cand"
  eval "real_$(declare -f render_nft)"
  render_nft() { real_render_nft "$@" | head -n -1; }
  run firewall_apply "$BATS_TEST_TMPDIR/cand"
  [ "$status" -ne 0 ]
  [ "$(boot_state)" = "$before" ]
}

@test "a failed mktemp for the stage dir changes nothing and loads nothing" {
  local before
  apply_once_and_open_5432
  before="$(boot_state)"
  : >"$FWLOG"
  mktemp() { return 1; }
  run firewall_apply
  [ "$status" -ne 0 ]
  [ "$(boot_state)" = "$before" ]
  [ ! -s "$FWLOG" ]
}

@test "a missing DOCKER-USER jump in FORWARD logs a warning and does not fail" {
  touch "$BATS_TEST_TMPDIR/fail_iptables_C" "$BATS_TEST_TMPDIR/fail_ip6tables_C"
  run firewall_apply
  [ "$status" -eq 0 ]
  grep -qxF "iptables -C FORWARD -j DOCKER-USER" "$FWLOG"
  grep -qxF "ip6tables -C FORWARD -j DOCKER-USER" "$FWLOG"
  grep -q 'warning.*DOCKER-USER' "$(p /var/log/vps-apps-install.log)"
}

@test "the firewall apply is serialised with flock" {
  run "$RC" port open 5432
  [ "$status" -eq 0 ]
  [ -e "$DIR/.firewall.lock" ]
}

@test "rc with no arguments or an unknown subcommand prints usage and exits 2" {
  run "$RC"
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage: rc"* ]]
  [[ "$output" == *"rc update "*"refresh each image to its tag's newest digest and restart"* ]]
  run "$RC" nonsense
  [ "$status" -eq 2 ]
  run "$RC" ../x
  [ "$status" -eq 2 ]
}

@test "rc port usage paths exit 2 with usage" {
  run "$RC" port
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage: rc"* ]]
  run "$RC" port list extra
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage: rc"* ]]
  run "$RC" port open
  [ "$status" -eq 2 ]
  run "$RC" port open 1 2
  [ "$status" -eq 2 ]
  run "$RC" port close
  [ "$status" -eq 2 ]
  run "$RC" port frobnicate 80
  [ "$status" -eq 2 ]
}

@test "rc port validates" {
  local bad
  for bad in 0 abc 70000 5432/sctp ""; do
    run "$RC" port open "$bad"
    [ "$status" -eq 2 ]
  done
  [ ! -s "$PORTS" ]
  run "$RC" port open 5432
  [ "$status" -eq 0 ]
  [ "$(cat "$PORTS")" = "5432/tcp" ]
  run "$RC" port open 5432/tcp
  [ "$status" -eq 0 ]
  run "$RC" port open 51820/udp
  [ "$(cat "$PORTS")" = "$(printf '5432/tcp\n51820/udp')" ]
  run "$RC" port open 07000
  [ "$(tail -n1 "$PORTS")" = "7000/tcp" ]
}

@test "rc port open applies the change to nft and both DOCKER-USER families at once" {
  run "$RC" port open 5432
  [ "$status" -eq 0 ]
  grep -qxF "tcp dport 5432 accept" <(sed 's/^ *//' "$DIR/vps-apps.nft")
  grep -qxF "tcp dport 5432 accept" <(sed 's/^ *//' "$BATS_TEST_TMPDIR/nft.in")
  grep -qF -- '--ctorigdstport 5432 -j RETURN' "$BATS_TEST_TMPDIR/iptables-restore.in"
  grep -qF -- '--ctorigdstport 5432 -j RETURN' "$BATS_TEST_TMPDIR/ip6tables-restore.in"
}

@test "an already open port is not duplicated but is applied again" {
  "$RC" port open 5432
  : >"$FWLOG"
  run "$RC" port open 5432
  [ "$status" -eq 0 ]
  [ "$(grep -c '5432' "$PORTS")" = 1 ]
  grep -q '^nft -f ' "$FWLOG"
}

@test "rc port open of the always-open ports is a no-op with a message" {
  local port
  for port in 22 22/tcp 80 443/tcp; do
    : >"$FWLOG"
    run "$RC" port open "$port"
    [ "$status" -eq 0 ]
    [[ "$output" == *"always open"* ]]
    [ ! -s "$PORTS" ]
    [ ! -s "$FWLOG" ]
  done
}

@test "rc port close removes the entry and reloads" {
  "$RC" port open 5432
  "$RC" port open 51820/udp
  : >"$FWLOG"
  run "$RC" port close 5432
  [ "$status" -eq 0 ]
  [ "$(cat "$PORTS")" = "51820/udp" ]
  grep -q '^nft -f ' "$FWLOG"
  run grep -c 5432 "$DIR/vps-apps.nft"
  [ "$output" = 0 ]
  run "$RC" port close 5432
  [ "$status" -eq 0 ]
}

@test "rc port close 80/tcp and 443/tcp refuse" {
  local port
  for port in 80 443 80/tcp 443/tcp; do
    run "$RC" port close "$port"
    [ "$status" -eq 2 ]
    [[ "$output" == *"80 and 443 carry the proxy"* ]]
  done
}

@test "rc port close 22 says SSH stays open" {
  run "$RC" port close 22
  [ "$status" -eq 2 ]
  [[ "$output" == *"SSH stays open"* ]]
}

@test "the UDP twins of 80 and 443 and 22 are ordinary ports" {
  local port
  for port in 80/udp 443/udp 22/udp; do
    run "$RC" port open "$port"
    [ "$status" -eq 0 ]
    run "$RC" port close "$port"
    [ "$status" -eq 0 ]
    [[ "$output" == *"closed"* ]]
  done
  [ ! -s "$PORTS" ]
}

@test "rc port list shows the fixed ports and the opened ones" {
  "$RC" port open 5432
  run "$RC" port list
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '22/tcp\n80/tcp\n443/tcp\n5432/tcp')" ]
}

# ssh_on_2222: sshd -T reports port 2222 (Port 2222 in sshd_config) and nothing on 22.
ssh_on_2222() {
  printf 'port 2222\nlistenaddress [::]:2222\nlistenaddress 0.0.0.0:2222\n' >"$BATS_TEST_TMPDIR/sshd_T_set"
}

@test "the host accepts every port sshd listens on, and 22 always" {
  ssh_on_2222
  render_nft "$PORTS" >"$BATS_TEST_TMPDIR/f.nft"
  grep -qxF '    tcp dport { 22, 80, 443 } accept' "$BATS_TEST_TMPDIR/f.nft"
  grep -qxF '    tcp dport 2222 accept' "$BATS_TEST_TMPDIR/f.nft"
  run grep -c '@' "$BATS_TEST_TMPDIR/f.nft"
  [ "$output" = 0 ]
}

@test "a port given only on a ListenAddress is accepted too" {
  printf 'listenaddress 0.0.0.0:2200\n' >"$BATS_TEST_TMPDIR/sshd_T_set"
  run fw_ssh_ports
  [ "$output" = "$(printf '22\n2200')" ]
}

@test "when sshd -T fails only 22 is taken as the SSH port" {
  echo 255 >"$BATS_TEST_TMPDIR/sshd_T_rc"
  run fw_ssh_ports
  [ "$status" -eq 0 ]
  [ "$output" = 22 ]
  grep -q 'firewall: sshd -T failed, SSH is kept open on 22 only' "$(p /var/log/vps-apps-install.log)"
  render_nft "$PORTS" >"$BATS_TEST_TMPDIR/f.nft"
  run grep -c 'dport' "$BATS_TEST_TMPDIR/f.nft"
  [ "$output" = 2 ]
}

@test "rc port close refuses every SSH port, and rc port list shows it" {
  ssh_on_2222
  run "$RC" port close 2222
  [ "$status" -eq 2 ]
  [[ "$output" == *"2222/tcp carries SSH, SSH stays open"* ]]
  run "$RC" port close 22
  [ "$status" -eq 2 ]
  run "$RC" port list
  [ "$output" = "$(printf '22/tcp\n2222/tcp\n80/tcp\n443/tcp')" ]
}

# The boot files were rendered while sshd was on 22; then the customer moved sshd to 2222. A no-op
# "always open" here would leave only 22 in the loaded rules: SSH lockout at the next sshd restart.
@test "rc port open of a port sshd moved to records it and applies it; rc port close still refuses it" {
  run firewall_apply
  [ "$status" -eq 0 ]
  refute_grep -qF 'dport 2222' "$DIR/vps-apps.nft"
  ssh_on_2222
  : >"$FWLOG"
  run "$RC" port open 2222
  [ "$status" -eq 0 ]
  [[ "$output" == *"opened 2222/tcp"* ]]
  [ "$(cat "$PORTS")" = 2222/tcp ]
  grep -q '^nft -f ' "$FWLOG"
  grep -qxF '    tcp dport 2222 accept' "$DIR/vps-apps.nft"
  run "$RC" port close 2222
  [ "$status" -eq 2 ]
  [ "$(cat "$PORTS")" = 2222/tcp ]
  run "$RC" port list
  [ "$output" = "$(printf '22/tcp\n2222/tcp\n80/tcp\n443/tcp')" ]
}

@test "fw_ssh_ports makes the sshd privilege separation directory first, as base_ssh does" {
  [ ! -e "$(p /run/sshd)" ]
  run fw_ssh_ports
  [ "$status" -eq 0 ]
  [ -d "$(p /run/sshd)" ]
  [ "$(stat -c %a "$(p /run/sshd)")" = 755 ]
}

# host_app_at <port>: a host app (lib/host-app.sh) recorded on the web network 172.18.0.0/16.
host_app_at() {
  printf 'PORT=%s\nBRIDGE=br-0123456789ab\nSUBNET=172.18.0.0/16\nGATEWAY=172.18.0.1\n' "$1" >"$DIR/host-app"
}

@test "a host app's port is accepted only from the web network's bridge and subnet, never from outside" {
  host_app_at 3000
  render_nft "$PORTS" >"$BATS_TEST_TMPDIR/f.nft"
  local f="$BATS_TEST_TMPDIR/f.nft"
  grep -qxF '    iifname "br-0123456789ab" ip saddr 172.18.0.0/16 tcp dport 3000 accept' "$f"
  # The one line that names the port is that one: no rule opens it to every address, over IPv4 or
  # IPv6, and the policy stays drop.
  [ "$(grep -c '3000' "$f")" = 1 ]
  refute_grep -q 'ip6 saddr.*3000' "$f"
  grep -qF 'policy drop;' "$f"
  # It comes after the fixed ports, inside the input chain, before the template's last line.
  [ "$(line_of "$f" '    iifname "br-0123456789ab" ip saddr 172.18.0.0/16 tcp dport 3000 accept')" -gt \
    "$(line_of "$f" '    tcp dport { 22, 80, 443 } accept')" ]
  [ "$(tail -n 1 "$f")" = "$VA_NFT_LAST_LINE" ]
  # Without a host app there is no such rule.
  rm "$DIR/host-app"
  render_nft "$PORTS" >"$f"
  refute_grep -q 'iifname' "$f"
}

@test "a malformed host-app file refuses the apply and keeps the old rules" {
  firewall_apply
  cp "$DIR/vps-apps.nft" "$BATS_TEST_TMPDIR/nft.before"
  : >"$FWLOG"
  printf 'PORT=3000\nBRIDGE=br-0123456789ab\nSUBNET=0.0.0.0/0 tcp dport 22\nGATEWAY=172.18.0.1\n' >"$DIR/host-app"
  run firewall_apply
  [ "$status" -ne 0 ]
  run grep -c '^nft ' "$FWLOG"
  [ "$output" = 0 ]
  cmp "$DIR/vps-apps.nft" "$BATS_TEST_TMPDIR/nft.before"
}

@test "rc port open and close keep a host app's rule" {
  host_app_at 3000
  run "$RC" port open 5432
  [ "$status" -eq 0 ]
  grep -qxF '    iifname "br-0123456789ab" ip saddr 172.18.0.0/16 tcp dport 3000 accept' "$DIR/vps-apps.nft"
  run "$RC" port close 5432
  [ "$status" -eq 0 ]
  grep -qxF '    iifname "br-0123456789ab" ip saddr 172.18.0.0/16 tcp dport 3000 accept' "$DIR/vps-apps.nft"
  grep -qxF 'iifname "br-0123456789ab" ip saddr 172.18.0.0/16 tcp dport 3000 accept' <(sed 's/^ *//' "$BATS_TEST_TMPDIR/nft.in")
}

@test "rc port open refuses the host app's own port: the app is served over HTTPS, plain HTTP stays closed" {
  host_app_at 3000
  run firewall_apply
  [ "$status" -eq 0 ]
  cp "$PORTS" "$BATS_TEST_TMPDIR/ports.before"
  run "$RC" port open 3000
  [ "$status" -eq 2 ]
  [[ "$output" == *"3000 is the port of the app on this server"* ]]
  [[ "$output" == *"HTTPS"* ]]
  run "$RC" port open 3000/tcp
  [ "$status" -eq 2 ]
  cmp "$PORTS" "$BATS_TEST_TMPDIR/ports.before"
  refute_grep -q '^    tcp dport 3000 accept' "$DIR/vps-apps.nft"
  # Another port, or 3000 without a host app, opens as before.
  run "$RC" port open 5432
  [ "$status" -eq 0 ]
  rm "$DIR/host-app"
  run "$RC" port open 3000
  [ "$status" -eq 0 ]
}

# --- fenced container networks (/etc/vps-apps/fenced-bridges) --------------------------------------

@test "a fenced bridge reaches no port of the host: the input chain drops it before any port is accepted" {
  printf 'vps-hermes0\n' >"$DIR/fenced-bridges"
  printf '5432/tcp\n' >"$PORTS"
  render_nft "$PORTS" eth0 >"$BATS_TEST_TMPDIR/f.nft"
  local f="$BATS_TEST_TMPDIR/f.nft"
  grep -qxF '    iifname "vps-hermes0" drop' "$f"
  # After the established and invalid lines, before icmp, 22, 80, 443 and the opened ports.
  [ "$(line_of "$f" '    iifname "vps-hermes0" drop')" -gt "$(line_of "$f" '    ct state invalid drop')" ]
  [ "$(line_of "$f" '    iifname "vps-hermes0" drop')" -lt "$(line_of "$f" '    ip protocol icmp accept')" ]
  [ "$(line_of "$f" '    iifname "vps-hermes0" drop')" -lt "$(line_of "$f" '    tcp dport { 22, 80, 443 } accept')" ]
  [ "$(tail -n 1 "$f")" = "$VA_NFT_LAST_LINE" ]
  refute_grep -q '@' "$f"
  # Without the record there is no such rule.
  rm "$DIR/fenced-bridges"
  render_nft "$PORTS" >"$f"
  refute_grep -q 'iifname' "$f"
}

@test "a fenced bridge is fenced in our own nft table too, before Docker's chains: a restart of Docker opens nothing" {
  printf 'vps-hermes0\n' >"$DIR/fenced-bridges"
  render_nft "$PORTS" eth0 >"$BATS_TEST_TMPDIR/f.nft"
  local f="$BATS_TEST_TMPDIR/f.nft" expected
  # Docker rewrites FORWARD and DOCKER-USER when it starts, for a few seconds in the wrong order;
  # it never touches this table, and a drop here holds whatever its chains (priority 0) say.
  expected='  chain forward {
    type filter hook forward priority -10; policy accept;
    iifname "vps-hermes0" meta nfproto ipv6 drop
    iifname "vps-hermes0" oifname != "eth0" drop
    iifname "vps-hermes0" ct status dnat drop
    iifname "vps-hermes0" ip daddr 169.254.0.0/16 meta l4proto != { tcp, udp } drop
    iifname "vps-hermes0" ip daddr 169.254.0.0/16 th dport != 53 drop
  }'
  [ "$(sed -n '/^  chain forward {$/,/^  }$/p' "$f")" = "$expected" ]
  # After the input chain, inside the table, and the file still ends with the template's last line.
  [ "$(line_of "$f" '  chain forward {')" -gt "$(line_of "$f" '  chain input {')" ]
  [ "$(tail -n 1 "$f")" = "$VA_NFT_LAST_LINE" ]
  refute_grep -q '@' "$f"
  # Two bridges, two sets of rules.
  printf 'vps-hermes0\nother0\n' >"$DIR/fenced-bridges"
  render_nft "$PORTS" eth0 >"$f"
  grep -qxF '    iifname "other0" oifname != "eth0" drop' "$f"
  grep -qxF '    iifname "vps-hermes0" oifname != "eth0" drop' "$f"
  # A fenced bridge needs the external interface, and is never it.
  run render_nft "$PORTS"
  [ "$status" -ne 0 ]
  [[ "$output" == *"firewall: no external interface"* ]]
  run render_nft "$PORTS" other0
  [ "$status" -ne 0 ]
  [[ "$output" == *"firewall: the fenced bridge other0 is the external interface"* ]]
}

@test "without a fenced bridge the nft file has no forward chain and stays as it was" {
  printf '5432/tcp\n' >"$PORTS"
  render_nft "$PORTS" >"$BATS_TEST_TMPDIR/a.nft"
  render_nft "$PORTS" eth0 >"$BATS_TEST_TMPDIR/b.nft"
  cmp "$BATS_TEST_TMPDIR/a.nft" "$BATS_TEST_TMPDIR/b.nft"
  refute_grep -q 'chain forward' "$BATS_TEST_TMPDIR/a.nft"
  refute_grep -q '@' "$BATS_TEST_TMPDIR/a.nft"
}

@test "a fenced bridge reaches no link-local address but DNS, no published port, no interface but the external one, and nothing over IPv6" {
  printf 'vps-hermes0\n' >"$DIR/fenced-bridges"
  render_docker_user eth0 "$PORTS" >"$BATS_TEST_TMPDIR/d4"
  render_docker_user eth0 "$PORTS" 6 >"$BATS_TEST_TMPDIR/d6"
  local expected
  expected='*filter
:DOCKER-USER - [0:0]
-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
-A DOCKER-USER -i vps-hermes0 -d 169.254.0.0/16 -p udp --dport 53 -j RETURN
-A DOCKER-USER -i vps-hermes0 -d 169.254.0.0/16 -p tcp --dport 53 -j RETURN
-A DOCKER-USER -i vps-hermes0 -d 169.254.0.0/16 -j DROP
-A DOCKER-USER -i vps-hermes0 -m conntrack --ctstate DNAT -j DROP
-A DOCKER-USER -i vps-hermes0 ! -o eth0 -j DROP
-A DOCKER-USER -i eth0 -p tcp -m conntrack --ctorigdstport 80 -j RETURN
-A DOCKER-USER -i eth0 -p tcp -m conntrack --ctorigdstport 443 -j RETURN
-A DOCKER-USER -i eth0 -j DROP
-A DOCKER-USER -j RETURN
COMMIT'
  [ "$(cat "$BATS_TEST_TMPDIR/d4")" = "$expected" ]
  expected='*filter
:DOCKER-USER - [0:0]
-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
-A DOCKER-USER -i vps-hermes0 -j DROP
-A DOCKER-USER -i eth0 -p tcp -m conntrack --ctorigdstport 80 -j RETURN
-A DOCKER-USER -i eth0 -p tcp -m conntrack --ctorigdstport 443 -j RETURN
-A DOCKER-USER -i eth0 -j DROP
-A DOCKER-USER -j RETURN
COMMIT'
  [ "$(cat "$BATS_TEST_TMPDIR/d6")" = "$expected" ]
}

@test "firewall_apply loads the fence into nft and both DOCKER-USER families, and rc port keeps it" {
  printf 'vps-hermes0\n' >"$DIR/fenced-bridges"
  run firewall_apply
  [ "$status" -eq 0 ]
  grep -qxF '    iifname "vps-hermes0" drop' "$DIR/vps-apps.nft"
  grep -qxF '    iifname "vps-hermes0" oifname != "eth0" drop' "$DIR/vps-apps.nft"
  grep -qxF -- '-A DOCKER-USER -i vps-hermes0 -d 169.254.0.0/16 -j DROP' "$DIR/docker-user.v4"
  grep -qxF -- '-A DOCKER-USER -i vps-hermes0 -j DROP' "$DIR/docker-user.v6"
  run "$RC" port open 5432
  [ "$status" -eq 0 ]
  grep -qxF '    iifname "vps-hermes0" drop' "$DIR/vps-apps.nft"
  grep -qxF -- '-A DOCKER-USER -i vps-hermes0 -m conntrack --ctstate DNAT -j DROP' "$DIR/docker-user.v4"
  grep -qxF -- '-A DOCKER-USER -i vps-hermes0 -m conntrack --ctstate DNAT -j DROP' "$BATS_TEST_TMPDIR/iptables-restore.in"
}

@test "a malformed fenced-bridges record refuses the apply and keeps the old rules" {
  firewall_apply
  cp "$DIR/vps-apps.nft" "$BATS_TEST_TMPDIR/nft.before"
  local bad
  for bad in 'vps-hermes0 accept' '*' 'eth0; drop' 'a-name-longer-than-15' '-x'; do
    : >"$FWLOG"
    printf '%s\n' "$bad" >"$DIR/fenced-bridges"
    run firewall_apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"fenced-bridges"* ]]
    run grep -c '^nft ' "$FWLOG"
    [ "$output" = 0 ]
    cmp "$DIR/vps-apps.nft" "$BATS_TEST_TMPDIR/nft.before"
  done
}

@test "a fenced bridge named as the external interface refuses the apply: it would cut the server off" {
  firewall_apply
  cp "$DIR/vps-apps.nft" "$BATS_TEST_TMPDIR/nft.before"
  : >"$FWLOG"
  printf 'eth0\n' >"$DIR/fenced-bridges"
  run firewall_apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"firewall: the fenced bridge eth0 is the external interface"* ]]
  run grep -c '^nft ' "$FWLOG"
  [ "$output" = 0 ]
  cmp "$DIR/vps-apps.nft" "$BATS_TEST_TMPDIR/nft.before"
  run render_docker_user eth1 "$PORTS" 6
  [ "$status" -eq 0 ]
  printf 'eth1\n' >"$DIR/fenced-bridges"
  run render_docker_user eth1 "$PORTS" 6
  [ "$status" -ne 0 ]
}

@test "fence_bridge adds a bridge to the record once, keeping the others" {
  printf 'other0\n' >"$DIR/fenced-bridges"
  fence_bridge vps-hermes0
  fence_bridge vps-hermes0
  [ "$(cat "$DIR/fenced-bridges")" = $'other0\nvps-hermes0' ]
  [ "$(stat -c %a "$DIR/fenced-bridges")" = 644 ]
  run fence_bridge 'bad name'
  [ "$status" -ne 0 ]
}

# --- sealed container networks (/etc/vps-apps/sealed-bridges) --------------------------------------

@test "a sealed bridge reaches no port of the host, and nothing crosses it to or from another interface" {
  printf 'vps-hermes1\n' >"$DIR/sealed-bridges"
  printf '5432/tcp\n' >"$PORTS"
  render_nft "$PORTS" eth0 >"$BATS_TEST_TMPDIR/f.nft"
  local f="$BATS_TEST_TMPDIR/f.nft" expected
  # The host's own ports: dropped before any accept, as a fenced bridge's.
  grep -qxF '    iifname "vps-hermes1" drop' "$f"
  [ "$(line_of "$f" '    iifname "vps-hermes1" drop')" -gt "$(line_of "$f" '    ct state invalid drop')" ]
  [ "$(line_of "$f" '    iifname "vps-hermes1" drop')" -lt "$(line_of "$f" '    tcp dport { 22, 80, 443 } accept')" ]
  # Traffic between two of its own members (the proxy and the agent) stays on it; nothing leaves it
  # for another interface and nothing comes in from one, whatever Docker's chains say.
  expected='  chain forward {
    type filter hook forward priority -10; policy accept;
    iifname "vps-hermes1" meta nfproto ipv6 drop
    iifname "vps-hermes1" oifname != "vps-hermes1" drop
    oifname "vps-hermes1" iifname != "vps-hermes1" drop
  }'
  [ "$(sed -n '/^  chain forward {$/,/^  }$/p' "$f")" = "$expected" ]
  [ "$(tail -n 1 "$f")" = "$VA_NFT_LAST_LINE" ]
  refute_grep -q '@' "$f"
  # It needs no external interface: it never forwards to one.
  render_nft "$PORTS" >"$f"
  grep -qxF '    oifname "vps-hermes1" iifname != "vps-hermes1" drop' "$f"
}

@test "a fenced and a sealed bridge each get their own rules in the one forward chain" {
  printf 'vps-hermes0\n' >"$DIR/fenced-bridges"
  printf 'vps-hermes1\n' >"$DIR/sealed-bridges"
  render_nft "$PORTS" eth0 >"$BATS_TEST_TMPDIR/f.nft"
  local f="$BATS_TEST_TMPDIR/f.nft"
  [ "$(grep -c '^  chain forward {$' "$f")" = 1 ]
  grep -qxF '    iifname "vps-hermes0" drop' "$f"
  grep -qxF '    iifname "vps-hermes1" drop' "$f"
  grep -qxF '    iifname "vps-hermes0" oifname != "eth0" drop' "$f"
  grep -qxF '    iifname "vps-hermes1" oifname != "vps-hermes1" drop' "$f"
  # The fenced bridge's rule to the external interface never applies to the sealed one.
  refute_grep -q 'iifname "vps-hermes1" oifname != "eth0"' "$f"
}

@test "in DOCKER-USER a sealed bridge keeps its traffic to itself, and has nothing over IPv6" {
  printf 'vps-hermes1\n' >"$DIR/sealed-bridges"
  render_docker_user eth0 "$PORTS" >"$BATS_TEST_TMPDIR/d4"
  render_docker_user eth0 "$PORTS" 6 >"$BATS_TEST_TMPDIR/d6"
  local expected
  expected='*filter
:DOCKER-USER - [0:0]
-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
-A DOCKER-USER -i vps-hermes1 ! -o vps-hermes1 -j DROP
-A DOCKER-USER -o vps-hermes1 ! -i vps-hermes1 -j DROP
-A DOCKER-USER -i eth0 -p tcp -m conntrack --ctorigdstport 80 -j RETURN
-A DOCKER-USER -i eth0 -p tcp -m conntrack --ctorigdstport 443 -j RETURN
-A DOCKER-USER -i eth0 -j DROP
-A DOCKER-USER -j RETURN
COMMIT'
  [ "$(cat "$BATS_TEST_TMPDIR/d4")" = "$expected" ]
  expected='*filter
:DOCKER-USER - [0:0]
-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
-A DOCKER-USER -i vps-hermes1 -j DROP
-A DOCKER-USER -o vps-hermes1 -j DROP
-A DOCKER-USER -i eth0 -p tcp -m conntrack --ctorigdstport 80 -j RETURN
-A DOCKER-USER -i eth0 -p tcp -m conntrack --ctorigdstport 443 -j RETURN
-A DOCKER-USER -i eth0 -j DROP
-A DOCKER-USER -j RETURN
COMMIT'
  [ "$(cat "$BATS_TEST_TMPDIR/d6")" = "$expected" ]
}

@test "a sealed bridge that is the external interface, or fenced too, or malformed, refuses the apply" {
  firewall_apply
  cp "$DIR/vps-apps.nft" "$BATS_TEST_TMPDIR/nft.before"
  local bad
  for bad in eth0 'vps-hermes1 accept' '*'; do
    : >"$FWLOG"
    printf '%s\n' "$bad" >"$DIR/sealed-bridges"
    run firewall_apply
    [ "$status" -ne 0 ]
    [[ "$output" == *"sealed"* ]]
    run grep -c '^nft ' "$FWLOG"
    [ "$output" = 0 ]
    cmp "$DIR/vps-apps.nft" "$BATS_TEST_TMPDIR/nft.before"
  done
  printf 'vps-hermes1\n' >"$DIR/sealed-bridges"
  printf 'vps-hermes1\n' >"$DIR/fenced-bridges"
  run firewall_apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"firewall: the bridge vps-hermes1 is both fenced and sealed"* ]]
  run render_docker_user eth0 "$PORTS"
  [ "$status" -ne 0 ]
}

@test "firewall_apply loads a sealed bridge's rules into nft and both DOCKER-USER families" {
  printf 'vps-hermes1\n' >"$DIR/sealed-bridges"
  run firewall_apply
  [ "$status" -eq 0 ]
  grep -qxF '    iifname "vps-hermes1" drop' "$DIR/vps-apps.nft"
  grep -qxF '    oifname "vps-hermes1" iifname != "vps-hermes1" drop' "$DIR/vps-apps.nft"
  grep -qxF -- '-A DOCKER-USER -i vps-hermes1 ! -o vps-hermes1 -j DROP' "$DIR/docker-user.v4"
  grep -qxF -- '-A DOCKER-USER -o vps-hermes1 -j DROP' "$DIR/docker-user.v6"
}

@test "seal_bridge adds a bridge to the record once, keeping the others" {
  printf 'other1\n' >"$DIR/sealed-bridges"
  seal_bridge vps-hermes1
  seal_bridge vps-hermes1
  [ "$(cat "$DIR/sealed-bridges")" = $'other1\nvps-hermes1' ]
  [ "$(stat -c %a "$DIR/sealed-bridges")" = 644 ]
  run seal_bridge 'bad name'
  [ "$status" -ne 0 ]
}
