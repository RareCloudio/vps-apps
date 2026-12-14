#!/usr/bin/env bash
# Step runner and status file. Sourced after lib/common.sh, never executed.

# The install status, one value (installing, ready or failed:<step>) that the proxy serves on port 80,
# at /.well-known/app-status and at /.well-known/rarecloud-app-status, the path hosting platforms poll.
# Its file is status_path. Releases before it, and the bootstrap of a first-boot recipe rendered
# before it (that text stays in hosting panels for months), write status_path_old instead. While
# that old file exists it holds the latest value, because every writer writes it last: the old
# bootstrap writes only it, and set_status (and the current bootstrap) write it after the current
# file. So every reader takes the old file while it exists (status_read, the login message, the
# proxy's try_files), and status_migrate removes it once nothing can write it again.
status_path() { p /var/lib/vps-apps/public/.well-known/app-status; }
status_path_old() { p /var/lib/vps-apps/public/.well-known/rarecloud-app-status; }

# status_read: the status now, or nothing when there is none yet. It tries to read the old file and
# then the current one, with no look first: status_migrate renames the old file over the current one
# at any moment, so a look that found the old file could be followed by a read that does not, while
# a read that misses the old file finds the value already in the current one.
status_read() {
  cat "$(status_path_old)" 2>/dev/null || cat "$(status_path)" 2>/dev/null || true
}

# set_status installing|ready|failed:<step>
# The status file has no trailing newline and is replaced by rename, so a
# reader (or a container mounting the directory) never sees a partial value.
# The temp file lives in the state dir (same filesystem, not served) and is
# removed if any step before the rename fails. The old file is written too,
# last, but only while it exists. The directories are 0755 whatever the umask
# (the bootstrap's is 077): the proxy serves them.
set_status() {
  local state dir tmp f
  state="$(p /var/lib/vps-apps)"
  dir="$state/public/.well-known"
  mkdir -p "$dir" && chmod 0755 "$state/public" "$dir" || return 1
  for f in "$(status_path)" "$(status_path_old)"; do
    [ "$f" = "$(status_path)" ] || [ -f "$f" ] || continue
    tmp="$(mktemp "$state/.status.XXXXXX")" || return 1
    if ! { printf '%s' "$1" >"$tmp" && chmod 0644 "$tmp" && mv -f "$tmp" "$f"; }; then
      rm -f "$tmp"
      return 1
    fi
  done
}

# status_migrate: moves the status from its old file to the current one, once nothing can write the
# old file again and the proxy's config serves the current one. Returns 0 when no old file is left,
# 1 when it stays for now, which is always safe: readers take the old file while it exists.
#   - The installer's timer is not there, or is disabled (or masked) and inactive (or failed). The
#     bootstrap of an older recipe, which writes the old file, then made its last write: it turns the
#     timer off after its last write and before its after_finish, which calls this. Any other answer
#     (activating, or none when systemd cannot be asked) keeps the old file.
#   - The proxy's Caddyfile serves /.well-known/app-status (this code rendered it), or there is none.
#     rc update renders it again and waits until the proxy serves it (proxy_wait_status) first.
#   - The bootstrap left on the server reads the current name (status_migrate_bootstrap).
# The current file gets the old one's value first, so a move cut short after the bootstrap's rewrite
# still leaves that bootstrap reading the latest value (a server from before the rename has no
# current file at all). Then a rename moves the old file over the current one, so a reader always
# finds the latest value.
status_migrate() {
  local old caddyfile state tmp
  old="$(status_path_old)"
  [ -f "$old" ] || return 0
  if [ -e "$(p /etc/systemd/system/vps-apps-install.timer)" ]; then
    case "$(systemctl is-enabled vps-apps-install.timer 2>/dev/null || true)" in
      disabled | masked) ;;
      *) return 1 ;;
    esac
    case "$(systemctl is-active vps-apps-install.timer 2>/dev/null || true)" in
      inactive | failed) ;;
      *) return 1 ;;
    esac
  fi
  caddyfile="$(p /etc/vps-apps/caddy/Caddyfile)"
  [ ! -e "$caddyfile" ] || grep -qF '/.well-known/app-status' "$caddyfile" || return 1
  state="$(p /var/lib/vps-apps)"
  tmp="$(mktemp "$state/.status.XXXXXX")" || return 1
  if ! { cat "$old" >"$tmp" && chmod 0644 "$tmp" && mv -f "$tmp" "$(status_path)"; }; then
    rm -f "$tmp"
    return 1
  fi
  status_migrate_bootstrap || return 1
  chmod 0644 "$old" && mv -f "$old" "$(status_path)" || return 1
  log "status: moved $old to $(status_path)"
}

# status_migrate_bootstrap: 0 when the bootstrap on the server reads the status file's current name,
# or there is none (a server installed by hand). The bootstrap of a recipe rendered before that name
# stays on disk with its timer off, and its service can still be started by hand; it reads and writes
# only the old name, so after the move it would not see ready and would write failed:<reason> over a
# healthy server. Its one line that names the file is pointed at the current name, by a rename: a
# bootstrap that is running right now (this runs from its after_finish) keeps reading the file it
# opened. A bootstrap with neither line is not one this code knows, so it is left alone, and 1 keeps
# the old file.
# shellcheck disable=SC2016 # the lines are matched as text, with their $ signs
status_migrate_bootstrap() {
  local f tmp old_line new_line
  old_line='STATUS_FILE="$STATUS_DIR/rarecloud-app-status"'
  new_line='STATUS_FILE="$STATUS_DIR/app-status"'
  f="$(p /usr/local/sbin/vps-apps-bootstrap)"
  [ -e "$f" ] || return 0
  if ! grep -qxF "$old_line" "$f"; then
    grep -qxF "$new_line" "$f"
    return
  fi
  tmp="$(mktemp "$(dirname "$f")/.vps-apps-bootstrap.XXXXXX")" || return 1
  if ! { awk -v o="$old_line" -v n="$new_line" '$0 == o { print n; next } { print }' "$f" >"$tmp" &&
    grep -qxF "$new_line" "$tmp" && chmod 0755 "$tmp" && mv -f "$tmp" "$f"; }; then
    rm -f "$tmp"
    return 1
  fi
  log "status: $f reads $(status_path) now"
}

# run_step <name> <function>
# Skips when the marker exists. Otherwise sets installing, runs the function
# and writes the marker. On error sets failed:<name> and returns 1.
# The function runs in a subshell with errexit on and NOT inside an if/||
# condition (bash ignores errexit there), so the first failing command aborts
# the step. Consequences: a step cannot set variables for later steps, and
# callers must invoke run_step plainly, never inside if/||/&& (that would
# disable errexit for the step again).
run_step() {
  local name="$1" fn="$2" marker rc errexit=0
  marker="$(p "/var/lib/vps-apps/steps/${name}.done")"
  if [ -f "$marker" ]; then
    log "step $name: already done, skipping"
    return 0
  fi
  set_status installing
  log "step $name: start"
  case $- in *e*) errexit=1 ;; esac
  set +e
  (
    set -e
    "$fn"
  )
  rc=$?
  [ "$errexit" = 1 ] && set -e
  if [ "$rc" -eq 0 ]; then
    mkdir -p "$(dirname "$marker")"
    : >"$marker"
    log "step $name: done"
  else
    log "step $name: failed (exit $rc)"
    set_status "failed:$name"
    return 1
  fi
}
