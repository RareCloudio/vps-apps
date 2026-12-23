#!/usr/bin/env bash
# End-to-end smoke test of a real, fresh Ubuntu 24.04 VPS. Run from a workstation (Git Bash on
# Windows with the Windows OpenSSH client, or any bash). It never creates or deletes a server.
#
# Usage:
#   tests/e2e/vps-smoke.sh --ssh-key <path> --ip <ipv4>
#     --app <docker|n8n|nextcloud|forgejo|wordpress|uptimekuma|grafana|openwebui|qdrant|postgresql|mariadb|valkey|nodejs|python|ghrunner|glrunner|coolify|hermes> [--mode starter|pro] \
#     --version <sha40> --password-file <file> [--root-password-file <file>] [--checks 1,2,3]
#     [--expect-pw-auth yes|no|auto]
#   For ghrunner, glrunner, qdrant, postgresql, mariadb, valkey and hermes, --root-password-file is the test
#   server's root password: their server page takes it (checks 19, 20, 22, 23, 25, 26 and 29 fail without
#   it, and say so).
#   For ghrunner and glrunner, E2E_RUNNER_URL and E2E_RUNNER_TOKEN_FILE (both optional) make check 19
#   or 20 register the runner from the page with a real repository or GitLab instance.
#
# One PASS or FAIL line per check, in the form `PASS <n> <name>` or `FAIL <n> <name>: <reason>`.
# Exit 0 only when every selected check passed. Progress goes to stderr. The password is read from
# the file and sent over ssh stdin, through jq stdin, in a curl config on stdin (curl -K -) or read
# by curl from a file in the temp dir; it is never printed and never put on a command line. The root
# password is handled the same way. The rendered recipe holds the password, so it lives only in a 0700 temp dir that is removed when the script
# ends.
# shellcheck disable=SC2016 # remote commands are single-quoted on purpose: they expand on the VPS
set -euo pipefail
# The Virtualizor tokens are replaced as plain text; an "&" in a password must stay an "&".
shopt -u patsub_replacement 2>/dev/null || true

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

usage() {
  cat >&2 <<'USAGE'
usage: vps-smoke.sh --ssh-key <path> --ip <ipv4>
                    --app <docker|n8n|nextcloud|forgejo|wordpress|uptimekuma|grafana|openwebui|qdrant|postgresql|mariadb|valkey|nodejs|python|ghrunner|glrunner|coolify|hermes>
                    [--mode starter|pro]
                    --version <sha40> --password-file <file> [--root-password-file <file>]
                    [--checks 1,2,3,...] [--expect-pw-auth yes|no|auto] [--probe-host <ipv4>]
checks:
   1 install        render the recipe, substitute the Virtualizor tokens, run it as root
   2 status         /.well-known/rarecloud-app-status reads installing, then ready; /.well-known/app-status too
   3 https          https://<ip-dashed>.sslip.io/ answers with a valid certificate
   4 n8n            UTC, Valkey password (pro), login, workflow run, password change, reboot, rc update (n8n only)
   5 docker         whoami over HTTPS, postgres closed/open/closed, IPv4 + IPv6 (docker only)
   6 resume         kill the install after app_up_setup, the timer resumes it (needs a fresh OS)
   7 domain         rc domain add app.<ip-dashed>.sslip.io serves the app on that name too
   8 hub-64         record the IPv6 /64, the pulls of the install and the Docker Hub rate limit
   9 timer          three minutes after ready: still ready, timer inactive, password file gone
  10 docker-info    docker info works with the daemon.json in place
  11 nft-reboot     nft -c passes; no "ordering cycle" in the journal after a reboot
  12 rc-port        rc port open/close leaves DOCKER-USER without a stale rule or a duplicate
  13 ssh            sshd on 22, password login and authorized_keys as the VPS shows them
  14 nextcloud      WebDAV as admin answers 207, a wrong password 401 (nextcloud only)
  15 forgejo        gitadmin is an active admin, the password refused over the API, a captcha on sign-in,
                   sign-up closed, git SSH on 2222 (forgejo only)
  16 wordpress      wp-login.php as admin, installer closed, registration off, xmlrpc.php 403 (wordpress only)
  17 uptimekuma     setup no longer offered, admin logs in through the proxy (uptimekuma only)
  18 grafana        admin login, signup off, data sources, node metrics, Loki push only with its credential
  19 ghrunner       the registration page: root password login and lockout, CSRF, token checks, host side,
                   the runner installed (ghrunner only)
  20 glrunner       the registration page: root password login and lockout, CSRF, token checks, host side,
                   GitLab Runner running (glrunner only)
  21 openwebui      admin login through the proxy, sign-up closed, the websocket on its own origin only (openwebui only)
  22 qdrant         no key, a wrong key or the install password refused, the generated key works (a test
                   collection made and dropped), / sends a browser to the server page and stays Qdrant's for
                   API clients, the page's root password login and lockout, the key it shows works, a new key
                   from it (the old one refused), 6333, 6334 and 8080 closed (qdrant only)
  23 postgresql     the page's root password login and lockout, the password it shows; psql over the
                   internet: TLS verified as admin, pgvector in app, no TLS refused before a password,
                   postgres and a wrong password refused; a new password from the page (the old one
                   refused), the passwords in no log, 5432 open (postgresql only)
  24 coolify        the dashboard's login page over HTTPS, sign-up closed (the page and a post), a wrong
                   password refused, the owner email logs in through HTTPS, 8000, 6001, 6002 and 8080
                   closed on IPv4 and IPv6, the password in no file or log, Coolify's SSH key limited
                   and still working, Docker's address pools, the DOCKER-USER drop rules, Coolify's proxy
                   on 80 and 443 with the base proxy stopped, and both again with the HTTPS login after
                   rc restart and after rc update (coolify only)
  25 mariadb        the page's root password login and lockout, the password it shows; the mariadb client
                   over the internet: TLS verified as admin on 12.3, no TLS refused for its transport
                   with or without the password, root and a wrong password refused, CREATE USER,
                   grants on the wildcard and on mysql, and performance_schema refused to admin; a
                   new password from the page (the old one refused), root by the socket only, the
                   passwords in no log, 3306 open (mariadb only)
  26 valkey         the page's root password login and lockout, the password it shows; valkey-cli over
                   the internet: TLS verified as app on Valkey 9, the certificate for the name, no TLS
                   closed, no login, the default user and a wrong password refused, the commands that
                   take the server over refused, an EVAL, a key kept across rc restart; a new password
                   from the page (the old one refused), rc valkey, the passwords in no log, 6379 open
                   (valkey only)
  27 nodejs         the starter over HTTPS, 3000 closed from the internet and from Docker's default
                   network and open to the web network only, Node.js on its major from NodeSource,
                   PM2 at its version run by node in its own unit, the user node locked and without
                   sudo, root's keys copied; the deploy guide as node over SSH (git clone, npm ci,
                   npm run build, pm2 startOrReload ~/ecosystem.config.cjs, pm2 save, then git pull,
                   npm ci, pm2 reload ~/ecosystem.config.cjs), rc status, rc logs, rc restart; PM2
                   started by node outside its unit, rc status reporting it and leaving it,
                   rc restart moving it into its unit; rc update (the app untouched), then a Docker
                   restart and a reboot with the app still served (nodejs only)
  28 python         the starter over HTTPS, 8000 closed from the internet and from Docker's default
                   network and open to the web network only, uv at its pinned version, the app's
                   Python on the starter's line, app.service hardened and run by python, the user
                   python locked and without sudo, root's keys copied, the app's logs in python's
                   own journal, /etc/uv/uv.toml only-managed and uv python find 3.12 never Ubuntu's,
                   PYTHONUNBUFFERED=1 in app.service, python's home its own; the deploy guide as
                   python over SSH (git clone, uv sync --frozen, systemctl restart app, then git
                   pull, uv sync --frozen, systemctl restart app), each step checked, with a second
                   FastAPI app that sees https and the visitor's address (X-Forwarded-Proto and
                   X-Forwarded-For), then the requirements.txt deploy run twice and its update;
                   journalctl -u app as python, a restart of another unit refused; rc status, rc
                   logs, rc restart, rc update (the app untouched), then a Docker restart and a
                   reboot with the app still served (python only)
  29 hermes         the setup page's root password login and lockout, CSRF, a malformed token and an
                   empty allow-list refused, a Telegram bot saved from the page with its token shown
                   only as saved and in no log, the made-up token said to be refused by Telegram,
                   then turned off; the Webapp at /app/ (/ to /app/, its sign-in, callback and
                   WebSocket under /app/, its notification worker at /app/ only); the apply unit, the agent with no published port, on its own
                   network, nothing listening beyond loopback, its settings passing hermesctl.py
                   check, its limits; from inside it the cloud metadata and the host's SSH and 443
                   unreachable, the internet reachable, the metadata service unreachable all through
                   a restart of Docker; 8642, 9119, 9120 and 8080 closed (hermes only)
Default checks: docker 1 2 3 5 7 8 9 10 11 12 13; n8n 1 2 3 4 7 8 9 10 11 12 13; nextcloud,
forgejo, wordpress, uptimekuma, grafana, openwebui, qdrant, postgresql, mariadb, valkey, nodejs, python, ghrunner, glrunner,
coolify and hermes 1 2 3, their own check (14 to 29), then 7 8 9 10 11 12 13. Check 6 is never a default (it
installs by itself, so it cannot follow check 1). Selected checks run in this order: 1 6 2 3 4 5 14
15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 7 8 10 12 13 9 11.
Checks 19, 20, 22, 23, 25, 26 and 29 log in to the server page with the server's root password, from
--root-password-file. Checks 19 and 20 register the runner for real only when E2E_RUNNER_URL (the
repository, organization or GitLab address) and E2E_RUNNER_TOKEN_FILE (a file with the registration
token) are set.
Check 23 runs psql in a container of the server's own PostgreSQL image: on this machine when Docker
runs here (it verifies the certificate with this machine's CA bundle, or E2E_CA_BUNDLE), else on
the server over ssh, from the server's own address. E2E_PSQL=runner or E2E_PSQL=server picks one.
Check 25 runs the mariadb client the same way, from the server's own MariaDB image; E2E_MARIADB=runner
or E2E_MARIADB=server picks where. Check 26 runs valkey-cli the same way, from the server's own Valkey
image; E2E_VALKEY=runner or E2E_VALKEY=server picks where.
USAGE
  exit 2
}

SSH_KEY="" IP="" APP="" MODE="" VERSION="" PWFILE="" CHECKS="" EXPECT_PW="auto" PROBE="" ROOTPWFILE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --ssh-key | --ip | --app | --mode | --version | --password-file | --root-password-file | --checks | --expect-pw-auth | --probe-host)
      [ $# -ge 2 ] || usage
      case "$1" in
        --ssh-key) SSH_KEY="$2" ;;
        --ip) IP="$2" ;;
        --app) APP="$2" ;;
        --mode) MODE="$2" ;;
        --version) VERSION="$2" ;;
        --password-file) PWFILE="$2" ;;
        --root-password-file) ROOTPWFILE="$2" ;;
        --checks) CHECKS="$2" ;;
        --expect-pw-auth) EXPECT_PW="$2" ;;
        --probe-host) PROBE="$2" ;;
      esac
      shift 2
      ;;
    *) usage ;;
  esac
done

octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
[[ "$IP" =~ ^${octet}(\.${octet}){3}$ ]] || { echo "vps-smoke: --ip must be an IPv4 address" >&2; usage; }
case "$APP" in
  docker | n8n | nextcloud | forgejo | wordpress | uptimekuma | grafana | openwebui | qdrant | postgresql | mariadb | valkey | nodejs | python | ghrunner | glrunner | coolify | hermes) ;;
  *)
    echo "vps-smoke: --app must be docker, n8n, nextcloud, forgejo, wordpress, uptimekuma, grafana, openwebui," \
      "qdrant, postgresql, mariadb, valkey, nodejs, python, ghrunner, glrunner, coolify or hermes" >&2
    usage
    ;;
esac
case "$MODE" in
  "") ;;
  starter | pro) [ "$APP" = n8n ] || { echo "vps-smoke: --mode only goes with --app n8n" >&2; usage; } ;;
  *) echo "vps-smoke: --mode must be starter or pro" >&2; usage ;;
esac
[[ "$VERSION" =~ ^[0-9a-f]{40}$ ]] || { echo "vps-smoke: --version must be 40 lowercase hex characters" >&2; usage; }
[ -f "$SSH_KEY" ] || { echo "vps-smoke: --ssh-key file not found" >&2; usage; }
[ -f "$PWFILE" ] || { echo "vps-smoke: --password-file not found" >&2; usage; }
[ -z "$ROOTPWFILE" ] || [ -f "$ROOTPWFILE" ] || { echo "vps-smoke: --root-password-file not found" >&2; usage; }
if [ -n "$PROBE" ]; then
  [[ "$PROBE" =~ ^${octet}(\.${octet}){3}$ ]] || { echo "vps-smoke: --probe-host must be an IPv4 address" >&2; usage; }
  [ "$PROBE" != "$IP" ] || { echo "vps-smoke: --probe-host must be another server than --ip" >&2; usage; }
fi
case "$EXPECT_PW" in yes | no | auto) ;; *) echo "vps-smoke: --expect-pw-auth must be yes, no or auto" >&2; usage ;; esac

ORDER=(1 6 2 3 4 5 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 7 8 10 12 13 9 11)
if [ -z "$CHECKS" ]; then
  case "$APP" in
    docker) CHECKS="1,2,3,5,7,8,9,10,11,12,13" ;;
    n8n) CHECKS="1,2,3,4,7,8,9,10,11,12,13" ;;
    nextcloud) CHECKS="1,2,3,14,7,8,9,10,11,12,13" ;;
    forgejo) CHECKS="1,2,3,15,7,8,9,10,11,12,13" ;;
    wordpress) CHECKS="1,2,3,16,7,8,9,10,11,12,13" ;;
    uptimekuma) CHECKS="1,2,3,17,7,8,9,10,11,12,13" ;;
    grafana) CHECKS="1,2,3,18,7,8,9,10,11,12,13" ;;
    openwebui) CHECKS="1,2,3,21,7,8,9,10,11,12,13" ;;
    qdrant) CHECKS="1,2,3,22,7,8,9,10,11,12,13" ;;
    postgresql) CHECKS="1,2,3,23,7,8,9,10,11,12,13" ;;
    mariadb) CHECKS="1,2,3,25,7,8,9,10,11,12,13" ;;
    valkey) CHECKS="1,2,3,26,7,8,9,10,11,12,13" ;;
    nodejs) CHECKS="1,2,3,27,7,8,9,10,11,12,13" ;;
    python) CHECKS="1,2,3,28,7,8,9,10,11,12,13" ;;
    ghrunner) CHECKS="1,2,3,19,7,8,9,10,11,12,13" ;;
    glrunner) CHECKS="1,2,3,20,7,8,9,10,11,12,13" ;;
    coolify) CHECKS="1,2,3,24,7,8,9,10,11,12,13" ;;
    hermes) CHECKS="1,2,3,29,7,8,9,10,11,12,13" ;;
  esac
fi
SELECTED=" "
IFS=',' read -r -a _picked <<<"$CHECKS"
for n in "${_picked[@]}"; do
  [[ "$n" =~ ^([1-9]|1[0-9]|2[0-9])$ ]] || { echo "vps-smoke: --checks takes numbers from 1 to 29" >&2; usage; }
  SELECTED="$SELECTED$n "
done
if [[ "$SELECTED" == *" 1 "* && "$SELECTED" == *" 6 "* ]]; then
  echo "vps-smoke: checks 1 and 6 both install; run 6 alone on a fresh OS" >&2
  exit 2
fi

for tool in curl jq; do
  command -v "$tool" >/dev/null 2>&1 || { echo "vps-smoke: $tool is required" >&2; exit 2; }
done

if [ -n "${E2E_SSH:-}" ]; then
  SSH_BIN="$E2E_SSH"
elif [ -x /c/Windows/System32/OpenSSH/ssh.exe ]; then
  SSH_BIN=/c/Windows/System32/OpenSSH/ssh.exe
else
  SSH_BIN=ssh
fi
if [ "$SSH_BIN" != ssh ] && [ -x "$(dirname "$SSH_BIN")/ssh-keygen.exe" ]; then
  KEYGEN_BIN="$(dirname "$SSH_BIN")/ssh-keygen.exe"
else
  KEYGEN_BIN=ssh-keygen
fi
if [ "$SSH_BIN" != ssh ] && [ -x "$(dirname "$SSH_BIN")/ssh-keyscan.exe" ]; then
  KEYSCAN_BIN="$(dirname "$SSH_BIN")/ssh-keyscan.exe"
else
  KEYSCAN_BIN=ssh-keyscan
fi

# winpath <path>: the form a native Windows program understands; the path itself elsewhere.
winpath() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

TMP="$(mktemp -d)"
chmod 700 "$TMP"
cleanup() {
  rm -rf "$TMP"
}
trap cleanup EXIT

IPD="${IP//./-}"
HOST="$IPD.sslip.io"
# The customer email Virtualizor puts in {{username}}; it becomes the n8n owner login and the
# WordPress admin email.
OWNER_EMAIL="e2e-owner@$HOST"
KNOWN_HOSTS="$TMP/known_hosts"
JAR="$TMP/jar"
BODY="$TMP/body"
APIKEY_HDR="$TMP/apikey.hdr"
: >"$KNOWN_HOSTS"

SSH_OPTS=(-T -i "$(winpath "$SSH_KEY")" -o IdentitiesOnly=yes -o BatchMode=yes
  -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$(winpath "$KNOWN_HOSTS")"
  -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)

PW="$(
  cat "$PWFILE"
  printf x
)"
PW="${PW%x}"
# One trailing newline, the one an editor adds, is not part of the password: the recipe removes the
# one its own heredoc adds in the same way (truncate -s -1). Every other byte is kept.
PW="${PW%$'\n'}"
# The server's root password, for the server page's login: copied into the private temp dir without
# its trailing newline, so curl url-encodes it from there. ROOT_PW_FILE is empty without the option.
ROOT_PW_FILE=""
if [ -n "$ROOTPWFILE" ]; then
  ROOT_PW_FILE="$TMP/root.pw"
  _rp="$(
    cat "$ROOTPWFILE"
    printf x
  )"
  _rp="${_rp%x}"
  printf '%s' "${_rp%$'\n'}" >"$ROOT_PW_FILE"
  _rp=""
fi

READY=unknown # unknown | yes | no
REASON=""
NOTE=""

exec 9>&2 # curl_t logs its retries here, even where a caller sends stderr to /dev/null
say() { printf '[%4ss] %s\n' "$SECONDS" "$*" >&2; }
fail() {
  REASON="$*"
  return 1
}

# Every remote call has a ceiling (120 s by default), so a hung remote command cannot block the run.
# vcmd <command string>: run on the VPS as root, stdin closed.
vcmd() { timeout 120 "$SSH_BIN" "${SSH_OPTS[@]}" "root@$IP" "$1" </dev/null; }
# vcmd_t <seconds> <command string>: the same with another ceiling.
vcmd_t() {
  local secs="$1"
  shift
  timeout "$secs" "$SSH_BIN" "${SSH_OPTS[@]}" "root@$IP" "$1" </dev/null
}
# vscript_t <seconds> [args...]: run the script on stdin with bash on the VPS. Args must be plain tokens.
vscript_t() {
  local secs="$1"
  shift
  timeout "$secs" "$SSH_BIN" "${SSH_OPTS[@]}" "root@$IP" "bash -s -- $*"
}
# vscript [args...]: vscript_t with the default ceiling.
vscript() { vscript_t 120 "$@"; }

# leak_scan_script <reads>: the script for the server that looks for the secrets of the pattern
# file it gets on stdin (grep -F, one per line) in the logs <reads> writes to its stdout. <reads> is
# shell that calls `unread <what>` for every log it cannot read, and may call `logs_of <compose
# project> <service>` for a container's log (one container of that service must exist, running or
# not). Prints leak when grep finds a secret, clean when it finds none and every log was read, and
# unreadable: <what> otherwise: a log that could not be read, a missing container or a grep error is
# never clean. Every read failure is collected in a file, since the reads run in a subshell.
leak_scan_script() {
  cat <<'EOF'
exec 3<&0 0</dev/null
e="$(mktemp)" || { echo 'unreadable: mktemp'; exit 0; }
unread() { printf '%s; ' "$1" >>"$e"; }
logs_of() {
  c="$(docker ps -aq --filter "label=com.docker.compose.project=$1" --filter "label=com.docker.compose.service=$2")" ||
    { unread "docker ps for $2"; return 0; }
  c="$(printf '%s\n' "$c" | head -n 1)"
  [ -n "$c" ] || { unread "no $2 container"; return 0; }
  docker logs "$c" || unread "docker logs $2"
}
{
EOF
  printf '%s\n' "$1"
  cat <<'EOF'
} 2>&1 | grep -qF -f /dev/fd/3
g=$?
r="$(cat "$e")"
rm -f "$e"
if [ "$g" -eq 0 ]; then
  echo leak
elif [ "$g" -eq 1 ] && [ -z "$r" ]; then
  echo clean
else
  echo "unreadable: ${r:-grep exit $g}"
fi
EOF
}

# leak_scan <pattern file> <reads>: leak_scan_script run on the server, the pattern file on ssh
# stdin, so no secret is on a command line there. A pattern file that is empty or holds an empty
# line (which would match nothing, or everything) never reaches the server. Prints what the script
# prints, or unreadable: <why>.
leak_scan() {
  local out
  if [ ! -s "$1" ] || grep -qx '' "$1"; then
    echo 'unreadable: no secret to look for'
    return 0
  fi
  out="$(timeout 120 "$SSH_BIN" "${SSH_OPTS[@]}" "root@$IP" "$(leak_scan_script "$2")" <"$1" 2>/dev/null | tr -d '\r\n')" || out=""
  printf '%s\n' "${out:-unreadable: no answer over ssh}"
}

wait_ssh() {
  local deadline=$((SECONDS + $1))
  until vcmd true >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 5
  done
}

# http_code <curl args...>: the HTTP status, 000 when nothing answered.
http_code() {
  curl_t -sS -o /dev/null -w '%{http_code}' --max-time 15 "$@" 2>/dev/null || true
}

status_now() { curl -s --max-time 5 "http://$IP/.well-known/rarecloud-app-status" 2>/dev/null | tr -d '\r\n' || true; }

# curl_t <curl args...>: curl, with a few retries on transport errors (35 TLS, 52, 56, 7, 28). The
# Windows TLS stack (schannel) sometimes fails a handshake for no reason. Only the last attempt's
# stdout is printed, so a -w '%{http_code}' value is never doubled.
curl_t() {
  local try out rc
  for try in 1 2 3 4; do
    rc=0
    out="$(curl "$@")" || rc=$?
    case "$rc" in
      35 | 52 | 56 | 7 | 28) ;;
      *) break ;;
    esac
    [ "$try" -lt 4 ] || break
    say "curl transport error $rc, retry $try of 3" 2>&9
    sleep 2
  done
  printf '%s' "$out"
  return "$rc"
}

# https_has <url> <grep pattern>: the page loads and contains the pattern.
https_has() {
  local out
  out="$(curl_t -fsS --max-time 15 "$1" 2>/dev/null)" || return 1
  grep -q "$2" <<<"$out"
}

# curl_cred <user> <password file> <curl args...>: curl with the basic credential in a config read
# on stdin (curl -K -), so the password is on no command line. In the config's double quotes a
# backslash and a double quote are escaped. Transport errors are retried as in curl_t, and every
# attempt gets the config again.
curl_cred() {
  local cfg pw try out rc bs="\\" q='"'
  pw="$(
    cat "$2"
    printf x
  )"
  pw="${pw%x}"
  # Quoted replacements: an unquoted \\\\ collapses to one backslash in bash 5.3.
  pw="${pw//"$bs"/"$bs$bs"}"
  pw="${pw//"$q"/"$bs$q"}"
  cfg="user = \"$1:$pw\""
  pw=""
  shift 2
  for try in 1 2 3 4; do
    rc=0
    out="$(curl -K - "$@" <<<"$cfg")" || rc=$?
    case "$rc" in
      35 | 52 | 56 | 7 | 28) ;;
      *) break ;;
    esac
    [ "$try" -lt 4 ] || break
    say "curl transport error $rc, retry $try of 3" 2>&9
    sleep 2
  done
  printf '%s' "$out"
  return "$rc"
}

# app_health_path: the page Nextcloud, Forgejo, WordPress, Uptime Kuma, Grafana, Open WebUI, Qdrant
# and Coolify answer once they are up (Coolify's health endpoint, on its dashboard's name); nothing
# for docker and n8n. Uptime
# Kuma's / only redirects. The runner apps' page answers it without a login (page_health_ok), and so
# do the PostgreSQL, MariaDB, Valkey and Hermes Agent server pages, under /_server.
app_health_path() {
  case "$APP" in
    nextcloud) echo /status.php ;;
    forgejo) echo /api/healthz ;;
    wordpress) echo '/?rest_route=/' ;;
    uptimekuma) echo /api/entry-page ;;
    grafana) echo /api/health ;;
    openwebui) echo /health ;;
    qdrant | ghrunner | glrunner) echo /healthz ;;
    postgresql | mariadb | valkey | hermes) echo /_server/healthz ;;
    coolify) echo /api/health ;;
    nodejs | python) echo / ;;
  esac
}

# app_health_ok <name>: https://<name><health path> loads with a valid certificate and says the app
# is up: Nextcloud installed, Forgejo's health check passing, WordPress naming https://<host> as its
# home, Uptime Kuma's entry page, Grafana's database, Open WebUI's status, Qdrant's health line. A
# runner app's page and the PostgreSQL, MariaDB, Valkey and Hermes Agent server pages answer ok
# (page_health_ok).
app_health_ok() {
  local out
  if is_runner_app || [ "$APP" = postgresql ] || [ "$APP" = mariadb ] || [ "$APP" = valkey ] || [ "$APP" = hermes ]; then
    page_health_ok "$1"
    return
  fi
  out="$(curl_t -fsS --max-time 15 "https://$1$(app_health_path)" 2>/dev/null)" || return 1
  case "$APP" in
    nextcloud) jq -e '.installed == true' <<<"$out" ;;
    forgejo) jq -e '.status == "pass"' <<<"$out" ;;
    wordpress) jq -e --arg h "https://$HOST" '.home == $h' <<<"$out" ;;
    uptimekuma) jq -e '.type == "entryPage"' <<<"$out" ;;
    grafana) jq -e '.database == "ok"' <<<"$out" ;;
    openwebui) jq -e '.status == true' <<<"$out" ;;
    qdrant) grep -q 'healthz check passed' <<<"$out" ;;
    coolify) [ "$out" = OK ] ;;
    nodejs) grep -q 'Your Node.js server is ready' <<<"$out" ;;
    python) grep -q 'Your Python server is ready' <<<"$out" ;;
    *) false ;;
  esac >/dev/null 2>&1
}

# app_pw_file <file>: the password the app's admin logs in with, into <file>: the generated one from
# /root/vps-apps-credentials.txt when the install had to make one (NOTE then says so), else the
# install password. The generated one is read over ssh into the private temp dir, never printed.
app_pw_file() {
  local gen
  gen="$(vcmd 'sed -n "s/^Password: //p" /root/vps-apps-credentials.txt 2>/dev/null | head -n 1' 2>/dev/null | tr -d '\r\n')" || gen=""
  if [ -n "$gen" ]; then
    printf '%s' "$gen" >"$1"
    NOTE="the install password was refused: logged in with the generated one from /root/vps-apps-credentials.txt"
  else
    printf '%s' "$PW" >"$1"
  fi
  gen=""
}

# --- the server page (ghrunner, glrunner, qdrant, postgresql, mariadb, valkey, hermes) ----------

is_runner_app() { [ "$APP" = ghrunner ] || [ "$APP" = glrunner ]; }
is_page_app() { is_runner_app || [ "$APP" = qdrant ] || [ "$APP" = postgresql ] || [ "$APP" = mariadb ] || [ "$APP" = valkey ] || [ "$APP" = hermes ]; }

# The page's path prefix: / on the runner apps, /_server/ on Qdrant (whose own routes take the rest),
# on Hermes Agent (whose Webapp takes the rest once it has a sign-in) and on PostgreSQL, MariaDB and
# Valkey (where / sends every visitor to /_server/).
PAGE_PREFIX=""
case "$APP" in qdrant | postgresql | mariadb | valkey | hermes) PAGE_PREFIX=/_server ;; esac
# PAGE_JAR keeps the page's cookies (the session and the login form's CSRF value): they are Secure,
# so curl sends them back over HTTPS only, which is what these checks use.
PAGE_JAR="$TMP/page.jar"
PAGE_BAD_PW="$TMP/page-bad.pw"

# page_gate_closed <name>: https://<name><prefix>/ answers 303 to <prefix>/login over a valid
# certificate, so nothing of the page shows without a session, and the login form is there; on
# Hermes Agent, once its Webapp was served on the server, the closed login instead (no form: the page
# opens with a link from rc hermes page).
page_gate_closed() {
  local head login
  head="$(curl_t -sS -o /dev/null -D - --max-time 15 "https://$1$PAGE_PREFIX/" 2>/dev/null)" || return 1
  [[ "$head" =~ ^HTTP/[0-9.]+\ 303 ]] || return 1
  grep -qi "^location: $PAGE_PREFIX/login"$'\r'"\?$" <<<"$head" || return 1
  login="$(curl_t -fsS --max-time 15 "https://$1$PAGE_PREFIX/login" 2>/dev/null)" || return 1
  if [ "$APP" = hermes ] && [[ "$login" == *'id="root-login-closed"'* ]]; then
    [[ "$login" != *"<form"* ]]
    return
  fi
  [[ "$login" == *'name="password"'* ]]
}

# page_health_ok <name>: the page's /healthz answers ok, without a login.
page_health_ok() {
  [ "$(curl_t -fsS --max-time 15 "https://$1$PAGE_PREFIX/healthz" 2>/dev/null)" = ok ]
}

# page_login <password file>: a fresh login through the form, as a browser does it: GET the form
# (its CSRF cookie into PAGE_JAR), POST it with the page's own Origin. The password is url-encoded by
# curl from the file, never an argument. The answer is in BODY; prints the HTTP status (303 logged
# in, 401 wrong, 429 locked or busy). PAGE_CURL_IP=-4 makes both requests over IPv4.
page_login() {
  local code csrf
  local -a ip=()
  [ -z "${PAGE_CURL_IP:-}" ] || ip=("$PAGE_CURL_IP")
  rm -f "$PAGE_JAR"
  : >"$BODY"
  curl_t -sS "${ip[@]}" -o "$(winpath "$BODY")" -c "$(winpath "$PAGE_JAR")" --max-time 30 "https://$HOST$PAGE_PREFIX/login" \
    >/dev/null 2>&1 || true
  csrf="$(sed -n 's/.*name="csrf" value="\([A-Za-z0-9_-]*\)".*/\1/p' "$BODY" | head -n 1)"
  : >"$BODY"
  code="$(curl_t -sS "${ip[@]}" -o "$(winpath "$BODY")" -b "$(winpath "$PAGE_JAR")" -c "$(winpath "$PAGE_JAR")" \
    -w '%{http_code}' --max-time 60 -H "Origin: https://$HOST" --data-urlencode "csrf=$csrf" \
    --data-urlencode "password@$(winpath "$1")" "https://$HOST$PAGE_PREFIX/login" 2>/dev/null)" || code=000
  printf '%s' "${code:-000}"
}

# page_logged_in: a login with the root password worked.
page_logged_in() { [ "$(page_login "$ROOT_PW_FILE")" = 303 ]; }

# page_auth_saw <ipv4> <epoch>: the password check's journal, since that time, has a wrong password
# from that address.
page_auth_saw() {
  local n
  n="$(vcmd "journalctl -u vps-apps-auth --since @$2 --no-pager -o cat | grep -cxF '$1 failed'" 2>/dev/null | tr -d '
')"
  [ "${n:-0}" -ge 1 ] 2>/dev/null
}

# page_get <path>: GET https://<host><path> with the session, the page in BODY; prints the status.
page_get() {
  local code
  : >"$BODY"
  code="$(curl_t -sS -o "$(winpath "$BODY")" -b "$(winpath "$PAGE_JAR")" -w '%{http_code}' --max-time 30 \
    "https://$HOST$1" 2>/dev/null)" || code=000
  printf '%s' "${code:-000}"
}

# page_post <path> <csrf> <origin> [curl args...]: a form POSTed with the session; the answer in
# BODY; prints the status.
page_post() {
  local code path="$1" csrf="$2" origin="$3"
  shift 3
  : >"$BODY"
  code="$(curl_t -sS -o "$(winpath "$BODY")" -b "$(winpath "$PAGE_JAR")" -w '%{http_code}' --max-time 30 \
    -H "Origin: $origin" --data-urlencode "csrf=$csrf" "$@" "https://$HOST$path" 2>/dev/null)" || code=000
  printf '%s' "${code:-000}"
}

# page_csrf: the session's CSRF value from the page in BODY.
page_csrf() {
  sed -n 's/.*name="csrf" value="\([A-Za-z0-9_-]*\)".*/\1/p' "$BODY" | head -n 1
}

# check_page_login: the part of checks 19, 20 and 22 that is the server page's login. Without a
# session the page shows nothing but its login form; a wrong password is refused and the root
# password logs in; five wrong passwords lock this address, so that even the root password is
# refused, until the documented way out (systemctl restart vps-apps-auth over SSH) lifts the lock;
# then on the server: the password check's socket, user, rights and hardening, the page's mount of
# it read-only, no password in its journal or the page's log, and the page's port closed from
# outside. The wrong password goes over IPv4, and the password check's journal must name this
# machine's public IPv4 address for it (as the server sees the SSH connection): the page counts the
# visitor's own address, never the proxy's. It starts with a restart of vps-apps-auth, so a run cut
# off while this address was locked does not fail the next run at its first login; the lock it sets
# on purpose is lifted the same way before it ends. Logged in at the end, so PAGE_JAR holds a session.
check_page_login() {
  local code r leak me since
  if [ -z "$ROOT_PW_FILE" ]; then
    fail "the page's login takes the server's root password: pass it with --root-password-file"
    return 1
  fi
  vcmd 'systemctl restart vps-apps-auth.service' >/dev/null 2>&1 || { fail "systemctl restart vps-apps-auth failed"; return 1; }
  say "$APP: the page shows nothing without a session, only its login form"
  page_gate_closed "$HOST" || { fail "https://$HOST$PAGE_PREFIX/ does not send a visitor without a session to the login"; return 1; }
  me="$(vcmd 'printf "%s" "${SSH_CLIENT%% *}"' 2>/dev/null | tr -d '\r\n')" || me=""
  [[ "$me" =~ ^[0-9]+(\.[0-9]+){3}$ ]] ||
    { fail "the server does not see this machine's SSH connection from an IPv4 address ('$me'), so the address check cannot run"; return 1; }
  since="$(vcmd 'date +%s' 2>/dev/null | tr -d '\r\n')" || since=""
  [[ "$since" =~ ^[0-9]+$ ]] || { fail "the server's clock could not be read over SSH"; return 1; }
  printf 'wrong-%s' "$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')" >"$PAGE_BAD_PW"
  code="$(PAGE_CURL_IP=-4 page_login "$PAGE_BAD_PW")"
  [ "$code" = 401 ] || { fail "a wrong password answered HTTP $code, expected 401"; return 1; }
  say "$APP: the password check counts this machine's own address, $me"
  retry 20 2 page_auth_saw "$me" "$since" ||
    { fail "a wrong password from $me is not in journalctl -u vps-apps-auth as '$me failed': the password check does not see the visitor's real address ($(vcmd "journalctl -u vps-apps-auth --since @$since --no-pager -o cat | tail -n 1" 2>/dev/null | tr -d '\r'))"; return 1; }
  say "$APP: the server's root password logs in"
  code="$(page_login "$ROOT_PW_FILE")"
  [ "$code" = 303 ] || { fail "the root password answered HTTP $code, expected 303: $(head -c 300 "$BODY")"; return 1; }
  grep -q '__Host-vps_session' "$PAGE_JAR" || { fail "the login set no session cookie"; return 1; }
  say "$APP: five wrong passwords lock this address, the right one included, until vps-apps-auth restarts"
  for _ in 1 2 3 4 5; do
    code="$(page_login "$PAGE_BAD_PW")"
  done
  [ "$code" = 429 ] || { fail "the fifth wrong password answered HTTP $code, expected 429"; return 1; }
  code="$(page_login "$ROOT_PW_FILE")"
  [ "$code" = 429 ] || { fail "the root password from a locked address answered HTTP $code, expected 429"; return 1; }
  vcmd 'systemctl restart vps-apps-auth.service' >/dev/null 2>&1 || { fail "systemctl restart vps-apps-auth failed"; return 1; }
  retry 30 2 page_logged_in || { fail "the root password does not log in again after systemctl restart vps-apps-auth"; return 1; }
  say "$APP: the password check on the server: socket, user, rights, hardening"
  r="$(vscript "$APP" <<'EOF'
app="$1"
systemctl is-enabled --quiet vps-apps-auth.socket || { echo "vps-apps-auth.socket is not enabled"; exit 1; }
systemctl is-active --quiet vps-apps-auth.socket || { echo "vps-apps-auth.socket is not active"; exit 1; }
[ "$(stat -c '%U:%G %a' /run/vps-apps-auth)" = "root:vps-apps-page 750" ] || { echo "socket directory owner or mode"; exit 1; }
[ "$(stat -c '%U:%G %a %F' /run/vps-apps-auth/auth.sock)" = "vps-apps-auth:vps-apps-page 660 socket" ] || { echo "socket owner or mode"; exit 1; }
pid="$(systemctl show -p MainPID --value vps-apps-auth.service)"
[ "${pid:-0}" -gt 0 ] || { echo "vps-apps-auth.service is not running"; exit 1; }
[ "$(stat -c %U "/proc/$pid")" = vps-apps-auth ] || { echo "the password check does not run as vps-apps-auth"; exit 1; }
grep -qx 'CapEff:	0000000000000000' "/proc/$pid/status" || { echo "the password check has capabilities"; exit 1; }
grep -qx 'NoNewPrivs:	1' "/proc/$pid/status" || { echo "the password check may gain privileges"; exit 1; }
[ "$(nsenter -t "$pid" -n cat /proc/net/dev | grep -vc '^ *lo:\|Inter-\|face')" = 0 ] || { echo "the password check has a network device"; exit 1; }
id -nG vps-apps-auth | tr ' ' '\n' | grep -qx shadow && { echo "vps-apps-auth is in the shadow group for good"; exit 1; }
setpriv --reuid=vps-apps-page --regid=vps-apps-page --init-groups cat /etc/shadow >/dev/null 2>&1 && { echo "the page user reads /etc/shadow"; exit 1; }
if [ -e /etc/vps-apps-auth/install.hash ]; then
  setpriv --reuid=vps-apps-page --regid=vps-apps-page --init-groups cat /etc/vps-apps-auth/install.hash >/dev/null 2>&1 &&
    { echo "the page user reads the install password's hash"; exit 1; }
fi
c="$(docker ps -q --filter "label=com.docker.compose.project=vps-apps-$app" --filter label=com.docker.compose.service=page | head -n 1)"
[ -n "$c" ] || { echo "no page container"; exit 1; }
[ "$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/auth"}}{{.Source}} {{.RW}}{{end}}{{end}}' "$c")" = "/run/vps-apps-auth false" ] ||
  { echo "the page does not mount the socket directory read-only"; exit 1; }
[ -z "$(docker port "$c")" ] || { echo "the page publishes a port"; exit 1; }
echo ok
EOF
  )" || { fail "on the server: $r"; return 1; }
  # The root password goes to the server on ssh stdin, as grep's pattern file: on no command line.
  leak="$(leak_scan "$ROOT_PW_FILE" "journalctl -u vps-apps-auth --no-pager || unread 'journalctl -u vps-apps-auth'
logs_of vps-apps-$APP page")"
  [ "$leak" != leak ] || { fail "the password check's journal or the page's log holds the root password"; return 1; }
  [ "$leak" = clean ] || { fail "the leak check could not read the password check's journal or the page's log: $leak"; return 1; }
  if tcp_open "$IP" 8080; then
    fail "the page's port 8080 answers from outside"
    return 1
  fi
  [ "$PROBE_BROKEN" = no ] || { fail "the probe host gave no answer over ssh, so 8080 was not really tested"; return 1; }
  page_logged_in || { fail "the root password does not log in"; return 1; }
}

# runner_get: GET https://<host>/ with the session, the page in BODY; prints the HTTP status.
runner_get() { page_get /; }

# runner_post <csrf> <origin> <address> <token file>: the registration form, POSTed with the session.
# The token is url-encoded by curl from <token file>, never an argument. The answer is in BODY;
# prints the HTTP status.
runner_post() {
  page_post / "$1" "$2" --data-urlencode "url=$3" --data-urlencode "token@$(winpath "$4")"
}

# runner_state_settled: the page, as the customer sees it, shows the registration finished, either
# registered or failed (the page is then in BODY).
runner_state_settled() {
  [ "$(runner_get)" = 200 ] && grep -qE 'class="state-(registered|failed)"' "$BODY"
}

# tcp_open <host> <port>: 0 when a TCP connection is made within 5 seconds. With --probe-host the
# attempt is made from that server over ssh; an ssh failure there is not a "closed" answer, it sets
# PROBE_BROKEN so that a negative probe cannot pass for the wrong reason.
PROBE_BROKEN=no
tcp_open() {
  local out
  if [ -n "$PROBE" ]; then
    out="$(timeout 40 "$SSH_BIN" "${SSH_OPTS[@]}" "root@$PROBE" \
      "if timeout 5 bash -c 'exec 3<>\"/dev/tcp/$1/$2\"' 2>/dev/null; then echo OPEN; else echo CLOSED; fi" </dev/null 2>/dev/null | tr -d '\r\n')" || out=""
    case "$out" in
      OPEN) return 0 ;;
      CLOSED) return 1 ;;
      *) PROBE_BROKEN=yes; return 1 ;;
    esac
  fi
  timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$1" "$2" 2>/dev/null
}

# retry <seconds> <interval> <command...>: 0 as soon as the command succeeds.
retry() {
  local deadline=$((SECONDS + $1)) interval="$2"
  shift 2
  until "$@"; do
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep "$interval"
  done
}

# ---------------------------------------------------------------------------------------------
# The recipe: rendered, filled in like Virtualizor, run as root the way its rc.local hook does.
# ---------------------------------------------------------------------------------------------

# deploy_recipe: sets REASON and returns 1 on failure. Never prints the password.
deploy_recipe() {
  local args=(--app "$APP" --version "$VERSION") content out rc=0 local_sum remote_sum
  [ -z "$MODE" ] || args+=(--mode "$MODE")
  content="$(
    "$ROOT/bin/render-recipe" "${args[@]}"
    printf x
  )" || { fail "bin/render-recipe failed"; return 1; }
  content="${content%x}"
  content="${content//'{{vps_hostname}}'/$HOST}"
  content="${content//'{{ips}}'/$IP}"
  content="${content//'{{username}}'/$OWNER_EMAIL}"
  content="${content//'{{root_pass}}'/$PW}"
  printf '%s' "$content" >"$TMP/recipe.sh"
  content=""
  say "running the recipe on $IP as root (app=$APP mode=${MODE:-default} host=$HOST)"
  out="$(timeout 1800 "$SSH_BIN" "${SSH_OPTS[@]}" "root@$IP" \
    'umask 077; f="$(mktemp)"; cat >"$f"; r=0; sh "$f" || r=$?; rm -f "$f"; exit "$r"' \
    <"$TMP/recipe.sh" 2>&1)" || rc=$?
  rm -f "$TMP/recipe.sh"
  if [[ "$out" == *"$PW"* ]]; then
    fail "the recipe output contains the password"
    return 1
  fi
  if [ "$rc" -ne 0 ]; then
    fail "the recipe exited $rc: $(printf '%s' "$out" | tail -n 5 | tr '\n' ' ')"
    return 1
  fi
  vcmd 'systemctl is-enabled vps-apps-install.timer >/dev/null && systemctl is-active vps-apps-install.timer >/dev/null' >/dev/null 2>&1 ||
    { fail "vps-apps-install.timer is not enabled and active after the recipe"; return 1; }
  # The password reached the VPS byte for byte (the file is destroyed only at ready, minutes later).
  local_sum="$(printf '%s' "$PW" | sha256sum | cut -d' ' -f1)"
  remote_sum="$(vcmd 'test -f /etc/vps-apps/password && sha256sum /etc/vps-apps/password | cut -d" " -f1 || true' 2>/dev/null | tr -d '\r\n')"
  [ -n "$remote_sum" ] || { fail "/etc/vps-apps/password does not exist right after the recipe"; return 1; }
  if [ "$remote_sum" != "$local_sum" ]; then
    fail "/etc/vps-apps/password is not the password byte for byte"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------------------------
# Waiting for ready
# ---------------------------------------------------------------------------------------------

dump_install_log() {
  say "--- install log tail ---"
  vcmd 'tail -n 40 /var/log/vps-apps-install.log 2>/dev/null; journalctl -u vps-apps-install.service -n 20 --no-pager 2>/dev/null' >&2 2>/dev/null || true
}

# wait_ready: polls the public status until ready. Sets SAW_INSTALLING. A failed:<step> that
# stays for five minutes (the timer retries every minute) is final.
SAW_INSTALLING=no
FAILED_SEEN=""
FACTS=""
# capture_facts: the Docker Hub pull count and rate limit headers, taken the moment the install is
# ready, before any check restarts the daemon or reboots (the event buffer is not durable).
capture_facts() {
  FACTS="$(vscript <<'EOF' 2>/dev/null | tr -d '\r'
pulls="$(docker events --since 24h --until "$(date +%s)" --filter type=image --filter event=pull --format x 2>/dev/null | wc -l)"
tok="$(curl -fsS --max-time 20 'https://auth.docker.io/token?service=registry.docker.io&scope=repository:ratelimitpreview/test:pull' 2>/dev/null | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')"
hdr=""
if [ -n "$tok" ]; then
  hdr="$(curl -fsSI --max-time 20 -H "Authorization: Bearer $tok" https://registry-1.docker.io/v2/ratelimitpreview/test/manifests/latest 2>/dev/null | tr -d '\r' | grep -i '^\(ratelimit-limit\|ratelimit-remaining\|docker-ratelimit-source\):' | tr '\n' ' ')"
fi
echo "pulls=$pulls hub: ${hdr:-no rate limit headers}"
EOF
  )" || FACTS=""
}

wait_ready() {
  local deadline=$((SECONDS + 3000)) last="" now failed_since=0
  while :; do
    now="$(status_now)"
    if [ "$now" != "$last" ]; then
      say "status: ${now:-no answer}"
      last="$now"
    fi
    case "$now" in
      installing) SAW_INSTALLING=yes; failed_since=0 ;;
      ready)
        READY=yes
        if [ "$SAW_INSTALLING" = yes ]; then capture_facts; else FACTS="unreliable: ready was not observed being installed in this run"; fi
        return 0
        ;;
      failed:*)
        [[ " $FAILED_SEEN " == *" $now "* ]] || FAILED_SEEN="$FAILED_SEEN $now"
        [ "$failed_since" -ne 0 ] || failed_since=$SECONDS
        if [ $((SECONDS - failed_since)) -ge 300 ]; then
          READY=no
          fail "status stayed $now for five minutes"
          dump_install_log
          return 1
        fi
        ;;
    esac
    if [ "$SECONDS" -ge "$deadline" ]; then
      READY=no
      fail "status never reached ready (last: ${now:-no answer})"
      dump_install_log
      return 1
    fi
    sleep 3
  done
}

ensure_ready() {
  case "$READY" in
    yes) return 0 ;;
    no) fail "the install did not become ready"; return 1 ;;
  esac
  wait_ready
}

# ---------------------------------------------------------------------------------------------
# Checks. A check returns 0 for PASS, or calls fail "<reason>" and returns 1.
# ---------------------------------------------------------------------------------------------

check_1_install() {
  local r
  r="$(vcmd '. /etc/os-release; echo "$ID $VERSION_ID"' 2>&1)" || { fail "cannot ssh to root@$IP: $r"; return 1; }
  [ "$r" = "ubuntu 24.04" ] || { fail "the VPS runs '$r', not ubuntu 24.04"; return 1; }
  vcmd 'test ! -e /etc/vps-apps' >/dev/null 2>&1 || { fail "/etc/vps-apps already exists: this is not a fresh VPS, reinstall the OS first"; return 1; }
  deploy_recipe
}

check_2_status() {
  SAW_INSTALLING=no
  wait_ready || return 1
  [ "$SAW_INSTALLING" = yes ] || { fail "the status never read installing before ready"; return 1; }
  [ "$(curl -s --max-time 5 "http://$IP/.well-known/app-status" 2>/dev/null | tr -d '\r\n' || true)" = ready ] ||
    { fail "/.well-known/app-status does not read ready"; return 1; }
  NOTE="attempts=$(vcmd 'cat /var/lib/vps-apps/attempts 2>/dev/null || echo unknown' | tr -d '\r\n') failed-seen=${FAILED_SEEN:-none}"
}

check_3_https() {
  local body="$TMP/https.body" vr
  say "waiting for a valid certificate on https://$HOST/"
  ensure_ready || return 1
  if is_runner_app || [ "$APP" = postgresql ] || [ "$APP" = mariadb ] || [ "$APP" = valkey ]; then
    # The page answers nothing but its login without a session: the gate closed is the reply to wait for.
    retry 300 5 page_gate_closed "$HOST" ||
      { fail "https://$HOST/ never sent a visitor to the page login over a valid certificate"; return 1; }
  else
    retry 300 5 curl_t -fsS --max-time 15 -o "$body" "https://$HOST/" 2>/dev/null ||
      { fail "curl -fsS https://$HOST/ never passed (certificate or reply)"; return 1; }
  fi
  vr="$(curl_t -sS --max-time 15 -o /dev/null -w '%{ssl_verify_result}' "https://$HOST/" 2>/dev/null || true)"
  [ "$vr" = 0 ] || { fail "certificate verify result is '$vr'"; return 1; }
  if [ "$APP" = docker ] && ! grep -q 'Your Docker server is ready' "$body"; then
    fail "the Docker landing page text is missing"
    return 1
  fi
  if [ -n "$(app_health_path)" ] && ! retry 120 5 app_health_ok "$HOST"; then
    fail "https://$HOST$(app_health_path) does not answer as a running $APP"
    return 1
  fi
}

# --- n8n helpers -------------------------------------------------------------------------------

# n8n_req <method> <path> [json file]: the request body comes from the file when given. Sets CODE, so
# it must never run as a stage of a pipeline (a pipeline stage is a subshell and CODE would be lost).
# The response is in $BODY. APIKEY_HDR is sent when it exists.
CODE=""
n8n_req() {
  local method="$1" path="$2" hdr=()
  [ ! -f "$APIKEY_HDR" ] || hdr=(-H "@$(winpath "$APIKEY_HDR")")
  : >"$BODY"
  if [ $# -ge 3 ]; then
    CODE="$(curl_t -sS --max-time 60 -o "$(winpath "$BODY")" -w '%{http_code}' -X "$method" \
      -H 'Content-Type: application/json' -H 'browser-id: e2e-smoke' "${hdr[@]}" \
      -b "$(winpath "$JAR")" -c "$(winpath "$JAR")" --data-binary "@$(winpath "$3")" "https://$HOST$path" 2>/dev/null)" || CODE=000
  else
    CODE="$(curl_t -sS --max-time 60 -o "$(winpath "$BODY")" -w '%{http_code}' -X "$method" \
      -H 'browser-id: e2e-smoke' "${hdr[@]}" \
      -b "$(winpath "$JAR")" -c "$(winpath "$JAR")" "https://$HOST$path" </dev/null 2>/dev/null)" || CODE=000
  fi
}

# n8n_login <password file> <window seconds>: 0 on 200; 1 at once on 401/400; retries other codes
# (the proxy or n8n may still be starting) until the window ends.
n8n_login() {
  local deadline=$((SECONDS + $2))
  while :; do
    jq -n --arg e "$OWNER_EMAIL" --rawfile p "$(winpath "$1")" '{emailOrLdapLoginId: $e, password: $p}' >"$TMP/login.json"
    n8n_req POST /rest/login "$TMP/login.json"
    rm -f "$TMP/login.json"
    case "$CODE" in
      200) return 0 ;;
      400 | 401) return 1 ;;
    esac
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 5
  done
}

n8n_webhook_ok() {
  local out
  out="$(curl_t -sS --max-time 30 "https://$HOST/webhook/$1" 2>/dev/null)" || return 1
  jq -e 'if type == "array" then .[0].smoke == "ok" else .smoke == "ok" end' <<<"$out" >/dev/null 2>&1
}

n8n_api_executions() {
  n8n_req GET "/api/v1/executions?workflowId=$1&limit=5"
  [ "$CODE" = 200 ] && jq -e '(.data | length) >= 1' "$BODY" >/dev/null 2>&1
}

reboot_vps() {
  local before after deadline
  before="$(vcmd 'cat /proc/sys/kernel/random/boot_id' | tr -d '\r\n')"
  [ -n "$before" ] || { REASON="cannot read the boot id before the reboot"; return 1; }
  say "rebooting the VPS"
  vcmd 'systemctl reboot' >/dev/null 2>&1 || true
  deadline=$((SECONDS + 600))
  while :; do
    sleep 10
    after="$(vcmd_t 20 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null | tr -d '\r\n' || true)"
    if [ -n "$after" ] && [ "$after" != "$before" ]; then
      return 0
    fi
    [ "$SECONDS" -lt "$deadline" ] || return 1
  done
}

check_4_n8n() {
  local wf_id wf_path key n_all n_utc newpw="$TMP/newpw" oldpw="$TMP/oldpw" wfjson="$TMP/wf.json"
  [ "$APP" = n8n ] || { fail "needs --app n8n"; return 1; }
  ensure_ready || return 1
  : >"$JAR"
  rm -f "$APIKEY_HDR"
  printf '%s' "$PW" >"$oldpw"

  say "n8n: login with the install password"
  n8n_login "$oldpw" 120 || { fail "POST /rest/login with the install password answered HTTP $CODE"; return 1; }

  if [ "$MODE" = pro ]; then
    r="$(vscript <<'EOF'
w=0; v=0
for c in $(docker ps -q); do
  s="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$c")"
  case "$s" in n8n-worker) w=$((w+1)) ;; valkey) v=$((v+1)) ;; esac
done
echo "workers=$w valkey=$v"
EOF
    )" || { fail "cannot inspect the containers"; return 1; }
    [ "$r" = "workers=2 valkey=1" ] || { fail "pro mode expects 2 workers and 1 valkey, found: $r"; return 1; }

    say "n8n: Valkey refuses a client without its password, and the password is on no command line"
    r="$(vscript <<'EOF'
c="$(docker ps -q --filter label=com.docker.compose.service=valkey | head -n1)"
[ -n "$c" ] || { echo "no valkey container"; exit 0; }
anon="$(docker exec "$c" valkey-cli ping 2>&1)"
case "$anon" in *NOAUTH*) anon=NOAUTH ;; esac
auth="$(docker exec "$c" sh -c 'REDISCLI_AUTH="$VALKEY_PASSWORD" valkey-cli ping' 2>&1)"
t="$(mktemp -d)"
sed -n 's/^VALKEY_PASSWORD=//p' /opt/vps-apps-data/n8n/.env >"$t/pw"
ps -eo args >"$t/ps"
seen="$(grep -cF -f "$t/pw" "$t/ps")"
[ -s "$t/pw" ] || seen=no-password
rm -rf "$t"
echo "anon=$anon auth=$auth seen=$seen"
EOF
    )" || { fail "cannot check Valkey"; return 1; }
    [ "$r" = "anon=NOAUTH auth=PONG seen=0" ] || { fail "Valkey: expected anon=NOAUTH auth=PONG seen=0, found: $r"; return 1; }

    say "n8n: each worker is healthy and has an n8n folder of its own, not n8n's volume"
    r="$(vscript_t 300 <<'EOF'
ok=0
for i in $(seq 40); do
  ok=0
  for c in $(docker ps -q --filter label=com.docker.compose.service=n8n-worker); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' "$c")" = healthy ] && ok=$((ok+1))
  done
  [ "$ok" -lt 2 ] || break
  sleep 5
done
m="$(for c in $(docker ps -q --filter label=com.docker.compose.service=n8n-worker); do
  docker inspect -f '{{range .Mounts}}{{if eq .Destination "/home/node"}}{{.Name}}{{println}}{{end}}{{end}}' "$c"
done | sort -u | grep -c .)"
shared="$(for c in $(docker ps -q --filter label=com.docker.compose.service=n8n-worker); do
  docker inspect -f '{{range .Mounts}}{{println .Name}}{{end}}' "$c"
done | grep -cx 'vps-apps-n8n_n8n_data')"
echo "healthy=$ok folders=$m shared=$shared"
EOF
    )" || { fail "cannot inspect the workers"; return 1; }
    [ "$r" = "healthy=2 folders=2 shared=0" ] || { fail "workers: expected healthy=2 folders=2 shared=0, found: $r"; return 1; }
  fi

  say "n8n: the first login shows no personalization survey"
  n8n_req GET /rest/settings
  [ "$CODE" = 200 ] || { fail "GET /rest/settings answered HTTP $CODE"; return 1; }
  [ "$(jq -r '(.data // .) | .personalizationSurveyEnabled' "$BODY" 2>/dev/null)" = false ] ||
    { fail "/rest/settings does not say personalizationSurveyEnabled false"; return 1; }

  say "n8n: n8n and its workers run on UTC"
  r="$(vscript <<'EOF'
n=0; utc=0
for c in $(docker ps -q); do
  s="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$c")"
  case "$s" in
    n8n | n8n-worker)
      n=$((n+1))
      k="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$c" | grep -cxE 'GENERIC_TIMEZONE=UTC|TZ=UTC')"
      [ "$k" != 2 ] || utc=$((utc+1))
      ;;
  esac
done
echo "$n $utc"
EOF
  )" || { fail "cannot inspect the containers"; return 1; }
  read -r n_all n_utc <<<"$r"
  if ! [[ "${n_all:-}" =~ ^[0-9]+$ ]] || [ "$n_all" -lt 1 ] || [ "$n_all" != "${n_utc:-}" ]; then
    fail "expected every n8n container on GENERIC_TIMEZONE=UTC and TZ=UTC, found $r (containers, on UTC)"
    return 1
  fi

  say "n8n: create an API key and a webhook workflow"
  printf '{"label":"e2e-smoke","scopes":["workflow:create","workflow:read","workflow:delete","workflow:list","workflow:activate","execution:list","execution:read"],"expiresAt":null}' >"$TMP/req.json"
  n8n_req POST /rest/api-keys "$TMP/req.json"
  rm -f "$TMP/req.json"
  [ "$CODE" = 200 ] || { fail "POST /rest/api-keys answered HTTP $CODE: $(head -c 200 "$BODY")"; return 1; }
  key="$(jq -r '.data.rawApiKey // empty' "$BODY")"
  [ -n "$key" ] || { fail "no rawApiKey in the API key response"; return 1; }
  printf 'X-N8N-API-KEY: %s\n' "$key" >"$APIKEY_HDR"
  key=""

  wf_path="e2e-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
  jq -n --arg path "$wf_path" '{
    name: "e2e smoke",
    nodes: [
      {id: "11111111-1111-4111-8111-111111111111", name: "Webhook", type: "n8n-nodes-base.webhook", typeVersion: 2, position: [0, 0],
       webhookId: "22222222-2222-4222-8222-222222222222",
       parameters: {path: $path, httpMethod: "GET", responseMode: "lastNode"}},
      {id: "33333333-3333-4333-8333-333333333333", name: "Mark", type: "n8n-nodes-base.set", typeVersion: 3.4, position: [220, 0],
       parameters: {assignments: {assignments: [{id: "44444444-4444-4444-8444-444444444444", name: "smoke", value: "ok", type: "string"}]}, options: {}}}
    ],
    connections: {Webhook: {main: [[{node: "Mark", type: "main", index: 0}]]}},
    settings: {}
  }' >"$wfjson"
  n8n_req POST /api/v1/workflows "$wfjson"
  rm -f "$wfjson"
  [ "$CODE" = 200 ] || { fail "POST /api/v1/workflows answered HTTP $CODE: $(head -c 300 "$BODY")"; return 1; }
  wf_id="$(jq -r '.id // empty' "$BODY")"
  [ -n "$wf_id" ] || { fail "no workflow id in the create response"; return 1; }
  printf '{}' >"$TMP/req.json"
  n8n_req POST "/api/v1/workflows/$wf_id/activate" "$TMP/req.json"
  rm -f "$TMP/req.json"
  [ "$CODE" = 200 ] || { fail "activating the workflow answered HTTP $CODE: $(head -c 300 "$BODY")"; return 1; }

  say "n8n: run the workflow through its production webhook"
  retry 60 3 n8n_webhook_ok "$wf_path" || { fail "the webhook did not return the Set node output"; return 1; }
  retry 60 3 n8n_api_executions "$wf_id" || { fail "no execution of the workflow was recorded (HTTP $CODE)"; return 1; }

  say "n8n: change the owner password"
  newpw_value="Nw9$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
  printf '%s' "$newpw_value" >"$newpw"
  newpw_value=""
  jq -n --rawfile c "$(winpath "$oldpw")" --rawfile n "$(winpath "$newpw")" '{currentPassword: $c, newPassword: $n}' >"$TMP/req.json"
  n8n_req PATCH /rest/me/password "$TMP/req.json"
  rm -f "$TMP/req.json"
  [ "$CODE" = 200 ] || { fail "PATCH /rest/me/password answered HTTP $CODE: $(head -c 200 "$BODY")"; return 1; }
  : >"$JAR"
  if n8n_login "$oldpw" 20; then fail "the old password still works after the change"; return 1; fi
  case "$CODE" in
    401 | 403) ;;
    *) fail "the old password was not explicitly rejected (HTTP $CODE, expected 401 or 403)"; return 1 ;;
  esac
  n8n_login "$newpw" 30 || { fail "the new password does not log in (HTTP $CODE)"; return 1; }

  reboot_vps || { fail "the VPS did not come back after the reboot"; return 1; }
  say "n8n: login with the new password after the reboot"
  : >"$JAR"
  n8n_login "$newpw" 420 || { fail "the new password does not work after reboot (HTTP $CODE)"; return 1; }
  retry 120 5 n8n_webhook_ok "$wf_path" || { fail "the webhook does not answer after the reboot"; return 1; }

  say "n8n: rc update"
  vcmd_t 1500 'rc update' >&2 2>&1 || { fail "rc update failed"; return 1; }
  : >"$JAR"
  n8n_login "$newpw" 420 || { fail "the new password does not work after rc update (HTTP $CODE)"; return 1; }
  retry 120 5 n8n_webhook_ok "$wf_path" || { fail "the webhook does not answer after rc update"; return 1; }

  n8n_req DELETE "/api/v1/workflows/$wf_id" || true
  rm -f "$oldpw" "$newpw" "$APIKEY_HDR"
  return 0
}

# --- docker -----------------------------------------------------------------------------------

TARGETS=()
HAVE_V6=no
V6_ADDR=""
# detect_targets: the targets the reachability probes use. With --probe-host IPv6 is required, from a
# second server that must itself have IPv6; without it IPv6 is tested only when this PC has it.
detect_targets() {
  local pv6=""
  TARGETS=("$IP")
  HAVE_V6=no
  V6_ADDR="$(vscript <<'EOF' | tr -d '\r\n'
ip -6 -o addr show scope global 2>/dev/null | awk '!/deprecated|temporary/ { sub("/.*", "", $4); print $4; exit }'
EOF
  )" || V6_ADDR=""
  if [ -n "$PROBE" ]; then
    [ -n "$V6_ADDR" ] || { REASON="--probe-host needs IPv6: the target VPS has no global IPv6 address"; return 1; }
    pv6="$(timeout 120 "$SSH_BIN" "${SSH_OPTS[@]}" "root@$PROBE" \
      "ip -6 -o addr show scope global 2>/dev/null | awk '!/deprecated|temporary/ { sub(\"/.*\", \"\", \$4); print \$4; exit }'" </dev/null 2>/dev/null | tr -d '\r\n')" || pv6=""
    [ -n "$pv6" ] || { REASON="--probe-host needs IPv6 and $PROBE has no global IPv6 address (or ssh to it failed)"; return 1; }
    HAVE_V6=yes
    TARGETS+=("$V6_ADDR")
  elif [ -z "$V6_ADDR" ]; then
    NOTE="IPv6 NOT TESTED: the VPS has no global IPv6 address"
  elif ! tcp_open 2606:4700:4700::1111 443; then
    NOTE="IPv6 NOT TESTED: this PC has no IPv6 connectivity (use --probe-host)"
  else
    HAVE_V6=yes
    TARGETS+=("$V6_ADDR")
  fi
}

# unreachable <port>: no target answers on the port (two tries each).
unreachable() {
  local t
  for t in "${TARGETS[@]}"; do
    for _ in 1 2; do
      if tcp_open "$t" "$1"; then
        REASON="port $1 answers on $t but should be closed"
        return 1
      fi
      if [ "$PROBE_BROKEN" = yes ]; then
        REASON="the probe host gave no answer over ssh, so port $1 on $t was not really tested"
        return 1
      fi
    done
  done
}
# reachable <port>: every target answers on the port (up to four tries each).
reachable() {
  local t ok
  for t in "${TARGETS[@]}"; do
    ok=no
    for _ in 1 2 3 4; do
      if tcp_open "$t" "$1"; then ok=yes; break; fi
      sleep 2
    done
    [ "$ok" = yes ] || { REASON="port $1 does not answer on $t but should be open"; return 1; }
  done
}

pg_wait() {
  vscript_t 200 <<'EOF' >/dev/null 2>&1
for i in $(seq 60); do
  docker exec smoke-pg pg_isready -U postgres -q && exit 0
  sleep 2
done
exit 1
EOF
}

restart_unit() {
  local unit="$1"
  say "systemctl restart $unit"
  vcmd_t 300 "systemctl restart $unit" >/dev/null 2>&1 || { REASON="systemctl restart $unit failed"; return 1; }
  retry 120 3 vcmd 'docker info >/dev/null 2>&1' || { REASON="docker is not answering after restarting $unit"; return 1; }
  pg_wait || { REASON="the postgres container is not ready after restarting $unit"; return 1; }
  sleep 5
}

c5_cleanup() { vcmd 'docker rm -f smoke-whoami smoke-pg >/dev/null 2>&1 || true' >/dev/null 2>&1 || true; }

# c5_body: the closed/open/closed sequence; REASON says what broke.
c5_body() {
  unreachable 5432 || return 1
  vcmd_t 120 'rc port open 5432' >/dev/null 2>&1 || { REASON="rc port open 5432 failed"; return 1; }
  reachable 5432 || return 1
  restart_unit docker || return 1
  reachable 5432 || return 1
  restart_unit vps-apps-nft || return 1
  reachable 5432 || return 1
  vcmd_t 120 'rc port close 5432' >/dev/null 2>&1 || { REASON="rc port close 5432 failed"; return 1; }
  unreachable 5432 || return 1
  restart_unit docker || return 1
  unreachable 5432 || return 1
  restart_unit vps-apps-nft || return 1
  unreachable 5432 || return 1
  vcmd 'iptables -S FORWARD | grep -q -- "-j DOCKER-USER"' >/dev/null 2>&1 || { REASON="iptables -S FORWARD has no jump to DOCKER-USER"; return 1; }
}

check_5_docker() {
  local body="$TMP/whoami.body" rc=0
  [ "$APP" = docker ] || { fail "needs --app docker"; return 1; }
  ensure_ready || return 1
  detect_targets || return 1
  # Positive control: the probe path reaches every target on port 22 (always open), so a later
  # "closed" answer means the firewall, not a broken path.
  reachable 22 || { REASON="control failed: $REASON"; return 1; }
  c5_cleanup

  say "docker: whoami behind the proxy"
  vscript_t 600 "$IPD" <<'EOF' >/dev/null 2>&1 || { fail "cannot start the whoami container"; return 1; }
set -e
docker run -d --name smoke-whoami --network web \
  --label "caddy=whoami.$1.sslip.io" \
  --label 'caddy.reverse_proxy={{upstreams 80}}' traefik/whoami
EOF
  retry 300 5 https_has "https://whoami.$HOST/" '^Hostname:' ||
    { c5_cleanup; fail "https://whoami.$HOST/ does not answer with the whoami reply"; return 1; }
  rm -f "$body"

  say "docker: the landing page's example restarts after a reboot, and rc status lists the container"
  https_has "https://$HOST/" 'restart: unless-stopped' ||
    { c5_cleanup; fail "the landing page's compose example has no restart: unless-stopped"; return 1; }
  vcmd 'rc status' 2>/dev/null | grep -qE '^ +smoke-whoami +traefik/whoami +Up' ||
    { c5_cleanup; fail "rc status does not list the smoke-whoami container as running"; return 1; }

  say "docker: postgres published on 5432"
  vscript_t 600 <<'EOF' >/dev/null 2>&1 || { fail "cannot start the postgres container"; return 1; }
set -e
docker run -d --name smoke-pg -e POSTGRES_PASSWORD=x -p 5432:5432 postgres:16-alpine
EOF
  pg_wait || { c5_cleanup; fail "postgres did not become ready"; return 1; }

  c5_body || rc=1
  if [ "$rc" -eq 0 ] && [ "$HAVE_V6" = yes ] && ! vcmd 'ip6tables -S FORWARD 2>/dev/null | grep -q -- "-j DOCKER-USER"' >/dev/null 2>&1; then
    NOTE="${NOTE:+$NOTE; }ip6tables FORWARD has no DOCKER-USER jump (IPv6 filtered by the host firewall only)"
  fi
  c5_cleanup
  [ "$rc" -eq 0 ] || return 1
  return 0
}

check_6_resume() {
  local out sum_before sum_after env_file killed_status
  env_file="/opt/vps-apps-data/$APP/.env"
  r="$(vcmd '. /etc/os-release; echo "$ID $VERSION_ID"' 2>&1)" || { fail "cannot ssh to root@$IP: $r"; return 1; }
  vcmd 'test ! -e /etc/vps-apps' >/dev/null 2>&1 || { fail "/etc/vps-apps already exists: this is not a fresh VPS, reinstall the OS first"; return 1; }
  deploy_recipe || return 1
  say "resume: waiting for app_up_setup, then killing the install"
  out="$(vscript_t 2500 "$env_file" <<'EOF'
marker=/var/lib/vps-apps/steps/app_up_setup.done
end=$((SECONDS + 2400))
until [ -f "$marker" ]; do
  [ "$SECONDS" -lt "$end" ] && sleep 0.2 || { echo "TIMEOUT||"; exit 1; }
done
systemctl kill --signal=SIGKILL vps-apps-install.service || true
sleep 1
st="$(cat /var/lib/vps-apps/public/.well-known/app-status 2>/dev/null || true)"
sum="$(sha256sum "$1" | cut -d' ' -f1)"
echo "KILLED|$sum|$st"
EOF
  )" || { fail "could not kill the install after app_up_setup: $out"; return 1; }
  out="$(printf '%s' "$out" | tr -d '\r\n')"
  case "$out" in KILLED\|*\|*) ;; *) fail "unexpected kill output: $out"; return 1 ;; esac
  IFS='|' read -r _ sum_before killed_status <<<"$out"
  [[ "$sum_before" =~ ^[0-9a-f]{64}$ ]] || { fail "no .env checksum before the kill: $out"; return 1; }
  [ "$killed_status" != ready ] || { fail "the install was already ready when it was killed"; return 1; }
  say "resume: killed (status '$killed_status'); the timer must resume it within a minute"
  SAW_INSTALLING=no
  wait_ready || return 1
  sum_after="$(vcmd "sha256sum $env_file | cut -d' ' -f1" | tr -d '\r\n')"
  [ "$sum_before" = "$sum_after" ] || { fail ".env checksum changed across the resume ($sum_before -> $sum_after)"; return 1; }
  vcmd 'grep -q "step app_up_setup: already done, skipping" /var/log/vps-apps-install.log' >/dev/null 2>&1 ||
    { fail "the install log does not show app_up_setup skipped on the resumed attempt"; return 1; }
  vcmd '[ "$(cat /var/lib/vps-apps/attempts)" -ge 2 ]' >/dev/null 2>&1 || { fail "the timer made fewer than two attempts"; return 1; }
}

check_7_domain() {
  local domain="app.$HOST" body="$TMP/domain.body" r out rc=0
  ensure_ready || return 1
  say "rc domain add $domain"
  if [ "$APP" = docker ]; then
    # Designed refusal: a Docker server takes no extra domain through rc; the landing page shows the
    # caddy labels to use on your own container instead.
    out="$(vcmd_t 900 "rc domain add $domain" 2>&1)" || rc=$?
    [ "$rc" -eq 1 ] || { fail "rc domain add exited $rc, expected the refusal (exit 1): $(printf '%s' "$out" | tail -n 2 | tr '\n' ' ')"; return 1; }
    grep -q 'caddy labels' <<<"$out" || { fail "rc domain add did not print the caddy labels message: $out"; return 1; }
    vcmd 'test ! -e /etc/vps-apps/domains' >/dev/null 2>&1 || { fail "/etc/vps-apps/domains was created although rc refused"; return 1; }
    retry 120 5 https_has "https://$HOST/" 'Your Docker server is ready' ||
      { fail "the primary name https://$HOST/ stopped serving the landing page"; return 1; }
    NOTE="refusal as designed"
    return 0
  fi
  if [ "$APP" = wordpress ]; then
    # Designed refusal: WordPress keeps one address, since its links are stored in its database.
    out="$(vcmd_t 900 "rc domain add $domain" 2>&1)" || rc=$?
    [ "$rc" -eq 1 ] || { fail "rc domain add exited $rc, expected the refusal (exit 1): $(printf '%s' "$out" | tail -n 2 | tr '\n' ' ')"; return 1; }
    grep -q 'serves one address' <<<"$out" || { fail "rc domain add did not say WordPress serves one address: $out"; return 1; }
    vcmd 'test ! -e /etc/vps-apps/domains' >/dev/null 2>&1 || { fail "/etc/vps-apps/domains was created although rc refused"; return 1; }
    retry 120 5 app_health_ok "$HOST" || { fail "the primary name https://$HOST/ stopped serving WordPress"; return 1; }
    NOTE="refusal as designed"
    return 0
  fi
  if [ "$APP" = coolify ]; then
    # Designed refusal: on a Coolify server domains are set in Coolify's dashboard, which owns the
    # proxy on 80 and 443.
    out="$(vcmd_t 900 "rc domain add $domain" 2>&1)" || rc=$?
    [ "$rc" -eq 1 ] || { fail "rc domain add exited $rc, expected the refusal (exit 1): $(printf '%s' "$out" | tail -n 2 | tr '\n' ' ')"; return 1; }
    grep -q "Coolify's dashboard" <<<"$out" || { fail "rc domain add did not send the customer to Coolify's dashboard: $out"; return 1; }
    vcmd 'test ! -e /etc/vps-apps/domains' >/dev/null 2>&1 || { fail "/etc/vps-apps/domains was created although rc refused"; return 1; }
    retry 120 5 app_health_ok "$HOST" || { fail "the primary name https://$HOST/ stopped serving Coolify"; return 1; }
    NOTE="refusal as designed"
    return 0
  fi
  if [ "$APP" = nodejs ] || [ "$APP" = python ]; then
    # No container carries the site: the base Caddyfile's block names the server's name and every
    # added domain (base/60-proxy.sh).
    vcmd_t 900 "rc domain add $domain" >&2 2>&1 || { fail "rc domain add $domain failed"; return 1; }
    vcmd "grep -qxF $domain /etc/vps-apps/domains" >/dev/null 2>&1 || { fail "$domain is not in /etc/vps-apps/domains"; return 1; }
    retry 300 5 app_health_ok "$domain" || { fail "https://$domain/ does not show the $APP app"; return 1; }
    vcmd "grep -qxF '$HOST, $domain {' /etc/vps-apps/caddy/Caddyfile" >/dev/null 2>&1 ||
      { fail "the proxy's site block does not name $HOST and $domain"; return 1; }
    retry 120 5 app_health_ok "$HOST" || { fail "the primary name https://$HOST/ stopped serving the app"; return 1; }
    return 0
  fi
  if [ "$APP" != n8n ]; then
    check_7_app_domain "$domain"
    return
  fi
  vcmd_t 900 "rc domain add $domain" >&2 2>&1 || { fail "rc domain add $domain failed"; return 1; }
  vcmd "grep -qxF $domain /etc/vps-apps/domains" >/dev/null 2>&1 || { fail "$domain is not in /etc/vps-apps/domains"; return 1; }
  {
    retry 300 5 https_has "https://$domain/healthz/readiness" '"status":"ok"' ||
      { fail "https://$domain/healthz/readiness does not answer"; return 1; }
    r="$(vscript "$HOST" "$domain" <<'EOF'
envf=/opt/vps-apps-data/n8n/.env
grep -qxF "WEBHOOK_URL=https://$2/" "$envf" || { echo "env WEBHOOK_URL"; exit 1; }
grep -qxF "N8N_EDITOR_BASE_URL=https://$2" "$envf" || { echo "env N8N_EDITOR_BASE_URL"; exit 1; }
grep -qxF "N8N_HOST=$2" "$envf" || { echo "env N8N_HOST"; exit 1; }
grep -qxF "VA_SITE_ADDRS=\"$1 $2\"" "$envf" || { echo "env VA_SITE_ADDRS"; exit 1; }
n=0
for c in $(docker ps -q); do
  s="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$c")"
  case "$s" in
    n8n | n8n-worker)
      n=$((n+1))
      e="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$c")"
      printf '%s\n' "$e" | grep -qxF "N8N_WEBHOOK_URL=https://$2/" || { echo "container $s N8N_WEBHOOK_URL"; exit 1; }
      ! printf '%s\n' "$e" | grep -q '^WEBHOOK_URL=' || { echo "container $s still gets WEBHOOK_URL"; exit 1; }
      printf '%s\n' "$e" | grep -qxF "N8N_EDITOR_BASE_URL=https://$2" || { echo "container $s N8N_EDITOR_BASE_URL"; exit 1; }
      printf '%s\n' "$e" | grep -qxF "N8N_HOST=$2" || { echo "container $s N8N_HOST"; exit 1; }
      ;;
  esac
done
[ "$n" -ge 1 ] || { echo "no n8n container"; exit 1; }
echo ok
EOF
    )" || { fail "the n8n URL variables do not follow: $r"; return 1; }
  }
  [ "$(http_code "https://$HOST/")" = 200 ] || { fail "the primary name https://$HOST/ stopped answering"; return 1; }
  rm -f "$body"
}

# check_7_app_domain <domain>: check 7 for Nextcloud, Forgejo, Uptime Kuma, Grafana, Open WebUI,
# Qdrant, PostgreSQL, MariaDB, Valkey and the runner apps. The new name serves the app (a runner
# app's page, and the server page of PostgreSQL, MariaDB and Valkey, behind the same login), the .env
# and the recreated container's caddy label list both names (Grafana's Loki container too), the app's
# own settings follow the newest name (Forgejo's URL variables, Grafana's root URL, Nextcloud's
# overwrite.cli.url and trusted_domains) or list both (Open WebUI's CORS origins), PostgreSQL,
# MariaDB and Valkey keep the certificate of the server's own name, and the server's own name keeps
# serving.
check_7_app_domain() {
  local domain="$1" r
  vcmd_t 900 "rc domain add $domain" >&2 2>&1 || { fail "rc domain add $domain failed"; return 1; }
  vcmd "grep -qxF $domain /etc/vps-apps/domains" >/dev/null 2>&1 || { fail "$domain is not in /etc/vps-apps/domains"; return 1; }
  retry 300 5 app_health_ok "$domain" || { fail "https://$domain$(app_health_path) does not answer as a running $APP"; return 1; }
  if is_page_app && ! page_gate_closed "$domain"; then
    fail "https://$domain$PAGE_PREFIX/ does not send a visitor without a session to the page login"
    return 1
  fi
  r="$(vscript "$APP" "$HOST" "$domain" <<'EOF'
envf="/opt/vps-apps-data/$1/.env"
case "$1" in
  uptimekuma) svc=uptime-kuma ;;
  ghrunner | glrunner | postgresql | mariadb | valkey | hermes) svc=page ;;
  *) svc="$1" ;;
esac
grep -qxF "VA_SITE_ADDRS=\"$2 $3\"" "$envf" || { echo "env VA_SITE_ADDRS"; exit 1; }
c="$(docker ps -q --filter "label=com.docker.compose.project=vps-apps-$1" --filter "label=com.docker.compose.service=$svc" | head -n 1)"
[ -n "$c" ] || { echo "no $svc container"; exit 1; }
[ "$(docker inspect -f '{{index .Config.Labels "caddy"}}' "$c")" = "$2 $3" ] || { echo "container caddy label"; exit 1; }
case "$1" in
  forgejo)
    grep -qxF "FORGEJO_DOMAIN=$3" "$envf" || { echo "env FORGEJO_DOMAIN"; exit 1; }
    grep -qxF "FORGEJO_ROOT_URL=https://$3/" "$envf" || { echo "env FORGEJO_ROOT_URL"; exit 1; }
    e="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$c")"
    printf '%s\n' "$e" | grep -qxF "FORGEJO__server__ROOT_URL=https://$3/" || { echo "container ROOT_URL"; exit 1; }
    printf '%s\n' "$e" | grep -qxF "FORGEJO__server__DOMAIN=$3" || { echo "container DOMAIN"; exit 1; }
    ;;
  grafana)
    grep -qxF "GRAFANA_ROOT_URL=https://$3/" "$envf" || { echo "env GRAFANA_ROOT_URL"; exit 1; }
    docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$c" | grep -qxF "GF_SERVER_ROOT_URL=https://$3/" ||
      { echo "container GF_SERVER_ROOT_URL"; exit 1; }
    l="$(docker ps -q --filter label=com.docker.compose.project=vps-apps-grafana --filter label=com.docker.compose.service=loki | head -n 1)"
    [ "$(docker inspect -f '{{index .Config.Labels "caddy"}}' "$l")" = "$2 $3" ] || { echo "loki caddy label"; exit 1; }
    ;;
  openwebui)
    grep -qxF "OPENWEBUI_CORS_ORIGINS=\"https://$2;https://$3\"" "$envf" || { echo "env OPENWEBUI_CORS_ORIGINS"; exit 1; }
    docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$c" | grep -qxF "CORS_ALLOW_ORIGIN=https://$2;https://$3" ||
      { echo "container CORS_ALLOW_ORIGIN"; exit 1; }
    ;;
  nextcloud)
    occ() { docker exec -u www-data "$c" php occ --no-interaction "$@" </dev/null; }
    [ "$(occ config:system:get overwrite.cli.url)" = "https://$3" ] || { echo "overwrite.cli.url"; exit 1; }
    t="$(occ config:system:get trusted_domains)"
    printf '%s\n' "$t" | grep -qxF "$2" || { echo "trusted_domains without $2"; exit 1; }
    printf '%s\n' "$t" | grep -qxF "$3" || { echo "trusted_domains without $3"; exit 1; }
    ;;
  postgresql)
    # The new name reaches the page only: PostgreSQL keeps the certificate of the server's own name.
    s="$(openssl x509 -in /opt/vps-apps-data/postgresql/tls/server.crt -noout -ext subjectAltName 2>/dev/null)"
    printf '%s\n' "$s" | grep -qF "DNS:$2" || { echo "PostgreSQL's certificate is not for $2"; exit 1; }
    printf '%s\n' "$s" | grep -qF "DNS:$3" && { echo "PostgreSQL's certificate names $3"; exit 1; }
    ;;
  mariadb)
    # The new name reaches the page only: MariaDB keeps the certificate of the server's own name.
    s="$(openssl x509 -in /opt/vps-apps-data/mariadb/tls/server.crt -noout -ext subjectAltName 2>/dev/null)"
    printf '%s\n' "$s" | grep -qF "DNS:$2" || { echo "MariaDB's certificate is not for $2"; exit 1; }
    printf '%s\n' "$s" | grep -qF "DNS:$3" && { echo "MariaDB's certificate names $3"; exit 1; }
    ;;
  valkey)
    # The new name reaches the page only: Valkey keeps the certificate of the server's own name.
    s="$(openssl x509 -in /opt/vps-apps-data/valkey/tls/server.crt -noout -ext subjectAltName 2>/dev/null)"
    printf '%s\n' "$s" | grep -qF "DNS:$2" || { echo "Valkey's certificate is not for $2"; exit 1; }
    printf '%s\n' "$s" | grep -qF "DNS:$3" && { echo "Valkey's certificate names $3"; exit 1; }
    ;;
esac
echo ok
EOF
  )" || { fail "the $APP settings do not follow the new name: $r"; return 1; }
  retry 120 5 app_health_ok "$HOST" || { fail "the primary name https://$HOST$(app_health_path) stopped answering"; return 1; }
}

check_8_hub64() {
  local out
  ensure_ready || return 1
  out="$(vscript <<'EOF'
prefix="$(ip -6 route show 2>/dev/null | awk '$1 ~ /\/64$/ && $1 !~ /^fe80/ { print $1; exit }')"
addr="$(ip -6 -o addr show scope global 2>/dev/null | awk '!/deprecated|temporary/ { print $4; exit }')"
echo "v6-prefix=${prefix:-none} v6-addr=${addr:-none}"
EOF
  )" || { fail "cannot read the IPv6 facts over ssh"; return 1; }
  # The pull count and the Hub headers were taken at ready, before any restart or reboot.
  NOTE="$(printf '%s' "$out" | tr -d '\r\n') ${FACTS:-unreliable: not captured in this run}"
}

check_9_timer() {
  local age wait out
  ensure_ready || return 1
  age="$(vcmd 'echo $(( $(date +%s) - $(stat -c %Y /var/lib/vps-apps/public/.well-known/app-status) ))' | tr -d '\r\n')"
  [[ "$age" =~ ^[0-9]+$ ]] || { fail "cannot read the age of the status file"; return 1; }
  if [ "$age" -lt 185 ]; then
    wait=$((185 - age))
    say "timer: waiting $wait s so that ready is three minutes old"
    sleep "$wait"
  fi
  [ "$(status_now)" = ready ] || { fail "the status is not ready three minutes after ready"; return 1; }
  out="$(vcmd 'systemctl is-active vps-apps-install.timer || true' | tr -d '\r\n')"
  [ "$out" = inactive ] || { fail "vps-apps-install.timer is '$out', not inactive"; return 1; }
  out="$(vcmd 'systemctl is-enabled vps-apps-install.timer || true' | tr -d '\r\n')"
  [ "$out" = disabled ] || { fail "vps-apps-install.timer is '$out', not disabled"; return 1; }
  vcmd 'test ! -e /etc/vps-apps/password' >/dev/null 2>&1 || { fail "/etc/vps-apps/password still exists"; return 1; }
}

check_10_docker_info() {
  local out info jump chain
  ensure_ready || return 1
  vcmd 'grep -q "\"firewall-backend\": \"iptables\"" /etc/docker/daemon.json' >/dev/null 2>&1 ||
    { fail "/etc/docker/daemon.json has no firewall-backend iptables"; return 1; }
  vcmd 'systemctl is-active docker' >/dev/null 2>&1 || { fail "the docker service is not active"; return 1; }
  info="$(vcmd 'docker info 2>&1' | tr -d '\r')" || { fail "docker info fails with the daemon.json in place"; return 1; }
  [ -n "$info" ] || { fail "docker info printed nothing"; return 1; }
  out="$(printf '%s\n' "$info" | grep -i 'firewall' || true)"
  chain=no
  jump=no
  vcmd 'iptables -S DOCKER >/dev/null 2>&1 && iptables -S DOCKER-USER >/dev/null 2>&1' >/dev/null 2>&1 && chain=yes
  vcmd 'iptables -S FORWARD | grep -q -- "-j DOCKER-USER"' >/dev/null 2>&1 && jump=yes
  if [ -n "$out" ]; then
    grep -qi iptables <<<"$out" || { fail "docker info reports a different firewall backend: $out"; return 1; }
  elif [ "$chain" = yes ] && [ "$jump" = yes ]; then
    NOTE="docker info has no firewall line; iptables chains DOCKER and DOCKER-USER exist and FORWARD jumps to DOCKER-USER"
  else
    fail "no positive sign of the iptables backend: docker info has no firewall line, DOCKER/DOCKER-USER chains=$chain, FORWARD jump=$jump"
    return 1
  fi
  out="$(vscript <<'EOF'
echo "lines=$(journalctl -u docker -b --no-pager 2>/dev/null | wc -l)"
echo "errors=$(journalctl -u docker -b --no-pager 2>/dev/null | grep -ciE 'unknown (field|option)|failed to start daemon|unable to configure the Docker daemon' || true)"
EOF
  )" || { fail "cannot read the docker journal"; return 1; }
  out="$(printf '%s' "$out" | tr -d '\r')"
  [ "$(printf '%s\n' "$out" | sed -n 's/^lines=//p')" -ge 1 ] 2>/dev/null || { fail "the docker journal is empty, so it proves nothing"; return 1; }
  [ "$(printf '%s\n' "$out" | sed -n 's/^errors=//p')" = 0 ] || { fail "the docker journal reports a configuration error"; return 1; }
  return 0
}

check_11_nft_reboot() {
  local out lines cycles
  ensure_ready || return 1
  vcmd 'nft -c -f /etc/vps-apps/vps-apps.nft' >/dev/null 2>&1 || { fail "nft -c -f /etc/vps-apps/vps-apps.nft fails"; return 1; }
  reboot_vps || { [ -n "$REASON" ] || REASON="the VPS did not come back after the reboot"; return 1; }
  # Positive control first: the boot journal must hold lines, or "no ordering cycle" proves nothing.
  out="$(vscript <<'EOF'
echo "lines=$(journalctl -b --no-pager 2>/dev/null | wc -l)"
echo "cycles=$(journalctl -b --no-pager 2>/dev/null | grep -ci 'ordering cycle' || true)"
EOF
  )" || { fail "cannot read the boot journal after the reboot"; return 1; }
  out="$(printf '%s' "$out" | tr -d '\r')"
  lines="$(printf '%s\n' "$out" | sed -n 's/^lines=//p')"
  cycles="$(printf '%s\n' "$out" | sed -n 's/^cycles=//p')"
  { [[ "$lines" =~ ^[0-9]+$ ]] && [ "$lines" -ge 50 ]; } || { fail "the boot journal has only '$lines' lines, so it proves nothing"; return 1; }
  [ "$cycles" = 0 ] || { fail "$cycles ordering cycle line(s) in the boot journal"; return 1; }
  retry 120 3 vcmd 'systemctl is-active vps-apps-nft docker >/dev/null' >/dev/null 2>&1 ||
    { fail "vps-apps-nft or docker is not active after reboot"; return 1; }
  retry 120 3 vcmd 'nft list table inet vps_apps >/dev/null' >/dev/null 2>&1 ||
    { fail "table inet vps_apps is not loaded after reboot"; return 1; }
  retry 120 3 vcmd 'iptables -S DOCKER-USER | grep -q -- "-j DROP"' >/dev/null 2>&1 ||
    { fail "DOCKER-USER has no drop rule after reboot"; return 1; }
  retry 300 5 bash -c '[ "$(curl -sS -o /dev/null -w "%{http_code}" --max-time 10 "http://$1/.well-known/rarecloud-app-status")" = 200 ]' _ "$IP" ||
    { fail "the public status does not answer after reboot"; return 1; }
  [ "$(status_now)" = ready ] || { fail "the status is not ready after reboot"; return 1; }
}

# check_12_rc_port: the port opened and closed again is 5432, except on a PostgreSQL server, where
# 5432 is the app's own: there it is 5433, and 5432 must still be open at the end. On a MariaDB
# server, 3306 must still be open at the end, and on a Valkey server 6379.
check_12_rc_port() {
  local out tp=5432 keep=""
  ensure_ready || return 1
  [ "$APP" != postgresql ] || { tp=5433 keep=5432; }
  [ "$APP" != mariadb ] || keep=3306
  [ "$APP" != valkey ] || keep=6379
  out="$(vscript "$tp" "$keep" <<'EOF' 2>&1
set -e
tp="$1" keep="${2:-}"
inspect() { # <iptables|ip6tables> <label>
  rules="$($1 -S DOCKER-USER)"
  [ -n "$rules" ] || { echo "$2: DOCKER-USER is empty or missing"; exit 1; }
  if printf '%s\n' "$rules" | grep -q -- "--ctorigdstport $tp "; then echo "$2: stale $tp rule"; rc port close 6000 >/dev/null; exit 1; fi
  n="$(printf '%s\n' "$rules" | grep -c -- '--ctorigdstport 6000 ' || true)"
  if [ "$n" -ne 1 ]; then echo "$2: port 6000 has $n rules"; rc port close 6000 >/dev/null; exit 1; fi
  d="$(printf '%s\n' "$rules" | sort | uniq -d)"
  if [ -n "$d" ]; then echo "$2: duplicate rules: $d"; rc port close 6000 >/dev/null; exit 1; fi
}
rc port open "$tp" >/dev/null
rc port open 6000 >/dev/null
rc port close "$tp" >/dev/null
inspect iptables v4
v6=no
if [ -e /etc/vps-apps/docker-user.v6 ]; then inspect ip6tables v6; v6=yes; fi
if grep -qx "$tp/tcp" /etc/vps-apps/open-ports; then echo "$tp/tcp still in open-ports"; rc port close 6000 >/dev/null; exit 1; fi
rc port close 6000 >/dev/null
for t in iptables ip6tables; do
  [ "$t" = ip6tables ] && [ "$v6" = no ] && continue
  if $t -S DOCKER-USER | grep -q -- '--ctorigdstport 6000 '; then echo "$t: stale 6000 rule after close"; exit 1; fi
done
if [ -n "$keep" ] && ! grep -qx "$keep/tcp" /etc/vps-apps/open-ports; then echo "the app's $keep/tcp is no longer in open-ports"; exit 1; fi
echo "ok v6=$v6"
EOF
  )" || { fail "$(printf '%s' "$out" | tail -n 3 | tr '\n' ' ')"; return 1; }
  case "$out" in *"ok v6="*) ;; *) fail "unexpected output: $out"; return 1 ;; esac
  NOTE="$(printf '%s' "$out" | tail -n 1 | tr -d '\r')"
}

check_13_ssh() {
  local fp keys expect actual out
  ensure_ready || return 1
  fp="$("$KEYGEN_BIN" -y -f "$(winpath "$SSH_KEY")" 2>/dev/null >"$TMP/key.pub" && "$KEYGEN_BIN" -lf "$(winpath "$TMP/key.pub")" 2>/dev/null | awk '{print $2}')" || fp=""
  rm -f "$TMP/key.pub"
  out="$(vscript <<'EOF'
echo "port22=$(ss -H -ltn 'sport = :22' | wc -l)"
echo "pwauth=$(sshd -T | awk '$1 == "passwordauthentication" { print $2 }')"
echo "rootlogin=$(sshd -T | awk '$1 == "permitrootlogin" { print $2 }')"
echo "dropin=$([ -f /etc/ssh/sshd_config.d/10-vps-apps.conf ] && echo yes || echo no)"
echo "keys=$(grep -cE '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-[a-z0-9@.-]+) ' /root/.ssh/authorized_keys 2>/dev/null || true)"
echo "fps=$(ssh-keygen -lf /root/.ssh/authorized_keys 2>/dev/null | awk '{print $2}' | tr '\n' ',')"
EOF
  )" || { fail "cannot read the ssh facts"; return 1; }
  out="$(printf '%s' "$out" | tr -d '\r')"
  getv() { printf '%s\n' "$out" | sed -n "s/^$1=//p" | head -n 1; }
  [ "$(getv port22)" -ge 1 ] 2>/dev/null || { fail "nothing listens on port 22"; return 1; }
  [ "$(getv dropin)" = yes ] || { fail "/etc/ssh/sshd_config.d/10-vps-apps.conf is missing"; return 1; }
  keys="$(getv keys)"
  { [ -n "$fp" ] && [[ "$(getv fps)" == *"$fp"* ]]; } || { fail "the test key is no longer in /root/.ssh/authorized_keys"; return 1; }
  if [ "$EXPECT_PW" = auto ]; then
    if [ "${keys:-0}" -ge 1 ]; then expect=no; else expect=yes; fi
  else
    expect="$EXPECT_PW"
  fi
  actual="$(getv pwauth)"
  [ "$actual" = "$expect" ] || { fail "sshd passwordauthentication is '$actual', expected '$expect' (usable keys: ${keys:-0})"; return 1; }
  if [ "$expect" = no ] && [ "$(getv rootlogin)" != prohibit-password ] && [ "$(getv rootlogin)" != without-password ]; then
    fail "permitrootlogin is '$(getv rootlogin)', expected prohibit-password (or its alias without-password) with a key installed"
    return 1
  fi
  NOTE="pwauth=$actual rootlogin=$(getv rootlogin) keys=${keys:-0}"
}

# --- the apps with an admin login: nextcloud, forgejo, wordpress, uptimekuma ------------------

# nc_propfind <password file>: the HTTP status of a WebDAV PROPFIND on the admin's files as admin,
# retried for up to a minute while nothing or a 5xx answers; 000 when nothing answered.
nc_propfind() {
  local deadline=$((SECONDS + 60)) code
  while :; do
    code="$(curl_cred admin "$1" -sS -o /dev/null -w '%{http_code}' --max-time 30 -X PROPFIND -H 'Depth: 0' \
      "https://$HOST/remote.php/dav/files/admin/" 2>/dev/null)" || code=000
    case "$code" in
      000 | 5??) ;;
      *) break ;;
    esac
    [ "$SECONDS" -lt "$deadline" ] || break
    sleep 5
  done
  printf '%s' "${code:-000}"
}

check_14_nextcloud() {
  local pwf="$TMP/app.pw" bad="$TMP/bad.pw" code
  [ "$APP" = nextcloud ] || { fail "needs --app nextcloud"; return 1; }
  ensure_ready || return 1
  app_pw_file "$pwf"
  say "nextcloud: WebDAV PROPFIND as admin"
  code="$(nc_propfind "$pwf")"
  rm -f "$pwf"
  [ "$code" = 207 ] || { fail "PROPFIND /remote.php/dav/files/admin/ as admin answered HTTP $code, expected 207"; return 1; }
  say "nextcloud: a wrong password is refused"
  printf 'wrong-%s' "$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')" >"$bad"
  code="$(nc_propfind "$bad")"
  rm -f "$bad"
  [ "$code" = 401 ] || { fail "PROPFIND with a wrong password answered HTTP $code, expected 401"; return 1; }

  say "nextcloud: Calendar and Contacts on, the admin's email set, no index or mimetype item on the overview"
  r="$(vscript_t 300 <<'EOF'
o() { rc occ "$@" --output=json </dev/null 2>/dev/null | tail -n 1; }
apps="$(o app:list | jq -r '.enabled | (has("calendar") and has("contacts"))' 2>/dev/null)"
email="$(o user:info admin | jq -r '.email' 2>/dev/null)"
checks="$(o setupchecks)"
sev="$(jq -r '[.[] | to_entries[] | select(.key | endswith("\\DatabaseHasMissingIndices") or endswith("\\MimeTypeMigrationAvailable")) | .value.severity] | sort | join(",")' <<<"$checks" 2>/dev/null)"
other="$(jq -r '[.[] | to_entries[] | select(.value.severity == "warning" or .value.severity == "error") | .key | split("\\") | last] | join(",")' <<<"$checks" 2>/dev/null)"
echo "apps=$apps email=$email checks=$sev other=${other:-none}"
EOF
  )" || { fail "cannot run occ through rc occ"; return 1; }
  case "$r" in
    "apps=true email=$OWNER_EMAIL checks=success,success other="*) ;;
    *) fail "expected apps=true email=$OWNER_EMAIL checks=success,success, found: $r"; return 1 ;;
  esac
  [ "${r##*other=}" = none ] || NOTE="other overview warnings: ${r##*other=}"
  return 0
}

# fj_cmd <forgejo args>: the remote command that runs Forgejo's CLI in the exposed app container.
fj_cmd() {
  printf '%s' 'F=/opt/vps-apps/current/apps/forgejo; docker compose -f "$F/compose.yml" -f "$F/compose.expose.yml"'
  printf ' %s' '--env-file /opt/vps-apps-data/forgejo/.env exec -T forgejo forgejo' "$@"
}

# Once exposed, the account password logs in only through the web sign-in form, behind an image
# captcha a script cannot read, so this check cannot log in with it from outside. The install's own
# loopback login proved it (app_create_admin). What this check proves from outside: the admin
# exists, a basic login with the right password is refused on the API, and the sign-in form refuses
# the right password without the captcha.
check_15_forgejo() {
  local pwf="$TMP/app.pw" code out
  [ "$APP" = forgejo ] || { fail "needs --app forgejo"; return 1; }
  ensure_ready || return 1
  say "forgejo: gitadmin is an active site admin"
  out="$(vcmd "$(fj_cmd admin user list --admin)" 2>/dev/null | tr -d '\r')" || out=""
  awk 'NR > 1 && $2 == "gitadmin" && $4 == "true" { found = 1 } END { exit !found }' <<<"$out" ||
    { fail "forgejo admin user list --admin does not list gitadmin as active: $(head -c 200 <<<"$out")"; return 1; }
  app_pw_file "$pwf"
  say "forgejo: the password does not log in over the API"
  code="$(curl_cred gitadmin "$pwf" -sS -o /dev/null -w '%{http_code}' --max-time 30 \
    "https://$HOST/api/v1/user" 2>/dev/null)" || code=000
  [ "$code" = 401 ] || { rm -f "$pwf"; fail "GET /api/v1/user with gitadmin's password answered HTTP $code, expected 401"; return 1; }
  vcmd "docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' \$(docker ps -q --filter label=com.docker.compose.project=vps-apps-forgejo --filter label=com.docker.compose.service=forgejo | head -n 1) | grep -qxF FORGEJO__service__ENABLE_BASIC_AUTHENTICATION=false" >/dev/null 2>&1 ||
    { rm -f "$pwf"; fail "the Forgejo container does not run with ENABLE_BASIC_AUTHENTICATION=false"; return 1; }
  # Git LFS: Forgejo's own app.ini, as environment-to-ini wrote it at start, has the server on and a
  # 43-character token secret. A real LFS push needs git-lfs and an access token on this PC, so it is
  # a manual check (the pull request lists it).
  say "forgejo: Git LFS is on, with its own token secret"
  out="$(vcmd "F=/opt/vps-apps/current/apps/forgejo; docker compose -f \"\$F/compose.yml\" -f \"\$F/compose.expose.yml\" --env-file /opt/vps-apps-data/forgejo/.env exec -T forgejo sh -c 'grep -E \"^(LFS_START_SERVER|LFS_JWT_SECRET) *=\" /var/lib/gitea/custom/conf/app.ini'" 2>/dev/null | tr -d '\r')" || out=""
  { grep -qE '^LFS_START_SERVER *= *true$' <<<"$out" && grep -qE '^LFS_JWT_SECRET *= *[A-Za-z0-9_-]{43}$' <<<"$out"; } ||
    { rm -f "$pwf"; fail "Forgejo's app.ini does not turn LFS on with a 43-character secret"; return 1; }
  say "forgejo: the sign-in form asks for the captcha and refuses the right password without it"
  out="$(curl_t -fsS --max-time 30 -H 'Accept-Language: en-US' "https://$HOST/user/login" 2>/dev/null)" || out=""
  { grep -qF 'name="img-captcha-response"' <<<"$out" && grep -qF '/captcha/' <<<"$out"; } ||
    { rm -f "$pwf"; fail "/user/login shows no image captcha"; return 1; }
  : >"$BODY"
  code="$(curl_t -sS --max-time 30 -o "$(winpath "$BODY")" -w '%{http_code}' -H 'Accept-Language: en-US' \
    --data-urlencode 'user_name=gitadmin' --data-urlencode "password@$(winpath "$pwf")" \
    "https://$HOST/user/login" 2>/dev/null)" || code=000
  rm -f "$pwf"
  { [ "$code" = 200 ] && grep -qF 'The CAPTCHA code is incorrect.' "$BODY"; } ||
    { fail "POST /user/login with the right password and no captcha answered HTTP $code, expected 200 with the captcha error"; return 1; }
  say "forgejo: sign-up is closed"
  out="$(curl_t -fsS --max-time 30 -H 'Accept-Language: en-US' "https://$HOST/user/sign_up" 2>/dev/null)" || out=""
  grep -q 'Registration is disabled' <<<"$out" || { fail "/user/sign_up does not say Registration is disabled"; return 1; }
  say "forgejo: git over SSH answers on port 2222"
  out="$(timeout 60 "$KEYSCAN_BIN" -T 10 -p 2222 "$HOST" 2>/dev/null | tr -d '\r')" || out=""
  grep -qE ' (ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) AAAA' <<<"$out" ||
    { fail "ssh-keyscan -p 2222 $HOST returned no host key"; return 1; }
}

# wp_login_out <password file> [curl args...]: a wp-login.php login as admin from this PC; prints the
# HTTP status and the redirect address. WP_LOGIN_USER logs in as another user.
wp_login_out() {
  local pwf="$1"
  shift
  curl_t -sS --max-time 30 -o /dev/null -w '%{http_code} %{redirect_url}' "$@" \
    -b 'wordpress_test_cookie=WP%20Cookie%20check' --data-urlencode "log=${WP_LOGIN_USER:-admin}" \
    --data-urlencode "pwd@$(winpath "$pwf")" --data-urlencode 'testcookie=1' \
    "https://$HOST/wp-login.php" 2>/dev/null || true
}

# wp_cli_cmd <wp args>: the remote command that runs WP-CLI on the exposed site, as the README shows.
wp_cli_cmd() {
  printf '%s' 'cd /opt/vps-apps/current/apps/wordpress && docker compose -f compose.yml -f compose.expose.yml'
  printf ' %s' '--env-file /opt/vps-apps-data/wordpress/.env run --rm cli wp' "$@"
}

check_16_wordpress() {
  local pwf="$TMP/app.pw" bad="$TMP/bad.pw" hdrs="$TMP/wp.headers" out path rc
  [ "$APP" = wordpress ] || { fail "needs --app wordpress"; return 1; }
  ensure_ready || return 1
  app_pw_file "$pwf"
  say "wordpress: log in through wp-login.php as admin"
  : >"$hdrs"
  out="$(curl_t -sS --max-time 30 -o /dev/null -D "$(winpath "$hdrs")" -w '%{http_code} %{redirect_url}' \
    -b 'wordpress_test_cookie=WP%20Cookie%20check' --data-urlencode 'log=admin' \
    --data-urlencode "pwd@$(winpath "$pwf")" --data-urlencode 'testcookie=1' \
    "https://$HOST/wp-login.php" 2>/dev/null)" || out=""
  rm -f "$pwf"
  [ "$out" = "302 https://$HOST/wp-admin/" ] ||
    { fail "POST /wp-login.php as admin answered '$out', expected a 302 to https://$HOST/wp-admin/"; return 1; }
  grep -qi '^set-cookie: wordpress_logged_in_' "$hdrs" || { fail "the login set no wordpress_logged_in_ cookie"; return 1; }
  rm -f "$hdrs"
  say "wordpress: the installer is closed"
  out="$(curl_t -sS --max-time 30 "https://$HOST/wp-admin/install.php" 2>/dev/null)" || out=""
  grep -q 'Already Installed' <<<"$out" || { fail "/wp-admin/install.php does not say Already Installed"; return 1; }
  say "wordpress: registration is off"
  out="$(curl_t -sS --max-time 30 -o /dev/null -w '%{http_code} %{redirect_url}' \
    "https://$HOST/wp-login.php?action=register" 2>/dev/null)" || out=""
  [[ "$out" == 30[0-9]" "*"registration=disabled"* ]] ||
    { fail "/wp-login.php?action=register answered '$out', expected a redirect to registration=disabled"; return 1; }
  # With plain links, /sample-page/ answers 200 with the home page; with /%postname%/ it is the
  # page itself, whose head names its own address as canonical (rel_canonical, singular pages only).
  say "wordpress: a pretty link opens its own page, not the home page"
  out="$(curl_t -fsS --max-time 30 "https://$HOST/sample-page/" 2>/dev/null)" || out=""
  grep -qF "rel=\"canonical\" href=\"https://$HOST/sample-page/\"" <<<"$out" ||
    { fail "https://$HOST/sample-page/ is not the sample page (no canonical link to itself): the permalinks are plain"; return 1; }
  out="$(vcmd_t 300 "$(wp_cli_cmd option get permalink_structure)" 2>/dev/null | tr -d '\r\n')" || out=""
  [ "$out" = '/%postname%/' ] || { fail "permalink_structure is '$out', expected /%postname%/"; return 1; }
  say "wordpress: no inactive plugin or theme is left for Site Health to flag"
  out="$(vcmd_t 300 "$(wp_cli_cmd plugin list --status=inactive --field=name)" 2>/dev/null | tr -d '\r')" || out="error"
  [ -z "$out" ] || { fail "inactive plugins left: $(tr '\n' ' ' <<<"$out")"; return 1; }
  out="$(vcmd_t 300 "$(wp_cli_cmd theme list --status=inactive --field=name)" 2>/dev/null | tr -d '\r')" || out="error"
  [ -z "$out" ] || { fail "inactive themes left: $(tr '\n' ' ' <<<"$out")"; return 1; }
  # DISALLOW_FILE_EDIT takes away the file editors only: the admin can still install plugins.
  say "wordpress: the file editors are off, and the admin can still install plugins"
  out="$(vcmd_t 300 "$(wp_cli_cmd --user=admin eval "'echo (current_user_can(\"edit_plugins\") ? 1 : 0) . (current_user_can(\"edit_themes\") ? 1 : 0) . (current_user_can(\"install_plugins\") ? 1 : 0);'")" 2>/dev/null | tr -d '\r\n')" || out=""
  [ "$out" = 001 ] || { fail "edit_plugins, edit_themes, install_plugins for admin are '$out', expected 001"; return 1; }
  # WordPress itself would answer an XML-RPC call with 200; the proxy refuses the path and below it.
  say "wordpress: xmlrpc.php is refused with 403"
  for path in /xmlrpc.php /xmlrpc.php/x; do
    out="$(curl_t -s -o /dev/null -w '%{http_code}' --max-time 30 -X POST -H 'Content-Type: text/xml' \
      --data '<?xml version="1.0"?><methodCall><methodName>system.listMethods</methodName></methodCall>' \
      "https://$HOST$path" 2>/dev/null)" || out=""
    [ "$out" = 403 ] || { fail "POST $path answered HTTP '$out', expected 403"; return 1; }
  done
  # The login limit plugin. Everything that can leave a lock or the test subscriber behind runs in
  # wp_lock_steps; the cleanup after it runs whatever happened there, so a failed run leaves this
  # PC's address unlocked. The README's way out, WP-CLI's "wp transient delete --all", is that
  # cleanup, and the right password then logs in again.
  say "wordpress: five wrong passwords lock this PC's address with 429, a subscriber's login does not reset the count, WP-CLI clears it"
  WP_READER="vps-smoke-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
  WP_READER_MADE=no
  rc=0
  wp_lock_steps "$bad" "$pwf" || rc=1
  if ! vcmd_t 300 "$(wp_cli_cmd transient delete --all)" >/dev/null 2>&1; then
    if [ "$rc" -eq 0 ]; then REASON="wp transient delete --all failed"; else REASON="$REASON; and wp transient delete --all failed"; fi
    REASON="$REASON: this PC's address may stay locked for up to an hour"
    rc=1
  fi
  if [ "$WP_READER_MADE" = yes ] && ! vcmd_t 300 "$(wp_cli_cmd user delete "$WP_READER" --yes)" >/dev/null 2>&1; then
    if [ "$rc" -eq 0 ]; then REASON="wp user delete $WP_READER failed"; else REASON="$REASON; and wp user delete $WP_READER failed"; fi
    REASON="$REASON: the test subscriber is still on the site"
    rc=1
  fi
  if [ "$rc" -ne 0 ]; then
    rm -f "$bad" "$pwf" "$TMP/reader.pw"
    return 1
  fi
  app_pw_file "$pwf"
  out="$(wp_login_out "$pwf")"
  rm -f "$bad" "$pwf" "$TMP/reader.pw"
  [ "$out" = "302 https://$HOST/wp-admin/" ] ||
    { fail "after wp transient delete --all the right password answered '$out', expected a 302 to https://$HOST/wp-admin/"; return 1; }
}

# wp_lock_steps <wrong password file> <password file>: check 16's lock checks. Four wrong passwords
# from this PC answer WordPress's form again (200). A subscriber made for the test ($WP_READER) then
# logs in from the same address, which must leave the count as it is, so the fifth wrong password
# locks the address: the plugin refuses with 429 before WordPress checks anything, the right
# password and a forged client address included. The VPS's own address is not locked. Sets
# WP_READER_MADE=yes once the subscriber exists; the caller removes it and every lock.
wp_lock_steps() {
  local bad="$1" pwf="$2" rpw="$TMP/reader.pw" out n
  printf 'wrong-%s' "$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')" >"$bad"
  for n in 1 2 3 4; do
    out="$(wp_login_out "$bad")"
    [ "${out%% *}" = 200 ] || { fail "wrong password $n answered '$out', expected WordPress's form again (200)"; return 1; }
  done
  # A throwaway subscriber on a test server, with a throwaway hex password: on the command line is
  # fine for it, unlike the install password.
  printf 'Reader-%s' "$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')" >"$rpw"
  # Set before the create: a create that times out may still have made the user, and the cleanup
  # must then remove it (deleting a user that does not exist only fails that one command).
  WP_READER_MADE=yes
  vcmd_t 300 "$(wp_cli_cmd user create "$WP_READER" "$WP_READER@example.invalid" --role=subscriber \
    "--user_pass=$(cat "$rpw")" --porcelain)" >/dev/null 2>&1 || { fail "wp user create $WP_READER failed"; return 1; }
  out="$(WP_LOGIN_USER="$WP_READER" wp_login_out "$rpw")"
  [[ "$out" == "302 https://$HOST/wp-admin/"* ]] ||
    { fail "the subscriber's login from this PC answered '$out', expected a 302 into /wp-admin/"; return 1; }
  out="$(wp_login_out "$bad")"
  [ "${out%% *}" = 200 ] || { fail "wrong password 5, after the subscriber's login, answered '$out', expected 200"; return 1; }
  out="$(wp_login_out "$bad")"
  [ "${out%% *}" = 429 ] ||
    { fail "a sixth wrong password answered '$out', expected 429: the subscriber's login reset the count, or nothing counts"; return 1; }
  out="$(WP_LOGIN_USER="$WP_READER" wp_login_out "$rpw")"
  [ "${out%% *}" = 429 ] || { fail "the subscriber's login from the locked address answered '$out', expected 429"; return 1; }
  app_pw_file "$pwf"
  out="$(wp_login_out "$pwf")"
  [ "${out%% *}" = 429 ] || { fail "the right password from the locked address answered '$out', expected 429"; return 1; }
  out="$(wp_login_out "$pwf" -H 'X-Forwarded-For: 203.0.113.9' -H 'X-Real-IP: 203.0.113.9')"
  [ "${out%% *}" = 429 ] || { fail "the right password with a forged address answered '$out', expected 429"; return 1; }
  out="$(vcmd "curl -sS -o /dev/null -w '%{http_code}' --max-time 30 --resolve $HOST:443:127.0.0.1 --data 'log=admin&pwd=vps-smoke-wrong&testcookie=1' -b 'wordpress_test_cookie=WP%20Cookie%20check' https://$HOST/wp-login.php" 2>/dev/null | tr -d '\r\n')" || out=""
  [ "$out" = 200 ] || { fail "a wrong password from the VPS's own address answered '$out', expected 200: the lock is not per address"; return 1; }
}

# uk_cmd <mode>: the remote command that runs apps/uptimekuma/admin.js <mode> https://<host> with the
# app container's own node, the way the installer does, so the call goes out through the proxy.
uk_cmd() {
  printf '%s' 'UK=/opt/vps-apps/current/apps/uptimekuma; docker compose -f "$UK/compose.yml" -f "$UK/compose.expose.yml"'
  printf '%s' ' --env-file /opt/vps-apps-data/uptimekuma/.env exec -T uptime-kuma node -e "$(cat "$UK/admin.js")"'
  printf ' %s https://%s' "$1" "$HOST"
}

check_17_uptimekuma() {
  local pwf="$TMP/app.pw" out rc=0
  [ "$APP" = uptimekuma ] || { fail "needs --app uptimekuma"; return 1; }
  ensure_ready || return 1
  say "uptimekuma: the first-run setup is no longer offered"
  out="$(vcmd_t 180 "$(uk_cmd need-setup)" 2>/dev/null | tr -d '\r\n')" || out=""
  [ "$out" = false ] || { fail "admin.js need-setup over https://$HOST printed '$out', expected false"; return 1; }
  app_pw_file "$pwf"
  say "uptimekuma: admin logs in with the password"
  timeout 180 "$SSH_BIN" "${SSH_OPTS[@]}" "root@$IP" "$(uk_cmd login)" <"$pwf" >/dev/null 2>&1 || rc=$?
  rm -f "$pwf"
  [ "$rc" -eq 0 ] || { fail "admin.js login over https://$HOST exited $rc"; return 1; }
}

# --- grafana ------------------------------------------------------------------------------------

# gf_get <user> <password file> <path> [curl args...]: GET https://<host><path> with a basic login
# from a curl config on stdin, the body in BODY; prints the HTTP status, 000 when nothing answered.
gf_get() {
  local user="$1" pwf="$2" path="$3" code
  shift 3
  : >"$BODY"
  code="$(curl_cred "$user" "$pwf" -sS -o "$(winpath "$BODY")" -w '%{http_code}' --max-time 30 "$@" \
    "https://$HOST$path" 2>/dev/null)" || code=000
  printf '%s' "${code:-000}"
}

# gf_prom_one <query>: the Prometheus data source, through Grafana as admin, answers 1 for <query>.
gf_prom_one() {
  [ "$(gf_get admin "$GF_PW" /api/datasources/proxy/uid/vps-apps-prometheus/api/v1/query -G \
    --data-urlencode "query=$1")" = 200 ] && jq -e '.data.result[0].value[1] == "1"' "$BODY" >/dev/null 2>&1
}

# gf_line_back: the line check 18 pushed is in Loki, read through Grafana's Loki data source.
gf_line_back() {
  [ "$(gf_get admin "$GF_PW" /api/datasources/proxy/uid/vps-apps-loki/loki/api/v1/query_range -G \
    --data-urlencode 'query={job="vps-smoke"}' --data-urlencode 'limit=100')" = 200 ] &&
    jq -e --arg l "$GF_LINE" '[.data.result[].values[][1]] | index($l) != null' "$BODY" >/dev/null 2>&1
}

# gf_push <password file or "-"> : POST one line to the push path, as loki with that password ("-":
# no credential); prints the HTTP status.
gf_push() {
  local body
  body="{\"streams\":[{\"stream\":{\"job\":\"vps-smoke\"},\"values\":[[\"$(date +%s)000000000\",\"$GF_LINE\"]]}]}"
  if [ "$1" = - ]; then
    curl_t -sS -o /dev/null -w '%{http_code}' --max-time 30 -X POST -H 'Content-Type: application/json' \
      --data "$body" "https://$HOST/loki/api/v1/push" 2>/dev/null || true
  else
    curl_cred loki "$1" -sS -o /dev/null -w '%{http_code}' --max-time 30 -X POST \
      -H 'Content-Type: application/json' --data "$body" "https://$HOST/loki/api/v1/push" 2>/dev/null || true
  fi
}

# gf_trace_push <password file or "-">: POST one span with GF_TRACE as its trace ID to the traces path
# over OTLP/HTTP with JSON, as tempo with that password ("-": no credential); prints the HTTP status.
gf_trace_push() {
  local body now
  now="$(date +%s)000000000"
  body="{\"resourceSpans\":[{\"resource\":{\"attributes\":[{\"key\":\"service.name\",\"value\":{\"stringValue\":\"vps-smoke\"}}]},\"scopeSpans\":[{\"spans\":[{\"traceId\":\"$GF_TRACE\",\"spanId\":\"${GF_TRACE:0:16}\",\"name\":\"vps-smoke-span\",\"kind\":1,\"startTimeUnixNano\":\"$now\",\"endTimeUnixNano\":\"$now\"}]}]}]}"
  if [ "$1" = - ]; then
    curl_t -sS -o /dev/null -w '%{http_code}' --max-time 30 -X POST -H 'Content-Type: application/json' \
      --data "$body" "https://$HOST/v1/traces" 2>/dev/null || true
  else
    curl_cred tempo "$1" -sS -o /dev/null -w '%{http_code}' --max-time 30 -X POST \
      -H 'Content-Type: application/json' --data "$body" "https://$HOST/v1/traces" 2>/dev/null || true
  fi
}

# gf_trace_back: the pushed span comes back by its trace ID through Grafana's Tempo data source.
gf_trace_back() {
  [ "$(gf_get admin "$GF_PW" "/api/datasources/proxy/uid/vps-apps-tempo/api/v2/traces/$GF_TRACE")" = 200 ] &&
    jq -e '[.. | objects | select(has("name")) | .name] | index("vps-smoke-span") != null' "$BODY" >/dev/null 2>&1
}

check_18_grafana() {
  local lk="$TMP/loki.pw" tk="$TMP/tempo.pw" bad="$TMP/bad.pw" code out uid path iface p a n=0
  GF_PW="$TMP/app.pw"
  [ "$APP" = grafana ] || { fail "needs --app grafana"; return 1; }
  ensure_ready || return 1
  say "grafana: the login page answers over HTTPS"
  out="$(curl_t -fsS --max-time 30 "https://$HOST/login" 2>/dev/null)" || out=""
  grep -q 'grafanaBootData' <<<"$out" || { fail "https://$HOST/login is not Grafana's login page"; return 1; }
  # One login only: Grafana locks a user for 5 minutes after 5 failed logins, and app_expose spent one.
  say "grafana: API login as admin"
  app_pw_file "$GF_PW"
  code="$(gf_get admin "$GF_PW" /api/user)"
  { [ "$code" = 200 ] && jq -e '.login == "admin" and .isGrafanaAdmin == true' "$BODY" >/dev/null 2>&1; } ||
    { fail "GET /api/user as admin answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  say "grafana: sign-up is disabled and nothing answers without a login"
  : >"$BODY"
  code="$(curl_t -sS -o "$(winpath "$BODY")" -w '%{http_code}' --max-time 30 -X POST -H 'Content-Type: application/json' \
    --data '{"email":"vps-smoke-check"}' "https://$HOST/api/user/signup" 2>/dev/null)" || code=000
  { [ "$code" = 401 ] && jq -e '.message == "User signup is disabled"' "$BODY" >/dev/null 2>&1; } ||
    { fail "POST /api/user/signup answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  [ "$(http_code "https://$HOST/api/org/")" = 401 ] || { fail "GET /api/org/ without a login is not 401"; return 1; }
  say "grafana: the Prometheus, Loki and Tempo data sources are healthy"
  for uid in vps-apps-prometheus vps-apps-loki vps-apps-tempo; do
    code="$(gf_get admin "$GF_PW" "/api/datasources/uid/$uid/health")"
    { [ "$code" = 200 ] && jq -e '.status == "OK"' "$BODY" >/dev/null 2>&1; } ||
      { fail "the $uid data source health answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  done
  say "grafana: node-exporter's metrics reach Prometheus, with the VPS's own interface"
  retry 180 10 gf_prom_one 'up{job="node"}' || { fail 'up{job="node"} is not 1 in Prometheus'; return 1; }
  # shellcheck disable=SC2016 # awk runs on the VPS
  iface="$(vcmd 'ip -4 route show default | awk '\''{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}'\''' 2>/dev/null | tr -d '\r\n')"
  [ -n "$iface" ] || { fail "cannot read the VPS's default interface"; return 1; }
  retry 60 10 gf_prom_one "count(node_network_receive_bytes_total{job=\"node\",device=\"$iface\"})" ||
    { fail "node-exporter has no traffic counter for $iface: it does not see the host's network"; return 1; }
  say "grafana: the Loki push path takes only its credential"
  vcmd 'sed -n "s/^Loki push password: //p" /root/vps-apps-credentials.txt | head -n 1' 2>/dev/null | tr -d '\r\n' >"$lk"
  [ -s "$lk" ] || { fail "no Loki push password in /root/vps-apps-credentials.txt"; return 1; }
  GF_LINE="vps-smoke $(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
  printf 'wrong-%s' "$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')" >"$bad"
  code="$(gf_push -)"
  [ "$code" = 401 ] || { fail "a push without the credential answered HTTP $code, expected 401"; return 1; }
  code="$(gf_push "$bad")"
  [ "$code" = 401 ] || { fail "a push with a wrong password answered HTTP $code, expected 401"; return 1; }
  code="$(gf_push "$lk")"
  [ "$code" = 204 ] || { fail "a push with the generated credential answered HTTP $code, expected 204"; return 1; }
  retry 60 5 gf_line_back || { fail "the pushed line does not come back through Grafana's Loki data source"; return 1; }
  # A new install takes 0.25 MB of logs a second: Loki runs with -config.expand-env and gets the
  # rate from the .env (loki.yaml). The pushed line above proves the expanded config starts.
  say "grafana: Loki takes 0.25 MB of logs a second on a new install"
  out="$(vcmd "docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}{{range .Config.Cmd}}{{println .}}{{end}}' \$(docker ps -q --filter label=com.docker.compose.project=vps-apps-grafana --filter label=com.docker.compose.service=loki | head -n 1)" 2>/dev/null | tr -d '\r')" || out=""
  { grep -qxF 'LOKI_INGESTION_RATE_MB=0.25' <<<"$out" && grep -qxF -- '-config.expand-env=true' <<<"$out"; } ||
    { fail "the Loki container does not run with LOKI_INGESTION_RATE_MB=0.25 and -config.expand-env=true"; return 1; }
  say "grafana: Loki's query API is not public, not even with the push credential"
  for path in /loki/api/v1/labels '/loki/api/v1/query_range?query=%7Bjob%3D%22vps-smoke%22%7D' \
    /loki/api/v1/push/../labels /loki/api/v1/tail /ready /metrics; do
    # Every path is tried without a credential; only the first two also with the push credential.
    # Grafana counts a refused basic-auth request as a failed login from this PC's address, and
    # five of those in 5 minutes lock the address (the per-address protection this app turns on),
    # which would refuse the admin's own login at the end of this check. Two per run leaves room
    # for one rerun inside the window; a third run inside it locks this PC, and the last step says so.
    n=$((n + 1))
    for p in - "$lk"; do
      [ "$p" = - ] || [ "$n" -le 2 ] || continue
      if [ "$p" = - ]; then
        : >"$BODY"
        code="$(curl_t -sS -o "$(winpath "$BODY")" -w '%{http_code}' --max-time 30 "https://$HOST$path" 2>/dev/null)" || code=000
      else
        code="$(gf_get loki "$p" "$path")"
      fi
      if [ "$code" = 200 ] || grep -qF -e "$GF_LINE" -e '"status":"success"' "$BODY"; then
        fail "GET $path answered HTTP $code with Loki's data"
        return 1
      fi
    done
  done
  # Caddy answers the traces path itself, so a refused push never reaches Grafana and never counts
  # as a failed login there. Tempo's own paths are probed without a credential only, for that reason.
  say "grafana: the Tempo traces path takes only its credential, and the span comes back through Grafana"
  vcmd 'sed -n "s/^Tempo push password: //p" /root/vps-apps-credentials.txt | head -n 1' 2>/dev/null | tr -d '\r\n' >"$tk"
  [ -s "$tk" ] || { fail "no Tempo push password in /root/vps-apps-credentials.txt"; return 1; }
  GF_TRACE="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  code="$(gf_trace_push -)"
  [ "$code" = 401 ] || { fail "a trace push without the credential answered HTTP $code, expected 401"; return 1; }
  code="$(gf_trace_push "$bad")"
  [ "$code" = 401 ] || { fail "a trace push with a wrong password answered HTTP $code, expected 401"; return 1; }
  code="$(gf_trace_push "$lk")"
  [ "$code" = 401 ] || { fail "a trace push with the Loki password answered HTTP $code, expected 401"; return 1; }
  code="$(gf_trace_push "$tk")"
  [ "$code" = 200 ] || { fail "a trace push with the generated credential answered HTTP $code, expected 200"; return 1; }
  retry 60 5 gf_trace_back || { fail "the pushed span does not come back through Grafana's Tempo data source"; return 1; }
  say "grafana: Tempo takes 250000 bytes a second on a new install, and its API is not public"
  out="$(vcmd "docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}{{range .Config.Cmd}}{{println .}}{{end}}' \$(docker ps -q --filter label=com.docker.compose.project=vps-apps-grafana --filter label=com.docker.compose.service=tempo | head -n 1)" 2>/dev/null | tr -d '\r')" || out=""
  { grep -qxF 'TEMPO_INGESTION_RATE_BYTES=250000' <<<"$out" && grep -qxF -- '-config.expand-env=true' <<<"$out"; } ||
    { fail "the Tempo container does not run with TEMPO_INGESTION_RATE_BYTES=250000 and -config.expand-env=true"; return 1; }
  for path in "/api/v2/traces/$GF_TRACE" "/api/traces/$GF_TRACE" /api/search /api/echo /status/config; do
    : >"$BODY"
    code="$(curl_t -sS -o "$(winpath "$BODY")" -w '%{http_code}' --max-time 30 "https://$HOST$path" 2>/dev/null)" || code=000
    # Tempo's /api/echo answers exactly "echo"; the other paths would carry the trace or the config.
    if grep -qF -e "$GF_TRACE" -e vps-smoke-span -e 'rate_limit_bytes' "$BODY" || [ "$(cat "$BODY")" = echo ]; then
      fail "GET $path answered HTTP $code with Tempo's data"
      return 1
    fi
  done
  for path in /v1/metrics /v1/logs /v1/traces/x /opentelemetry.proto.collector.trace.v1.TraceService/Export; do
    code="$(curl_t -sS -o /dev/null -w '%{http_code}' --max-time 30 -X POST -H 'Content-Type: application/json' \
      --data '{}' "https://$HOST$path" 2>/dev/null)" || code=000
    case "$code" in 2*) fail "POST $path answered HTTP $code: only /v1/traces takes OTLP"; return 1 ;; esac
  done
  # The VPS's own requests reach Grafana through the proxy from another address than this PC's, so
  # five wrong logins from the VPS lock only the VPS's address. The usernames are new each time, so
  # the per-username lock is never what refuses: the sixth login is refused by the address check,
  # which Grafana makes before it reads any password (pkg/services/authn/clients/password.go), so
  # the right password would be refused there too. A forged X-Real-IP or X-Forwarded-For does not
  # escape it, since the proxy sets the address. The admin then logs in from this PC. The VPS's
  # address stays locked for Grafana's 5-minute window; no later check logs in from there.
  # What it proves: once 5 wrong logins from one address are in the window, that address is refused,
  # whatever the username. Grafana counts the failures of the last 5 minutes, and a refused login
  # adds none. On a fresh server the lock comes after exactly 5 checked logins. A rerun inside the
  # window still finds the earlier run's failures, so the lock can come sooner (even at the first
  # login): that is accepted, and the PASS line says how many logins were checked. More than 5
  # checked logins without a lock fails.
  say "grafana: wrong logins lock the address they come from, a forged address does not escape, another address logs in"
  out="$(vscript "$HOST" <<'EOF' 2>/dev/null
h="$1"
tag="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
# login <n> [curl args...]: a wrong login for the new user vps-smoke-<tag>-<n>, from this server
# through the proxy; prints the body, a space and the HTTP status.
login() {
  local n="$1"
  shift
  curl -sS --max-time 30 --resolve "$h:443:127.0.0.1" -H 'Content-Type: application/json' "$@" \
    --data "{\"user\":\"vps-smoke-$tag-$n\",\"password\":\"wrong-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')\"}" \
    -w ' %{http_code}' "https://$h/login"
}
checked=0 n=0
while :; do
  n=$((n + 1))
  r="$(login "$n")"
  case "$r" in
    *'Invalid username or password'*' 401')
      checked=$((checked + 1))
      [ "$checked" -le 5 ] || { echo "a sixth wrong login from the same address was checked, not refused"; exit 1; }
      ;;
    *'Login temporarily blocked'*' 401') break ;;
    *) echo "wrong login $n answered: ${r:0:200}"; exit 1 ;;
  esac
done
r="$(login "$((n + 1))" -H 'X-Real-IP: 203.0.113.7' -H 'X-Forwarded-For: 203.0.113.7')"
case "$r" in *'Login temporarily blocked'*' 401') ;; *) echo "a login with a forged address was not refused as locked: ${r:0:200}"; exit 1 ;; esac
echo "ok $checked"
EOF
  )" || true
  out="$(tr -d '\r' <<<"$out" | tail -n 1)"
  [[ "$out" =~ ^ok\ [0-5]$ ]] || { fail "the per-address login lock: $out"; return 1; }
  [ "$out" = "ok 5" ] ||
    NOTE="${NOTE:+$NOTE; }the VPS's address was still locked from an earlier run: refused after ${out#ok } checked wrong logins, not 5"
  code="$(gf_get admin "$GF_PW" /api/user)"
  if [ "$code" != 200 ] && grep -q 'login-attempt.blocked' "$BODY"; then
    fail "this PC's address is locked in Grafana by earlier runs of this check (their Loki probes count as wrong logins): wait 5 minutes and run it again"
    return 1
  fi
  [ "$code" = 200 ] || { fail "the admin from this PC was refused (HTTP $code) while only the VPS's address is locked: $(head -c 200 "$BODY")"; return 1; }
  rm -f "$lk" "$tk" "$bad" "$GF_PW"
  say "grafana: Grafana, Loki, Tempo and Prometheus are not reachable from outside, and listen on loopback only"
  for p in 3000 3100 3200 4317 4318 9090 9091 9100; do
    if tcp_open "$IP" "$p"; then
      fail "port $p answers from outside"
      return 1
    fi
  done
  out="$(vcmd "ss -ltnH '( sport = :3000 or sport = :3100 or sport = :3200 or sport = :4317 or sport = :4318 or sport = :9090 or sport = :9091 or sport = :9100 )' | awk '{print \$4}'" 2>/dev/null | tr -d '\r')"
  for a in $out; do
    case "$a" in 127.0.0.1:*) ;; *) fail "$a listens beyond loopback"; return 1 ;; esac
  done
}

# --- openwebui ----------------------------------------------------------------------------------

# owui_req <method> <path> [json file] [header file]: a request to https://<host><path>, with the
# JSON body from the file when one is given and the extra header line from the header file (the
# session token); the answer in BODY. Prints the HTTP status, 000 when nothing answered.
owui_req() {
  local code
  local -a extra=()
  [ -z "${3:-}" ] || extra+=(-H 'Content-Type: application/json' --data-binary "@$(winpath "$3")")
  [ -z "${4:-}" ] || extra+=(-H "@$(winpath "$4")")
  : >"$BODY"
  code="$(curl_t -sS -o "$(winpath "$BODY")" -w '%{http_code}' --max-time 30 -X "$1" "${extra[@]}" \
    "https://$HOST$2" </dev/null 2>/dev/null)" || code=000
  printf '%s' "${code:-000}"
}

# owui_ws_code <origin>: the HTTP status of a websocket handshake on Open WebUI's socket.io path
# (backend/open_webui/socket/main.py) through the proxy, sent with that Origin: 101 when the upgrade
# is accepted. The connection then stays open, so curl ends at its time limit; the status is what
# counts. The handshake nonce is 16 random bytes in base64, as RFC 6455 asks, made for each call.
owui_ws_code() {
  local out nonce
  nonce="$(head -c 16 /dev/urandom | base64)"
  out="$(curl -sS -o /dev/null -w '%{http_code}' --http1.1 --max-time 8 -H 'Connection: Upgrade' \
    -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H "Sec-WebSocket-Key: $nonce" \
    -H "Origin: $1" "https://$HOST/ws/socket.io/?EIO=4&transport=websocket" 2>/dev/null)" || true
  printf '%s' "${out:0:3}"
}

check_21_openwebui() {
  local pwf="$TMP/app.pw" req="$TMP/owui.json" bad="$TMP/bad.pw" tok="$TMP/owui.hdr" code out a
  [ "$APP" = openwebui ] || { fail "needs --app openwebui"; return 1; }
  ensure_ready || return 1
  say "openwebui: the config offers no onboarding and says sign-up is off"
  code="$(owui_req GET /api/config)"
  { [ "$code" = 200 ] && jq -e '(has("onboarding") | not) and .features.enable_signup == false' "$BODY" >/dev/null 2>&1; } ||
    { fail "GET /api/config answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  say "openwebui: a sign-up is refused"
  # The address is not one: an open sign-up would refuse it too, so this never makes an account.
  printf '{"name":"vps-smoke","email":"vps-smoke-check","password":""}' >"$req"
  code="$(owui_req POST /api/v1/auths/signup "$req")"
  [ "$code" = 403 ] || { fail "POST /api/v1/auths/signup answered HTTP $code, expected 403: $(head -c 200 "$BODY")"; return 1; }
  say "openwebui: the admin logs in with the owner email, and the session works"
  app_pw_file "$pwf"
  jq -cn --arg e "$OWNER_EMAIL" --rawfile p "$(winpath "$pwf")" '{email: $e, password: $p}' >"$req"
  rm -f "$pwf"
  code="$(owui_req POST /api/v1/auths/signin "$req")"
  rm -f "$req"
  { [ "$code" = 200 ] && jq -e --arg e "$OWNER_EMAIL" '.role == "admin" and .email == $e' "$BODY" >/dev/null 2>&1; } ||
    { fail "POST /api/v1/auths/signin as $OWNER_EMAIL answered HTTP $code"; return 1; }
  printf 'Authorization: Bearer %s\n' "$(jq -r .token "$BODY")" >"$tok"
  code="$(owui_req GET /api/v1/auths/ "" "$tok")"
  { [ "$code" = 200 ] && jq -e --arg e "$OWNER_EMAIL" '.role == "admin" and .email == $e' "$BODY" >/dev/null 2>&1; } ||
    { rm -f "$tok"; fail "GET /api/v1/auths/ with the session answered HTTP $code"; return 1; }
  # Neither the dead Ollama default nor a keyless OpenAI connection is on at install (admin only).
  say "openwebui: the Ollama and OpenAI connections start off"
  code="$(owui_req GET /ollama/config "" "$tok")"
  { [ "$code" = 200 ] && jq -e '.ENABLE_OLLAMA_API == false' "$BODY" >/dev/null 2>&1; } ||
    { rm -f "$tok"; fail "GET /ollama/config answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  code="$(owui_req GET /openai/config "" "$tok")"
  rm -f "$tok"
  { [ "$code" = 200 ] && jq -e '.ENABLE_OPENAI_API == false' "$BODY" >/dev/null 2>&1; } ||
    { fail "GET /openai/config answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  say "openwebui: a wrong password is refused"
  printf 'wrong-%s' "$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')" >"$bad"
  jq -cn --arg e "$OWNER_EMAIL" --rawfile p "$(winpath "$bad")" '{email: $e, password: $p}' >"$req"
  rm -f "$bad"
  code="$(owui_req POST /api/v1/auths/signin "$req")"
  rm -f "$req"
  [ "$code" = 400 ] || { fail "POST /api/v1/auths/signin with a wrong password answered HTTP $code, expected 400"; return 1; }
  say "openwebui: the websocket upgrades through the proxy for its own origin, and not for another"
  out="$(owui_ws_code "https://$HOST")"
  [ "$out" = 101 ] || { fail "the websocket handshake with Origin https://$HOST answered HTTP $out, expected 101"; return 1; }
  out="$(owui_ws_code "https://vps-smoke.example.com")"
  [ "$out" != 101 ] || { fail "the websocket handshake with a foreign Origin was accepted"; return 1; }
  say "openwebui: Open WebUI is not reachable from outside, and listens on loopback only"
  if tcp_open "$IP" 8080; then
    fail "port 8080 answers from outside"
    return 1
  fi
  [ "$PROBE_BROKEN" = no ] || { fail "the probe host gave no answer over ssh, so port 8080 was not really tested"; return 1; }
  out="$(vcmd "ss -ltnH '( sport = :8080 )' | awk '{print \$4}'" 2>/dev/null | tr -d '\r')"
  for a in $out; do
    case "$a" in 127.0.0.1:*) ;; *) fail "$a listens beyond loopback"; return 1 ;; esac
  done
}

# --- qdrant -------------------------------------------------------------------------------------

# qd_req <method> <path> [header file] [json]: a request to https://<host><path>, with the api-key
# header line from the header file when one is given and the JSON body when given; the answer in
# BODY. Prints the HTTP status, 000 when nothing answered.
qd_req() {
  local code
  local -a extra=()
  [ -z "${3:-}" ] || extra+=(-H "@$(winpath "$3")")
  [ -z "${4:-}" ] || extra+=(-H 'Content-Type: application/json' --data "$4")
  : >"$BODY"
  code="$(curl_t -sS -o "$(winpath "$BODY")" -w '%{http_code}' --max-time 30 -X "$1" "${extra[@]}" \
    "https://$HOST$2" </dev/null 2>/dev/null)" || code=000
  printf '%s' "${code:-000}"
}

# qdrant_page_settled: the server page, logged in, shows the new key's outcome, done or failed (the
# page is then in BODY).
qdrant_page_settled() {
  [ "$(page_get /_server/)" = 200 ] && grep -qE 'class="state-(done|failed)"' "$BODY"
}

check_22_qdrant() {
  local keyhdr="$TMP/qd.hdr" bad="$TMP/qd-bad.hdr" pwhdr="$TMP/qd-pw.hdr" keyfile="$TMP/qd.key" key new code out p a csrf head
  [ "$APP" = qdrant ] || { fail "needs --app qdrant"; return 1; }
  ensure_ready || return 1
  # The key is always the generated one from /root/vps-apps-credentials.txt (64 hex characters): the
  # install password must not open Qdrant. It goes to curl from a header file in the private temp dir.
  key="$(vcmd 'sed -n "s/^API key: //p" /root/vps-apps-credentials.txt 2>/dev/null | head -n 1' 2>/dev/null | tr -d '\r\n')" || key=""
  [[ "$key" =~ ^[0-9a-f]{64}$ ]] || { fail "no generated API key (64 hex characters) in /root/vps-apps-credentials.txt"; return 1; }
  [ "$key" != "$PW" ] || { fail "the API key is the install password"; return 1; }
  printf 'api-key: %s\n' "$key" >"$keyhdr"
  printf '%s' "$key" >"$keyfile"
  key=""
  printf 'api-key: wrong-%s\n' "$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')" >"$bad"
  printf 'api-key: %s\n' "$PW" >"$pwhdr"
  say "qdrant: the API refuses a request without the key, with a wrong one, or with the install password"
  code="$(qd_req GET /collections)"
  [ "$code" = 401 ] || { fail "GET /collections without a key answered HTTP $code, expected 401"; return 1; }
  code="$(qd_req GET /collections "$bad")"
  rm -f "$bad"
  [ "$code" = 401 ] || { fail "GET /collections with a wrong key answered HTTP $code, expected 401"; return 1; }
  code="$(qd_req GET /collections "$pwhdr")"
  rm -f "$pwhdr"
  [ "$code" = 401 ] || { fail "GET /collections with the install password as the key answered HTTP $code, expected 401"; return 1; }
  say "qdrant: with the key, a test collection is made, read and dropped"
  code="$(qd_req GET /collections "$keyhdr")"
  { [ "$code" = 200 ] && jq -e '.status == "ok"' "$BODY" >/dev/null 2>&1; } ||
    { fail "GET /collections with the key answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  code="$(qd_req PUT /collections/vps-smoke "$keyhdr" '{"vectors":{"size":4,"distance":"Dot"}}')"
  { [ "$code" = 200 ] && jq -e '.result == true' "$BODY" >/dev/null 2>&1; } ||
    { fail "PUT /collections/vps-smoke answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  code="$(qd_req GET /collections/vps-smoke "$keyhdr")"
  [ "$code" = 200 ] || { fail "GET /collections/vps-smoke answered HTTP $code"; return 1; }
  code="$(qd_req DELETE /collections/vps-smoke "$keyhdr")"
  { [ "$code" = 200 ] && jq -e '.result == true' "$BODY" >/dev/null 2>&1; } ||
    { fail "DELETE /collections/vps-smoke answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  say "qdrant: the dashboard page loads"
  out="$(curl_t -fsSL --max-time 30 "https://$HOST/dashboard/" 2>/dev/null)" || out=""
  grep -qi '<html' <<<"$out" || { fail "https://$HOST/dashboard/ is not a page"; return 1; }
  say "qdrant: / sends a browser that opens it to the server page, and an API client still gets Qdrant's version"
  head="$(curl_t -sS -o /dev/null -D - --max-time 15 -H 'Sec-Fetch-Mode: navigate' -H 'Accept: text/html,application/xhtml+xml' "https://$HOST/" 2>/dev/null)" || head=""
  { [[ "$head" =~ ^HTTP/[0-9.]+\ 302 ]] && grep -qi '^location: /_server/'$'\r''\?$' <<<"$head"; } ||
    { fail "GET / as a browser navigation (Sec-Fetch-Mode: navigate) is not a 302 to /_server/: $(head -n 1 <<<"$head")"; return 1; }
  grep -qi '^vary:.*sec-fetch-mode' <<<"$head" || { fail "the redirect at / does not carry Vary: Sec-Fetch-Mode"; return 1; }
  out="$(curl_t -fsS --max-time 15 "https://$HOST/" 2>/dev/null)" || out=""
  jq -e '.version | strings | length > 0' <<<"$out" >/dev/null 2>&1 || { fail "GET / without text/html is not Qdrant's version: $(head -c 200 <<<"$out")"; return 1; }
  # Java's default Accept header names text/html: an API client that sends it still gets Qdrant.
  out="$(curl_t -fsS --max-time 15 -H 'Accept: text/html, image/gif, image/jpeg, *; q=.2, */*; q=.2' "https://$HOST/" 2>/dev/null)" || out=""
  jq -e '.version | strings | length > 0' <<<"$out" >/dev/null 2>&1 || { fail "GET / with Java's default Accept header is not Qdrant's version"; return 1; }
  out="$(curl_t -fsS --max-time 15 -H 'Accept: application/json' "https://$HOST/" 2>/dev/null)" || out=""
  jq -e '.version | strings | length > 0' <<<"$out" >/dev/null 2>&1 || { fail "GET / with Accept: application/json is not Qdrant's version"; return 1; }
  check_page_login || return 1
  say "qdrant: the server page shows the API key that works, the address and the examples"
  code="$(page_get /_server/)"
  [ "$code" = 200 ] || { fail "GET /_server/ logged in answered HTTP $code"; return 1; }
  grep -qF -f "$keyfile" "$BODY" || { fail "the server page does not show the API key in force"; return 1; }
  grep -qF "<code>https://$HOST:443</code>" "$BODY" || { fail "the server page does not show the REST address"; return 1; }
  [ "$(grep -oF -f "$keyfile" "$BODY" | wc -l)" -eq 1 ] || { fail "the server page shows the key more than once (in an example?)"; return 1; }
  grep -qF '$QDRANT_API_KEY' "$BODY" || { fail "the server page's examples do not read QDRANT_API_KEY"; return 1; }
  say "qdrant: Make a new API key: the new key opens, the old one is refused"
  csrf="$(page_csrf)"
  code="$(page_post /_server/new-key "$csrf" "https://$HOST")"
  { [ "$code" = 200 ] && grep -qF 'action="/_server/new-key/confirm"' "$BODY"; } ||
    { fail "Make a new API key answered HTTP $code without the confirmation"; return 1; }
  code="$(page_post /_server/new-key "$csrf" "https://evil.example.com")"
  [ "$code" = 403 ] || { fail "a new-key form from another origin answered HTTP $code, expected 403"; return 1; }
  code="$(page_post /_server/new-key/confirm "$csrf" "https://$HOST")"
  [ "$code" = 303 ] || { fail "the confirmation answered HTTP $code, expected 303"; return 1; }
  if ! retry 420 10 qdrant_page_settled || ! grep -qF 'class="state-done"' "$BODY"; then
    fail "the server page does not show the new key in force: $(sed -n 's/.*class="state-[a-z]*"><p>\([^<]*\)<.*/\1/p' "$BODY" | head -n 1)"
    return 1
  fi
  new="$(sed -n 's/.*<code id="api-key">\([0-9a-f]\{64\}\)<\/code>.*/\1/p' "$BODY" | head -n 1)"
  [[ "$new" =~ ^[0-9a-f]{64}$ ]] || { fail "the server page shows no key after the new one"; return 1; }
  grep -qxF "$new" "$keyfile" && { fail "the key did not change"; return 1; }
  code="$(qd_req GET /collections "$keyhdr")"
  [ "$code" = 401 ] || { fail "the old key answered HTTP $code after the new one, expected 401"; return 1; }
  printf 'api-key: %s\n' "$new" >"$keyhdr"
  code="$(qd_req GET /collections "$keyhdr")"
  [ "$code" = 200 ] || { fail "the new key answered HTTP $code, expected 200"; return 1; }
  out="$(vcmd 'sed -n "s/^API key: //p" /root/vps-apps-credentials.txt | head -n 1' 2>/dev/null | tr -d '\r\n')" || out=""
  [ "$out" = "$new" ] || { fail "the credentials file does not hold the new key"; return 1; }
  new="" out=""
  rm -f "$keyhdr" "$keyfile"
  say "qdrant: REST, gRPC and the page are not reachable from outside, and nothing listens beyond loopback"
  for p in 6333 6334; do
    if tcp_open "$IP" "$p"; then
      fail "port $p answers from outside"
      return 1
    fi
  done
  [ "$PROBE_BROKEN" = no ] || { fail "the probe host gave no answer over ssh, so 6333, 6334 and 8080 were not really tested"; return 1; }
  out="$(vcmd "ss -ltnH '( sport = :6333 or sport = :6334 )' | awk '{print \$4}'" 2>/dev/null | tr -d '\r')"
  for a in $out; do
    case "$a" in 127.0.0.1:*) ;; *) fail "$a listens beyond loopback"; return 1 ;; esac
  done
}

# --- postgresql ---------------------------------------------------------------------------------

# Where check 23's psql runs (pg_setup): "runner", in a container on this machine, over the
# internet as a customer's client connects; or "server", in a one-off container on the server over
# ssh, on the host network, so it reaches PostgreSQL from the server's own address (the second best:
# the firewall is not on that path, so check 23 also probes 5432 from here). Both run psql from the
# PostgreSQL image the server's .env pins, which has no CA bundle of its own: the runner's mounts
# this machine's (PG_CA), the server's the server's.
PG_VIA="" PG_IMAGE="" PG_CA="$TMP/pg-ca.crt" PG_CA_FROM="" PG_IN="$TMP/pg.in"

# pg_ca_bundle: this machine's CA bundle, the one its clients trust: E2E_CA_BUNDLE when set (it must
# exist), else the first of the usual places on Linux, macOS and Git Bash that exists.
pg_ca_bundle() {
  local f
  if [ -n "${E2E_CA_BUNDLE:-}" ]; then
    [ -s "$E2E_CA_BUNDLE" ] || return 1
    printf '%s' "$E2E_CA_BUNDLE"
    return 0
  fi
  for f in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/cert.pem \
    /mingw64/etc/ssl/certs/ca-bundle.crt /usr/ssl/certs/ca-bundle.crt; do
    [ -s "$f" ] && { printf '%s' "$f"; return 0; }
  done
  return 1
}

# pg_setup: PG_IMAGE from the server's .env, and PG_VIA: E2E_PSQL (runner or server) when set, else
# runner when Docker answers on this machine and can pull the image, else server.
pg_setup() {
  local want="${E2E_PSQL:-}" ca
  PG_IMAGE="$(vcmd "sed -n 's/^POSTGRES_IMAGE=//p' /opt/vps-apps-data/postgresql/.env | head -n 1" 2>/dev/null | tr -d '\r\n')" || PG_IMAGE=""
  [[ "$PG_IMAGE" =~ ^[a-z0-9][a-z0-9./_-]*@sha256:[0-9a-f]{64}$ ]] ||
    { fail "the server's .env pins no PostgreSQL image by digest ('$PG_IMAGE')"; return 1; }
  case "$want" in
    "" | runner | server) ;;
    *) fail "E2E_PSQL must be runner or server"; return 1 ;;
  esac
  if [ -z "$want" ]; then
    want=server
    if command -v docker >/dev/null 2>&1 && timeout 30 docker info >/dev/null 2>&1; then want=runner; fi
  fi
  if [ "$want" = runner ]; then
    if ! ca="$(pg_ca_bundle)"; then
      [ -z "${E2E_PSQL:-}" ] || { fail "no CA bundle on this machine for psql: set E2E_CA_BUNDLE"; return 1; }
      want=server
    elif ! { cp "$ca" "$PG_CA" && chmod 644 "$PG_CA"; }; then
      fail "cannot copy the CA bundle $ca"
      return 1
    else
      PG_CA_FROM="$ca"
      say "postgresql: pulling $PG_IMAGE here for psql"
      if ! timeout 900 docker pull -q "$PG_IMAGE" >/dev/null 2>&1; then
        [ -z "${E2E_PSQL:-}" ] || { fail "docker pull $PG_IMAGE failed on this machine"; return 1; }
        want=server
      fi
    fi
  fi
  PG_VIA="$want"
}

# pg_psql <sslmode> <user> <password file, or - for none> <sql>: psql as <user> in the database app
# on <host>:5432 (hostaddr the server's IP, so no DNS answer decides where it goes), the certificate
# checked against the CA bundle as sslmode says, never prompting, the SQL on stdin, one row per line.
# Prints psql's output and errors; returns psql's exit code. The password reaches psql as PGPASSWORD,
# passed to docker by name only: here from a subshell's environment, on the server read from ssh
# stdin by the read builtin (the SQL follows it there). It is on no command line on either side.
pg_psql() {
  local mode="$1" user="$2" pwf="$3" sql="$4" ci remote rc=0
  local -a env=()
  ci="host=$HOST hostaddr=$IP port=5432 dbname=app user=$user sslmode=$mode sslrootcert=/etc/vps-smoke/ca.crt"
  ci+=" gssencmode=disable connect_timeout=15"
  if [ "$PG_VIA" = runner ]; then
    printf '%s\n' "$sql" >"$PG_IN"
    (
      if [ "$pwf" != - ]; then
        PGPASSWORD="$(cat "$pwf")"
        export PGPASSWORD
        env=(-e PGPASSWORD)
      fi
      MSYS_NO_PATHCONV=1 timeout 120 docker run --rm -i --read-only --cap-drop ALL --security-opt no-new-privileges \
        --user 65534:65534 "${env[@]}" --mount "type=bind,source=$(winpath "$PG_CA"),target=/etc/vps-smoke/ca.crt,readonly" \
        --entrypoint psql "$PG_IMAGE" "$ci" -X -w -tA -v ON_ERROR_STOP=1 <"$PG_IN" 2>&1
    ) || rc=$?
  else
    {
      [ "$pwf" = - ] || cat "$pwf"
      printf '\n%s\n' "$sql"
    } >"$PG_IN"
    remote='IFS= read -r p || true; e=(); if [ -n "$p" ]; then export PGPASSWORD="$p"; e=(-e PGPASSWORD); fi; p=""; '
    remote+="docker run --rm -i --pull never --network host --read-only --cap-drop ALL --security-opt no-new-privileges"
    remote+=" --user 65534:65534 \"\${e[@]}\""
    remote+=" --mount type=bind,source=/etc/ssl/certs/ca-certificates.crt,target=/etc/vps-smoke/ca.crt,readonly"
    remote+=" --entrypoint psql $PG_IMAGE '$ci' -X -w -tA -v ON_ERROR_STOP=1 2>&1"
    timeout 180 "$SSH_BIN" "${SSH_OPTS[@]}" "root@$IP" "$remote" <"$PG_IN" || rc=$?
  fi
  rm -f "$PG_IN"
  return "$rc"
}

# pg_reason <output>: the first line of psql's output that names an error, else the first line.
pg_reason() {
  local line
  line="$(tr -d '\r' <<<"$1" | grep -m 1 -iE 'error|fatal')" || line="$(tr -d '\r' <<<"$1" | head -n 1)"
  printf '%s' "${line:0:300}"
}

# pg_page_password <file>: the password the page in BODY shows, into <file>. Fails without one of the
# generated shape (64 lowercase hex characters).
pg_page_password() {
  local pw
  pw="$(sed -n 's/.*<code id="password">\([0-9a-f]\{64\}\)<\/code>.*/\1/p' "$BODY" | head -n 1)"
  [[ "$pw" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s' "$pw" >"$1"
}

# pg_cred_matches <file>: the credentials file on the server holds the password in <file>, compared
# by its SHA-256, so the password itself does not come back over ssh.
pg_cred_matches() {
  local remote_sum
  remote_sum="$(vcmd 'sed -n "s/^Password: //p" /root/vps-apps-credentials.txt | head -n 1 | tr -d "\n" | sha256sum | cut -d" " -f1' 2>/dev/null | tr -d '\r\n')" || remote_sum=""
  [ -n "$remote_sum" ] && [ "$remote_sum" = "$(sha256sum <"$1" | cut -d' ' -f1)" ]
}

# postgresql_page_settled: the server page, logged in, shows the new password's outcome, done or
# failed (the page is then in BODY).
postgresql_page_settled() {
  [ "$(page_get /_server/)" = 200 ] && grep -qE 'class="state-(done|failed)"' "$BODY"
}

# PG_PROBE_SQL: who psql is, over what, on which major, the extensions in app, and a pgvector
# distance (2 between these two vectors), each on a line of its own with a name in front.
PG_PROBE_SQL="SELECT 'user=' || current_user;
SELECT 'ssl=' || ssl::text || ' ' || version FROM pg_stat_ssl WHERE pid = pg_backend_pid();
SELECT 'major=' || current_setting('server_version_num')::int / 10000;
SELECT 'ext=' || extname FROM pg_extension ORDER BY extname;
SELECT 'distance=' || ('[1,2,3]'::vector <-> '[1,2,5]'::vector);"

# pg_admin_in <password file>: admin logs in over TLS with that password, the certificate verified
# for HOST (sslmode=verify-full), and PG_PROBE_SQL says it is admin over TLS 1.2 or newer, on
# PostgreSQL 18, with the vector extension in app working. PG_TLS gets the TLS version.
PG_TLS=""
pg_admin_in() {
  local out rc=0
  out="$(pg_psql verify-full admin "$1" "$PG_PROBE_SQL")" || rc=$?
  out="$(tr -d '\r' <<<"$out")"
  [ "$rc" -eq 0 ] || { fail "admin over TLS (sslmode=verify-full) failed: $(pg_reason "$out")"; return 1; }
  grep -qx 'user=admin' <<<"$out" || { fail "psql over TLS is not admin: $(head -c 200 <<<"$out")"; return 1; }
  PG_TLS="$(sed -n 's/^ssl=true \(TLSv1\.[23]\)$/\1/p' <<<"$out" | head -n 1)"
  [ -n "$PG_TLS" ] || { fail "pg_stat_ssl does not show TLS 1.2 or newer for the session: $(grep '^ssl=' <<<"$out")"; return 1; }
  grep -qx 'major=18' <<<"$out" || { fail "the server is not PostgreSQL 18: $(grep '^major=' <<<"$out")"; return 1; }
  grep -qx 'ext=vector' <<<"$out" || { fail "SELECT extname FROM pg_extension does not list vector: $(grep '^ext=' <<<"$out" | tr '\n' ' ')"; return 1; }
  grep -qx 'distance=2' <<<"$out" || { fail "the pgvector distance is not 2: $(grep '^distance=' <<<"$out")"; return 1; }
}

# pg_refused <sslmode> <user> <password file or -> <pattern> <what>: psql fails, and its output has
# PostgreSQL's own refusal (the glob pattern). A client that never reached PostgreSQL does not count.
pg_refused() {
  local out rc=0
  out="$(pg_psql "$1" "$2" "$3" 'SELECT 1;')" || rc=$?
  out="$(tr -d '\r' <<<"$out")"
  if [ "$rc" -eq 0 ]; then
    fail "$5 got in"
    return 1
  fi
  # shellcheck disable=SC2053 # $4 is a glob pattern on purpose
  [[ "$out" == $4 ]] || { fail "$5 was not refused by PostgreSQL as expected: $(pg_reason "$out")"; return 1; }
}

# check_23_postgresql: / sends every visitor to the server page; the page's login (check_page_login);
# logged in, the page shows the server's own name, 5432, app, admin and a generated password, the
# same as the credentials file's, with a connection string that verifies the certificate and
# examples that read PGPASSWORD. Then psql (pg_psql, where pg_setup put it): admin with that password
# over verified TLS, pgvector in app; without TLS refused by the hba rules before any password;
# postgres refused over TLS; a wrong password refused. "Make a new password" asks to confirm (a form
# from another Origin answers 403), then the page shows the new password in force: it opens app over
# TLS, the old one is refused, and the credentials file holds it. On the server: rc status shows the
# certificate's date, 5432 is listed in open-ports, and neither password is in the newpass and boot
# units' journals, the containers' logs or the install log. 5432 answers from outside.
check_23_postgresql() {
  local pwf="$TMP/pg.pw" oldf="$TMP/pg-old.pw" badf="$TMP/pg-bad.pw" code head csrf r leak n
  [ "$APP" = postgresql ] || { fail "needs --app postgresql"; return 1; }
  ensure_ready || return 1
  pg_setup || return 1
  say "postgresql: psql runs $([ "$PG_VIA" = runner ] && echo "here, in a container" || echo "on the server, over ssh")"
  say "postgresql: / sends every visitor to the server page"
  head="$(curl_t -sS -o /dev/null -D - --max-time 15 "https://$HOST/" 2>/dev/null)" || head=""
  { [[ "$head" =~ ^HTTP/[0-9.]+\ 302 ]] && grep -qi '^location: /_server/'$'\r''\?$' <<<"$head"; } ||
    { fail "GET / is not a 302 to /_server/: $(head -n 1 <<<"$head")"; return 1; }
  check_page_login || return 1
  say "postgresql: the server page shows the connection details and the password"
  code="$(page_get /_server/)"
  [ "$code" = 200 ] || { fail "GET /_server/ logged in answered HTTP $code"; return 1; }
  pg_page_password "$pwf" || { fail "the server page shows no generated password (64 hex characters)"; return 1; }
  [ "$(cat "$pwf")" != "$PW" ] || { fail "the database password is the install password"; return 1; }
  grep -qF "<code id=\"host\">$HOST</code>" "$BODY" || { fail "the server page does not show the host $HOST"; return 1; }
  grep -qF '<code id="port">5432</code>' "$BODY" || { fail "the server page does not show the port 5432"; return 1; }
  grep -qF '<code id="database">app</code>' "$BODY" || { fail "the server page does not show the database app"; return 1; }
  grep -qF '<code id="user">admin</code>' "$BODY" || { fail "the server page does not show the user admin"; return 1; }
  grep -qF "@$HOST:5432/app?sslmode=verify-full&amp;sslrootcert=system" "$BODY" ||
    { fail "the server page's connection string does not verify the certificate for $HOST"; return 1; }
  if grep -qE 'sslmode=(disable|allow|prefer|require)' "$BODY"; then
    fail "the server page offers a TLS mode that does not verify the certificate"
    return 1
  fi
  grep -qF 'process.env.PGPASSWORD' "$BODY" || { fail "the server page's Node.js example does not read PGPASSWORD"; return 1; }
  # The password shows twice: on its own and in the connection string, in no example.
  n="$(grep -oF -f "$pwf" "$BODY" | wc -l | tr -d ' ')" || n=0
  [ "$n" = 2 ] || { fail "the server page shows the password $n times, expected 2 (on its own and in the connection string)"; return 1; }
  pg_cred_matches "$pwf" || { fail "the password on the page is not the one in /root/vps-apps-credentials.txt"; return 1; }
  say "postgresql: admin over TLS with the page's password, the certificate verified for $HOST; pgvector in app"
  pg_admin_in "$pwf" || return 1
  say "postgresql: refused before a password without TLS, postgres refused over TLS, a wrong password refused"
  pg_refused disable admin - '*pg_hba.conf rejects connection for host *", no encryption*' "a connection without TLS" || return 1
  pg_refused verify-full postgres - '*pg_hba.conf rejects connection for host *user "postgres"*' "the superuser postgres over TLS" || return 1
  printf '%s' "$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')" >"$badf"
  pg_refused verify-full admin "$badf" '*password authentication failed for user "admin"*' "a wrong password" || return 1
  rm -f "$badf"
  say "postgresql: Make a new password: the new one opens app over TLS, the old one is refused"
  code="$(page_get /_server/)"
  [ "$code" = 200 ] || { fail "GET /_server/ logged in answered HTTP $code"; return 1; }
  csrf="$(page_csrf)"
  code="$(page_post /_server/new-password "$csrf" "https://$HOST")"
  { [ "$code" = 200 ] && grep -qF 'action="/_server/new-password/confirm"' "$BODY"; } ||
    { fail "Make a new password answered HTTP $code without the confirmation"; return 1; }
  code="$(page_post /_server/new-password "$csrf" "https://evil.example.com")"
  [ "$code" = 403 ] || { fail "a new-password form from another origin answered HTTP $code, expected 403"; return 1; }
  code="$(page_post /_server/new-password/confirm "$csrf" "https://$HOST")"
  [ "$code" = 303 ] || { fail "the confirmation answered HTTP $code, expected 303"; return 1; }
  if ! retry 300 5 postgresql_page_settled || ! grep -qF 'class="state-done"' "$BODY"; then
    fail "the server page does not show the new password in force: $(sed -n 's/.*class="state-[a-z]*"><p>\([^<]*\)<.*/\1/p' "$BODY" | head -n 1)"
    return 1
  fi
  mv -f "$pwf" "$oldf"
  pg_page_password "$pwf" || { fail "the server page shows no password after the new one"; return 1; }
  if cmp -s "$pwf" "$oldf"; then
    fail "the password did not change"
    return 1
  fi
  pg_refused verify-full admin "$oldf" '*password authentication failed for user "admin"*' "the old password" || return 1
  pg_admin_in "$pwf" || return 1
  pg_cred_matches "$pwf" || { fail "the credentials file does not hold the new password"; return 1; }
  say "postgresql: on the server, the certificate's date in rc status, 5432 open, no password in a log"
  r="$(vscript <<'EOF'
rc status 2>&1 | grep -qE '^TLS certificate: valid until [0-9]{4}-[0-9]{2}-[0-9]{2}$' ||
  { echo "rc status does not show the certificate's date"; exit 1; }
grep -qx '5432/tcp' /etc/vps-apps/open-ports || { echo "5432/tcp is not in /etc/vps-apps/open-ports"; exit 1; }
[ "$(stat -c '%U %a' /root/vps-apps-credentials.txt)" = "root 600" ] || { echo "the credentials file is not root 0600"; exit 1; }
echo ok
EOF
  )" || { fail "on the server: $r"; return 1; }
  # Both passwords go to the server on ssh stdin, as grep's pattern file (one per line, no empty
  # line, which would match everything): on no command line there.
  { cat "$oldf"; echo; cat "$pwf"; echo; } >"$TMP/pg-leak.pat"
  rm -f "$oldf" "$pwf"
  leak="$(leak_scan "$TMP/pg-leak.pat" 'journalctl -u vps-apps-postgresql-newpass -u vps-apps-postgresql-recover -u vps-apps-postgresql-cert --no-pager || unread journalctl
logs_of vps-apps-postgresql postgres
logs_of vps-apps-postgresql page
cat /var/log/vps-apps-install.log || unread "the install log"')"
  rm -f "$TMP/pg-leak.pat"
  [ "$leak" != leak ] || { fail "a log on the server holds a database password"; return 1; }
  [ "$leak" = clean ] || { fail "the leak check could not read the logs on the server: $leak"; return 1; }
  if ! tcp_open "$IP" 5432; then
    [ "$PROBE_BROKEN" = no ] || { fail "the probe host gave no answer over ssh, so 5432 was not really tested"; return 1; }
    fail "5432 does not answer from outside"
    return 1
  fi
  if [ "$PG_VIA" = runner ]; then
    NOTE="psql from this machine, in a container, over the internet, CA bundle $PG_CA_FROM, $PG_TLS"
  else
    NOTE="psql on the server over ssh, from the server's own address (second best: no Docker client here, or E2E_PSQL=server), $PG_TLS; 5432 probed from outside"
  fi
}

# --- mariadb ------------------------------------------------------------------------------------

# Where check 25's mariadb client runs (my_setup), as check 23's psql does (pg_setup): "runner", in
# a container on this machine, over the internet as a customer's client connects; or "server", in a
# one-off container on the server over ssh, on the host network (the firewall is not on that path,
# so check 25 also probes 3306 from here). Both run the client of the MariaDB image the server's
# .env pins, with the CA bundle mounted: this machine's (PG_CA) or the server's. E2E_MARIADB=runner
# or E2E_MARIADB=server picks one.
MY_VIA="" MY_IMAGE="" MY_IN="$TMP/my.in"

my_setup() {
  local want="${E2E_MARIADB:-}" ca
  MY_IMAGE="$(vcmd "sed -n 's/^MARIADB_IMAGE=//p' /opt/vps-apps-data/mariadb/.env | head -n 1" 2>/dev/null | tr -d '\r\n')" || MY_IMAGE=""
  [[ "$MY_IMAGE" =~ ^[a-z0-9][a-z0-9./_-]*@sha256:[0-9a-f]{64}$ ]] ||
    { fail "the server's .env pins no MariaDB image by digest ('$MY_IMAGE')"; return 1; }
  case "$want" in
    "" | runner | server) ;;
    *) fail "E2E_MARIADB must be runner or server"; return 1 ;;
  esac
  if [ -z "$want" ]; then
    want=server
    if command -v docker >/dev/null 2>&1 && timeout 30 docker info >/dev/null 2>&1; then want=runner; fi
  fi
  if [ "$want" = runner ]; then
    if ! ca="$(pg_ca_bundle)"; then
      [ -z "${E2E_MARIADB:-}" ] || { fail "no CA bundle on this machine for the client: set E2E_CA_BUNDLE"; return 1; }
      want=server
    elif ! { cp "$ca" "$PG_CA" && chmod 644 "$PG_CA"; }; then
      fail "cannot copy the CA bundle $ca"
      return 1
    else
      PG_CA_FROM="$ca"
      say "mariadb: pulling $MY_IMAGE here for the client"
      if ! timeout 900 docker pull -q "$MY_IMAGE" >/dev/null 2>&1; then
        [ -z "${E2E_MARIADB:-}" ] || { fail "docker pull $MY_IMAGE failed on this machine"; return 1; }
        want=server
      fi
    fi
  fi
  MY_VIA="$want"
}

# my_client <tls|plain> <user> <password file, or - for none> <sql>: the mariadb client as <user> in
# the database app on <host>:3306 (--add-host points the name at the server's IP, so no DNS answer
# decides where it goes). tls: the certificate verified against the CA bundle and for the name
# (--ssl-verify-server-cert with --ssl-ca); plain: no TLS at all (--skip-ssl). The SQL on stdin, in
# batch mode, one row per line. Prints the client's output and errors; returns its exit code. The
# password reaches the client as MYSQL_PWD, passed to docker by name only: here from a subshell's
# environment, on the server read from ssh stdin by the read builtin (the SQL follows it there).
my_client() {
  local mode="$1" user="$2" pwf="$3" sql="$4" opts remote rc=0
  local -a env=()
  opts="--no-defaults --host=$HOST --port=3306 --protocol=tcp --user=$user --connect-timeout=15 --batch --skip-column-names"
  case "$mode" in
    tls) opts+=" --ssl-verify-server-cert --ssl-ca=/etc/vps-smoke/ca.crt" ;;
    plain) opts+=" --skip-ssl" ;;
    *) return 2 ;;
  esac
  if [ "$MY_VIA" = runner ]; then
    printf '%s\n' "$sql" >"$MY_IN"
    (
      if [ "$pwf" != - ]; then
        MYSQL_PWD="$(cat "$pwf")"
        export MYSQL_PWD
        env=(-e MYSQL_PWD)
      fi
      # shellcheck disable=SC2086 # opts is a list of plain options, split on purpose
      MSYS_NO_PATHCONV=1 timeout 120 docker run --rm -i --read-only --cap-drop ALL --security-opt no-new-privileges \
        --user 65534:65534 --add-host "$HOST:$IP" "${env[@]}" \
        --mount "type=bind,source=$(winpath "$PG_CA"),target=/etc/vps-smoke/ca.crt,readonly" \
        --entrypoint mariadb "$MY_IMAGE" $opts app <"$MY_IN" 2>&1
    ) || rc=$?
  else
    {
      [ "$pwf" = - ] || cat "$pwf"
      printf '\n%s\n' "$sql"
    } >"$MY_IN"
    remote='IFS= read -r p || true; e=(); if [ -n "$p" ]; then export MYSQL_PWD="$p"; e=(-e MYSQL_PWD); fi; p=""; '
    remote+="docker run --rm -i --pull never --network host --read-only --cap-drop ALL --security-opt no-new-privileges"
    remote+=" --user 65534:65534 --add-host $HOST:$IP \"\${e[@]}\""
    remote+=" --mount type=bind,source=/etc/ssl/certs/ca-certificates.crt,target=/etc/vps-smoke/ca.crt,readonly"
    remote+=" --entrypoint mariadb $MY_IMAGE $opts app 2>&1"
    timeout 180 "$SSH_BIN" "${SSH_OPTS[@]}" "root@$IP" "$remote" <"$MY_IN" || rc=$?
  fi
  rm -f "$MY_IN"
  return "$rc"
}

# mariadb_page_settled: the server page, logged in, shows the new password's outcome, done or failed
# (the page is then in BODY).
mariadb_page_settled() {
  [ "$(page_get /_server/)" = 200 ] && grep -qE 'class="state-(done|failed)"' "$BODY"
}

# MY_PROBE_SQL: who the client is, over what TLS version, and on which release, each on a line of
# its own with a name in front.
MY_PROBE_SQL="SELECT CONCAT('user=', CURRENT_USER());
SELECT CONCAT('tls=', VARIABLE_VALUE) FROM information_schema.SESSION_STATUS WHERE VARIABLE_NAME = 'Ssl_version';
SELECT CONCAT('version=', VERSION());"

# my_admin_in <password file>: admin logs in over TLS with that password, the certificate verified
# for HOST, and MY_PROBE_SQL says it is admin over TLS 1.2 or newer, on MariaDB 12.3. MY_TLS gets
# the TLS version.
MY_TLS=""
my_admin_in() {
  local out rc=0
  out="$(my_client tls admin "$1" "$MY_PROBE_SQL")" || rc=$?
  out="$(tr -d '\r' <<<"$out")"
  [ "$rc" -eq 0 ] || { fail "admin over TLS (--ssl-verify-server-cert) failed: $(pg_reason "$out")"; return 1; }
  grep -qx 'user=admin@%' <<<"$out" || { fail "the client over TLS is not admin: $(head -c 200 <<<"$out")"; return 1; }
  MY_TLS="$(sed -n 's/^tls=\(TLSv1\.[23]\)$/\1/p' <<<"$out" | head -n 1)"
  [ -n "$MY_TLS" ] || { fail "Ssl_version does not show TLS 1.2 or newer for the session: $(grep '^tls=' <<<"$out")"; return 1; }
  grep -q '^version=12\.3\.' <<<"$out" || { fail "the server is not MariaDB 12.3: $(grep '^version=' <<<"$out")"; return 1; }
}

# my_refused <tls|plain> <user> <password file or -> <sql> <pattern> <what>: the client fails, and
# its output has MariaDB's own refusal (the glob pattern). A client that never reached MariaDB does
# not count.
my_refused() {
  local out rc=0
  out="$(my_client "$1" "$2" "$3" "$4")" || rc=$?
  out="$(tr -d '\r' <<<"$out")"
  if [ "$rc" -eq 0 ]; then
    fail "$6 got in"
    return 1
  fi
  # shellcheck disable=SC2053 # $5 is a glob pattern on purpose
  [[ "$out" == $5 ]] || { fail "$6 was not refused by MariaDB as expected: $(pg_reason "$out")"; return 1; }
}

# check_25_mariadb: / sends every visitor to the server page; the page's login (check_page_login);
# logged in, the page shows the server's own name, 3306, app, admin and a generated password, the
# same as the credentials file's, with a connection string and examples that verify the certificate
# and its name and read MYSQL_PWD. Then the mariadb client (my_client, where my_setup put it): admin
# with that password over verified TLS on MariaDB 12.3; without TLS refused for its transport (3159)
# with no password and with the right one; root refused over TLS; a wrong password refused; admin
# refused CREATE USER, a grant on the wildcard `%` or on mysql, and any read or change of
# performance_schema. "Make a new password" asks to confirm (a form from another Origin answers
# 403), then the page shows the new password in force: it opens app over TLS, the old one is
# refused, and the credentials file holds it. On the server: rc status shows the certificate's date,
# 3306 is listed in open-ports, root@localhost is the only root and logs in by unix_socket, and
# neither password is in the units' journals, the containers' logs or the install log. 3306 answers
# from outside.
check_25_mariadb() {
  local pwf="$TMP/my.pw" oldf="$TMP/my-old.pw" badf="$TMP/my-bad.pw" code head csrf r leak n
  local denied="*ERROR 1045 (28000): Access denied for user 'admin'@*"
  local insecure="*ERROR 3159 (08004): Connections using insecure transport are prohibited while --require_secure_transport=ON.*"
  [ "$APP" = mariadb ] || { fail "needs --app mariadb"; return 1; }
  ensure_ready || return 1
  my_setup || return 1
  say "mariadb: the client runs $([ "$MY_VIA" = runner ] && echo "here, in a container" || echo "on the server, over ssh")"
  say "mariadb: / sends every visitor to the server page"
  head="$(curl_t -sS -o /dev/null -D - --max-time 15 "https://$HOST/" 2>/dev/null)" || head=""
  { [[ "$head" =~ ^HTTP/[0-9.]+\ 302 ]] && grep -qi '^location: /_server/'$'\r''\?$' <<<"$head"; } ||
    { fail "GET / is not a 302 to /_server/: $(head -n 1 <<<"$head")"; return 1; }
  check_page_login || return 1
  say "mariadb: the server page shows the connection details and the password"
  code="$(page_get /_server/)"
  [ "$code" = 200 ] || { fail "GET /_server/ logged in answered HTTP $code"; return 1; }
  pg_page_password "$pwf" || { fail "the server page shows no generated password (64 hex characters)"; return 1; }
  [ "$(cat "$pwf")" != "$PW" ] || { fail "the database password is the install password"; return 1; }
  grep -qF "<code id=\"host\">$HOST</code>" "$BODY" || { fail "the server page does not show the host $HOST"; return 1; }
  grep -qF '<code id="port">3306</code>' "$BODY" || { fail "the server page does not show the port 3306"; return 1; }
  grep -qF '<code id="database">app</code>' "$BODY" || { fail "the server page does not show the database app"; return 1; }
  grep -qF '<code id="user">admin</code>' "$BODY" || { fail "the server page does not show the user admin"; return 1; }
  grep -qF "@$HOST:3306/app?ssl-mode=VERIFY_IDENTITY" "$BODY" ||
    { fail "the server page's connection string does not verify the certificate for $HOST"; return 1; }
  if grep -qE 'ssl-mode=(DISABLED|PREFERRED|REQUIRED|VERIFY_CA)|--skip-ssl|rejectUnauthorized: false|verifyIdentity: false' "$BODY"; then
    fail "the server page offers a TLS setting that does not verify the certificate and its name"
    return 1
  fi
  grep -qF -- '--ssl-verify-server-cert --ssl-ca=' "$BODY" || { fail "the server page's mariadb example does not verify the certificate"; return 1; }
  grep -qF 'verifyIdentity: true' "$BODY" || { fail "the server page's Node.js example does not check the name"; return 1; }
  grep -qF 'process.env.MYSQL_PWD' "$BODY" || { fail "the server page's Node.js example does not read MYSQL_PWD"; return 1; }
  # The password shows twice: on its own and in the connection string, in no example.
  n="$(grep -oF -f "$pwf" "$BODY" | wc -l | tr -d ' ')" || n=0
  [ "$n" = 2 ] || { fail "the server page shows the password $n times, expected 2 (on its own and in the connection string)"; return 1; }
  pg_cred_matches "$pwf" || { fail "the password on the page is not the one in /root/vps-apps-credentials.txt"; return 1; }
  say "mariadb: admin over TLS with the page's password, the certificate verified for $HOST"
  my_admin_in "$pwf" || return 1
  say "mariadb: refused without TLS for the transport alone, root refused over TLS, a wrong password refused"
  my_refused plain admin - 'SELECT 1;' "$insecure" "a connection without TLS and without a password" || return 1
  my_refused plain admin "$pwf" 'SELECT 1;' "$insecure" "a connection without TLS with the right password" || return 1
  my_refused tls root - 'SELECT 1;' "*ERROR 1045 (28000): Access denied for user 'root'@*" "root over TLS" || return 1
  printf '%s' "$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')" >"$badf"
  my_refused tls admin "$badf" 'SELECT 1;' "$denied" "a wrong password" || return 1
  rm -f "$badf"
  say "mariadb: admin cannot make an account (that right would reach root)"
  my_refused tls admin "$pwf" "CREATE USER 'vps_smoke_probe'@'%';" '*ERROR 1227 (42000)*CREATE USER*' "CREATE USER as admin" || return 1
  say "mariadb: admin cannot pass on its wildcard grant, nor grant on mysql"
  my_refused tls admin "$pwf" "GRANT SELECT ON \`%\`.* TO 'admin'@'%';" '*ERROR 1044 (42000)*' "a grant on the wildcard as admin" || return 1
  my_refused tls admin "$pwf" "GRANT SELECT ON \`mysql\`.* TO 'admin'@'%';" '*ERROR 1044 (42000)*' "a grant on mysql as admin" || return 1
  say "mariadb: admin cannot read or change performance_schema"
  my_refused tls admin "$pwf" 'SELECT COUNT(*) FROM performance_schema.setup_actors;' '*ERROR 1142 (42000)*' "a SELECT on performance_schema as admin" || return 1
  my_refused tls admin "$pwf" "UPDATE performance_schema.setup_actors SET ENABLED = 'YES';" '*ERROR 1142 (42000)*' "an UPDATE on performance_schema as admin" || return 1
  my_refused tls admin "$pwf" 'DELETE FROM performance_schema.setup_actors;' '*ERROR 1142 (42000)*' "a DELETE on performance_schema as admin" || return 1
  my_refused tls admin "$pwf" 'DROP TABLE performance_schema.setup_actors;' '*ERROR 1142 (42000)*' "a DROP TABLE on performance_schema as admin" || return 1
  my_refused tls admin "$pwf" 'DROP DATABASE performance_schema;' '*ERROR 1044 (42000)*' "a DROP DATABASE of performance_schema as admin" || return 1
  say "mariadb: Make a new password: the new one opens app over TLS, the old one is refused"
  code="$(page_get /_server/)"
  [ "$code" = 200 ] || { fail "GET /_server/ logged in answered HTTP $code"; return 1; }
  csrf="$(page_csrf)"
  code="$(page_post /_server/new-password "$csrf" "https://$HOST")"
  { [ "$code" = 200 ] && grep -qF 'action="/_server/new-password/confirm"' "$BODY"; } ||
    { fail "Make a new password answered HTTP $code without the confirmation"; return 1; }
  code="$(page_post /_server/new-password "$csrf" "https://evil.example.com")"
  [ "$code" = 403 ] || { fail "a new-password form from another origin answered HTTP $code, expected 403"; return 1; }
  code="$(page_post /_server/new-password/confirm "$csrf" "https://$HOST")"
  [ "$code" = 303 ] || { fail "the confirmation answered HTTP $code, expected 303"; return 1; }
  if ! retry 300 5 mariadb_page_settled || ! grep -qF 'class="state-done"' "$BODY"; then
    fail "the server page does not show the new password in force: $(sed -n 's/.*class="state-[a-z]*"><p>\([^<]*\)<.*/\1/p' "$BODY" | head -n 1)"
    return 1
  fi
  mv -f "$pwf" "$oldf"
  pg_page_password "$pwf" || { fail "the server page shows no password after the new one"; return 1; }
  if cmp -s "$pwf" "$oldf"; then
    fail "the password did not change"
    return 1
  fi
  my_refused tls admin "$oldf" 'SELECT 1;' "$denied" "the old password" || return 1
  my_admin_in "$pwf" || return 1
  pg_cred_matches "$pwf" || { fail "the credentials file does not hold the new password"; return 1; }
  say "mariadb: on the server, the certificate's date in rc status, 3306 open, root by the socket only, no password in a log"
  r="$(vscript <<'EOF'
rc status 2>&1 | grep -qE '^TLS certificate: valid until [0-9]{4}-[0-9]{2}-[0-9]{2}$' ||
  { echo "rc status does not show the certificate's date"; exit 1; }
grep -qx '3306/tcp' /etc/vps-apps/open-ports || { echo "3306/tcp is not in /etc/vps-apps/open-ports"; exit 1; }
[ "$(stat -c '%U %a' /root/vps-apps-credentials.txt)" = "root 600" ] || { echo "the credentials file is not root 0600"; exit 1; }
# The same expression as app.sh's mariadb_root_accounts_sql: + when an account takes two plugins
# or more. First proved on three probe accounts, made and dropped here (localhost only, passwords
# no client can send): one moved back to unix_socket alone, whose auth_or is left as [{}], and one
# each with two and three plugins.
plugins="IF(IFNULL(JSON_LENGTH(priv, '$.auth_or'), 0) > 1, '+', '')"
probe="$(rc mariadb --batch --skip-column-names </dev/null 2>&1 -e "SET SESSION sql_log_bin = 0;
DROP USER IF EXISTS 'vps_smoke_or1'@'localhost', 'vps_smoke_or2'@'localhost', 'vps_smoke_or3'@'localhost';
CREATE USER 'vps_smoke_or1'@'localhost' IDENTIFIED VIA mysql_native_password USING 'invalid' OR unix_socket;
ALTER USER 'vps_smoke_or1'@'localhost' IDENTIFIED VIA unix_socket;
CREATE USER 'vps_smoke_or2'@'localhost' IDENTIFIED VIA mysql_native_password USING 'invalid' OR unix_socket;
CREATE USER 'vps_smoke_or3'@'localhost' IDENTIFIED VIA mysql_native_password USING 'invalid' OR unix_socket OR mysql_native_password USING 'invalid';
SELECT CONCAT(user, '@', host, '=', JSON_VALUE(priv, '$.plugin'), $plugins) FROM mysql.global_priv WHERE user LIKE 'vps\_smoke\_or_' ORDER BY user;
DROP USER 'vps_smoke_or1'@'localhost', 'vps_smoke_or2'@'localhost', 'vps_smoke_or3'@'localhost';")" ||
  { echo "rc mariadb failed on the probe accounts: $(head -c 200 <<<"$probe")"; exit 1; }
[ "$probe" = "$(printf '%s\n' 'vps_smoke_or1@localhost=unix_socket' 'vps_smoke_or2@localhost=mysql_native_password+' 'vps_smoke_or3@localhost=mysql_native_password+')" ] ||
  { echo "the root check's plugin test reads the probe accounts wrong: $(paste -sd' ' <<<"$probe" | head -c 300)"; exit 1; }
roots="$(rc mariadb --batch --skip-column-names -e "SELECT CONCAT(user, '@', host, '=', JSON_VALUE(priv, '$.plugin'), $plugins) FROM mysql.global_priv WHERE user = 'root'" </dev/null 2>&1)" ||
  { echo "rc mariadb failed: $(head -c 200 <<<"$roots")"; exit 1; }
[ "$roots" = 'root@localhost=unix_socket' ] || { echo "root is not root@localhost by unix_socket alone: $(head -c 200 <<<"$roots")"; exit 1; }
echo ok
EOF
  )" || { fail "on the server: $r"; return 1; }
  # Both passwords go to the server on ssh stdin, as grep's pattern file (one per line, no empty
  # line, which would match everything): on no command line there.
  { cat "$oldf"; echo; cat "$pwf"; echo; } >"$TMP/my-leak.pat"
  rm -f "$oldf" "$pwf"
  leak="$(leak_scan "$TMP/my-leak.pat" 'journalctl -u vps-apps-mariadb-newpass -u vps-apps-mariadb-recover -u vps-apps-mariadb-cert --no-pager || unread journalctl
logs_of vps-apps-mariadb mariadb
logs_of vps-apps-mariadb page
cat /var/log/vps-apps-install.log || unread "the install log"')"
  rm -f "$TMP/my-leak.pat"
  [ "$leak" != leak ] || { fail "a log on the server holds a database password"; return 1; }
  [ "$leak" = clean ] || { fail "the leak check could not read the logs on the server: $leak"; return 1; }
  if ! tcp_open "$IP" 3306; then
    [ "$PROBE_BROKEN" = no ] || { fail "the probe host gave no answer over ssh, so 3306 was not really tested"; return 1; }
    fail "3306 does not answer from outside"
    return 1
  fi
  if [ "$MY_VIA" = runner ]; then
    NOTE="the mariadb client from this machine, in a container, over the internet, CA bundle $PG_CA_FROM, $MY_TLS"
  else
    NOTE="the mariadb client on the server over ssh, from the server's own address (second best: no Docker client here, or E2E_MARIADB=server), $MY_TLS; 3306 probed from outside"
  fi
}

# --- valkey -------------------------------------------------------------------------------------

# Where check 26's valkey-cli runs (vk_setup), as check 25's mariadb client does (my_setup):
# "runner", in a container on this machine, over the internet as a customer's client connects; or
# "server", in a one-off container on the server over ssh, on the host network (the firewall is not
# on that path, so check 26 also probes 6379 from here). Both run valkey-cli from the Valkey image
# the server's .env pins, under timeout, with the CA bundle mounted: this machine's (PG_CA) or the
# server's. E2E_VALKEY=runner or E2E_VALKEY=server picks one.
VK_VIA="" VK_IMAGE="" VK_IN="$TMP/vk.in"

vk_setup() {
  local want="${E2E_VALKEY:-}" ca
  VK_IMAGE="$(vcmd "sed -n 's/^VALKEY_IMAGE=//p' /opt/vps-apps-data/valkey/.env | head -n 1" 2>/dev/null | tr -d '\r\n')" || VK_IMAGE=""
  [[ "$VK_IMAGE" =~ ^[a-z0-9][a-z0-9./_-]*@sha256:[0-9a-f]{64}$ ]] ||
    { fail "the server's .env pins no Valkey image by digest ('$VK_IMAGE')"; return 1; }
  case "$want" in
    "" | runner | server) ;;
    *) fail "E2E_VALKEY must be runner or server"; return 1 ;;
  esac
  if [ -z "$want" ]; then
    want=server
    if command -v docker >/dev/null 2>&1 && timeout 30 docker info >/dev/null 2>&1; then want=runner; fi
  fi
  if [ "$want" = runner ]; then
    if ! ca="$(pg_ca_bundle)"; then
      [ -z "${E2E_VALKEY:-}" ] || { fail "no CA bundle on this machine for valkey-cli: set E2E_CA_BUNDLE"; return 1; }
      want=server
    elif ! { cp "$ca" "$PG_CA" && chmod 644 "$PG_CA"; }; then
      fail "cannot copy the CA bundle $ca"
      return 1
    else
      PG_CA_FROM="$ca"
      say "valkey: pulling $VK_IMAGE here for valkey-cli"
      if ! timeout 900 docker pull -q "$VK_IMAGE" >/dev/null 2>&1; then
        [ -z "${E2E_VALKEY:-}" ] || { fail "docker pull $VK_IMAGE failed on this machine"; return 1; }
        want=server
      fi
    fi
  fi
  VK_VIA="$want"
}

# vk_cli <tls|plain> <user, or - for none> <password file, or - for none> <command...>: valkey-cli to
# <host>:6379 (--add-host points the name at the server's IP, so no DNS answer decides where it goes),
# running the command, with -e so an (error) reply or a refused login exits non-zero, under timeout
# in its container. tls: TLS with the certificate verified against the CA bundle (valkey-cli checks
# the chain, not the name: vk_name_verified checks that); plain: no TLS at all. Prints the client's
# output and errors; returns its exit code. The password reaches valkey-cli as REDISCLI_AUTH, passed
# to docker by name only: here from a subshell's environment, on the server read from ssh stdin by
# the read builtin. On the server each argument is quoted with printf %q.
vk_cli() {
  local mode="$1" user="$2" pwf="$3" remote a q="" rc=0
  local -a opts=(-h "$HOST" -p 6379) env=()
  shift 3
  case "$mode" in
    tls) opts+=(--tls --cacert /etc/vps-smoke/ca.crt --sni "$HOST") ;;
    plain) ;;
    *) return 2 ;;
  esac
  [ "$user" = - ] || opts+=(--user "$user")
  opts+=(-e)
  if [ "$VK_VIA" = runner ]; then
    (
      if [ "$pwf" != - ]; then
        REDISCLI_AUTH="$(cat "$pwf")"
        export REDISCLI_AUTH
        env=(-e REDISCLI_AUTH)
      fi
      MSYS_NO_PATHCONV=1 timeout 120 docker run --rm --read-only --cap-drop ALL --security-opt no-new-privileges \
        --user 65534:65534 --add-host "$HOST:$IP" "${env[@]}" \
        --mount "type=bind,source=$(winpath "$PG_CA"),target=/etc/vps-smoke/ca.crt,readonly" \
        --entrypoint timeout "$VK_IMAGE" 60 valkey-cli "${opts[@]}" "$@" </dev/null 2>&1
    ) || rc=$?
  else
    { [ "$pwf" = - ] || cat "$pwf"; printf '\n'; } >"$VK_IN"
    for a in "${opts[@]}" "$@"; do q+=" $(printf '%q' "$a")"; done
    remote='IFS= read -r p || true; e=(); if [ -n "$p" ]; then export REDISCLI_AUTH="$p"; e=(-e REDISCLI_AUTH); fi; p=""; '
    remote+="docker run --rm --pull never --network host --read-only --cap-drop ALL --security-opt no-new-privileges"
    remote+=" --user 65534:65534 --add-host $HOST:$IP \"\${e[@]}\""
    remote+=" --mount type=bind,source=/etc/ssl/certs/ca-certificates.crt,target=/etc/vps-smoke/ca.crt,readonly"
    remote+=" --entrypoint timeout $VK_IMAGE 60 valkey-cli$q </dev/null 2>&1"
    timeout 180 "$SSH_BIN" "${SSH_OPTS[@]}" "root@$IP" "$remote" <"$VK_IN" || rc=$?
  fi
  rm -f "$VK_IN"
  return "$rc"
}

# vk_name_verified: the certificate Valkey serves on the server's address verifies against a CA
# bundle and is for HOST, checked by openssl (valkey-cli checks no name): here with this machine's
# bundle when valkey-cli runs here and openssl is installed, else on the server with the server's.
# Nothing secret is sent: the handshake alone.
vk_name_verified() {
  local out
  if [ "$VK_VIA" = runner ] && command -v openssl >/dev/null 2>&1; then
    out="$(timeout 30 openssl s_client -connect "$IP:6379" -servername "$HOST" -verify_hostname "$HOST" \
      -verify_return_error -CAfile "$PG_CA" </dev/null 2>&1)" || true
  else
    out="$(vcmd "timeout 30 openssl s_client -connect $IP:6379 -servername $HOST -verify_hostname $HOST -verify_return_error -CAfile /etc/ssl/certs/ca-certificates.crt </dev/null 2>&1")" || true
  fi
  grep -q 'Verify return code: 0 (ok)' <<<"$out" ||
    { fail "the certificate on $IP:6379 does not verify for $HOST: $(tr -d '\r' <<<"$out" | grep -m 1 -iE 'verify|error' | head -c 200)"; return 1; }
}

# vk_app_in <password file>: app logs in over TLS with that password and INFO server says Valkey 9.
# VK_VERSION gets the version.
VK_VERSION=""
vk_app_in() {
  local out rc=0
  out="$(vk_cli tls app "$1" INFO server)" || rc=$?
  out="$(tr -d '\r' <<<"$out")"
  [ "$rc" -eq 0 ] || { fail "app over TLS failed: $(pg_reason "$out")"; return 1; }
  VK_VERSION="$(sed -n 's/^valkey_version:\(9\.[0-9.]*\)$/\1/p' <<<"$out" | head -n 1)"
  [ -n "$VK_VERSION" ] || { fail "the server is not Valkey 9: $(grep -m 1 '^valkey_version:' <<<"$out")"; return 1; }
}

# vk_ping <password file>: app over TLS gets PONG.
vk_ping() {
  [ "$(vk_cli tls app "$1" PING 2>/dev/null | tr -d '\r')" = PONG ]
}

# vk_refused <tls|plain> <user or -> <password file or -> <pattern> <what> <command...>: valkey-cli
# fails, and its output has Valkey's own refusal (the glob pattern). A client that never reached
# Valkey does not count.
vk_refused() {
  local mode="$1" user="$2" pwf="$3" pat="$4" what="$5" out rc=0
  shift 5
  out="$(vk_cli "$mode" "$user" "$pwf" "$@")" || rc=$?
  out="$(tr -d '\r' <<<"$out")"
  [ "$rc" -ne 0 ] || { fail "$what got an answer: $(head -c 200 <<<"$out")"; return 1; }
  # shellcheck disable=SC2053 # the pattern is a glob on purpose
  [[ "$out" == $pat ]] || { fail "$what was not refused by Valkey as expected: $(pg_reason "$out")"; return 1; }
}

# vk_plain_closed <user or -> <password file or -> <what>: a valkey-cli PING without TLS reaches
# Valkey's TLS port and is closed by it: the connection reset, closed by the server, or an I/O error
# on it, as a client sees it, which depends on the network path between them (through Docker Desktop
# on a PC it was a close, and once an I/O error). A connection that never reached a listener
# (refused, timed out) proves nothing and fails, and so does any answer.
vk_plain_closed() {
  local out rc=0
  out="$(vk_cli plain "$1" "$2" PING)" || rc=$?
  out="$(tr -d '\r' <<<"$out")"
  [ "$rc" -ne 0 ] || { fail "$3 got an answer: $(head -c 200 <<<"$out")"; return 1; }
  if [[ "$out" == *"Connection refused"* || "$out" == *"timed out"* ]] ||
    [[ "$out" != *"Connection reset by peer"* && "$out" != *"Server closed the connection"* && "$out" != *"I/O error"* ]]; then
    fail "$3 was not closed by Valkey: $(pg_reason "$out")"
    return 1
  fi
}

# valkey_page_settled: the server page, logged in, shows the new password's outcome, done or failed
# (the page is then in BODY).
valkey_page_settled() {
  [ "$(page_get /_server/)" = 200 ] && grep -qE 'class="state-(done|failed)"' "$BODY"
}

# check_26_valkey: / sends every visitor to the server page; the page's login (check_page_login);
# logged in, the page shows the server's own name, 6379, app and a generated password, the same as
# the credentials file's, with a rediss:// URL and examples that verify the certificate and read
# VALKEY_PASSWORD. Then valkey-cli (vk_cli, where vk_setup put it): the certificate on 6379 is for
# the name; app with that password over TLS on Valkey 9; without TLS the connection is closed, with
# no password and with a throwaway one (never a real password in clear text); a client that does not
# log in, the default user and a wrong password are refused; app is refused CONFIG SET, ACL, CLIENT
# PAUSE, SCRIPT DEBUG, REPLICAOF and MODULE; an EVAL runs; a key survives rc restart, after which the
# page is logged in to again (rc restart ends its sessions). "Make a new password" asks to confirm (a
# form from another Origin answers 403), then the page shows the new password in force: it logs in over TLS, the old one is
# refused, and the credentials file holds it. On the server: rc status shows the certificate's date
# and the memory limit with noeviction, 6379 is listed in open-ports, rc valkey answers PONG and
# exits non-zero on a refused command, and neither password is in the units' journals, the
# containers' logs or the install log. 6379 answers from outside.
check_26_valkey() {
  local pwf="$TMP/vk.pw" oldf="$TMP/vk-old.pw" badf="$TMP/vk-bad.pw" code head csrf r leak n c out val
  [ "$APP" = valkey ] || { fail "needs --app valkey"; return 1; }
  ensure_ready || return 1
  vk_setup || return 1
  say "valkey: valkey-cli runs $([ "$VK_VIA" = runner ] && echo "here, in a container" || echo "on the server, over ssh")"
  say "valkey: / sends every visitor to the server page"
  head="$(curl_t -sS -o /dev/null -D - --max-time 15 "https://$HOST/" 2>/dev/null)" || head=""
  { [[ "$head" =~ ^HTTP/[0-9.]+\ 302 ]] && grep -qi '^location: /_server/'$'\r''\?$' <<<"$head"; } ||
    { fail "GET / is not a 302 to /_server/: $(head -n 1 <<<"$head")"; return 1; }
  check_page_login || return 1
  say "valkey: the server page shows the connection details and the password"
  code="$(page_get /_server/)"
  [ "$code" = 200 ] || { fail "GET /_server/ logged in answered HTTP $code"; return 1; }
  pg_page_password "$pwf" || { fail "the server page shows no generated password (64 hex characters)"; return 1; }
  [ "$(cat "$pwf")" != "$PW" ] || { fail "the Valkey password is the install password"; return 1; }
  grep -qF "<code id=\"host\">$HOST</code>" "$BODY" || { fail "the server page does not show the host $HOST"; return 1; }
  grep -qF '<code id="port">6379</code>' "$BODY" || { fail "the server page does not show the port 6379"; return 1; }
  grep -qF '<code id="user">app</code>' "$BODY" || { fail "the server page does not show the user app"; return 1; }
  { grep -qF 'rediss://app:' "$BODY" && grep -qF "@$HOST:6379</pre>" "$BODY"; } ||
    { fail "the server page's URL is not rediss://app:...@$HOST:6379"; return 1; }
  if grep -qF 'redis://' "$BODY"; then
    fail "the server page offers a URL without TLS"
    return 1
  fi
  grep -qF -- "--tls -h $HOST -p 6379 --user app" "$BODY" || { fail "the server page's valkey-cli example does not use TLS as app"; return 1; }
  grep -qF "servername: '$HOST'" "$BODY" || { fail "the server page's Node.js examples do not check the name"; return 1; }
  grep -qF 'ssl_check_hostname=True' "$BODY" || { fail "the server page's Python example does not check the name"; return 1; }
  grep -qF 'process.env.VALKEY_PASSWORD' "$BODY" || { fail "the server page's Node.js examples do not read VALKEY_PASSWORD"; return 1; }
  # The password shows twice: on its own and in the URL, in no example.
  n="$(grep -oF -f "$pwf" "$BODY" | wc -l | tr -d ' ')" || n=0
  [ "$n" = 2 ] || { fail "the server page shows the password $n times, expected 2 (on its own and in the URL)"; return 1; }
  pg_cred_matches "$pwf" || { fail "the password on the page is not the one in /root/vps-apps-credentials.txt"; return 1; }
  say "valkey: the certificate on 6379 is for $HOST; app over TLS with the page's password, on Valkey 9"
  vk_name_verified || return 1
  vk_app_in "$pwf" || return 1
  say "valkey: without TLS closed, no login, the default user and a wrong password refused"
  # The plain probes send no real password: a client without TLS speaks first, in clear text.
  printf '%s' "$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')" >"$badf"
  vk_plain_closed - - "a connection without TLS and without a password" || return 1
  vk_plain_closed app "$badf" "a connection without TLS with a throwaway password" || return 1
  vk_refused tls - - '*NOAUTH Authentication required*' "a client that does not log in" PING || return 1
  vk_refused tls default "$pwf" '*WRONGPASS*' "the default user with app's password" PING || return 1
  vk_refused tls app "$badf" '*WRONGPASS*' "a wrong password" PING || return 1
  rm -f "$badf"
  say "valkey: app is refused the commands that take the server over"
  for c in 'CONFIG SET maxmemory-policy allkeys-lru' 'ACL LIST' 'CLIENT PAUSE 1' 'SCRIPT DEBUG NO' 'REPLICAOF NO ONE' 'MODULE LIST'; do
    # shellcheck disable=SC2086 # one word per argument
    vk_refused tls app "$pwf" '*NOPERM*' "$c as app" $c || return 1
  done
  say "valkey: an EVAL runs (BullMQ's scripts), and a key survives rc restart"
  val="$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  out="$(vk_cli tls app "$pwf" EVAL "redis.call('SET', KEYS[1], ARGV[1]); return redis.call('GET', KEYS[1])" 1 vps-smoke:kept "$val" 2>&1 | tr -d '\r')" || true
  [ "$out" = "$val" ] || { fail "EVAL as app did not set and read the key: $(pg_reason "$out")"; return 1; }
  vcmd_t 900 'rc restart' >&2 2>&1 || { fail "rc restart failed"; return 1; }
  retry 180 5 vk_ping "$pwf" || { fail "app does not get PONG over TLS after rc restart"; return 1; }
  out="$(vk_cli tls app "$pwf" GET vps-smoke:kept 2>&1 | tr -d '\r')" || true
  [ "$out" = "$val" ] || { fail "the key did not survive rc restart: $(pg_reason "$out")"; return 1; }
  vk_cli tls app "$pwf" DEL vps-smoke:kept >/dev/null 2>&1 || true
  # The page keeps its sessions in memory, so rc restart ended the one from before: log in again.
  retry 30 2 page_logged_in || { fail "the root password does not log in to the server page again after rc restart"; return 1; }
  say "valkey: Make a new password: the new one logs in over TLS, the old one is refused"
  code="$(page_get /_server/)"
  [ "$code" = 200 ] || { fail "GET /_server/ logged in answered HTTP $code"; return 1; }
  csrf="$(page_csrf)"
  code="$(page_post /_server/new-password "$csrf" "https://$HOST")"
  { [ "$code" = 200 ] && grep -qF 'action="/_server/new-password/confirm"' "$BODY"; } ||
    { fail "Make a new password answered HTTP $code without the confirmation"; return 1; }
  code="$(page_post /_server/new-password "$csrf" "https://evil.example.com")"
  [ "$code" = 403 ] || { fail "a new-password form from another origin answered HTTP $code, expected 403"; return 1; }
  code="$(page_post /_server/new-password/confirm "$csrf" "https://$HOST")"
  [ "$code" = 303 ] || { fail "the confirmation answered HTTP $code, expected 303"; return 1; }
  if ! retry 300 5 valkey_page_settled || ! grep -qF 'class="state-done"' "$BODY" || grep -qF 'did not pass' "$BODY"; then
    fail "the server page does not show the new password in force and proved: $(sed -n 's/.*class="state-[a-z]*"><p>\([^<]*\)<.*/\1/p' "$BODY" | head -n 1)"
    return 1
  fi
  mv -f "$pwf" "$oldf"
  pg_page_password "$pwf" || { fail "the server page shows no password after the new one"; return 1; }
  if cmp -s "$pwf" "$oldf"; then
    fail "the password did not change"
    return 1
  fi
  vk_refused tls app "$oldf" '*WRONGPASS*' "the old password" PING || return 1
  vk_app_in "$pwf" || return 1
  pg_cred_matches "$pwf" || { fail "the credentials file does not hold the new password"; return 1; }
  say "valkey: on the server, rc status, 6379 open, rc valkey, no password in a log"
  r="$(vscript <<'EOF'
st="$(rc status 2>&1)"
grep -qE '^TLS certificate: valid until [0-9]{4}-[0-9]{2}-[0-9]{2}$' <<<"$st" || { echo "rc status does not show the certificate's date"; exit 1; }
grep -qE '^Memory limit: [0-9]+mb, eviction policy: noeviction ' <<<"$st" || { echo "rc status does not show the memory limit with noeviction"; exit 1; }
grep -qx '6379/tcp' /etc/vps-apps/open-ports || { echo "6379/tcp is not in /etc/vps-apps/open-ports"; exit 1; }
[ "$(stat -c '%U %a' /root/vps-apps-credentials.txt)" = "root 600" ] || { echo "the credentials file is not root 0600"; exit 1; }
[ "$(rc valkey PING </dev/null 2>&1 | tr -d '\r')" = PONG ] || { echo "rc valkey PING does not answer PONG"; exit 1; }
if rc valkey CONFIG SET maxmemory-policy allkeys-lru </dev/null >/dev/null 2>&1; then echo "rc valkey exits 0 on a refused command"; exit 1; fi
echo ok
EOF
  )" || { fail "on the server: $r"; return 1; }
  # Both passwords go to the server on ssh stdin, as grep's pattern file (one per line, no empty
  # line, which would match everything): on no command line there.
  { cat "$oldf"; echo; cat "$pwf"; echo; } >"$TMP/vk-leak.pat"
  rm -f "$oldf" "$pwf"
  leak="$(leak_scan "$TMP/vk-leak.pat" 'journalctl -u vps-apps-valkey-newpass -u vps-apps-valkey-recover -u vps-apps-valkey-cert --no-pager || unread journalctl
logs_of vps-apps-valkey valkey
logs_of vps-apps-valkey page
cat /var/log/vps-apps-install.log || unread "the install log"')"
  rm -f "$TMP/vk-leak.pat"
  [ "$leak" != leak ] || { fail "a log on the server holds a Valkey password"; return 1; }
  [ "$leak" = clean ] || { fail "the leak check could not read the logs on the server: $leak"; return 1; }
  if ! tcp_open "$IP" 6379; then
    [ "$PROBE_BROKEN" = no ] || { fail "the probe host gave no answer over ssh, so 6379 was not really tested"; return 1; }
    fail "6379 does not answer from outside"
    return 1
  fi
  if [ "$VK_VIA" = runner ]; then
    NOTE="valkey-cli from this machine, in a container, over the internet, CA bundle $PG_CA_FROM, Valkey $VK_VERSION"
  else
    NOTE="valkey-cli on the server over ssh, from the server's own address (second best: no Docker client here, or E2E_VALKEY=server), Valkey $VK_VERSION; 6379 probed from outside"
  fi
}

# --- ghrunner and glrunner -----------------------------------------------------------------------

# check_runner <app>: check 19 (ghrunner) or 20 (glrunner). The page's login (check_page_login: the
# root password, the lockout, the password check on the server); the login opens the page, with the
# status and one form carrying the session's CSRF value. A form
# without that value, or from another origin, is refused, and so is a personal access token, and
# none of them queues a request. On the server: the register path unit watching the inbox, the
# inbox the page user's and the work directory root's on a tmpfs, the page container read-only, as
# the page user, without the Docker socket and without a published port; for ghrunner the runner
# installed (2.x) and its unit enabled only once registered, for glrunner the gitlab-runner
# container running without a published port. With E2E_RUNNER_URL and E2E_RUNNER_TOKEN_FILE, it
# then registers from the page and waits for the page to show the runner registered, with the
# token in no line of the register unit's journal.
check_runner() {
  local app="$1" title addr tok="$TMP/runner.token" code csrf r leak
  [ "$APP" = "$app" ] || { fail "needs --app $app"; return 1; }
  ensure_ready || return 1
  case "$app" in
    ghrunner) title="GitHub Actions runner" addr=https://github.com/octocat/hello-world ;;
    glrunner) title="GitLab Runner" addr=https://gitlab.com ;;
  esac
  check_page_login || return 1
  say "$app: the login opens the page, with the status and the form"
  code="$(runner_get)"
  { [ "$code" = 200 ] && grep -qF "<h1>$title</h1>" "$BODY" && grep -qF '<h2>Status</h2>' "$BODY"; } ||
    { fail "GET / logged in answered HTTP $code without the $title page: $(head -c 200 "$BODY")"; return 1; }
  csrf="$(page_csrf)"
  [ -n "$csrf" ] || { fail "the page has no CSRF value in its form"; return 1; }
  say "$app: forms without the CSRF value, from another origin or with a personal token queue nothing"
  printf 'not-a-token' >"$tok"
  code="$(runner_post "" "https://$HOST" "$addr" "$tok")"
  [ "$code" = 403 ] || { fail "a form without the CSRF value answered HTTP $code, expected 403"; return 1; }
  code="$(runner_post "$csrf" "https://evil.example.com" "$addr" "$tok")"
  [ "$code" = 403 ] || { fail "a form from another origin answered HTTP $code, expected 403"; return 1; }
  case "$app" in
    ghrunner) printf 'ghp_%s' "$(od -An -N18 -tx1 /dev/urandom | tr -d ' \n')" >"$tok" ;;
    glrunner) printf 'glpat-%s' "$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')" >"$tok" ;;
  esac
  code="$(runner_post "$csrf" "https://$HOST" "$addr" "$tok")"
  { [ "$code" = 400 ] && grep -qF 'This is a personal access token' "$BODY"; } ||
    { fail "a personal access token answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  if grep -qF -f "$tok" "$BODY"; then
    fail "the page echoed the token it refused"
    return 1
  fi
  rm -f "$tok"
  vcmd "test ! -e /run/vps-apps-$app/inbox/request" >/dev/null 2>&1 || { fail "a refused form left a request in the inbox"; return 1; }
  say "$app: the register unit, the inbox and the page container on the server"
  r="$(vscript "$app" <<'EOF'
app="$1"
systemctl is-enabled --quiet "vps-apps-$app-register.path" || { echo "the register path unit is not enabled"; exit 1; }
systemctl is-active --quiet "vps-apps-$app-register.path" || { echo "the register path unit is not active"; exit 1; }
[ "$(stat -f -c %T /run)" = tmpfs ] || { echo "/run is not a tmpfs"; exit 1; }
[ "$(stat -c '%U %a' "/run/vps-apps-$app/inbox")" = "vps-apps-page 700" ] || { echo "inbox owner or mode"; exit 1; }
[ "$(stat -c '%U %a' "/run/vps-apps-$app/work")" = "root 700" ] || { echo "work directory owner or mode"; exit 1; }
c="$(docker ps -q --filter "label=com.docker.compose.project=vps-apps-$app" --filter label=com.docker.compose.service=page | head -n 1)"
[ -n "$c" ] || { echo "no page container"; exit 1; }
[ "$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$c")" = true ] || { echo "the page's root filesystem is writable"; exit 1; }
[ "$(docker inspect -f '{{.Config.User}}' "$c")" = "$(id -u vps-apps-page):$(id -g vps-apps-page)" ] || { echo "the page does not run as vps-apps-page"; exit 1; }
if docker inspect -f '{{range .Mounts}}{{println .Source}}{{end}}' "$c" | grep -q 'docker\.sock'; then
  echo "the page has the Docker socket"
  exit 1
fi
[ -z "$(docker port "$c")" ] || { echo "the page publishes a port"; exit 1; }
case "$app" in
  ghrunner)
    id -nG ghrunner | tr ' ' '\n' | grep -qx docker || { echo "ghrunner is not in the docker group"; exit 1; }
    v="$(HOME=/home/ghrunner setpriv --reuid=ghrunner --regid=ghrunner --init-groups -- \
      /home/ghrunner/actions-runner/bin/Runner.Listener --version </dev/null 2>/dev/null)"
    [[ "$v" =~ ^2\.[0-9]+\.[0-9]+ ]] || { echo "Runner.Listener --version says '$v'"; exit 1; }
    if [ -f /home/ghrunner/actions-runner/.runner ]; then
      systemctl is-active --quiet vps-apps-ghrunner || { echo "the registered runner is not running"; exit 1; }
    elif systemctl is-enabled --quiet vps-apps-ghrunner; then
      echo "the runner's unit is enabled before a registration"
      exit 1
    fi
    ;;
  glrunner)
    g="$(docker ps -q --filter label=com.docker.compose.project=vps-apps-glrunner --filter label=com.docker.compose.service=gitlab-runner | head -n 1)"
    [ -n "$g" ] || { echo "no gitlab-runner container"; exit 1; }
    [ -z "$(docker port "$g")" ] || { echo "gitlab-runner publishes a port"; exit 1; }
    docker exec "$g" gitlab-runner --version </dev/null >/dev/null 2>&1 || { echo "gitlab-runner --version fails"; exit 1; }
    ;;
esac
echo ok
EOF
  )" || { fail "on the server: $r"; return 1; }
  if [ -z "${E2E_RUNNER_URL:-}" ] || [ -z "${E2E_RUNNER_TOKEN_FILE:-}" ]; then
    NOTE="${NOTE:+$NOTE; }registration not exercised: set E2E_RUNNER_URL and E2E_RUNNER_TOKEN_FILE for it"
    return 0
  fi
  say "$app: registering with $E2E_RUNNER_URL from the page"
  tr -d '\r\n' <"$E2E_RUNNER_TOKEN_FILE" >"$tok"
  code="$(runner_post "$csrf" "https://$HOST" "$E2E_RUNNER_URL" "$tok")"
  [ "$code" = 303 ] || { rm -f "$tok"; fail "the form answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  if ! retry 600 10 runner_state_settled || ! grep -qF 'class="state-registered"' "$BODY"; then
    rm -f "$tok"
    fail "the page does not show the runner registered: $(sed -n 's/.*<h2>Status<\/h2><p>\([^<]*\)<.*/\1/p' "$BODY" | head -n 1)"
    return 1
  fi
  # The token goes to the server on ssh stdin, as grep's pattern file: on no command line there.
  leak="$(leak_scan "$tok" "journalctl -u vps-apps-$app-register --no-pager || unread 'journalctl -u vps-apps-$app-register'")"
  rm -f "$tok"
  [ "$leak" != leak ] || { fail "the register unit's journal holds the token"; return 1; }
  [ "$leak" = clean ] || { fail "the leak check could not read the register unit's journal: $leak"; return 1; }
  NOTE="${NOTE:+$NOTE; }registered with $E2E_RUNNER_URL: remove the runner there when done"
}

check_19_ghrunner() { check_runner ghrunner; }
check_20_glrunner() { check_runner glrunner; }

# --- coolify -------------------------------------------------------------------------------------

# cl_req <method> <path> [curl args...]: a request to Coolify's dashboard on https://<host><path> with
# the cookie jar, the answer in BODY. Prints "<HTTP code> <redirect URL>", 000 when nothing answered.
cl_req() {
  local method="$1" path="$2" out
  shift 2
  : >"$BODY"
  out="$(curl_t -sS -o "$(winpath "$BODY")" -w '%{http_code} %{redirect_url}' --max-time 30 -X "$method" \
    -b "$(winpath "$JAR")" -c "$(winpath "$JAR")" "$@" "https://$HOST$path" </dev/null 2>/dev/null)" || out=000
  printf '%s' "${out:-000}"
}

# cl_token: the CSRF value of the form in BODY.
cl_token() {
  sed -n 's/.*name="_token" value="\([^"]*\)".*/\1/p' "$BODY" | head -n 1
}

# cl_login <password file>: a fresh session, then the login form posted with the owner email and the
# password, read by curl from the file. Prints the answer as cl_req does.
cl_login() {
  local tok
  rm -f "$JAR"
  cl_req GET /login >/dev/null
  tok="$(cl_token)"
  cl_req POST /login --data-urlencode "_token=$tok" --data-urlencode "email=$OWNER_EMAIL" \
    --data-urlencode "password@$(winpath "$1")"
}

# cl_proxies_ok: Coolify's proxy and the status server run and the base proxy does not; REASON says
# what is wrong.
cl_proxies_ok() {
  local names
  names="$(vcmd "docker ps --format '{{.Names}}'" 2>/dev/null | tr -d '\r')"
  grep -qx coolify-proxy <<<"$names" || { REASON="coolify-proxy is not running"; return 1; }
  grep -qx 'vps-apps-coolify-status-1' <<<"$names" || { REASON="the status server is not running"; return 1; }
  [ -z "$(vcmd "docker ps -q --filter label=com.docker.compose.project=vps-apps-proxy" 2>/dev/null | tr -d '\r\n')" ] ||
    { REASON="the base proxy runs next to Coolify's"; return 1; }
}

# cl_dashboard_opens: with the session in JAR, the dashboard answers 200, or sends the owner to the
# onboarding page Coolify shows after the first login (on the same name) and that page answers 200;
# REASON says what is wrong.
cl_dashboard_opens() {
  local out
  out="$(cl_req GET /)"
  case "$out" in
    "200 "*) return 0 ;;
    "302 https://$HOST/onboarding") ;;
    *) REASON="the dashboard answered '$out' after the login"; return 1 ;;
  esac
  out="$(cl_req GET /onboarding)"
  [ "${out%% *}" = 200 ] || { REASON="Coolify's onboarding page answered '$out' after the login"; return 1; }
}

# cl_login_works: the owner email still logs in through HTTPS and the dashboard opens.
cl_login_works() {
  local pwf="$TMP/app.pw" out
  app_pw_file "$pwf"
  out="$(cl_login "$pwf")"
  rm -f "$pwf"
  case "$out" in
    "302 https://$HOST"*) ;;
    *) REASON="the login as $OWNER_EMAIL answered '$out'"; return 1 ;;
  esac
  cl_dashboard_opens || { rm -f "$JAR"; return 1; }
  rm -f "$JAR"
}

check_24_coolify() {
  local pwf="$TMP/app.pw" bad="$TMP/bad.pw" pat="$TMP/cl-leak.pat" out tok p r leak
  [ "$APP" = coolify ] || { fail "needs --app coolify"; return 1; }
  ensure_ready || return 1
  detect_targets || return 1
  rm -f "$JAR"
  say "coolify: the dashboard's login page answers over HTTPS on the server's name"
  out="$(cl_req GET /login)"
  { [ "${out%% *}" = 200 ] && grep -qF 'name="password"' "$BODY"; } ||
    { fail "GET https://$HOST/login answered '$out' without the login form"; return 1; }
  tok="$(cl_token)"
  [ -n "$tok" ] || { fail "the login page has no CSRF value"; return 1; }
  say "coolify: the registration page sends a visitor to the login page"
  out="$(cl_req GET /register)"
  case "$out" in
    "302 "*/login) ;;
    *) fail "GET /register answered '$out', expected a redirect to /login"; return 1 ;;
  esac
  say "coolify: a registration post is refused"
  # The address is not one: an open sign-up would refuse it too, so this never makes an account.
  out="$(cl_req POST /register --data-urlencode "_token=$tok" --data-urlencode "name=vps-smoke" \
    --data-urlencode "email=vps-smoke-check" --data-urlencode "password=not-a-password" \
    --data-urlencode "password_confirmation=not-a-password")"
  [ "${out%% *}" = 403 ] || { fail "POST /register answered '$out', expected 403"; return 1; }
  say "coolify: a wrong password is refused"
  printf 'Wrong-%s!' "$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')" >"$bad"
  out="$(cl_login "$bad")"
  rm -f "$bad"
  case "$out" in
    "302 "*/login) ;;
    *) fail "a login with a wrong password answered '$out', expected a redirect back to /login"; return 1 ;;
  esac
  say "coolify: the owner email logs in through HTTPS, and the dashboard opens"
  app_pw_file "$pwf"
  out="$(cl_login "$pwf")"
  # The password that logs in and the one the install was given (they differ when the install had to
  # generate one) are what the leak scan looks for, one per line.
  { cat "$pwf"; echo; [ "$(cat "$pwf")" = "$PW" ] || printf '%s\n' "$PW"; } >"$pat"
  rm -f "$pwf"
  case "$out" in
    "302 "*/login | "302 "*/login\?*) fail "the login as $OWNER_EMAIL was refused"; return 1 ;;
    "302 https://$HOST"*) ;;
    *) fail "the login as $OWNER_EMAIL answered '$out'"; return 1 ;;
  esac
  cl_dashboard_opens || { rm -f "$pat"; fail "$REASON"; return 1; }
  rm -f "$JAR"
  say "coolify: 8000, 6001, 6002 and 8080 are closed from outside, on ${TARGETS[*]}"
  # Positive control: 22 answers on every target, so a closed answer means the firewall.
  reachable 22 || { rm -f "$pat"; fail "control failed: $REASON"; return 1; }
  for p in 8000 6001 6002 8080; do
    unreachable "$p" || { rm -f "$pat"; fail "$REASON"; return 1; }
  done
  say "coolify: no password in the install log, the app's files, Coolify's .env, install and upgrade logs, or Coolify's log"
  leak="$(leak_scan "$pat" 'cat /var/log/vps-apps-install.log || unread "the install log"
find /opt/vps-apps-data/coolify -type f -exec cat {} + || unread /opt/vps-apps-data/coolify
for f in /data/coolify/source/.env* /data/coolify/source/installation-*.log /data/coolify/source/upgrade-*.log; do
  [ -e "$f" ] || continue
  cat "$f" || unread "$f"
done
docker logs coolify || unread "docker logs coolify"')"
  rm -f "$pat"
  [ "$leak" != leak ] || { fail "a file or log on the server holds the admin password"; return 1; }
  [ "$leak" = clean ] || { fail "the leak check could not read the files on the server: $leak"; return 1; }
  say "coolify: on the server, the credentials file, Coolify's SSH key, Docker's address pools and the firewall"
  r="$(vscript <<'EOF'
c=/root/vps-apps-credentials.txt
[ ! -e "$c" ] || [ "$(stat -c '%U %a' "$c")" = "root 600" ] || { echo "$c is not root 0600"; exit 1; }
pub="$(docker exec coolify php artisan tinker --execute 'echo "VA:".\App\Models\Server::find(0)?->privateKey?->getPublicKey().PHP_EOL;' 2>/dev/null | tr -d '\r' | sed -n 's/^VA://p' | tail -n 1 | awk 'NF >= 2 {print $1" "$2}')"
[ -n "$pub" ] || { echo "cannot read Coolify's SSH key"; exit 1; }
k="$(grep -F " $pub" /root/.ssh/authorized_keys)" || { echo "no Coolify key in authorized_keys"; exit 1; }
o='from="127.0.0.0/8,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,fc00::/7",no-agent-forwarding,no-port-forwarding,no-X11-forwarding '
while IFS= read -r l; do
  [ "${l#"$o"}" != "$l" ] || { echo "Coolify's key is not limited: ${l%% *}"; exit 1; }
done <<<"$k"
s="$(docker exec coolify php artisan tinker --execute 'echo "VA:".trim(instant_remote_process(["echo vps-smoke-ssh"], \App\Models\Server::findOrFail(0))).PHP_EOL;' 2>&1 | tr -d '\r' | sed -n 's/^VA://p' | tail -n 1)"
[ "$s" = vps-smoke-ssh ] || { echo "Coolify cannot run a command on this server over SSH with its limited key"; exit 1; }
jq -e '."default-address-pools" == [{"base":"172.16.0.0/12","size":24},{"base":"192.168.0.0/16","size":24}]' /etc/docker/daemon.json >/dev/null ||
  { echo "Docker's address pools are not the ones the install sets"; exit 1; }
n="$(docker network inspect coolify -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}')" || { echo "no coolify network"; exit 1; }
for sub in $n; do
  case "$sub" in
    172.1[6-9].* | 172.2[0-9].* | 172.3[01].* | 192.168.* | f[cd]*) ;;
    *) echo "Coolify's network $sub is outside the ranges Coolify's key accepts"; exit 1 ;;
  esac
done
iptables -w -S DOCKER-USER | grep -qE '^-A DOCKER-USER -i [^ ]+ -j DROP$' || { echo "DOCKER-USER has no drop rule"; exit 1; }
if [ -e /etc/vps-apps/docker-user.v6 ]; then
  ip6tables -w -S DOCKER-USER | grep -qE '^-A DOCKER-USER -i [^ ]+ -j DROP$' || { echo "the IPv6 DOCKER-USER has no drop rule"; exit 1; }
fi
echo ok
EOF
  )" || { fail "on the server: $r"; return 1; }
  say "coolify: Coolify's proxy serves 80 and 443, the base proxy is stopped, rc status lists Coolify"
  cl_proxies_ok || { fail "$REASON"; return 1; }
  out="$(vcmd 'rc status' 2>&1 | tr -d '\r')" || { fail "rc status failed: $out"; return 1; }
  { grep -q "^Coolify 4\." <<<"$out" && grep -q 'coolify-db' <<<"$out"; } ||
    { fail "rc status does not name Coolify's version and containers"; return 1; }
  NOTE="$(grep -m1 '^Coolify ' <<<"$out")"
  say "coolify: rc restart, then Coolify's proxy still serves, the base proxy stays stopped, and the login works"
  out="$(vcmd_t 600 'rc restart' 2>&1 | tr -d '\r')" || { fail "rc restart failed: $(tail -n 5 <<<"$out")"; return 1; }
  cl_proxies_ok || { fail "after rc restart: $REASON"; return 1; }
  retry 120 5 cl_login_works || { fail "after rc restart: $REASON"; return 1; }
  say "coolify: rc update, then the same"
  out="$(vcmd_t 1800 'rc update' 2>&1 | tr -d '\r')" || { fail "rc update failed: $(tail -n 5 <<<"$out")"; return 1; }
  cl_proxies_ok || { fail "after rc update: $REASON"; return 1; }
  retry 300 5 cl_login_works || { fail "after rc update: $REASON"; return 1; }
  out="$(vcmd 'rc status' 2>&1 | tr -d '\r')" || { fail "rc status failed after rc update: $out"; return 1; }
  NOTE="$(grep -m1 '^Coolify ' <<<"$out"), after rc restart and rc update"
}

# --- nodejs ------------------------------------------------------------------------------------

# nscript: the script on stdin, run by bash as node in a login shell (as the customer's own
# SSH session: /etc/profile.d applies), over SSH with the same key as root: the install copied root's
# keys to node.
nscript() { timeout 600 "$SSH_BIN" "${SSH_OPTS[@]}" "node@$IP" "bash -l -s"; }

# nj_app_sum: a checksum of every file under /home/node/app (node_modules aside), from the server.
nj_app_sum() {
  vcmd 'cd /home/node/app && find . -path ./node_modules -prune -o -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum' |
    tr -d '\r\n'
}

# nj_served <text>: https://$HOST/ shows the text over a valid certificate, and 3000 stays closed to
# every target.
nj_served() {
  retry 300 5 https_has "https://$HOST/" "$1" || { REASON="https://$HOST/ does not show '$1'"; return 1; }
  unreachable 3000
}

check_27_nodejs() {
  local r out major pm2v before after
  [ "$APP" = nodejs ] || { fail "needs --app nodejs"; return 1; }
  ensure_ready || return 1
  detect_targets || { fail "$REASON"; return 1; }
  major="$(sed -n 's/^VA_NODEJS_MAJOR=//p' "$ROOT/apps/nodejs/app.sh")"
  pm2v="$(sed -n 's/^VA_NODEJS_PM2_VERSION=//p' "$ROOT/apps/nodejs/app.sh")"
  say "nodejs: the starter over HTTPS, 3000 closed from outside"
  nj_served 'Your Node.js server is ready' || { fail "$REASON"; return 1; }

  say "nodejs: Node.js $major, PM2 $pm2v, the user node, PM2's unit and the firewall rule on the server"
  r="$(vscript "$major" "$pm2v" <<'EOF' 2>&1
major="$1" pm2v="$2"
v="$(node --version)"
[[ "$v" =~ ^v$major\. ]] || { echo "node is $v, not of the major $major"; exit 1; }
grep -qxF "NODE_MAJOR=$major" /opt/vps-apps-data/nodejs/.env || { echo "the .env does not record the major"; exit 1; }
grep -qxF 'Signed-By: /etc/apt/keyrings/nodesource.asc' /etc/apt/sources.list.d/nodesource.sources || { echo "the apt source is not signed-by"; exit 1; }
apt-cache policy nodejs | grep -qF "deb.nodesource.com/node_$major.x" || { echo "nodejs does not come from NodeSource's node_$major.x"; exit 1; }
[ "$(jq -r .version "$(npm root --global)/pm2/package.json")" = "$pm2v" ] || { echo "PM2 is not at $pm2v"; exit 1; }
command -v git >/dev/null || { echo "git is not installed"; exit 1; }
[ "$(passwd -S node | awk '{print $2}')" = L ] || { echo "the user node's password is not locked"; exit 1; }
for g in $(id -nG node); do case "$g" in root | sudo | admin | wheel | docker | lxd | shadow | disk | adm | kvm | libvirt) echo "node is in $g"; exit 1 ;; esac; done
LC_ALL=C sudo -n -l -U node 2>&1 | grep -q 'is not allowed to run sudo' || { echo "node may run sudo"; exit 1; }
k=/home/node/.ssh/authorized_keys
b="$(sed -n '/^# BEGIN vps-apps: root keys$/,/^# END vps-apps: root keys$/p' "$k" | grep -vE '^[[:space:]]*(#|$)')"; r="$(grep -vE '^[[:space:]]*(#|$)' /root/.ssh/authorized_keys)"; { [ -n "$r" ] && [ "$b" = "$r" ]; } || { echo "node's managed block is not root's keys"; exit 1; }
[ "$(stat -c '%a %U' "$k")" = "600 node" ] || { echo "node's keys are $(stat -c '%a %U' "$k")"; exit 1; }
# Everything in node's home is node's: root wrote nothing there itself.
o="$(find /home/node -xdev ! -user node -printf '%p ' 2>/dev/null)"
[ -z "$o" ] || { echo "not node's in /home/node: $o"; exit 1; }
e=/home/node/ecosystem.config.cjs
[ "$(stat -c '%a %U' "$e")" = "644 node" ] || { echo "$e is $(stat -c '%a %U' "$e" 2>&1)"; exit 1; }
grep -qF "args: 'start'" "$e" || { echo "$e does not run npm start"; exit 1; }
[ ! -e /home/node/app/ecosystem.config.cjs ] || { echo "the starter carries its own ecosystem file"; exit 1; }
u=/etc/systemd/system/pm2-node.service
grep -qx 'LimitNOFILE=65536' "$u" && grep -qx 'LimitCORE=0' "$u" && ! grep -q 'LimitNPROC' "$u" || { echo "PM2's unit limits are not the ones written"; exit 1; }
[ "$(systemctl show -p LimitNOFILE --value pm2-node.service)" = 65536 ] || { echo "PM2's unit runs with another open-file limit"; exit 1; }
grep -qx $'\tsu node node' /etc/logrotate.d/vps-apps-pm2 || { echo "PM2's logs are not rotated as node"; exit 1; }
logrotate -d /etc/logrotate.d/vps-apps-pm2 >/dev/null 2>&1 || { echo "logrotate refuses /etc/logrotate.d/vps-apps-pm2"; exit 1; }
apt-cache policy nodejs | awk '/Candidate:/ { print $2 }' | grep -q "^$major\." || { echo "apt's candidate nodejs is not of the major $major"; exit 1; }
systemctl is-active --quiet pm2-node.service || { echo "pm2-node.service is not active"; exit 1; }
systemctl is-enabled --quiet pm2-node.service || { echo "pm2-node.service is not enabled"; exit 1; }
systemctl is-active --quiet vps-apps-host-app.timer || { echo "vps-apps-host-app.timer is not active"; exit 1; }
pid="$(cat /home/node/.pm2/pm2.pid)"
[ "$(ps -o user= -p "$pid" | tr -d ' ')" = node ] || { echo "the PM2 daemon does not run as node"; exit 1; }
grep -q 'pm2-node.service' "/proc/$pid/cgroup" || { echo "the PM2 daemon is not in pm2-node.service"; exit 1; }
tr '\0' '\n' <"/proc/$pid/environ" | grep -qx PM2_DISABLE_VERSION_CHECK=true || { echo "the PM2 daemon checks for new versions"; exit 1; }
! pgrep -u root -f 'PM2 v' >/dev/null || { echo "a PM2 daemon runs as root"; exit 1; }
[ -f /home/node/.pm2/touch ] || { echo "no PM2 touch file"; exit 1; }
curl -fsS -o /dev/null --max-time 10 http://127.0.0.1:3000/ || { echo "nothing answers on 127.0.0.1:3000"; exit 1; }
l="$(nft list chain inet vps_apps input | grep 'dport' | grep -w 3000)"
[ "$(printf '%s\n' "$l" | grep -c .)" = 1 ] || { echo "the input chain has $(printf '%s\n' "$l" | grep -c .) rules on 3000"; exit 1; }
# The record, read as data: never run.
BRIDGE="$(sed -n 's/^BRIDGE=//p' /etc/vps-apps/host-app)"
SUBNET="$(sed -n 's/^SUBNET=//p' /etc/vps-apps/host-app)"
GATEWAY="$(sed -n 's/^GATEWAY=//p' /etc/vps-apps/host-app)"
printf '%s\n' "$l" | grep -qF "iifname \"$BRIDGE\" ip saddr $SUBNET tcp dport 3000 accept" || { echo "the rule on 3000 is: $l"; exit 1; }
# The proxy's network reaches the app on its gateway; Docker's default network does not.
img="$(sed -n 's/^CADDY_IMAGE=//p' /opt/vps-apps-data/proxy/.env)"
docker run --rm --network web --entrypoint wget "$img" -q -T 10 -O /dev/null "http://$GATEWAY:3000/" ||
  { echo "a container on the web network cannot reach $GATEWAY:3000"; exit 1; }
d="$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}')"
if docker run --rm --network bridge --entrypoint wget "$img" -q -T 10 -O /dev/null "http://$d:3000/" 2>/dev/null; then
  echo "a container on Docker's default network reaches $d:3000"; exit 1
fi
echo "ok $v"
EOF
  )" || { fail "on the server: $(printf '%s' "$r" | tail -n 2 | tr -d '\r' | tr '\n' ' ')"; return 1; }
  case "$r" in *"ok v"*) ;; *) fail "unexpected answer from the server: $r"; return 1 ;; esac

  say "nodejs: the deploy guide's first deploy as node, word for word, from a repository"
  r="$(nscript <<'EOF' 2>&1
set -e
[ "${PM2_DISABLE_VERSION_CHECK:-}" = true ] || { echo "node's login shell has no PM2_DISABLE_VERSION_CHECK"; exit 1; }
rm -rf ~/e2e-src ~/e2e.git
# -b main: Ubuntu's git names a new repository's branch master, and the push below is main; a HEAD
# on a branch that does not exist makes git clone check out nothing.
git init -q --bare -b main ~/e2e.git
cp -r ~/app ~/e2e-src
cd ~/e2e-src
git init -q -b main
git config user.email e2e@example.com
git config user.name e2e
sed -i 's#</main>#<p>e2e-deploy-1</p></main>#' index.html
git add -A
git commit -qm one
git push -q ~/e2e.git main
git -C ~/e2e.git rev-parse -q --verify HEAD >/dev/null || { echo "~/e2e.git has no branch at HEAD"; exit 1; }
# set -e does not stop inside an && chain: the chain's own status is checked, then what it made.
cd && rm -rf ~/app && git clone ~/e2e.git ~/app && cd ~/app && npm ci && npm run build --if-present && pm2 startOrReload ~/ecosystem.config.cjs --update-env && pm2 save ||
  { echo "the guide's first deploy failed (exit $?)"; exit 1; }
[ -f ~/app/package.json ] || { echo "~/app has no package.json after git clone"; exit 1; }
grep -q e2e-deploy-1 ~/app/index.html || { echo "~/app is not the pushed commit"; exit 1; }
echo deployed
EOF
  )" || { fail "the first deploy as node failed: $(printf '%s' "$r" | tail -n 3 | tr -d '\r' | tr '\n' ' ')"; return 1; }
  nj_served e2e-deploy-1 || { fail "after the first deploy: $REASON"; return 1; }

  say "nodejs: the deploy guide's update as node, word for word"
  r="$(nscript <<'EOF' 2>&1
set -e
cd ~/e2e-src
sed -i 's/e2e-deploy-1/e2e-deploy-2/' index.html
git commit -qam two
git push -q ~/e2e.git main
cd ~/app && git pull && npm ci && npm run build --if-present && pm2 reload ~/ecosystem.config.cjs --update-env && pm2 save ||
  { echo "the guide's update failed (exit $?)"; exit 1; }
grep -q e2e-deploy-2 ~/app/index.html || { echo "~/app did not pull the new commit"; exit 1; }
echo updated
EOF
  )" || { fail "the update as node failed: $(printf '%s' "$r" | tail -n 3 | tr -d '\r' | tr '\n' ' ')"; return 1; }
  nj_served e2e-deploy-2 || { fail "after pm2 reload: $REASON"; return 1; }

  say "nodejs: rc status, rc logs, rc restart"
  out="$(vcmd 'rc status' 2>&1 | tr -d '\r')" || { fail "rc status failed: $out"; return 1; }
  { grep -q "^Node.js v$major\..* (major $major), PM2 $pm2v" <<<"$out" && grep -q 'online' <<<"$out"; } ||
    { fail "rc status does not show Node.js, PM2 and the app online"; return 1; }
  out="$(vcmd 'timeout 20 rc logs </dev/null' 2>&1 | tr -d '\r' || true)"
  grep -q 'listening on port 3000' <<<"$out" || { fail "rc logs does not show the app's output"; return 1; }
  out="$(vcmd_t 600 'rc restart' 2>&1 | tr -d '\r')" || { fail "rc restart failed: $(tail -n 3 <<<"$out")"; return 1; }
  nj_served e2e-deploy-2 || { fail "after rc restart: $REASON"; return 1; }

  say "nodejs: PM2 started by node outside its unit: rc status reports it and leaves it, rc restart moves it into the unit"
  vcmd 'systemctl stop pm2-node.service' >/dev/null 2>&1 || { fail "systemctl stop pm2-node.service failed"; return 1; }
  r="$(nscript <<'EOF' 2>&1
pm2 resurrect >/dev/null && echo resurrected
EOF
  )"
  case "$r" in *resurrected*) ;; *) fail "pm2 resurrect as node failed: $(tail -n 2 <<<"$r" | tr -d '\r')"; return 1 ;; esac
  before="$(vcmd 'cat /home/node/.pm2/pm2.pid' 2>/dev/null | tr -d '\r')"
  out="$(vcmd 'rc status' 2>&1 | tr -d '\r')" || { fail "rc status failed with PM2 outside its unit: $out"; return 1; }
  { grep -q 'outside pm2-node.service' <<<"$out" && grep -q 'online' <<<"$out"; } ||
    { fail "rc status does not say PM2 runs outside its unit with the app online: $(tail -n 3 <<<"$out")"; return 1; }
  vcmd "! systemctl is-active --quiet pm2-node.service && [ \"\$(cat /home/node/.pm2/pm2.pid)\" = '$before' ] && kill -0 '$before'" >/dev/null 2>&1 ||
    { fail "rc status stopped or started PM2: it must only read"; return 1; }
  out="$(vcmd_t 600 'rc restart' 2>&1 | tr -d '\r')" || { fail "rc restart failed with PM2 outside its unit: $(tail -n 3 <<<"$out")"; return 1; }
  vcmd 'systemctl is-active --quiet pm2-node.service && grep -q pm2-node.service "/proc/$(cat /home/node/.pm2/pm2.pid)/cgroup" && [ "$(pgrep -u node -fc "^PM2 v[0-9.]+: God Daemon")" = 1 ]' >/dev/null 2>&1 ||
    { fail "after rc restart the PM2 daemon is not the one in pm2-node.service"; return 1; }
  nj_served e2e-deploy-2 || { fail "after PM2 moved into its unit: $REASON"; return 1; }

  say "nodejs: rc update leaves /home/node/app as it is"
  before="$(nj_app_sum)"
  out="$(vcmd_t 1800 'rc update' 2>&1 | tr -d '\r')" || { fail "rc update failed: $(tail -n 5 <<<"$out")"; return 1; }
  after="$(nj_app_sum)"
  { [ -n "$before" ] && [ "$before" = "$after" ]; } || { fail "rc update changed /home/node/app"; return 1; }
  nj_served e2e-deploy-2 || { fail "after rc update: $REASON"; return 1; }

  say "nodejs: a Docker restart, then a reboot: the app still served, 3000 still closed"
  vcmd_t 300 'systemctl restart docker' >/dev/null 2>&1 || { fail "systemctl restart docker failed"; return 1; }
  nj_served e2e-deploy-2 || { fail "after a Docker restart: $REASON"; return 1; }
  reboot_vps || { fail "${REASON:-the VPS did not come back after the reboot}"; return 1; }
  nj_served e2e-deploy-2 || { fail "after the reboot: $REASON"; return 1; }
  vcmd '[ "$(ps -o user= -p "$(cat /home/node/.pm2/pm2.pid)" | tr -d " ")" = node ]' >/dev/null 2>&1 ||
    { fail "after the reboot the PM2 daemon does not run as node"; return 1; }
  NOTE="$(grep -m1 '^Node.js ' <<<"$(vcmd 'rc status' 2>&1 | tr -d '\r')"), deployed and reloaded as node"
}

# --- python ------------------------------------------------------------------------------------

# pscript: the script on stdin, run by bash as python in a login shell (as the customer's own SSH
# session), over SSH with the same key as root: the install copied root's keys to python.
pscript() { timeout 900 "$SSH_BIN" "${SSH_OPTS[@]}" "python@$IP" "bash -l -s"; }

# py_app_sum: a checksum of every file under /home/python/app but its .venv and bytecode caches, of
# the packages in its .venv and of ~/start.sh, from the server.
py_app_sum() {
  vcmd 'cd /home/python/app && { find . -path ./.venv -prune -o -name __pycache__ -prune -o -type f -print0 | sort -z | xargs -0 sha256sum; ls .venv/lib/python*/site-packages | sort; sha256sum /home/python/start.sh; } | sha256sum' |
    tr -d '\r\n'
}

# py_served <text>: https://$HOST/ shows the text over a valid certificate, and 8000 stays closed to
# every target.
py_served() {
  retry 300 5 https_has "https://$HOST/" "$1" || { REASON="https://$HOST/ does not show '$1'"; return 1; }
  unreachable 8000
}

check_28_python() {
  local r out uvv line before after fw client subnet
  [ "$APP" = python ] || { fail "needs --app python"; return 1; }
  ensure_ready || return 1
  detect_targets || { fail "$REASON"; return 1; }
  uvv="$(sed -n 's/^VA_PYTHON_UV_VERSION=//p' "$ROOT/apps/python/app.sh")"
  line="$(cat "$ROOT/apps/python/starter/.python-version")"
  say "python: the starter over HTTPS, 8000 closed from outside"
  py_served 'Your Python server is ready' || { fail "$REASON"; return 1; }

  say "python: uv $uvv, Python $line, the user python, app.service, its polkit rule, its journal and the firewall rule on the server"
  r="$(vscript "$uvv" "$line" <<'EOF' 2>&1
uvv="$1" line="$2"
[ "$(uv --version | cut -d' ' -f2)" = "$uvv" ] || { echo "uv is $(uv --version), not $uvv"; exit 1; }
for f in /usr/local/bin/uv /usr/local/bin/uvx; do
  [ "$(stat -c '%a %U' "$f")" = "755 root" ] || { echo "$f is $(stat -c '%a %U' "$f")"; exit 1; }
done
/usr/bin/python3 --version | grep -q '^Python 3\.12\.' || { echo "Ubuntu's python3 is not its own 3.12"; exit 1; }
v="$(runuser -u python -- /home/python/app/.venv/bin/python --version)"
[[ "$v" == "Python $line."* ]] || { echo "the app's .venv runs $v, not Python $line"; exit 1; }
command -v git >/dev/null || { echo "git is not installed"; exit 1; }
uid="$(id -u python)"
[ "$uid" -ge 1000 ] || { echo "python has the system uid $uid"; exit 1; }
[ "$(passwd -S python | awk '{print $2}')" = L ] || { echo "the user python's password is not locked"; exit 1; }
for g in $(id -nG python); do case "$g" in root | sudo | admin | wheel | docker | lxd | incus-admin | shadow | disk | adm | kvm | libvirt | systemd-journal) echo "python is in $g"; exit 1 ;; esac; done
[ "$(awk -F: '$1 == "python" {print $2}' /etc/passwd)" = x ] || { echo "python has a password field in /etc/passwd"; exit 1; }
h="$(stat -c '%u %a' /home/python)"
[ "${h%% *}" = "$uid" ] && [ ! -L /home/python ] && (((8#${h#* } & 8#022) == 0)) || { echo "/home/python is $h, not python's own"; exit 1; }
LC_ALL=C sudo -n -l -U python 2>&1 | grep -q 'is not allowed to run sudo' || { echo "python may run sudo"; exit 1; }
k=/home/python/.ssh/authorized_keys
b="$(sed -n '/^# BEGIN vps-apps: root keys$/,/^# END vps-apps: root keys$/p' "$k" | grep -vE '^[[:space:]]*(#|$)')"; r="$(grep -vE '^[[:space:]]*(#|$)' /root/.ssh/authorized_keys)"; { [ -n "$r" ] && [ "$b" = "$r" ]; } || { echo "python's managed block is not root's keys"; exit 1; }
[ "$(stat -c '%a %U' "$k")" = "600 python" ] || { echo "python's keys are $(stat -c '%a %U' "$k")"; exit 1; }
# Everything in python's home is python's: root wrote nothing there itself.
o="$(find /home/python -xdev ! -user python -printf '%p ' 2>/dev/null)"
[ -z "$o" ] || { echo "not python's in /home/python: $o"; exit 1; }
[ "$(stat -c '%a %U' /home/python/start.sh)" = "700 python" ] || { echo "start.sh is $(stat -c '%a %U' /home/python/start.sh)"; exit 1; }
systemctl is-active --quiet app.service || { echo "app.service is not active"; exit 1; }
systemctl is-enabled --quiet app.service || { echo "app.service is not enabled"; exit 1; }
systemctl is-active --quiet vps-apps-host-app.timer || { echo "vps-apps-host-app.timer is not active"; exit 1; }
for p in User=python NoNewPrivileges=yes PrivateTmp=yes ProtectSystem=strict ProtectHome=tmpfs LimitNOFILE=65536 LimitCORE=0 RestrictSUIDSGID=yes; do
  [ "$(systemctl show -p "${p%%=*}" --value app.service)" = "${p#*=}" ] || { echo "app.service runs with ${p%%=*}=$(systemctl show -p "${p%%=*}" --value app.service)"; exit 1; }
done
pid="$(systemctl show -p MainPID --value app.service)"
[ "$(ps -o user= -p "$pid" | tr -d ' ')" = python ] || { echo "the app does not run as python"; exit 1; }
# What the app sees: its own home in /home, an empty /root, and a file system it cannot write.
[ "$(nsenter -t "$pid" -m ls -A /home)" = python ] || { echo "the app sees other homes: $(nsenter -t "$pid" -m ls -A /home | tr '\n' ' ')"; exit 1; }
[ -z "$(nsenter -t "$pid" -m ls -A /root)" ] || { echo "the app sees /root"; exit 1; }
if nsenter -t "$pid" -m touch /etc/vps-smoke-probe 2>/dev/null; then rm -f /etc/vps-smoke-probe; echo "/etc is writable in the app's view"; exit 1; fi
rule=/etc/polkit-1/rules.d/50-vps-apps-python.rules
[ "$(stat -c '%a %U' "$rule")" = "644 root" ] || { echo "$rule is $(stat -c '%a %U' "$rule" 2>&1)"; exit 1; }
grep -qF 'subject.user === "python"' "$rule" || { echo "$rule is not the app's rule"; exit 1; }
# uv takes only its own Pythons, never Ubuntu's, for python too.
[ "$(stat -c '%a %U' /etc/uv/uv.toml)" = "644 root" ] || { echo "/etc/uv/uv.toml is $(stat -c '%a %U' /etc/uv/uv.toml 2>&1)"; exit 1; }
[ "$(cat /etc/uv/uv.toml)" = 'python-preference = "only-managed"' ] || { echo "/etc/uv/uv.toml says $(cat /etc/uv/uv.toml)"; exit 1; }
systemctl show -p Environment --value app.service | tr ' ' '\n' | grep -qxF PYTHONUNBUFFERED=1 ||
  { echo "app.service runs without PYTHONUNBUFFERED=1"; exit 1; }
ls /var/log/journal/*/"user-$uid.journal" >/dev/null 2>&1 || { echo "journald keeps no journal file for python"; exit 1; }
curl -fsS -o /dev/null --max-time 10 http://127.0.0.1:8000/ || { echo "nothing answers on 127.0.0.1:8000"; exit 1; }
l="$(nft list chain inet vps_apps input | grep 'dport' | grep -w 8000)"
[ "$(printf '%s\n' "$l" | grep -c .)" = 1 ] || { echo "the input chain has $(printf '%s\n' "$l" | grep -c .) rules on 8000"; exit 1; }
# The record, read as data: never run.
BRIDGE="$(sed -n 's/^BRIDGE=//p' /etc/vps-apps/host-app)"
SUBNET="$(sed -n 's/^SUBNET=//p' /etc/vps-apps/host-app)"
GATEWAY="$(sed -n 's/^GATEWAY=//p' /etc/vps-apps/host-app)"
printf '%s\n' "$l" | grep -qF "iifname \"$BRIDGE\" ip saddr $SUBNET tcp dport 8000 accept" || { echo "the rule on 8000 is: $l"; exit 1; }
# The proxy's network reaches the app on its gateway; Docker's default network does not.
img="$(sed -n 's/^CADDY_IMAGE=//p' /opt/vps-apps-data/proxy/.env)"
docker run --rm --network web --entrypoint wget "$img" -q -T 10 -O /dev/null "http://$GATEWAY:8000/" ||
  { echo "a container on the web network cannot reach $GATEWAY:8000"; exit 1; }
d="$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}')"
if docker run --rm --network bridge --entrypoint wget "$img" -q -T 10 -O /dev/null "http://$d:8000/" 2>/dev/null; then
  echo "a container on Docker's default network reaches $d:8000"; exit 1
fi
echo "ok $v"
EOF
  )" || { fail "on the server: $(printf '%s' "$r" | tail -n 2 | tr -d '\r' | tr '\n' ' ')"; return 1; }
  case "$r" in *"ok Python"*) ;; *) fail "unexpected answer from the server: $r"; return 1 ;; esac

  say "python: the deploy guide's first deploy as python, word for word, with a second FastAPI app from a repository"
  r="$(pscript <<'EOF' 2>&1
set -e
# uv in python's own login shell takes only its own Pythons, never Ubuntu's /usr/bin/python3.12.
f="$(uv python find 3.12 2>/dev/null)" || f=""
case "$f" in /usr/*) echo "uv takes Ubuntu's $f for python"; exit 1 ;; esac
rm -rf ~/e2e-src ~/e2e.git
# -b main: Ubuntu's git names a new repository's branch master, and the push below is main; a HEAD
# on a branch that does not exist makes git clone check out nothing.
git init -q --bare -b main ~/e2e.git
mkdir ~/e2e-src
cp ~/app/pyproject.toml ~/app/uv.lock ~/app/.python-version ~/e2e-src/
cd ~/e2e-src
cat >main.py <<'PY'
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse

app = FastAPI()


@app.get("/", response_class=HTMLResponse)
def index() -> str:
    return "<h1>Your Python server is ready</h1><p>e2e-deploy-1</p>"


@app.get("/forwarded")
def forwarded(request: Request) -> dict:
    return {"scheme": request.url.scheme, "client": request.client.host}
PY
git init -q -b main
git config user.email e2e@example.com
git config user.name e2e
git add -A
git commit -qm one
git push -q ~/e2e.git main
git -C ~/e2e.git rev-parse -q --verify HEAD >/dev/null || { echo "~/e2e.git has no branch at HEAD"; exit 1; }
# set -e does not stop inside an && chain: the chain's own status is checked, then what it made.
cd && rm -rf ~/app && git clone ~/e2e.git ~/app && cd ~/app && uv sync --frozen && systemctl restart app ||
  { echo "the guide's first deploy failed (exit $?)"; exit 1; }
[ -f ~/app/uv.lock ] || { echo "~/app has no uv.lock after git clone"; exit 1; }
grep -q e2e-deploy-1 ~/app/main.py || { echo "~/app is not the pushed commit"; exit 1; }
echo deployed
EOF
  )" || { fail "the first deploy as python failed: $(printf '%s' "$r" | tail -n 3 | tr -d '\r' | tr '\n' ' ')"; return 1; }
  py_served e2e-deploy-1 || { fail "after the first deploy: $REASON"; return 1; }

  say "python: through the proxy the app sees https and the visitor's address, not the proxy's"
  fw="$(curl_t -fsS --max-time 15 "https://$HOST/forwarded" 2>/dev/null | tr -d ' ')" || fw=""
  grep -qF '"scheme":"https"' <<<"$fw" || { fail "the app sees the scheme of $fw, not https"; return 1; }
  client="$(sed -n 's/.*"client":"\([0-9a-fA-F:.]*\)".*/\1/p' <<<"$fw")"
  [ -n "$client" ] || { fail "the app sees no client address: $fw"; return 1; }
  subnet="$(vcmd "sed -n 's/^SUBNET=//p' /etc/vps-apps/host-app" 2>/dev/null | tr -d '\r')"
  vcmd "python3 -c 'import ipaddress, sys; sys.exit(ipaddress.ip_address(sys.argv[1]) in ipaddress.ip_network(sys.argv[2]))' $client $subnet" >/dev/null 2>&1 ||
    { fail "the app sees the proxy's address $client (in $subnet), not the visitor's"; return 1; }

  say "python: the deploy guide's update as python, word for word"
  r="$(pscript <<'EOF' 2>&1
set -e
cd ~/e2e-src
sed -i 's/e2e-deploy-1/e2e-deploy-2/' main.py
git commit -qam two
git push -q ~/e2e.git main
cd ~/app && git pull && uv sync --frozen && systemctl restart app ||
  { echo "the guide's update failed (exit $?)"; exit 1; }
grep -q e2e-deploy-2 ~/app/main.py || { echo "~/app did not pull the new commit"; exit 1; }
echo updated
EOF
  )" || { fail "the update as python failed: $(printf '%s' "$r" | tail -n 3 | tr -d '\r' | tr '\n' ' ')"; return 1; }
  py_served e2e-deploy-2 || { fail "after systemctl restart app as python: $REASON"; return 1; }

  say "python: the guide's requirements.txt deploy as python, its commands run twice, then its update"
  r="$(pscript <<'EOF' 2>&1
set -e
cd ~/e2e-src
git rm -q pyproject.toml uv.lock
printf 'fastapi==0.168.1\nuvicorn==0.58.0\n' >requirements.txt
sed -i 's/e2e-deploy-2/e2e-deploy-3/' main.py
git add -A
git commit -qm three
git push -q ~/e2e.git main
cd && rm -rf ~/app && git clone ~/e2e.git ~/app && cd ~/app && uv venv --allow-existing && uv pip install -r requirements.txt && systemctl restart app ||
  { echo "the guide's requirements.txt deploy failed (exit $?)"; exit 1; }
[ -f ~/app/requirements.txt ] || { echo "~/app has no requirements.txt after git clone"; exit 1; }
grep -q e2e-deploy-3 ~/app/main.py || { echo "~/app is not the pushed commit"; exit 1; }
# The same commands again, on the .venv they made: they must work every time.
cd ~/app && uv venv --allow-existing && uv pip install -r requirements.txt ||
  { echo "the requirements.txt commands failed on their second run (exit $?)"; exit 1; }
echo deployed
EOF
  )" || { fail "the requirements.txt deploy as python failed: $(printf '%s' "$r" | tail -n 3 | tr -d '\r' | tr '\n' ' ')"; return 1; }
  py_served e2e-deploy-3 || { fail "after the requirements.txt deploy: $REASON"; return 1; }
  r="$(pscript <<'EOF' 2>&1
set -e
cd ~/e2e-src
sed -i 's/e2e-deploy-3/e2e-deploy-4/' main.py
git commit -qam four
git push -q ~/e2e.git main
cd ~/app && git pull && uv pip install -r requirements.txt && systemctl restart app ||
  { echo "the guide's requirements.txt update failed (exit $?)"; exit 1; }
grep -q e2e-deploy-4 ~/app/main.py || { echo "~/app did not pull the new commit"; exit 1; }
echo updated
EOF
  )" || { fail "the requirements.txt update as python failed: $(printf '%s' "$r" | tail -n 3 | tr -d '\r' | tr '\n' ' ')"; return 1; }
  py_served e2e-deploy-4 || { fail "after the requirements.txt update: $REASON"; return 1; }

  say "python: the app's logs as python, and a restart of another unit refused to python"
  r="$(pscript <<'EOF' 2>&1
journalctl -u app --no-pager -n 200 | grep -q 'Application startup complete' && echo logs-ok
before="$(systemctl show -p ActiveEnterTimestampMonotonic --value cron.service)"
if systemctl restart cron.service </dev/null 2>/dev/null; then echo cron-restarted; fi
[ "$(systemctl show -p ActiveEnterTimestampMonotonic --value cron.service)" = "$before" ] && echo cron-untouched
if systemctl kill app.service </dev/null 2>/dev/null; then echo app-killed; fi
EOF
  )"
  case "$r" in *logs-ok*) ;; *) fail "python cannot read its app's logs with journalctl -u app: $(tail -n 2 <<<"$r" | tr -d '\r')"; return 1 ;; esac
  case "$r" in *cron-restarted* | *app-killed*) fail "python restarted cron.service or killed app.service: the polkit rule lets too much through"; return 1 ;; esac
  case "$r" in *cron-untouched*) ;; *) fail "cron.service changed while python's restart of it was to be refused"; return 1 ;; esac

  say "python: rc status, rc logs, rc restart"
  out="$(vcmd 'rc status' 2>&1 | tr -d '\r')" || { fail "rc status failed: $out"; return 1; }
  { grep -q "^Python $line\(\.[0-9][^ ]*\)\? (/home/python/app/.venv), uv $uvv" <<<"$out" && grep -q 'active (running)' <<<"$out"; } ||
    { fail "rc status does not show the app's Python, uv and app.service running"; return 1; }
  out="$(vcmd 'timeout 20 rc logs </dev/null' 2>&1 | tr -d '\r' || true)"
  grep -q 'Uvicorn running on' <<<"$out" || { fail "rc logs does not show the app's output"; return 1; }
  out="$(vcmd_t 600 'rc restart' 2>&1 | tr -d '\r')" || { fail "rc restart failed: $(tail -n 3 <<<"$out")"; return 1; }
  py_served e2e-deploy-4 || { fail "after rc restart: $REASON"; return 1; }

  say "python: rc update leaves /home/python/app, its .venv and ~/start.sh as they are"
  before="$(py_app_sum)"
  out="$(vcmd_t 1800 'rc update' 2>&1 | tr -d '\r')" || { fail "rc update failed: $(tail -n 5 <<<"$out")"; return 1; }
  after="$(py_app_sum)"
  { [ -n "$before" ] && [ "$before" = "$after" ]; } || { fail "rc update changed /home/python/app or ~/start.sh"; return 1; }
  py_served e2e-deploy-4 || { fail "after rc update: $REASON"; return 1; }

  say "python: a Docker restart, then a reboot: the app still served, 8000 still closed"
  vcmd_t 300 'systemctl restart docker' >/dev/null 2>&1 || { fail "systemctl restart docker failed"; return 1; }
  py_served e2e-deploy-4 || { fail "after a Docker restart: $REASON"; return 1; }
  reboot_vps || { fail "${REASON:-the VPS did not come back after the reboot}"; return 1; }
  py_served e2e-deploy-4 || { fail "after the reboot: $REASON"; return 1; }
  vcmd 'systemctl is-active --quiet app.service && [ "$(ps -o user= -p "$(systemctl show -p MainPID --value app.service)" | tr -d " ")" = python ]' >/dev/null 2>&1 ||
    { fail "after the reboot app.service does not run as python"; return 1; }
  NOTE="$(grep -m1 '^Python ' <<<"$(vcmd 'rc status' 2>&1 | tr -d '\r')"), deployed and restarted as python"
}

# --- hermes --------------------------------------------------------------------------------------

# hermes_post <section> <csrf> <origin> [curl args...]: a form of the setup page, POSTed with the
# session; the answer in BODY; prints the HTTP status.
hermes_post() {
  local section="$1"
  shift
  page_post "$PAGE_PREFIX/$section" "$@"
}

# hermes_link: a single-use link to the page from rc hermes page, run over SSH (empty when none came).
hermes_link() {
  vcmd 'rc hermes page' 2>/dev/null | tr -d '\r' | grep -m1 -E '^https://[^ ]+/_server/link\?t=[A-Za-z0-9_-]{43}$'
}

# hermes_link_login <link>: a session through the link, as a browser opens it: GET it (the page with
# its button, the CSRF cookie into a fresh PAGE_JAR), then POST the button with the page's own
# Origin. The answer in BODY; prints the POST's status (303: logged in).
hermes_link_login() {
  local code csrf tok="${1##*t=}"
  rm -f "$PAGE_JAR"
  : >"$BODY"
  curl_t -sS -o "$(winpath "$BODY")" -c "$(winpath "$PAGE_JAR")" --max-time 30 "$1" >/dev/null 2>&1 || true
  csrf="$(page_csrf)"
  : >"$BODY"
  code="$(curl_t -sS -o "$(winpath "$BODY")" -b "$(winpath "$PAGE_JAR")" -c "$(winpath "$PAGE_JAR")" -w '%{http_code}' \
    --max-time 30 -H "Origin: https://$HOST" --data-urlencode "csrf=$csrf" --data-urlencode "t=$tok" \
    "https://$HOST$PAGE_PREFIX/link" 2>/dev/null)" || code=000
  printf '%s' "${code:-000}"
}

# hermes_route_up: the Webapp's route container runs on the server.
hermes_route_up() {
  [ -n "$(vcmd 'docker ps -q --filter label=com.docker.compose.project=vps-apps-hermes --filter label=com.docker.compose.service=route' 2>/dev/null | tr -d '\r\n')" ]
}

# hermes_settled: the page, logged in, shows the last request's outcome, done or failed (the page
# is then in BODY).
hermes_settled() {
  [ "$(page_get "$PAGE_PREFIX/")" = 200 ] && grep -qE 'class="state-(done|failed)"' "$BODY"
}

# hermes_root <expected>: where https://$HOST/ sends a visitor without a cookie: "page" (a redirect
# to /_server/) or "webapp" (a redirect to /app/, and from there Hermes's own redirect to its
# sign-in, under /app/: /app/login, or /app/auth/login with its one provider).
hermes_root() {
  local head
  head="$(curl -sS -o /dev/null -D - --max-time 15 "https://$HOST/" 2>/dev/null)" || return 1
  case "$1" in
    page) grep -qi '^location: /_server/'$'\r''\?$' <<<"$head" ;;
    webapp)
      [[ "$head" =~ ^HTTP/[0-9.]+\ 302 ]] && grep -qi '^location: /app/'$'\r''\?$' <<<"$head" || return 1
      head="$(curl -sS -o /dev/null -D - --max-time 15 "https://$HOST/app/" 2>/dev/null)" || return 1
      [[ "$head" =~ ^HTTP/[0-9.]+\ 30[0-9] ]] && grep -qiE '^location: (https://[^/]+)?/app/(auth/)?login' <<<"$head" ;;
  esac
}

# hermes_webapp_done <time>: hermes_settled_since <time> with the request done, and the site's root
# on the Webapp.
hermes_webapp_done() {
  hermes_settled_since "$1" && grep -qF 'class="state-done"' "$BODY" && hermes_root webapp
}

# hermes_status_says <time> <text>: the outcome of the request sent after <time> (hermes_settled_since)
# holds <text>.
hermes_status_says() {
  hermes_settled_since "$1" && grep -qF "$2" "$BODY"
}

# hermes_settled_since <time>: hermes_settled, and the page's "Last change" is after <time> (the
# server's clock, UTC, as the status writes it): the outcome of the request sent after <time>, never
# the one before it, which the page shows until the root unit takes the new request.
hermes_settled_since() {
  local at
  hermes_settled || return 1
  at="$(sed -n 's/.*<p>Last change: \([0-9TZ:-]*\)<\/p>.*/\1/p' "$BODY" | head -n 1)"
  [[ "$at" > "$1" ]]
}

# hermes_telegram_off <time>: the page, logged in, shows the request sent after <time> done and
# Telegram not set up.
hermes_telegram_off() {
  hermes_settled_since "$1" && grep -qF 'class="state-done"' "$BODY" && grep -qF 'Telegram is not set up.' "$BODY"
}

# check_29_hermes: the page's login (check_page_login) at /_server/, or, on a server where the Webapp was
# served before (a second run), the closed login and a link from rc hermes page; logged in, the setup
# page with its status,
# the AI provider form and a form for Telegram, Discord and Slack, every secret field empty. A form
# without the CSRF value or from another origin answers 403, a malformed token and an empty
# allow-list 400, the token not echoed, and none of them queues a request. A Telegram bot with a
# made-up token of the real shape and one allowed user is saved from the page: the page then says
# Telegram is set up, shows the token as saved and never its value, and says Hermes could not
# connect to Telegram because the token was refused (Telegram's own answer, read from the gateway's
# record); the token is in no log (the apply unit's journal, the agent's and the page's container
# logs), then Telegram is turned off from the page again. Each outcome read is the one of its own
# request (hermes_settled_since). The Webapp: the site's root leads to the page while it has no
# sign-in; an OIDC issuer, Google's or any other, is refused unless the customer says the client is
# restricted to their own accounts; an OIDC sign-in saved from the page with that said (Google's
# issuer, a made-up client: nobody signs in, the Webapp only has to offer it) turns it on, by the
# route's own container, and then https://<host>/ leads to /app/, which is Hermes's own redirect to
# its sign-in under /app/; /app/login is its sign-in page with the self-hosted provider and the
# prefix (data-prefix="/app", its button at /app/auth/login), without a Cross-Origin-Opener-Policy or
# Service-Worker-Allowed header; the sign-in's start sends the browser to Google with
# https://<host>/app/auth/callback as its redirect_uri; /app/api/status lists that provider alone;
# /app/notification-worker.js is the Webapp's worker while /notification-worker.js, /app%2f..., /APP/...
# and //app/... are not; and a
# WebSocket upgrade to /app/api/display/ws through the proxy is accepted (101: Hermes checks the
# Host, the Origin and the visitor's address, which it reads from the proxy it trusts, before it
# accepts). The page's
# session from before is kept (the page was not made again), the page no longer takes the root
# password (its closed login, a root password POST refused with 403), a link from rc hermes page opens
# it once and only once, and a script's request (Sec-Fetch-Mode cors) to /_server/ is refused. On the
# server: the apply path unit, the inbox, links and work directory, the daily update and watch timers,
# the page's root login marker, the route container; the agent's
# container with no published port, on its own network and the Webapp's (at 172.30.255.2) only,
# without the Docker socket or a label, nothing listening in it beyond loopback but the Webapp on
# 172.30.255.2:9120, nothing on 8642 or 9119, and hermesctl.py check passing in it as the user hermes;
# the Webapp's network internal on 172.30.255.0/29 with the proxy at 172.30.255.3, its bridge
# vps-hermes1 sealed in the host's nft table, and 9120 unreachable from the page's container; its
# bridge vps-hermes0, its memory, process
# and shared memory limits; from inside it, as hermes: the cloud metadata service (169.254.169.254:80)
# and the host's SSH and 443, by the bridge's gateway and by the public address the runner reaches
# the server on (a cloud VM's own route names its private one), unreachable, and a public address
# whose route leaves by the default interface (the first of 1.1.1.1, 1.0.0.1, 8.8.8.8 and others
# that does, by ip route get) reachable on 443, so a refused probe is the firewall and not a broken
# probe; the fence in the host's own
# nft table, and the metadata service unreachable while Docker restarts (it rewrites FORWARD, and
# for seconds its own chain came first), the agent trying it every 50 ms; the proxy, asked from inside
# the agent's container over TLS on its own name, cuts it off without an answer; 8642, 9119, 9120 and
# 8080 closed from outside; rc status names the agent and the Webapp. Then taking the OIDC sign-in away
# is refused while it is the public Webapp's only way in (the Webapp stays served), the Webapp is
# switched off from the page (the route container removed, the site's root on the page again at
# once), and the OIDC sign-in is taken away. Nothing waits for the watch.
check_29_hermes() {
  local code csrf r leak since link head worker tok="$TMP/hermes.token" users=123456789
  [ "$APP" = hermes ] || { fail "needs --app hermes"; return 1; }
  ensure_ready || return 1
  if vcmd 'test -e /opt/vps-apps-data/hermes/status/root-login-closed' >/dev/null 2>&1; then
    say "hermes: the Webapp was served here before, so the page shows the closed login and opens with a link from rc hermes page"
    page_gate_closed "$HOST" || { fail "https://$HOST$PAGE_PREFIX/ does not send a visitor without a session to the closed login"; return 1; }
    link="$(hermes_link)"
    [ -n "$link" ] || { fail "rc hermes page printed no link"; return 1; }
    code="$(hermes_link_login "$link")"
    [ "$code" = 303 ] || { fail "the link from rc hermes page answered HTTP $code, expected 303: $(head -c 200 "$BODY")"; return 1; }
  else
    check_page_login || return 1
  fi
  say "hermes: the login opens the setup page, with the status, the provider and each chat platform"
  code="$(page_get "$PAGE_PREFIX/")"
  { [ "$code" = 200 ] && grep -qF '<h1>Hermes Agent</h1>' "$BODY" && grep -qF '<h2>Status</h2>' "$BODY" &&
    grep -qF 'action="/_server/provider"' "$BODY" && grep -qF 'action="/_server/telegram"' "$BODY" &&
    grep -qF 'action="/_server/discord"' "$BODY" && grep -qF 'action="/_server/slack"' "$BODY" &&
    grep -qF 'action="/_server/webapp"' "$BODY" && grep -qF 'action="/_server/oidc"' "$BODY"; } ||
    { fail "GET /_server/ logged in answered HTTP $code without the setup page: $(head -c 200 "$BODY")"; return 1; }
  if grep -qE 'type="password"[^>]* value="[^"]' "$BODY"; then
    fail "a secret field of the page has a value"
    return 1
  fi
  csrf="$(page_csrf)"
  [ -n "$csrf" ] || { fail "the page has no CSRF value in its forms"; return 1; }
  say "hermes: forms without the CSRF value, from another origin, with a malformed token or nobody allowed queue nothing"
  # A made-up token of the real shape: ten digits, a colon, 35 characters.
  printf '7%09d:AA%s' "$(((RANDOM * 32768 + RANDOM) % 1000000000))" \
    "$(od -An -N17 -tx1 /dev/urandom | tr -d ' \n' | head -c 33)" >"$tok"
  code="$(hermes_post telegram "" "https://$HOST" --data-urlencode "token@$(winpath "$tok")" --data-urlencode "allowed_users=$users")"
  [ "$code" = 403 ] || { rm -f "$tok"; fail "a form without the CSRF value answered HTTP $code, expected 403"; return 1; }
  code="$(hermes_post telegram "$csrf" "https://evil.example.com" --data-urlencode "token@$(winpath "$tok")" --data-urlencode "allowed_users=$users")"
  [ "$code" = 403 ] || { rm -f "$tok"; fail "a form from another origin answered HTTP $code, expected 403"; return 1; }
  code="$(hermes_post telegram "$csrf" "https://$HOST" --data-urlencode "token=not-a-token" --data-urlencode "allowed_users=$users")"
  [ "$code" = 400 ] || { rm -f "$tok"; fail "a malformed token answered HTTP $code, expected 400"; return 1; }
  grep -qF 'not-a-token' "$BODY" && { rm -f "$tok"; fail "the page echoed the token it refused"; return 1; }
  code="$(hermes_post telegram "$csrf" "https://$HOST" --data-urlencode "token@$(winpath "$tok")" --data-urlencode "allowed_users=")"
  [ "$code" = 400 ] || { rm -f "$tok"; fail "a bot with nobody allowed answered HTTP $code, expected 400"; return 1; }
  if grep -qF -f "$tok" "$BODY"; then
    rm -f "$tok"
    fail "the page echoed the token of a refused form"
    return 1
  fi
  vcmd "test ! -e /run/vps-apps-hermes/inbox/request" >/dev/null 2>&1 || { rm -f "$tok"; fail "a refused form left a request in the inbox"; return 1; }
  say "hermes: a Telegram bot with one allowed user is saved from the page, its token shown only as saved and said to be refused"
  since="$(vcmd 'date -u +%Y-%m-%dT%H:%M:%SZ' | tr -d '\r\n')"
  code="$(hermes_post telegram "$csrf" "https://$HOST" --data-urlencode "token@$(winpath "$tok")" --data-urlencode "allowed_users=$users")"
  [ "$code" = 303 ] || { rm -f "$tok"; fail "the Telegram form answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  # Saved, the agent restarted, and Telegram refused the made-up token: the gateway parks the platform.
  if ! retry 300 5 hermes_settled_since "$since" || ! grep -qF 'class="state-failed"' "$BODY" ||
    ! grep -qF 'Hermes could not connect to Telegram: the token was refused.' "$BODY"; then
    rm -f "$tok"
    fail "the page does not say Telegram refused the made-up token: $(sed -n 's/.*<h2>Status<\/h2><p>\([^<]*\)<.*/\1/p' "$BODY" | head -n 1)"
    return 1
  fi
  { grep -qF "Telegram is set up. Allowed users: $users." "$BODY" && grep -qF 'Saved. Leave empty to keep it.' "$BODY"; } ||
    { rm -f "$tok"; fail "the page does not show Telegram set up with its saved token"; return 1; }
  if grep -qF -f "$tok" "$BODY"; then
    rm -f "$tok"
    fail "the page shows the saved token"
    return 1
  fi
  # Long enough for the gateway to try the made-up token and log what it logs about it.
  sleep 20
  # The token goes to the server on ssh stdin, as grep's pattern file: on no command line there.
  leak="$(leak_scan "$tok" "journalctl -u vps-apps-hermes-apply --no-pager || unread 'journalctl -u vps-apps-hermes-apply'
logs_of vps-apps-hermes hermes
logs_of vps-apps-hermes page")"
  rm -f "$tok"
  [ "$leak" != leak ] || { fail "the apply unit's journal or a container's log holds the Telegram token"; return 1; }
  [ "$leak" = clean ] || { fail "the leak check could not read a log: $leak"; return 1; }
  say "hermes: Telegram is turned off from the page"
  page_get "$PAGE_PREFIX/" >/dev/null
  csrf="$(page_csrf)"
  since="$(vcmd 'date -u +%Y-%m-%dT%H:%M:%SZ' | tr -d '\r\n')"
  code="$(hermes_post remove "$csrf" "https://$HOST" --data-urlencode "platform=telegram")"
  [ "$code" = 303 ] || { fail "Turn off Telegram answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  if ! retry 300 5 hermes_telegram_off "$since"; then
    fail "the page does not show Telegram turned off"
    return 1
  fi
  say "hermes: the site's root leads to the page while the Webapp has no sign-in"
  hermes_root page || { fail "https://$HOST/ does not lead to /_server/ while the Webapp has no sign-in"; return 1; }
  say "hermes: an OIDC issuer, Google's or any other, is refused unless the client is said to be restricted"
  for r in https://accounts.google.com https://auth.example.org; do
    page_get "$PAGE_PREFIX/" >/dev/null
    csrf="$(page_csrf)"
    code="$(hermes_post oidc "$csrf" "https://$HOST" --data-urlencode "issuer=$r" \
      --data-urlencode "client_id=vps-apps-e2e-open.apps.googleusercontent.com" \
      --data-urlencode "client_secret=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')")"
    { [ "$code" = 400 ] && grep -qF 'Restrict this client to your own accounts' "$BODY"; } ||
      { fail "the issuer $r without the restricted box answered HTTP $code, expected 400 asking for it"; return 1; }
    vcmd "test ! -e /run/vps-apps-hermes/inbox/request" >/dev/null 2>&1 || { fail "the refused OIDC form left a request in the inbox"; return 1; }
  done
  say "hermes: an OIDC sign-in saved from the page turns the Webapp on at https://$HOST/app/"
  page_get "$PAGE_PREFIX/" >/dev/null
  csrf="$(page_csrf)"
  since="$(vcmd 'date -u +%Y-%m-%dT%H:%M:%SZ' | tr -d '\r\n')"
  code="$(hermes_post oidc "$csrf" "https://$HOST" --data-urlencode "issuer=https://accounts.google.com" \
    --data-urlencode "client_id=vps-apps-e2e-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n').apps.googleusercontent.com" \
    --data-urlencode "client_secret=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')" --data-urlencode "restricted=yes")"
  [ "$code" = 303 ] || { fail "the OIDC form answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  if ! retry 300 5 hermes_webapp_done "$since"; then
    fail "the Webapp did not come on at https://$HOST/app/ after the OIDC sign-in: $(sed -n 's/.*<h2>Status<\/h2><p>\([^<]*\)<.*/\1/p' "$BODY" | head -n 1)"
    return 1
  fi
  : >"$BODY"
  head="$(curl -sS -o "$(winpath "$BODY")" -D - --max-time 15 "https://$HOST/app/login" 2>/dev/null)" || head=""
  { [[ "$head" =~ ^HTTP/[0-9.]+\ 200 ]] && grep -qiE '<title>[^<]*Sign in[^<]*Hermes Agent' "$BODY" &&
    grep -qF 'data-prefix="/app"' "$BODY" && grep -qF 'href="/app/auth/login?provider=self-hosted' "$BODY"; } ||
    { fail "https://$HOST/app/login is not Hermes's sign-in page under /app/ with the OIDC provider: $(head -c 200 "$BODY")"; return 1; }
  grep -qiE '^(cross-origin-opener-policy|service-worker-allowed):' <<<"$head" &&
    { fail "the Webapp's answer still carries a Cross-Origin-Opener-Policy or Service-Worker-Allowed header"; return 1; }
  # The sign-in's start: the browser is sent to the provider, which is to send it back to /app/auth/callback.
  head="$(curl -sS -o /dev/null -D - --max-time 15 "https://$HOST/app/auth/login?provider=self-hosted" 2>/dev/null)" || head=""
  { [[ "$head" =~ ^HTTP/[0-9.]+\ 30[0-9] ]] && grep -qi '^location: https://accounts\.google\.com/' <<<"$head" &&
    grep -i '^location:' <<<"$head" | grep -qiF "redirect_uri=https%3A%2F%2F$HOST%2Fapp%2Fauth%2Fcallback"; } ||
    { fail "the sign-in's start does not send the browser to the provider with https://$HOST/app/auth/callback: $(grep -i '^location:' <<<"$head" | head -c 300)"; return 1; }
  : >"$BODY"
  code="$(curl -sS -o "$(winpath "$BODY")" -w '%{http_code}' --max-time 15 "https://$HOST/app/api/status" 2>/dev/null)" || code=000
  { [ "$code" = 200 ] && tr -d ' \n' <"$BODY" | grep -qF '"auth_providers":["self-hosted"]'; } ||
    { fail "/app/api/status does not list the OIDC provider alone (HTTP $code): $(head -c 300 "$BODY")"; return 1; }
  # The notification worker is the Webapp's under /app/ only (its scope /app/), never at the root,
  # whose scope would cover /_server/.
  : >"$BODY"
  code="$(curl -sS -o "$(winpath "$BODY")" -w '%{http_code}' --max-time 15 "https://$HOST/app/notification-worker.js" 2>/dev/null)" || code=000
  { [ "$code" = 200 ] && [ -s "$BODY" ]; } || { fail "https://$HOST/app/notification-worker.js answered HTTP $code"; return 1; }
  worker="$(sha256sum <"$BODY" | cut -d' ' -f1)"
  : >"$BODY"
  code="$(curl -sS -o "$(winpath "$BODY")" -w '%{http_code}' --max-time 15 "https://$HOST/notification-worker.js" 2>/dev/null)" || code=000
  [ "$code" = 200 ] && [ "$(sha256sum <"$BODY" | cut -d' ' -f1)" = "$worker" ] &&
    { fail "https://$HOST/notification-worker.js is the Webapp's worker: its scope would cover /_server/"; return 1; }
  # Only the raw path counts: an escaped or capitalized /app never reaches the Webapp.
  for r in /app%2fnotification-worker.js /APP/notification-worker.js //app/notification-worker.js; do
    : >"$BODY"
    code="$(curl -sS --path-as-is -o "$(winpath "$BODY")" -w '%{http_code}' --max-time 15 "https://$HOST$r" 2>/dev/null)" || code=000
    [ "$code" = 200 ] && [ "$(sha256sum <"$BODY" | cut -d' ' -f1)" = "$worker" ] &&
      { fail "https://$HOST$r is the Webapp's worker: only a raw /app/ path may reach the Webapp"; return 1; }
  done
  # A WebSocket handshake through the proxy: 101 once Hermes accepts it; the ticket it lacks is
  # refused afterwards, in a close frame. curl stops at the timeout, after the 101. The handshake's
  # key is 16 random bytes in base64, as a browser makes it.
  code="$(curl -sS -o /dev/null -w '%{http_code}' --http1.1 --max-time 8 -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
    -H 'Sec-WebSocket-Version: 13' -H "Sec-WebSocket-Key: $(head -c 16 /dev/urandom | base64)" -H "Origin: https://$HOST" \
    "https://$HOST/app/api/display/ws" 2>/dev/null)" || true
  [ "$code" = 101 ] || { fail "a WebSocket upgrade to https://$HOST/app/api/display/ws answered HTTP ${code:-nothing}, expected 101"; return 1; }
  say "hermes: the page kept its session, and from now on takes no root password: it opens once with a link from rc hermes page"
  code="$(page_get "$PAGE_PREFIX/")"
  { [ "$code" = 200 ] && grep -qF '<h1>Hermes Agent</h1>' "$BODY"; } ||
    { fail "the page's session from before the Webapp came on is gone (HTTP $code): the page was made again"; return 1; }
  hermes_route_up || { fail "the Webapp is served but no route container runs"; return 1; }
  vcmd 'test -f /opt/vps-apps-data/hermes/status/root-login-closed' >/dev/null 2>&1 ||
    { fail "the Webapp is served but the page's root login is not closed (no root-login-closed marker)"; return 1; }
  page_gate_closed "$HOST" || { fail "the page does not show the closed login once the Webapp was served"; return 1; }
  code="$(page_login "$ROOT_PW_FILE")"
  [ "$code" = 403 ] || { fail "the root password POSTed to the closed login answered HTTP $code, expected 403"; return 1; }
  grep -q '__Host-vps_session' "$PAGE_JAR" && { fail "the closed login set a session cookie for the root password"; return 1; }
  link="$(hermes_link)"
  [ -n "$link" ] || { fail "rc hermes page printed no link"; return 1; }
  code="$(hermes_link_login "$link")"
  { [ "$code" = 303 ] && grep -q '__Host-vps_session' "$PAGE_JAR"; } ||
    { fail "the link from rc hermes page answered HTTP $code, expected 303 with a session: $(head -c 200 "$BODY")"; return 1; }
  cp "$PAGE_JAR" "$TMP/page-link.jar"
  code="$(hermes_link_login "$link")"
  [ "$code" = 403 ] || { fail "the same link a second time answered HTTP $code, expected 403"; return 1; }
  cp "$TMP/page-link.jar" "$PAGE_JAR"
  [ "$(page_get "$PAGE_PREFIX/")" = 200 ] || { fail "the link's session does not open the setup page"; return 1; }
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 -b "$(winpath "$PAGE_JAR")" -H 'Sec-Fetch-Mode: cors' \
    -H 'Sec-Fetch-Dest: empty' "https://$HOST$PAGE_PREFIX/" 2>/dev/null)" || code=000
  [ "$code" = 403 ] || { fail "a script's request (Sec-Fetch-Mode cors) to $PAGE_PREFIX/ answered HTTP $code, expected 403"; return 1; }
  say "hermes: the apply unit, the inbox and the agent's container on the server, then the fence through a Docker restart"
  # The public address is the one this runner reaches the server on: on a cloud VM the server's own
  # route names its private address. About 70 s idle on 1 vCPU, plus the Docker restart's minute.
  r="$(vscript_t 420 hermes "$IP" "$HOST" <<'SCRIPT'
systemctl is-enabled --quiet vps-apps-hermes-apply.path || { echo "the apply path unit is not enabled"; exit 1; }
systemctl is-enabled --quiet vps-apps-hermes-watch.timer || { echo "the watch timer is not enabled"; exit 1; }
systemctl is-active --quiet vps-apps-hermes-watch.timer || { echo "the watch timer is not active"; exit 1; }
[ "$(stat -c '%U %a' /run/vps-apps-hermes/links)" = "vps-apps-page 700" ] || { echo "links directory owner or mode"; exit 1; }
[ "$(stat -c '%U %a' /opt/vps-apps-data/hermes/status/root-login-closed)" = "root 644" ] || { echo "the root login marker's owner or mode"; exit 1; }
rt="$(docker ps -q --filter label=com.docker.compose.project=vps-apps-hermes --filter label=com.docker.compose.service=route | head -n 1)"
[ -n "$rt" ] || { echo "no route container"; exit 1; }
[ "$(docker inspect -f '{{.HostConfig.NetworkMode}} {{.HostConfig.ReadonlyRootfs}} {{.HostConfig.Privileged}}' "$rt")" = "none true false" ] ||
  { echo "the route container has a network, a writable root or privileges"; exit 1; }
systemctl is-active --quiet vps-apps-hermes-apply.path || { echo "the apply path unit is not active"; exit 1; }
systemctl is-enabled --quiet vps-apps-hermes-update.timer || { echo "the daily update timer is not enabled"; exit 1; }
systemctl is-active --quiet vps-apps-hermes-update.timer || { echo "the daily update timer is not active"; exit 1; }
[ "$(stat -c '%U %a' /run/vps-apps-hermes/inbox)" = "vps-apps-page 700" ] || { echo "inbox owner or mode"; exit 1; }
[ "$(stat -c '%U %a' /run/vps-apps-hermes/work)" = "root 700" ] || { echo "work directory owner or mode"; exit 1; }
c="$(docker ps -q --filter label=com.docker.compose.project=vps-apps-hermes --filter label=com.docker.compose.service=hermes | head -n 1)"
[ -n "$c" ] || { echo "no hermes container running"; exit 1; }
[ -z "$(docker port "$c")" ] || { echo "the agent publishes a port"; exit 1; }
[ "$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$c")" = "vps-apps-hermes-web vps-apps-hermes_agent " ] ||
  { echo "the agent is on other networks than its own and the Webapp's: $(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$c")"; exit 1; }
[ "$(docker inspect -f '{{(index .NetworkSettings.Networks "vps-apps-hermes-web").IPAddress}}' "$c")" = 172.30.255.2 ] ||
  { echo "the agent is not at 172.30.255.2 on the Webapp's network"; exit 1; }
[ "$(docker network inspect -f '{{.Internal}} {{range .IPAM.Config}}{{.Subnet}} {{.Gateway}}{{end}} {{index .Options "com.docker.network.bridge.name"}}' vps-apps-hermes-web)" = \
  "true 172.30.255.0/29 172.30.255.1 vps-hermes1" ] || { echo "the Webapp's network is not internal on 172.30.255.0/29 with the bridge vps-hermes1"; exit 1; }
[ "$(docker network inspect -f '{{range .Containers}}{{.Name}} {{end}}' vps-apps-hermes-web | wc -w)" = 2 ] ||
  { echo "the Webapp's network has other members than the agent and the proxy: $(docker network inspect -f '{{range .Containers}}{{.Name}} {{end}}' vps-apps-hermes-web)"; exit 1; }
px="$(docker ps -q --filter label=com.docker.compose.project=vps-apps-proxy --filter label=com.docker.compose.service=caddy | head -n 1)"
[ "$(docker inspect -f '{{with index .NetworkSettings.Networks "vps-apps-hermes-web"}}{{.IPAddress}}{{end}}' "$px")" = 172.30.255.3 ] ||
  { echo "the proxy is not at 172.30.255.3 on the Webapp's network"; exit 1; }
grep -qx vps-hermes1 /etc/vps-apps/sealed-bridges || { echo "vps-hermes1 is not in /etc/vps-apps/sealed-bridges"; exit 1; }
nft list chain inet vps_apps forward 2>/dev/null | grep -qF 'iifname "vps-hermes1" oifname != "vps-hermes1" drop' ||
  { echo "the host's nft table does not seal vps-hermes1"; exit 1; }
pg="$(docker ps -q --filter label=com.docker.compose.project=vps-apps-hermes --filter label=com.docker.compose.service=page | head -n 1)"
docker exec "$pg" python3 -I -c 'import socket; socket.create_connection(("172.30.255.2", 9120), timeout=5).close()' >/dev/null 2>&1 &&
  { echo "the page's container reaches the Webapp (172.30.255.2:9120)"; exit 1; }
docker inspect -f '{{range .Mounts}}{{println .Source}}{{end}}' "$c" | grep -q 'docker\.sock' && { echo "the agent has the Docker socket"; exit 1; }
[ -z "$(docker inspect -f '{{index .Config.Labels "caddy"}}' "$c")" ] || { echo "the agent has a caddy label"; exit 1; }
[ "$(docker inspect -f '{{.HostConfig.Privileged}}' "$c")" = false ] || { echo "the agent is privileged"; exit 1; }
pid="$(docker inspect -f '{{.State.Pid}}' "$c")"
l="$(nsenter -t "$pid" -n ss -Hltn | awk '{print $4}')"
printf '%s\n' "$l" | grep -vE '^(127\.[0-9.]+|\[::1\]):[0-9]+$' | grep -vxF 172.30.255.2:9120 | grep -q . &&
  { echo "the agent listens beyond loopback and the Webapp's address: $(printf '%s ' $l)"; exit 1; }
printf '%s\n' "$l" | grep -qxF 172.30.255.2:9120 || { echo "the Webapp does not listen on 172.30.255.2:9120: $(printf '%s ' $l)"; exit 1; }
printf '%s\n' "$l" | grep -qE ':(8642|9119)$' && { echo "the agent's API server or old dashboard listens: $(printf '%s ' $l)"; exit 1; }
docker exec -u 10000:10000 "$c" /opt/hermes/.venv/bin/python -I /opt/vps-apps/hermesctl.py check </dev/null >/dev/null 2>&1 ||
  { echo "hermesctl.py check refuses the agent's settings"; exit 1; }
[ "$(docker inspect -f '{{.HostConfig.PidsLimit}} {{.HostConfig.ShmSize}}' "$c")" = "1024 1073741824" ] ||
  { echo "the agent's process or shared memory limit: $(docker inspect -f '{{.HostConfig.PidsLimit}} {{.HostConfig.ShmSize}}' "$c")"; exit 1; }
[ "$(docker inspect -f '{{.HostConfig.Memory}}' "$c")" -gt 0 ] || { echo "the agent has no memory limit"; exit 1; }
ip link show vps-hermes0 >/dev/null 2>&1 || { echo "the agent's network has no bridge vps-hermes0"; exit 1; }
grep -qx vps-hermes0 /etc/vps-apps/fenced-bridges || { echo "vps-hermes0 is not in /etc/vps-apps/fenced-bridges"; exit 1; }
# A TCP connection from inside the agent's container, as hermes (one line: the function ends at "^}").
probe() { docker exec -u 10000:10000 "$c" /opt/hermes/.venv/bin/python -I -c 'import socket, sys; socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=5).close()' "$1" "$2" >/dev/null 2>&1; }
# The positive control: a public address whose route leaves by the default route's interface, the
# one the fence lets the agent out by (a cloud VM's DHCP may route 1.1.1.1 by its private NIC).
route_dev() { ip route get "$1" 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}'; }
out_dev="$(ip route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')"
target=""
for t in 1.1.1.1 1.0.0.1 8.8.8.8 8.8.4.4 9.9.9.9 149.112.112.112; do
  [ -n "$out_dev" ] && [ "$(route_dev "$t")" = "$out_dev" ] && { target="$t"; break; }
done
[ -n "$target" ] || { echo "no public resolver's address routes by the default interface (${out_dev:-none}), so the probes below would have no positive control"; exit 1; }
probe "$target" 443 || { echo "the agent cannot reach the internet ($target:443, by $out_dev), so the probes below prove nothing"; exit 1; }
probe 169.254.169.254 80 && { echo "the agent reaches the cloud metadata service (169.254.169.254:80)"; exit 1; }
gw="$(docker network inspect -f '{{range .IPAM.Config}}{{.Gateway}} {{end}}' vps-apps-hermes_agent | awk '{print $1}')"
pub="${2:-}"
ssh_port="$(sshd -T 2>/dev/null | awk '$1 == "port" {print $2; exit}')"
[ -n "$gw" ] && [ -n "$pub" ] || { echo "cannot tell the agent's gateway ($gw) or the public address ($pub)"; exit 1; }
for h in "$gw" "$pub"; do
  for port in "${ssh_port:-22}" 443; do
    probe "$h" "$port" && { echo "the agent reaches the host's port $port on $h"; exit 1; }
  done
done
# The proxy, asked from the agent's network on the server's own name (the page's login, the Webapp),
# cuts the connection off without an answer.
for path in /_server/login / /app/ /app/login; do
  said="$(docker exec -u 10000:10000 "$c" /opt/hermes/.venv/bin/python -I -c '
import socket, ssl, sys
host, path = sys.argv[1], sys.argv[2]
ctx = ssl.create_default_context()
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE
try:
    s = ctx.wrap_socket(socket.create_connection(("172.30.255.3", 443), timeout=5), server_hostname=host)
    s.sendall(("GET %s HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n" % (path, host)).encode())
    print("answered" if s.recv(64) else "cut off")
except (OSError, ssl.SSLError):
    print("cut off")
' "${3:-}" "$path" 2>&1)"
  [ "$said" = "cut off" ] || { echo "the proxy answers the agent's container on $path: $said"; exit 1; }
done
# The fence in the host's own nft table, which Docker never rewrites; then the metadata service tried
# every 50 ms from inside the agent while Docker restarts (live-restore keeps the agent running).
nft list chain inet vps_apps forward 2>/dev/null | grep -qF 'iifname "vps-hermes0" oifname != ' ||
  { echo "the host's nft table has no forward fence for vps-hermes0"; exit 1; }
docker exec -d -u 10000:10000 "$c" /opt/hermes/.venv/bin/python -I -c '
import socket, time
end = time.time() + 40
with open("/tmp/vps-apps-fence-probe", "w", buffering=1) as f:
    while time.time() < end:
        try:
            socket.create_connection(("169.254.169.254", 80), timeout=0.15).close()
            f.write("CONNECTED\n")
        except OSError:
            f.write("blocked\n")
        time.sleep(0.05)
' || { echo "the probe could not start in the agent's container"; exit 1; }
sleep 3
systemctl restart docker || { echo "systemctl restart docker failed"; exit 1; }
sleep 40
c="$(docker ps -q --filter label=com.docker.compose.project=vps-apps-hermes --filter label=com.docker.compose.service=hermes | head -n 1)"
[ -n "$c" ] || { echo "the agent does not run after Docker restarted"; exit 1; }
n="$(docker exec "$c" sh -c 'wc -l </tmp/vps-apps-fence-probe' 2>/dev/null)"
hit="$(docker exec "$c" sh -c 'grep -c CONNECTED /tmp/vps-apps-fence-probe || true' 2>/dev/null)"
[ "${n:-0}" -ge 100 ] 2>/dev/null || { echo "the probe made ${n:-no} tries while Docker restarted, so it proves nothing"; exit 1; }
[ "${hit:-0}" = 0 ] || { echo "the agent reached the cloud metadata service while Docker restarted ($hit of $n tries)"; exit 1; }
rc status 2>&1 | grep -q '^Hermes Agent' || { echo "rc status does not name Hermes Agent"; exit 1; }
rc status 2>&1 | grep -qF "  Webapp: on at https://" || { echo "rc status does not say the Webapp is on"; exit 1; }
echo ok
SCRIPT
  )" || { fail "on the server: ${r:-no answer within 420 s (the step timed out, or ssh failed)}"; return 1; }
  say "hermes: 8642, 9119, 9120 and 8080 closed from outside"
  for port in 8642 9119 9120 8080; do
    if tcp_open "$IP" "$port"; then
      fail "port $port answers from outside"
      return 1
    fi
  done
  [ "$PROBE_BROKEN" = no ] || { fail "the probe host gave no answer over ssh, so the ports were not really tested"; return 1; }
  # Nothing below waits for the watch (every fifteen minutes): each step is the page's own outcome.
  say "hermes: the OIDC sign-in, the Webapp's only way in on its public address, is not taken away while it is public"
  page_get "$PAGE_PREFIX/" >/dev/null
  csrf="$(page_csrf)"
  since="$(vcmd 'date -u +%Y-%m-%dT%H:%M:%SZ' | tr -d '\r\n')"
  code="$(hermes_post signin_remove "$csrf" "https://$HOST" --data-urlencode "provider=oidc")"
  [ "$code" = 303 ] || { fail "removing the OIDC sign-in answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  retry 300 5 hermes_status_says "$since" "only way in on its public address, so it stays" ||
    { fail "the page does not refuse to take the last public sign-in away: $(sed -n 's/.*<h2>Status<\/h2><p>\([^<]*\)<.*/\1/p' "$BODY" | head -n 1)"; return 1; }
  { hermes_route_up && hermes_root webapp; } || { fail "the Webapp is not served any more after the refused removal"; return 1; }
  say "hermes: the Webapp switched off from the page, and the site's root leads to the page again at once"
  page_get "$PAGE_PREFIX/" >/dev/null
  csrf="$(page_csrf)"
  since="$(vcmd 'date -u +%Y-%m-%dT%H:%M:%SZ' | tr -d '\r\n')"
  code="$(hermes_post webapp "$csrf" "https://$HOST" --data-urlencode "mode=off")"
  [ "$code" = 303 ] || { fail "switching the Webapp off answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  retry 600 5 hermes_status_says "$since" "The Webapp is off." || { fail "the page does not say the Webapp is off"; return 1; }
  retry 30 3 hermes_root page || { fail "https://$HOST/ does not lead to /_server/ once the Webapp is off"; return 1; }
  hermes_route_up && { fail "the route container still runs once the Webapp is off"; return 1; }
  page_gate_closed "$HOST" || { fail "the page's login is open again once the Webapp is off: it must stay closed"; return 1; }
  say "hermes: with the Webapp off, the OIDC sign-in is taken away from the page"
  page_get "$PAGE_PREFIX/" >/dev/null
  csrf="$(page_csrf)"
  since="$(vcmd 'date -u +%Y-%m-%dT%H:%M:%SZ' | tr -d '\r\n')"
  code="$(hermes_post signin_remove "$csrf" "https://$HOST" --data-urlencode "provider=oidc")"
  [ "$code" = 303 ] || { fail "removing the OIDC sign-in answered HTTP $code: $(head -c 200 "$BODY")"; return 1; }
  retry 600 5 hermes_status_says "$since" "Sign-in through your OIDC provider is taken away." ||
    { fail "the page does not say the OIDC sign-in is taken away"; return 1; }
  NOTE="the agent's settings applied and turned off from the page; no bot connected (made-up token); the Webapp served with a made-up OIDC client, then taken off"
}

name_of() {
  case "$1" in
    1) echo install ;; 2) echo status ;; 3) echo https ;; 4) echo n8n ;; 5) echo docker ;;
    6) echo resume ;; 7) echo domain ;; 8) echo hub-64 ;; 9) echo timer ;; 10) echo docker-info ;;
    11) echo nft-reboot ;; 12) echo rc-port ;; 13) echo ssh ;; 14) echo nextcloud ;; 15) echo forgejo ;;
    16) echo wordpress ;; 17) echo uptimekuma ;; 18) echo grafana ;; 19) echo ghrunner ;; 20) echo glrunner ;;
    21) echo openwebui ;; 22) echo qdrant ;; 23) echo postgresql ;; 24) echo coolify ;;
    25) echo mariadb ;; 26) echo valkey ;; 27) echo nodejs ;; 28) echo python ;; 29) echo hermes ;;
  esac
}
func_of() {
  case "$1" in
    1) echo check_1_install ;; 2) echo check_2_status ;; 3) echo check_3_https ;; 4) echo check_4_n8n ;;
    5) echo check_5_docker ;; 6) echo check_6_resume ;; 7) echo check_7_domain ;; 8) echo check_8_hub64 ;;
    9) echo check_9_timer ;; 10) echo check_10_docker_info ;; 11) echo check_11_nft_reboot ;;
    12) echo check_12_rc_port ;; 13) echo check_13_ssh ;; 14) echo check_14_nextcloud ;;
    15) echo check_15_forgejo ;; 16) echo check_16_wordpress ;; 17) echo check_17_uptimekuma ;;
    18) echo check_18_grafana ;; 19) echo check_19_ghrunner ;; 20) echo check_20_glrunner ;;
    21) echo check_21_openwebui ;; 22) echo check_22_qdrant ;; 23) echo check_23_postgresql ;;
    24) echo check_24_coolify ;; 25) echo check_25_mariadb ;; 26) echo check_26_valkey ;;
    27) echo check_27_nodejs ;; 28) echo check_28_python ;; 29) echo check_29_hermes ;;
  esac
}

# ---------------------------------------------------------------------------------------------

say "target: root@$IP app=$APP mode=${MODE:-default} version=$VERSION"
say "checks: $CHECKS"
code="$(curl_t -sS -o /dev/null -w '%{http_code}' --max-time 180 "https://codeload.github.com/RareCloudio/vps-apps/tar.gz/$VERSION" 2>/dev/null || true)"
if [ "$code" != 200 ]; then
  echo "vps-smoke: codeload answers HTTP $code for $VERSION; push the commit to GitHub first" >&2
  exit 2
fi

passed=0
failed=0
for n in "${ORDER[@]}"; do
  [[ "$SELECTED" == *" $n "* ]] || continue
  REASON=""
  NOTE=""
  FAILED_SEEN=""
  say "check $n $(name_of "$n")"
  if "$(func_of "$n")"; then
    if [ -n "$NOTE" ]; then
      echo "PASS $n $(name_of "$n") ($NOTE)"
    else
      echo "PASS $n $(name_of "$n")"
    fi
    passed=$((passed + 1))
  else
    echo "FAIL $n $(name_of "$n"): ${REASON:-no reason recorded}"
    failed=$((failed + 1))
  fi
done
say "done: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
