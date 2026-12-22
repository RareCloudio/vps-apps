#!/usr/bin/env bash
# vps-apps-hermes-guard.service (app.sh, hermes_prepare_host): each start of Hermes Agent's container
# (Docker's restart after its start guard refused, a reboot, rc restart) runs rc hermes guard
# (app.sh, hermes_guard_event), which puts the server page right once the guard passed. docker events
# ends when Docker stops; systemd starts this again (Restart=always).
set -u
rc="${VA_HERMES_RC:-/opt/vps-apps/current/bin/rc}"
docker events --filter type=container --filter event=start \
  --filter label=com.docker.compose.project=vps-apps-hermes --filter label=com.docker.compose.service=hermes \
  --format '{{.ID}}' | while read -r _; do
  "$rc" hermes guard </dev/null || true
done
