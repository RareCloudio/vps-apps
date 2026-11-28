#!/usr/bin/env bash
# The host side of the server page, shared by the apps that serve a page of their own (ghrunner,
# glrunner, qdrant): the page's user, the password check service (auth.py) and its units, the
# install password's hash, and the checks that the login is enforced. Sourced by those apps' app.sh,
# never executed. This directory is not an app: install.sh and rc load apps/<slug>/app.sh only for a
# slug on their allowlist, and "_page-common" can never be one.
#
# The login: the page (pagelib.py) asks auth.py, over the unix socket /run/vps-apps-auth/auth.sock,
# whether a password is the server's root password. In order, the pieces that keep it safe:
#   - vps-apps-auth.socket: systemd (root) makes the socket, owned vps-apps-auth:vps-apps-page, mode
#     0660, in /run/vps-apps-auth (root:vps-apps-page 0750), so only the page's user and root can
#     connect. The page container gets that directory mounted read-only.
#   - vps-apps-auth.service: auth.py as the system user vps-apps-auth, with the group shadow added
#     for that process only (SupplementaryGroups=), so it can read /etc/shadow (root:shadow 0640),
#     and nothing more: no network at all, no capabilities, a read-only file system, a narrow set of
#     system calls (page_auth_units). It takes the socket from systemd on fd 3.
#   - /etc/vps-apps/auth/install.hash (root:vps-apps-auth 0640): the install password's hash, the
#     page's password only on a server whose root has no usable password (auth.py says why).

VA_PAGE_USER="vps-apps-page"
VA_AUTH_USER="vps-apps-auth"
VA_AUTH_UNIT="vps-apps-auth"
VA_PAGE_COMMON="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The page's image: it needs only Python's standard library. 3.14 is the current Python series
# (bugfix releases until October 2027, security fixes until 2030), so rc update follows its patch
# releases and stays on 3.14 (https://devguide.python.org/versions/).
# shellcheck disable=SC2034 # read by the apps that source this file
VA_PAGE_IMAGE_REF="python:3.14-alpine"
# The longest install password the hash takes, in bytes (auth.py, MAX_PASSWORD).
VA_PAGE_MAX_PASSWORD=1024

# page_ensure_user <name> [useradd args...]: a system user and its own group, made once. Nobody logs
# in as it.
page_ensure_user() {
  local name="$1"
  shift
  id -u "$name" >/dev/null 2>&1 && return 0
  useradd --system --user-group --shell /usr/sbin/nologin "$@" "$name"
}

# page_auth_dir: where the install password's hash is kept.
page_auth_dir() {
  p /etc/vps-apps/auth
}

# page_auth_socket_unit: the socket unit, on stdout. systemd.socket(5): SocketUser= and SocketGroup=
# own the socket file, SocketMode= sets its mode
# (https://www.freedesktop.org/software/systemd/man/latest/systemd.socket.html).
page_auth_socket_unit() {
  cat <<UNIT
[Unit]
Description=vps-apps: the server page's password check (its socket)

[Socket]
ListenStream=/run/vps-apps-auth/auth.sock
SocketUser=$VA_AUTH_USER
SocketGroup=$VA_PAGE_USER
SocketMode=0660
RemoveOnStop=yes

[Install]
WantedBy=sockets.target
UNIT
}

# page_auth_service_unit: the service unit, on stdout. Each line of hardening is in systemd.exec(5)
# (https://www.freedesktop.org/software/systemd/man/latest/systemd.exec.html). PrivateNetwork=yes
# leaves the process no network device; a unix socket in the file system still works, and this one
# comes from systemd anyway. ProtectSystem=strict makes the whole file system read-only for it (it
# writes nothing), and the system call filter is systemd's own set for services, without the
# privileged and resource ones.
page_auth_service_unit() {
  cat <<UNIT
[Unit]
Description=vps-apps: the server page's password check
Requires=$VA_AUTH_UNIT.socket
After=$VA_AUTH_UNIT.socket

[Service]
ExecStart=/usr/bin/python3 -I -B /opt/vps-apps/current/apps/_page-common/auth.py serve
User=$VA_AUTH_USER
Group=$VA_AUTH_USER
SupplementaryGroups=shadow
Restart=always
RestartSec=2
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=
AmbientCapabilities=
PrivateNetwork=yes
RestrictAddressFamilies=AF_UNIX
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
PrivateIPC=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
ProtectProc=invisible
ProcSubset=pid
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
RemoveIPC=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallFilter=~@privileged @resources
SystemCallErrorNumber=EPERM
MemoryMax=64M
TasksMax=4
LimitNOFILE=64
UNIT
}

# page_auth_prepare: the page's user, the password check's user, its directories, its units, and
# the socket listening. Rewritten whole on every run, and a service already running is restarted, so
# it runs the code this run installed (a restart forgets every lock: auth.py). Every step checks its
# result, since callers run it inside a condition, where errexit is off.
page_auth_prepare() {
  local uid gid run unit_dir tmpfiles
  page_ensure_user "$VA_PAGE_USER" --no-create-home --home-dir /nonexistent || return 1
  page_ensure_user "$VA_AUTH_USER" --no-create-home --home-dir /nonexistent || return 1
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  [[ "$uid" =~ ^[0-9]+$ && "$gid" =~ ^[0-9]+$ ]] || return 1
  run="$(p /run/vps-apps-auth)"
  if ! { mkdir -p "$run" "$(page_auth_dir)" && chown "root:$VA_PAGE_USER" "$run" && chmod 0750 "$run" &&
    chown "root:$VA_AUTH_USER" "$(page_auth_dir)" && chmod 0750 "$(page_auth_dir)"; }; then
    log "page: cannot make the password check's directories"
    return 1
  fi
  tmpfiles="$(p /etc/tmpfiles.d)"
  unit_dir="$(p /etc/systemd/system)"
  mkdir -p "$tmpfiles" "$unit_dir" || return 1
  write_atomic "$tmpfiles/vps-apps-auth.conf" 0644 <<CONF || return 1
# vps-apps: the directory of the server page's password check socket, for the page's user and root.
d /run/vps-apps-auth 0750 root $VA_PAGE_USER -
CONF
  page_auth_socket_unit | write_atomic "$unit_dir/$VA_AUTH_UNIT.socket" 0644 || return 1
  page_auth_service_unit | write_atomic "$unit_dir/$VA_AUTH_UNIT.service" 0644 || return 1
  systemctl daemon-reload || return 1
  systemctl enable --now "$VA_AUTH_UNIT.socket" || return 1
  systemctl try-restart "$VA_AUTH_UNIT.service" || return 1
}

# page_password_ok <file>: the install password can be hashed for the page: 1 to 1024 bytes, none
# of them NUL, CR or LF. Every order-form password passes.
page_password_ok() {
  local size
  size="$(wc -c <"$1")" || return 1
  [ "$size" -ge 1 ] && [ "$size" -le "$VA_PAGE_MAX_PASSWORD" ] || return 1
  [ "$(LC_ALL=C tr -d '\000\r\n' <"$1" | wc -c)" -eq "$size" ]
}

# page_write_install_hash <hash>: the hash into /etc/vps-apps/auth/install.hash, root:vps-apps-auth
# 0640, replaced atomically.
page_write_install_hash() {
  local f
  [[ "$1" =~ ^\$[0-9a-z]+\$[./A-Za-z0-9\$=,]+$ ]] || return 1
  f="$(page_auth_dir)/install.hash"
  printf '%s\n' "$1" | write_atomic "$f" 0640 || return 1
  chown "root:$VA_AUTH_USER" "$f"
}

# page_set_install_password <password-file>: the install password's hash, made by auth.py hash
# (yescrypt, the password on its stdin) and written for the password check. A password the hash
# cannot take is logged and leaves no hash: the page then takes the root password only.
page_set_install_password() {
  local hash
  if ! page_password_ok "$1"; then
    log "page: the install password cannot be used for the page login; the page takes the server's root password only"
    rm -f "$(page_auth_dir)/install.hash"
    return 0
  fi
  if ! hash="$(python3 -I -B "$VA_PAGE_COMMON/auth.py" hash <"$1")"; then
    log "page: hashing the install password failed"
    return 1
  fi
  page_write_install_hash "$hash"
}

# page_retry <command...>: 0 as soon as the command succeeds, within VA_PAGE_CHECK_TRIES tries (30)
# VA_PAGE_CHECK_INTERVAL seconds apart (2): a container just started, or the proxy reading new
# labels, takes a moment.
page_retry() {
  local i
  for ((i = 1; i <= ${VA_PAGE_CHECK_TRIES:-30}; i++)); do
    "$@" && return 0
    [ "$i" -eq "${VA_PAGE_CHECK_TRIES:-30}" ] || sleep "${VA_PAGE_CHECK_INTERVAL:-2}"
  done
  return 1
}

# page_auth_answers: the password check answers on its socket (a ping, which checks no password).
page_auth_answers() {
  python3 -I -B "$VA_PAGE_COMMON/auth.py" ping --socket "$(p /run/vps-apps-auth/auth.sock)" >/dev/null 2>&1
}

# The two answers a page without a session gives, wherever they are asked: <prefix>/ sends to
# <prefix>/login (303, no content), and <prefix>/login is the form with the password field.
# page_closed_answer <head-of-/> <body-of-login> <prefix>: both as the login enforces them.
page_closed_answer() {
  local head="$1" login="$2" prefix="$3"
  [[ "$head" =~ ^HTTP/[0-9.]+\ 303[[:space:]] ]] || return 1
  grep -qi "^location: $prefix/login"$'\r'"\?$" <<<"$head" || return 1
  [[ "$login" == *'name="password"'* && "$login" == *"action=\"$prefix/login\""* ]]
}

# page_login_enforced_inside <exec-fn> <prefix>: in the page's own container (setup state, before
# any proxy can reach it), a request without a session gets the login and nothing else, and the
# password check answers. <exec-fn> runs a command in the page container, where the page listens on
# VA_PAGE_PORT (8080).
page_login_enforced_inside() {
  local out head login
  # shellcheck disable=SC2016 # a Python program, not shell
  out="$("$1" python3 -I -c '
import http.client, sys
p, port = sys.argv[1], int(sys.argv[2])
c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
c.request("GET", p + "/")
r = c.getresponse()
r.read()
print("HTTP/1.1 %d x" % r.status)
print("Location: %s" % (r.getheader("Location") or ""))
print("")
c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
c.request("GET", p + "/login")
r = c.getresponse()
sys.stdout.write(r.read().decode("utf-8", "replace") if r.status == 200 else "")
' "$2" "${VA_PAGE_PORT:-8080}" </dev/null 2>/dev/null)" || return 1
  head="${out%%$'\n\n'*}"
  login="${out#*$'\n\n'}"
  page_closed_answer "$head"$'\n' "$login" "$2" || return 1
  page_auth_answers
}

# page_login_enforced_https <prefix>: the same over HTTPS on the server's own name, with a valid
# certificate, as a visitor sees it. The bodies are captured first: a pipe into a reader can fail
# curl under pipefail.
page_login_enforced_https() {
  local head login
  head="$(curl -sS -o /dev/null -D - --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST$1/")" || return 1
  login="$(curl -fsS --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST$1/login")" || return 1
  page_closed_answer "$head" "$login" "$1" || return 1
  page_auth_answers
}
