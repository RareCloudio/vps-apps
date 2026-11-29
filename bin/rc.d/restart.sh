#!/usr/bin/env bash
# rc restart. Sourced by bin/rc.

# rc_restart: restart the app's containers (docker compose restart: the same containers with the
# same settings, so nothing is pulled or recreated) and wait, bounded, until the app's own ready
# check passes, the one install.sh waits for. Refused while the install still runs, and before the
# app serves on its domain. RC_RESTART_WAIT is the wait in seconds (default 300, digits only).
rc_restart() {
  local file status="" wait="${RC_RESTART_WAIT:-300}" deadline
  [ "$#" -eq 0 ] || rc_usage
  if ! [[ "$wait" =~ ^[0-9]+$ ]]; then
    echo "rc restart: RC_RESTART_WAIT must be a number of seconds" >&2
    exit 2
  fi
  rc_load_app
  file="$(p /var/lib/vps-apps/public/.well-known/rarecloud-app-status)"
  [ ! -r "$file" ] || status="$(cat "$file")"
  if [ "$status" = installing ]; then
    echo "rc restart: the install is still running; restart once rc status says ready" >&2
    exit 1
  fi
  rc_require_serving
  rc_compose restart
  echo "restarted, waiting until the app answers on https://$VA_HOST"
  deadline=$((SECONDS + wait))
  # In a subshell, as install.sh runs it: a check may exit or set options.
  until (app_ready_check) >/dev/null 2>&1; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "rc restart: the app does not answer on https://$VA_HOST after $wait seconds (rc logs shows why)" >&2
      exit 1
    fi
    sleep "${RC_RESTART_INTERVAL:-5}"
  done
  echo "ready"
}
