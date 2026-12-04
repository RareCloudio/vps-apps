#!/usr/bin/env bats
# The recipes already in the hosting panel run their bootstrap against today's code for months. Each
# fixture in tests/fixtures is the exact text of a recipe that went into the panel (rendered with
# bin/render-recipe, Virtualizor tokens still in it). Its bootstrap runs here against the current
# install.sh, with only the base steps and the app replaced by stubs, and the arguments and the exit
# code mapping must still match. A fixture stays while recipes rendered from it are in the panel
# (CONTRIBUTING.md).
load test_helper

STATE=/var/lib/vps-apps
STATUS=/var/lib/vps-apps/public/.well-known/rarecloud-app-status
STABLE=fedcba9876543210fedcba9876543210fedcba98

setup() {
  shopt -u patsub_replacement 2>/dev/null || true
  local repo="$BATS_TEST_DIRNAME/.." code="$STUB_TMP/tar_src" fn
  # The code the bootstrap downloads: today's install.sh and libraries, with the base steps and the
  # app replaced by functions that only log what they were given.
  mkdir -p "$code/base" "$code/apps/docker"
  cp -r "$repo/install.sh" "$repo/lib" "$code/"
  cp -r "$repo/base/files" "$code/base/"
  {
    for fn in base_network base_packages base_swap base_sysctl base_docker base_firewall base_proxy \
      base_ssh base_motd app_prepare app_up_setup app_ready_check; do
      printf '%s() { stub_step %s "$@"; }\n' "$fn" "$fn"
    done
    cat <<SH
# stub_step <name> [args...]: logs the call and fails when $BATS_TEST_TMPDIR/fail_step names it.
stub_step() {
  printf '%s host=%s ip=%s email=%s args=%s\n' "\$1" "\$VA_HOST" "\$VA_IP" "\$VA_ADMIN_EMAIL" "\${*:2}" \
    >>"$BATS_TEST_TMPDIR/steps.log"
  [ "\$(cat "$BATS_TEST_TMPDIR/fail_step" 2>/dev/null)" != "\$1" ]
}
# app_create_admin gets the password file: the stub logs what it holds.
app_create_admin() {
  stub_step app_create_admin "pw=\$(cat "\$1")"
}
# The real app_expose leaves the site in app mode; wait_until_ready checks it.
app_expose() {
  stub_step app_expose || return 1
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
status_now() { cat "$VPS_APPS_ROOT$STATUS"; }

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
}
