# Helpers for the apps that serve the shared server page (ghrunner, glrunner, qdrant): a fake
# shadow file, the real password check service (auth.py) on a socket, a page process, and a login
# through its form. Loaded after test_helper. The caller sets ROOT_DIR and defines real_curl.

PAGE_ROOT_PW="Root-pass-1"

# fake_shadow [root-hash]: $BATS_TEST_TMPDIR/shadow with root's hash, by default the hash of
# PAGE_ROOT_PW.
fake_shadow() {
  local h="${1-}"
  if [ "$#" -eq 0 ]; then
    h="$(printf '%s' "$PAGE_ROOT_PW" | python3 -I -B "$ROOT_DIR/apps/_page-common/auth.py" hash)"
  fi
  printf 'daemon:*:19000:0:99999:7:::\nroot:%s:19000:0:99999:7:::\n' "$h" >"$BATS_TEST_TMPDIR/shadow"
}

# start_auth <socket-path>: auth.py serving on the path, with the fake shadow and the test root's
# install hash. AUTH_PID is its process; stop_auth ends it. Skips without python3.
start_auth() {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  [ -f "$BATS_TEST_TMPDIR/shadow" ] || fake_shadow
  mkdir -p "$(dirname "$1")"
  rm -f "$1"
  python3 -I -B "$ROOT_DIR/apps/_page-common/auth.py" serve --listen "$1" --shadow "$BATS_TEST_TMPDIR/shadow" \
    --install-hash "$(p /etc/vps-apps-auth/install.hash)" --seen "$BATS_TEST_TMPDIR/root-had-password" \
    2>"$BATS_TEST_TMPDIR/auth.log" 3>&- &
  AUTH_PID=$!
  for _ in $(seq 100); do
    [ -S "$1" ] && return 0
    sleep 0.05
  done
  return 1
}

stop_auth() {
  if [ -n "${AUTH_PID:-}" ]; then
    kill "$AUTH_PID" 2>/dev/null || true
    wait "$AUTH_PID" 2>/dev/null || true
    AUTH_PID=""
  fi
}

# wait_listening <log-file>: the port a page printed ("listening on <port>"), into PAGE_PORT.
wait_listening() {
  PAGE_PORT=""
  for _ in $(seq 100); do
    PAGE_PORT="$(sed -n 's/^listening on \([0-9]*\)$/\1/p' "$1")"
    [ -z "$PAGE_PORT" ] || return 0
    sleep 0.05
  done
  return 1
}

# csrf_of <html-file>: the first CSRF value in the page's forms.
csrf_of() {
  sed -n 's/.*name="csrf" value="\([^"]*\)".*/\1/p' "$1" | head -n 1
}

# cookie_of <header-file> <name>: the value the page set for the cookie.
cookie_of() {
  sed -n "s/^[Ss]et-[Cc]ookie: $2=\([^;]*\);.*/\1/p" "$1" | tail -n 1
}

# page_login <base-url> <prefix> [password]: logs in through the form, as a browser on
# https://$PAGE_HOST would, and sets COOKIE (for curl -b) to the session and CSRF cookies and
# LOGIN_CODE to the login POST's HTTP status, so it is never called in a $(...). The tests talk
# plain HTTP to the page, where curl never sends a Secure cookie from its jar, so the cookies are
# passed by value.
page_login() {
  local base="$1" prefix="$2" pw="${3-$PAGE_ROOT_PW}" csrf_cookie session
  real_curl -sS -D "$BATS_TEST_TMPDIR/login.head" -o "$BATS_TEST_TMPDIR/login.html" -H "Host: $PAGE_HOST" "$base$prefix/login"
  csrf_cookie="$(cookie_of "$BATS_TEST_TMPDIR/login.head" __Host-vps_csrf)"
  printf '%s' "$pw" >"$BATS_TEST_TMPDIR/login.pw"
  LOGIN_CODE="$(real_curl -sS -D "$BATS_TEST_TMPDIR/login-post.head" -o "$BATS_TEST_TMPDIR/login-post.html" -w '%{http_code}' \
    -H "Host: $PAGE_HOST" -H "Origin: https://$PAGE_HOST" -b "__Host-vps_csrf=$csrf_cookie" \
    --data-urlencode "csrf=$(csrf_of "$BATS_TEST_TMPDIR/login.html")" \
    --data-urlencode "password@$BATS_TEST_TMPDIR/login.pw" "$base$prefix/login")"
  rm -f "$BATS_TEST_TMPDIR/login.pw"
  session="$(cookie_of "$BATS_TEST_TMPDIR/login-post.head" __Host-vps_session)"
  COOKIE="__Host-vps_csrf=$csrf_cookie; __Host-vps_session=$session"
}

# The apps call page_auth_ready first in app_expose; the tests that want it to fail need no wait.
export VA_PAGE_AUTH_WAIT=0

# The test root's /etc/shadow, as page.sh reads it to decide whether the install password's hash is
# kept (page_fallback_wanted): by default root has no password hash, as on a server ordered without
# a root password: each test file's setup calls root_shadow '!'.
root_shadow() {
  mkdir -p "$VPS_APPS_ROOT/etc"
  printf 'daemon:*:19000:0:99999:7:::\nroot:%s:19000:0:99999:7:::\n' "$1" >"$VPS_APPS_ROOT/etc/shadow"
}
