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
#     system calls (page_auth_service_unit). It takes the socket from systemd on fd 3. The one host
#     path it may write is its own state directory, /var/lib/vps-apps-auth (0700), for one note:
#     that root has had a password hash, after which it never takes the install password again.
#   - The service's own code is a copy of auth.py in /usr/local/lib/vps-apps-auth (root:root, the
#     directory 0755, the file 0644), never the checkout: /opt/vps-apps and every
#     /opt/vps-apps/<commit> are root's alone (0700, made by the recipe's bootstrap under umask 077),
#     so the service's user could not even open a file there. The code is public; only its integrity
#     matters, and only root can write it.
#   - /etc/vps-apps-auth/install.hash (root:vps-apps-auth 0640, in a root:vps-apps-auth 0750
#     directory): the install password's hash, the page's password only on a server whose root has
#     no password hash at all (auth.py says why). It is outside /etc/vps-apps for the same reason as
#     the code: that directory is root's alone (0700).
#
# What the page container reads needs no such care: Docker (root) makes its bind mounts, so the
# page's user never walks /opt/vps-apps or /opt/vps-apps-data on the host. Inside the container it
# opens the mounted file itself (0644 from the tarball, under directories Docker makes 0755) and the
# mounted directories (the key's root:vps-apps-page 0750, the status 0755, the socket's
# root:vps-apps-page 0750), which its uid and gid can read.

VA_PAGE_USER="vps-apps-page"
VA_AUTH_USER="vps-apps-auth"
VA_AUTH_UNIT="vps-apps-auth"
VA_PAGE_COMMON="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Where the service runs its code from, on the host (see above).
VA_AUTH_CODE_DIR="/usr/local/lib/vps-apps-auth"
# The page's image: it needs only Python's standard library. 3.14 is the current Python series
# (bugfix releases until October 2027, security fixes until 2030), so rc update follows its patch
# releases and stays on 3.14 (https://devguide.python.org/versions/).
# shellcheck disable=SC2034 # read by the apps that source this file
VA_PAGE_IMAGE_REF="python:3.14-alpine"
# The longest install password the hash takes, in bytes (auth.py, MAX_PASSWORD): libxcrypt refuses
# 512 bytes or more.
VA_PAGE_MAX_PASSWORD=511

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
  p /etc/vps-apps-auth
}

# page_auth_code: the service's copy of auth.py, on the host.
page_auth_code() {
  p "$VA_AUTH_CODE_DIR/auth.py"
}

# page_install_file <dest> <mode> <owner>: stdin as <dest>, through a temporary file in the same
# directory that gets its owner and mode before the rename, so a cut at any point leaves either the
# old file or the new one, each readable by whom it is for. A file that already has this content
# is kept; its owner and mode are set again, which repairs one a cut left wrong. PAGE_CHANGED=yes
# when the content changed.
page_install_file() {
  local dest="$1" tmp
  tmp="$(mktemp "$(dirname "$dest")/.new.XXXXXX")" || return 1
  if ! cat >"$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if [ -f "$dest" ] && cmp -s "$tmp" "$dest"; then
    rm -f "$tmp"
    chown "$3" "$dest" && chmod "$2" "$dest"
    return
  fi
  if ! { chown "$3" "$tmp" && chmod "$2" "$tmp" && mv -f "$tmp" "$dest"; }; then
    rm -f "$tmp"
    return 1
  fi
  PAGE_CHANGED=yes
}

# page_auth_socket_unit: the socket unit, on stdout. systemd.socket(5): SocketUser= and SocketGroup=
# own the socket file, SocketMode= sets its mode, Backlog= is the most connections that wait for the
# service, which answers one after another (the page itself takes at most 16 requests at once)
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
Backlog=16
RemoveOnStop=yes

[Install]
WantedBy=sockets.target
UNIT
}

# page_auth_service_unit: the service unit, on stdout. Each line of hardening is in systemd.exec(5)
# (https://www.freedesktop.org/software/systemd/man/latest/systemd.exec.html). PrivateNetwork=yes
# leaves the process no network device; a unix socket in the file system still works, and this one
# comes from systemd anyway. ProtectSystem=strict makes the host's file system read-only for it but
# its state directory, /var/lib/vps-apps-auth (StateDirectory=, which systemd makes and gives to the
# service's user, 0700), where it notes once that root has had a password hash (auth.py, SEEN). The
# system call filter is systemd's own set for services, without the
# privileged and resource ones. -S keeps Python from loading site packages or sitecustomize; auth.py
# needs the standard library alone. /etc is not narrowed to the files it reads
# (TemporaryFileSystem=/etc with BindReadOnlyPaths=/etc/shadow): passwd, chpasswd and usermod replace
# /etc/shadow by a rename, and a file bound in keeps the old one, so a changed or locked root password
# would not apply until a restart. What the group shadow can read besides /etc/shadow is /etc/gshadow
# (group passwords, which Ubuntu leaves unset) and the backup /etc/shadow-. The code runs
# from its own copy (page_auth_code), never from /opt/vps-apps, which the service's user cannot
# read. MemoryMax leaves room for a root hash with a high yescrypt cost, whose check takes far more
# memory than the default's.
#
# Restarts: a crash restarts it after 2 seconds, so a passing failure heals by itself. A failure that
# comes back on every start (code it cannot read, a broken library) stops after 5 starts within 60
# seconds (systemd.unit(5), StartLimitIntervalSec= and StartLimitBurst=) instead of looping for
# ever: the service and its socket are then failed, the page says the password check is not
# available, and the journal keeps the reason. The install and rc update clear that state when they
# set the service up (page_auth_prepare), and so does a reboot.
page_auth_service_unit() {
  cat <<UNIT
[Unit]
Description=vps-apps: the server page's password check
Requires=$VA_AUTH_UNIT.socket
After=$VA_AUTH_UNIT.socket
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
ExecStart=/usr/bin/python3 -I -S -B $VA_AUTH_CODE_DIR/auth.py serve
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
StateDirectory=vps-apps-auth
StateDirectoryMode=0700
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
MemoryMax=256M
TasksMax=4
LimitNOFILE=64
UNIT
}

# page_auth_prepare: the page's user, the password check's user, its directories, its code, its
# units, and the socket listening. Run by the install and by rc update. Every file is written again
# with its owner and mode (page_install_file), so a run repairs whatever an earlier one left. When
# the code or a unit changed, the service is stopped and its socket restarted, so the next check
# runs this code (that forgets every lock and ends every page session at its next check: auth.py);
# when nothing changed, a running service is left alone. A failed state from an earlier run (the
# start limit) is cleared first. Every step checks its result, since callers run it inside a
# condition, where errexit is off.
page_auth_prepare() {
  local uid gid run unit_dir tmpfiles code_dir
  page_ensure_user "$VA_PAGE_USER" --no-create-home --home-dir /nonexistent || return 1
  page_ensure_user "$VA_AUTH_USER" --no-create-home --home-dir /nonexistent || return 1
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  [[ "$uid" =~ ^[0-9]+$ && "$gid" =~ ^[0-9]+$ ]] || return 1
  run="$(p /run/vps-apps-auth)"
  code_dir="$(dirname "$(page_auth_code)")"
  if ! { mkdir -p "$run" "$(page_auth_dir)" "$code_dir" && chown "root:$VA_PAGE_USER" "$run" &&
    chmod 0750 "$run" && chown "root:$VA_AUTH_USER" "$(page_auth_dir)" && chmod 0750 "$(page_auth_dir)" &&
    chown root:root "$code_dir" && chmod 0755 "$code_dir"; }; then
    log "page: cannot make the password check's directories"
    return 1
  fi
  tmpfiles="$(p /etc/tmpfiles.d)"
  unit_dir="$(p /etc/systemd/system)"
  mkdir -p "$tmpfiles" "$unit_dir" || return 1
  PAGE_CHANGED=no
  page_install_file "$(page_auth_code)" 0644 root:root <"$VA_PAGE_COMMON/auth.py" || return 1
  page_install_file "$tmpfiles/vps-apps-auth.conf" 0644 root:root <<CONF || return 1
# vps-apps: the directory of the server page's password check socket, for the page's user and root.
d /run/vps-apps-auth 0750 root $VA_PAGE_USER -
CONF
  page_install_file "$unit_dir/$VA_AUTH_UNIT.socket" 0644 root:root < <(page_auth_socket_unit) || return 1
  page_install_file "$unit_dir/$VA_AUTH_UNIT.service" 0644 root:root < <(page_auth_service_unit) || return 1
  page_prune_install_hash || return 1
  systemctl daemon-reload || return 1
  systemctl reset-failed "$VA_AUTH_UNIT.socket" "$VA_AUTH_UNIT.service" >/dev/null 2>&1 || true
  systemctl enable --now "$VA_AUTH_UNIT.socket" || return 1
  if [ "$PAGE_CHANGED" = yes ]; then
    systemctl stop "$VA_AUTH_UNIT.socket" "$VA_AUTH_UNIT.service" || return 1
    systemctl start "$VA_AUTH_UNIT.socket" || return 1
  fi
}

# page_password_ok <file>: the install password can be hashed for the page: 1 to 511 bytes
# (VA_PAGE_MAX_PASSWORD), none of them NUL, CR or LF. Every order-form password passes.
page_password_ok() {
  local size
  size="$(wc -c <"$1")" || return 1
  [ "$size" -ge 1 ] && [ "$size" -le "$VA_PAGE_MAX_PASSWORD" ] || return 1
  [ "$(LC_ALL=C tr -d '\000\r\n' <"$1" | wc -c)" -eq "$size" ]
}

# page_write_install_hash <hash>: the hash into /etc/vps-apps-auth/install.hash, root:vps-apps-auth
# 0640, replaced atomically with its owner and mode set before the rename (page_install_file).
page_write_install_hash() {
  [[ "$1" =~ ^\$[0-9a-z]+\$[./A-Za-z0-9\$=,]+$ ]] || return 1
  printf '%s\n' "$1" | page_install_file "$(page_auth_dir)/install.hash" 0640 "root:$VA_AUTH_USER"
}

# page_root_state: root's password as the password check sees it (auth.py root-state): usable,
# none (no hash at all), locked, expired or unreadable.
page_root_state() {
  python3 -I -B "$VA_PAGE_COMMON/auth.py" root-state --shadow "$(p /etc/shadow)" 2>/dev/null || echo unreadable
}

# page_fallback_wanted: the install password's hash is kept only while root has no password hash
# at all, the one case where the password check uses it. When root has one (or it cannot be told),
# no fallback is written, and one an earlier run left is removed (page_prune_install_hash). A root
# password removed before that run does not bring the old install password back either: once the
# password check has seen a root hash, it takes the install password no more (auth.py, SEEN).
page_fallback_wanted() {
  [ "$(page_root_state)" = none ]
}

# page_prune_install_hash: the install password's hash removed when it is not wanted
# (page_fallback_wanted); kept, with its owner and mode repaired, when it is.
page_prune_install_hash() {
  local f
  f="$(page_auth_dir)/install.hash"
  [ -e "$f" ] || return 0
  if ! page_fallback_wanted; then
    rm -f "$f" || return 1
    log "page: root has a password hash, so the install password's hash for the page was removed"
    return 0
  fi
  chown "root:$VA_AUTH_USER" "$f" && chmod 0640 "$f"
}

# page_set_install_password <password-file>: the install password's hash, made by auth.py hash
# (yescrypt, the password on its stdin) and written for the password check, only on a server whose
# root has no password hash at all (page_fallback_wanted). A password the hash cannot take is
# logged and leaves no hash: the page then takes the root password only.
page_set_install_password() {
  local hash
  if ! page_fallback_wanted; then
    log "page: root has a password hash, so the page takes the server's root password and no install password is kept"
    rm -f "$(page_auth_dir)/install.hash"
    return 0
  fi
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

# page_auth_answers: the password check answers on its socket (a ping, which checks no password),
# within VA_PAGE_PING_TIMEOUT seconds (10).
page_auth_answers() {
  python3 -I -B "$VA_PAGE_COMMON/auth.py" ping --socket "$(p /run/vps-apps-auth/auth.sock)" \
    --timeout "${VA_PAGE_PING_TIMEOUT:-10}" >/dev/null 2>&1
}

# page_auth_ready: the password check answers a ping within VA_PAGE_AUTH_WAIT seconds (20). The
# apps call it first in app_expose, so a service that cannot start fails the install in seconds,
# with the reason in the install log, instead of after every retry of the page's own check. A
# service that fails on every start hits its start limit within about 10 seconds
# (page_auth_service_unit): the wait ends there, since systemd then starts it no more. The reason
# logged is the service's own last error line, not systemd's.
page_auth_ready() {
  local deadline state reason
  deadline=$((SECONDS + ${VA_PAGE_AUTH_WAIT:-20}))
  while :; do
    VA_PAGE_PING_TIMEOUT=5 page_auth_answers && return 0
    [ "$SECONDS" -lt "$deadline" ] || break
    ! systemctl is-failed --quiet "$VA_AUTH_UNIT.service" || break
    sleep 1
  done
  state="$(systemctl show -p ActiveState -p SubState -p Result --value "$VA_AUTH_UNIT.service" 2>/dev/null | paste -sd ' ')"
  reason="$(journalctl -u "$VA_AUTH_UNIT.service" -n 50 -o cat --no-pager 2>/dev/null |
    grep -vE '^(vps-apps-auth\.service: |Started |Starting |Stopped |Stopping |Failed to start )' |
    grep -iE 'error|denied|cannot|can.t|no such' | tail -n 1 | head -c 300)"
  log "page: the password check does not answer on /run/vps-apps-auth/auth.sock (vps-apps-auth.service: ${state:-unknown})${reason:+, its journal says: $reason}; see journalctl -u vps-apps-auth"
  return 1
}

# The two answers a page without a session gives, wherever they are asked: <prefix>/ sends to
# <prefix>/login (303, no content), and <prefix>/login is the form with the password field, or, on a
# page that no longer takes the root password (Hermes Agent's, once its Webapp was served: it opens
# with a link from rc hermes page), the closed login: its section and no form at all.
# page_closed_answer <head-of-/> <body-of-login> <prefix>: both as the login enforces them.
page_closed_answer() {
  local head="$1" login="$2" prefix="$3"
  [[ "$head" =~ ^HTTP/[0-9.]+\ 303[[:space:]] ]] || return 1
  grep -qi "^location: $prefix/login"$'\r'"\?$" <<<"$head" || return 1
  if [[ "$login" == *'id="root-login-closed"'* ]]; then
    [[ "$login" != *"<form"* ]]
    return
  fi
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
