#!/usr/bin/env bash
# rc status. Sourced by bin/rc.

# rc_status: the install status always; the app's containers, and the app's own lines (app_status),
# only once there is something to ask docker about. During the install the app's .env or docker
# itself may not exist yet, and rc status must still answer and exit 0.
rc_status() {
  local status=""
  [ "$#" -eq 0 ] || rc_usage
  rc_load_env
  status="$(status_read)"
  echo "Status: ${status:-unknown}"
  echo "Host:   https://$VA_HOST"
  if [ -f "$(p "/opt/vps-apps-data/$VA_APP/.env")" ] &&
    [ -f "$(p "/opt/vps-apps/current/apps/$VA_APP/app.sh")" ] &&
    command -v docker >/dev/null 2>&1; then
    echo
    rc_load_app
    # An app that runs on the host has no containers of its own to list.
    if rc_has_stack; then
      rc_compose ps
    fi
    # What the app itself has to say (app_status, optional): PostgreSQL's certificate. Its failure
    # does not fail rc status.
    if declare -F app_status >/dev/null; then
      echo
      app_status || true
    fi
    # On a Docker server the customer's own containers are the point of the server.
    if [ "$VA_APP" = docker ]; then
      echo
      # shellcheck source=bin/rc.d/_containers.sh
      . "$RC_ROOT/bin/rc.d/_containers.sh"
      rc_print_own_containers
    fi
  fi
}
