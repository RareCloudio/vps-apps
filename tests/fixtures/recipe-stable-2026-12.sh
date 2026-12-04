# shellcheck shell=sh
# First-boot recipe run once by the Virtualizor panel (POSIX sh, run by dash).
# It only leaves files and a systemd timer behind. The timer-driven bootstrap later
# downloads one commit of this repo (the one the stable branch points at, or the commit
# VERSION names) and runs install.sh. Nothing here needs the internet, and nothing here
# prints the password (the recipe log is world-readable).
# bin/render-recipe fills in the app, mode and version (the channel name stable by
# default, so the text stays the same across releases); the panel fills in the
# Virtualizor tokens at provisioning. Panel values only ever sit in QUOTED heredocs,
# so no character in them is interpreted by this shell.
# This text lives in the panel for months: the env file keys and the install.sh
# arguments only ever evolve additively (CONTRIBUTING.md).
set -eu
umask 077

R="${VPS_APPS_ROOT:-}"

mkdir -p "$R/etc/vps-apps" "$R/var/lib/vps-apps" "$R/usr/local/sbin" "$R/etc/systemd/system"

# va_public_ipv4: the server's public IPv4 address, for the app's DNS name and certificate. The
# first global address that is not private (10/8, 172.16/12, 192.168/16, 100.64/10, 169.254/16,
# 127/8, 0/8) on the interface of the default route, else such an address on any interface, else
# the source address of the route to 1.1.1.1 (a private address on a server that has nothing else).
# The route to 1.1.1.1 alone is not enough: on a server with a second, private NIC, DHCP can push a
# host route through that NIC. POSIX sh, the same text in the recipe and the bootstrap (tests check).
va_public_ipv4() {
  va_dev="$(ip -4 route show default 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')"
  va_addr="$(ip -4 -o addr show scope global 2>/dev/null | awk -v dev="$va_dev" '
    $3 == "inet" {
      split($4, a, "/"); split(a[1], o, "."); o1 = o[1] + 0; o2 = o[2] + 0
      if (o1 == 0 || o1 == 10 || o1 == 127 || (o1 == 100 && o2 >= 64 && o2 <= 127) ||
        (o1 == 169 && o2 == 254) || (o1 == 172 && o2 >= 16 && o2 <= 31) || (o1 == 192 && o2 == 168)) next
      d = $2; sub(/@.*/, "", d)
      if (d == dev && on_dev == "") on_dev = a[1]
      if (any == "") any = a[1]
    }
    END { if (on_dev != "") print on_dev; else if (any != "") print any }')"
  if [ -z "$va_addr" ]; then
    va_addr="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.][0-9.]*\).*/\1/p' | head -n 1)"
  fi
  printf '%s\n' "$va_addr"
}

VA_IP="$(va_public_ipv4)"

cat >"$R/etc/vps-apps/env" <<'ENV_END'
APP=docker
MODE=
VERSION=stable
ENV_END
# The panel values come last. A hostname or an email with an embedded newline makes the env file
# invalid, and the bootstrap then ends with failed:args. At provisioning the panel's username token
# holds the customer's email, which becomes the n8n owner login, the Open WebUI admin login or the
# WordPress admin email (the bootstrap passes it on only when it is a plain address). A panel token
# never goes in a comment: the panel fills those in too, and a newline in the value would end the
# comment.
{
  printf 'VA_IP=%s\n' "$VA_IP"
  cat <<'VPS_APPS_HOST_END_7f3a'
VA_HOST={{vps_hostname}}
VPS_APPS_HOST_END_7f3a
  cat <<'VPS_APPS_EMAIL_END_7f3a'
ADMIN_EMAIL={{username}}
VPS_APPS_EMAIL_END_7f3a
} >>"$R/etc/vps-apps/env"

# The password comes from a quoted heredoc, so no character in it is interpreted.
# The heredoc adds one trailing newline, which is removed again.
cat >"$R/etc/vps-apps/password" <<'VPS_APPS_PW_END_7f3a'
{{root_pass}}
VPS_APPS_PW_END_7f3a
truncate -s -1 "$R/etc/vps-apps/password"
chmod 0600 "$R/etc/vps-apps/password"

cat >"$R/usr/local/sbin/vps-apps-bootstrap" <<'VPS_APPS_BOOTSTRAP_END_7f3a'
#!/usr/bin/env bash
# Runs from vps-apps-install.timer every 60 seconds until the install is ready or the
# budget (45 minutes or 30 attempts) is spent. Self-contained until the tarball is extracted.
set -euo pipefail
umask 077

R="${VPS_APPS_ROOT:-}"
ENV_FILE="$R/etc/vps-apps/env"
PW_FILE="$R/etc/vps-apps/password"
STATE="$R/var/lib/vps-apps"
# install.sh's own copy of the password; it removes it when it exits, unless it was killed.
PW_COPY="$STATE/.admin-password"
STATUS_DIR="$STATE/public/.well-known"
STATUS_FILE="$STATUS_DIR/rarecloud-app-status"
FIRST="$STATE/first-attempt"
ATTEMPTS="$STATE/attempts"
LAST_FAILURE="$STATE/last-failure"
# The commit VERSION=stable resolved to on the first attempt: every later attempt installs the same
# one, so a server never mixes two releases.
COMMIT_FILE="$STATE/commit"
MAX_ATTEMPTS=30
MAX_SECONDS=2700
TIMER=vps-apps-install.timer
# Seconds the after-finish step may take: a positive whole number, else 60.
AFTER_FINISH_TIMEOUT=60
if [[ "${VPS_APPS_AFTER_FINISH_TIMEOUT:-}" =~ ^[1-9][0-9]*$ ]]; then
  AFTER_FINISH_TIMEOUT="$VPS_APPS_AFTER_FINISH_TIMEOUT"
fi

current_status() { cat "$STATUS_FILE" 2>/dev/null || true; }

# write_status <value>: atomic replace, same shape as lib/steps.sh set_status.
write_status() {
  local tmp
  mkdir -p "$STATUS_DIR"
  tmp="$(mktemp "$STATE/.status.XXXXXX")"
  printf '%s' "$1" >"$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "$STATUS_FILE"
}

# Reserved bootstrap reasons: download, args, os, timeout, install. They are owned by this
# script and may be overwritten by a later one. install.sh steps must never use them as
# step names: any other failed:<step> comes from install.sh and is kept.
# mark_failed <reason>: writes failed:<reason> unless the status is ready or a failed:<step>
# written by install.sh. A failed write must never stop finish (it shreds the password).
mark_failed() {
  case "$(current_status)" in
    ready) return 0 ;;
    failed:download | failed:args | failed:os | failed:timeout | failed:install) ;;
    failed:*) return 0 ;;
  esac
  write_status "failed:$1" || true
}

# after_finish: the optional lib/after-finish.sh of the installed code, run once the password is
# gone and the timer is off, so later additions need no new recipe. Best effort: a clean environment
# (only PATH, VPS_APPS_ROOT and VPS_APPS_FINAL_STATUS, the status the server ended with), no input,
# umask 022, a timeout, and its exit status ignored. It never stops finish.
after_finish() {
  local hook="$R/opt/vps-apps/current/lib/after-finish.sh" final
  [ -f "$hook" ] || return 0
  final="$(current_status)"
  (
    umask 022
    env -i PATH="$PATH" VPS_APPS_ROOT="$R" VPS_APPS_FINAL_STATUS="$final" \
      timeout --kill-after=5 "$AFTER_FINISH_TIMEOUT" bash "$hook" </dev/null
  ) || echo "vps-apps-bootstrap: $hook failed, ignored" >&2
}

# finish: the timer is switched off and the password (and install.sh's copy of it) is destroyed,
# then the optional after-finish step runs.
finish() {
  local f
  for f in "$PW_FILE" "$PW_COPY"; do
    if [ -e "$f" ]; then shred -u "$f" 2>/dev/null || rm -f "$f"; fi
  done
  systemctl disable --now "$TIMER" || true
  after_finish || true
}

# site_failed: best effort, the HTTPS page then says the install failed instead of "being set up"
# forever. install.sh decides from the site mode and never touches a server in app mode. Nothing
# here may stop finish (it shreds the password).
site_failed() {
  local inst="$R/opt/vps-apps/current/install.sh"
  [ -x "$inst" ] || return 0
  (
    umask 022
    timeout 60 "$inst" --site-failed
  ) || echo "vps-apps-bootstrap: could not switch the page to failed" >&2
}

finish_failed() {
  mark_failed "$1"
  site_failed || true
  finish
}

attempts_made() {
  local n=0
  if [ -f "$ATTEMPTS" ]; then n="$(cat "$ATTEMPTS")"; fi
  echo "$n"
}

seconds_left() {
  local first now
  if [ ! -f "$FIRST" ]; then
    echo "$MAX_SECONDS"
    return 0
  fi
  first="$(cat "$FIRST")"
  now="$(date +%s)"
  echo $((MAX_SECONDS - (now - first)))
}

budget_spent() {
  [ "$(attempts_made)" -ge "$MAX_ATTEMPTS" ] && return 0
  [ "$(seconds_left)" -le 0 ] && return 0
  return 1
}

last_reason() { cat "$LAST_FAILURE" 2>/dev/null || echo timeout; }

# retry_later <reason>: this attempt failed. The timer runs again unless the budget is spent.
retry_later() {
  echo "$1" >"$LAST_FAILURE" || true
  if budget_spent; then finish_failed "$1"; fi
  exit 0
}

# ready is checked first: it must never be overwritten, and the password is destroyed.
if [ "$(current_status)" = ready ]; then
  finish
  exit 0
fi

# The env file is only trusted after it is checked: five known keys and the optional ADMIN_EMAIL,
# each once, APP and MODE plain names (install.sh decides which apps and modes exist, so a new app
# needs no new recipe), and VERSION a 40 character commit or the channel name stable. A missing
# file is final too: a failed redirect would kill this script before any attempt is counted, and the
# timer would run it forever.
bad_env() {
  echo "vps-apps-bootstrap: $ENV_FILE: $1" >&2
  finish_failed args
  exit 2
}
if [ ! -f "$ENV_FILE" ] || [ ! -r "$ENV_FILE" ]; then bad_env "missing or unreadable"; fi
APP="" MODE="" VERSION="" VA_HOST="" VA_IP="" ADMIN_EMAIL=""
seen=" "
while IFS='=' read -r key value; do
  case "$seen" in *" $key "*) bad_env "repeated key $key" ;; esac
  seen="$seen$key "
  case "$key" in
    APP) APP="$value" ;;
    MODE) MODE="$value" ;;
    VERSION) VERSION="$value" ;;
    VA_HOST) VA_HOST="$value" ;;
    VA_IP) VA_IP="$value" ;;
    ADMIN_EMAIL) ADMIN_EMAIL="$value" ;;
    *) bad_env "unknown line" ;;
  esac
done <"$ENV_FILE"
name_re='^[a-z0-9][a-z0-9-]{0,31}$'
[[ "$APP" =~ $name_re ]] || bad_env "APP is not a plain name"
[ -z "$MODE" ] || [[ "$MODE" =~ $name_re ]] || bad_env "MODE is not a plain name"
[[ "$VERSION" =~ ^[0-9a-f]{40}$ ]] || [ "$VERSION" = stable ] ||
  bad_env "VERSION is neither a 40 character commit nor stable"
[[ "$VA_HOST" =~ ^[A-Za-z0-9.-]+$ ]] || bad_env "VA_HOST has characters outside A-Za-z0-9.-"
VA_HOST="${VA_HOST,,}"
# The owner email is optional and never fatal: anything but a plain address (the rule of valid_email
# in lib/common.sh) is dropped, and install.sh then uses admin@<host>. The value is not printed.
ADMIN_EMAIL="${ADMIN_EMAIL,,}"
email_re='^[a-z0-9_%+-]+(\.[a-z0-9_%+-]+)*@([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'
email_local="${ADMIN_EMAIL%@*}"
if [ -n "$ADMIN_EMAIL" ] &&
  ! { [ "${#ADMIN_EMAIL}" -le 254 ] && [ "${#email_local}" -le 64 ] && [[ "$ADMIN_EMAIL" =~ $email_re ]]; }; then
  echo "vps-apps-bootstrap: ADMIN_EMAIL is not a plain address, the owner login will be admin@$VA_HOST" >&2
  ADMIN_EMAIL=""
fi

if budget_spent; then
  finish_failed "$(last_reason)"
  exit 0
fi

mkdir -p "$STATE"
if [ ! -f "$FIRST" ]; then date +%s >"$FIRST"; fi
echo $(($(attempts_made) + 1)) >"$ATTEMPTS"

# va_public_ipv4: the server's public IPv4 address, for the app's DNS name and certificate. The
# first global address that is not private (10/8, 172.16/12, 192.168/16, 100.64/10, 169.254/16,
# 127/8, 0/8) on the interface of the default route, else such an address on any interface, else
# the source address of the route to 1.1.1.1 (a private address on a server that has nothing else).
# The route to 1.1.1.1 alone is not enough: on a server with a second, private NIC, DHCP can push a
# host route through that NIC. POSIX sh, the same text in the recipe and the bootstrap (tests check).
va_public_ipv4() {
  va_dev="$(ip -4 route show default 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')"
  va_addr="$(ip -4 -o addr show scope global 2>/dev/null | awk -v dev="$va_dev" '
    $3 == "inet" {
      split($4, a, "/"); split(a[1], o, "."); o1 = o[1] + 0; o2 = o[2] + 0
      if (o1 == 0 || o1 == 10 || o1 == 127 || (o1 == 100 && o2 >= 64 && o2 <= 127) ||
        (o1 == 169 && o2 == 254) || (o1 == 172 && o2 >= 16 && o2 <= 31) || (o1 == 192 && o2 == 168)) next
      d = $2; sub(/@.*/, "", d)
      if (d == dev && on_dev == "") on_dev = a[1]
      if (any == "") any = a[1]
    }
    END { if (on_dev != "") print on_dev; else if (any != "") print any }')"
  if [ -z "$va_addr" ]; then
    va_addr="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.][0-9.]*\).*/\1/p' | head -n 1)"
  fi
  printf '%s\n' "$va_addr"
}

octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
ip_re="^${octet}(\\.${octet}){3}\$"
if ! [[ "$VA_IP" =~ $ip_re ]]; then
  VA_IP="$(va_public_ipv4)"
  if ! [[ "$VA_IP" =~ $ip_re ]]; then
    echo "vps-apps-bootstrap: no IPv4 address yet" >&2
    retry_later args
  fi
fi

# stable_commit: the commit the stable branch points at, asked of GitHub once and kept in
# COMMIT_FILE (0644, replaced by a rename). A kept value that is not 40 hex is asked again. A
# failed or odd answer is a download failure, retried like one.
# The question goes to git's ref advertisement (what git clone reads first), not to the GitHub API:
# the API allows 60 unauthenticated requests an hour per address, and an exact ref name is
# matched. Each ref is a line "<4 hex length><40 hex commit> <ref>". The first ref line carries the
# capabilities after a NUL (tr ends the line there) and follows the "0000" flush without a newline.
commit_re='^[0-9a-f]{40}$'
stable_commit() {
  local kept="" answer tmp
  [ ! -f "$COMMIT_FILE" ] || kept="$(cat "$COMMIT_FILE" 2>/dev/null || true)"
  if [[ "$kept" =~ $commit_re ]]; then
    COMMIT="$kept"
    return 0
  fi
  if ! answer="$(curl --proto =https -fsSL --retry 2 --max-time 30 \
    'https://github.com/RareCloudio/vps-apps.git/info/refs?service=git-upload-pack' |
    tr '\000' '\n' |
    sed -n 's/^\(0000\)\{0,1\}[0-9a-f]\{4\}\([0-9a-f]\{40\}\) refs\/heads\/stable$/\2/p')" ||
    ! [[ "$answer" =~ $commit_re ]]; then
    echo "vps-apps-bootstrap: could not look up the stable commit" >&2
    return 1
  fi
  # Called in a condition, where errexit does not apply: every step is checked.
  tmp="$(mktemp "$STATE/.commit.XXXXXX")" || return 1
  if ! { printf '%s\n' "$answer" >"$tmp" && chmod 0644 "$tmp" && mv -f "$tmp" "$COMMIT_FILE"; }; then
    rm -f "$tmp"
    return 1
  fi
  COMMIT="$answer"
}

COMMIT="$VERSION"
if [ "$VERSION" = stable ] && ! stable_commit; then
  mark_failed download
  retry_later download
fi

CODE="$R/opt/vps-apps/$COMMIT"
if [ ! -x "$CODE/install.sh" ]; then
  mkdir -p "$R/opt/vps-apps"
  work="$(mktemp -d "$R/opt/vps-apps/.dl.XXXXXX")"
  mkdir "$work/src"
  if ! curl --proto =https -fsSL --retry 2 --max-time 120 -o "$work/src.tar.gz" \
    "https://codeload.github.com/RareCloudio/vps-apps/tar.gz/${COMMIT}" ||
    ! tar -xzf "$work/src.tar.gz" -C "$work/src" --strip-components=1; then
    rm -rf "$work"
    mark_failed download
    retry_later download
  fi
  rm -rf "$CODE"
  mv "$work/src" "$CODE"
  rm -rf "$work"
fi
ln -sfn "$CODE" "$R/opt/vps-apps/current"

args=(--app "$APP" --host "$VA_HOST" --ip "$VA_IP" --password-file "$PW_FILE")
[ -z "$MODE" ] || args+=(--mode "$MODE")
[ -z "$ADMIN_EMAIL" ] || args+=(--admin-email "$ADMIN_EMAIL")

# Contract: install.sh runs with umask 022; every secret file it or this script writes
# gets an explicit chmod (the password file is 0600).
umask 022
write_status installing || true
left="$(seconds_left)"
[ "$left" -ge 1 ] || left=1
rc=0
timeout --kill-after=30 "$left" "$R/opt/vps-apps/current/install.sh" "${args[@]}" || rc=$?

case "$rc" in
  0)
    finish
    exit 0
    ;;
  2)
    finish_failed args
    exit 2
    ;;
  3)
    finish_failed os
    exit 3
    ;;
  124 | 137) retry_later timeout ;;
  *) retry_later install ;;
esac
VPS_APPS_BOOTSTRAP_END_7f3a
chmod 0755 "$R/usr/local/sbin/vps-apps-bootstrap"

# No [Install] section on the service: boot never waits on it, the timer starts it.
cat >"$R/etc/systemd/system/vps-apps-install.service" <<'UNIT_END'
[Unit]
Description=RareCloud app installer
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vps-apps-bootstrap
UNIT_END

cat >"$R/etc/systemd/system/vps-apps-install.timer" <<'UNIT_END'
[Unit]
Description=Run the RareCloud app installer until it is ready

[Timer]
OnBootSec=30
OnUnitInactiveSec=60
AccuracySec=1s

[Install]
WantedBy=timers.target
UNIT_END
chmod 0644 "$R/etc/systemd/system/vps-apps-install.service" "$R/etc/systemd/system/vps-apps-install.timer"

# needrestart runs at the end of every apt run and must never restart the installer: systemctl would
# wait for the new run, and the new run for the dpkg lock that apt run holds. Written before the
# timer can start the installer, through a temp name that its conf.d/*.conf never reads. The same
# bytes as base/files/needrestart-vps-apps.conf, which install.sh and rc update write (tests check).
(
  umask 022
  mkdir -p "$R/etc/needrestart/conf.d"
)
cat >"$R/etc/needrestart/conf.d/vps-apps.conf.tmp" <<'VPS_APPS_NEEDRESTART_END_7f3a'
# vps-apps: the units needrestart must never restart after a package upgrade.
# Written by vps-apps (the first-boot recipe, install.sh and rc update) and replaced whole each time.
# needrestart evaluates every /etc/needrestart/conf.d/*.conf after needrestart.conf, so these lines
# add keys to its override_rc defaults. A key set to 0 means: do not restart.
#
# The installer runs apt. A restart of this oneshot unit waits until the new run has finished, and
# that run waits for the dpkg lock that the apt run which called needrestart still holds.
$nrconf{override_rc}->{qr(^vps-apps-install\.service$)} = 0;
# A runner registration uses a request the page hands over once; a restart loses it.
$nrconf{override_rc}->{qr(^vps-apps-(ghrunner|glrunner)-register\.service$)} = 0;
# A new Qdrant API key, asked for once from the server page: a restart would cut the change halfway.
$nrconf{override_rc}->{qr(^vps-apps-qdrant-newkey\.service$)} = 0;
# The PostgreSQL certificate sync, twice a day: a restart only runs it again, and the upgrade waits
# for it.
$nrconf{override_rc}->{qr(^vps-apps-postgresql-cert\.service$)} = 0;
# A new PostgreSQL password, asked for once from the server page: a restart would cut the change
# halfway.
$nrconf{override_rc}->{qr(^vps-apps-postgresql-newpass\.service$)} = 0;
# The check at boot that makes the PostgreSQL password files agree with the password in force: a
# restart would cut it halfway, and the upgrade waits for it.
$nrconf{override_rc}->{qr(^vps-apps-postgresql-recover\.service$)} = 0;
# The weekly Docker prune: a restart only runs it again, and the upgrade waits for it.
$nrconf{override_rc}->{qr(^vps-apps-docker-prune\.service$)} = 0;
# vps-apps-ghrunner.service, the long-running GitHub runner, is restarted as usual: a restart of it
# does not wait on apt, and it is how the runner picks up a patched library.
# vps-apps-auth.service, the server page's password check, is restarted as usual too: it picks up a
# patched libcrypt or Python, and a restart only forgets the locks on wrong passwords.
VPS_APPS_NEEDRESTART_END_7f3a
chmod 0644 "$R/etc/needrestart/conf.d/vps-apps.conf.tmp"
mv -f "$R/etc/needrestart/conf.d/vps-apps.conf.tmp" "$R/etc/needrestart/conf.d/vps-apps.conf"

systemctl daemon-reload
systemctl enable --now vps-apps-install.timer
