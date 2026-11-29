#!/usr/bin/env bash
# rc logs [service]. Sourced by bin/rc.

rc_logs() {
  [ "$#" -le 1 ] || rc_usage
  # A service name starts with a letter or digit, so it can never be read as an option.
  if [ "$#" -eq 1 ] && ! [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
    echo "rc logs: '$1' is not a service name" >&2
    exit 2
  fi
  rc_load_app
  if [ "$VA_APP" = docker ]; then
    rc_logs_docker "$@"
    return
  fi
  rc_compose logs --tail 200 -f "$@"
}

# rc_logs_docker [name]: on a Docker server the logs people want are their own containers'. With a
# name: the landing page's service through compose, else the container of that name. Without one:
# what there is to follow.
rc_logs_docker() {
  local names
  # shellcheck source=bin/rc.d/_containers.sh
  . "$RC_ROOT/bin/rc.d/_containers.sh"
  if [ "$#" -eq 0 ]; then
    names="$(rc_own_containers | cut -f1 | paste -sd ' ' -)"
    echo "rc logs <container> follows one container's logs, the last 200 lines first."
    echo "Your containers: ${names:-none yet}"
    echo "The landing page: rc logs landing"
    return 0
  fi
  if rc_compose config --services | grep -qxF -- "$1"; then
    rc_compose logs --tail 200 -f "$1"
  elif docker container inspect "$1" >/dev/null 2>&1; then
    docker logs --tail 200 -f "$1"
  else
    echo "rc logs: no container or service named $1 (rc status lists them)" >&2
    exit 1
  fi
}
