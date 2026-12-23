#!/usr/bin/env bash
# apply.sh: run as root by vps-apps-hermes-apply.service when the setup page queues a request
# (app.sh, hermes_handle_request). Hermes Agent must be the app installed here
# (/etc/vps-apps/app.env). Exits 0 when there was nothing to do or the settings were applied, 1
# otherwise; the page shows the outcome from the status file either way.
set -euo pipefail

VA_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib/common.sh
. "$VA_ROOT/lib/common.sh"
# shellcheck source=lib/images.sh
. "$VA_ROOT/lib/images.sh"
# shellcheck source=lib/compose.sh
. "$VA_ROOT/lib/compose.sh"

if ! read_app_env || [ "$VA_APP" != hermes ] || ! valid_hostname "$VA_HOST"; then
  echo "apply.sh: Hermes Agent is not the app installed on this server" >&2
  exit 2
fi
# shellcheck source=apps/hermes/app.sh
. "$VA_ROOT/apps/hermes/app.sh"

trap hermes_finish_interrupted EXIT
# In a condition, so errexit is off inside: every step checks its own result, and a failed request
# still writes its status.
hermes_handle_request || exit 1
