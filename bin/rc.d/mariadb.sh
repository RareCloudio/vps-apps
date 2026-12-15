#!/usr/bin/env bash
# rc mariadb [args...]. Sourced by bin/rc.

# rc_mariadb [args...]: the mariadb client in the running MariaDB container as root, which logs in
# only there, over the socket, by unix_socket (the container's own root): the network refuses it.
# --no-defaults: no option file in the image changes the client. Each argument reaches the client as
# the same single word, through docker compose exec and never a shell, so
# rc mariadb -e 'CREATE DATABASE reports' runs that statement. A TTY is asked for only when rc runs
# in a terminal, so the client can prompt there and a script gets plain output. Only on a MariaDB
# server, and not while the install still runs.
rc_mariadb() {
  local status=""
  local -a tty=()
  rc_load_env
  if [ "$VA_APP" != mariadb ]; then
    echo "rc mariadb: this is MariaDB's command line, and this server runs $VA_APP" >&2
    exit 2
  fi
  status="$(status_read)"
  if [ "$status" = installing ]; then
    echo "rc mariadb: the install is still running; use rc mariadb once rc status says ready" >&2
    exit 1
  fi
  rc_load_app
  [ -t 0 ] && [ -t 1 ] || tty=(-T)
  # compose_run, not rc_compose: rc mariadb ends with the client's own exit code.
  compose_run "$(p /opt/vps-apps-data/mariadb/.env)" exec "${tty[@]}" mariadb mariadb --no-defaults --protocol=socket --skip-ssl -u root "$@"
}
