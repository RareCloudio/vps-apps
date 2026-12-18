#!/usr/bin/env bats
load test_helper

setup() {
  ROOT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  PWF="$BATS_TEST_TMPDIR/password"
  echo 'Secret123' >"$PWF"
  mkdir -p "$VPS_APPS_ROOT/etc"
  printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$VPS_APPS_ROOT/etc/os-release"
  CALLS="$BATS_TEST_TMPDIR/calls"
  : >"$CALLS"
  STATUS_FILE="$VPS_APPS_ROOT/var/lib/vps-apps/public/.well-known/app-status"
  DRIVER="$BATS_TEST_TMPDIR/driver.sh"
  # The driver sources install.sh, replaces load_code with stubs that log their name, and runs main.
  # EXTRA is extra shell code that runs after the stubs (to make one of them fail, for example).
  # INSTALL_SH names another copy of install.sh to source (default: this checkout). MAIN_EXTRA is
  # split into extra arguments for main.
  cat >"$DRIVER" <<DRV
set -euo pipefail
. "\${INSTALL_SH:-$ROOT_DIR/install.sh}"
load_code() {
  local f
  for f in network packages swap sysctl docker firewall proxy ssh motd; do
    eval "base_\$f() { echo \$f >>\"$CALLS\"; }"
  done
  app_prepare() { echo app_prepare >>"$CALLS"; }
  app_up_setup() { echo app_up_setup >>"$CALLS"; }
  app_create_admin() {
    echo app_create_admin >>"$CALLS"
    cp "\$1" "$BATS_TEST_TMPDIR/seen_pw"
    stat -c %a "\$1" >"$BATS_TEST_TMPDIR/seen_pw_mode"
    printf '%s' "\$1" >"$BATS_TEST_TMPDIR/seen_pw_path"
  }
  app_expose() { echo app_expose >>"$CALLS"; printf app >"\$VPS_APPS_ROOT/var/lib/vps-apps/site-mode"; }
  app_ready_check() {
    echo "ready_check status=\$(cat "$STATUS_FILE")" >>"$CALLS"
    [ ! -e "$BATS_TEST_TMPDIR/check_fail" ]
  }
  eval "\${EXTRA:-:}"
}
main --app docker --host a.example.com --ip 1.2.3.4 --password-file "$PWF" \${MAIN_EXTRA:-}
DRV
}

run_driver() {
  run env VA_READY_TIMEOUT=2 VA_READY_INTERVAL=1 "$@" bash "$DRIVER"
}

@test "install.sh --app docker runs every step in order" {
  run_driver
  [ "$status" -eq 0 ]
  [ "$(tr '\n' ' ' <"$CALLS")" = "network packages swap sysctl docker firewall proxy ssh motd app_prepare app_up_setup app_create_admin app_expose ready_check status=installing " ]
  [ "$(cat "$STATUS_FILE")" = ready ]
}

@test "the status is ready only after the readiness check passes" {
  run_driver
  [ "$status" -eq 0 ]
  grep -qxF 'ready_check status=installing' "$CALLS"
  [ "$(cat "$STATUS_FILE")" = ready ]
}

@test "a readiness check that never passes ends as failed:ready-check" {
  : >"$BATS_TEST_TMPDIR/check_fail"
  run_driver
  [ "$status" -eq 1 ]
  [ "$(cat "$STATUS_FILE")" = failed:ready-check ]
  [ "$(grep -c '^ready_check' "$CALLS")" -ge 2 ]
}

@test "a readiness check that passes on a later attempt still ends as ready" {
  run_driver EXTRA='app_ready_check() { echo ready_check >>"'"$CALLS"'"; [ "$(grep -c ^ready_check "'"$CALLS"'")" -ge 2 ]; }'
  [ "$status" -eq 0 ]
  [ "$(cat "$STATUS_FILE")" = ready ]
}

@test "ready is refused while the site mode is not app" {
  run_driver EXTRA='app_expose() { echo app_expose >>"'"$CALLS"'"; printf installing >"$VPS_APPS_ROOT/var/lib/vps-apps/site-mode"; }'
  [ "$status" -eq 1 ]
  [ "$(cat "$STATUS_FILE")" = failed:ready-check ]
}

@test "a failing step stops the install and names the step" {
  run_driver EXTRA='base_firewall() { echo firewall >>"'"$CALLS"'"; return 1; }'
  [ "$status" -eq 1 ]
  [ "$(cat "$STATUS_FILE")" = failed:firewall ]
  refute_grep -qx 'proxy' "$CALLS"
  refute_grep -qx 'app_expose' "$CALLS"
}

@test "a failing app_create_admin is reported under its own step name" {
  run_driver EXTRA='app_create_admin() { return 1; }'
  [ "$status" -eq 1 ]
  [ "$(cat "$STATUS_FILE")" = failed:app_create_admin ]
}

@test "install.sh exports VA_HOST and VA_IP before the steps run" {
  run_driver EXTRA='base_proxy() { bash -c '"'"'echo "proxy $VA_HOST $VA_IP"'"'"' >>"'"$CALLS"'"; }'
  [ "$status" -eq 0 ]
  grep -qxF 'proxy a.example.com 1.2.3.4' "$CALLS"
}

@test "a second run after failed:ready-check skips every step and ends ready" {
  : >"$BATS_TEST_TMPDIR/check_fail"
  run_driver
  [ "$status" -eq 1 ]
  [ "$(cat "$STATUS_FILE")" = failed:ready-check ]
  rm "$BATS_TEST_TMPDIR/check_fail"
  : >"$CALLS"
  run_driver
  [ "$status" -eq 0 ]
  [ "$(cat "$STATUS_FILE")" = ready ]
  [ "$(grep -vc '^ready_check' "$CALLS")" -eq 0 ]
  [ "$(grep -c '^ready_check' "$CALLS")" -eq 1 ]
}

@test "a second run on a ready server changes nothing: no step, no status write, no ready check" {
  run_driver
  [ "$status" -eq 0 ]
  local inode
  inode="$(stat -c %i "$STATUS_FILE")"
  cp "$VPS_APPS_ROOT/etc/vps-apps/app.env" "$BATS_TEST_TMPDIR/app.env.before"
  : >"$CALLS"
  run_driver
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
  [ "$(cat "$STATUS_FILE")" = ready ]
  [ "$(stat -c %i "$STATUS_FILE")" = "$inode" ]
  cmp "$VPS_APPS_ROOT/etc/vps-apps/app.env" "$BATS_TEST_TMPDIR/app.env.before"
  grep -q 'install.sh: already ready' "$VPS_APPS_ROOT/var/log/vps-apps-install.log"
}

@test "a ready status with a step marker missing runs that step again and ends ready" {
  run_driver
  [ "$status" -eq 0 ]
  rm "$VPS_APPS_ROOT/var/lib/vps-apps/steps/motd.done"
  : >"$CALLS"
  run_driver
  [ "$status" -eq 0 ]
  [ "$(tr '\n' ' ' <"$CALLS")" = "motd ready_check status=installing " ]
  [ "$(cat "$STATUS_FILE")" = ready ]
}

@test "a second run after failed:firewall starts again at firewall" {
  run_driver EXTRA='base_firewall() { echo firewall >>"'"$CALLS"'"; return 1; }'
  [ "$status" -eq 1 ]
  : >"$CALLS"
  run_driver
  [ "$status" -eq 0 ]
  [ "$(cat "$STATUS_FILE")" = ready ]
  [ "$(head -n1 "$CALLS")" = firewall ]
  refute_grep -qxE 'packages|swap|sysctl|docker' "$CALLS"
  grep -qxF app_expose "$CALLS"
}

# --- the first-boot automatic upgrades, paused while the install runs ---------------------------

# A systemctl that logs into the steps' log with the status at that moment, so the order shows.
# is-enabled answers "enabled", as on a fresh server, and is not logged.
SYSTEMCTL_LOGS='systemctl() { [ "$1" != is-enabled ] || { echo enabled; return 0; }; echo "systemctl $* status=$(cat "$VPS_APPS_ROOT/var/lib/vps-apps/public/.well-known/app-status" 2>/dev/null)" >>"'"$BATS_TEST_TMPDIR"'/calls"; }'

@test "the automatic upgrades are paused before the first step and resumed, with one upgrade run, once the app is ready" {
  run_driver EXTRA="$SYSTEMCTL_LOGS"
  [ "$status" -eq 0 ]
  local stop_t stop_s network ready resume kick
  stop_t="$(grep -n '^systemctl stop apt-daily.timer apt-daily-upgrade.timer ' "$CALLS" | cut -d: -f1)"
  stop_s="$(grep -n '^systemctl stop --no-block apt-daily.service apt-daily-upgrade.service unattended-upgrades.service ' "$CALLS" | cut -d: -f1)"
  network="$(grep -nx network "$CALLS" | cut -d: -f1)"
  ready="$(grep -n '^ready_check' "$CALLS" | tail -n 1 | cut -d: -f1)"
  resume="$(grep -n '^systemctl start --no-block apt-daily-upgrade.timer status=ready$' "$CALLS" | cut -d: -f1)"
  kick="$(grep -n '^systemctl start --no-block apt-daily-upgrade.service status=ready$' "$CALLS" | cut -d: -f1)"
  [ -n "$stop_t" ] && [ -n "$stop_s" ] && [ -n "$resume" ] && [ -n "$kick" ]
  [ "$stop_t" -lt "$stop_s" ] && [ "$stop_s" -lt "$network" ]
  [ "$ready" -lt "$resume" ] && [ "$resume" -lt "$kick" ]
  [ "$(grep -c '^systemctl start --no-block apt-daily-upgrade.service' "$CALLS")" -eq 1 ]
  [ ! -e "$VPS_APPS_ROOT/var/lib/vps-apps/apt-paused" ]
}

@test "a failed step starts the timers again, without an upgrade run, before the next attempt" {
  run_driver EXTRA="$SYSTEMCTL_LOGS"'; base_firewall() { echo firewall >>"'"$CALLS"'"; return 1; }'
  [ "$status" -eq 1 ]
  grep -qxF 'systemctl start --no-block apt-daily.timer status=failed:firewall' "$CALLS"
  grep -qxF 'systemctl start --no-block apt-daily-upgrade.timer status=failed:firewall' "$CALLS"
  refute_grep -q '^systemctl start --no-block apt-daily-upgrade.service' "$CALLS"
  [ ! -e "$VPS_APPS_ROOT/var/lib/vps-apps/apt-paused" ]
}

@test "a failed ready check starts the timers again too" {
  : >"$BATS_TEST_TMPDIR/check_fail"
  run_driver EXTRA="$SYSTEMCTL_LOGS"
  [ "$status" -eq 1 ]
  grep -qxF 'systemctl start --no-block apt-daily-upgrade.timer status=failed:ready-check' "$CALLS"
  [ ! -e "$VPS_APPS_ROOT/var/lib/vps-apps/apt-paused" ]
}

@test "an install stopped by SIGTERM (the bootstrap's timeout) starts the timers again on its way out" {
  run_driver EXTRA="$SYSTEMCTL_LOGS"'; base_swap() { echo swap >>"'"$CALLS"'"; kill -TERM $$; sleep 1; }'
  [ "$status" -eq 143 ]
  grep -qx swap "$CALLS"
  refute_grep -qx sysctl "$CALLS"
  grep -q '^systemctl start --no-block apt-daily-upgrade.timer ' "$CALLS"
  [ ! -e "$VPS_APPS_ROOT/var/lib/vps-apps/apt-paused" ]
}

@test "a server that is already ready pauses nothing" {
  run_driver
  [ "$status" -eq 0 ]
  : >"$CALLS"
  run_driver EXTRA="$SYSTEMCTL_LOGS"
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
}

# seen_pw_is <printf format>: the app got a password file with exactly these bytes, mode 600, a copy
# that is gone after install.sh, while the given file is left as it was.
seen_pw_is() {
  printf "$1" >"$BATS_TEST_TMPDIR/want_pw"
  cmp "$BATS_TEST_TMPDIR/seen_pw" "$BATS_TEST_TMPDIR/want_pw"
  [ "$(cat "$BATS_TEST_TMPDIR/seen_pw_mode")" = 600 ]
  [ "$(cat "$BATS_TEST_TMPDIR/seen_pw_path")" != "$PWF" ]
  [ ! -e "$(cat "$BATS_TEST_TMPDIR/seen_pw_path")" ]
}

@test "the app reads the password without the one trailing newline, from a 0600 copy that is removed" {
  run_driver
  [ "$status" -eq 0 ]
  seen_pw_is 'Secret123'
  [ "$(cat "$PWF")" = Secret123 ]
  [ "$(wc -c <"$PWF")" -eq 10 ]
}

@test "only one trailing newline is stripped, and a file without one keeps every byte" {
  printf 'Pw9A$x\n\n' >"$PWF"
  run_driver
  [ "$status" -eq 0 ]
  seen_pw_is 'Pw9A$x\n'
  rm -rf "$VPS_APPS_ROOT/var/lib/vps-apps/steps"
  printf ' Pw9A\\"x ' >"$PWF"
  run_driver
  [ "$status" -eq 0 ]
  seen_pw_is ' Pw9A\\"x '
}

@test "the password copy is removed when a step fails too" {
  run_driver EXTRA='base_firewall() { [ ! -e "$VPS_APPS_ROOT/var/lib/vps-apps/.admin-password" ] || echo present >"'"$BATS_TEST_TMPDIR"'/copy_seen"; return 1; }'
  [ "$status" -eq 1 ]
  [ "$(cat "$BATS_TEST_TMPDIR/copy_seen")" = present ]
  [ ! -e "$VPS_APPS_ROOT/var/lib/vps-apps/.admin-password" ]
}

# code_copy <dir>: this checkout's code, laid out as the tarball puts it.
code_copy() {
  mkdir -p "$1"
  cp -r "$ROOT_DIR/install.sh" "$ROOT_DIR/lib" "$ROOT_DIR/base" "$ROOT_DIR/apps" "$ROOT_DIR/bin" "$1/"
}

@test "install.sh records app.env from its arguments and leaves the bootstrap's env file alone" {
  local etc="$VPS_APPS_ROOT/etc/vps-apps"
  mkdir -p "$etc"
  printf 'APP=docker\nMODE=\nVERSION=0123456789abcdef0123456789abcdef01234567\nVA_IP=\nVA_HOST=a.example.com\n' >"$etc/env"
  cp "$etc/env" "$BATS_TEST_TMPDIR/env.before"
  run_driver
  [ "$status" -eq 0 ]
  cmp "$etc/env" "$BATS_TEST_TMPDIR/env.before"
  [ "$(cat "$etc/app.env")" = "$(printf 'APP=docker\nMODE=\nVA_HOST=a.example.com\nVA_IP=1.2.3.4\nADMIN_EMAIL=admin@a.example.com')" ]
  [ "$(stat -c %a "$etc/app.env")" = 644 ]
}

@test "--admin-email is recorded in app.env and exported to the steps" {
  run_driver MAIN_EXTRA='--admin-email Owner@Example.org' \
    EXTRA='app_prepare() { bash -c '"'"'echo "email $VA_ADMIN_EMAIL"'"'"' >>"'"$CALLS"'"; }'
  [ "$status" -eq 0 ]
  grep -qxF 'email owner@example.org' "$CALLS"
  grep -qxF 'ADMIN_EMAIL=owner@example.org' "$VPS_APPS_ROOT/etc/vps-apps/app.env"
}

@test "a manual run, without the recipe, leaves a working rc" {
  local src="$BATS_TEST_TMPDIR/src/vps-apps-x"
  code_copy "$src"
  run_driver INSTALL_SH="$src/install.sh"
  [ "$status" -eq 0 ]
  [ "$(readlink "$VPS_APPS_ROOT/opt/vps-apps/current")" = "$(cd "$src" && pwd -P)" ]
  run "$VPS_APPS_ROOT/opt/vps-apps/current/bin/rc" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"Status: ready"* ]]
  [[ "$output" == *"Host:   https://a.example.com"* ]]
}

@test "a run of another code dir moves the current link to that dir" {
  local opt="$VPS_APPS_ROOT/opt/vps-apps"
  code_copy "$opt/1111111111111111111111111111111111111111"
  code_copy "$opt/2222222222222222222222222222222222222222"
  ln -s "$opt/1111111111111111111111111111111111111111" "$opt/current"
  run_driver INSTALL_SH="$opt/2222222222222222222222222222222222222222/install.sh"
  [ "$status" -eq 0 ]
  [ "$(readlink "$opt/current")" = "$(cd "$opt/2222222222222222222222222222222222222222" && pwd -P)" ]
}

@test "a run through the current link leaves the link alone: it never points at itself" {
  local opt="$VPS_APPS_ROOT/opt/vps-apps" code
  code="$VPS_APPS_ROOT/opt/vps-apps/0123456789abcdef0123456789abcdef01234567"
  code_copy "$code"
  ln -s "$code" "$opt/current"
  run_driver INSTALL_SH="$opt/current/install.sh"
  [ "$status" -eq 0 ]
  [ "$(readlink "$opt/current")" = "$code" ]
  readlink -e "$opt/current/install.sh"
}

# site_at <mode>: an install that got as far as this site mode, with the app.env it recorded.
site_at() {
  mkdir -p "$VPS_APPS_ROOT/etc/vps-apps" "$VPS_APPS_ROOT/var/lib/vps-apps"
  printf 'APP=docker\nMODE=\nVA_HOST=a.example.com\nVA_IP=1.2.3.4\n' >"$VPS_APPS_ROOT/etc/vps-apps/app.env"
  printf '%s' "$1" >"$VPS_APPS_ROOT/var/lib/vps-apps/site-mode"
}

@test "install.sh --site-failed shows the failed page while the site is installing or http-only" {
  local mode caddy="$VPS_APPS_ROOT/etc/vps-apps/caddy/Caddyfile"
  for mode in installing http-only; do
    site_at "$mode"
    run bash "$ROOT_DIR/install.sh" --site-failed
    [ "$status" -eq 0 ]
    [ "$(cat "$VPS_APPS_ROOT/var/lib/vps-apps/site-mode")" = failed ]
    grep -qxF 'a.example.com {' "$caddy"
    grep -qF 'rewrite * /failed.html' "$caddy"
  done
}

@test "install.sh --site-failed leaves a server in app mode, or with no site yet, alone" {
  local caddy="$VPS_APPS_ROOT/etc/vps-apps/caddy/Caddyfile"
  site_at app
  mkdir -p "$(dirname "$caddy")"
  printf 'the app labels own the site' >"$caddy"
  run bash "$ROOT_DIR/install.sh" --site-failed
  [ "$status" -eq 0 ]
  [ "$(cat "$VPS_APPS_ROOT/var/lib/vps-apps/site-mode")" = app ]
  [ "$(cat "$caddy")" = 'the app labels own the site' ]
  rm "$VPS_APPS_ROOT/var/lib/vps-apps/site-mode" "$caddy"
  run bash "$ROOT_DIR/install.sh" --site-failed
  [ "$status" -eq 0 ]
  [ ! -e "$caddy" ]
  [ ! -e "$VPS_APPS_ROOT/var/lib/vps-apps/site-mode" ]
}

@test "install.sh --site-failed takes no other argument" {
  site_at installing
  run bash "$ROOT_DIR/install.sh" --site-failed --app docker
  [ "$status" -eq 2 ]
  [ "$(cat "$VPS_APPS_ROOT/var/lib/vps-apps/site-mode")" = installing ]
}

@test "a library that fails to load exits 1 (retryable), not 2" {
  copy="$BATS_TEST_TMPDIR/copy"
  mkdir -p "$copy"
  cp -r "$ROOT_DIR/lib" "$ROOT_DIR/base" "$ROOT_DIR/apps" "$ROOT_DIR/install.sh" "$copy/"
  echo 'return 1' >>"$copy/base/30-sysctl.sh"
  run bash "$copy/install.sh" --app docker --host a.example.com --ip 1.2.3.4 --password-file "$PWF"
  [ "$status" -eq 1 ]
  grep -q "cannot load" "$VPS_APPS_ROOT/var/log/vps-apps-install.log"
}

@test "the real load_code defines every function main calls" {
  cat >"$BATS_TEST_TMPDIR/real.sh" <<RS
set -euo pipefail
. "$ROOT_DIR/install.sh"
VA_APP=docker
load_code
for fn in base_network base_packages base_swap base_sysctl base_docker base_firewall base_proxy base_ssh base_motd \\
  app_prepare app_up_setup app_create_admin app_expose app_ready_check app_compose_files app_domain_added \\
  step_app_create_admin wait_until_ready set_status run_step set_site_mode compose_run \\
  apt_pause_auto_upgrades apt_resume_auto_upgrades; do
  declare -F "\$fn" >/dev/null || { echo "missing \$fn"; exit 1; }
done
for s in "\${VA_STEPS[@]}"; do
  declare -F "\${s#*:}" >/dev/null || { echo "missing step function \$s"; exit 1; }
done
[ "\${#VA_STEPS[@]}" -eq 13 ]
RS
  run bash "$BATS_TEST_TMPDIR/real.sh"
  [ "$status" -eq 0 ]
}

# --- the real docker app hooks ---

load_app() {
  # shellcheck source=../lib/common.sh
  . "$ROOT_DIR/lib/common.sh"
  # shellcheck source=../lib/compose.sh
  . "$ROOT_DIR/lib/compose.sh"
  # shellcheck source=../lib/images.sh
  . "$ROOT_DIR/lib/images.sh"
  # shellcheck source=../base/60-proxy.sh
  . "$ROOT_DIR/base/60-proxy.sh"
  # shellcheck source=../apps/docker/app.sh
  . "$ROOT_DIR/apps/docker/app.sh"
  VA_HOST=a.example.com
  export VA_HOST
  DATA="$(p /opt/vps-apps-data/docker)"
}

@test "the landing page carries the promised copy" {
  page="$ROOT_DIR/apps/docker/www/index.html"
  grep -q '<title>Your Docker server is ready</title>' "$page"
  grep -qF 'caddy: myapp.example.com' "$page"
  grep -qF 'caddy.reverse_proxy: "{{upstreams 3000}}"' "$page"
  grep -qF -- '- web' "$page"
  grep -qF 'rc port open' "$page"
  grep -qF 'rc status' "$page"
  grep -qF 'rc logs' "$page"
  # The landing container owns the server's name; a customer container gets its own name by labels.
  refute_grep -qF 'rc domain add' "$page"
  refute_grep -qF 'caddy: app.example.com' "$page"
}

@test "app_prepare writes the page and an .env with a digest and its ref" {
  load_app
  app_prepare
  grep -q 'Your Docker server is ready' "$DATA/www/index.html"
  grep -Eq '^LANDING_IMAGE=caddy@sha256:[0-9a-f]{64}$' "$DATA/.env"
  grep -qxF 'LANDING_IMAGE_REF=caddy:2-alpine' "$DATA/.env"
  grep -qxF 'VA_SITE_ADDRS="a.example.com"' "$DATA/.env"
}

@test "app_compose_files names the expose file only once the marker exists" {
  load_app
  app_prepare
  run app_compose_files
  [ "${#lines[@]}" -eq 1 ]
  [ "${lines[0]}" = "$ROOT_DIR/apps/docker/compose.yml" ]
  : >"$DATA/exposed"
  run app_compose_files
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[1]}" = "$ROOT_DIR/apps/docker/compose.expose.yml" ]
}

@test "app_expose writes the marker, puts the site in app mode and starts both compose files" {
  load_app
  app_prepare
  app_expose
  [ -f "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = app ]
  # In app mode the base Caddyfile has no block for the host: the labels own it.
  refute_grep -q 'a.example.com' "$(p /etc/vps-apps/caddy/Caddyfile)"
  grep -q "compose -f $ROOT_DIR/apps/docker/compose.yml -f $ROOT_DIR/apps/docker/compose.expose.yml --env-file $DATA/.env up -d" "$STUB_TMP/docker.log"
}

@test "a failed start in app_expose takes the stack down, drops the marker and puts the failed page back" {
  load_app
  app_prepare
  docker() { printf '%s\n' "$*" >>"$STUB_TMP/docker_calls"; return 1; }
  run app_expose
  [ "$status" -ne 0 ]
  grep -q ' down' "$STUB_TMP/docker_calls"
  [ ! -e "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = failed ]
}

@test "the docker app refuses rc domain add and records nothing" {
  load_app
  app_prepare
  before="$(cat "$DATA/.env")"
  : >"$STUB_TMP/docker.log"
  run app_domain_check www.example.org
  [ "$status" -ne 0 ]
  [[ "$output" == *"give a domain to your own container with the caddy labels shown on the landing page"* ]]
  run app_domain_added www.example.org
  [ "$status" -ne 0 ]
  [[ "$output" == *"give a domain to your own container with the caddy labels shown on the landing page"* ]]
  [ "$(cat "$DATA/.env")" = "$before" ]
  [ ! -s "$STUB_TMP/docker.log" ]
}

@test "app_ready_check needs the landing page over HTTPS on the server own name" {
  load_app
  curl() { printf '%s\n' "$*" >"$BATS_TEST_TMPDIR/curl_args"; printf 'Your Docker server is ready'; }
  app_ready_check
  grep -qF -- '--resolve a.example.com:443:127.0.0.1 https://a.example.com/' "$BATS_TEST_TMPDIR/curl_args"
  curl() { printf 'something else'; }
  run app_ready_check
  [ "$status" -ne 0 ]
}

@test "app_ready_check fails when curl fails, even if it printed the title" {
  load_app
  curl() { printf 'Your Docker server is ready'; return 23; }
  run app_ready_check
  [ "$status" -ne 0 ]
}

@test "app_up_setup and app_create_admin do nothing" {
  load_app
  app_up_setup
  app_create_admin "$BATS_TEST_TMPDIR/password"
  [ ! -e "$STUB_TMP/docker.log" ]
}

# page_example: the compose example on the landing page (the <pre id="compose-example"> block),
# as a customer copies it.
page_example() {
  sed -n '/<pre id="compose-example">/,/<\/pre>/p' "$ROOT_DIR/apps/docker/www/index.html" |
    sed -e 's#^<pre id="compose-example"><code>##' -e 's#</code></pre>$##'
}

@test "the landing page's compose example restarts after a reboot and uses the proxy's network and labels" {
  ex="$(page_example)"
  [ -n "$ex" ]
  grep -qxF '    restart: unless-stopped' <<<"$ex"
  grep -qxF '      caddy: myapp.example.com' <<<"$ex"
  grep -qxF '      caddy.reverse_proxy: "{{upstreams 3000}}"' <<<"$ex"
  grep -qxF '      - web' <<<"$ex"
  grep -qxF '    external: true' <<<"$ex"
  # No published port: the proxy reaches the container over web.
  refute_grep -q 'ports:' <<<"$ex"
  # The network the proxy step creates and the proxy reads its labels from.
  grep -qF 'docker network create web' "$ROOT_DIR/base/60-proxy.sh"
  grep -qxF '      CADDY_INGRESS_NETWORKS: web' "$ROOT_DIR/base/proxy/compose.yml"
  # Plain text a browser shows as is: nothing to unescape.
  refute_grep -qE '[<>&]' <<<"$ex"
}

@test "the landing page's compose example is a valid compose file" {
  local d docker
  while IFS= read -r d; do
    [ "$d" = "$BATS_TEST_DIRNAME/stubs" ] && continue
    [ -x "$d/docker" ] && { docker="$d/docker"; break; }
  done < <(tr ':' '\n' <<<"$PATH")
  [ -n "${docker:-}" ] || skip "no real docker on this machine"
  mkdir -p "$BATS_TEST_TMPDIR/myapp"
  page_example >"$BATS_TEST_TMPDIR/myapp/compose.yml"
  f="$BATS_TEST_TMPDIR/myapp/compose.yml"
  if command -v wslpath >/dev/null; then f="$(wslpath -w "$f")"; fi
  cfg="$("$docker" compose -f "$f" config --format json)"
  [ "$(jq -r '.services.app.restart' <<<"$cfg")" = unless-stopped ]
  [ "$(jq -r '.networks.web.external' <<<"$cfg")" = true ]
}

@test "the landing page says how to save and start the example, step by step" {
  page="$ROOT_DIR/apps/docker/www/index.html"
  grep -qF 'compose.yml' "$page"
  grep -qF 'docker compose up -d' "$page"
  grep -qF 'mkdir -p /opt/myapp' "$page"
  grep -qF 'cd /opt/myapp' "$page"
  grep -qF 'A record' "$page"
  # Every rc command it names is one rc has.
  for c in $(grep -oE 'rc [a-z]+' "$page" | sort -u | cut -d' ' -f2); do
    [ -f "$ROOT_DIR/bin/rc.d/$c.sh" ]
  done
  grep -qF 'rc logs myapp-app-1' "$page"
}
