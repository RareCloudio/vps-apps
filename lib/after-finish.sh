#!/usr/bin/env bash
# The step after the install finishes, run by the first-boot bootstrap (its after_finish) once the
# install is ready or failed for good, after the root password is shredded and the installer's timer
# is off. It gets a clean environment: PATH, VPS_APPS_ROOT (empty on a real server) and
# VPS_APPS_FINAL_STATUS, the status the server ended with. It runs with a timeout and its exit status
# is ignored. Keep it small, quick and local: no network, no secrets, safe to run twice.
#
# It writes /var/lib/vps-apps/finished (0644, replaced by a rename): one line, ready or
# failed:<reason>, or unknown. Software that runs as root can wait for this file instead of polling
# the status page and the installer's timer (the directory is 0700, so only root reads it).
# A bootstrap that gives up before it has any code (failed:download, or failed:args before the
# download) never runs this file, so a waiter also needs a limit of its own or a look at the timer.
#
# Then the temporary files an app hook keeps a password (.admin-pw.*) or a logged-in session (.jar.*)
# in, in its data dir, are removed: a hook removes its own, but not when it was killed.
#
# Then the first-boot automatic upgrades start again when the installer paused them and could not
# resume them itself (killed past its timeout): lib/apt.sh. When nothing is paused, nothing is
# started. No more installs follow on this server, so the upgrade run is started whether the install
# ended ready or failed, unless apt-daily-upgrade.timer is disabled or masked.
#
# Then, on a server whose bootstrap came from a recipe rendered before the status file got its
# current name, the status moves to that name (status_migrate in lib/steps.sh), now that the
# bootstrap made its last write. When it cannot yet, the old name keeps working and rc update moves it.
set -euo pipefail
lib="$(dirname "${BASH_SOURCE[0]}")"

state="${VPS_APPS_ROOT:-}/var/lib/vps-apps"
status="${VPS_APPS_FINAL_STATUS:-}"
[[ "$status" =~ ^(ready|failed:[a-z0-9_-]+)$ ]] || status=unknown

mkdir -p "$state"
tmp="$(mktemp "$state/.finished.XXXXXX")"
if ! { printf '%s\n' "$status" >"$tmp" && chmod 0644 "$tmp" && mv -f "$tmp" "$state/finished"; }; then
  rm -f "$tmp"
  exit 1
fi

rm -f "${VPS_APPS_ROOT:-}"/opt/vps-apps-data/*/.admin-pw.* "${VPS_APPS_ROOT:-}"/opt/vps-apps-data/*/.jar.* || true

# shellcheck source=lib/common.sh
. "$lib/common.sh"
# shellcheck source=lib/steps.sh
. "$lib/steps.sh"
# shellcheck source=lib/apt.sh
. "$lib/apt.sh"
apt_resume_auto_upgrades upgrade || true
status_migrate || true
