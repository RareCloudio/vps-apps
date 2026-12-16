#!/usr/bin/env bats
load test_helper

# rc on a Python server, run the way the server runs it: bin/rc from a copy of the code at
# /opt/vps-apps/current, which loads its own libraries and then apps/python/app.sh. Nothing is
# sourced into this shell, so a helper that only install.sh loads (lib/apt.sh, the base steps) is
# missing here as it is on the server, and the command fails with "command not found". The system
# commands are stubs that log to calls.log.

setup() {
  local root_dir
  root_dir="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  CODE="$VPS_APPS_ROOT/opt/vps-apps/current"
  mkdir -p "$CODE"
  tar -C "$root_dir" --exclude=./.git --exclude=./tests -cf - . | tar -C "$CODE" -xf -
  RC="$CODE/bin/rc"
  ETC="$VPS_APPS_ROOT/etc/vps-apps"
  STATE="$VPS_APPS_ROOT/var/lib/vps-apps"
  CALLS="$STUB_TMP/calls.log"
  UV_VERSION="$(sed -n 's/^VA_PYTHON_UV_VERSION=//p' "$CODE/apps/python/app.sh")"
  mkdir -p "$ETC" "$STATE/public/.well-known" "$VPS_APPS_ROOT/opt/vps-apps-data/python" \
    "$VPS_APPS_ROOT/opt/vps-apps-data/proxy" "$VPS_APPS_ROOT/home/python/app/.venv" "$VPS_APPS_ROOT/usr/local/bin"
  printf 'APP=python\nMODE=\nVA_HOST=py.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  printf '%s' ready >"$STATE/public/.well-known/app-status"
  printf '%s' app >"$STATE/site-mode"
  : >"$ETC/open-ports"
  # The host app's record, as the install leaves it (lib/host-app.sh).
  printf 'PORT=8000\nBRIDGE=br-0123456789ab\nSUBNET=172.18.0.0/16\nGATEWAY=172.18.0.1\n' >"$ETC/host-app"
  printf 'PORT=8000\n' >"$VPS_APPS_ROOT/opt/vps-apps-data/python/.env"
  printf 'CADDY_IMAGE=x@sha256:%s\nCADDY_IMAGE_REF=lucaslorentz/caddy-docker-proxy:2.13.1-alpine\n' \
    "$(printf '0%.0s' $(seq 64))" >"$VPS_APPS_ROOT/opt/vps-apps-data/proxy/.env"
  # The app's venv as uv makes it, and uv and uvx at the pinned version.
  printf 'home = /home/python/.local/share/uv/python/cpython-3.15-linux-x86_64-gnu/bin\nversion_info = 3.15\n' \
    >"$VPS_APPS_ROOT/home/python/app/.venv/pyvenv.cfg"
  uv_at "$UV_VERSION"
  printf 'active\n' >"$STUB_TMP/systemctl_is-active"
  printf '203.0.113.7\n' >"$STUB_TMP/dig_answer"
  BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$BIN"
  stubs
  PATH="$BIN:$PATH"
}

# uv_at <version>: /usr/local/bin/uv and uvx that say <version>.
uv_at() {
  local b="$VPS_APPS_ROOT/usr/local/bin"
  printf '#!/bin/sh\necho "uv %s (x86_64-unknown-linux-gnu)"\n' "$1" >"$b/uv"
  printf '#!/bin/sh\necho "uvx %s (x86_64-unknown-linux-gnu)"\n' "$1" >"$b/uvx"
  chmod 0755 "$b/uv" "$b/uvx"
}

# stubs: the commands the python app runs, as stand-ins in $BIN that log to calls.log. docker and
# curl answer what the app asks and pass anything else to the shared stubs in tests/stubs; a uv
# release download gets $STUB_TMP/uv.tar.gz.
stubs() {
  local shared="$BATS_TEST_DIRNAME/stubs"
  cat >"$BIN/setsid" <<SH
#!/usr/bin/env bash
printf 'setsid %s\n' "\$*" >>"$STUB_TMP/calls.log"
[ "\$1" != -w ] || shift
exec "\$@"
SH
  cat >"$BIN/runuser" <<SH
#!/usr/bin/env bash
printf 'runuser %s\n' "\$*" >>"$STUB_TMP/calls.log"
while [ "\$#" -gt 0 ] && [ "\$1" != -- ]; do shift; done
shift
exec "\$@"
SH
  cat >"$BIN/journalctl" <<SH
#!/usr/bin/env bash
printf 'journalctl %s\n' "\$*" >>"$STUB_TMP/calls.log"
echo "app.service: a journal line"
SH
  cat >"$BIN/docker" <<SH
#!/usr/bin/env bash
if [ "\$1 \$2 \$3" = "network inspect web" ]; then
  printf '%s\n' "\$*" >>"$STUB_TMP/docker.log"
  echo '{"Id":"0123456789abcdef","Options":{},"IPAM":{"Config":[{"Subnet":"172.18.0.0/16","Gateway":"172.18.0.1"}]}}'
  exit 0
fi
exec "$shared/docker" "\$@"
SH
  cat >"$BIN/curl" <<SH
#!/usr/bin/env bash
printf 'curl %s\n' "\$*" >>"$STUB_TMP/calls.log"
out="" prev=""
for a in "\$@"; do [ "\$prev" != -o ] || out="\$a"; prev="\$a"; done
case " \$* " in
  *"https://github.com/astral-sh/uv/releases/download/"*) cp "$STUB_TMP/uv.tar.gz" "\$out"; exit 0 ;;
  *"%{http_code}"*) printf 200; exit 0 ;;
  *" http://127.0.0.1:8000/ "*) echo ok; exit 0 ;;
esac
exec "$shared/curl" "\$@"
SH
  chmod +x "$BIN"/*
}

# no_missing_command: the last run named no command or function the shell could not find.
no_missing_command() {
  refute_grep -iE 'command not found|: not found' <<<"$output"
}

@test "the python app loads every helper it calls itself: nothing it needs is left to install.sh" {
  # What bin/rc loads, read from bin/rc itself (all but its subcommand file), then the app, in a
  # shell with nothing else.
  local loads
  loads="$(sed -n 's/^\. "\$RC_ROOT\/\(.*\)"$/\1/p' "$RC" | grep -vF '$')"
  [ -n "$loads" ]
  run env -i PATH="$PATH" VPS_APPS_ROOT="$VPS_APPS_ROOT" bash -c '
    cd "$1" || exit 1
    shift
    for f in "$@"; do . "./$f" || exit 1; done
    . ./apps/python/app.sh || exit 1
    # Every function the sourced code defines (base/files holds programs, not libraries).
    defs="$(grep -rhoE "^[a-z_][a-z0-9_]*\(\) [{(]" lib base/*.sh bin apps/python | sed "s/() .*//" | sort -u)"
    missing=""
    for f in apps/python/app.sh lib/host-user.sh lib/host-app.sh; do
      for fn in $(grep -v "^[[:space:]]*#" "$f" | grep -oE "\b[a-z_][a-z0-9_]*\b" | sort -u | grep -xF "$defs"); do
        declare -F "$fn" >/dev/null || missing="$missing $fn"
      done
    done
    [ -z "$missing" ] || { echo "not loaded:$missing"; exit 1; }
    echo all-loaded' sh "$CODE" $loads
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *all-loaded* ]]
}

@test "rc update on a Python server rewrites the host side and checks uv, with what bin/rc and the app load" {
  run "$RC" update
  no_missing_command
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"uv $UV_VERSION is up to date"* ]]
  [ -f "$VPS_APPS_ROOT/etc/systemd/system/app.service" ]
  [ "$(cat "$VPS_APPS_ROOT/etc/uv/uv.toml")" = 'python-preference = "only-managed"' ]
  [ -f "$VPS_APPS_ROOT/etc/polkit-1/rules.d/50-vps-apps-python.rules" ]
  grep -qxF 'systemctl daemon-reload' "$CALLS"
}

@test "rc update on a Python server with an older uv downloads the pinned one, checks it, and installs it" {
  local fx="$BATS_TEST_TMPDIR/fx/uv-x86_64-unknown-linux-gnu" sha
  mkdir -p "$fx"
  printf '#!/bin/sh\necho "uv %s (x86_64-unknown-linux-gnu)"\n' "$UV_VERSION" >"$fx/uv"
  printf '#!/bin/sh\necho "uvx %s (x86_64-unknown-linux-gnu)"\n' "$UV_VERSION" >"$fx/uvx"
  chmod 0755 "$fx/uv" "$fx/uvx"
  tar -C "$BATS_TEST_TMPDIR/fx" -czf "$STUB_TMP/uv.tar.gz" uv-x86_64-unknown-linux-gnu
  sha="$(sha256sum "$STUB_TMP/uv.tar.gz" | cut -d' ' -f1)"
  sed -i "s/^VA_PYTHON_UV_SHA256_AMD64=.*/VA_PYTHON_UV_SHA256_AMD64=$sha/" "$CODE/apps/python/app.sh"
  uv_at 0.13.1
  run "$RC" update
  no_missing_command
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"uv 0.13.1 -> $UV_VERSION"* ]]
  cmp "$VPS_APPS_ROOT/usr/local/bin/uv" "$fx/uv"
  cmp "$VPS_APPS_ROOT/usr/local/bin/uvx" "$fx/uvx"
}

@test "every rc command on a Python server runs with what bin/rc and the app load, none missing" {
  run "$RC" status
  no_missing_command
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"Python 3.15 (/home/python/app/.venv), uv $UV_VERSION"* ]]
  grep -qE '^setsid -w runuser -u python -- env -i ' "$CALLS"

  : >"$CALLS"
  run "$RC" restart
  no_missing_command
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qxF 'systemctl restart app.service' "$CALLS"

  : >"$CALLS"
  run "$RC" logs
  no_missing_command
  [ "$status" -eq 0 ]
  grep -qxF 'journalctl -u app.service -n 200 -f' "$CALLS"
  run "$RC" logs app
  no_missing_command
  [ "$status" -eq 2 ]
  [[ "$output" == *"takes no name"* ]]

  RC_DNS_WAIT=1 run "$RC" domain add shop.example.com
  no_missing_command
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qxF 'py.example.com, shop.example.com {' "$ETC/caddy/Caddyfile"

  # The app's own port stays closed to the internet; any other port opens and closes as usual.
  run "$RC" port open 8000
  no_missing_command
  [ "$status" -ne 0 ]
  refute_grep -q 8000 "$ETC/open-ports"
  run "$RC" port open 8080
  no_missing_command
  [ "$status" -eq 0 ]
  grep -qx '8080/tcp' "$ETC/open-ports"
  run "$RC" port list
  no_missing_command
  [ "$status" -eq 0 ]
  run "$RC" port close 8080
  no_missing_command
  [ "$status" -eq 0 ]
  refute_grep -q 8080 "$ETC/open-ports"
}
