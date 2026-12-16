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
  curl() {
    printf '%s\n' "$*" >>"$STUB_TMP/curl.log"
    [ ! -e "$STUB_TMP/curl_fail" ] || return 7
    printf '%s' "$(cat "$STUB_TMP/page" 2>/dev/null || cat "$APP_DIR/starter/index.html")"
  }
}

# stubs: the system commands the app runs, as stand-ins in $BIN that log to calls.log.
#   getent passwd|shadow node   from $STUB_TMP/passwd_node and shadow_node (no user without them)
#   useradd                      makes the user: those files, and its home under the test root
#   id -nG node                  $STUB_TMP/groups_node, else "node"
#   sudo -n -l -U node           not allowed, unless $STUB_TMP/sudo_allowed exists
#   runuser                      logs its argv; a pm2 command exits with $STUB_TMP/pm2_rc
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
if [ -e "$STUB_TMP/sudo_allowed" ]; then echo "User node may run the following commands on h:"; echo "    (ALL) ALL"; exit 0; fi
echo "User node is not allowed to run sudo on h."
SH
  cat >"$BIN/chown" <<SH
#!/usr/bin/env bash
printf 'chown %s\n' "\$*" >>"$STUB_TMP/calls.log"
SH
  cat >"$BIN/runuser" <<SH
#!/usr/bin/env bash
printf 'runuser %s\n' "\$*" >>"$STUB_TMP/calls.log"
case " \$* " in *" pm2 "*) [ ! -f "$STUB_TMP/pm2_rc" ] || exit "\$(cat "$STUB_TMP/pm2_rc")" ;; esac
case " \$* " in *" pm2 list "* | *" pm2 ls "*) echo "app  online" ;; esac
exit 0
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
  cmp "$keyring" "$APP_DIR/nodesource.asc"
  [ "$(stat -c %a "$keyring")" = 644 ]
  [ "$(cat "$src")" = "$(printf '%s\n' 'Types: deb' 'URIs: https://deb.nodesource.com/node_26.x' 'Suites: nodistro' \
    'Components: main' 'Architectures: amd64' 'Signed-By: /etc/apt/keyrings/nodesource.asc')" ]
  # Versions of the one major get 600, every other nodejs (Ubuntu's own included) is never installed.
  [ "$(cat "$pin")" = "$(printf '%s\n' 'Package: nodejs' 'Pin: version 26.*' 'Pin-Priority: 600' '' \
    'Package: nodejs' 'Pin: version *' 'Pin-Priority: -1')" ]
  grep -qxF 'apt-get -o DPkg::Lock::Timeout=600 -y update' "$CALLS"
  grep -qxF 'apt-get -o DPkg::Lock::Timeout=600 -y install nodejs git' "$CALLS"
}

@test "the key shipped for NodeSource is theirs, by its fingerprint" {
  command -v gpg >/dev/null 2>&1 || skip "gpg is not installed"
  local fpr
  fpr="$(gpg --batch --with-colons --show-keys "$APP_DIR/nodesource.asc" 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')"
  [ "$fpr" = 6F71F525282841EEDAF851B42F59B5F99B1BE0B4 ]
  [ "$fpr" = "$VA_NODEJS_SIGNER_FPR" ]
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
  app_status >/dev/null
  app_restart >/dev/null
  app_logs >/dev/null
  [ -n "$(pm2_lines)" ]
  [ "$(pm2_lines | cut -d' ' -f1 | sort -u)" = node ]
  grep -E '(^| )pm2 ' "$CALLS" | refute_grep -v '^runuser -u node -- '
  grep -E '^runuser .* pm2 ' "$CALLS" | refute_grep -v ' HOME=/home/node .* PM2_HOME=/home/node/.pm2 PM2_DISABLE_VERSION_CHECK=true '
}

@test "PM2's first-run report and daily version check are off for the node user's shells and its unit" {
  installed
  local touch="$HOME_DIR/.pm2/touch" unit
  [ -f "$touch" ]
  grep -qxF "chown node:node $HOME_DIR/.pm2 $touch" "$CALLS"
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
  [ "$(stat -c %a "$unit")" = 644 ]
  grep -qxF 'enable pm2-node.service' "$STUB_TMP/systemctl.log"
  grep -qxF 'start pm2-node.service' "$STUB_TMP/systemctl.log"
  # The daemon starts in its unit first, so the app runs under systemd, not under the installer.
  [ "$(grep -n 'start pm2-node.service' "$CALLS" | head -n1 | cut -d: -f1)" -lt \
    "$(grep -n 'pm2 startOrReload' "$CALLS" | head -n1 | cut -d: -f1)" ]
  [ "$(pm2_lines)" = "$(printf 'node startOrReload /home/node/app/ecosystem.config.cjs\nnode save')" ]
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
  for case in password uid0 home sudo-group docker-group adm-sudo sudoers; do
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
    esac
    run app_prepare
    [ "$status" -ne 0 ] || { echo "accepted: $case"; return 1; }
  done
}

@test "an empty password field is a password anyone can use: refused" {
  printf 'node:x:998:998::/home/node:/bin/bash\n' >"$STUB_TMP/passwd_node"
  printf 'node::20000::::::\n' >"$STUB_TMP/shadow_node"
  mkdir -p "$(p /home/node)"
  run app_prepare
  [ "$status" -ne 0 ]
}

@test "root's SSH keys are copied to node as a file of its own, 0600, owned by node" {
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  app_prepare
  local keys="$HOME_DIR/.ssh/authorized_keys"
  [ -f "$keys" ] && [ ! -L "$keys" ]
  cmp "$keys" "$(p /root/.ssh/authorized_keys)"
  [ "$(stat -c %a "$keys")" = 600 ]
  [ "$(stat -c %a "$HOME_DIR/.ssh")" = 700 ]
  grep -qxF "chown node:node $HOME_DIR/.ssh $keys" "$CALLS"
  # A copy: root's file changing later does not change node's.
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOther other@host'
  refute_grep -q 'other@host' "$keys"
}

@test "the copy keeps keys node already has, and nothing is made when root has no keys" {
  app_prepare
  [ ! -e "$HOME_DIR/.ssh/authorized_keys" ]
  mkdir -p "$HOME_DIR/.ssh"
  printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMine deploy@ci\n' >"$HOME_DIR/.ssh/authorized_keys"
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  app_prepare
  [ "$(cat "$HOME_DIR/.ssh/authorized_keys")" = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMine deploy@ci' ]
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

@test "the starter app goes to /home/node/app, owned by node, and an existing app is kept" {
  app_prepare
  local f
  for f in server.js index.html ecosystem.config.cjs package.json package-lock.json; do
    cmp "$HOME_DIR/app/$f" "$APP_DIR/starter/$f"
    [ "$(stat -c %a "$HOME_DIR/app/$f")" = 644 ]
  done
  grep -qxF "chown -R node:node $HOME_DIR/app" "$CALLS"
  printf 'my app\n' >"$HOME_DIR/app/server.js"
  app_prepare
  [ "$(cat "$HOME_DIR/app/server.js")" = 'my app' ]
}

@test "the starter has no dependency: its lock file names none and its code needs only Node's own modules" {
  local s="$APP_DIR/starter"
  [ "$(jq -r '.dependencies // {} | length' "$s/package.json")" = 0 ]
  [ "$(jq -r '.devDependencies // {} | length' "$s/package.json")" = 0 ]
  [ "$(jq -r '.packages | keys | join(",")' "$s/package-lock.json")" = "" ]
  [ "$(jq -r '.lockfileVersion' "$s/package-lock.json")" = 3 ]
  [ "$(grep -oE "require\('[^']+'\)" "$s/server.js" | sort -u | tr '\n' ' ')" = "require('node:fs') require('node:http') require('node:path') " ]
}

@test "the ecosystem file runs the app named app from /home/node/app on port 3000" {
  local real_node cfg
  real_node="$(PATH="${PATH#"$BIN:"}" command -v node)" || skip "node is not installed"
  cfg="$("$real_node" -e 'console.log(JSON.stringify(require(process.argv[1])))' "$APP_DIR/starter/ecosystem.config.cjs")"
  [ "$(jq -r '.apps | length' <<<"$cfg")" = 1 ]
  [ "$(jq -r '.apps[0].name' <<<"$cfg")" = app ]
  [ "$(jq -r '.apps[0].cwd' <<<"$cfg")" = /home/node/app ]
  [ "$(jq -r '.apps[0].script' <<<"$cfg")" = server.js ]
  [ "$(jq -r '.apps[0].env.PORT' <<<"$cfg")" = 3000 ]
  [ "$(jq -r '.apps[0].env.NODE_ENV' <<<"$cfg")" = production ]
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

# guide_has <file>: the short deploy guide, in the page and in the login message alike.
guide_has() {
  local s
  for s in '/home/node/app' 'su - node' 'cd ~/app' 'git clone' 'git pull' 'npm ci' \
    'pm2 reload ecosystem.config.cjs' 'pm2 save' 'rc domain add' 'pm2 logs'; do
    grep -qF -- "$s" "$1" || { echo "missing in $1: $s"; return 1; }
  done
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
  VA_NODEJS_MAJOR=28
  app_update_host
  grep -qxF 'URIs: https://deb.nodesource.com/node_26.x' "$(p /etc/apt/sources.list.d/nodesource.sources)"
  grep -q 'network inspect web' "$STUB_TMP/docker.log"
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
