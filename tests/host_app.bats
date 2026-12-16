#!/usr/bin/env bats
load test_helper

# The host app's plumbing (lib/host-app.sh): an app that runs on the server itself, not in a
# container (nodejs), reached by the proxy on the web network's gateway, with one firewall rule that
# lets only that network in on its port. The rule is rendered by base/50-firewall.sh and the site
# block by base/60-proxy.sh, from /etc/vps-apps/host-app.

setup() {
  # shellcheck source=../lib/common.sh
  . "$BATS_TEST_DIRNAME/../lib/common.sh"
  # shellcheck source=../lib/steps.sh
  . "$BATS_TEST_DIRNAME/../lib/steps.sh"
  # shellcheck source=../base/50-firewall.sh
  . "$BATS_TEST_DIRNAME/../base/50-firewall.sh"
  # shellcheck source=../base/60-proxy.sh
  . "$BATS_TEST_DIRNAME/../base/60-proxy.sh"
  # shellcheck source=../lib/host-app.sh
  . "$BATS_TEST_DIRNAME/../lib/host-app.sh"
  LIB="$BATS_TEST_DIRNAME/../lib/host-app.sh"
  VA_HOST=node.example.com
  ETC="$(p /etc/vps-apps)"
  HOSTAPP="$ETC/host-app"
  CADDYFILE="$ETC/caddy/Caddyfile"
  FWLOG="$BATS_TEST_TMPDIR/fw.log"
  mkdir -p "$ETC" "$(p /var/lib/vps-apps)"
  : >"$ETC/open-ports"
  # The web network as docker network inspect answers it, unless a test writes another.
  web_net 0123456789abcdef0123456789abcdef 172.18.0.0/16 172.18.0.1
}

# web_net <id> <subnet> <gateway> [bridge option]: what docker network inspect web answers from now
# on, as the JSON of the whole network (an IPv6 subnet listed second, which must be ignored).
web_net() {
  jq -n --arg id "$1" --arg s "$2" --arg g "$3" --arg b "${4:-}" '{
    Name: "web", Id: $id, Driver: "bridge",
    Options: (if $b == "" then {} else {"com.docker.network.bridge.name": $b} end),
    IPAM: {Driver: "default", Config: [{Subnet: $s, Gateway: $g}, {Subnet: "fd00:1::/64", Gateway: "fd00:1::1"}]}
  }' >"$STUB_TMP/web.json"
}

# nft: the stub on PATH, plus a kernel that keeps the last file loaded: nft list chain answers its
# input chain (or fails, when nothing was loaded or a test flushed it).
nft() {
  if [ "$*" = "list chain inet vps_apps input" ]; then
    [ -f "$STUB_TMP/loaded.nft" ] || return 1
    sed -n '/chain input {/,/^  }/p' "$STUB_TMP/loaded.nft"
    return 0
  fi
  command nft "$@" || return
  if [ "$1" = -f ] && [[ " $* " != *" -c "* ]] && [[ "${!#}" == *vps-apps.nft ]]; then
    cp "${!#}" "$STUB_TMP/loaded.nft"
  fi
}

docker() {
  printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
  if [ "$1 $2 $3" = "network inspect web" ]; then
    [ ! -e "$STUB_TMP/no_web_network" ] || return 1
    cat "$STUB_TMP/web.json"
    return
  fi
  return 0
}

@test "host_app_web_net reads the web network's bridge, IPv4 subnet and gateway" {
  run host_app_web_net
  [ "$status" -eq 0 ]
  [ "$output" = "br-0123456789ab 172.18.0.0/16 172.18.0.1" ]
  web_net 0123456789abcdef 10.20.0.0/24 10.20.0.1 web0
  run host_app_web_net
  [ "$status" -eq 0 ]
  [ "$output" = "web0 10.20.0.0/24 10.20.0.1" ]
}

@test "host_app_web_net refuses a network it cannot read, or values that are not of their shape" {
  : >"$STUB_TMP/no_web_network"
  run host_app_web_net
  [ "$status" -ne 0 ]
  rm "$STUB_TMP/no_web_network"
  web_net 0123456789abcdef 'not-a-subnet' 172.18.0.1
  run host_app_web_net
  [ "$status" -ne 0 ]
  web_net 0123456789abcdef 172.18.0.0/16 ''
  run host_app_web_net
  [ "$status" -ne 0 ]
  web_net 0123456789abcdef 172.18.0.0/16 172.18.0.1 'br-x;y'
  run host_app_web_net
  [ "$status" -ne 0 ]
  web_net 0123456789abcdef 172.18.0.0/16 172.18.0.1 'a-name-longer-than-15'
  run host_app_web_net
  [ "$status" -ne 0 ]
}

@test "host_app_read takes a well-formed file and refuses any value out of shape" {
  printf 'PORT=3000\nBRIDGE=br-0123456789ab\nSUBNET=172.18.0.0/16\nGATEWAY=172.18.0.1\n' >"$HOSTAPP"
  host_app_read
  [ "$HOST_APP_PORT" = 3000 ] && [ "$HOST_APP_BRIDGE" = br-0123456789ab ]
  [ "$HOST_APP_SUBNET" = 172.18.0.0/16 ] && [ "$HOST_APP_GATEWAY" = 172.18.0.1 ]
  local bad
  for bad in 'PORT=0' 'PORT=65536' 'PORT=3000x' 'BRIDGE=br x' 'BRIDGE="br"' 'SUBNET=172.18.0.0' \
    'SUBNET=172.18.0.0/33' 'SUBNET=fd00::/64' 'GATEWAY=172.18.0.256' 'GATEWAY=$(id)'; do
    printf 'PORT=3000\nBRIDGE=br-0123456789ab\nSUBNET=172.18.0.0/16\nGATEWAY=172.18.0.1\n%s\n' "$bad" >"$HOSTAPP"
    run host_app_read
    [ "$status" -ne 0 ]
  done
  printf 'PORT=3000\nSUBNET=172.18.0.0/16\nGATEWAY=172.18.0.1\n' >"$HOSTAPP"
  run host_app_read
  [ "$status" -ne 0 ]
}

@test "host_app_sync records the port and the web network, applies the firewall, and leaves the site mode alone before app mode" {
  printf installing >"$(p /var/lib/vps-apps/site-mode)"
  host_app_sync 3000
  [ "$(cat "$HOSTAPP")" = "$(printf 'PORT=3000\nBRIDGE=br-0123456789ab\nSUBNET=172.18.0.0/16\nGATEWAY=172.18.0.1')" ]
  [ "$(stat -c %a "$HOSTAPP")" = 644 ]
  grep -qxF '    iifname "br-0123456789ab" ip saddr 172.18.0.0/16 tcp dport 3000 accept' "$ETC/vps-apps.nft"
  grep -q '^nft -f ' "$FWLOG"
  [ ! -e "$CADDYFILE" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = installing ]
}

@test "host_app_sync in app mode writes the proxy's site block to the gateway" {
  printf app >"$(p /var/lib/vps-apps/site-mode)"
  host_app_sync 3000
  grep -qxF 'node.example.com {' "$CADDYFILE"
  grep -qxF $'\treverse_proxy 172.18.0.1:3000' "$CADDYFILE"
}

@test "host_app_sync changes nothing and applies nothing when the network, the rule and the site are as recorded" {
  printf app >"$(p /var/lib/vps-apps/site-mode)"
  host_app_sync 3000
  cp "$HOSTAPP" "$BATS_TEST_TMPDIR/before"
  cp "$CADDYFILE" "$BATS_TEST_TMPDIR/caddy.before"
  : >"$FWLOG"
  host_app_sync
  cmp "$HOSTAPP" "$BATS_TEST_TMPDIR/before"
  cmp "$CADDYFILE" "$BATS_TEST_TMPDIR/caddy.before"
  [ ! -s "$FWLOG" ]
}

@test "host_app_sync puts back a proxy site that is gone or stale, with the record as it was" {
  printf app >"$(p /var/lib/vps-apps/site-mode)"
  host_app_sync 3000
  cp "$HOSTAPP" "$BATS_TEST_TMPDIR/before"
  rm "$CADDYFILE"
  host_app_sync
  grep -qxF $'\treverse_proxy 172.18.0.1:3000' "$CADDYFILE"
  # A site rendered for another gateway (an older record) is rendered again.
  sed -i 's/172.18.0.1:3000/172.17.0.1:3000/' "$CADDYFILE"
  host_app_sync
  grep -qxF $'\treverse_proxy 172.18.0.1:3000' "$CADDYFILE"
  cmp "$HOSTAPP" "$BATS_TEST_TMPDIR/before"
}

@test "host_app_sync renders the site again when its names line is stale: a domain not in it, or another server name" {
  printf app >"$(p /var/lib/vps-apps/site-mode)"
  host_app_sync 3000
  cp "$HOSTAPP" "$BATS_TEST_TMPDIR/before"
  # A domain recorded without the site rendered again (an interrupted rc domain add).
  printf 'app.example.com\n' >"$ETC/domains"
  host_app_sync
  grep -qxF 'node.example.com, app.example.com {' "$CADDYFILE"
  # The server renamed.
  VA_HOST=renamed.example.com
  host_app_sync
  grep -qxF 'renamed.example.com, app.example.com {' "$CADDYFILE"
  refute_grep -qF 'node.example.com' "$CADDYFILE"
  cmp "$HOSTAPP" "$BATS_TEST_TMPDIR/before"
  # As rendered now, nothing is written again.
  cp "$CADDYFILE" "$BATS_TEST_TMPDIR/caddy.before"
  : >"$FWLOG"
  host_app_sync
  cmp "$CADDYFILE" "$BATS_TEST_TMPDIR/caddy.before"
  [ ! -s "$FWLOG" ]
}

@test "host_app_sync reads the site mode once it holds the firewall lock, not before" {
  printf installing >"$(p /var/lib/vps-apps/site-mode)"
  # The site mode turns to app while the sync waits for the lock (app_expose holds it meanwhile).
  flock() {
    printf app >"$(p /var/lib/vps-apps/site-mode)"
    command flock "$@"
  }
  host_app_sync 3000
  grep -qxF 'node.example.com {' "$CADDYFILE"
  grep -qxF $'\treverse_proxy 172.18.0.1:3000' "$CADDYFILE"
}

@test "host_app_sync loads the rule again when the kernel lost it or the boot file lacks it" {
  host_app_sync 3000
  # The ruleset flushed (nft flush ruleset, another tool's reload): the rule is loaded again.
  rm "$STUB_TMP/loaded.nft"
  : >"$FWLOG"
  host_app_sync
  grep -q '^nft -f ' "$FWLOG"
  grep -qF 'iifname "br-0123456789ab" ip saddr 172.18.0.0/16 tcp dport 3000 accept' "$STUB_TMP/loaded.nft"
  # The boot file written without it: written and loaded again.
  sed -i '/dport 3000/d' "$ETC/vps-apps.nft"
  : >"$FWLOG"
  host_app_sync
  grep -q '^nft -f ' "$FWLOG"
  grep -qxF '    iifname "br-0123456789ab" ip saddr 172.18.0.0/16 tcp dport 3000 accept' "$ETC/vps-apps.nft"
}

@test "host_app_sync puts the earlier record and rule back when the proxy's site cannot be written" {
  printf app >"$(p /var/lib/vps-apps/site-mode)"
  host_app_sync 3000
  cp "$HOSTAPP" "$BATS_TEST_TMPDIR/before"
  web_net fedcba9876543210fedcba9876543210 172.30.0.0/16 172.30.0.1
  set_site_mode() { return 1; }
  run host_app_sync
  [ "$status" -ne 0 ]
  cmp "$HOSTAPP" "$BATS_TEST_TMPDIR/before"
  grep -qxF '    iifname "br-0123456789ab" ip saddr 172.18.0.0/16 tcp dport 3000 accept' "$ETC/vps-apps.nft"
  refute_grep -qF '172.30.0.0/16' "$ETC/vps-apps.nft"
  grep -qF '172.18.0.0/16 tcp dport 3000' "$STUB_TMP/loaded.nft"
  # On a first sync there was no record: none is left.
  rm -f "$HOSTAPP" "$ETC/vps-apps.nft" "$STUB_TMP/loaded.nft"
  run host_app_sync 3000
  [ "$status" -ne 0 ]
  [ ! -e "$HOSTAPP" ]
}

@test "host_app_sync and host_app_remove let the firewall lock go when they end" {
  host_app_sync 3000
  [ -z "${FW_LOCKED:-}" ]
  [ ! -e "/proc/$BASHPID/fd/9" ]
  host_app_remove
  [ -z "${FW_LOCKED:-}" ]
  [ ! -e "/proc/$BASHPID/fd/9" ]
}

@test "host_app_sync follows a new web subnet: the rule and the upstream move with it, the port stays" {
  printf app >"$(p /var/lib/vps-apps/site-mode)"
  host_app_sync 3000
  web_net fedcba9876543210fedcba9876543210 172.30.0.0/16 172.30.0.1
  host_app_sync
  grep -qxF 'SUBNET=172.30.0.0/16' "$HOSTAPP"
  grep -qxF 'PORT=3000' "$HOSTAPP"
  grep -qxF '    iifname "br-fedcba987654" ip saddr 172.30.0.0/16 tcp dport 3000 accept' "$ETC/vps-apps.nft"
  refute_grep -qF '172.18.0.0/16' "$ETC/vps-apps.nft"
  grep -qxF $'\treverse_proxy 172.30.0.1:3000' "$CADDYFILE"
}

@test "host_app_sync puts the earlier file back when the firewall refuses the new rules" {
  host_app_sync 3000
  cp "$HOSTAPP" "$BATS_TEST_TMPDIR/before"
  cp "$ETC/vps-apps.nft" "$BATS_TEST_TMPDIR/nft.before"
  web_net fedcba9876543210fedcba9876543210 172.30.0.0/16 172.30.0.1
  : >"$STUB_TMP/fail_nft_check"
  run host_app_sync
  [ "$status" -ne 0 ]
  cmp "$HOSTAPP" "$BATS_TEST_TMPDIR/before"
  cmp "$ETC/vps-apps.nft" "$BATS_TEST_TMPDIR/nft.before"
}

@test "a first host_app_sync that the firewall refuses leaves no host-app file" {
  : >"$STUB_TMP/fail_nft_check"
  run host_app_sync 3000
  [ "$status" -ne 0 ]
  [ ! -e "$HOSTAPP" ]
}

@test "host_app_sync without a port and without a host app does nothing" {
  run host_app_sync
  [ "$status" -eq 0 ]
  [ ! -e "$HOSTAPP" ]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "host_app_sync fails and changes nothing when the web network cannot be read" {
  : >"$STUB_TMP/no_web_network"
  run host_app_sync 3000
  [ "$status" -ne 0 ]
  [ ! -e "$HOSTAPP" ]
  [ ! -e "$FWLOG" ]
}

@test "host_app_remove takes the rule out of the firewall" {
  host_app_sync 3000
  host_app_remove
  [ ! -e "$HOSTAPP" ]
  refute_grep -q 'dport 3000' "$ETC/vps-apps.nft"
}

@test "lib/host-app.sh run as a program syncs from the recorded file and the app.env" {
  printf 'APP=nodejs\nMODE=\nVA_HOST=node.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  printf app >"$(p /var/lib/vps-apps/site-mode)"
  # No host app yet: nothing to do, docker is not even asked.
  run bash "$LIB" sync
  [ "$status" -eq 0 ]
  [ ! -e "$HOSTAPP" ]
  host_app_sync 3000
  # host_app_sync let the firewall lock go: the program, its own process, does not wait for it.
  # The program has no docker function: the stub on PATH answers, so the network is written there.
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s/docker.log"\ncat "%s/web2.json"\n' "$STUB_TMP" "$STUB_TMP" \
    >"$BATS_TEST_TMPDIR/bin/docker"
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
  jq -n '{Id: "abcdefabcdef0000", Options: {}, IPAM: {Config: [{Subnet: "172.31.0.0/16", Gateway: "172.31.0.1"}]}}' \
    >"$STUB_TMP/web2.json"
  run env PATH="$BATS_TEST_TMPDIR/bin:$PATH" timeout 60 bash "$LIB" sync
  [ "$status" -eq 0 ]
  grep -qxF 'SUBNET=172.31.0.0/16' "$HOSTAPP"
  grep -qxF 'node.example.com {' "$CADDYFILE"
  grep -qxF $'\treverse_proxy 172.31.0.1:3000' "$CADDYFILE"
  run bash "$LIB" bogus
  [ "$status" -eq 2 ]
}

@test "lib/host-app.sh run as a program refuses a server name that is not a host name, and changes nothing" {
  printf app >"$(p /var/lib/vps-apps/site-mode)"
  host_app_sync 3000
  cp "$HOSTAPP" "$BATS_TEST_TMPDIR/before"
  cp "$CADDYFILE" "$BATS_TEST_TMPDIR/caddy.before"
  local bad
  for bad in 'bad host.example.com' 'x.example.com {' 'x.example.com,evil.example.org'; do
    printf 'APP=nodejs\nMODE=\nVA_HOST=%s\nVA_IP=203.0.113.7\n' "$bad" >"$ETC/app.env"
    run timeout 60 bash "$LIB" sync
    [ "$status" -ne 0 ] || { echo "took: $bad"; return 1; }
    cmp "$HOSTAPP" "$BATS_TEST_TMPDIR/before"
    cmp "$CADDYFILE" "$BATS_TEST_TMPDIR/caddy.before"
  done
}

@test "the sync unit runs after every start of Docker, and its timer every five minutes" {
  host_app_install_units
  local svc timer
  svc="$(p /etc/systemd/system/vps-apps-host-app.service)"
  timer="$(p /etc/systemd/system/vps-apps-host-app.timer)"
  grep -qxF 'After=docker.service' "$svc"
  grep -qxF 'WantedBy=docker.service' "$svc"
  grep -qxF 'Type=oneshot' "$svc"
  grep -qxF 'ExecStart=/bin/bash /opt/vps-apps/current/lib/host-app.sh sync' "$svc"
  refute_grep -q 'RemainAfterExit' "$svc"
  grep -qxF 'OnUnitActiveSec=5min' "$timer"
  grep -qxF 'Unit=vps-apps-host-app.service' "$timer"
  grep -qxF 'WantedBy=timers.target' "$timer"
  [ "$(stat -c %a "$svc")" = 644 ] && [ "$(stat -c %a "$timer")" = 644 ]
  grep -qxF 'daemon-reload' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable vps-apps-host-app.service' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-host-app.timer' "$STUB_TMP/systemctl.log"
}

# nft_chain <text>: what nft list chain inet vps_apps input prints from now on.
nft_chain() {
  printf '%s\n' "$1" >"$STUB_TMP/nft_chain"
  nft() {
    if [ "$*" = "list chain inet vps_apps input" ]; then cat "$STUB_TMP/nft_chain"; else command nft "$@"; fi
  }
}

HEAD='table inet vps_apps {
	chain input {
		type filter hook input priority filter; policy drop;
		iif "lo" accept
		tcp dport { 22, 80, 443 } accept'

@test "host_app_closed_outside passes only when the loaded rules let the port in from the web network alone" {
  host_app_sync 3000
  nft_chain "$HEAD
		iifname \"br-0123456789ab\" ip saddr 172.18.0.0/16 tcp dport 3000 accept
	}
}"
  host_app_closed_outside
  # A rule that opens the port to everyone, alone or in a set, is refused.
  nft_chain "$HEAD
		iifname \"br-0123456789ab\" ip saddr 172.18.0.0/16 tcp dport 3000 accept
		tcp dport 3000 accept
	}
}"
  run host_app_closed_outside
  [ "$status" -ne 0 ]
  nft_chain "$HEAD
		iifname \"br-0123456789ab\" ip saddr 172.18.0.0/16 tcp dport 3000 accept
		tcp dport { 3000, 5432 } accept
	}
}"
  run host_app_closed_outside
  [ "$status" -ne 0 ]
  # The rule for the web network is not loaded at all: the proxy could not reach the app.
  nft_chain "$HEAD
	}
}"
  run host_app_closed_outside
  [ "$status" -ne 0 ]
  # The policy is not drop.
  nft_chain "${HEAD/policy drop/policy accept}
		iifname \"br-0123456789ab\" ip saddr 172.18.0.0/16 tcp dport 3000 accept
	}
}"
  run host_app_closed_outside
  [ "$status" -ne 0 ]
}

@test "host_app_closed_outside refuses a port the customer opened to everyone with rc port open" {
  host_app_sync 3000
  nft_chain "$HEAD
		iifname \"br-0123456789ab\" ip saddr 172.18.0.0/16 tcp dport 3000 accept
	}
}"
  printf '3000/tcp\n' >"$ETC/open-ports"
  run host_app_closed_outside
  [ "$status" -ne 0 ]
}
