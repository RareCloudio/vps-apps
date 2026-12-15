#!/usr/bin/env bash
# rc logs [service | container:<name>]. Sourced by bin/rc.

rc_logs() {
  local name=""
  [ "$#" -le 1 ] || rc_usage
  # A name starts with a letter or digit, so it can never be read as an option. container:<name>
  # names a container on a Docker server whatever the installer's services are called.
  if [ "$#" -eq 1 ]; then
    name="${1#container:}"
    if ! [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
      echo "rc logs: '$1' is not a service or container name" >&2
      exit 2
    fi
  fi
  rc_load_app
  if [ "$VA_APP" = docker ]; then
    rc_logs_docker "$@"
    return
  fi
  if [ "$name" != "${1:-}" ]; then
    echo "rc logs: container:<name> is only on a Docker server; rc logs <service> follows one of the app's services" >&2
    exit 2
  fi
  if declare -F app_logs >/dev/null; then
    # An app whose own containers are not in its compose stack (Coolify) follows them itself.
    app_logs "$@"
    return
  fi
  rc_compose logs --tail 200 -f "$@"
}

# rc_logs_docker [name | container:<name>]: on a Docker server the logs people want are their own
# containers'. With a name: the landing page's service through compose, else the container of that
# name; container:<name> always the container. Without one: what there is to follow.
rc_logs_docker() {
  local names
  # shellcheck source=bin/rc.d/_containers.sh
  . "$RC_ROOT/bin/rc.d/_containers.sh"
  if [ "$#" -eq 0 ]; then
    names="$(rc_own_containers | cut -f1 | paste -sd ' ' -)"
    echo "rc logs <container> follows one container's logs, the last 200 lines first."
    echo "Your containers: ${names:-none yet}"
    echo "rc logs landing follows the installer's page; rc logs container:<name> always means your container, one named landing too"
    return 0
  fi
  if [[ "$1" == container:* ]]; then
    if docker container inspect "${1#container:}" >/dev/null 2>&1; then
      docker logs --tail 200 -f "${1#container:}"
    else
      echo "rc logs: no container named ${1#container:} (rc status lists them)" >&2
      exit 1
    fi
  elif rc_compose config --services | grep -qxF -- "$1"; then
    rc_compose logs --tail 200 -f "$1"
  elif docker container inspect "$1" >/dev/null 2>&1; then
    docker logs --tail 200 -f "$1"
  else
    echo "rc logs: no container or service named $1 (rc status lists them)" >&2
    exit 1
  fi
}
