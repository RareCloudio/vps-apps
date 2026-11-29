#!/usr/bin/env bash
# rc occ <args...>. Sourced by bin/rc.

# rc_occ <args...>: Nextcloud's command line, occ, in the running Nextcloud container as www-data,
# the user Nextcloud's files belong to
# (https://github.com/nextcloud/docker#accessing-the-nextcloud-command-line-interface-occ). Each
# argument reaches occ as the same single word, through docker compose exec and never a shell. A
# TTY is asked for only when rc runs in a terminal, so occ can ask a question there and a script
# gets plain output. Only on a Nextcloud server, and not while the install still runs.
rc_occ() {
  local file status=""
  local -a tty=()
  rc_load_env
  if [ "$VA_APP" != nextcloud ]; then
    echo "rc occ: occ is Nextcloud's command line, and this server runs $VA_APP" >&2
    exit 2
  fi
  file="$(p /var/lib/vps-apps/public/.well-known/rarecloud-app-status)"
  [ ! -r "$file" ] || status="$(cat "$file")"
  if [ "$status" = installing ]; then
    echo "rc occ: the install is still running; use occ once rc status says ready" >&2
    exit 1
  fi
  rc_load_app
  [ -t 0 ] && [ -t 1 ] || tty=(-T)
  # compose_run, not rc_compose: rc occ ends with occ's own exit code.
  compose_run "$(p /opt/vps-apps-data/nextcloud/.env)" exec "${tty[@]}" -u www-data nextcloud php occ "$@"
}
