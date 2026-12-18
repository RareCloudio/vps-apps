#!/usr/bin/env bash
# The "python" app: a Python server for the customer's own app. uv from Astral's GitHub release at
# one pinned version, checked against a pinned sha256; Python itself managed by uv for the user
# python, on the line the starter pins; the app in /home/python/app run by the hardened system unit
# app.service, which starts /home/python/start.sh; the HTTPS proxy in front of it. Sourced by
# install.sh and by rc, never executed. It implements the hook contract described in
# apps/docker/app.sh.
#
# It runs on the host, not in a container: the customer deploys with git pull, uv sync and
# systemctl restart app, the way a Python server is run everywhere. The proxy reaches it on the web
# network's gateway, and the firewall lets only that network in on port 8000 (lib/host-app.sh): 8000
# is never open to the internet.
#
# uv: /usr/local/bin/uv and uvx, root's files (0755), from the release tarball of
# VA_PYTHON_UV_VERSION for the server's architecture, refused unless its sha256 is the one pinned
# here and the binary says that version. rc update moves uv to the version this code pins, and never
# touches the app, its .venv or the Pythons uv installed for python. uv sends no telemetry and checks
# for no update by itself; like pip, it tells the package index its version and platform in its
# User-Agent. Ubuntu's own python3 stays as it is, and uv never uses it: /etc/uv/uv.toml (uv's
# settings for every user) says python-preference = "only-managed", so a repository pinned to 3.12
# gets uv's own 3.12, with its headers, not Ubuntu's, which has none to build native packages with.
#
# Python: the starter's .python-version and pyproject.toml pin the current stable line (3.15), and
# `uv sync --frozen`, run as python, installs it into python's home (~/.local/share/uv/python, from
# uv's builds, checked by uv against the checksums it carries) with the starter's locked
# dependencies. A deployed repository brings its own pins.
#
# app.service: a system unit with User=python, so it starts at boot without anyone logged in. It runs
# /home/python/start.sh (the customer's file: how Django, Flask or gunicorn users change the command)
# from /home/python/app, with PORT=8000 and PYTHONUNBUFFERED=1 (what the app prints reaches the
# journal at once, not when a buffer fills). PID 1 reads nothing of python's as root: no
# EnvironmentFile (it would be read by root from a path python controls) and no log file (the output
# goes to the journal). Hardened: no new privileges, a private /tmp, the whole file system read-only
# but /home/python, the other homes and /root hidden, kernel tunables, modules and cgroups out of
# reach, no set-uid files, no real-time scheduling, no core dumps, and open files enough for a busy
# app. It restarts 2 seconds after a crash, without a limit, so an app whose database is late at boot
# comes up once it is there.
#
# Restart without sudo: /etc/polkit-1/rules.d/50-vps-apps-python.rules lets the user python start,
# stop, restart, reload and try-restart app.service, and nothing else, so `systemctl restart app`
# works as python. Logs: python is a regular user (uid from 1000), so journald (SplitMode=uid, the
# journal on disk in /var/log/journal, as Ubuntu keeps it) writes its app's output to a journal file
# python may read: `journalctl -u app` as python, rc logs as root. python is in no log group.
#
# The user python: a regular user with its own group, a home in /home/python, bash, its password
# locked, no sudo and no group with rights over the server; app_prepare and app_expose refuse a user
# that does not look like that (host_user_safe). Root never writes in python's home
# (lib/host-user.sh): python writes there itself, from what root hands it on its input: the starter
# app in /home/python/app and /home/python/start.sh (0700), each only when it is not there (from then
# on it is the customer's, and rc update never touches it), and root's SSH keys, in a block of its own
# authorized_keys (0600) kept equal to root's by a path unit and by rc update (host_user_keys_setup),
# its own keys kept beside the block.
#
# What app_prepare keeps under /opt/vps-apps-data/python: .env (PORT, made once, 0644) and the
# exposed marker.

VA_APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# What this app calls that bin/rc does not load: apt_safe (lib/apt.sh), the host app's plumbing and
# the user python's helpers. install.sh loads lib/apt.sh too; loading it again changes nothing.
# shellcheck source=lib/apt.sh
. "$VA_APP_DIR/../../lib/apt.sh"
# shellcheck source=lib/host-app.sh
. "$VA_APP_DIR/../../lib/host-app.sh"
# shellcheck source=lib/host-user.sh
. "$VA_APP_DIR/../../lib/host-user.sh"
# uv, at this exact version, and the sha256 of its release tarball for each architecture: the same
# in the release's .sha256 files and in GitHub's own digest of each asset.
VA_PYTHON_UV_VERSION=0.13.15
VA_PYTHON_UV_SHA256_AMD64=0bfe1e1319fcf977189b2cae1e39de6525f9412714a580b5c6d209d03e7dceab
VA_PYTHON_UV_SHA256_ARM64=9c7ffc5ef480251577f6388ef1c09b5d717a61df5b23bdbd03ebf63ee9102767
VA_PYTHON_UV_URL=https://github.com/astral-sh/uv/releases/download
# The port the app listens on, every address; the proxy and the firewall rule use it.
VA_PYTHON_PORT=8000

app_data_dir() {
  p /opt/vps-apps-data/python
}

# app_compose_files: none. The app runs on the host, so rc skips compose for it (bin/rc).
app_compose_files() {
  :
}

# python_uv_version: the version of the installed uv, empty when there is none.
python_uv_version() {
  local out
  out="$("$(p /usr/local/bin/uv)" --version 2>/dev/null)" || return 0
  [[ "$out" =~ ^uv\ ([0-9]+\.[0-9]+\.[0-9]+)( |$) ]] && printf '%s\n' "${BASH_REMATCH[1]}"
  return 0
}

# python_uvx_version: the version of the installed uvx, empty when there is none.
python_uvx_version() {
  local out
  out="$("$(p /usr/local/bin/uvx)" --version 2>/dev/null)" || return 0
  [[ "$out" =~ ^uvx\ ([0-9]+\.[0-9]+\.[0-9]+)( |$) ]] && printf '%s\n' "${BASH_REMATCH[1]}"
  return 0
}

# python_install_uv: uv and uvx at VA_PYTHON_UV_VERSION, unless both are that already. The release
# tarball for the server's architecture is downloaded over HTTPS only, and refused unless its sha256
# is the pinned one and its uv and its uvx both say the pinned version; only then are the two files
# replaced. The firewall lock (fd 9) is never handed to curl.
python_install_uv() {
  local arch target sha tmp dir
  if [ "$(python_uv_version)" = "$VA_PYTHON_UV_VERSION" ] && [ "$(python_uvx_version)" = "$VA_PYTHON_UV_VERSION" ]; then
    return 0
  fi
  arch="$(dpkg --print-architecture)" || return 1
  case "$arch" in
    amd64) target=x86_64-unknown-linux-gnu sha="$VA_PYTHON_UV_SHA256_AMD64" ;;
    arm64) target=aarch64-unknown-linux-gnu sha="$VA_PYTHON_UV_SHA256_ARM64" ;;
    *)
      echo "python: uv has no pinned build for the architecture $arch" >&2
      return 1
      ;;
  esac
  tmp="$(mktemp -d)" || return 1
  if ! curl -fsSL --proto =https --tlsv1.2 --retry 3 --max-time 300 -o "$tmp/uv.tar.gz" \
    "$VA_PYTHON_UV_URL/$VA_PYTHON_UV_VERSION/uv-$target.tar.gz" 9>&-; then
    echo "python: cannot download uv $VA_PYTHON_UV_VERSION" >&2
    rm -rf "$tmp"
    return 1
  fi
  if ! printf '%s  %s\n' "$sha" "$tmp/uv.tar.gz" | sha256sum -c --status -; then
    echo "python: the uv $VA_PYTHON_UV_VERSION download does not match its pinned sha256, not installed" >&2
    rm -rf "$tmp"
    return 1
  fi
  if ! tar -xzf "$tmp/uv.tar.gz" -C "$tmp" --no-same-owner "uv-$target/uv" "uv-$target/uvx" ||
    [ "$("$tmp/uv-$target/uv" --version 2>/dev/null | cut -d' ' -f2)" != "$VA_PYTHON_UV_VERSION" ] ||
    [ "$("$tmp/uv-$target/uvx" --version 2>/dev/null | cut -d' ' -f1,2)" != "uvx $VA_PYTHON_UV_VERSION" ]; then
    echo "python: the uv $VA_PYTHON_UV_VERSION download does not hold uv $VA_PYTHON_UV_VERSION, not installed" >&2
    rm -rf "$tmp"
    return 1
  fi
  dir="$(p /usr/local/bin)"
  if ! mkdir -p "$dir" || ! write_atomic "$dir/uv" 0755 <"$tmp/uv-$target/uv" ||
    ! write_atomic "$dir/uvx" 0755 <"$tmp/uv-$target/uvx"; then
    echo "python: cannot install uv in $dir" >&2
    rm -rf "$tmp"
    return 1
  fi
  rm -rf "$tmp"
}

# python_uv <args...>: uv as python, never as root, with python's own environment only (env -i):
# nothing root exported reaches it. Its input is /dev/null, the firewall lock (fd 9) is closed, and
# it runs in a session of its own, away from root's terminal (setsid -w, as host_user_as).
python_uv() {
  (
    cd / && setsid -w runuser -u python -- env -i HOME=/home/python USER=python LOGNAME=python PATH="$HOST_USER_PATH" \
      LANG=C.UTF-8 /usr/local/bin/uv "$@" </dev/null 9>&-
  )
}

# python_venv_version: the Python of the app's .venv ("3.15", as uv writes it, or "3.15.3"), from
# its pyvenv.cfg, read by python itself: nothing from python's home runs, as root or as python. The
# file is python's, so only a version_info (uv) or version (Python's venv) made of digits and dots
# is printed, never anything else the file holds. Empty when there is none.
python_venv_version() {
  local cfg line key value info="" version=""
  # shellcheck disable=SC2016 # expanded by python's shell
  cfg="$(host_user_as python timeout 10 /bin/sh -c 'cd "$1" 2>/dev/null && [ -f .venv/pyvenv.cfg ] && head -c 4096 .venv/pyvenv.cfg' \
    sh "$(p /home/python/app)" </dev/null 2>/dev/null)" || cfg=""
  while IFS= read -r line; do
    [[ "$line" =~ ^[[:space:]]*(version_info|version)[[:space:]]*=[[:space:]]*([^[:space:]]+)[[:space:]]*$ ]] || continue
    key="${BASH_REMATCH[1]}" value="${BASH_REMATCH[2]}"
    [[ "$value" =~ ^[0-9]+\.[0-9]+(\.[0-9]+[A-Za-z0-9.+-]*)?$ ]] || continue
    if [ "$key" = version_info ]; then
      [ -n "$info" ] || info="$value"
    else
      [ -n "$version" ] || version="$value"
    fi
  done <<<"$cfg"
  [ -z "${info:-$version}" ] || printf '%s\n' "${info:-$version}"
}

# python_journal_persistent: the journal kept on disk, as Ubuntu's own systemd package sets it up, so
# journald writes the app's output to python's own journal file (it splits the journal by user only
# on disk, once it has flushed to it, which it marks in /run/systemd/journal/flushed). Nothing when
# /var/log/journal is there and journald has flushed to it; else the directory is set up and
# journald told to flush.
python_journal_persistent() {
  if [ -d "$(p /var/log/journal)" ] && [ -e "$(p /run/systemd/journal/flushed)" ]; then
    return 0
  fi
  mkdir -p "$(p /var/log/journal)" || return 1
  systemd-tmpfiles --create --prefix /var/log/journal || return 1
  journalctl --flush || true
}

# python_write_unit: app.service, the customer's app as python (see the top of this file).
python_write_unit() {
  mkdir -p "$(p /etc/systemd/system)" || return 1
  write_atomic "$(p /etc/systemd/system/app.service)" 0644 <<'EOF'
# Managed by vps-apps (rc update writes it again): your Python app, run as the user python from
# /home/python/app by /home/python/start.sh, which is yours to change. Its output goes to the
# journal: journalctl -u app.
[Unit]
Description=Your Python app (/home/python/app, started by /home/python/start.sh)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=exec
User=python
Group=python
WorkingDirectory=/home/python/app
Environment=PORT=8000
Environment=PYTHONUNBUFFERED=1
ExecStart=/home/python/start.sh
Restart=on-failure
RestartSec=2
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=/home/python
ProtectHome=tmpfs
BindPaths=/home/python
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
LockPersonality=yes
RestrictRealtime=yes
LimitCORE=0
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
}

# python_write_uv_config: uv's settings for every user, /etc/uv/uv.toml (root's, 0644): only the
# Pythons uv manages, never Ubuntu's (see the top of this file).
python_write_uv_config() {
  mkdir -p "$(p /etc/uv)" || return 1
  printf 'python-preference = "only-managed"\n' | write_atomic "$(p /etc/uv/uv.toml)" 0644
}

# python_write_polkit: the rule that lets python start, stop and restart app.service and nothing else.
python_write_polkit() {
  mkdir -p "$(p /etc/polkit-1/rules.d)" || return 1
  write_atomic "$(p /etc/polkit-1/rules.d/50-vps-apps-python.rules)" 0644 <"$VA_APP_DIR/50-vps-apps-python.rules"
}

# python_answers_loopback: the app answers on its port on this server.
python_answers_loopback() {
  curl -fsS -o /dev/null --max-time 10 "http://127.0.0.1:$VA_PYTHON_PORT/"
}

app_prepare() {
  local data
  data="$(app_data_dir)"
  mkdir -p "$data" || return 1
  if [ ! -f "$data/.env" ]; then
    printf 'PORT=%s\n' "$VA_PYTHON_PORT" | write_atomic "$data/.env" 0644 || return 1
  fi
  apt_safe update || return 1
  apt_safe install git polkitd || return 1
  python_install_uv || return 1
  python_write_uv_config || return 1
  python_journal_persistent || return 1
  host_user_make python Python-apps || return 1
  host_user_safe python || return 1
  host_user_keys_setup python || return 1
  host_user_write_tree python app "$VA_APP_DIR/starter" .python-version index.html main.py pyproject.toml uv.lock || return 1
  host_user_write_once python start.sh 0700 <"$VA_APP_DIR/start.sh"
}

# app_up_setup: the starter's Python and dependencies installed by python (uv sync --frozen, from its
# lock), then app.service and the polkit rule, the unit enabled and started, the starter answering on
# loopback within VA_PYTHON_WAIT seconds (60). Then the unit that keeps the host app on the web
# network.
app_up_setup() {
  local deadline
  if ! python_uv --directory /home/python/app sync --frozen; then
    log "python: uv sync in /home/python/app failed"
    return 1
  fi
  python_write_unit || return 1
  python_write_polkit || return 1
  systemctl daemon-reload || return 1
  systemctl enable app.service || return 1
  systemctl start app.service || return 1
  deadline=$((SECONDS + ${VA_PYTHON_WAIT:-60}))
  until python_answers_loopback; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "python: the starter app does not answer on 127.0.0.1:$VA_PYTHON_PORT"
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

# app_expose: once python is still as it was made and the app answers on loopback, the firewall lets
# the web network in on 8000 and the proxy serves the server's name from it. A failure takes the rule
# out again and shows the failed page.
app_expose() {
  local data
  data="$(app_data_dir)"
  if ! host_user_safe python; then
    log "python: the user python is not as it was made, not exposed"
    return 1
  fi
  if ! python_answers_loopback; then
    log "python: the app does not answer on 127.0.0.1:$VA_PYTHON_PORT, not exposed"
    return 1
  fi
  if ! host_app_sync "$VA_PYTHON_PORT" || ! : >"$data/exposed" || ! set_site_mode app; then
    log "python: exposing the app failed"
    rm -f "$data/exposed"
    host_app_remove || true
    set_site_mode failed || true
    return 1
  fi
}

# app_ready_check: the starter's page over HTTPS on the server's name, and port 8000 closed to
# everyone but the web network in the rules the kernel has loaded.
app_ready_check() {
  local page
  page="$(curl -fsS --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/")" || return 1
  grep -qF 'Your Python server is ready' <<<"$page" || return 1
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

# app_restart: rc restart restarts app.service; rc then waits for the app's answer.
app_restart() {
  if ! systemctl restart app.service; then
    echo "rc restart: app.service did not start again; journalctl -u app shows why" >&2
    return 1
  fi
}

# app_logs: app.service's journal, the last 200 lines first, then followed. There is one app, so no
# name is taken.
app_logs() {
  if [ "$#" -gt 0 ]; then
    echo "rc logs: a Python server runs one app, app.service, so rc logs takes no name" >&2
    return 2
  fi
  journalctl -u app.service -n 200 -f
}

# app_status: the Python of the app's .venv (from its pyvenv.cfg, read by python), uv's version, then
# app.service's state.
app_status() {
  local py uv
  py="$(python_venv_version)"
  uv="$(python_uv_version)"
  if [ -n "$py" ]; then
    echo "Python $py (/home/python/app/.venv), uv ${uv:-not installed}"
  else
    echo "No virtual environment in /home/python/app/.venv yet (uv sync makes it), uv ${uv:-not installed}"
  fi
  systemctl --no-pager --lines=0 status app.service || true
}

# app_update_host: what this code keeps on the host, written again: app.service, uv's settings, the
# polkit rule, the sync unit and its timer, the units that keep root's SSH keys in python's
# authorized_keys (and that block synced, by python: a failure there is reported and the update goes
# on); then the host app synced with the web network. A running app.service is restarted when its
# unit changed, so the new settings apply. Nothing else in python's home is touched.
app_update_host() {
  local unit before="" after=""
  unit="$(p /etc/systemd/system/app.service)"
  [ ! -f "$unit" ] || before="$(sha256sum <"$unit")"
  python_write_unit || return 1
  after="$(sha256sum <"$unit")"
  python_write_uv_config || return 1
  python_write_polkit || return 1
  systemctl daemon-reload || return 1
  if [ "$before" != "$after" ]; then
    echo "app.service has new settings: restarting your app on them"
    systemctl try-restart app.service || return 1
  fi
  host_user_keys_setup python bounded || echo "rc update: root's SSH keys were not synced to python (see above); the update goes on" >&2
  host_app_install_units || return 1
  host_app_sync
}

# app_self_update: rc update's update: uv to VA_PYTHON_UV_VERSION. The app, its .venv and the Pythons
# uv installed for python are never touched, and the app is not restarted: uv is not part of it.
app_self_update() {
  local before after
  before="$(python_uv_version)"
  python_install_uv || return 1
  after="$(python_uv_version)"
  if [ "$before" = "$after" ]; then
    echo "uv $after is up to date"
  else
    echo "uv ${before:-none} -> $after"
  fi
}
