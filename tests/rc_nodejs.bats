#!/usr/bin/env bats
load test_helper

# rc on a Node.js server, run the way the server runs it: bin/rc from a copy of the code at
# /opt/vps-apps/current, which loads its own libraries and then apps/nodejs/app.sh. Nothing is
# sourced into this shell, so a helper that only install.sh loads (lib/apt.sh, the base steps) is
# missing here as it is on the server, and the command fails with "command not found". The system
# commands are stubs that log to calls.log; PM2 runs nothing.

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
  mkdir -p "$ETC" "$STATE/public/.well-known" "$VPS_APPS_ROOT/opt/vps-apps-data/nodejs" \
    "$VPS_APPS_ROOT/opt/vps-apps-data/proxy" "$VPS_APPS_ROOT/home/node/.pm2/logs"
  printf 'APP=nodejs\nMODE=\nVA_HOST=node.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  printf '%s' ready >"$STATE/public/.well-known/app-status"
  printf '%s' app >"$STATE/site-mode"
  : >"$ETC/open-ports"
  # The host app's record, as the install leaves it (lib/host-app.sh).
  printf 'PORT=3000\nBRIDGE=br-0123456789ab\nSUBNET=172.18.0.0/16\nGATEWAY=172.18.0.1\n' >"$ETC/host-app"
  printf 'NODE_MAJOR=26\n' >"$VPS_APPS_ROOT/opt/vps-apps-data/nodejs/.env"
  printf 'CADDY_IMAGE=x@sha256:%s\nCADDY_IMAGE_REF=lucaslorentz/caddy-docker-proxy:2.13.1-alpine\n' \
    "$(printf '0%.0s' $(seq 64))" >"$VPS_APPS_ROOT/opt/vps-apps-data/proxy/.env"
  printf 'node:x:998:998:Node.js apps:/home/node:/bin/bash\n' >"$STUB_TMP/passwd_node"
  printf 'node:!:20000::::::\n' >"$STUB_TMP/shadow_node"
  printf 'active\n' >"$STUB_TMP/systemctl_is-active"
  printf '203.0.113.7\n' >"$STUB_TMP/dig_answer"
  BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$BIN"
  stubs
  PATH="$BIN:$PATH"
}

# stubs: the commands the nodejs app runs, as stand-ins in $BIN that log to calls.log. docker and curl
# answer what the app asks and pass anything else to the shared stubs in tests/stubs.
stubs() {
  local shared="$BATS_TEST_DIRNAME/stubs" mods="$VPS_APPS_ROOT/usr/lib/node_modules"
  mkdir -p "$mods/pm2"
  printf '{"name":"pm2","version":"%s"}\n' "$(sed -n 's/^VA_NODEJS_PM2_VERSION=//p' "$CODE/apps/nodejs/app.sh")" \
    >"$mods/pm2/package.json"
  cat >"$BIN/getent" <<SH
#!/usr/bin/env bash
f="$STUB_TMP/\${1}_\${2}"
[ -f "\$f" ] && cat "\$f"
SH
  cat >"$BIN/id" <<SH
#!/usr/bin/env bash
if [ "\$*" = "-nG node" ]; then echo node; exit 0; fi
exec /usr/bin/id "\$@"
SH
  cat >"$BIN/sudo" <<SH
#!/usr/bin/env bash
echo "User node is not allowed to run sudo on h."
SH
  cat >"$BIN/pgrep" <<SH
#!/usr/bin/env bash
exit 1
SH
  cat >"$BIN/runuser" <<SH
#!/usr/bin/env bash
printf 'runuser %s\n' "\$*" >>"$STUB_TMP/calls.log"
case " \$* " in *" pm2 "*) exit 0 ;; esac
while [ "\$#" -gt 0 ] && [ "\$1" != -- ]; do shift; done
shift
exec "\$@"
SH
  cat >"$BIN/npm" <<SH
#!/usr/bin/env bash
printf 'npm %s\n' "\$*" >>"$STUB_TMP/calls.log"
if [ "\$*" = "root --global" ]; then echo "$mods"; fi
exit 0
SH
  cat >"$BIN/node" <<SH
#!/usr/bin/env bash
if [ "\$*" = "--version" ]; then echo v26.15.0; fi
exit 0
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
case " \$* " in
  *"%{http_code}"*) printf 200; exit 0 ;;
  *" http://127.0.0.1:3000/ "*) echo ok; exit 0 ;;
esac
exec "$shared/curl" "\$@"
SH
  chmod +x "$BIN"/*
}

# no_missing_command: the last run named no command or function the shell could not find.
no_missing_command() {
  refute_grep -iE 'command not found|: not found' <<<"$output"
}

@test "rc update on a Node.js server loads apt's helper itself and reaches apt for Node.js" {
  run "$RC" update
  no_missing_command
  [ "$status" -eq 0 ]
  grep -qE '^apt-get .* -y update$' "$CALLS"
  grep -qE '^apt-get .* -y install --only-upgrade nodejs$' "$CALLS"
  [[ "$output" == *"up to date"* ]]
  [[ "$output" == *"updated"* ]]
}

@test "every rc command on a Node.js server runs with what bin/rc and the app load, none missing" {
  run "$RC" status
  no_missing_command
  [ "$status" -eq 0 ]
  [[ "$output" == *"Node.js v26.15.0 (major 26)"* ]]

  : >"$CALLS"
  run "$RC" restart
  no_missing_command
  [ "$status" -eq 0 ]
  grep -qE '^runuser -u node -- .* pm2 reload all$' "$CALLS"

  : >"$CALLS"
  run "$RC" logs
  no_missing_command
  [ "$status" -eq 0 ]
  grep -qE '^runuser -u node -- .* pm2 logs --lines 200$' "$CALLS"
  run "$RC" logs app
  no_missing_command
  [ "$status" -eq 0 ]

  # With PM2 down, rc logs reads the log files as node and fails, by design.
  printf 'inactive\n' >"$STUB_TMP/systemctl_is-active"
  run "$RC" logs
  no_missing_command
  [ "$status" -eq 1 ]
  [[ "$output" == *"PM2 is not running"* ]]
  printf 'active\n' >"$STUB_TMP/systemctl_is-active"

  RC_DNS_WAIT=1 run "$RC" domain add shop.example.com
  no_missing_command
  [ "$status" -eq 0 ]
  grep -qxF 'node.example.com, shop.example.com {' "$ETC/caddy/Caddyfile"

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

  run "$RC" update
  no_missing_command
  [ "$status" -eq 0 ]
}
