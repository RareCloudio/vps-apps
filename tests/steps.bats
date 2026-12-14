#!/usr/bin/env bats
load test_helper

setup() {
  # shellcheck source=../lib/common.sh
  . "$BATS_TEST_DIRNAME/../lib/common.sh"
  # shellcheck source=../lib/steps.sh
  . "$BATS_TEST_DIRNAME/../lib/steps.sh"
  COUNTER="$BATS_TEST_TMPDIR/counter"
  : >"$COUNTER"
}

bump() { echo x >>"$COUNTER"; }
count() { grep -c "^$1\$" "$COUNTER" || true; }
mark() { echo "$1" >>"$COUNTER"; }
boom() { return 1; }

current_status() { cat "$(p /var/lib/vps-apps/public/.well-known/app-status)"; }

@test "run_step runs once and skips on re-run" {
  run_step one bump
  run_step one bump
  [ "$(wc -l <"$COUNTER" | tr -d ' ')" = 1 ]
  [ -f "$(p /var/lib/vps-apps/steps/one.done)" ]
}

@test "a failing step writes failed:<name> and no marker" {
  run run_step bad boom
  [ "$status" -eq 1 ]
  [ "$(current_status)" = "failed:bad" ]
  [ ! -e "$(p /var/lib/vps-apps/steps/bad.done)" ]
}

@test "a re-run after a failure runs only the failed step and the later ones" {
  echo 1 >"$BATS_TEST_TMPDIR/fail"
  s_first() { mark first; }
  s_second() { mark second; [ "$(cat "$BATS_TEST_TMPDIR/fail")" = 0 ]; }
  s_third() { mark third; }
  run_step first s_first
  run_step second s_second || true
  [ "$(current_status)" = "failed:second" ]
  echo 0 >"$BATS_TEST_TMPDIR/fail"
  run_step first s_first
  run_step second s_second
  run_step third s_third
  [ "$(count first)" = 1 ]
  [ "$(count second)" = 2 ]
  [ "$(count third)" = 1 ]
  [ -f "$(p /var/lib/vps-apps/steps/second.done)" ]
  [ -f "$(p /var/lib/vps-apps/steps/third.done)" ]
}

@test "a failing command in the middle of a step aborts it and fails the step" {
  multi() { false; mark after; }
  # Called plainly (not via `run` or `||`): bash ignores errexit inside conditions.
  set +e
  run_step multi multi
  rc=$?
  set -e
  [ "$rc" -eq 1 ]
  [ "$(count after)" = 0 ]
  [ "$(current_status)" = "failed:multi" ]
  [ ! -e "$(p /var/lib/vps-apps/steps/multi.done)" ]
}

@test "run_step keeps the caller's errexit setting" {
  ok() { true; }
  set -e
  run_step keep ok
  case $- in *e*) ;; *) false ;; esac
  set +e
  run_step keep2 ok
  case $- in *e*) false ;; esac
}

@test "set_status leaves no temp file behind, in the served dir or the state dir" {
  set_status installing
  set_status ready
  [ -z "$(find "$(p /var/lib/vps-apps)" -name '.status.*')" ]
  [ "$(ls -A "$(p /var/lib/vps-apps/public/.well-known)")" = "app-status" ]
}

# The bootstrap of a recipe rendered before the status got its current name (still in hosting
# panels) and an older release write the old name. While it exists it must hold the latest value:
# the old bootstrap reads only it to decide whether to keep ready or install.sh's failed:<step>.
@test "set_status writes the old name too, last and with the same value, only while it exists" {
  local new old
  new="$(p /var/lib/vps-apps/public/.well-known/app-status)"
  old="$(p /var/lib/vps-apps/public/.well-known/rarecloud-app-status)"
  set_status installing
  [ ! -e "$old" ]
  [ "$(status_read)" = installing ]
  printf '%s' failed:download >"$old"
  [ "$(status_read)" = failed:download ]
  # The old file is written after the current one: a reader of the old file never sees a value the
  # current one does not have yet.
  mv() { printf '%s\n' "${*: -1}" >>"$BATS_TEST_TMPDIR/mv.log"; command mv "$@"; }
  set_status failed:docker
  unset -f mv
  [ "$(cat "$BATS_TEST_TMPDIR/mv.log")" = "$(printf '%s\n%s' "$new" "$old")" ]
  [ "$(cat "$new")" = failed:docker ]
  [ "$(cat "$old")" = failed:docker ]
  [ "$(stat -c %a "$old")" = 644 ]
  [ -z "$(find "$(p /var/lib/vps-apps)" -name '.status.*')" ]
}

# migrate_ready <timer state>: a server whose old-name status file holds failed:timeout, whose
# current file says installing, and whose installer timer is in <timer state> ("none": no timer).
migrate_ready() {
  set_status installing
  printf '%s' failed:timeout >"$(status_path_old)"
  chmod 0644 "$(status_path_old)"
  if [ "$1" != none ]; then
    mkdir -p "$(p /etc/systemd/system)"
    : >"$(p /etc/systemd/system/vps-apps-install.timer)"
    printf '%s\n' "${1%/*}" >"$STUB_TMP/systemctl_is-enabled"
    printf '%s\n' "${1#*/}" >"$STUB_TMP/systemctl_is-active"
  fi
}

@test "status_migrate moves the old file over the current one once the installer's timer is off" {
  migrate_ready disabled/inactive
  run status_migrate
  [ "$status" -eq 0 ]
  [ ! -e "$(status_path_old)" ]
  [ "$(cat "$(status_path)")" = failed:timeout ]
  [ "$(stat -c %a "$(status_path)")" = 644 ]
  [ "$(status_read)" = failed:timeout ]
  grep -qF 'status: moved' "$(p /var/log/vps-apps-install.log)"
}

@test "status_migrate moves it on a server with no installer timer (installed by hand)" {
  migrate_ready none
  run status_migrate
  [ "$status" -eq 0 ]
  [ ! -e "$(status_path_old)" ]
  [ "$(cat "$(status_path)")" = failed:timeout ]
}

# A timer that is disabled or masked can no longer start the bootstrap; one that is not running
# (is-active says inactive, or failed) is not starting it now. Any other answer (activating,
# deactivating, none at all when systemd cannot be asked) keeps the old file.
@test "status_migrate moves it once the timer is disabled or masked, and not running" {
  local state
  for state in disabled/inactive masked/inactive disabled/failed masked/failed; do
    rm -f "$(status_path)" "$STUB_TMP/systemctl.log"
    migrate_ready "$state"
    run status_migrate
    [ "$status" -eq 0 ]
    [ ! -e "$(status_path_old)" ]
    [ "$(cat "$(status_path)")" = failed:timeout ]
    grep -qxF 'is-active vps-apps-install.timer' "$STUB_TMP/systemctl.log"
  done
}

@test "status_migrate keeps the old file while the bootstrap can still write it" {
  local state
  for state in enabled/active enabled/inactive disabled/active disabled/reloading disabled/activating     disabled/deactivating /inactive disabled/; do
    migrate_ready "$state"
    run status_migrate
    [ "$status" -eq 1 ]
    [ "$(cat "$(status_path_old)")" = failed:timeout ]
    [ "$(cat "$(status_path)")" = installing ]
    [ "$(status_read)" = failed:timeout ]
  done
}

@test "status_migrate keeps the old file while the proxy's Caddyfile serves only the old path" {
  migrate_ready none
  mkdir -p "$(p /etc/vps-apps/caddy)"
  printf ':80 {\n\thandle /.well-known/rarecloud-app-status {\n\t\tfile_server\n\t}\n}\n' >"$(p /etc/vps-apps/caddy/Caddyfile)"
  run status_migrate
  [ "$status" -eq 1 ]
  [ "$(cat "$(status_path_old)")" = failed:timeout ]
  # shellcheck source=../base/60-proxy.sh
  . "$BATS_TEST_DIRNAME/../base/60-proxy.sh"
  set_site_mode app
  run status_migrate
  [ "$status" -eq 0 ]
  [ ! -e "$(status_path_old)" ]
  [ "$(cat "$(status_path)")" = failed:timeout ]
}

@test "status_migrate does nothing without an old file" {
  set_status ready
  run status_migrate
  [ "$status" -eq 0 ]
  [ "$(cat "$(status_path)")" = ready ]
  [ ! -e "$(status_path_old)" ]
}

@test "the status has no trailing newline and is replaced by rename" {
  f="$(p /var/lib/vps-apps/public/.well-known/app-status)"
  set_status installing
  inode1="$(stat -c %i "$f")"
  set_status ready
  inode2="$(stat -c %i "$f")"
  [ "$inode1" != "$inode2" ]
  [ "$(tail -c1 "$f" | od -An -c | tr -d ' ')" = "y" ]
  [ "$(cat "$f")" = "ready" ]
}

@test "log appends an ISO-8601 UTC timestamp and the message" {
  log hello world
  grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z hello world$' "$(p /var/log/vps-apps-install.log)"
}

@test "write_atomic stores stdin with the mode and leaves no temp file" {
  mkdir -p "$BATS_TEST_TMPDIR/d"
  printf 'hello\n' | write_atomic "$BATS_TEST_TMPDIR/d/f" 0640
  [ "$(cat "$BATS_TEST_TMPDIR/d/f")" = hello ]
  [ "$(stat -c %a "$BATS_TEST_TMPDIR/d/f")" = 640 ]
  [ "$(find "$BATS_TEST_TMPDIR/d" -type f | wc -l)" -eq 1 ]
}

@test "write_atomic replaces the old content whole and cleans up when it fails" {
  mkdir -p "$BATS_TEST_TMPDIR/d"
  printf 'old' >"$BATS_TEST_TMPDIR/d/f"
  run bash -c '. "$1"; printf new | write_atomic "$2" zzz' _ "$BATS_TEST_DIRNAME/../lib/common.sh" "$BATS_TEST_TMPDIR/d/f"
  [ "$status" -ne 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/d/f")" = old ]
  [ "$(find "$BATS_TEST_TMPDIR/d" -type f | wc -l)" -eq 1 ]
  printf 'new' | write_atomic "$BATS_TEST_TMPDIR/d/f" 0644
  [ "$(cat "$BATS_TEST_TMPDIR/d/f")" = new ]
}

# old_bootstrap: the bootstrap of the recipe in tests/fixtures, as that recipe left it on the server.
old_bootstrap() {
  mkdir -p "$(p /usr/local/sbin)"
  sed -n "/^cat >.*vps-apps-bootstrap\" <<'VPS_APPS_BOOTSTRAP_END_7f3a'\$/,/^VPS_APPS_BOOTSTRAP_END_7f3a\$/p" \
    "$BATS_TEST_DIRNAME/fixtures/recipe-stable-2026-12.sh" | sed '1d;$d' >"$(p /usr/local/sbin/vps-apps-bootstrap)"
  chmod 0755 "$(p /usr/local/sbin/vps-apps-bootstrap)"
}

# The old bootstrap reads only the old name: once the file moves, it must read the current one, or a
# start by hand on a ready server writes failed:<reason> over it.
@test "status_migrate points the old bootstrap at the current name, by a rename, and changes only that line" {
  local f inode
  migrate_ready none
  old_bootstrap
  f="$(p /usr/local/sbin/vps-apps-bootstrap)"
  cp "$f" "$BATS_TEST_TMPDIR/before"
  inode="$(stat -c %i "$f")"
  run status_migrate
  [ "$status" -eq 0 ]
  [ ! -e "$(status_path_old)" ]
  [ "$(stat -c %i "$f")" != "$inode" ]
  [ "$(stat -c %a "$f")" = 755 ]
  run diff "$BATS_TEST_TMPDIR/before" "$f"
  [ "$status" -eq 1 ]
  [ "${#lines[@]}" -eq 4 ]
  [ "${lines[1]}" = '< STATUS_FILE="$STATUS_DIR/rarecloud-app-status"' ]
  [ "${lines[3]}" = '> STATUS_FILE="$STATUS_DIR/app-status"' ]
  [ -z "$(find "$(p /usr/local/sbin)" -name '.vps-apps-bootstrap.*')" ]
}

@test "status_migrate leaves a current bootstrap as it is, and moves the file" {
  local f
  migrate_ready none
  mkdir -p "$(p /usr/local/sbin)"
  f="$(p /usr/local/sbin/vps-apps-bootstrap)"
  "$BATS_TEST_DIRNAME/../bin/render-recipe" --app docker |
    sed -n "/^cat >.*vps-apps-bootstrap\" <<'VPS_APPS_BOOTSTRAP_END_7f3a'\$/,/^VPS_APPS_BOOTSTRAP_END_7f3a\$/p" |
    sed '1d;$d' >"$f"
  cp "$f" "$BATS_TEST_TMPDIR/before"
  run status_migrate
  [ "$status" -eq 0 ]
  cmp "$BATS_TEST_TMPDIR/before" "$f"
  [ ! -e "$(status_path_old)" ]
}

@test "status_migrate keeps the old file when the bootstrap names neither status file as it expects" {
  local f
  migrate_ready none
  old_bootstrap
  f="$(p /usr/local/sbin/vps-apps-bootstrap)"
  sed -i 's|^STATUS_FILE=.*|STATUS_FILE="$STATE/public/.well-known/rarecloud-app-status"|' "$f"
  cp "$f" "$BATS_TEST_TMPDIR/before"
  run status_migrate
  [ "$status" -eq 1 ]
  cmp "$BATS_TEST_TMPDIR/before" "$f"
  [ "$(cat "$(status_path_old)")" = failed:timeout ]
}

@test "status_read takes the old file while it exists, else the current one, else says nothing" {
  run status_read
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  set_status ready
  [ "$(status_read)" = ready ]
  printf '%s' failed:timeout >"$(status_path_old)"
  [ "$(status_read)" = failed:timeout ]
}

@test "status_read finds the value when the old file moves between its look and its read" {
  set_status installing
  printf '%s' ready >"$(status_path_old)"
  race_bin "$BATS_TEST_TMPDIR/race" cat
  PATH="$BATS_TEST_TMPDIR/race:$PATH" run status_read
  [ "$output" = ready ]
  [ ! -e "$(status_path_old)" ]
}

# The bootstrap runs under umask 077, and the proxy serves the directory to its container.
@test "set_status leaves the status directories 0755 and the file 0644 under any umask" {
  (umask 077 && set_status installing)
  [ "$(stat -c %a "$(p /var/lib/vps-apps/public)")" = 755 ]
  [ "$(stat -c %a "$(p /var/lib/vps-apps/public/.well-known)")" = 755 ]
  [ "$(stat -c %a "$(status_path)")" = 644 ]
}

@test "status_migrate leaves the moved file 0644, whatever mode the old one had" {
  migrate_ready none
  chmod 0600 "$(status_path_old)"
  run status_migrate
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$(status_path)")" = 644 ]
  [ "$(cat "$(status_path)")" = failed:timeout ]
}

# An rc update cut short between the bootstrap's rewrite and the move (a full disk, a kill) must not
# leave the rewritten bootstrap reading a current file that a server from before the rename never had.
@test "status_migrate fills the current file before it rewrites the bootstrap, so a move cut short keeps ready" {
  local real_mv
  old_bootstrap
  mkdir -p "$(p /var/lib/vps-apps/public/.well-known)"
  printf '%s' ready >"$(status_path_old)"
  chmod 0644 "$(status_path_old)"
  real_mv="$(command -v mv)"
  mkdir -p "$BATS_TEST_TMPDIR/failmv"
  cat >"$BATS_TEST_TMPDIR/failmv/mv" <<SH
#!/usr/bin/env bash
case "\${*: -2:1}" in */rarecloud-app-status) exit 1 ;; esac
exec "$real_mv" "\$@"
SH
  chmod 0755 "$BATS_TEST_TMPDIR/failmv/mv"
  PATH="$BATS_TEST_TMPDIR/failmv:$PATH" run status_migrate
  [ "$status" -eq 1 ]
  grep -qxF 'STATUS_FILE="$STATUS_DIR/app-status"' "$(p /usr/local/sbin/vps-apps-bootstrap)"
  [ "$(cat "$(status_path_old)")" = ready ]
  [ "$(cat "$(status_path)")" = ready ]
  [ "$(stat -c %a "$(status_path)")" = 644 ]
  [ -z "$(find "$(p /var/lib/vps-apps)" -name '.status.*')" ]
  # The rewritten bootstrap, started by hand, reads ready and only finishes.
  run bash "$(p /usr/local/sbin/vps-apps-bootstrap)"
  [ "$status" -eq 0 ]
  [ "$(cat "$(status_path)")" = ready ]
  [ "$(cat "$(status_path_old)")" = ready ]
}
