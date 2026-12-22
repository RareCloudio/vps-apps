#!/usr/bin/env bash
# rc restart. Sourced by bin/rc.

# rc_restart: restart the app's containers (docker compose stop, then start: the same containers
# with the same settings, so nothing is pulled or recreated) and wait, bounded, until
# rc_restart_check passes, or until it returns VA_RESTART_REFUSED (lib/common.sh): the app will not
# start as it is (Hermes Agent's start guard refusing its settings), and what the check printed says
# why. Stop and start, not
# restart: stop takes the services down in dependency order, the app before its database, so a
# running execution is not cut off by its database going away first; restart stops them all at once. An app with an app_restart hook restarts itself instead:
# Coolify, whose own containers are outside its compose stack, and Hermes Agent, which takes its lock
# around the stop and start and holds it while rc restart waits. Refused while the install still
# runs, and before the app serves on its domain.
# RC_RESTART_WAIT is the wait in seconds (default 300, digits only).
rc_restart() {
  local status="" wait="${RC_RESTART_WAIT:-300}" deadline out rc
  [ "$#" -eq 0 ] || rc_usage
  if ! [[ "$wait" =~ ^[0-9]+$ ]]; then
    echo "rc restart: RC_RESTART_WAIT must be a number of seconds" >&2
    exit 2
  fi
  rc_load_app
  status="$(status_read)"
  if [ "$status" = installing ]; then
    echo "rc restart: the install is still running; restart once rc status says ready" >&2
    exit 1
  fi
  rc_require_serving
  if declare -F app_restart >/dev/null; then
    # An app whose own containers are not in its compose stack (Coolify) restarts them itself.
    app_restart || exit 1
  else
    rc_compose stop
    rc_compose start
  fi
  echo "restarted, waiting until the app answers on https://$VA_HOST"
  if [ "$VA_APP" = docker ]; then
    # On a Docker server the stack is only the installer's page.
    echo "your own containers were not restarted: docker restart <name> restarts one (rc status lists them)"
  fi
  if [ "$VA_APP" = ghrunner ]; then
    # The GitHub runner runs from its own systemd unit, outside the compose stack.
    echo "the runner service itself was not restarted: systemctl restart ${VA_GH_RUNNER_UNIT:-vps-apps-ghrunner.service} restarts it"
  fi
  deadline=$((SECONDS + wait))
  out="$(mktemp)"
  while :; do
    # In a subshell, as install.sh runs its check: a check may exit or set options.
    rc=0
    (rc_restart_check) >"$out" 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || break
    if [ "$rc" -eq "$VA_RESTART_REFUSED" ]; then
      cat "$out" >&2
      rm -f "$out"
      exit 1
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      rm -f "$out"
      echo "rc restart: the app does not answer on https://$VA_HOST after $wait seconds (rc logs shows why)" >&2
      exit 1
    fi
    sleep "${RC_RESTART_INTERVAL:-5}"
  done
  rm -f "$out"
  echo "ready"
}

# rc_restart_check: a readiness test that needs no secret, since rc has no password file. The app's
# own app_restart_check when it defines one; for the runner apps, whose app_ready_check logs in with
# the install's password file, that the page answers at all (rc_page_answers); else the app's
# app_ready_check, the one install.sh waits for. The server-page branch gives the runner apps an
# app_restart_check of their own, and this case can then go.
rc_restart_check() {
  if declare -F app_restart_check >/dev/null; then
    app_restart_check
    return
  fi
  case "$VA_APP" in
    ghrunner | glrunner) rc_page_answers ;;
    *) app_ready_check ;;
  esac
}

# rc_page_answers: https://$VA_HOST/ on this server answers with any HTTP code below 500: a login
# challenge (401), a redirect to a login page (303) or the page itself. A connection error or a 5xx
# (the proxy has nothing behind it yet) is not an answer.
rc_page_answers() {
  local code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" \
    "https://$VA_HOST/")" || return 1
  [[ "$code" =~ ^[1-4][0-9][0-9]$ ]]
}
