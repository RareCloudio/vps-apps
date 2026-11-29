#!/usr/bin/env bash
# Helpers for the customer's own containers on a Docker server, for rc status and rc logs. Sourced
# by bin/rc.d/status.sh and bin/rc.d/logs.sh. The leading underscore keeps it from being a command:
# bin/rc runs only names that start with a letter.

# rc_own_containers: every container on this server that no vps-apps stack runs (the landing page
# and the proxy are compose projects named vps-apps-<name>), running or not, one per line as
# "<name>\t<image>\t<state>\t<status>".
rc_own_containers() {
  docker ps -a --format '{{.Names}}\t{{.Image}}\t{{.State}}\t{{.Status}}\t{{.Label "com.docker.compose.project"}}' |
    awk -F '\t' '$5 !~ /^vps-apps-/ { print $1 "\t" $2 "\t" $3 "\t" $4 }'
}

# rc_print_own_containers: the customer's containers as an aligned table, a stopped one (exited or
# dead) marked "stopped", then how to read why it stopped.
rc_print_own_containers() {
  local rows stopped name
  rows="$(rc_own_containers)" || return 1
  if [ -z "$rows" ]; then
    echo "Your containers: none yet (the page on https://$VA_HOST shows how to start one)"
    return 0
  fi
  echo "Your containers:"
  awk -F '\t' '
    { n++; name[n] = $1; image[n] = $2; state[n] = $3; st[n] = $4
      if (length($1) > w1) w1 = length($1); if (length($2) > w2) w2 = length($2); if (length($4) > w3) w3 = length($4) }
    END {
      if (w1 < 4) w1 = 4; if (w2 < 5) w2 = 5; if (w3 < 6) w3 = 6
      printf "  %-" w1 "s  %-" w2 "s  %s\n", "NAME", "IMAGE", "STATUS"
      for (i = 1; i <= n; i++) {
        if (state[i] == "exited" || state[i] == "dead") printf "  %-" w1 "s  %-" w2 "s  %-" w3 "s  stopped\n", name[i], image[i], st[i]
        else printf "  %-" w1 "s  %-" w2 "s  %s\n", name[i], image[i], st[i]
      }
    }' <<<"$rows"
  stopped="$(awk -F '\t' '$3 == "exited" || $3 == "dead" { print $1 }' <<<"$rows")"
  if [ -n "$stopped" ]; then
    echo
    while IFS= read -r name; do
      echo "$name has stopped: rc logs $name shows why, docker start $name starts it again"
    done <<<"$stopped"
  fi
}
