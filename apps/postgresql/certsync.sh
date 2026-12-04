#!/usr/bin/env bash
# certsync.sh: run as root by vps-apps-postgresql-cert.service (from its two timers, twice a day
# and after boot) to give PostgreSQL the certificate the proxy holds for the server's name
# (apps/postgresql/app.sh, postgresql_cert_sync). PostgreSQL must be the app installed here
# (/etc/vps-apps/app.env). Exits 0 when tls/ holds the proxy's current certificate (installed now,
# or there already), 75 (EX_TEMPFAIL) when the proxy has no usable certificate for the name yet (the
# unit counts that as a success: SuccessExitStatus=75), 2 on an error. Any other code, 1 included
# (bash's own for a failure of this script, such as a library it cannot load), is a failure too.
set -euo pipefail

VA_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib/common.sh
. "$VA_ROOT/lib/common.sh"
# shellcheck source=lib/images.sh
. "$VA_ROOT/lib/images.sh"
# shellcheck source=lib/compose.sh
. "$VA_ROOT/lib/compose.sh"

if ! read_app_env || [ "$VA_APP" != postgresql ] || ! valid_hostname "$VA_HOST"; then
  echo "certsync.sh: postgresql is not the app installed on this server" >&2
  exit 2
fi
# shellcheck source=apps/postgresql/app.sh
. "$VA_ROOT/apps/postgresql/app.sh"

# In a condition, so errexit is off inside: every step checks its own result and returns the exit
# code it means. Its 1, no certificate yet, becomes 75 here only: app_expose reads the 1 itself.
rc=0
postgresql_cert_sync || rc=$?
if [ "$rc" -eq 1 ]; then
  exit 75
fi
exit "$rc"
