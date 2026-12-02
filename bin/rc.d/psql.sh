#!/usr/bin/env bash
# rc psql [args...]. Sourced by bin/rc.

# rc_psql [args...]: psql in the running PostgreSQL container as the superuser postgres, which logs
# in only there, over the socket, by peer (the OS user postgres): the network refuses it. Each
# argument reaches psql as the same single word, through docker compose exec and never a shell, so
# rc psql -d mydb -c 'CREATE EXTENSION vector' runs that statement in mydb. A TTY is asked for only
# when rc runs in a terminal, so psql can prompt there and a script gets plain output. Only on a
# PostgreSQL server, and not while the install still runs.
rc_psql() {
  local file status=""
  local -a tty=()
  rc_load_env
  if [ "$VA_APP" != postgresql ]; then
    echo "rc psql: psql here is PostgreSQL's command line, and this server runs $VA_APP" >&2
    exit 2
  fi
  file="$(p /var/lib/vps-apps/public/.well-known/rarecloud-app-status)"
  [ ! -r "$file" ] || status="$(cat "$file")"
  if [ "$status" = installing ]; then
    echo "rc psql: the install is still running; use psql once rc status says ready" >&2
    exit 1
  fi
  rc_load_app
  [ -t 0 ] && [ -t 1 ] || tty=(-T)
  # compose_run, not rc_compose: rc psql ends with psql's own exit code.
  compose_run "$(p /opt/vps-apps-data/postgresql/.env)" exec "${tty[@]}" -u postgres postgres psql "$@"
}
