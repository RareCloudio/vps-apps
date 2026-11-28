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

@test "auth.py: the root password opens, a locked or empty root hash falls back to the install password" {
  py test_auth TheCheck
}

@test "auth.py: five failures lock an address, each further one doubles the lock up to an hour" {
  py test_auth TheLockout
}

@test "auth.py: many addresses failing turn on the global brake, one alone cannot" {
  py test_auth TheGlobalBrake
}

@test "auth.py: malformed requests are errors, and the log has the address and the result only" {
  py test_auth TheProtocol
}

@test "auth.py: the accept loop on a unix socket survives oversized, stalled and closed clients" {
  py test_auth TheSocket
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
