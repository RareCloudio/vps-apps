#!/usr/bin/env bash
# newpass.sh: run as root by vps-apps-postgresql-newpass.service when the server page asks for a
# new password for the account admin, and with --recover by vps-apps-postgresql-recover.service at
# every boot, which makes the credentials file and the page's copy agree with the password that
# opens the database (apps/postgresql/app.sh, postgresql_newpass_request and
# postgresql_newpass_recover). PostgreSQL must be the app installed here (/etc/vps-apps/app.env).
# Exits 0 when there was nothing to do or everything is in order, 1 otherwise, 2 on a wrong call;
# the page shows a request's outcome from the status file either way.
set -euo pipefail

VA_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib/common.sh
. "$VA_ROOT/lib/common.sh"
# shellcheck source=lib/images.sh
. "$VA_ROOT/lib/images.sh"
# shellcheck source=lib/compose.sh
. "$VA_ROOT/lib/compose.sh"

if ! read_app_env || [ "$VA_APP" != postgresql ] || ! valid_hostname "$VA_HOST"; then
  echo "newpass.sh: postgresql is not the app installed on this server" >&2
  exit 2
fi
# shellcheck source=apps/postgresql/app.sh
. "$VA_ROOT/apps/postgresql/app.sh"

# Every step below runs in a condition, so errexit is off inside: each checks its own result, and
# a failed new password still puts the old one back and writes its status.
case "${1:-}" in
  "")
    [ "$#" -le 1 ] || exit 2
    trap postgresql_newpass_interrupted EXIT
    postgresql_newpass_request || exit 1
    ;;
  --recover)
    [ "$#" -eq 1 ] || exit 2
    postgresql_newpass_recover || exit 1
    ;;
  *)
    echo "usage: newpass.sh [--recover]" >&2
    exit 2
    ;;
esac
