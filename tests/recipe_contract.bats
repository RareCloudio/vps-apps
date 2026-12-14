#!/usr/bin/env bats
# The recipes already in the hosting panel run their bootstrap against today's code for months. Each
# fixture in tests/fixtures is the exact text of a recipe that went into the panel (rendered with
# bin/render-recipe, Virtualizor tokens still in it). Its bootstrap runs here against the current
# install.sh, with only the base steps and the app replaced by stubs, and the arguments and the exit
# code mapping must still match. A fixture stays while recipes rendered from it are in the panel
# (CONTRIBUTING.md).
load test_helper

STATE=/var/lib/vps-apps
# The bootstrap of these recipes writes the status file under its old name; today's code writes the
# current name, and the old one too while it exists (lib/steps.sh).
STATUS=/var/lib/vps-apps/public/.well-known/rarecloud-app-status
NEW_STATUS=/var/lib/vps-apps/public/.well-known/app-status
STABLE=fedcba9876543210fedcba9876543210fedcba98

setup() {
  shopt -u patsub_replacement 2>/dev/null || true
  local repo="$BATS_TEST_DIRNAME/.." code="$STUB_TMP/tar_src" fn
  # The code the bootstrap downloads: today's install.sh and libraries, with the base steps and the
  # app replaced by functions that only log what they were given.
  mkdir -p "$code/base" "$code/apps/docker"
  cp -r "$repo/install.sh" "$repo/lib" "$code/"
  cp -r "$repo/base/files" "$repo/base/proxy" "$code/base/"
  # The real proxy step's code, under a name install.sh does not load (it loads base/NN-*.sh), for
  # the stubs below to render the real Caddyfile.
  cp "$repo/base/60-proxy.sh" "$code/base/real-proxy.sh"
  {
    for fn in base_network base_packages base_swap base_sysctl base_docker base_firewall \
      base_ssh base_motd app_prepare app_up_setup app_ready_check; do
      printf '%s() { stub_step %s "$@"; }\n' "$fn" "$fn"
    done
    cat <<SH
# stub_step <name> [args...]: logs the call and fails when $BATS_TEST_TMPDIR/fail_step names it. It
# hangs when $BATS_TEST_TMPDIR/hang_step names it.
stub_step() {
  printf '%s host=%s ip=%s email=%s args=%s\n' "\$1" "\$VA_HOST" "\$VA_IP" "\$VA_ADMIN_EMAIL" "\${*:2}" \
    >>"$BATS_TEST_TMPDIR/steps.log"
  [ "\$(cat "$BATS_TEST_TMPDIR/hang_step" 2>/dev/null)" != "\$1" ] || sleep 60
  [ "\$(cat "$BATS_TEST_TMPDIR/fail_step" 2>/dev/null)" != "\$1" ]
}
VA_STUB_DIR="\$(cd "\$(dirname "\${BASH_SOURCE[0]}")" && pwd)"
# real_site_mode <mode>: with $BATS_TEST_TMPDIR/real_caddy, the real set_site_mode writes the proxy's
# Caddyfile, as base_proxy and app_expose do on a server.
real_site_mode() {
  [ -f "$BATS_TEST_TMPDIR/real_caddy" ] || return 0
  ( . "\$VA_STUB_DIR/real-proxy.sh" && set_site_mode "\$1" )
}
base_proxy() {
  stub_step base_proxy || return 1
  real_site_mode installing
}
# app_create_admin gets the password file: the stub logs what it holds.
app_create_admin() {
  stub_step app_create_admin "pw=\$(cat "\$1")"
}
# The real app_expose leaves the site in app mode; wait_until_ready checks it.
app_expose() {
  stub_step app_expose || return 1
  real_site_mode app || return 1
  printf app >"\$(p /var/lib/vps-apps/site-mode)"
}
SH
  } >"$code/base/00-stubs.sh"
  mkdir -p "$code/apps/n8n"
  : >"$code/apps/docker/app.sh"
  : >"$code/apps/n8n/app.sh"
  mkdir -p "$VPS_APPS_ROOT/etc"
  printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$VPS_APPS_ROOT/etc/os-release"
}

# run_fixture <fixture> [email]: fill in the Virtualizor tokens as the panel does and run it with sh.
run_fixture() {
  local body
  body="$(cat "$BATS_TEST_DIRNAME/fixtures/$1"; printf x)"
  body="${body%x}"
  body="${body//'{{root_pass}}'/Secret9A}"
  body="${body//'{{vps_hostname}}'/h1.example.com}"
  body="${body//'{{username}}'/${2-}}"
  printf '%s' "$body" >"$BATS_TEST_TMPDIR/recipe.sh"
  sh "$BATS_TEST_TMPDIR/recipe.sh" >"$BATS_TEST_TMPDIR/recipe.out" 2>&1
}

bootstrap() { VA_READY_INTERVAL=0 bash "$VPS_APPS_ROOT/usr/local/sbin/vps-apps-bootstrap"; }
# status_now: what the proxy serves at both status paths (its try_files), so what the platform and the
# customer see: the old file while it exists, else the current one.
status_now() {
  if [ -f "$VPS_APPS_ROOT$STATUS" ]; then cat "$VPS_APPS_ROOT$STATUS"; else cat "$VPS_APPS_ROOT$NEW_STATUS"; fi
}

# assert_moved <status>: the status sits under its current name only, with <status>.
assert_moved() {
  [ ! -e "$VPS_APPS_ROOT$STATUS" ]
  [ "$(cat "$VPS_APPS_ROOT$NEW_STATUS")" = "$1" ]
}

@test "recipe-stable-2026-12: a good install ends ready with the arguments the recipe hands over" {
  run_fixture recipe-stable-2026-12.sh Owner@Example.com
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = ready ]
  grep -q "codeload.github.com/RareCloudio/vps-apps/tar.gz/$STABLE\$" "$STUB_TMP/curl.log"
  grep -qx 'app_create_admin host=h1.example.com ip=192.0.2.207 email=owner@example.com args=pw=Secret9A' \
    "$BATS_TEST_TMPDIR/steps.log"
  grep -qx 'app_expose host=h1.example.com ip=192.0.2.207 email=owner@example.com args=' "$BATS_TEST_TMPDIR/steps.log"
  grep -qx 'APP=docker' "$VPS_APPS_ROOT/etc/vps-apps/app.env"
  grep -qx 'VA_HOST=h1.example.com' "$VPS_APPS_ROOT/etc/vps-apps/app.env"
  [ ! -e "$VPS_APPS_ROOT/etc/vps-apps/password" ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
  [ "$(cat "$VPS_APPS_ROOT$STATE/finished")" = ready ]
  assert_moved ready
}

@test "recipe-stable-2026-12: exit 2 from install.sh (an app it does not know) is final as failed:args" {
  run_fixture recipe-stable-2026-12.sh
  sed -i 's/^APP=.*/APP=nosuchapp/' "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 2 ]
  [ "$(status_now)" = failed:args ]
  [ ! -e "$BATS_TEST_TMPDIR/steps.log" ]
  [ ! -e "$VPS_APPS_ROOT/etc/vps-apps/password" ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
  [ "$(cat "$VPS_APPS_ROOT$STATE/finished")" = failed:args ]
  assert_moved failed:args
}

@test "recipe-stable-2026-12: exit 3 from install.sh (not Ubuntu 24.04) is final as failed:os" {
  run_fixture recipe-stable-2026-12.sh
  printf 'ID=debian\nVERSION_ID="12"\n' >"$VPS_APPS_ROOT/etc/os-release"
  run bootstrap
  [ "$status" -eq 3 ]
  [ "$(status_now)" = failed:os ]
  [ ! -e "$VPS_APPS_ROOT/etc/vps-apps/password" ]
  # The final failure calls the real install.sh --site-failed: it must accept the flag.
  refute_grep -q 'could not switch the page to failed' <<<"$output"
}

@test "recipe-stable-2026-12: an n8n recipe hands its MODE to install.sh as --mode" {
  run_fixture recipe-stable-2026-12.sh
  sed -i -e 's/^APP=.*/APP=n8n/' -e 's/^MODE=.*/MODE=pro/' "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = ready ]
  grep -qx 'APP=n8n' "$VPS_APPS_ROOT/etc/vps-apps/app.env"
  grep -qx 'MODE=pro' "$VPS_APPS_ROOT/etc/vps-apps/app.env"
}

@test "recipe-stable-2026-12: a MODE install.sh refuses is final as failed:args" {
  run_fixture recipe-stable-2026-12.sh
  sed -i 's/^MODE=.*/MODE=pro/' "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 2 ]
  [ "$(status_now)" = failed:args ]
  [ ! -e "$BATS_TEST_TMPDIR/steps.log" ]
}

@test "recipe-stable-2026-12: a failed step is retried, then installs on a later attempt" {
  run_fixture recipe-stable-2026-12.sh
  echo base_docker >"$BATS_TEST_TMPDIR/fail_step"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = failed:docker ]
  # Today's install.sh wrote its failure to both names, and the old one stays while the timer runs.
  [ "$(cat "$VPS_APPS_ROOT$STATUS")" = failed:docker ]
  [ "$(cat "$VPS_APPS_ROOT$NEW_STATUS")" = failed:docker ]
  [ -f "$VPS_APPS_ROOT/etc/vps-apps/password" ]
  refute_grep -q 'disable' "$STUB_TMP/systemctl.log"
  [ ! -e "$VPS_APPS_ROOT$STATE/finished" ]
  rm "$BATS_TEST_TMPDIR/fail_step"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = ready ]
  [ "$(grep -c '^base_network ' "$BATS_TEST_TMPDIR/steps.log")" -eq 1 ]
  [ "$(grep -c '^base_docker ' "$BATS_TEST_TMPDIR/steps.log")" -eq 2 ]
  [ ! -e "$VPS_APPS_ROOT/etc/vps-apps/password" ]
  assert_moved ready
}

@test "recipe-stable-2026-12: the last failed attempt keeps install.sh's failed:<step>, then the status moves" {
  run_fixture recipe-stable-2026-12.sh
  echo base_docker >"$BATS_TEST_TMPDIR/fail_step"
  echo 29 >"$VPS_APPS_ROOT$STATE/attempts"
  date +%s >"$VPS_APPS_ROOT$STATE/first-attempt"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = failed:docker ]
  [ "$(cat "$VPS_APPS_ROOT$STATE/finished")" = failed:docker ]
  assert_moved failed:docker
}

# The bootstrap writes failed:timeout to the old name only, after install.sh was killed: the proxy
# serves it from there, and the after-finish step of today's code moves it to the current name.
@test "recipe-stable-2026-12: a hung install ends as failed:timeout under both names in turn" {
  run_fixture recipe-stable-2026-12.sh
  echo base_docker >"$BATS_TEST_TMPDIR/hang_step"
  echo 29 >"$VPS_APPS_ROOT$STATE/attempts"
  echo $(($(date +%s) - 2697)) >"$VPS_APPS_ROOT$STATE/first-attempt"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = failed:timeout ]
  [ "$(cat "$VPS_APPS_ROOT$STATE/finished")" = failed:timeout ]
  assert_moved failed:timeout
}

@test "recipe-stable-2026-12: when the timer cannot be turned off, the old name stays and keeps the latest value" {
  run_fixture recipe-stable-2026-12.sh
  echo 1 >"$STUB_TMP/systemctl_disable_rc"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(cat "$VPS_APPS_ROOT$STATUS")" = ready ]
  [ "$(cat "$VPS_APPS_ROOT$NEW_STATUS")" = ready ]
  # A later run of the old bootstrap reads ready from the old name and only finishes again.
  : >"$BATS_TEST_TMPDIR/steps.log"
  run bootstrap
  [ "$status" -eq 0 ]
  [ ! -s "$BATS_TEST_TMPDIR/steps.log" ]
  [ "$(status_now)" = ready ]
}

# After the move, the old recipe's bootstrap is still on disk: its timer is off, but its service can
# be started by hand. It reads and writes only the file name it was written with, so the move points
# it at the current name first. On a ready server it must still see ready and only finish, never
# write failed:args (no password file is left) over a healthy server.
@test "recipe-stable-2026-12: after the move, the old bootstrap run again still sees ready and changes nothing" {
  run_fixture recipe-stable-2026-12.sh
  run bootstrap
  [ "$status" -eq 0 ]
  assert_moved ready
  [ "$(stat -c %a "$VPS_APPS_ROOT/usr/local/sbin/vps-apps-bootstrap")" = 755 ]
  : >"$BATS_TEST_TMPDIR/steps.log"
  run bootstrap
  [ "$status" -eq 0 ]
  [ ! -s "$BATS_TEST_TMPDIR/steps.log" ]
  assert_moved ready
  [ "$(cat "$VPS_APPS_ROOT$STATE/finished")" = ready ]
}

# The other tests have no Caddyfile, which status_migrate takes as nothing to wait for. Here the proxy
# step and app_expose write the real one, which serves the current name, so the move runs on the
# path a real server takes.
@test "recipe-stable-2026-12: with the proxy's real Caddyfile, a good install ends ready under the current name" {
  : >"$BATS_TEST_TMPDIR/real_caddy"
  run_fixture recipe-stable-2026-12.sh
  run bootstrap
  [ "$status" -eq 0 ]
  grep -qF '@status path /.well-known/rarecloud-app-status /.well-known/app-status' "$VPS_APPS_ROOT/etc/vps-apps/caddy/Caddyfile"
  [ "$(cat "$VPS_APPS_ROOT$STATE/site-mode")" = app ]
  [ "$(cat "$VPS_APPS_ROOT$STATE/finished")" = ready ]
  assert_moved ready
}
