#!/usr/bin/env bats
# The shared server page (apps/_page-common): the password check service (auth.py) and the page
# library (pagelib.py). Their unit tests are Python (tests/py), run here one test class at a time so
# a failure names its class. They need python3 and libcrypt, which CI's Ubuntu 24.04 has.
load test_helper

setup() {
  ROOT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  command -v python3 >/dev/null || skip "no python3 on this machine"
}

# py_class <module> <class>: the unittest class, quiet unless it fails.
py_class() {
  run python3 -B -m unittest "$1.$2"
  if [ "$status" -ne 0 ]; then
    printf '%s\n' "$output"
  fi
  [ "$status" -eq 0 ]
}

py() {
  cd "$ROOT_DIR/tests/py"
  py_class "$@"
}

@test "auth.py: the root password opens; no hash at all falls back to the install password, a locked or expired one opens nothing" {
  py test_auth TheCheck
}

@test "auth.py: five failures lock an address, each further one doubles the lock up to an hour" {
  py test_auth TheLockout
}

@test "auth.py: the global brake climbs to one check every 30 seconds, answers busy at once, one address alone cannot turn it on" {
  py test_auth TheGlobalBrake
}

@test "auth.py: malformed requests are errors, and the log has the address and the result only" {
  py test_auth TheProtocol
}

@test "auth.py: the accept loop survives oversized, stalled and closed clients, and drops a check whose client hung up" {
  py test_auth TheSocket
}

@test "auth.py: a login's fingerprint names the hash that opened it, and the session op says when it changed" {
  py test_auth TheFingerprint
}

@test "auth.py: hash reads stdin, serve and ping work on a socket path" {
  py test_auth TheCommandLine
}

@test "pagelib.py: every route but the login and healthz needs a session; the login asks auth.py" {
  py test_pagelib TheLogin
}

@test "pagelib.py: the login form and every logged-in form need their CSRF value and this origin" {
  py test_pagelib TheCsrf
}

@test "pagelib.py: a session ends after 30 idle minutes, after 12 hours, or at Log out" {
  py test_pagelib TheSession
}

@test "pagelib.py: a page under a path prefix keeps every route under it" {
  py test_pagelib UnderAPrefix
}

@test "pagelib.py: a stalled client does not hold the page, and past the client limit it recovers" {
  py test_pagelib TheServer
}

@test "pagelib.py: one odd cookie from a parent domain does not break the login" {
  py test_pagelib TheCookies
}

@test "pagelib.py: a session ends at its next check once root's password changed or the check restarted" {
  py test_pagelib TheSessionCheck
}

@test "pagelib.py: busy, expired and unavailable answers say what to do" {
  py test_pagelib TheAnswers
}

@test "pagelib.py: a body that trickles is cut off at one deadline for the whole request" {
  py test_pagelib TheBodyDeadline
}

# --- page.sh, the host side ------------------------------------------------------------------------

# with_page_sh: page.sh sourced over the libraries, with users, ownership and systemctl faked as in
# the app tests (every user has the test's own uid and gid).
with_page_sh() {
  # shellcheck source=../lib/common.sh
  . "$ROOT_DIR/lib/common.sh"
  # shellcheck source=../apps/_page-common/page.sh
  . "$ROOT_DIR/apps/_page-common/page.sh"
  USERS="$BATS_TEST_TMPDIR/users"
  mkdir -p "$USERS"
  useradd() {
    printf 'useradd %s\n' "$*" >>"$STUB_TMP/calls.log"
    : >"$USERS/${*: -1}"
  }
  chown() { printf 'chown %s\n' "$*" >>"$STUB_TMP/calls.log"; }
  id() {
    if [ "$#" -eq 2 ] && { [ "$1" = -u ] || [ "$1" = -g ]; }; then
      [ -e "$USERS/$2" ] || return 1
      command id "$1"
      return 0
    fi
    command id "$@"
  }
}

@test "page.sh: the socket is the page user's and root's only, made by systemd, listening at boot" {
  with_page_sh
  page_auth_prepare
  sock="$(p /etc/systemd/system/vps-apps-auth.socket)"
  grep -qxF 'ListenStream=/run/vps-apps-auth/auth.sock' "$sock"
  grep -qxF 'SocketUser=vps-apps-auth' "$sock"
  grep -qxF 'SocketGroup=vps-apps-page' "$sock"
  grep -qxF 'SocketMode=0660' "$sock"
  grep -qxF 'Backlog=16' "$sock"
  grep -qxF 'WantedBy=sockets.target' "$sock"
  [ "$(stat -c %a "$(p /run/vps-apps-auth)")" = 750 ]
  grep -qxF "chown root:vps-apps-page $(p /run/vps-apps-auth)" "$STUB_TMP/calls.log"
  grep -qxF 'd /run/vps-apps-auth 0750 root vps-apps-page -' "$(p /etc/tmpfiles.d/vps-apps-auth.conf)"
  [ "$(stat -c %a "$(p /etc/vps-apps-auth)")" = 750 ]
  grep -qxF "chown root:vps-apps-auth $(p /etc/vps-apps-auth)" "$STUB_TMP/calls.log"
  grep -qxF 'daemon-reload' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-auth.socket' "$STUB_TMP/systemctl.log"
  # A failed state from an earlier run is cleared, and the new code and units take over: the
  # socket and the service are stopped, and the socket started again.
  grep -qxF 'reset-failed vps-apps-auth.socket vps-apps-auth.service' "$STUB_TMP/systemctl.log"
  grep -qxF 'stop vps-apps-auth.socket vps-apps-auth.service' "$STUB_TMP/systemctl.log"
  grep -qxF 'start vps-apps-auth.socket' "$STUB_TMP/systemctl.log"
  grep -qxF 'useradd --system --user-group --shell /usr/sbin/nologin --no-create-home --home-dir /nonexistent vps-apps-auth' "$STUB_TMP/calls.log"
}

@test "page.sh: the service runs auth.py as vps-apps-auth with the shadow group, no network, no capabilities, its state directory alone writable" {
  with_page_sh
  page_auth_prepare
  svc="$(p /etc/systemd/system/vps-apps-auth.service)"
  grep -qxF 'ExecStart=/usr/bin/python3 -I -S -B /usr/local/lib/vps-apps-auth/auth.py serve' "$svc"
  for line in User=vps-apps-auth Group=vps-apps-auth SupplementaryGroups=shadow Requires=vps-apps-auth.socket \
    NoNewPrivileges=yes CapabilityBoundingSet= AmbientCapabilities= PrivateNetwork=yes RestrictAddressFamilies=AF_UNIX \
    ProtectSystem=strict ProtectHome=yes PrivateTmp=yes PrivateDevices=yes ProtectKernelTunables=yes \
    ProtectKernelModules=yes ProtectControlGroups=yes RestrictNamespaces=yes RestrictSUIDSGID=yes \
    LockPersonality=yes MemoryDenyWriteExecute=yes SystemCallFilter=@system-service \
    'SystemCallFilter=~@privileged @resources' MemoryMax=256M TasksMax=4 Restart=always RestartSec=2 \
    StartLimitIntervalSec=60 StartLimitBurst=5; do
    grep -qxF "$line" "$svc" || { echo "missing: $line"; return 1; }
  done
  # /etc/shadow is never bound in by itself: passwd replaces it by a rename, and a bound file would
  # keep the old password in force.
  refute_grep -qE '^(BindReadOnlyPaths|BindPaths|TemporaryFileSystem)=.*(/etc|shadow)' "$svc"
  # Nothing that would give it more: no root, no writable host path but its own state directory
  # (where it notes that root has had a password, auth.py SEEN), no network.
  grep -qxF 'StateDirectory=vps-apps-auth' "$svc"
  grep -qxF 'StateDirectoryMode=0700' "$svc"
  [ "$(grep -c '^StateDirectory=' "$svc")" -eq 1 ]
  refute_grep -qE '^(User=root|ReadWritePaths|PrivateNetwork=no|IPAddressAllow)' "$svc"
  # The password reaches it through the socket only: nothing on its command line or in its environment.
  refute_grep -qE '^Environment' "$svc"
}

@test "page.sh: the service's code is never under /opt/vps-apps, which only root can read on a real server" {
  with_page_sh
  page_auth_prepare
  svc="$(p /etc/systemd/system/vps-apps-auth.service)"
  # Every path on the ExecStart line, and its directory, is one the service's user can reach.
  exec_line="$(grep '^ExecStart=' "$svc")"
  [ -n "$exec_line" ]
  refute_grep -qE '/opt/vps-apps(/|$| )' <<<"$exec_line"
  refute_grep -qE '^(ExecStart|ExecStartPre|WorkingDirectory|RootDirectory)=.*/opt/vps-apps' "$svc"
  # The copy is auth.py byte for byte, root's, 0644 in a root 0755 directory, its owner set before it
  # took the file's name.
  code="$(p /usr/local/lib/vps-apps-auth/auth.py)"
  cmp "$ROOT_DIR/apps/_page-common/auth.py" "$code"
  [ "$(stat -c %a "$code")" = 644 ]
  [ "$(stat -c %a "$(dirname "$code")")" = 755 ]
  grep -qxF "chown root:root $(dirname "$code")" "$STUB_TMP/calls.log"
  grep -qE "^chown root:root $(dirname "$code")/\.new\.[A-Za-z0-9]+$" "$STUB_TMP/calls.log"
}

@test "page.sh: a second run with nothing changed leaves the running service alone; a changed copy restarts it" {
  with_page_sh
  page_auth_prepare
  : >"$STUB_TMP/systemctl.log"
  page_auth_prepare
  grep -qxF 'enable --now vps-apps-auth.socket' "$STUB_TMP/systemctl.log"
  refute_grep -qE '^(stop|start|restart|try-restart) ' "$STUB_TMP/systemctl.log"
  # A copy that differs from this code (an older release, or one changed by hand) is replaced and the
  # service restarted on it; so is a unit file.
  printf '# changed\n' >>"$(p /usr/local/lib/vps-apps-auth/auth.py)"
  : >"$STUB_TMP/systemctl.log"
  page_auth_prepare
  cmp "$ROOT_DIR/apps/_page-common/auth.py" "$(p /usr/local/lib/vps-apps-auth/auth.py)"
  grep -qxF 'stop vps-apps-auth.socket vps-apps-auth.service' "$STUB_TMP/systemctl.log"
  grep -qxF 'start vps-apps-auth.socket' "$STUB_TMP/systemctl.log"
  sed -i 's/^MemoryMax=.*/MemoryMax=1G/' "$(p /etc/systemd/system/vps-apps-auth.service)"
  : >"$STUB_TMP/systemctl.log"
  page_auth_prepare
  grep -qxF 'start vps-apps-auth.socket' "$STUB_TMP/systemctl.log"
  refute_grep -qxF 'MemoryMax=1G' "$(p /etc/systemd/system/vps-apps-auth.service)"
}

@test "page.sh: a copy whose owner or mode a cut left wrong is repaired, even when its content is right" {
  with_page_sh
  page_auth_prepare
  code="$(p /usr/local/lib/vps-apps-auth/auth.py)"
  chmod 0600 "$code"
  : >"$STUB_TMP/calls.log"
  page_auth_prepare
  [ "$(stat -c %a "$code")" = 644 ]
  grep -qxF "chown root:root $code" "$STUB_TMP/calls.log"
}

@test "page.sh: page_auth_ready fails at once, saying why in the install log, when the check does not answer" {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  with_page_sh
  journalctl() {
    printf '%s\n' "vps-apps-auth.service: Main process exited, code=exited, status=2/INVALIDARGUMENT" \
      "/usr/bin/python3: can't open file '/x/auth.py': [Errno 13] Permission denied"
  }
  start=$SECONDS
  VA_PAGE_AUTH_WAIT=0 run page_auth_ready
  [ "$status" -ne 0 ]
  [ $((SECONDS - start)) -lt 5 ]
  grep -qF 'page: the password check does not answer on /run/vps-apps-auth/auth.sock' "$(p /var/log/vps-apps-install.log)"
  grep -qF "its journal says: /usr/bin/python3: can't open file '/x/auth.py': [Errno 13] Permission denied" \
    "$(p /var/log/vps-apps-install.log)"
}

@test "page.sh: page_auth_ready passes as soon as the real service answers its ping" {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  with_page_sh
  mkdir -p "$(p /run/vps-apps-auth)"
  printf 'root:!:1::::::\n' >"$BATS_TEST_TMPDIR/shadow"
  python3 -I -B "$ROOT_DIR/apps/_page-common/auth.py" serve --listen "$(p /run/vps-apps-auth/auth.sock)" \
    --shadow "$BATS_TEST_TMPDIR/shadow" 2>/dev/null 3>&- &
  pid=$!
  for _ in $(seq 100); do [ -S "$(p /run/vps-apps-auth/auth.sock)" ] && break; sleep 0.05; done
  VA_PAGE_AUTH_WAIT=10 run page_auth_ready
  kill "$pid"
  [ "$status" -eq 0 ]
}

@test "page.sh: the units pass systemd-analyze verify" {
  command -v systemd-analyze >/dev/null || skip "no systemd-analyze on this machine"
  with_page_sh
  page_auth_prepare
  d="$BATS_TEST_TMPDIR/units"
  mkdir -p "$d"
  cp "$(p /etc/systemd/system)"/vps-apps-auth.* "$d/"
  # verify also checks that the ExecStart binary and the users exist where it runs, so those are
  # pointed at ones that do; every other directive is checked as written.
  sed -i "s#^ExecStart=.*#ExecStart=$(command -v true)#; s#^User=.*#User=nobody#; s#^Group=.*#Group=nogroup#; s#^SocketUser=.*#SocketUser=nobody#; s#^SocketGroup=.*#SocketGroup=nogroup#" "$d"/*
  run systemd-analyze verify --man=no "$d/vps-apps-auth.socket" "$d/vps-apps-auth.service"
  printf '%s\n' "$output"
  [ "$status" -eq 0 ]
  refute_grep -qi 'unknown\|failed to parse\|ignoring' <<<"$output"
}

@test "page.sh: the install password's hash is yescrypt, root:vps-apps-auth 0640, and made from stdin only" {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  with_page_sh
  shadow_root '!'
  page_auth_prepare
  printf '%s' 'Install-pass-1' >"$BATS_TEST_TMPDIR/pw"
  # Every argv python3 gets is logged: the password is on none.
  python3() {
    printf '%s\n' "$*" >>"$STUB_TMP/python-argv.log"
    command python3 "$@"
  }
  page_set_install_password "$BATS_TEST_TMPDIR/pw"
  f="$(p /etc/vps-apps-auth/install.hash)"
  grep -qE '^\$y\$[./A-Za-z0-9$]+$' "$f"
  [ "$(stat -c %a "$f")" = 640 ]
  grep -qE "^chown root:vps-apps-auth $(dirname "$f")/.new.[A-Za-z0-9]+$" "$STUB_TMP/calls.log"
  refute_grep -qF 'Install-pass-1' "$STUB_TMP/python-argv.log" "$f" "$STUB_TMP/calls.log" "$STUB_TMP/systemctl.log"
  [ ! -e "$(p /var/log/vps-apps-install.log)" ] || refute_grep -qF 'Install-pass-1' "$(p /var/log/vps-apps-install.log)"
}

# shadow_root <field>: the test root's /etc/shadow with root's password field.
shadow_root() {
  mkdir -p "$(p /etc)"
  printf 'root:%s:19000:0:99999:7:::\n' "$1" >"$(p /etc/shadow)"
}

@test "page.sh: the install password's hash is written only while root has no password hash at all" {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  with_page_sh
  page_auth_prepare
  printf '%s' 'Install-pass-1' >"$BATS_TEST_TMPDIR/pw"
  f="$(p /etc/vps-apps-auth/install.hash)"
  h="$(printf 'x' | python3 -I -B "$ROOT_DIR/apps/_page-common/auth.py" hash)"
  for field in '!' '*' '' '!!'; do
    shadow_root "$field"
    rm -f "$f"
    page_set_install_password "$BATS_TEST_TMPDIR/pw"
    [ -s "$f" ] || { echo "no hash for root field '$field'"; return 1; }
  done
  # A usable, a locked or an expired root password, or a shadow file that cannot be read: no
  # fallback, and an old one is removed.
  for field in "$h" "!$h" "*$h"; do
    shadow_root "$field"
    printf 'old\n' >"$f"
    page_set_install_password "$BATS_TEST_TMPDIR/pw"
    [ ! -e "$f" ] || { echo "a hash for root field '$field'"; return 1; }
  done
  printf 'root:%s:0:0:99999:7:::\n' "$h" >"$(p /etc/shadow)"
  page_set_install_password "$BATS_TEST_TMPDIR/pw"
  [ ! -e "$f" ]
  rm -f "$(p /etc/shadow)"
  page_set_install_password "$BATS_TEST_TMPDIR/pw"
  [ ! -e "$f" ]
  grep -qF 'page: root has a password hash, so the page takes the server'"'"'s root password' "$(p /var/log/vps-apps-install.log)"
}

@test "page.sh: rc update removes an install password's hash once root has a password, and repairs one it keeps" {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  with_page_sh
  shadow_root '!'
  page_auth_prepare
  f="$(p /etc/vps-apps-auth/install.hash)"
  printf '%s\n' '$y$j9T$abc$def' >"$f"
  chmod 0600 "$f"
  : >"$STUB_TMP/calls.log"
  page_auth_prepare
  [ "$(stat -c %a "$f")" = 640 ]
  grep -qxF "chown root:vps-apps-auth $f" "$STUB_TMP/calls.log"
  shadow_root "$(printf 'x' | python3 -I -B "$ROOT_DIR/apps/_page-common/auth.py" hash)"
  page_auth_prepare
  [ ! -e "$f" ]
  grep -qF 'page: root has a password hash, so the install password'"'"'s hash for the page was removed' "$(p /var/log/vps-apps-install.log)"
}

@test "page.sh: page_password_ok takes 1 to 511 bytes without NUL, CR or LF" {
  with_page_sh
  f="$BATS_TEST_TMPDIR/pw"
  for pw in a 'Abcdefg1' 'Zz9!@#$%^&*()_+-=[]{};:,.<>/?~ ' 'Pässwörd'; do
    printf '%s' "$pw" >"$f"
    page_password_ok "$f" || { echo "refused: $pw"; return 1; }
  done
  [ "$VA_PAGE_MAX_PASSWORD" -eq 511 ]
  head -c 511 /dev/zero | tr '\0' a >"$f"
  page_password_ok "$f"
  for fmt in '' 'a\nb' 'a\rb' 'a\000b' 'ab\n'; do
    # shellcheck disable=SC2059 # the format is the fixture
    printf "$fmt" >"$f"
    if page_password_ok "$f"; then echo "taken: $fmt"; return 1; fi
  done
  # libxcrypt refuses 512 bytes or more (auth.py MAX_PASSWORD).
  head -c 512 /dev/zero | tr '\0' a >"$f"
  run page_password_ok "$f"
  [ "$status" -ne 0 ]
}

@test "page.sh: only a hash of crypt's shape is written as the install hash" {
  with_page_sh
  mkdir -p "$(p /etc/vps-apps-auth)"
  for bad in '' 'plain' 'x$y$z' $'$y$abc\n$y$def' '$y$ab c' '$2a$10$x;rm'; do
    run page_write_install_hash "$bad"
    [ "$status" -ne 0 ] || { echo "taken: $bad"; return 1; }
  done
  [ ! -e "$(p /etc/vps-apps-auth/install.hash)" ]
  page_write_install_hash '$2a$10$mehBPkh4eStFxjoDPhBLJuNo8FQCZv34eAgAUxPFiSFsTWfU/MplG'
  page_write_install_hash '$y$j9T$EEdjgMAkoGBVd59a5pksZ.$RAjbeOTWMiE19WPsyece8ZSAJlhnVdhZv6wgcvntfAD'
}

@test "page.sh: the closed answer is a 303 to the login, and a login form with a password field" {
  with_page_sh
  login='<form method="post" action="/_server/login"><input name="password" type="password"></form>'
  page_closed_answer $'HTTP/1.1 303 See Other\r\nLocation: /_server/login\r\n\r\n' "$login" /_server
  page_closed_answer $'HTTP/1.1 303 x\nLocation: /_server/login\n' "$login" /_server
  run page_closed_answer $'HTTP/1.1 200 OK\r\n\r\n' "$login" /_server
  [ "$status" -ne 0 ]
  run page_closed_answer $'HTTP/1.1 303 x\r\nLocation: /_server/\r\n\r\n' "$login" /_server
  [ "$status" -ne 0 ]
  run page_closed_answer $'HTTP/1.1 303 x\r\nLocation: https://evil.example.com/_server/login\r\n\r\n' "$login" /_server
  [ "$status" -ne 0 ]
  run page_closed_answer $'HTTP/1.1 303 x\r\nLocation: /_server/login\r\n\r\n' '<p>no form</p>' /_server
  [ "$status" -ne 0 ]
  run page_closed_answer $'HTTP/2 401 \r\nwww-authenticate: Basic\r\n\r\n' "$login" /_server
  [ "$status" -ne 0 ]
}

@test "page.sh: a closed login (no root password taken, the page opens with a link) is a closed answer too, without any form" {
  with_page_sh
  closed='<section id="root-login-closed"><h2>Log in</h2><p>run <code>rc hermes page</code></p></section>'
  page_closed_answer $'HTTP/1.1 303 x\r\nLocation: /_server/login\r\n\r\n' "$closed" /_server
  # Still a 303 to the login first.
  run page_closed_answer $'HTTP/1.1 200 OK\r\n\r\n' "$closed" /_server
  [ "$status" -ne 0 ]
  # A form beside it (anything it could post, a settings form shown without a session) is not closed.
  run page_closed_answer $'HTTP/1.1 303 x\r\nLocation: /_server/login\r\n\r\n' "$closed<form method=\"post\" action=\"/_server/webapp\"></form>" /_server
  [ "$status" -ne 0 ]
}

@test "page.sh: page_auth_answers pings the real service on the socket, and fails without it" {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  with_page_sh
  run page_auth_answers
  [ "$status" -ne 0 ]
  mkdir -p "$(p /run/vps-apps-auth)"
  printf 'root:!:1::::::\n' >"$BATS_TEST_TMPDIR/shadow"
  python3 -I -B "$ROOT_DIR/apps/_page-common/auth.py" serve --listen "$(p /run/vps-apps-auth/auth.sock)" \
    --shadow "$BATS_TEST_TMPDIR/shadow" 2>/dev/null 3>&- &
  pid=$!
  for _ in $(seq 100); do [ -S "$(p /run/vps-apps-auth/auth.sock)" ] && break; sleep 0.05; done
  run page_auth_answers
  kill "$pid"
  [ "$status" -eq 0 ]
}

@test "no code path puts a password on a log line, in argv or in the environment" {
  cd "$ROOT_DIR"
  py=(apps/_page-common/auth.py apps/_page-common/pagelib.py apps/_runner-common/page.py apps/qdrant/page.py)
  sh=(apps/_page-common/page.sh apps/_runner-common/runner.sh apps/qdrant/app.sh apps/qdrant/newkey.sh)
  # Python: no log, print or write call is handed the password, by value or formatted in.
  refute_grep -nE '(log|print|write)\(.*(\{password|[,+%] *password\b|password\))' "${py[@]}"
  refute_grep -nE 'environ\[.*password|putenv' "${py[@]}"
  # The page's log line is method, path and status; the service's is address and result.
  grep -qF 'self.server.log(f"{getattr(self, '"'"'command'"'"', '"'"'-'"'"')} {path[:100]} {code}")' apps/_page-common/pagelib.py
  grep -qF 'print(f"{address} {result}", file=sys.stderr, flush=True)' apps/_page-common/auth.py
  # Shell: no log line expands a password, a key or a hash, and auth.py hash reads stdin only.
  refute_grep -nE 'log "[^"]*\$\{?(pw|pwfile|password|key|gen|hash|h)\b' "${sh[@]}"
  refute_grep -nE 'auth\.py" hash [^<]' "${sh[@]}"
  grep -qF 'python3 -I -B "$VA_PAGE_COMMON/auth.py" hash <"$1"' apps/_page-common/page.sh
  # The password check's unit sets no environment.
  refute_grep -qE '^Environment' <(page_auth_service_unit_text)
}

page_auth_service_unit_text() {
  (
    . "$ROOT_DIR/lib/common.sh"
    . "$ROOT_DIR/apps/_page-common/page.sh"
    page_auth_service_unit
  )
}
