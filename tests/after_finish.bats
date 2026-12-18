#!/usr/bin/env bats
load test_helper

HOOK="$BATS_TEST_DIRNAME/../lib/after-finish.sh"
FINISHED=/var/lib/vps-apps/finished

run_hook() { env -i PATH="$PATH" VPS_APPS_ROOT="$VPS_APPS_ROOT" VPS_APPS_FINAL_STATUS="$1" bash "$HOOK"; }

@test "the marker holds the final status, mode 0644" {
  run run_hook ready
  [ "$status" -eq 0 ]
  [ "$(cat "$VPS_APPS_ROOT$FINISHED")" = ready ]
  [ "$(stat -c %a "$VPS_APPS_ROOT$FINISHED")" = 644 ]
  run run_hook failed:ready-check
  [ "$status" -eq 0 ]
  [ "$(cat "$VPS_APPS_ROOT$FINISHED")" = failed:ready-check ]
}

@test "the marker is replaced by a rename and leaves no temp file behind" {
  mkdir -p "$VPS_APPS_ROOT/var/lib/vps-apps"
  printf 'old' >"$VPS_APPS_ROOT$FINISHED"
  ln "$VPS_APPS_ROOT$FINISHED" "$BATS_TEST_TMPDIR/old-link"
  run run_hook failed:download
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/old-link")" = old ]
  [ "$(cat "$VPS_APPS_ROOT$FINISHED")" = failed:download ]
  [ "$(find "$VPS_APPS_ROOT/var/lib/vps-apps" -name '.*' | wc -l)" -eq 0 ]
}

@test "a status that is not ready or failed:<name> is written as unknown" {
  local s
  for s in '' 'installing' 'ready
x' 'failed:' 'failed:a b' '../x'; do
    run run_hook "$s"
    [ "$status" -eq 0 ]
    [ "$(cat "$VPS_APPS_ROOT$FINISHED")" = unknown ]
  done
}

@test "the marker is readable even under the bootstrap's umask 077" {
  run bash -c 'umask 077; env -i PATH="$PATH" VPS_APPS_ROOT="$1" VPS_APPS_FINAL_STATUS=ready bash "$2"' _ "$VPS_APPS_ROOT" "$HOOK"
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$VPS_APPS_ROOT$FINISHED")" = 644 ]
}

@test "the password and session files an interrupted app hook left in an app's data dir are removed" {
  d="$VPS_APPS_ROOT/opt/vps-apps-data/coolify"
  mkdir -p "$d" "$VPS_APPS_ROOT/opt/vps-apps-data/nextcloud"
  : >"$d/.admin-pw.AbC123"
  : >"$d/.jar.XyZ789"
  : >"$VPS_APPS_ROOT/opt/vps-apps-data/nextcloud/.admin-pw.Q1"
  : >"$d/.env"
  run run_hook ready
  [ "$status" -eq 0 ]
  [ -z "$(find "$VPS_APPS_ROOT/opt/vps-apps-data" -name '.admin-pw.*' -o -name '.jar.*')" ]
  [ -e "$d/.env" ]
  # No data dir at all is fine too.
  rm -rf "$VPS_APPS_ROOT/opt"
  run run_hook ready
  [ "$status" -eq 0 ]
}

@test "the hook uses no network command" {
  refute_grep -qE '\b(curl|wget|nc|ssh|ip)\b' <(grep -v '^ *#' "$HOOK")
}

# The bootstrap of a recipe rendered before the status file got its current name writes the old name
# (lib/steps.sh). It runs this hook after its last write and after turning its timer off.
OLD=/var/lib/vps-apps/public/.well-known/rarecloud-app-status
NEW=/var/lib/vps-apps/public/.well-known/app-status

# run_hook_stubs <status>: run_hook, with the stubs' state directory for systemctl.
run_hook_stubs() {
  env -i PATH="$PATH" STUB_TMP="$STUB_TMP" VPS_APPS_ROOT="$VPS_APPS_ROOT" VPS_APPS_FINAL_STATUS="$1" bash "$HOOK"
}

old_status() {
  mkdir -p "$VPS_APPS_ROOT/var/lib/vps-apps/public/.well-known" "$VPS_APPS_ROOT/etc/systemd/system"
  printf '%s' installing >"$VPS_APPS_ROOT$NEW"
  printf '%s' "$1" >"$VPS_APPS_ROOT$OLD"
  chmod 0644 "$VPS_APPS_ROOT$NEW" "$VPS_APPS_ROOT$OLD"
  : >"$VPS_APPS_ROOT/etc/systemd/system/vps-apps-install.timer"
  printf 'disabled\n' >"$STUB_TMP/systemctl_is-enabled"
  printf 'inactive\n' >"$STUB_TMP/systemctl_is-active"
}

@test "the hook moves a status written under the old name to the new one once the timer is off" {
  old_status failed:timeout
  run run_hook_stubs failed:timeout
  [ "$status" -eq 0 ]
  [ "$(cat "$VPS_APPS_ROOT$FINISHED")" = failed:timeout ]
  [ ! -e "$VPS_APPS_ROOT$OLD" ]
  [ "$(cat "$VPS_APPS_ROOT$NEW")" = failed:timeout ]
  [ "$(stat -c %a "$VPS_APPS_ROOT$NEW")" = 644 ]
}

@test "the hook keeps the old name while the timer is on, and still writes the marker" {
  old_status ready
  printf 'enabled\n' >"$STUB_TMP/systemctl_is-enabled"
  run run_hook_stubs ready
  [ "$status" -eq 0 ]
  [ "$(cat "$VPS_APPS_ROOT$FINISHED")" = ready ]
  [ "$(cat "$VPS_APPS_ROOT$OLD")" = ready ]
  [ "$(cat "$VPS_APPS_ROOT$NEW")" = installing ]
}

@test "the hook changes nothing about the status on a server that has only the new name" {
  mkdir -p "$VPS_APPS_ROOT/var/lib/vps-apps/public/.well-known"
  printf '%s' ready >"$VPS_APPS_ROOT$NEW"
  run run_hook_stubs ready
  [ "$status" -eq 0 ]
  [ "$(cat "$VPS_APPS_ROOT$NEW")" = ready ]
  [ ! -e "$VPS_APPS_ROOT$OLD" ]
  [ ! -e "$STUB_TMP/systemctl.log" ]
}

# The installer pauses the first-boot automatic upgrades while it runs (lib/apt.sh) and resumes them
# when it ends. One killed past its timeout cannot, and this hook is what runs next.
PAUSED=/var/lib/vps-apps/apt-paused

@test "the hook resumes the automatic upgrades an installer killed mid-run left paused, with one upgrade run" {
  mkdir -p "$VPS_APPS_ROOT/var/lib/vps-apps"
  : >"$VPS_APPS_ROOT$PAUSED"
  printf 'enabled\n' >"$STUB_TMP/systemctl_is-enabled"
  run run_hook_stubs failed:timeout
  [ "$status" -eq 0 ]
  grep -qxF 'start --no-block apt-daily.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'start --no-block apt-daily-upgrade.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'start --no-block unattended-upgrades.service' "$STUB_TMP/systemctl.log"
  grep -qxF 'start --no-block apt-daily-upgrade.service' "$STUB_TMP/systemctl.log"
  [ ! -e "$VPS_APPS_ROOT$PAUSED" ]
  [ "$(cat "$VPS_APPS_ROOT$FINISHED")" = failed:timeout ]
}

@test "the hook starts nothing when the installer resumed the automatic upgrades itself" {
  run run_hook_stubs ready
  [ "$status" -eq 0 ]
  [ ! -e "$STUB_TMP/systemctl.log" ]
}
