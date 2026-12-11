#!/usr/bin/env bash
# rc vectordb [qdrant <url> | chroma]. Sourced by bin/rc.

# The wait for Open WebUI after its recreation is rc restart's (rc_restart_check).
# shellcheck source=/dev/null
. "$RC_ROOT/bin/rc.d/restart.sh"

# rc_vectordb [qdrant <url> | chroma]: where Open WebUI keeps the vectors of uploaded documents and
# knowledge. Alone, it says which database is in use (never the key). "qdrant <url>" moves Open WebUI
# to a Qdrant, typically a qdrant app on another server, reached at https://<host> over REST:
#   1. The address must be https:// and a host name with an optional port, nothing else (no path,
#      query or user name); without a port it is stored with :443, because the Qdrant client Open
#      WebUI uses takes 6333 for an address without one (apps/openwebui/compose.yml).
#   2. The API key (or an access token with manage access, since Open WebUI makes its own
#      collections) is read from stdin, with a hidden prompt in a terminal, never from the command
#      line. It is in no command line (curl reads it from a 0600 header file, curl -H @file), no
#      output and no log line; it is kept in the 0600 .env, and Docker hands it to Open WebUI in its
#      container environment, as it does the session secret.
#   3. Before anything changes, the collection list must answer 200 with that key, as Qdrant answers
#      it; otherwise rc vectordb says why (cannot connect, key refused, not Qdrant) and stops.
#   4. Then the .env gets OPENWEBUI_VECTOR_DB, OPENWEBUI_QDRANT_URI and OPENWEBUI_QDRANT_API_KEY, every
#      other line kept as it is and the file kept 0600, and only the openwebui service is recreated
#      (docker compose up -d), since Open WebUI reads these settings when it starts.
#   5. When the recreation fails, or Open WebUI does not answer within RC_VECTORDB_WAIT seconds (600: on a
#      2 vCPU server just after a reboot Open WebUI took 4 min 20 s to start once, so 300 was too
#      close), the previous .env is put back and Open WebUI brought up with it, and rc vectordb fails. An
#      interrupt (Ctrl-C, TERM, HUP) meanwhile puts the previous .env back too, and recreates Open
#      WebUI with it without waiting.
# "chroma" moves it back to its built-in database: the two Qdrant lines go, the same steps 4 and 5.
# Vectors are not copied either way: documents added before must be indexed again, which the closing
# note says. Only on an Open WebUI server, not while the install still runs and not before the app
# serves on its domain.
rc_vectordb() {
  local action="${1:-}" file status="" env_file uri
  # Set by vectordb_workdir only: a value from the caller's environment must not stand in for it.
  VECTORDB_WORK=
  case "$action:$#" in
    :0 | chroma:1 | qdrant:2) ;;
    *) rc_usage ;;
  esac
  if ! [[ "${RC_VECTORDB_WAIT:-600}" =~ ^[0-9]+$ ]]; then
    echo "rc vectordb: RC_VECTORDB_WAIT must be a number of seconds" >&2
    exit 2
  fi
  if ! [[ "${RC_VECTORDB_INTERVAL:-5}" =~ ^[0-9]+$ ]]; then
    echo "rc vectordb: RC_VECTORDB_INTERVAL must be a number of seconds" >&2
    exit 2
  fi
  rc_load_env
  if [ "$VA_APP" != openwebui ]; then
    echo "rc vectordb: it sets where Open WebUI keeps its document vectors, and this server runs $VA_APP" >&2
    exit 2
  fi
  file="$(p /var/lib/vps-apps/public/.well-known/rarecloud-app-status)"
  [ ! -r "$file" ] || status="$(cat "$file")"
  if [ "$status" = installing ]; then
    echo "rc vectordb: the install is still running; use rc vectordb once rc status says ready" >&2
    exit 1
  fi
  rc_require_serving
  rc_load_app
  env_file="$(p /opt/vps-apps-data/openwebui/.env)"
  if [ ! -f "$env_file" ]; then
    echo "rc vectordb: $env_file is missing" >&2
    exit 1
  fi
  [ -z "$action" ] || vectordb_lock
  case "$action" in
    "") vectordb_show "$env_file" ;;
    chroma) vectordb_apply "$env_file" chroma ;;
    qdrant)
      if ! uri="$(vectordb_uri "$2")"; then
        echo "rc vectordb: the Qdrant address must be https://<host name>, with an optional :<port> and nothing after it (no path, query or user name), for example https://qdrant.example.com" >&2
        exit 2
      fi
      vectordb_qdrant "$env_file" "$uri"
      ;;
  esac
}

# vectordb_value <env-file> <key>: the value of the key's last line, empty without one.
vectordb_value() {
  sed -n "s/^$2=//p" "$1" | tail -n 1
}

# vectordb_show <env-file>: which database Open WebUI keeps its vectors in, with the Qdrant address,
# never the key.
vectordb_show() {
  if [ "$(vectordb_value "$1" OPENWEBUI_VECTOR_DB)" = qdrant ]; then
    echo "Open WebUI keeps document vectors in Qdrant at $(vectordb_value "$1" OPENWEBUI_QDRANT_URI)"
  else
    echo "Open WebUI keeps document vectors in its built-in database, ChromaDB"
  fi
}

# vectordb_uri <url>: the address as rc vectordb stores it, https://<host>:<port>, with :443 when no
# port is given; fails unless the address is https:// and a valid host name with an optional port
# from 1 to 65535, with at most a trailing slash after it. In the C locale, so that lowercasing and
# the letter ranges are ASCII whatever the caller's locale (in Turkish, I lowercases to a dotless i).
vectordb_uri() {
  local LC_ALL=C
  local url="${1,,}" host port
  url="${url%/}"
  [[ "$url" =~ ^https://([a-z0-9.-]+)(:([0-9]+))?$ ]] || return 1
  host="${BASH_REMATCH[1]}" port="${BASH_REMATCH[3]:-443}"
  valid_hostname "$host" || return 1
  [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$port" -le 65535 ] || return 1
  printf 'https://%s:%s' "$host" "$port"
}

# vectordb_qdrant <env-file> <uri>: read the key, prove it on the Qdrant, then apply (steps 2 to 5).
vectordb_qdrant() {
  # The C locale: the key's letter ranges are ASCII only (in en_US.UTF-8 they take accented letters).
  local LC_ALL=C
  local env_file="$1" uri="$2" key="" work code
  if [ -t 0 ]; then
    IFS= read -rs -p "Qdrant API key: " key || true
    echo >&2
  else
    IFS= read -r key || true
  fi
  key="${key%$'\r'}"
  if [ -z "$key" ]; then
    echo "rc vectordb: no API key was given; type it when asked, or pipe it in: rc vectordb qdrant <url> < key-file" >&2
    exit 2
  fi
  # A Qdrant API key or access token is letters, digits and these few signs; anything else could
  # change meaning in the .env, which docker compose reads, so it is refused rather than stored.
  if ! [[ "$key" =~ ^[A-Za-z0-9._~+/=-]+$ ]] || [ "${#key}" -gt 4096 ]; then
    echo "rc vectordb: the API key can only hold letters, digits and . _ ~ + / = - (as a Qdrant key or access token does), up to 4096 characters" >&2
    exit 2
  fi
  if ! vectordb_manage_access "$key"; then
    echo "rc vectordb: this access token does not have manage access (or cannot be read); Open WebUI creates its own collections, so give it an access token with manage access, or the Qdrant's API key; nothing changed" >&2
    exit 2
  fi

  vectordb_workdir
  work="$VECTORDB_WORK"
  (
    umask 077
    printf 'api-key: %s\n' "$key" >"$work/header"
  )
  code="$(curl -sS --proto =https --max-time 15 --max-filesize 1048576 -o "$work/body" -w '%{http_code}' \
    -H "@$work/header" "$uri/collections" 2>"$work/err")" || code=000
  # The key is not needed on disk again: the .env gets it from memory.
  rm -f "$work/header"
  case "$code" in
    000)
      echo "rc vectordb: cannot connect to $uri: $(head -n 1 "$work/err" | head -c 300); nothing changed" >&2
      exit 1
      ;;
    401 | 403)
      echo "rc vectordb: the Qdrant at $uri refused the API key (HTTP $code); nothing changed" >&2
      exit 1
      ;;
  esac
  if [ "$code" != 200 ] || ! jq -e '.status == "ok" and (.result.collections | type == "array")' "$work/body" >/dev/null 2>&1; then
    echo "rc vectordb: $uri does not answer as Qdrant does (HTTP $code from /collections); check the address; nothing changed" >&2
    exit 1
  fi
  vectordb_apply "$env_file" qdrant "$uri" "$key"
}

# vectordb_b64url_json <part> <jq filter>: succeeds when the base64url part (padding put back)
# decodes to JSON for which the filter is true. The part goes through a pipe, never a command line.
vectordb_b64url_json() {
  local part
  part="$(tr '_-' '/+' <<<"$1")"
  while [ $((${#part} % 4)) -ne 0 ]; do part+="="; done
  base64 -d <<<"$part" 2>/dev/null | jq -e "$2" >/dev/null 2>&1
}

# vectordb_manage_access <key>: succeeds for a plain API key, and for an access token whose payload
# gives manage access, "access": "m", or no access claim, which Qdrant reads as manage
# (https://qdrant.tech/documentation/security/#granular-access-api-keys). A key is an access token
# (a JWT) when it is three base64url parts separated by dots and the first decodes to a JSON object
# with an alg; any other key, abc.def.ghi included, is a plain key, for the probe to try. A read-only
# token, a token limited to some collections (an array) or a payload that cannot be read fails: Open
# WebUI creates its own collections, which only manage access allows. The signature is the
# Qdrant's to check, in the probe.
vectordb_manage_access() {
  [[ "$1" =~ ^([A-Za-z0-9_-]*)\.([A-Za-z0-9_-]*)\.[A-Za-z0-9_-]*$ ]] || return 0
  local header="${BASH_REMATCH[1]}" payload="${BASH_REMATCH[2]}"
  vectordb_b64url_json "$header" 'type == "object" and has("alg")' || return 0
  vectordb_b64url_json "$payload" 'type == "object" and ((has("access") | not) or .access == "m")'
}

# vectordb_lock: hold the lock of rc vectordb, a 0600 file beside the .env, until rc exits, or refuse
# at once when another rc vectordb holds it: two runs would write the same .env and remove each
# other's work directory. The file stays; the lock is the open file, released when rc exits.
vectordb_lock() {
  local lock old
  lock="$(p /opt/vps-apps-data/openwebui/.vectordb-lock)"
  old="$(umask)"
  umask 077
  exec {VECTORDB_LOCK_FD}>>"$lock"
  umask "$old"
  if ! flock -n "$VECTORDB_LOCK_FD"; then
    echo "rc vectordb: another rc vectordb is running on this server; run it again once that one has finished" >&2
    exit 1
  fi
}

# vectordb_workdir: a 0700 work directory beside the .env, in VECTORDB_WORK, made once and removed
# when rc exits; one a killed run left is removed first, which only the holder of the lock
# (vectordb_lock) does. Never called in $(...): the variable and the trap must be the main shell's.
vectordb_workdir() {
  local data
  data="$(p /opt/vps-apps-data/openwebui)"
  if [ -z "${VECTORDB_WORK:-}" ]; then
    rm -rf "$data"/.vectordb.*
    VECTORDB_WORK="$(mktemp -d "$data/.vectordb.XXXXXX")"
    chmod 700 "$VECTORDB_WORK"
    trap 'rm -rf "$VECTORDB_WORK"' EXIT
    vectordb_traps_cleanup
  fi
}

# vectordb_traps_cleanup: an interrupt (INT, TERM, HUP) ends rc with 128 + the signal number, which
# runs the EXIT trap that removes the work directory. For the times nothing needs putting back.
vectordb_traps_cleanup() {
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}

# vectordb_traps_rollback <env-file>: an interrupt puts the previous .env back instead
# (vectordb_interrupted), for the time the .env may hold the new setting and Open WebUI was not seen
# to answer with it.
vectordb_traps_rollback() {
  VECTORDB_ENV_FILE="$1"
  trap 'vectordb_interrupted INT 130' INT
  trap 'vectordb_interrupted TERM 143' TERM
  trap 'vectordb_interrupted HUP 129' HUP
}

# vectordb_interrupted <signal> <status>: put the previous .env back (vectordb_restore) and recreate
# Open WebUI with it once, without waiting, then say so and exit with <status>. Further interrupts
# are ignored meanwhile, and no failure ends it early: after a dropped SSH session (the HUP) every
# write to the terminal fails, so the rollback runs first, with compose's output discarded, and the
# messages after it may fail.
vectordb_interrupted() {
  local restored=0 up=1
  set +e
  trap '' INT TERM HUP
  if vectordb_restore "$VECTORDB_ENV_FILE"; then
    restored=1
    compose_run "$VECTORDB_ENV_FILE" up -d openwebui >/dev/null 2>&1
    up=$?
  fi
  echo "rc vectordb: interrupted ($1)" >&2 || true
  if [ "$restored" -eq 0 ]; then
    vectordb_say_kept "$VECTORDB_ENV_FILE"
  elif [ "$up" -eq 0 ]; then
    echo "rc vectordb: the previous setting is back, and Open WebUI was started again with it; rc status shows when it answers" >&2 || true
  else
    echo "rc vectordb: the previous setting is back, but Open WebUI could not be started again with it (rc logs shows why)" >&2 || true
  fi
  exit "$2"
}

# vectordb_env <env-file> <db> [<uri> <key>]: print the .env with OPENWEBUI_VECTOR_DB set to <db>,
# and OPENWEBUI_QDRANT_URI and OPENWEBUI_QDRANT_API_KEY set to <uri> and <key> for qdrant, or left
# out for chroma. A key's first line is replaced where it stands and any later one dropped, a key
# without a line is added at the end, and every other line is printed as it is.
vectordb_env() {
  local line key k seen=" "
  local -A want=([OPENWEBUI_VECTOR_DB]="$2")
  if [ "$2" = qdrant ]; then
    want[OPENWEBUI_QDRANT_URI]="$3"
    want[OPENWEBUI_QDRANT_API_KEY]="$4"
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    key="${line%%=*}"
    case "$key" in
      OPENWEBUI_VECTOR_DB | OPENWEBUI_QDRANT_URI | OPENWEBUI_QDRANT_API_KEY)
        if [ -n "${want[$key]+x}" ] && [[ "$seen" != *" $key "* ]]; then
          printf '%s=%s\n' "$key" "${want[$key]}"
          seen+="$key "
        fi
        ;;
      *) printf '%s\n' "$line" ;;
    esac
  done <"$1"
  for k in OPENWEBUI_VECTOR_DB OPENWEBUI_QDRANT_URI OPENWEBUI_QDRANT_API_KEY; do
    if [ -n "${want[$k]+x}" ] && [[ "$seen" != *" $k "* ]]; then
      printf '%s=%s\n' "$k" "${want[$k]}"
    fi
  done
}

# vectordb_up <env-file>: recreate Open WebUI with the .env as it is now and wait, bounded, until it
# answers on its own name (rc_restart_check, as rc restart waits).
vectordb_up() {
  local deadline
  compose_run "$1" up -d openwebui || return 1
  # In base 10: a wait written 08 is eight seconds, not an octal number (rc_vectordb checked digits).
  deadline=$((SECONDS + 10#${RC_VECTORDB_WAIT:-600}))
  # In a subshell, as rc restart runs it: a check may exit or set options.
  until (rc_restart_check) >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep "$((10#${RC_VECTORDB_INTERVAL:-5}))"
  done
}

# vectordb_write <env-file>: store stdin as the .env, 0600, through env.new in the work directory and a
# rename onto the .env: the same directory, so a reader never sees a partial file, as with
# write_atomic. The partial file an interrupt leaves is in the work directory, which rc removes on
# exit, so no copy of the key stays beside the .env.
vectordb_write() {
  local new="$VECTORDB_WORK/env.new"
  (umask 077 && cat >"$new") && chmod 600 "$new" && mv -f "$new" "$1"
}

# vectordb_restore <env-file>: put the .env from before back. When it cannot be written, the copy is
# moved beside the .env as .env.vectordb-before, 0600 as it is (a rename, which needs no free space),
# out of the work directory that rc removes on exit, its path in VECTORDB_KEPT, and it fails. It
# prints nothing: the callers speak once the rollback is done (vectordb_say_kept).
vectordb_restore() {
  local env_file="$1"
  VECTORDB_KEPT=""
  vectordb_write "$env_file" <"$VECTORDB_WORK/env.before" && return 0
  VECTORDB_KEPT="$(dirname "$env_file")/.env.vectordb-before"
  if ! mv -f "$VECTORDB_WORK/env.before" "$VECTORDB_KEPT"; then
    # Kept where it is: rc no longer removes the work directory on exit.
    trap - EXIT
    VECTORDB_KEPT="$VECTORDB_WORK/env.before"
  fi
  return 1
}

# vectordb_say_kept <env-file>: say that the previous .env could not be put back, and where its copy
# is (VECTORDB_KEPT); a failed write to the terminal does not end rc.
vectordb_say_kept() {
  echo "rc vectordb: the previous setting could not be put back in $1; a copy of the previous .env is in $VECTORDB_KEPT" >&2 || true
}

# vectordb_apply <env-file> <db> [<uri> <key>]: write the setting (vectordb_env), recreate Open
# WebUI and wait for it; on a failure, put the previous .env back (vectordb_restore), bring Open
# WebUI up with it and exit 1.
vectordb_apply() {
  local env_file="$1" work
  vectordb_workdir
  work="$VECTORDB_WORK"
  cp "$env_file" "$work/env.before"
  chmod 600 "$work/env.before"
  vectordb_traps_rollback "$env_file"
  vectordb_env "$@" | vectordb_write "$env_file"
  # From here until the outcome is known, no message may end rc: on the terminal of an SSH session
  # that has dropped every write fails, and the previous setting must still come back.
  echo "recreating Open WebUI, waiting until it answers on https://$VA_HOST" || true
  if ! vectordb_up "$env_file"; then
    # The rollback before any message.
    if ! vectordb_restore "$env_file"; then
      echo "rc vectordb: Open WebUI does not answer with the new setting" >&2 || true
      vectordb_say_kept "$env_file"
      exit 1
    fi
    vectordb_traps_cleanup
    echo "rc vectordb: Open WebUI does not answer with the new setting; the previous setting is back, recreating Open WebUI with it" >&2 || true
    # The recreate removes the container that failed, and its log with it, so rc logs is offered only
    # when Open WebUI is still down.
    if vectordb_up "$env_file"; then
      echo "rc vectordb: Open WebUI runs again with the previous setting, nothing changed" >&2 || true
    else
      echo "rc vectordb: Open WebUI does not answer with the previous setting either (rc logs shows why)" >&2 || true
    fi
    exit 1
  fi
  vectordb_traps_cleanup
  vectordb_show "$env_file"
  echo "Vectors are not moved: index the documents added before again with Reindex in Admin Panel > Settings > Documents, or upload them again"
}
