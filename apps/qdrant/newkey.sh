#!/usr/bin/env bash
# newkey.sh: run as root by vps-apps-qdrant-newkey.service when the server page asks for a new API
# key (apps/qdrant/app.sh, qdrant_newkey_request). Qdrant must be the app installed here
# (/etc/vps-apps/app.env). Exits 0 when there was nothing to do or the new key is in force, 1
# otherwise; the page shows the outcome from the status file either way.
set -euo pipefail

VA_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib/common.sh
. "$VA_ROOT/lib/common.sh"
# shellcheck source=lib/images.sh
. "$VA_ROOT/lib/images.sh"
# shellcheck source=lib/compose.sh
. "$VA_ROOT/lib/compose.sh"

if ! read_app_env || [ "$VA_APP" != qdrant ] || ! valid_hostname "$VA_HOST"; then
  echo "newkey.sh: qdrant is not the app installed on this server" >&2
  exit 2
fi
# shellcheck source=apps/qdrant/app.sh
. "$VA_ROOT/apps/qdrant/app.sh"

trap qdrant_newkey_interrupted EXIT
# In a condition, so errexit is off inside: every step checks its own result, and a failed new key
# still puts the old one back and writes its status.
qdrant_newkey_request || exit 1
