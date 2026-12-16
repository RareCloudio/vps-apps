#!/usr/bin/env bash
# rc valkey [args...] and rc valkey policy [<policy>]. Sourced by bin/rc.

# rc_valkey [args...]: valkey-cli in the running Valkey container, over its socket, logged in as
# app with the password recorded in the credentials file. The password reaches valkey-cli in its
# environment (REDISCLI_AUTH, exported only in the subshell that runs docker compose exec, which
# names it without a value), so it is in no process list. Each argument reaches valkey-cli as the
# same single word, through docker compose exec and never a shell, so rc valkey INFO memory runs that
# command and rc valkey alone opens valkey-cli's prompt. A TTY is asked for only when rc runs in a
# terminal, so a script gets plain output.
# rc valkey policy: the eviction policy in force; rc valkey policy <policy>: Valkey restarted with
# that one (valkey_set_policy). Only on a Valkey server, and not while the install still runs.
rc_valkey() {
  local status="" pw
  local -a tty=()
  rc_load_env
  if [ "$VA_APP" != valkey ]; then
    echo "rc valkey: this is Valkey's command line, and this server runs $VA_APP" >&2
    exit 2
  fi
  status="$(status_read)"
  if [ "$status" = installing ]; then
    echo "rc valkey: the install is still running; use rc valkey once rc status says ready" >&2
    exit 1
  fi
  rc_load_app
  if [ "${1:-}" = policy ]; then
    if [ "$#" -eq 1 ]; then
      echo "$(valkey_policy)"
      exit 0
    fi
    if [ "$#" -ne 2 ]; then
      echo "usage: rc valkey policy [$(tr ' ' '|' <<<"$VA_VALKEY_POLICIES")]" >&2
      exit 2
    fi
    if ! valkey_policy_ok "$2"; then
      echo "rc valkey policy: the policy is one of: $VA_VALKEY_POLICIES" >&2
      exit 2
    fi
    if ! valkey_set_policy "$2"; then
      echo "rc valkey policy: Valkey did not come back with $2; rc status and rc logs valkey say more" >&2
      exit 1
    fi
    echo "Valkey runs with maxmemory-policy $2"
    exit 0
  fi
  if ! pw="$(valkey_password)"; then
    echo "rc valkey: $(valkey_cred_file) holds no generated password" >&2
    exit 1
  fi
  [ -t 0 ] && [ -t 1 ] || tty=(-T)
  # compose_run, not rc_compose: rc valkey ends with the client's own exit code.
  # shellcheck disable=SC2030,SC2031 # local to this subshell on purpose: it must not outlive the client
  (
    export REDISCLI_AUTH="$pw"
    compose_run "$(p /opt/vps-apps-data/valkey/.env)" exec "${tty[@]}" -e REDISCLI_AUTH valkey valkey-cli -s "$VA_VALKEY_SOCKET" --user "$VA_VALKEY_USER" "$@"
  )
}
