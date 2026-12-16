#!/usr/bin/env bash
# The "nodejs" app: a Node.js server for the customer's own app. Node.js from NodeSource's signed apt
# repository on one LTS major version, PM2 to keep the app running, a starter app in /home/node/app
# whose page is the deploy guide, and the HTTPS proxy in front of it. Sourced by install.sh and by
# rc, never executed. It implements the hook contract described in apps/docker/app.sh.
#
# It runs on the host, not in a container: the customer deploys with git pull, npm ci and pm2 reload,
# the way a Node.js server is run everywhere. The proxy reaches it on the web network's gateway, and
# the firewall lets only that network in on port 3000 (lib/host-app.sh): 3000 is never open to the
# internet.
#
# Node.js: the source /etc/apt/sources.list.d/nodesource.sources on node_<major>.x, signed by the key
# shipped here (nodesource.asc, its fingerprint in VA_NODEJS_SIGNER_FPR, checked by the tests) in
# /etc/apt/keyrings, and a pin in /etc/apt/preferences.d/nodesource that installs only versions of
# that major (never Ubuntu's own nodejs) and nothing else from NodeSource's repository. The major is
# recorded once, in the app's .env (NODE_MAJOR): rc update upgrades within it, and newer code with a
# newer VA_NODEJS_MAJOR never moves a server to another major. Unattended upgrades do not cover
# NodeSource's origin, so Node.js updates come with rc update. git comes from Ubuntu, for the deploy
# guide's git clone and git pull.
#
# PM2: installed globally with npm at the exact version VA_NODEJS_PM2_VERSION, without install scripts
# (PM2 and its dependencies have none). It runs only as node, never as root: the daemon in its systemd
# unit pm2-node.service (written here in the shape `pm2 startup` writes, with the version check off,
# NoNewPrivileges and bounded limits), which brings the saved list back at boot (pm2 save), and every
# pm2 command through runuser -u node (nodejs_pm2), with node's own environment only, its input
# /dev/null. A daemon node started itself over SSH, outside the unit, is saved, stopped and started
# again in the unit by the install, rc restart and rc update (nodejs_pm2_start); rc status and rc logs
# only read, and report it. PM2's daily version check, which reports
# the server's OS, Node.js version and uptime to PM2's makers, is off for the daemon and for node's
# login shells, and its first-run report is off through the touch file it looks for. logrotate turns
# PM2's log files over daily, as node (/etc/logrotate.d/vps-apps-pm2).
#
# The user node: a system user with its own group, a home in /home/node, bash, no password (the shadow
# field "!", so no password login), no sudo and no group with rights over the server (docker, sudo,
# lxd, shadow, disk...); app_prepare and app_expose refuse a user that does not look like that.
#
# Root never writes in node's home: node controls it, so a link node planted there would turn a write
# of root's into one anywhere on the server. Everything that goes there is written by node itself
# (nodejs_as_node), from what root reads on node's input: root's SSH keys, copied once to node's own
# file (0600), so `ssh node@<name>` works with the key the customer ordered the server with; the
# starter app in /home/node/app, from a tar stream of apps/nodejs/starter; PM2's settings,
# /home/node/ecosystem.config.cjs, which run `npm start` in /home/node/app, so any app with a start
# script deploys with them; and PM2's touch file. Each is written only when it is not there: from then
# on it is the customer's, and rc update never touches it.
#
# What app_prepare keeps under /opt/vps-apps-data/nodejs: .env (NODE_MAJOR, made once, 0644) and the
# exposed marker.

VA_APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# What this app calls that bin/rc does not load: apt_safe (lib/apt.sh), for rc update, and the host
# app's plumbing. install.sh loads lib/apt.sh too; loading it again changes nothing.
# shellcheck source=lib/apt.sh
. "$VA_APP_DIR/../../lib/apt.sh"
# shellcheck source=lib/host-app.sh
. "$VA_APP_DIR/../../lib/host-app.sh"
# The Node.js major version a new server gets: the Active LTS line (nodejs.org, December 2026).
VA_NODEJS_MAJOR=26
# PM2, at this exact version.
VA_NODEJS_PM2_VERSION=7.1.4
# NodeSource's signing key (nodesource.asc): tests/app_nodejs.bats checks the file against it.
# shellcheck disable=SC2034 # read by the tests
VA_NODEJS_SIGNER_FPR=6F71F525282841EEDAF851B42F59B5F99B1BE0B4
# The port the app listens on, every address; the proxy and the firewall rule use it.
VA_NODEJS_PORT=3000
# What PM2 and the commands it runs find on PATH.
VA_NODEJS_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

app_data_dir() {
  p /opt/vps-apps-data/nodejs
}

# app_compose_files: none. The app runs on the host, so rc skips compose for it (bin/rc).
app_compose_files() {
  :
}

# nodejs_major: the server's major version, from the app's .env; VA_NODEJS_MAJOR before the .env
# exists. Fails when the .env holds no major of its shape.
nodejs_major() {
  local env value
  env="$(app_data_dir)/.env"
  if [ ! -f "$env" ]; then
    printf '%s\n' "$VA_NODEJS_MAJOR"
    return 0
  fi
  value="$(sed -n 's/^NODE_MAJOR=//p' "$env" | tail -n 1)"
  if ! [[ "$value" =~ ^[1-9][0-9]{0,2}$ ]]; then
    echo "nodejs: $env has no NODE_MAJOR" >&2
    return 1
  fi
  printf '%s\n' "$value"
}

# nodejs_write_apt <major>: NodeSource's key, its source on <major> and the pin to that major. Writing
# the same content again changes nothing.
nodejs_write_apt() {
  local major="$1" keyrings sources prefs arch
  keyrings="$(p /etc/apt/keyrings)"
  sources="$(p /etc/apt/sources.list.d)"
  prefs="$(p /etc/apt/preferences.d)"
  mkdir -p "$keyrings" "$sources" "$prefs" || return 1
  arch="$(dpkg --print-architecture)" || return 1
  write_atomic "$keyrings/nodesource.asc" 0644 <"$VA_APP_DIR/nodesource.asc" || return 1
  printf 'Types: deb\nURIs: https://deb.nodesource.com/node_%s.x\nSuites: nodistro\nComponents: main\nArchitectures: %s\nSigned-By: /etc/apt/keyrings/nodesource.asc\n' \
    "$major" "$arch" | write_atomic "$sources/nodesource.sources" 0644 || return 1
  # For nodejs the first of its own records that matches a version gives the priority: the major's
  # versions 600, every other nodejs (another major, Ubuntu's own) -1, never installed. A record
  # for one package wins over the one for every package, which keeps anything else in NodeSource's
  # repository from ever being installed (tests/app_nodejs.bats asks apt itself).
  printf 'Package: nodejs\nPin: version %s.*\nPin-Priority: 600\n\nPackage: nodejs\nPin: version *\nPin-Priority: -1\n\nPackage: *\nPin: origin deb.nodesource.com\nPin-Priority: -1\n' \
    "$major" | write_atomic "$prefs/nodesource" 0644
}

# nodejs_check_major <major>: node is installed, of that major.
nodejs_check_major() {
  local version=""
  version="$(node --version 2>/dev/null)" || version=""
  if ! [[ "$version" =~ ^v$1\.[0-9]+\.[0-9]+$ ]]; then
    echo "nodejs: node is '${version:-missing}', not a version of the major $1" >&2
    return 1
  fi
}

# nodejs_pm2_version: the version of the global PM2, empty when there is none.
nodejs_pm2_version() {
  local root
  root="$(npm root --global 2>/dev/null)" || return 0
  jq -r '.version // empty' "$root/pm2/package.json" 2>/dev/null || true
}

# nodejs_install_pm2: PM2 at VA_NODEJS_PM2_VERSION, unless it is that already. The firewall lock (fd
# 9) is never handed to npm or PM2.
nodejs_install_pm2() {
  [ "$(nodejs_pm2_version)" != "$VA_NODEJS_PM2_VERSION" ] || return 0
  if ! (cd / && npm install --global --ignore-scripts --no-audit --no-fund --no-update-notifier \
    "pm2@$VA_NODEJS_PM2_VERSION" 9>&-); then
    echo "nodejs: npm could not install PM2 $VA_NODEJS_PM2_VERSION" >&2
    return 1
  fi
  if [ "$(nodejs_pm2_version)" != "$VA_NODEJS_PM2_VERSION" ]; then
    echo "nodejs: PM2 is not at $VA_NODEJS_PM2_VERSION after its install" >&2
    return 1
  fi
}

# nodejs_pm2 <args...>: pm2 as node, never as root, from node's home, with node's own environment
# only (env -i): nothing root exported reaches pm2, the daemon it may start, or the list pm2 save
# keeps for the next boot. The version check is off. Its input is /dev/null, never root's terminal.
# The firewall lock (fd 9) is closed for it: a daemon PM2 started would hold it for ever.
nodejs_pm2() {
  (
    cd "$(p /home/node)" 2>/dev/null || cd /
    runuser -u node -- env -i HOME=/home/node USER=node LOGNAME=node PATH="$VA_NODEJS_PATH" LANG=C.UTF-8 \
      PM2_HOME=/home/node/.pm2 PM2_DISABLE_VERSION_CHECK=true pm2 "$@" </dev/null 9>&-
  )
}

# nodejs_as_node <command...>: the command as node, from /, with only node's own HOME, PATH and the
# C locale, and the firewall lock (fd 9) closed. Root's writes into node's home go through it, with
# what to write on the command's input (the paths in node's home are its arguments, so the tests run
# it under their root).
nodejs_as_node() {
  (
    cd / && runuser -u node -- env -i HOME=/home/node USER=node LOGNAME=node PATH="$VA_NODEJS_PATH" \
      LC_ALL=C "$@" 9>&-
  )
}

# nodejs_user_safe: the user node exists as this app makes it: not uid 0, its home /home/node, no
# password anyone could log in with (the shadow field locked with "!", or "*"; an empty field is a
# password anyone can use), no group with rights over the server and no sudo rule.
nodejs_user_safe() {
  local entry uid home shadow pw group out
  entry="$(getent passwd node)" || entry=""
  if [ -z "$entry" ]; then
    echo "nodejs: there is no user node" >&2
    return 1
  fi
  IFS=: read -r _ _ uid _ _ home _ <<<"$entry"
  if ! [[ "$uid" =~ ^[0-9]+$ ]] || [ "$uid" -eq 0 ] || [ "$home" != /home/node ]; then
    echo "nodejs: the user node has uid '$uid' and home '$home', not a user's uid and /home/node" >&2
    return 1
  fi
  shadow="$(getent shadow node)" || shadow=""
  IFS=: read -r _ pw _ <<<"$shadow"
  if [ -z "$shadow" ] || { [[ "$pw" != '!'* ]] && [ "$pw" != '*' ]; }; then
    echo "nodejs: the user node has a password, or none at all: its login must stay key only" >&2
    return 1
  fi
  # Groups that are root in all but name: sudo and its kin, Docker and LXD, the password hashes
  # (shadow), raw disks (disk), every log (adm) and virtual machines (kvm, libvirt).
  for group in $(id -nG node); do
    case "$group" in
      root | sudo | admin | wheel | docker | lxd | shadow | disk | adm | kvm | libvirt)
        echo "nodejs: the user node is in the group $group, which has rights over the server" >&2
        return 1
        ;;
    esac
  done
  if command -v sudo >/dev/null 2>&1; then
    # The C locale: the answer is matched by its English words.
    out="$(LC_ALL=C sudo -n -l -U node 2>&1)" || true
    if [[ "$out" != *"is not allowed to run sudo"* ]]; then
      echo "nodejs: the user node may run sudo" >&2
      return 1
    fi
  fi
}

# nodejs_make_user: the user node, made once.
nodejs_make_user() {
  [ -z "$(getent passwd node)" ] || return 0
  useradd --system --user-group --create-home --home-dir /home/node --shell /bin/bash \
    --comment Node.js-apps node
}

# nodejs_copy_keys: root's authorized_keys, when there is one, as node's own copy, once: keys node
# already has are kept. node writes it, from root's file on its input (umask 077: .ssh 0700, the
# file 0600); a link where it would go is refused.
nodejs_copy_keys() {
  local root_keys
  root_keys="$(p /root/.ssh/authorized_keys)"
  [ -f "$root_keys" ] || return 0
  # shellcheck disable=SC2016 # expanded by node's shell
  nodejs_as_node /bin/sh -c 'umask 077; cd "$1" || exit 1; k=.ssh/authorized_keys
    if [ -L .ssh ] || [ -L "$k" ]; then echo "nodejs: ~node/.ssh or its authorized_keys is a link, the SSH keys are not copied" >&2; exit 1; fi
    [ ! -e "$k" ] || exit 0
    mkdir -p .ssh && chmod 0700 .ssh || exit 1
    t="$(mktemp .ssh/.authorized_keys.XXXXXX)" || exit 1
    if cat >"$t" && chmod 0600 "$t" && mv -fT "$t" "$k"; then exit 0; fi
    rm -f "$t"; exit 1' sh "$(p /home/node)" <"$root_keys"
}

# nodejs_write_starter: the starter app in /home/node/app, only when there is nothing there:
# whatever is there is the customer's. node unpacks it from a tar stream of apps/nodejs/starter into
# a directory of its own first, so a failure leaves no half starter.
nodejs_write_starter() {
  local -a rc
  # shellcheck disable=SC2016 # expanded by node's shell
  tar -C "$VA_APP_DIR/starter" -cf - server.js index.html package.json package-lock.json |
    nodejs_as_node /bin/sh -c 'umask 022; cd "$1" || exit 1; t=""; if [ -e app ] || [ -L app ]; then cat >/dev/null; exit 0; fi; t="$(mktemp -d .app-starter.XXXXXX)" && tar -xf - -C "$t" --no-same-owner --no-same-permissions &&
      chmod 0755 "$t" && chmod 0644 "$t"/* && mv -T "$t" app && exit 0
      [ -z "$t" ] || rm -rf "$t"; exit 1' sh "$(p /home/node)"
  rc=("${PIPESTATUS[@]}")
  [ "${rc[0]}" -eq 0 ] && [ "${rc[1]}" -eq 0 ]
}

# nodejs_write_ecosystem: PM2's settings, /home/node/ecosystem.config.cjs, written by node from
# apps/nodejs/ecosystem.config.cjs, only when there is nothing there: then they are the customer's.
nodejs_write_ecosystem() {
  # shellcheck disable=SC2016 # expanded by node's shell
  nodejs_as_node /bin/sh -c 'umask 022; cd "$1" || exit 1; e=ecosystem.config.cjs; if [ -e "$e" ] || [ -L "$e" ]; then exit 0; fi
    t="$(mktemp .ecosystem.XXXXXX)" || exit 1
    if cat >"$t" && chmod 0644 "$t" && mv -fT "$t" "$e"; then exit 0; fi
    rm -f "$t"; exit 1' sh "$(p /home/node)" <"$VA_APP_DIR/ecosystem.config.cjs"
}

# nodejs_pm2_quiet: PM2's first-run report off (the touch file in node's PM2 home, which PM2 looks
# for, made by node), and its version check off in node's login shells.
nodejs_pm2_quiet() {
  # shellcheck disable=SC2016 # expanded by node's shell
  nodejs_as_node /bin/sh -c 'umask 077; cd "$1" || exit 1; t=.pm2/touch; if [ -L .pm2 ] || [ -L "$t" ]; then echo "nodejs: ~node/.pm2 or its touch file is a link" >&2; exit 1; fi
    mkdir -p .pm2 && { [ -e "$t" ] || : >"$t"; }' sh "$(p /home/node)" </dev/null || return 1
  nodejs_write_profile
}

# nodejs_write_profile: PM2's version check off for every login shell (ssh node@..., su - node).
nodejs_write_profile() {
  mkdir -p "$(p /etc/profile.d)" || return 1
  printf '# Managed by vps-apps: no daily version check from PM2 (it reports this server to PM2'"'"'s makers).\nexport PM2_DISABLE_VERSION_CHECK=true\n' |
    write_atomic "$(p /etc/profile.d/vps-apps-pm2.sh)" 0644
}

# nodejs_write_pm2_unit: PM2's systemd unit for node, in the shape `pm2 startup` writes, with the
# version check off, NoNewPrivileges, open files enough for a busy app, no core dumps (they would
# hold the app's memory, its secrets with it) and the kernel's own process limit.
nodejs_write_pm2_unit() {
  mkdir -p "$(p /etc/systemd/system)" || return 1
  write_atomic "$(p /etc/systemd/system/pm2-node.service)" 0644 <<EOF
# Managed by vps-apps: PM2 for the user node. It keeps the apps in /home/node running and brings the
# list saved with pm2 save back at boot. In the shape \`pm2 startup\` writes, with PM2's version check
# off.
[Unit]
Description=PM2 process manager for the user node
Documentation=https://pm2.keymetrics.io/
After=network.target

[Service]
Type=forking
User=node
LimitNOFILE=65536
LimitCORE=0
Environment=PATH=$VA_NODEJS_PATH
Environment=PM2_HOME=/home/node/.pm2
Environment=PM2_DISABLE_VERSION_CHECK=true
NoNewPrivileges=yes
PIDFile=/home/node/.pm2/pm2.pid
Restart=on-failure

ExecStart=/usr/bin/pm2 resurrect
ExecReload=/usr/bin/pm2 reload all
ExecStop=/usr/bin/pm2 kill

[Install]
WantedBy=multi-user.target
EOF
}

# nodejs_write_logrotate: PM2's log files turned over daily, as node (su node node: logrotate does not
# act as root in node's home), seven kept, compressed a day later, and cut at 10 MB in between.
# copytruncate, as PM2 keeps its files open.
nodejs_write_logrotate() {
  mkdir -p "$(p /etc/logrotate.d)" || return 1
  write_atomic "$(p /etc/logrotate.d/vps-apps-pm2)" 0644 <<'EOF'
# Managed by vps-apps: the logs of the apps PM2 runs for the user node.
/home/node/.pm2/logs/*.log {
	su node node
	daily
	rotate 7
	maxsize 10M
	missingok
	notifempty
	compress
	delaycompress
	copytruncate
}
EOF
}

# nodejs_pm2_active: PM2's unit is running.
nodejs_pm2_active() {
  [ "$(systemctl is-active pm2-node.service 2>/dev/null)" = active ]
}

# nodejs_pm2_stray: PM2's unit is not running, but a PM2 daemon of node's is: one node started over
# SSH (pm2 start, pm2 resurrect). It is found by its process title, not with pm2 ping, which would
# start a daemon itself.
nodejs_pm2_stray() {
  ! nodejs_pm2_active && pgrep -u node -f '^PM2 v[0-9.]+: God Daemon \(/home/node/\.pm2\)' >/dev/null 2>&1
}

# nodejs_pm2_adopt: a stray daemon's list saved and the daemon stopped, so the unit can start PM2
# again in its own cgroup; nothing when there is none. The unit would otherwise take the stray
# daemon's PID file for its own while the daemon ran outside it.
nodejs_pm2_adopt() {
  nodejs_pm2_stray || return 0
  echo "nodejs: PM2 ran outside pm2-node.service; its list is saved and it starts again in the unit"
  if ! nodejs_pm2 save || ! nodejs_pm2 kill; then
    echo "nodejs: PM2 outside pm2-node.service did not save its list or stop" >&2
    return 1
  fi
}

# nodejs_pm2_start: PM2's unit running, with the daemon in it (nodejs_pm2_adopt first).
nodejs_pm2_start() {
  nodejs_pm2_adopt || return 1
  nodejs_pm2_active && return 0
  if ! systemctl start pm2-node.service; then
    echo "nodejs: PM2's unit pm2-node.service does not start (systemctl status pm2-node.service says why)" >&2
    return 1
  fi
}

# nodejs_answers_loopback: the app answers on its port on this server.
nodejs_answers_loopback() {
  curl -fsS -o /dev/null --max-time 10 "http://127.0.0.1:$VA_NODEJS_PORT/"
}

app_prepare() {
  local data major
  data="$(app_data_dir)"
  mkdir -p "$data" || return 1
  if [ ! -f "$data/.env" ]; then
    printf 'NODE_MAJOR=%s\n' "$VA_NODEJS_MAJOR" | write_atomic "$data/.env" 0644 || return 1
  fi
  major="$(nodejs_major)" || return 1
  nodejs_write_apt "$major" || return 1
  apt_safe update || return 1
  apt_safe install nodejs git || return 1
  nodejs_check_major "$major" || return 1
  nodejs_install_pm2 || return 1
  nodejs_make_user || return 1
  nodejs_user_safe || return 1
  nodejs_copy_keys || return 1
  nodejs_write_starter || return 1
  nodejs_write_ecosystem || return 1
  nodejs_pm2_quiet || return 1
  nodejs_write_logrotate
}

# app_up_setup: PM2's unit, started by systemd first (a stray daemon moved into it), so the daemon
# and the app run in that unit and not under the installer; then the starter in it, saved for the next boot, answering on loopback
# within VA_NODEJS_WAIT seconds (60). Then the unit that keeps the host app on the web network.
app_up_setup() {
  local deadline
  nodejs_write_pm2_unit || return 1
  systemctl daemon-reload || return 1
  systemctl enable pm2-node.service || return 1
  nodejs_pm2_start || return 1
  nodejs_pm2 startOrReload /home/node/ecosystem.config.cjs || return 1
  nodejs_pm2 save || return 1
  deadline=$((SECONDS + ${VA_NODEJS_WAIT:-60}))
  until nodejs_answers_loopback; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "nodejs: the starter app does not answer on 127.0.0.1:$VA_NODEJS_PORT"
      return 1
    fi
    sleep 1
  done
  host_app_install_units
}

# app_create_admin: nothing to make; the customer logs in over SSH.
app_create_admin() {
  :
}

# app_expose: once node is still as it was made and the app answers on loopback, the firewall lets
# the web network in on 3000 and the proxy serves the server's name from it. A failure takes the rule
# out again and shows the failed page.
app_expose() {
  local data
  data="$(app_data_dir)"
  if ! nodejs_user_safe; then
    log "nodejs: the user node is not as it was made, not exposed"
    return 1
  fi
  if ! nodejs_answers_loopback; then
    log "nodejs: the app does not answer on 127.0.0.1:$VA_NODEJS_PORT, not exposed"
    return 1
  fi
  if ! host_app_sync "$VA_NODEJS_PORT" || ! : >"$data/exposed" || ! set_site_mode app; then
    log "nodejs: exposing the app failed"
    rm -f "$data/exposed"
    host_app_remove || true
    set_site_mode failed || true
    return 1
  fi
}

# app_ready_check: the starter's page over HTTPS on the server's name, and port 3000 closed to
# everyone but the web network in the rules the kernel has loaded.
app_ready_check() {
  local page
  page="$(curl -fsS --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/")" || return 1
  grep -qF 'Your Node.js server is ready' <<<"$page" || return 1
  host_app_closed_outside
}

# app_restart_check: the customer's own app answers on the server's name with any code below 500;
# a 5xx (nothing behind the proxy) or no answer is a failure.
app_restart_check() {
  local code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" \
    "https://$VA_HOST/")" || return 1
  [[ "$code" =~ ^[1-4][0-9][0-9]$ ]]
}

# app_domain_added: the site block names every recorded domain (base/60-proxy.sh).
app_domain_added() {
  set_site_mode app
}

# app_restart: rc restart reloads every app PM2 runs (in fork mode a reload restarts each app: a
# second or so without it), after PM2's unit is running with the daemon in it.
app_restart() {
  nodejs_pm2_start || return 1
  if ! nodejs_pm2 reload all; then
    echo "rc restart: PM2 runs no app to reload; as node, pm2 startOrReload ~/ecosystem.config.cjs --update-env && pm2 save starts yours" >&2
    return 1
  fi
}

# app_logs [name]: PM2's logs of every app, or of the one named, the last 200 lines first, then
# followed, from the daemon that runs, in its unit or outside it. A read: it never stops or starts
# PM2. When no daemon runs, a pm2 command would start one, so it says so, shows the last 200 lines of
# each log file, read by node (root follows no link in node's home), and fails.
app_logs() {
  if ! nodejs_pm2_active && ! nodejs_pm2_stray; then
    echo "PM2 is not running; rc restart starts it"
    # shellcheck disable=SC2016 # expanded by node's shell
    nodejs_as_node /bin/sh -c 'cd "$1/.pm2/logs" 2>/dev/null || exit 0; for f in *.log; do [ -f "$f" ] || continue; echo "==> $f <=="; tail -n 200 -- "$f"; done; exit 0' \
      sh "$(p /home/node)" </dev/null
    return 1
  fi
  if [ "$#" -gt 0 ]; then
    nodejs_pm2 logs "$1" --lines 200
  else
    nodejs_pm2 logs --lines 200
  fi
}

# nodejs_app_answers: something answers HTTP on 127.0.0.1:3000. Any code is an answer: the customer's
# own app may answer / with a 404, or fail with a 500.
nodejs_app_answers() {
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$VA_NODEJS_PORT/" 2>/dev/null)" || true
  [[ "$code" =~ ^[1-5][0-9][0-9]$ ]]
}

# app_status: the Node.js and PM2 versions, then PM2's list from the daemon that runs. A read: it never
# stops or starts PM2. A daemon outside PM2's unit (started over SSH) is named as such, with what it
# means; rc restart moves it into the unit. With no daemon no pm2 command runs: it would start one.
# Last, a line when nothing answers on the app's port, where the proxy sends visitors (the install's
# "Status: ready" above stays the install's state).
app_status() {
  local version
  version="$(node --version 2>/dev/null)" || version=unknown
  echo "Node.js $version (major $(nodejs_major)), PM2 $(nodejs_pm2_version)"
  if nodejs_pm2_stray; then
    echo "PM2 runs outside pm2-node.service (started over SSH): your app runs, but only what you saved with pm2 save comes back after a reboot. rc restart moves PM2 into its service."
    nodejs_pm2 list
  elif nodejs_pm2_active; then
    nodejs_pm2 list
  else
    echo "PM2 is not running: systemctl status pm2-node.service says why, rc restart starts it"
  fi
  nodejs_app_answers || echo "Your app does not answer on 127.0.0.1:$VA_NODEJS_PORT, so visitors get an error: rc logs shows why"
  return 0
}

# app_update_host: what this code keeps on the host, written again: the apt source and pin on the
# recorded major, PM2's unit, its log rotation, the sync unit and its timer, the login shells'
# setting; then the host app synced with the web network. node's home is left alone.
app_update_host() {
  local major
  major="$(nodejs_major)" || return 1
  nodejs_write_apt "$major" || return 1
  nodejs_write_pm2_unit || return 1
  nodejs_write_logrotate || return 1
  nodejs_write_profile || return 1
  systemctl daemon-reload || return 1
  host_app_install_units || return 1
  host_app_sync
}

# app_self_update: rc update's update: Node.js to the newest version of its major, PM2 to
# VA_NODEJS_PM2_VERSION, and PM2's unit restarted on the new versions when one moved, the app list
# saved first (when PM2 runs; a daemon outside the unit is saved and stopped, then starts in it) so
# it comes back as it was. With nothing to update, a daemon outside the unit still moves into it.
# /home/node/app is never touched.
app_self_update() {
  local major node_before node_after pm2_before pm2_after
  major="$(nodejs_major)" || return 1
  node_before="$(node --version 2>/dev/null)" || node_before=none
  pm2_before="$(nodejs_pm2_version)"
  apt_safe update || return 1
  apt_safe install --only-upgrade nodejs || return 1
  nodejs_check_major "$major" || return 1
  node_after="$(node --version)"
  nodejs_install_pm2 || return 1
  pm2_after="$(nodejs_pm2_version)"
  if [ "$node_before" = "$node_after" ] && [ "$pm2_before" = "$pm2_after" ]; then
    if nodejs_pm2_stray; then
      nodejs_pm2_start || return 1
    fi
    echo "Node.js $node_after and PM2 $pm2_after are up to date"
    return 0
  fi
  [ "$node_before" = "$node_after" ] || echo "Node.js $node_before -> $node_after"
  [ "$pm2_before" = "$pm2_after" ] || echo "PM2 ${pm2_before:-none} -> $pm2_after"
  if nodejs_pm2_stray; then
    nodejs_pm2_adopt || return 1
  elif nodejs_pm2_active && ! nodejs_pm2 save; then
    echo "nodejs: pm2 save failed, PM2 was not restarted" >&2
    return 1
  fi
  if ! systemctl restart pm2-node.service; then
    echo "nodejs: PM2's unit did not restart on the new versions (systemctl status pm2-node.service)" >&2
    return 1
  fi
}
