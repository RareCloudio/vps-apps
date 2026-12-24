#!/usr/bin/env bats
load test_helper

# The nodejs app: Node.js from NodeSource's signed apt repository, pinned to one major version, and
# PM2 at a pinned version, run for the unprivileged user node by PM2's systemd unit, with a starter
# app in /home/node/app. No container: the proxy reaches the app on the web network's gateway, and the
# firewall lets only that network in on port 3000 (lib/host-app.sh).

setup() {
  ROOT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  APP_DIR="$ROOT_DIR/apps/nodejs"
  # shellcheck source=../lib/common.sh
  . "$ROOT_DIR/lib/common.sh"
  # shellcheck source=../lib/steps.sh
  . "$ROOT_DIR/lib/steps.sh"
  # shellcheck source=../lib/apt.sh
  . "$ROOT_DIR/lib/apt.sh"
  # shellcheck source=../lib/images.sh
  . "$ROOT_DIR/lib/images.sh"
  # shellcheck source=../lib/compose.sh
  . "$ROOT_DIR/lib/compose.sh"
  # shellcheck source=../base/50-firewall.sh
  . "$ROOT_DIR/base/50-firewall.sh"
  # shellcheck source=../base/60-proxy.sh
  . "$ROOT_DIR/base/60-proxy.sh"
  # shellcheck source=../apps/nodejs/app.sh
  . "$APP_DIR/app.sh"
  VA_HOST=node.example.com
  VA_IP=203.0.113.7
  export VA_HOST VA_IP
  DATA="$(p /opt/vps-apps-data/nodejs)"
  HOME_DIR="$(p /home/node)"
  ETC="$(p /etc/vps-apps)"
  CALLS="$STUB_TMP/calls.log"
  mkdir -p "$ETC" "$(p /var/lib/vps-apps)" "$(p /root/.ssh)"
  : >"$ETC/open-ports"
  printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$(p /etc/os-release)"
  BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$BIN"
  stubs
  PATH="$BIN:$PATH"
  docker() {
    printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
    if [ "$1 $2 $3" = "network inspect web" ]; then
      jq -n '{Id: "0123456789abcdef", Options: {}, IPAM: {Config: [{Subnet: "172.18.0.0/16", Gateway: "172.18.0.1"}]}}'
    fi
  }
  # curl: the page, or with -w '%{http_code}' its code ($STUB_TMP/code, else 200); with curl_fail no
  # answer (code 000, as curl prints it, and exit 7).
  curl() {
    printf '%s\n' "$*" >>"$STUB_TMP/curl.log"
    if [ -e "$STUB_TMP/curl_fail" ]; then
      [[ "$*" != *'%{http_code}'* ]] || printf 000
      return 7
    fi
    if [[ "$*" == *'%{http_code}'* ]]; then
      printf '%s' "$(cat "$STUB_TMP/code" 2>/dev/null || echo 200)"
      return 0
    fi
    printf '%s' "$(cat "$STUB_TMP/page" 2>/dev/null || cat "$APP_DIR/starter/index.html")"
  }
}

# stubs: the system commands the app runs, as stand-ins in $BIN that log to calls.log.
#   getent passwd|shadow node   from $STUB_TMP/passwd_node and shadow_node (no user without them)
#   useradd                      makes the user: those files, and its home under the test root
#   id -nG node                  $STUB_TMP/groups_node, else "node"
#   sudo -n -l -U node           not allowed, unless $STUB_TMP/sudo_allowed exists
#   runuser                      logs its argv; a pm2 command exits with $STUB_TMP/pm2_rc, and
#                                its environment (env and all) is recorded in $STUB_TMP/pm2_env
#   npm root --global, npm install --global ... pm2@<v>   the global modules under the test root
#   node --version               $STUB_TMP/node_version, else v26.15.0
stubs() {
  local root="$VPS_APPS_ROOT"
  cat >"$BIN/getent" <<SH
#!/usr/bin/env bash
printf 'getent %s\n' "\$*" >>"$STUB_TMP/calls.log"
f="$STUB_TMP/\${1}_\${2}"
[ -f "\$f" ] && cat "\$f"
SH
  cat >"$BIN/useradd" <<SH
#!/usr/bin/env bash
printf 'useradd %s\n' "\$*" >>"$STUB_TMP/calls.log"
[ ! -e "$STUB_TMP/useradd_fail" ] || exit 1
printf 'node:x:998:998:Node.js apps:/home/node:/bin/bash\n' >"$STUB_TMP/passwd_node"
printf 'node:!:20000::::::\n' >"$STUB_TMP/shadow_node"
mkdir -p "$root/home/node"
SH
  cat >"$BIN/id" <<SH
#!/usr/bin/env bash
if [ "\$*" = "-nG node" ]; then cat "$STUB_TMP/groups_node" 2>/dev/null || echo node; exit 0; fi
exec /usr/bin/id "\$@"
SH
  cat >"$BIN/sudo" <<SH
#!/usr/bin/env bash
printf 'sudo %s\n' "\$*" >>"$STUB_TMP/calls.log"
printf 'LC_ALL=%s\n' "\${LC_ALL:-}" >>"$STUB_TMP/sudo_env.log"
if [ -e "$STUB_TMP/sudo_allowed" ]; then echo "User node may run the following commands on h:"; echo "    (ALL) ALL"; exit 0; fi
echo "User node is not allowed to run sudo on h."
SH
  cat >"$BIN/chown" <<SH
#!/usr/bin/env bash
printf 'chown %s\n' "\$*" >>"$STUB_TMP/calls.log"
SH
  cat >"$BIN/pgrep" <<SH
#!/usr/bin/env bash
printf 'pgrep %s\n' "\$*" >>"$STUB_TMP/calls.log"
[ -e "$STUB_TMP/pm2_stray" ]
SH
  cat >"$BIN/runuser" <<SH
#!/usr/bin/env bash
printf 'runuser %s\n' "\$*" >>"$STUB_TMP/calls.log"
case " \$* " in
  *" pm2 "*)
    printf '%s\n' "\$(readlink /proc/\$\$/fd/0)" >>"$STUB_TMP/pm2_stdin.log"
    # What follows -- runs with pm2 swapped for pm2env, which records the environment pm2 gets.
    a=() s=0
    for x in "\$@"; do
      if [ "\$s" = 0 ]; then [ "\$x" != -- ] || s=1; continue; fi
      if [ "\$s" = 1 ] && [ "\$x" = pm2 ]; then a+=("$STUB_TMP/pm2env"); s=2; else a+=("\$x"); fi
    done
    "\${a[@]}" </dev/null >/dev/null 2>&1 || true
    [ ! -f "$STUB_TMP/pm2_rc" ] || exit "\$(cat "$STUB_TMP/pm2_rc")"
    case " \$* " in *" pm2 kill "*) rm -f "$STUB_TMP/pm2_stray" ;; esac
    case " \$* " in *" pm2 list "* | *" pm2 ls "*) echo "app  online" ;; esac
    exit 0
    ;;
esac
# Anything else runs, as the test's own user: what node would do in its home.
while [ "\$#" -gt 0 ] && [ "\$1" != -- ]; do shift; done
shift
exec "\$@"
SH
  cat >"$BIN/npm" <<SH
#!/usr/bin/env bash
printf 'npm %s\n' "\$*" >>"$STUB_TMP/calls.log"
mods="$root/usr/lib/node_modules"
if [ "\$*" = "root --global" ]; then echo "\$mods"; exit 0; fi
[ ! -e "$STUB_TMP/npm_fail" ] || exit 1
for a in "\$@"; do
  case "\$a" in pm2@*) mkdir -p "\$mods/pm2"; printf '{"name":"pm2","version":"%s"}\n' "\${a#pm2@}" >"\$mods/pm2/package.json" ;; esac
done
SH
  cat >"$BIN/node" <<SH
#!/usr/bin/env bash
printf 'node %s\n' "\$*" >>"$STUB_TMP/calls.log"
if [ "\$*" = "--version" ]; then cat "$STUB_TMP/node_version" 2>/dev/null || echo v26.15.0; exit 0; fi
exit 0
SH
  chmod +x "$BIN"/*
  # pm2env: in pm2's place, the environment pm2 would get, one variable a line, in pm2_env.
  printf '#!/bin/sh\nenv >"%s/pm2_env"\n' "$STUB_TMP" >"$STUB_TMP/pm2env"
  chmod +x "$STUB_TMP/pm2env"
}

# root_keys <text>: root's authorized_keys.
root_keys() {
  printf '%s\n' "$1" >"$(p /root/.ssh/authorized_keys)"
}

# installed: the app prepared and started, as the install leaves it before app_expose.
installed() {
  app_prepare
  app_up_setup
}

# pm2_lines: every pm2 command the app ran, one per line, as "<user> <pm2 args>".
pm2_lines() {
  sed -n 's/^runuser -u \([a-z]*\) -- .* pm2 \(.*\)$/\1 \2/p' "$CALLS"
}

# tree_sum <dir>: a checksum of every file's path, mode and content under the directory.
tree_sum() {
  (cd "$1" && find . -printf '%p %m\n' | sort && find . -type f -print0 | sort -z | xargs -0 -r sha256sum)
}

# --- Node.js from NodeSource, one major version -------------------------------------------------

@test "the Node.js major is 26, the Active LTS line, and the code names it in one place" {
  [ "$VA_NODEJS_MAJOR" = 26 ]
  [ "$(grep -c '^VA_NODEJS_MAJOR=' "$APP_DIR/app.sh")" = 1 ]
  refute_grep -rqE 'node_2[0-9]\.x|nodejs=2[0-9]' "$APP_DIR"
}

@test "app_prepare writes the NodeSource source with its key, signed-by, and a pin to the one major" {
  app_prepare
  local src keyring pin
  src="$(p /etc/apt/sources.list.d/nodesource.sources)"
  keyring="$(p /etc/apt/keyrings/nodesource.asc)"
  pin="$(p /etc/apt/preferences.d/nodesource)"
  cmp "$keyring" "$ROOT_DIR/lib/nodesource.asc"
  [ "$(stat -c %a "$keyring")" = 644 ]
  [ "$(cat "$src")" = "$(printf '%s\n' 'Types: deb' 'URIs: https://deb.nodesource.com/node_26.x' 'Suites: nodistro' \
    'Components: main' 'Architectures: amd64' 'Signed-By: /etc/apt/keyrings/nodesource.asc')" ]
  # Versions of the one major get 600, every other nodejs (Ubuntu's own included) is never installed,
  # and nothing else NodeSource's repository holds is ever installed from it.
  [ "$(cat "$pin")" = "$(printf '%s\n' 'Package: nodejs' 'Pin: version 26.*' 'Pin-Priority: 600' '' \
    'Package: nodejs' 'Pin: version *' 'Pin-Priority: -1' '' \
    'Package: *' 'Pin: origin deb.nodesource.com' 'Pin-Priority: -1')" ]
  grep -qxF 'apt-get -o DPkg::Lock::Timeout=600 -y update' "$CALLS"
  grep -qxF 'apt-get -o DPkg::Lock::Timeout=600 -y install nodejs git' "$CALLS"
}

@test "with the pin apt picks nodejs of the major from NodeSource, and nothing else NodeSource holds" {
  local aptc
  aptc="$(real_tool apt-cache)" || skip "apt-cache is not installed"
  app_prepare
  # apt's own resolution, offline: NodeSource's and Ubuntu's package lists as apt keeps them, under
  # the names apt gives their addresses, and the pin this code wrote.
  local d="$BATS_TEST_TMPDIR/apt" lists
  lists="$d/state/lists"
  mkdir -p "$d/etc/sources.list.d" "$d/etc/preferences.d" "$lists/partial" "$d/cache/archives/partial"
  : >"$d/state/status"
  cp "$(p /etc/apt/preferences.d/nodesource)" "$d/etc/preferences.d/"
  sed 's#^Signed-By: .*#Trusted: yes#' "$(p /etc/apt/sources.list.d/nodesource.sources)" >"$d/etc/sources.list.d/nodesource.sources"
  printf '\nTypes: deb\nURIs: http://archive.ubuntu.com/ubuntu\nSuites: noble\nComponents: universe\nArchitectures: amd64\nTrusted: yes\n' \
    >"$d/etc/sources.list.d/ubuntu.sources"
  pk() { printf 'Package: %s\nVersion: %s\nArchitecture: amd64\nMaintainer: x <x@x>\nFilename: pool/%s.deb\nSize: 1\nDescription: x\n\n' "$1" "$2" "$1"; }
  { pk nodejs 26.15.0-1nodesource1; pk nodejs 28.0.0-1nodesource1; pk libtool 9.9-1nodesource1; } \
    >"$lists/deb.nodesource.com_node%5f26.x_dists_nodistro_main_binary-amd64_Packages"
  printf 'Origin: Node Source\nSuite: nodistro\nCodename: nodistro\nArchitectures: amd64\nComponents: main\n' \
    >"$lists/deb.nodesource.com_node%5f26.x_dists_nodistro_Release"
  { pk nodejs 18.19.1+dfsg-6ubuntu5; pk libtool 2.4.7-7build1; } >"$lists/archive.ubuntu.com_ubuntu_dists_noble_universe_binary-amd64_Packages"
  printf 'Origin: Ubuntu\nSuite: noble\nCodename: noble\nArchitectures: amd64\nComponents: universe\n' \
    >"$lists/archive.ubuntu.com_ubuntu_dists_noble_Release"
  run "$aptc" -o Dir::Etc="$d/etc" -o Dir::Etc::sourcelist=/dev/null -o Dir::State="$d/state" \
    -o Dir::State::status="$d/state/status" -o Dir::Cache="$d/cache" -o APT::Architecture=amd64 \
    -o Debug::NoLocking=1 policy nodejs libtool
  [ "$status" -eq 0 ]
  [ "$(awk '/^nodejs:/ { p = 1 } p && /Candidate:/ { print $2; exit }' <<<"$output")" = 26.15.0-1nodesource1 ]
  [ "$(awk '/^libtool:/ { p = 1 } p && /Candidate:/ { print $2; exit }' <<<"$output")" = 2.4.7-7build1 ]
}

@test "the key shipped for NodeSource is theirs, by its fingerprint" {
  command -v gpg >/dev/null 2>&1 || skip "gpg is not installed"
  local fpr
  fpr="$(gpg --batch --with-colons --show-keys "$ROOT_DIR/lib/nodesource.asc" 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')"
  [ "$fpr" = 6F71F525282841EEDAF851B42F59B5F99B1BE0B4 ]
  [ "$fpr" = "$VA_NODESOURCE_SIGNER_FPR" ]
}

@test "the major is recorded in the app's .env once, and a newer code's major never moves a server" {
  app_prepare
  grep -qxF 'NODE_MAJOR=26' "$DATA/.env"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
  VA_NODEJS_MAJOR=28
  app_prepare
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
  grep -qxF 'URIs: https://deb.nodesource.com/node_26.x' "$(p /etc/apt/sources.list.d/nodesource.sources)"
  grep -qxF 'Pin: version 26.*' "$(p /etc/apt/preferences.d/nodesource)"
}

@test "app_prepare fails when the node it installed is not of the pinned major" {
  echo v24.11.0 >"$STUB_TMP/node_version"
  run app_prepare
  [ "$status" -ne 0 ]
  echo v260.1.0 >"$STUB_TMP/node_version"
  run app_prepare
  [ "$status" -ne 0 ]
}

# --- PM2 ----------------------------------------------------------------------------------------

@test "PM2 is installed globally at the pinned exact version, without install scripts, and only once" {
  [[ "$VA_NODEJS_PM2_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
  app_prepare
  grep -qxF "npm install --global --ignore-scripts --no-audit --no-fund --no-update-notifier pm2@$VA_NODEJS_PM2_VERSION" "$CALLS"
  : >"$CALLS"
  app_prepare
  refute_grep -q '^npm install' "$CALLS"
}

@test "app_prepare fails when npm cannot install PM2" {
  : >"$STUB_TMP/npm_fail"
  run app_prepare
  [ "$status" -ne 0 ]
}

@test "PM2 never runs as root, and every PM2 command runs as node with the version check off" {
  installed
  app_expose
  printf 'active\n' >"$STUB_TMP/systemctl_is-active"
  app_status >/dev/null
  app_restart >/dev/null
  app_logs >/dev/null
  [ -n "$(pm2_lines)" ]
  [ "$(pm2_lines | cut -d' ' -f1 | sort -u)" = node ]
  grep -E '(^| )pm2 ' "$CALLS" | refute_grep -v '^runuser -u node -- '
  grep -E '^runuser .* pm2 ' "$CALLS" | refute_grep -v ' HOME=/home/node .* PM2_HOME=/home/node/.pm2 PM2_DISABLE_VERSION_CHECK=true '
}

@test "pm2 gets node's own environment only: nothing root exported reaches it, or the list pm2 save keeps" {
  installed
  printf 'active\n' >"$STUB_TMP/systemctl_is-active"
  export VA_ROOT_SECRET=from-root
  rm -f "$STUB_TMP/pm2_env"
  app_restart >/dev/null
  [ -s "$STUB_TMP/pm2_env" ]
  refute_grep -q 'VA_ROOT_SECRET\|from-root' "$STUB_TMP/pm2_env"
  # The shell that records it may add its own PWD, SHLVL and _; nothing else is there.
  [ "$(grep -vE '^(PWD|OLDPWD|SHLVL|_)=' "$STUB_TMP/pm2_env" | cut -d= -f1 | sort | tr '\n' ' ')" = \
    'HOME LANG LOGNAME PATH PM2_DISABLE_VERSION_CHECK PM2_HOME USER ' ]
  grep -qxF 'HOME=/home/node' "$STUB_TMP/pm2_env"
  grep -qxF 'USER=node' "$STUB_TMP/pm2_env"
  grep -qxF 'LOGNAME=node' "$STUB_TMP/pm2_env"
  grep -qxF 'LANG=C.UTF-8' "$STUB_TMP/pm2_env"
  grep -qxF 'PM2_HOME=/home/node/.pm2' "$STUB_TMP/pm2_env"
  grep -qxF 'PM2_DISABLE_VERSION_CHECK=true' "$STUB_TMP/pm2_env"
  grep -qxF "PATH=$VA_NODEJS_PATH" "$STUB_TMP/pm2_env"
}

@test "PM2's first-run report and daily version check are off for the node user's shells and its unit" {
  installed
  local touch="$HOME_DIR/.pm2/touch" unit
  [ -f "$touch" ]
  # Made by node itself, never by root.
  grep -qE '^runuser -u node -- env -i .* /bin/sh -c .*\.pm2/touch' "$CALLS"
  grep -qxF 'export PM2_DISABLE_VERSION_CHECK=true' "$(p /etc/profile.d/vps-apps-pm2.sh)"
  unit="$(p /etc/systemd/system/pm2-node.service)"
  grep -qxF 'Environment=PM2_DISABLE_VERSION_CHECK=true' "$unit"
}

@test "app_up_setup runs PM2's own systemd unit for node, enabled, and starts the starter app in it" {
  installed
  local unit
  unit="$(p /etc/systemd/system/pm2-node.service)"
  grep -qxF 'User=node' "$unit"
  grep -qxF 'Type=forking' "$unit"
  grep -qxF 'Environment=PM2_HOME=/home/node/.pm2' "$unit"
  grep -qxF 'PIDFile=/home/node/.pm2/pm2.pid' "$unit"
  grep -qxF 'ExecStart=/usr/bin/pm2 resurrect' "$unit"
  grep -qxF 'ExecReload=/usr/bin/pm2 reload all' "$unit"
  grep -qxF 'ExecStop=/usr/bin/pm2 kill' "$unit"
  grep -qxF 'NoNewPrivileges=yes' "$unit"
  grep -qxF 'WantedBy=multi-user.target' "$unit"
  # Open files enough for a busy app, no core dumps of its memory, and the kernel's own process
  # limit for the user.
  grep -qxF 'LimitNOFILE=65536' "$unit"
  grep -qxF 'LimitCORE=0' "$unit"
  refute_grep -q 'LimitNPROC' "$unit"
  refute_grep -q 'infinity' "$unit"
  [ "$(stat -c %a "$unit")" = 644 ]
  grep -qxF 'enable pm2-node.service' "$STUB_TMP/systemctl.log"
  grep -qxF 'start pm2-node.service' "$STUB_TMP/systemctl.log"
  # The daemon starts in its unit first, so the app runs under systemd, not under the installer.
  [ "$(grep -n 'start pm2-node.service' "$CALLS" | head -n1 | cut -d: -f1)" -lt \
    "$(grep -n 'pm2 startOrReload' "$CALLS" | head -n1 | cut -d: -f1)" ]
  [ "$(pm2_lines)" = "$(printf 'node startOrReload /home/node/ecosystem.config.cjs\nnode save')" ]
  # The starter answers on loopback before the step ends.
  grep -qF 'http://127.0.0.1:3000/' "$STUB_TMP/curl.log"
}

@test "app_up_setup fails when the starter app never answers on port 3000" {
  app_prepare
  : >"$STUB_TMP/curl_fail"
  VA_NODEJS_WAIT=1
  run app_up_setup
  [ "$status" -ne 0 ]
}

@test "app_up_setup installs the host app's sync unit and timer" {
  installed
  [ -f "$(p /etc/systemd/system/vps-apps-host-app.service)" ]
  [ -f "$(p /etc/systemd/system/vps-apps-host-app.timer)" ]
}

@test "PM2's logs are rotated daily, as node, by logrotate: seven kept, compressed, cut at 10 MB" {
  installed
  local f
  f="$(p /etc/logrotate.d/vps-apps-pm2)"
  [ "$(stat -c %a "$f")" = 644 ]
  grep -qxF '/home/node/.pm2/logs/*.log {' "$f"
  local d
  for d in 'su node node' daily 'rotate 7' 'maxsize 10M' missingok notifempty compress delaycompress copytruncate; do
    grep -qxF "	$d" "$f" || { echo "missing: $d"; return 1; }
  done
  grep -qxF '}' "$f"
  # rc update writes it again on a server installed before it existed.
  rm "$f"
  app_update_host
  grep -qxF '	su node node' "$f"
}

@test "a PM2 daemon node started outside its unit is saved, stopped and started again in the unit" {
  installed
  : >"$CALLS"
  : >"$STUB_TMP/pm2_stray"
  printf 'inactive\n' >"$STUB_TMP/systemctl_is-active"
  app_restart
  # The daemon is found by its process title, for node only: pm2 ping would start one itself.
  grep -qE "^pgrep -u node -f .*God Daemon" "$CALLS"
  [ "$(pm2_lines)" = "$(printf 'node save\nnode kill\nnode reload all')" ]
  [ "$(grep -n 'pm2 kill' "$CALLS" | cut -d: -f1)" -lt "$(grep -n 'systemctl start pm2-node' "$CALLS" | cut -d: -f1)" ]
  # No stray daemon: nothing is saved or stopped.
  : >"$CALLS"
  app_restart
  [ "$(pm2_lines)" = 'node reload all' ]
}

@test "rc status with PM2 outside its unit says so and lists the running apps, stopping and starting nothing" {
  installed
  : >"$STUB_TMP/pm2_stray"
  printf 'inactive\n' >"$STUB_TMP/systemctl_is-active"
  : >"$CALLS"
  run app_status
  [ "$status" -eq 0 ]
  [[ "$output" == *"PM2 runs outside pm2-node.service (started over SSH)"* ]]
  [[ "$output" == *"only what you saved with pm2 save comes back after a reboot"* ]]
  [[ "$output" == *"rc restart moves PM2 into its service"* ]]
  [[ "$output" != *"PM2 is not running"* ]]
  [[ "$output" == *"app  online"* ]]
  # A read: the running daemon answers, nothing is saved, stopped or started.
  [ "$(pm2_lines)" = 'node list' ]
  refute_grep -qE '^systemctl (start|restart|stop) ' "$CALLS"
  [ -e "$STUB_TMP/pm2_stray" ]
}

@test "rc status with PM2 not running says so and runs no pm2 command, which would start a daemon" {
  installed
  printf 'inactive\n' >"$STUB_TMP/systemctl_is-active"
  : >"$CALLS"
  run app_status
  [ "$status" -eq 0 ]
  [[ "$output" == *"PM2 is not running"*"rc restart starts it"* ]]
  [ -z "$(pm2_lines)" ]
  refute_grep -qE '^systemctl (start|restart|stop) ' "$CALLS"
}

@test "app_up_setup and rc update move a stray PM2 daemon into the unit before they start it" {
  app_prepare
  : >"$STUB_TMP/pm2_stray"
  : >"$CALLS"
  app_up_setup
  [ "$(pm2_lines | head -n 2)" = "$(printf 'node save\nnode kill')" ]
  [ "$(grep -n 'pm2 kill' "$CALLS" | cut -d: -f1)" -lt "$(grep -n 'systemctl start pm2-node' "$CALLS" | cut -d: -f1)" ]
  # rc update with new versions and a stray daemon: saved and stopped, then the unit restarted.
  : >"$STUB_TMP/pm2_stray"
  echo v26.14.0 >"$STUB_TMP/node_version"
  cat >"$BIN/apt-get" <<SH
#!/usr/bin/env bash
printf 'apt-get %s\n' "\$*" >>"$STUB_TMP/calls.log"
case "\$*" in *install*) echo v26.15.0 >"$STUB_TMP/node_version" ;; esac
SH
  chmod +x "$BIN/apt-get"
  hash -r
  : >"$CALLS"
  run app_self_update
  [ "$status" -eq 0 ]
  [ "$(pm2_lines)" = "$(printf 'node save\nnode kill')" ]
  grep -qxF 'systemctl restart pm2-node.service' "$CALLS"
}

@test "rc logs with PM2 outside its unit follows that daemon's logs, stopping and starting nothing" {
  installed
  : >"$STUB_TMP/pm2_stray"
  printf 'inactive\n' >"$STUB_TMP/systemctl_is-active"
  : >"$CALLS"
  app_logs
  [ "$(pm2_lines)" = 'node logs --lines 200' ]
  refute_grep -qE '^systemctl (start|restart|stop) ' "$CALLS"
  [ -e "$STUB_TMP/pm2_stray" ]
}

@test "rc logs with PM2 not running starts nothing: it says so, shows the last 200 lines of each log file read as node, and fails" {
  installed
  mkdir -p "$HOME_DIR/.pm2/logs"
  seq 1 300 | sed 's/^/out /' >"$HOME_DIR/.pm2/logs/app-out.log"
  printf 'err 1\n' >"$HOME_DIR/.pm2/logs/app-error.log"
  printf 'inactive\n' >"$STUB_TMP/systemctl_is-active"
  : >"$CALLS"
  run app_logs
  [ "$status" -eq 1 ]
  [[ "$output" == *"PM2 is not running; rc restart starts it"* ]]
  grep -qxF 'out 300' <<<"$output"
  grep -qxF 'out 101' <<<"$output"
  refute_grep -qxF 'out 100' <<<"$output"
  grep -qxF 'err 1' <<<"$output"
  # No pm2 command (it would start a daemon), nothing started, and the files read by node, not root.
  [ -z "$(pm2_lines)" ]
  refute_grep -qE '^systemctl (start|restart|stop) ' "$CALLS"
  grep -qE '^runuser -u node -- env -i .* /bin/sh -c .*tail -n 200' "$CALLS"
  # No log files yet: still the line, and still a failure.
  rm -rf "$HOME_DIR/.pm2/logs"
  run app_logs
  [ "$status" -eq 1 ]
  [[ "$output" == *"PM2 is not running; rc restart starts it"* ]]
}

@test "every pm2 command node runs for root reads its input from /dev/null, never root's terminal" {
  installed
  app_expose
  printf 'active\n' >"$STUB_TMP/systemctl_is-active"
  app_status >/dev/null
  app_restart >/dev/null
  app_logs >/dev/null
  [ -s "$STUB_TMP/pm2_stdin.log" ]
  [ "$(sort -u "$STUB_TMP/pm2_stdin.log")" = /dev/null ]
}

# --- the user node ------------------------------------------------------------------------------

@test "the user node is a system user with its own group, a home in /home/node and bash, made once" {
  app_prepare
  grep -qxF 'useradd --system --user-group --create-home --home-dir /home/node --shell /bin/bash --comment Node.js-apps node' "$CALLS"
  : >"$CALLS"
  app_prepare
  refute_grep -q '^useradd' "$CALLS"
}

@test "app_prepare refuses a node user with a password, a root uid, another home, or rights over the server" {
  local case
  for case in password uid0 home sudo-group docker-group adm-sudo sudoers shadow disk adm kvm libvirt; do
    rm -rf "$VPS_APPS_ROOT" "$STUB_TMP/sudo_allowed" "$STUB_TMP/groups_node"
    mkdir -p "$VPS_APPS_ROOT/root/.ssh" "$VPS_APPS_ROOT/etc"
    printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$(p /etc/os-release)"
    printf 'node:x:998:998::/home/node:/bin/bash\n' >"$STUB_TMP/passwd_node"
    printf 'node:!:20000::::::\n' >"$STUB_TMP/shadow_node"
    mkdir -p "$(p /home/node)"
    case "$case" in
      password) printf 'node:$6$salt$hash:20000::::::\n' >"$STUB_TMP/shadow_node" ;;
      uid0) printf 'node:x:0:0::/home/node:/bin/bash\n' >"$STUB_TMP/passwd_node" ;;
      home) printf 'node:x:998:998::/srv/node:/bin/bash\n' >"$STUB_TMP/passwd_node" ;;
      sudo-group) echo 'node sudo' >"$STUB_TMP/groups_node" ;;
      docker-group) echo 'node docker' >"$STUB_TMP/groups_node" ;;
      adm-sudo) echo 'node admin' >"$STUB_TMP/groups_node" ;;
      sudoers) : >"$STUB_TMP/sudo_allowed" ;;
      # Groups that read every password hash, write raw disks, read every log, or drive VMs.
      shadow | disk | adm | kvm | libvirt) echo "node $case" >"$STUB_TMP/groups_node" ;;
    esac
    run app_prepare
    [ "$status" -ne 0 ] || { echo "accepted: $case"; return 1; }
  done
}

@test "the sudo check reads sudo's answer in the C locale, where its words are the ones it looks for" {
  LC_ALL=de_DE.UTF-8 app_prepare
  [ -s "$STUB_TMP/sudo_env.log" ]
  [ "$(sort -u "$STUB_TMP/sudo_env.log")" = LC_ALL=C ]
}

@test "an empty password field is a password anyone can use: refused" {
  printf 'node:x:998:998::/home/node:/bin/bash\n' >"$STUB_TMP/passwd_node"
  printf 'node::20000::::::\n' >"$STUB_TMP/shadow_node"
  mkdir -p "$(p /home/node)"
  run app_prepare
  [ "$status" -ne 0 ]
}

@test "root's SSH keys reach node in the block of its own file, 0600, written by node" {
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  app_prepare
  local keys="$HOME_DIR/.ssh/authorized_keys"
  [ -f "$keys" ] && [ ! -L "$keys" ]
  [ "$(sed -n '/^# BEGIN vps-apps: root keys$/,/^# END vps-apps: root keys$/p' "$keys" | grep -v '^#')" = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop' ]
  [ "$(stat -c %a "$keys")" = 600 ]
  [ "$(stat -c %a "$HOME_DIR/.ssh")" = 700 ]
  # node writes its own file, fed root's keys on its input; root changes no owner in node's home.
  grep -qE '^runuser -u node -- env -i .* /bin/sh -c .*authorized_keys' "$CALLS"
  refute_grep -q '^chown' "$CALLS"
}

@test "a key added to root later reaches node: a path unit on root's file runs the sync, installed with the app" {
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  app_prepare
  local d
  d="$(p /usr/local/lib/systemd/system)"
  grep -qxF 'PathChanged=/root/.ssh/authorized_keys' "$d/vps-apps-node-keys.path"
  grep -qxF 'ExecStart=/bin/bash /opt/vps-apps/current/lib/host-user.sh sync-keys node' "$d/vps-apps-node-keys.service"
  grep -qxF 'systemctl enable --now vps-apps-node-keys.path' "$CALLS"
  # What the unit runs when root's file changes.
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOther other@host'
  host_user_sync_keys node
  grep -q 'other@host' "$HOME_DIR/.ssh/authorized_keys"
  refute_grep -q 'customer@laptop' "$HOME_DIR/.ssh/authorized_keys"
}

@test "node's own keys are kept beside the block, and nothing is made when root has no keys" {
  app_prepare
  [ ! -e "$HOME_DIR/.ssh/authorized_keys" ]
  mkdir -p "$HOME_DIR/.ssh"
  printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMine deploy@ci\n' >"$HOME_DIR/.ssh/authorized_keys"
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  app_prepare
  [ "$(head -n 1 "$HOME_DIR/.ssh/authorized_keys")" = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMine deploy@ci' ]
  grep -qxF 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop' "$HOME_DIR/.ssh/authorized_keys"
}

@test "rc update writes the key units again and syncs node's block with root's keys" {
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  installed
  app_expose
  rm "$(p /usr/local/lib/systemd/system/vps-apps-node-keys.path)"
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOther other@host'
  app_update_host
  [ -f "$(p /usr/local/lib/systemd/system/vps-apps-node-keys.path)" ]
  # rc update runs the sync bounded (60 seconds), as the unit does.
  grep -qxF '  host_user_keys_setup node bounded ||' <(sed -n '/^app_update_host()/,/^}/p' "$APP_DIR/app.sh" | sed 's/ echo .*$//')
  grep -q 'other@host' "$HOME_DIR/.ssh/authorized_keys"
  refute_grep -q 'customer@laptop' "$HOME_DIR/.ssh/authorized_keys"
}

@test "the keys are not copied through a link node's home holds" {
  printf 'node:x:998:998::/home/node:/bin/bash\n' >"$STUB_TMP/passwd_node"
  printf 'node:!:20000::::::\n' >"$STUB_TMP/shadow_node"
  mkdir -p "$HOME_DIR" "$BATS_TEST_TMPDIR/elsewhere"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$HOME_DIR/.ssh"
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/elsewhere/authorized_keys" ]
}

# --- the starter app ----------------------------------------------------------------------------

@test "the starter app goes to /home/node/app, written by node, and an existing app is kept" {
  app_prepare
  local f
  [ "$(ls -A "$HOME_DIR/app" | sort | tr '\n' ' ')" = "index.html package-lock.json package.json server.js " ]
  for f in server.js index.html package.json package-lock.json; do
    cmp "$HOME_DIR/app/$f" "$APP_DIR/starter/$f"
    [ "$(stat -c %a "$HOME_DIR/app/$f")" = 644 ]
  done
  [ "$(stat -c %a "$HOME_DIR/app")" = 755 ]
  # node unpacks it from a tar stream root reads from this code; root changes no owner there.
  grep -qE '^runuser -u node -- env -i .* /bin/sh -c .*app-starter.*tar -x' "$CALLS"
  refute_grep -q '^chown' "$CALLS"
  # Nothing half-written is left beside it.
  [ -z "$(find "$HOME_DIR" -maxdepth 1 -name '.app-starter.*')" ]
  printf 'my app\n' >"$HOME_DIR/app/server.js"
  app_prepare
  [ "$(cat "$HOME_DIR/app/server.js")" = 'my app' ]
}

@test "PM2's settings go to /home/node/ecosystem.config.cjs once, written by node: then they are the customer's" {
  app_prepare
  local eco="$HOME_DIR/ecosystem.config.cjs"
  cmp "$eco" "$APP_DIR/ecosystem.config.cjs"
  [ "$(stat -c %a "$eco")" = 644 ]
  grep -qE '^runuser -u node -- env -i .* /bin/sh -c .*ecosystem\.config\.cjs' "$CALLS"
  [ ! -e "$HOME_DIR/app/ecosystem.config.cjs" ]
  printf 'module.exports = { apps: [] };\n' >"$eco"
  app_prepare
  [ "$(cat "$eco")" = 'module.exports = { apps: [] };' ]
}

@test "root writes nothing through a link planted in node's home" {
  local link target
  for link in .ssh .ssh/authorized_keys app ecosystem.config.cjs .pm2 .pm2/touch; do
    rm -rf "$VPS_APPS_ROOT" "$BATS_TEST_TMPDIR/elsewhere"
    mkdir -p "$VPS_APPS_ROOT/root/.ssh" "$VPS_APPS_ROOT/etc" "$BATS_TEST_TMPDIR/elsewhere"
    printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$(p /etc/os-release)"
    root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
    printf 'node:x:998:998::/home/node:/bin/bash\n' >"$STUB_TMP/passwd_node"
    printf 'node:!:20000::::::\n' >"$STUB_TMP/shadow_node"
    mkdir -p "$HOME_DIR/$(dirname "$link")"
    # A link to a directory for a directory, to a file that does not exist yet for a file.
    case "$link" in
      .ssh | app | .pm2) target="$BATS_TEST_TMPDIR/elsewhere" ;;
      *) target="$BATS_TEST_TMPDIR/elsewhere/planted" ;;
    esac
    ln -s "$target" "$HOME_DIR/$link"
    run app_prepare
    [ -z "$(ls -A "$BATS_TEST_TMPDIR/elsewhere")" ] || { echo "written through $link"; ls -la "$BATS_TEST_TMPDIR/elsewhere"; return 1; }
  done
  refute_grep -q '^chown' "$CALLS"
}

@test "the starter has no dependency: its lock file names none and its code needs only Node's own modules" {
  local s="$APP_DIR/starter"
  [ "$(jq -r '.dependencies // {} | length' "$s/package.json")" = 0 ]
  [ "$(jq -r '.devDependencies // {} | length' "$s/package.json")" = 0 ]
  [ "$(jq -r '.packages | keys | join(",")' "$s/package-lock.json")" = "" ]
  [ "$(jq -r '.lockfileVersion' "$s/package-lock.json")" = 3 ]
  [ "$(grep -oE "require\('[^']+'\)" "$s/server.js" | sort -u | tr '\n' ' ')" = "require('node:fs') require('node:http') require('node:path') " ]
}

@test "the ecosystem file runs npm start for the app named app in /home/node/app, on port 3000" {
  local real_node cfg
  real_node="$(real_tool node)" || skip "node is not installed"
  cfg="$("$real_node" -e 'console.log(JSON.stringify(require(process.argv[1])))' "$APP_DIR/ecosystem.config.cjs")"
  [ "$(jq -r '.apps | length' <<<"$cfg")" = 1 ]
  [ "$(jq -r '.apps[0].name' <<<"$cfg")" = app ]
  [ "$(jq -r '.apps[0].cwd' <<<"$cfg")" = /home/node/app ]
  [ "$(jq -r '.apps[0].script' <<<"$cfg")" = npm ]
  [ "$(jq -r '.apps[0].args' <<<"$cfg")" = start ]
  [ "$(jq -r '.apps[0].env.PORT' <<<"$cfg")" = 3000 ]
  # Frameworks that read HOST (Nuxt, Astro) listen on every address, where the proxy reaches them.
  [ "$(jq -r '.apps[0].env.HOST' <<<"$cfg")" = 0.0.0.0 ]
  [ "$(jq -r '.apps[0].env.NODE_ENV' <<<"$cfg")" = production ]
  # The starter's own npm start runs its server, so the same file runs it and any app after it.
  [ "$(jq -r '.scripts.start' "$APP_DIR/starter/package.json")" = 'node server.js' ]
  [ ! -e "$APP_DIR/starter/ecosystem.config.cjs" ]
}

# real_tool <name>: the path of the machine's own <name>, past this file's stubs in $BIN and the shared
# ones in tests/stubs (curl is stubbed in both).
real_tool() {
  local d
  while IFS= read -r d; do
    [ "$d" = "$BIN" ] || [ "$d" = "$BATS_TEST_DIRNAME/stubs" ] && continue
    [ -x "$d/$1" ] && { echo "$d/$1"; return 0; }
  done < <(tr ':' '\n' <<<"$PATH")
  return 1
}

@test "real_tool finds the machine's curl, never a stub" {
  local c
  c="$(real_tool curl)" || skip "curl is not installed"
  [ "$c" != "$BIN/curl" ]
  [ "$c" != "$BATS_TEST_DIRNAME/stubs/curl" ]
  "$c" --version | grep -q '^curl '
}

@test "the starter server answers on PORT with its page, on every address" {
  local real_node real_curl port pid body i
  real_node="$(real_tool node)" || skip "node is not installed"
  real_curl="$(real_tool curl)" || skip "curl is not installed"
  port=$((20000 + RANDOM % 20000))
  PORT="$port" "$real_node" "$APP_DIR/starter/server.js" >"$BATS_TEST_TMPDIR/server.log" 2>&1 &
  pid=$!
  for i in $(seq 50); do
    body="$("$real_curl" -fsS --max-time 2 "http://127.0.0.1:$port/" 2>/dev/null)" && break
    sleep 0.1
  done
  kill "$pid" 2>/dev/null || true
  grep -q 'Your Node.js server is ready' <<<"$body"
  grep -q "listening on port $port" "$BATS_TEST_TMPDIR/server.log"
  grep -qE "listen\(port\)|listen\(port," "$APP_DIR/starter/server.js"
}

# The deploy guide's two commands, word for word in the page, the login message, the README and the
# smoke test (there with its own repository). The first deploy starts with cd: run from inside ~/app
# (a retry after a failed npm ci), rm -rf ~/app would take the shell's own directory, and git clone
# would then fail with "Unable to read current working directory".
DEPLOY='cd && rm -rf ~/app && git clone <your repository> ~/app && cd ~/app && npm ci && npm run build --if-present && pm2 startOrReload ~/ecosystem.config.cjs --update-env && pm2 save'
UPDATE='cd ~/app && git pull && npm ci && npm run build --if-present && pm2 reload ~/ecosystem.config.cjs --update-env && pm2 save'

# guide_has <file>: the short deploy guide, in the page, the login message and the README alike.
# <your repository> is &lt;your repository&gt; in the page.
guide_has() {
  local s text
  text="$(sed 's/&lt;/</g; s/&gt;/>/g; s/&amp;/\&/g' "$1")"
  # The app listens on every address: the proxy reaches it from its container, never on 127.0.0.1.
  for s in "$DEPLOY" "$UPDATE" '/home/node/app' 'su - node' 'listen on PORT (3000)' \
    'on all interfaces (0.0.0.0), not only on 127.0.0.1' "listen({ port: process.env.PORT, host: '0.0.0.0' })" \
    'ssh-keygen -t ed25519' '~/.ssh/id_ed25519.pub' 'read-only deploy key' 'rc domain add' 'pm2 logs'; do
    grep -qF -- "$s" <<<"$text" || { echo "missing in $1: $s"; return 1; }
  done
  # pm2 reload restarts the app: it is said plainly, and nothing promises zero downtime.
  grep -qiF 'a second or so' <<<"$text" || { echo "$1 does not say a reload restarts the app"; return 1; }
  for s in 'pm2 kill' 'pm2 delete' 'zero downtime' 'zero-downtime' 'not cut off' 'before it stops the old'; do
    refute_grep -qiF -- "$s" <<<"$text" || { echo "$1 says: $s"; return 1; }
  done
}

@test "the README's nodejs section carries the same guide" {
  sed -n '/^### nodejs$/,/^### /p' "$ROOT_DIR/README.md" >"$BATS_TEST_TMPDIR/readme"
  [ -s "$BATS_TEST_TMPDIR/readme" ]
  guide_has "$BATS_TEST_TMPDIR/readme"
}

@test "the smoke test runs the guide's own commands as node, with its own repository" {
  local smoke="$ROOT_DIR/tests/e2e/vps-smoke.sh"
  # shellcheck disable=SC2088 # the literal ~ of the command node runs
  local repo='~/e2e.git'
  grep -qF -- "${DEPLOY//<your repository>/$repo}" "$smoke"
  grep -qF -- "$UPDATE" "$smoke"
}

@test "the starter page says the server is ready and shows the deploy guide, in the Docker page's style" {
  local page="$APP_DIR/starter/index.html"
  grep -qF '<title>Your Node.js server is ready</title>' "$page"
  grep -qF '<h1>Your Node.js server is ready</h1>' "$page"
  guide_has "$page"
  grep -qF 'rc logs' "$page"
  grep -qF 'ssh node@' "$page"
  # The same styles as the Docker server's landing page.
  diff <(sed -n '/<style>/,/<\/style>/p' "$page") <(sed -n '/<style>/,/<\/style>/p' "$ROOT_DIR/apps/docker/www/index.html")
  # Every rc command it names is one rc has.
  for c in $(grep -oE 'rc [a-z]+' "$page" | sort -u | cut -d' ' -f2); do
    [ -f "$ROOT_DIR/bin/rc.d/$c.sh" ]
  done
}

@test "the login message carries the same guide, so it stays once the starter is replaced" {
  mkdir -p "$ETC"
  printf 'APP=nodejs\nMODE=\nVA_HOST=node.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  "$ROOT_DIR/base/files/99-vps-apps-motd" >"$BATS_TEST_TMPDIR/motd"
  guide_has "$BATS_TEST_TMPDIR/motd"
  refute_grep -q 'password you set' "$BATS_TEST_TMPDIR/motd"
}

# --- exposure -----------------------------------------------------------------------------------

@test "app_compose_files names no compose file: the app runs on the host" {
  run app_compose_files
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "app_create_admin does nothing: there is no account to make" {
  : >"$BATS_TEST_TMPDIR/password"
  app_create_admin "$BATS_TEST_TMPDIR/password"
  [ ! -s "$CALLS" ]
}

@test "app_expose opens 3000 to the web network only, puts the site in app mode, and proxies the name to the gateway" {
  installed
  app_expose
  [ -f "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = app ]
  grep -qxF 'PORT=3000' "$ETC/host-app"
  grep -qxF '    iifname "br-0123456789ab" ip saddr 172.18.0.0/16 tcp dport 3000 accept' "$ETC/vps-apps.nft"
  [ "$(grep -c 3000 "$ETC/vps-apps.nft")" = 1 ]
  refute_grep -q 3000 "$ETC/open-ports"
  grep -qxF 'node.example.com {' "$ETC/caddy/Caddyfile"
  grep -qxF $'\treverse_proxy 172.18.0.1:3000' "$ETC/caddy/Caddyfile"
}

@test "app_expose refuses while the starter does not answer on loopback, and changes nothing" {
  installed
  : >"$STUB_TMP/curl_fail"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$ETC/host-app" ] && [ ! -e "$DATA/exposed" ]
}

@test "app_expose refuses when the user node has gained a password" {
  installed
  printf 'node:$6$salt$hash:20000::::::\n' >"$STUB_TMP/shadow_node"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$ETC/host-app" ]
}

@test "a failed firewall apply in app_expose takes the rule out, drops the marker and shows the failed page" {
  installed
  : >"$STUB_TMP/fail_nft_load"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$ETC/host-app" ] && [ ! -e "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = failed ]
  refute_grep -q reverse_proxy "$ETC/caddy/Caddyfile"
}

@test "app_domain_added serves the app on every recorded domain too" {
  installed
  app_expose
  printf 'shop.example.org\n' >"$ETC/domains"
  app_domain_added shop.example.org
  grep -qxF 'node.example.com, shop.example.org {' "$ETC/caddy/Caddyfile"
  grep -qxF $'\treverse_proxy 172.18.0.1:3000' "$ETC/caddy/Caddyfile"
}

# loaded_rules: what nft list chain answers for the input chain once the app is exposed.
loaded_rules() {
  nft() {
    if [ "$*" = "list chain inet vps_apps input" ]; then
      printf '%s\n' 'table inet vps_apps {' '	chain input {' \
        '		type filter hook input priority filter; policy drop;' \
        '		tcp dport { 22, 80, 443 } accept' \
        '		iifname "br-0123456789ab" ip saddr 172.18.0.0/16 tcp dport 3000 accept' \
        "$(cat "$STUB_TMP/extra_rule" 2>/dev/null)" '	}' '}'
    else
      command nft "$@"
    fi
  }
}

@test "app_ready_check needs the starter page over HTTPS on the server's name, and 3000 closed from outside" {
  installed
  app_expose
  loaded_rules
  app_ready_check
  grep -qF -- '--resolve node.example.com:443:127.0.0.1 https://node.example.com/' "$STUB_TMP/curl.log"
  printf 'something else' >"$STUB_TMP/page"
  run app_ready_check
  [ "$status" -ne 0 ]
  rm "$STUB_TMP/page"
  printf '		tcp dport 3000 accept\n' >"$STUB_TMP/extra_rule"
  run app_ready_check
  [ "$status" -ne 0 ]
}

@test "app_restart_check takes any answer of the customer's own app, and no answer or a 5xx is a failure" {
  curl() { printf '%s\n' "$*" >>"$STUB_TMP/curl.log"; cat "$STUB_TMP/code"; }
  printf 404 >"$STUB_TMP/code"
  app_restart_check
  printf 502 >"$STUB_TMP/code"
  run app_restart_check
  [ "$status" -ne 0 ]
  curl() { printf 000; return 7; }
  run app_restart_check
  [ "$status" -ne 0 ]
}

# --- rc -----------------------------------------------------------------------------------------

@test "app_restart reloads every PM2 app as node, starting PM2's unit first when it is not running" {
  installed
  : >"$CALLS"
  printf 'inactive\n' >"$STUB_TMP/systemctl_is-active"
  app_restart
  [ "$(pm2_lines)" = 'node reload all' ]
  grep -qxF 'systemctl start pm2-node.service' "$CALLS"
  [ "$(grep -n 'start pm2-node' "$CALLS" | cut -d: -f1)" -lt "$(grep -n 'pm2 reload' "$CALLS" | cut -d: -f1)" ]
}

@test "app_restart fails when PM2 cannot reload" {
  installed
  echo 1 >"$STUB_TMP/pm2_rc"
  run app_restart
  [ "$status" -ne 0 ]
}

@test "app_logs follows PM2's logs as node, the last 200 lines first, of one app when named" {
  installed
  printf 'active\n' >"$STUB_TMP/systemctl_is-active"
  : >"$CALLS"
  app_logs
  app_logs app
  [ "$(pm2_lines)" = "$(printf 'node logs --lines 200\nnode logs app --lines 200')" ]
}

@test "app_status prints the Node.js and PM2 versions and PM2's list, or says PM2 is not running" {
  installed
  printf 'active\n' >"$STUB_TMP/systemctl_is-active"
  run app_status
  [ "$status" -eq 0 ]
  [[ "$output" == *"Node.js v26.15.0 (major 26), PM2 $VA_NODEJS_PM2_VERSION"* ]]
  [[ "$output" == *"app  online"* ]]
  printf 'inactive\n' >"$STUB_TMP/systemctl_is-active"
  : >"$CALLS"
  run app_status
  [[ "$output" == *"PM2 is not running"* ]]
  [ -z "$(pm2_lines)" ]
}

@test "rc status says when the app does not answer on 127.0.0.1:3000, and takes any HTTP answer as one" {
  installed
  printf 'active\n' >"$STUB_TMP/systemctl_is-active"
  # Any code is an answer: the customer's own app may answer / with a 404, or fail with a 500.
  for code in 200 404 500; do
    printf '%s' "$code" >"$STUB_TMP/code"
    : >"$STUB_TMP/curl.log"
    run app_status
    [ "$status" -eq 0 ]
    refute_grep -q 'does not answer' <<<"$output"
    grep -qF 'http://127.0.0.1:3000/' "$STUB_TMP/curl.log"
  done
  # No answer (a broken ~/app that PM2 stopped after its restarts): said, after PM2's list.
  : >"$STUB_TMP/curl_fail"
  run app_status
  [ "$status" -eq 0 ]
  [[ "$output" == *"app  online"*"Your app does not answer on 127.0.0.1:3000"* ]]
  # With PM2 not running too, and still no pm2 command.
  printf 'inactive\n' >"$STUB_TMP/systemctl_is-active"
  : >"$CALLS"
  run app_status
  [ "$status" -eq 0 ]
  [[ "$output" == *"PM2 is not running"*"Your app does not answer on 127.0.0.1:3000"* ]]
  [ -z "$(pm2_lines)" ]
}

@test "app_self_update upgrades nodejs within its major, PM2 to the pinned version, restarts PM2's unit, and leaves /home/node/app alone" {
  installed
  app_expose
  printf 'console.log("my app")\n' >"$HOME_DIR/app/server.js"
  mkdir -p "$HOME_DIR/app/node_modules/x"
  tree_sum "$HOME_DIR/app" >"$BATS_TEST_TMPDIR/app.before"
  # An older PM2 and Node.js on the server: both move. PM2's unit runs, so the list is saved first.
  printf 'active\n' >"$STUB_TMP/systemctl_is-active"
  printf '{"name":"pm2","version":"7.0.0"}\n' >"$(p /usr/lib/node_modules/pm2/package.json)"
  : >"$CALLS"
  echo v26.14.0 >"$STUB_TMP/node_version"
  cat >"$BIN/apt-get" <<SH
#!/usr/bin/env bash
printf 'apt-get %s\n' "\$*" >>"$STUB_TMP/calls.log"
case "\$*" in *install*) echo v26.15.0 >"$STUB_TMP/node_version" ;; esac
SH
  chmod +x "$BIN/apt-get"
  # The shell found apt-get on PATH before this stub existed: look it up again.
  hash -r
  run app_self_update
  [ "$status" -eq 0 ]
  grep -qxF 'apt-get -o DPkg::Lock::Timeout=600 -y install --only-upgrade nodejs' "$CALLS"
  grep -qxF "npm install --global --ignore-scripts --no-audit --no-fund --no-update-notifier pm2@$VA_NODEJS_PM2_VERSION" "$CALLS"
  [ "$(pm2_lines)" = 'node save' ]
  grep -qxF 'systemctl restart pm2-node.service' "$CALLS"
  [[ "$output" == *"Node.js v26.14.0 -> v26.15.0"* ]]
  [[ "$output" == *"PM2 7.0.0 -> $VA_NODEJS_PM2_VERSION"* ]]
  tree_sum "$HOME_DIR/app" | diff - "$BATS_TEST_TMPDIR/app.before"
  # Nothing ran inside the app's directory either.
  refute_grep -q 'npm ci\|git ' "$CALLS"
}

@test "app_self_update restarts nothing when Node.js and PM2 are already current" {
  installed
  : >"$CALLS"
  run app_self_update
  [ "$status" -eq 0 ]
  refute_grep -q 'restart pm2-node' "$CALLS"
  [ -z "$(pm2_lines)" ]
  [[ "$output" == *"up to date"* ]]
}

@test "app_self_update with Node.js and PM2 current still moves a stray PM2 daemon into the unit" {
  installed
  : >"$STUB_TMP/pm2_stray"
  printf 'inactive\n' >"$STUB_TMP/systemctl_is-active"
  : >"$CALLS"
  run app_self_update
  [ "$status" -eq 0 ]
  [[ "$output" == *"up to date"* ]]
  [ "$(pm2_lines)" = "$(printf 'node save\nnode kill')" ]
  grep -qxF 'systemctl start pm2-node.service' "$CALLS"
  [ "$(grep -n 'pm2 kill' "$CALLS" | cut -d: -f1)" -lt "$(grep -n 'systemctl start pm2-node' "$CALLS" | cut -d: -f1)" ]
  refute_grep -q 'restart pm2-node' "$CALLS"
  [ ! -e "$STUB_TMP/pm2_stray" ]
}

@test "app_self_update fails when apt leaves another major in place" {
  installed
  echo v28.0.0 >"$STUB_TMP/node_version"
  run app_self_update
  [ "$status" -ne 0 ]
  refute_grep -q 'restart pm2-node' "$CALLS"
}

@test "app_update_host writes the apt source again from the recorded major, and syncs the host app" {
  installed
  app_expose
  rm "$(p /etc/apt/sources.list.d/nodesource.sources)"
  # A server installed with the pin of before, without the stanza for NodeSource's other packages.
  printf 'Package: nodejs\nPin: version 26.*\nPin-Priority: 600\n' >"$(p /etc/apt/preferences.d/nodesource)"
  VA_NODEJS_MAJOR=28
  app_update_host
  grep -qxF 'URIs: https://deb.nodesource.com/node_26.x' "$(p /etc/apt/sources.list.d/nodesource.sources)"
  grep -qxF 'Pin: origin deb.nodesource.com' "$(p /etc/apt/preferences.d/nodesource)"
  grep -q 'network inspect web' "$STUB_TMP/docker.log"
  # The firewall lock the sync takes is let go when it ends: rc goes on without holding it.
  [ -z "${FW_LOCKED:-}" ]
  [ ! -e "/proc/$BASHPID/fd/9" ]
}

# --- the whole install, twice -------------------------------------------------------------------

@test "a second run of every hook changes no file and makes no second user" {
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  installed
  app_expose
  (cd "$VPS_APPS_ROOT" && tree_sum . | grep -v '/var/log/') >"$BATS_TEST_TMPDIR/first"
  : >"$CALLS"
  installed
  app_expose
  (cd "$VPS_APPS_ROOT" && tree_sum . | grep -v '/var/log/') | diff - "$BATS_TEST_TMPDIR/first"
  refute_grep -q '^useradd' "$CALLS"
  refute_grep -q '^npm install' "$CALLS"
}
