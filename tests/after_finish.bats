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

@test "the hook uses no network command" {
  refute_grep -qE '\b(curl|wget|nc|ssh|ip)\b' <(grep -v '^ *#' "$HOOK")
}
