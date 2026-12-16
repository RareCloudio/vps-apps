#!/usr/bin/env bash
# The "valkey" app: Valkey (the open-source fork of Redis), reachable on <host>:6379 over TLS only,
# with the certificate the proxy obtains for the server's own name, and the server page that shows
# the connection details. Sourced by install.sh and by rc, never executed. It implements the hook
# contract described in apps/docker/app.sh. It follows the mariadb app step for step; where Valkey
# differs, the comment says how.
#
# The order that keeps it safe: before exposure Valkey listens on no TCP port at all (port 0 and no
# tls-port: compose.setup.yml) and publishes none, only its unix socket inside the container, so its
# accounts are proved over the socket where nobody else can reach. Exposed (compose.expose.yml), its
# one TCP port is tls-port 6379, with the certificate for the server's name: Valkey does not start
# when it cannot load the pair, and a client that does not start TLS gets its connection closed
# before Valkey reads anything from it. The firewall opens 6379 last.
#
# The accounts are in an ACL file (conf/users.acl, valkey_acl_text), which holds the SHA-256 hash of
# each password (Valkey's "#<hash>" form), never a password:
#   - default: off, with no password and no right. A client that does not log in runs nothing (every
#     command answers NOAUTH), and AUTH as default fails.
#   - app: the customer's account, with every key, every pub/sub channel and every command
#     (~* &* +@all) but the ones listed in VA_VALKEY_APP_DENIED, which change the server rather than
#     the data: the accounts (ACL, but ACL WHOAMI), the settings (CONFIG SET and CONFIG REWRITE: a
#     client could otherwise reopen the plain-text port, turn persistence off or change the policy
#     outside rc), MODULE and DEBUG (also off server-wide), SHUTDOWN, replication (REPLICAOF and
#     SLAVEOF, which would replace every key with another server's, and SYNC, PSYNC and REPLCONF,
#     the replication protocol, which this server does not offer), FAILOVER, MIGRATE (it makes the
#     server connect to any address a client names), PFDEBUG and PFSELFTEST (HyperLogLog
#     internals, not for applications), SCRIPT DEBUG (the Lua debugger: in its SYNC mode it blocks
#     the whole server while a client steps through a script) and CLIENT PAUSE and CLIENT UNPAUSE
#     (they stop every other client). No queue, cache or session framework runs any of them.
#     Everything a queue, a cache or a session store uses stays: EVAL, EVALSHA, SCRIPT LOAD, EXISTS,
#     FLUSH and KILL, and FUNCTION (BullMQ, Laravel's queue and Horizon, Sidekiq), MULTI,
#     CLIENT SETNAME and CLIENT LIST (BullMQ's worker list), INFO and CONFIG GET (BullMQ reads the
#     eviction policy, ioredis's ready check runs INFO), KEYS, SCAN, FLUSHDB and FLUSHALL (Laravel's
#     cache:clear), pub/sub, streams, blocking pops and BGSAVE.
#   - vps-apps: the server's own account, for ACL LOAD (a new password) and INFO (the readiness
#     check) and nothing else: no key, no channel. Even with its password it can only make Valkey
#     read root's ACL file again. Its password, 32 random bytes in hex, is in internal-password
#     (root 0600) and reaches valkey-cli in the environment of one docker compose exec.
#
# The image is the official valkey/valkey image on the tag of one major version (9), pinned by digest
# like every image. Within a major version Valkey reads the data files of every earlier release, so
# rc update moves to the newest 9.x, and never to another major (app_update_env).
#
# What app_prepare keeps on the host, under /opt/vps-apps-data/valkey:
#   - internal-password: the vps-apps account's password, made once, root 0600.
#   - the app password: 32 random bytes in hex, made once, kept in /root/vps-apps-credentials.txt
#     (root 0600, the source of truth) and in the page's copy, page-key/password (root:vps-apps-page
#     0640 in a root:vps-apps-page 0750 directory). Nowhere else: no compose file, .env, environment
#     or command line; the ACL file has its hash.
#   - the directory itself is root's, 0700: only root on the host goes in (valkey_prepare_data_dir).
#   - conf/: the ACL file, owned by the image's valkey uid (VALKEY_UID in the .env, read from the
#     image once), mode 0600 in a 0700 directory, mounted read-only.
#   - tls/: where the certificate and key for the server's name go, owned by VALKEY_UID, 0700,
#     mounted read-only. tls-stage/: root's, 0700, where certsync stages the copies.
#   - .env (0600), made once: the pinned images, the page's user, VALKEY_UID and VALKEY_GID, the site
#     names, maxmemory from the RAM at install and the eviction policy.

VA_APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=apps/_page-common/page.sh
. "$VA_APP_DIR/../_page-common/page.sh"
# The tag this code installs and rc update resolves again: one Valkey major version.
VA_VALKEY_IMAGE_REF="valkey/valkey:9"
# The major version that tag follows, as VALKEY_VERSION in the image names it.
VA_VALKEY_MAJOR="9"
# The customer's account, and the server's own.
VA_VALKEY_USER="app"
VA_VALKEY_INTERNAL_USER="vps-apps"
# The socket inside the container (compose.yml's tmpfs).
VA_VALKEY_SOCKET=/run/valkey/valkey.sock
# What app may not run (the header of this file says why), in ACL syntax, after +@all.
VA_VALKEY_APP_DENIED="-acl +acl|whoami -config|set -config|rewrite -module -debug -shutdown -replicaof -slaveof -sync -psync -replconf -failover -migrate -pfdebug -pfselftest -script|debug -client|pause -client|unpause"
# Every valkey-cli this app runs (a probe, ACL LOAD, the readiness check) runs under timeout in its
# own container, for at most this many seconds: a client that gets no answer ends, so no install
# step, rc restart, rc update or new password waits for ever, and a one-off container's --rm
# removes it.
VA_VALKEY_CLI_TIMEOUT=15
# The eviction policies Valkey 9 takes (maxmemory-policy), noeviction first: the default.
VA_VALKEY_POLICIES="noeviction allkeys-lru allkeys-lfu allkeys-random volatile-lru volatile-lfu volatile-random volatile-ttl"

app_data_dir() {
  p /opt/vps-apps-data/valkey
}

app_compose_files() {
  printf '%s\n' "$VA_APP_DIR/compose.yml"
  if [ -f "$(app_data_dir)/exposed" ]; then
    printf '%s\n' "$VA_APP_DIR/compose.expose.yml"
  else
    printf '%s\n' "$VA_APP_DIR/compose.setup.yml"
  fi
}

# app_compose <docker compose args...>
app_compose() {
  compose_run "$(app_data_dir)/.env" "$@"
}

# The page's paths on the host: the inbox (the page's) on /run, the password's copy, and the
# status the page shows.
valkey_run_dir() {
  p /run/vps-apps-valkey
}

valkey_page_password_file() {
  printf '%s/page-key/password' "$(app_data_dir)"
}

valkey_cred_file() {
  p /root/vps-apps-credentials.txt
}

valkey_internal_password_file() {
  printf '%s/internal-password' "$(app_data_dir)"
}

valkey_acl_file() {
  printf '%s/conf/users.acl' "$(app_data_dir)"
}

# valkey_new_secret: 32 random bytes as 64 lowercase hex characters.
valkey_new_secret() {
  local s
  s="$(openssl rand -hex 32)" || return 1
  [[ "$s" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s' "$s"
}

# valkey_hash <password>: the SHA-256 of the password, as Valkey's ACL file takes it after "#".
# printf is a builtin: the password reaches sha256sum on its stdin, never on a command line.
valkey_hash() {
  local h
  h="$(printf '%s' "$1" | sha256sum)" || return 1
  h="${h%% *}"
  [[ "$h" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s' "$h"
}

# valkey_write_internal_password: the vps-apps account's password file, made once, root 0600. A file
# that holds a value of the generated shape is kept.
valkey_write_internal_password() {
  local f s
  f="$(valkey_internal_password_file)"
  if [ -f "$f" ] && [[ "$(cat "$f")" =~ ^[0-9a-f]{64}$ ]]; then
    chmod 0600 "$f"
    return
  fi
  s="$(valkey_new_secret)" || return 1
  (
    umask 077
    printf '%s\n' "$s" | write_atomic "$f" 0600
  )
}

# valkey_internal_password: the vps-apps account's password; fails, printing nothing, without one of
# the generated shape.
valkey_internal_password() {
  local pw=""
  IFS= read -r pw 2>/dev/null <"$(valkey_internal_password_file)" || [ -n "$pw" ] || return 1
  [[ "$pw" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$pw"
}

# valkey_password: the app password recorded in /root/vps-apps-credentials.txt. Fails, and prints
# nothing, without one of the generated shape (64 lowercase hex characters).
valkey_password() {
  local f pw
  f="$(valkey_cred_file)"
  [ -f "$f" ] || return 1
  pw="$(sed -n 's/^Password: //p' "$f" | head -n 1)"
  [[ "$pw" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$pw"
}

# valkey_write_credentials <password>: /root/vps-apps-credentials.txt with the connection details and
# the password (root 0600, written whole: the server runs this one app), and the page's copy
# (root:vps-apps-page 0640), each replaced atomically. Only a password of the generated shape is
# written. printf and the function call are in this shell: the password is on no command line.
valkey_write_credentials() {
  local pw="$1" cred
  [[ "$pw" =~ ^[0-9a-f]{64}$ ]] || return 1
  cred="$(valkey_cred_file)"
  (
    umask 077
    mkdir -p "$(dirname "$cred")" &&
      printf 'Valkey, generated on this server\nServer page: https://%s/_server/ (log in with the server'"'"'s root password)\nHost: %s\nPort: 6379\nUser: %s\nPassword: %s\nURL: rediss://%s:%s@%s:6379\nTLS only: a client must use TLS and verify the certificate for %s against the system'"'"'s CA certificates.\n' \
        "$VA_HOST" "$VA_HOST" "$VA_VALKEY_USER" "$pw" "$VA_VALKEY_USER" "$pw" "$VA_HOST" "$VA_HOST" | write_atomic "$cred" 0600
  ) || return 1
  printf '%s\n' "$pw" | page_install_file "$(valkey_page_password_file)" 0640 "root:$VA_PAGE_USER"
}

valkey_status_file() {
  printf '%s/page-status/status.json' "$(app_data_dir)"
}

# valkey_page_host_file: the server's own name for the page, the one Valkey's certificate is for.
valkey_page_host_file() {
  printf '%s/page-status/host' "$(app_data_dir)"
}

# valkey_page_policy_file: the eviction policy in force, for the page.
valkey_page_policy_file() {
  printf '%s/page-status/policy' "$(app_data_dir)"
}

# valkey_write_status <state> <message>: the status the page shows, replaced atomically, mode 0644.
# state is none, working, done or failed. Never carries a password.
valkey_write_status() {
  local f
  f="$(valkey_status_file)"
  mkdir -p "$(dirname "$f")" || return 1
  jq -n --arg s "$1" --arg m "$2" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{state: $s, message: $m, updated: $t}' | write_atomic "$f" 0644
}

# valkey_prepare_page: what the host keeps for the page, as mariadb_prepare_page: the page's user
# and the password check (page_auth_prepare); /run/vps-apps-valkey/inbox (the page user's, 0700) and
# work (root's, 0700), now and at every boot; the password copy's directory (root:vps-apps-page
# 0750); the status directory (0755) with the server's name and, the first time, an empty status.
valkey_prepare_page() {
  local uid gid run keydir status_dir tmpfiles host_file
  page_auth_prepare || return 1
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  run="$(valkey_run_dir)"
  keydir="$(dirname "$(valkey_page_password_file)")"
  status_dir="$(app_data_dir)/page-status"
  if ! { mkdir -p "$run/inbox" "$run/work" "$keydir" "$status_dir" && chmod 0755 "$run" "$status_dir" &&
    chown "$uid:$gid" "$run/inbox" && chmod 0700 "$run/inbox" "$run/work" &&
    chown "root:$VA_PAGE_USER" "$keydir" && chmod 0750 "$keydir"; }; then
    log "valkey: cannot make the page's directories"
    return 1
  fi
  host_file="$(valkey_page_host_file)"
  if [ "$(cat "$host_file" 2>/dev/null)" != "$VA_HOST" ]; then
    printf '%s\n' "$VA_HOST" | write_atomic "$host_file" 0644 || return 1
  fi
  if [ ! -f "$(valkey_status_file)" ]; then
    valkey_write_status none "" || return 1
  fi
  tmpfiles="$(p /etc/tmpfiles.d)"
  mkdir -p "$tmpfiles" || return 1
  write_atomic "$tmpfiles/vps-apps-valkey.conf" 0644 <<CONF
# vps-apps valkey: the server page's inbox and the root unit's work directory (tmpfs).
d /run/vps-apps-valkey 0755 root root -
d /run/vps-apps-valkey/inbox 0700 $VA_PAGE_USER $VA_PAGE_USER -
d /run/vps-apps-valkey/work 0700 root root -
CONF
}

# app_site_addrs: the server's own name first, then every valid extra domain from
# /etc/vps-apps/domains (one per line), separated by spaces. The caddy label uses it byte for byte.
app_site_addrs() {
  local addrs="$VA_HOST" f line
  f="$(p /etc/vps-apps/domains)"
  if [ -f "$f" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      if valid_hostname "$line" && [ "$line" != "$VA_HOST" ] && [[ " $addrs " != *" $line "* ]]; then
        addrs+=" $line"
      fi
    done <"$f"
  fi
  printf '%s' "$addrs"
}

# valkey_memory: maxmemory from the RAM, in whole MB: half of MemTotal, less 128 MB, and never less
# than 64 MB. Valkey keeps every key in memory, and it forks for each RDB snapshot and AOF rewrite: a
# child shares the parent's pages until one is written, so a busy server needs up to twice its data
# for the length of a save. Half leaves that room, and the 128 MB the proxy, the page and the system
# take on a small server (1 GB: about 350 MB for data). Fails when /proc/meminfo has no MemTotal.
valkey_memory() {
  local kib mb
  kib="$(awk '$1 == "MemTotal:" { print $2; exit }' "$(p /proc/meminfo)" 2>/dev/null)"
  if ! [[ "$kib" =~ ^[1-9][0-9]*$ ]]; then
    log "valkey: cannot read MemTotal from /proc/meminfo"
    return 1
  fi
  mb=$((kib / 2048 - 128))
  [ "$mb" -ge 64 ] || mb=64
  printf '%smb\n' "$mb"
}

# valkey_image_ids <image>: "<uid> <gid>" of the user valkey in the image, from a one-off container
# with no network. Fails unless both are numbers other than 0.
valkey_image_ids() {
  local out uid gid
  out="$(docker run --rm --network none --entrypoint sh "$1" -c 'id -u valkey; id -g valkey')" || return 1
  uid="$(sed -n 1p <<<"$out")"
  gid="$(sed -n 2p <<<"$out")"
  if ! [[ "$uid" =~ ^[1-9][0-9]*$ ]] || ! [[ "$gid" =~ ^[1-9][0-9]*$ ]]; then
    log "valkey: the image's valkey user has no usable uid and gid"
    return 1
  fi
  printf '%s %s\n' "$uid" "$gid"
}

# valkey_env_get <key>: a value from the app's .env, read as data.
valkey_env_get() {
  sed -n "s/^$1=//p" "$(app_data_dir)/.env" 2>/dev/null | head -n 1
}

# valkey_write_env: the .env from env.tmpl, mode 0600. The images and the valkey user's ids are
# resolved before it is written, so a failure leaves no .env.
valkey_write_env() {
  local data line out="" key image page_image uid gid ids mem
  data="$(app_data_dir)"
  image="$(resolve_image_digest "$VA_VALKEY_IMAGE_REF")" || return 1
  page_image="$(resolve_image_digest "$VA_PAGE_IMAGE_REF")" || return 1
  ids="$(valkey_image_ids "$image")" || return 1
  mem="$(valkey_memory)" || return 1
  uid="$(id -u "$VA_PAGE_USER")" || return 1
  gid="$(id -g "$VA_PAGE_USER")" || return 1
  local -A vars=(
    [VALKEY_IMAGE]="$image" [VALKEY_IMAGE_REF]="$VA_VALKEY_IMAGE_REF"
    [PAGE_IMAGE]="$page_image" [PAGE_IMAGE_REF]="$VA_PAGE_IMAGE_REF" [PAGE_UID]="$uid" [PAGE_GID]="$gid"
    [VALKEY_UID]="${ids% *}" [VALKEY_GID]="${ids#* }" [VA_SITE_ADDRS]="$(app_site_addrs)"
    [VALKEY_MAXMEMORY]="$mem" [VALKEY_MAXMEMORY_POLICY]=noeviction
  )
  while IFS= read -r line || [ -n "$line" ]; do
    for key in "${!vars[@]}"; do
      line="${line//@${key}@/"${vars[$key]}"}"
    done
    out+="$line"$'\n'
  done <"$VA_APP_DIR/env.tmpl"
  printf '%s' "$out" | write_atomic "$data/.env" 0600
}

# valkey_prepare_data_dir: the data directory, root's, 0700. Only root on the host goes in: the
# containers get their files through bind mounts, which dockerd (root) sets up. conf/ and tls/ inside
# it belong to the image's valkey uid, which may be a system account's on the host; with the data
# directory closed, no process of that account can read the files or change them.
valkey_prepare_data_dir() {
  local data
  data="$(app_data_dir)"
  if ! { mkdir -p "$data" && chown root:root "$data" && chmod 0700 "$data"; }; then
    log "valkey: cannot make the data directory"
    return 1
  fi
}

# valkey_ids: "<uid> <gid>" from the .env; fails without two numbers other than 0.
valkey_ids() {
  local uid gid
  uid="$(valkey_env_get VALKEY_UID)"
  gid="$(valkey_env_get VALKEY_GID)"
  if ! [[ "$uid" =~ ^[1-9][0-9]*$ ]] || ! [[ "$gid" =~ ^[1-9][0-9]*$ ]]; then
    log "valkey: the .env has no VALKEY_UID and VALKEY_GID, the image's valkey user"
    return 1
  fi
  printf '%s %s\n' "$uid" "$gid"
}

# valkey_prepare_dirs: conf/ and tls/, owned by the valkey user from the .env, mode 0700. Their
# content is kept.
valkey_prepare_dirs() {
  local ids dir
  ids="$(valkey_ids)" || return 1
  for dir in "$(app_data_dir)/conf" "$(app_data_dir)/tls"; do
    if ! { mkdir -p "$dir" && chown "${ids% *}:${ids#* }" "$dir" && chmod 0700 "$dir"; }; then
      log "valkey: cannot make $dir"
      return 1
    fi
  done
}

# valkey_acl_text <password>: the ACL file for this app password, with the vps-apps account's
# password from internal-password: hashes only. Fails without a password of the generated shape.
valkey_acl_text() {
  local h
  [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]] || return 1
  h="$(valkey_hash "$1")" || return 1
  valkey_acl_text_for_hash "$h"
}

# valkey_acl_text_for_hash <hash>: the same, with app's password given by its SHA-256 hash (64 hex).
valkey_acl_text_for_hash() {
  local ih ipw
  [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]] || return 1
  ipw="$(valkey_internal_password)" || return 1
  ih="$(valkey_hash "$ipw")" || return 1
  printf 'user default off resetpass resetkeys resetchannels -@all\n'
  printf 'user %s on #%s ~* &* +@all %s\n' "$VA_VALKEY_USER" "$1" "$VA_VALKEY_APP_DENIED"
  printf 'user %s on #%s resetkeys resetchannels -@all +acl|load +info\n' "$VA_VALKEY_INTERNAL_USER" "$ih"
}

# valkey_install_acl <text>: the ACL file with this text, owned by the valkey user, 0600, replaced by
# rename (page_install_file gives the temp file its owner and mode first), and left alone when it
# already holds exactly that. Valkey reads it at start and at ACL LOAD.
valkey_install_acl() {
  local ids
  ids="$(valkey_ids)" || return 1
  printf '%s\n' "$1" | page_install_file "$(valkey_acl_file)" 0600 "${ids% *}:${ids#* }"
}

# valkey_write_acl <password>: the ACL file for this password (valkey_acl_text).
valkey_write_acl() {
  local text
  text="$(valkey_acl_text "$1")" || return 1
  valkey_install_acl "$text"
}

# valkey_acl_app_hash: the hash of app's password in the ACL file, as it is on disk: the first
# #<64 hex> on app's line, wherever it stands and in either case, given in lowercase (the form this
# app writes). Nothing when app's line has none, or there is no file.
valkey_acl_app_hash() {
  awk -v u="$VA_VALKEY_USER" '
    $1 == "user" && $2 == u {
      for (i = 3; i <= NF; i++) {
        if (length($i) == 65 && $i ~ /^#[0-9A-Fa-f]+$/) { print tolower(substr($i, 2)); exit }
      }
      exit
    }' "$(valkey_acl_file)" 2>/dev/null || true
}

# valkey_prepare_credentials: the credentials file and the page's copy with the recorded password,
# or a new generated one when none is recorded, and the ACL file with its hash. app_prepare runs it
# under the new-password lock (valkey_with_lock), so it never writes between a password change and
# that change's own write of the files.
valkey_prepare_credentials() {
  local pw
  pw="$(valkey_password)" || pw="$(valkey_new_secret)" || return 1
  valkey_write_credentials "$pw" || return 1
  valkey_write_acl "$pw"
}

# app_prepare: the internal password and the app password (made once, kept on a re-run), the
# page's paths, the .env (made once, so the pinned digests, the valkey user's ids and maxmemory stay
# on a re-run), conf/ with the ACL file and tls/, the certificate's timer and the new-password
# units. No container is started and no port published.
app_prepare() {
  valkey_prepare_data_dir || return 1
  valkey_write_internal_password || return 1
  valkey_prepare_page || return 1
  if [ ! -f "$(app_data_dir)/.env" ]; then
    valkey_write_env || return 1
  fi
  valkey_prepare_dirs || return 1
  if ! valkey_with_lock valkey_prepare_credentials; then
    log "valkey: cannot write the credentials file, the page's copy and the ACL file"
    return 1
  fi
  valkey_write_page_policy || return 1
  valkey_install_cert_units || return 1
  valkey_install_newpass_units
}

app_up_setup() {
  # Valkey alone: the page starts only in app_expose, once there is something safe to show.
  app_compose up -d valkey
}

# valkey_cli_socket <user> <password> <args...>: valkey-cli in Valkey's container, over its socket,
# logged in as <user>. The password is exported only in the subshell that runs the exec, as
# REDISCLI_AUTH, which valkey-cli reads, and named on docker compose's command line without a value,
# so it is on no command line, here or in the container. -e: valkey-cli exits 1 when the command
# fails (an AUTH that fails included); without it, it exits 0. Bounded by VA_VALKEY_CLI_TIMEOUT: a
# client that gets no answer exits 124, with no output.
valkey_cli_socket() {
  local user="$1" pw="$2"
  shift 2
  [[ "$pw" =~ ^[0-9a-f]{64}$ ]] || return 1
  (
    # shellcheck disable=SC2030 # local to this subshell on purpose: it must not outlive the client
    export REDISCLI_AUTH="$pw"
    app_compose exec -T -e REDISCLI_AUTH valkey timeout "$VA_VALKEY_CLI_TIMEOUT" valkey-cli -s "$VA_VALKEY_SOCKET" \
      --user "$user" -e "$@"
  )
}

# valkey_internal <args...>: a command as the vps-apps account, over the socket.
valkey_internal() {
  local ipw
  ipw="$(valkey_internal_password)" || return 1
  valkey_cli_socket "$VA_VALKEY_INTERNAL_USER" "$ipw" "$@"
}

# valkey_ready: Valkey answers the vps-apps account on its socket, with its data loaded (INFO
# persistence says loading:0: while Valkey reads its AOF at start it answers LOADING to most
# commands).
valkey_ready() {
  local out
  out="$(valkey_internal INFO persistence 2>/dev/null)" || return 1
  grep -q '^loading:0' <<<"$out"
}

# valkey_wait_ready: wait, bounded by VA_VALKEY_WAIT (300 seconds), until Valkey is ready.
valkey_wait_ready() {
  local deadline
  deadline=$((SECONDS + ${VA_VALKEY_WAIT:-300}))
  until valkey_ready; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "valkey: not ready on its socket"
      return 1
    fi
    sleep "${VA_VALKEY_INTERVAL:-2}"
  done
}

# valkey_acl_load: Valkey reads the ACL file again (ACL LOAD as vps-apps). A file it cannot take
# changes nothing: Valkey keeps the rules it had and answers with an error. Connections already
# logged in keep their session (checked on 9.2.2).
valkey_acl_load() {
  local out
  out="$(valkey_internal ACL LOAD 2>&1)" && [ "$out" = OK ] && return 0
  out="${out//[^[:print:]]/}"
  log "valkey: ACL LOAD failed${out:+ (${out:0:300})}"
  return 1
}

# valkey_reason <output>: the line of the client's or docker's output that says why it failed (the
# first that names an error, else the first), printable characters only, at most 300, for the log.
valkey_reason() {
  local line
  line="$(grep -m 1 -iE 'error|fail|could not|denied|noauth|wrongpass|noperm' <<<"$1")" || line="$(grep -m 1 . <<<"$1")" || line=""
  line="${line//[^[:print:]]/}"
  printf '%s' "${line:0:300}"
}

# valkey_refused_password <output>: the client's output is Valkey's own refusal of a user and
# password (WRONGPASS), which it sends only once the connection is up.
valkey_refused_password() {
  [[ "$1" == *"WRONGPASS invalid username-password pair or user is disabled."* ]]
}

# valkey_socket_check <password>: whether app logs in with it over the socket: 0 it does, 1 Valkey
# refused the password (WRONGPASS), 2 anything else (the container does not answer, no client), which
# says nothing about the password.
valkey_socket_check() {
  local out rc=0
  [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]] || return 2
  out="$(valkey_cli_socket "$VA_VALKEY_USER" "$1" PING 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ] && [ "$(tail -n 1 <<<"$out")" = PONG ]; then
    return 0
  fi
  if valkey_refused_password "$out"; then
    return 1
  fi
  valkey_reason "$out" >&2
  return 2
}

# valkey_default_refused: a client that does not log in runs nothing on the socket: Valkey answers
# NOAUTH, so the default account takes no command.
valkey_default_refused() {
  local out rc=0
  out="$(app_compose exec -T valkey timeout "$VA_VALKEY_CLI_TIMEOUT" valkey-cli -s "$VA_VALKEY_SOCKET" -e PING 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] && [[ "$out" == *"NOAUTH Authentication required."* ]]
}

# valkey_app_fenced: app may not change the server: CONFIG SET and ACL DELUSER (both no-ops when
# allowed: appendonly is yes already, and the account it names does not exist) are refused with
# NOPERM, read over the socket.
valkey_app_fenced() {
  local pw out
  pw="$(valkey_password)" || return 1
  out="$(valkey_cli_socket "$VA_VALKEY_USER" "$pw" CONFIG SET appendonly yes 2>&1)" && return 1
  [[ "$out" == *"NOPERM"* ]] || return 1
  out="$(valkey_cli_socket "$VA_VALKEY_USER" "$pw" ACL DELUSER vps-apps-probe 2>&1)" && return 1
  [[ "$out" == *"NOPERM"* ]]
}

# app_create_admin <password-file>: the accounts are in the ACL file app_prepare wrote; this has
# Valkey read it (ACL LOAD) and proves it over the socket: app logs in with the recorded password,
# and a client that does not log in runs nothing. On a rerun the same proofs pass. The password file
# is read for one thing only: the page login's fallback, the install password's hash, for a server
# whose root has no password (page_set_install_password).
app_create_admin() {
  local pw
  if ! pw="$(valkey_password)"; then
    log "valkey: no generated app password in the credentials file"
    return 1
  fi
  valkey_wait_ready || return 1
  valkey_acl_load || return 1
  if ! valkey_socket_check "$pw" 2>/dev/null; then
    log "valkey: the app password does not log in over the socket"
    return 1
  fi
  if ! valkey_default_refused; then
    log "valkey: a client that does not log in is not refused"
    return 1
  fi
  page_set_install_password "$1"
}

# --- The eviction policy (rc valkey policy) ------------------------------------------------------

# valkey_policy: the policy in the .env.
valkey_policy() {
  valkey_env_get VALKEY_MAXMEMORY_POLICY
}

# valkey_policy_ok <policy>: one of VA_VALKEY_POLICIES.
valkey_policy_ok() {
  [[ " $VA_VALKEY_POLICIES " == *" ${1:-} "* ]] && [ -n "${1:-}" ]
}

# valkey_write_page_policy: page-status/policy, the policy in the .env for the page, 0644, left alone
# when it already says so.
valkey_write_page_policy() {
  local f pol
  f="$(valkey_page_policy_file)"
  pol="$(valkey_policy)"
  valkey_policy_ok "$pol" || pol=noeviction
  [ "$(cat "$f" 2>/dev/null)" != "$pol" ] || return 0
  mkdir -p "$(dirname "$f")" || return 1
  printf '%s\n' "$pol" | write_atomic "$f" 0644
}

# valkey_set_policy <policy>: the policy in the .env (every other line kept), then Valkey recreated
# with it (a restart of a few seconds: clients reconnect; the data comes back from the AOF) and
# waited for; the page shows the new policy only once Valkey was recreated with it. Refuses a name
# that is not one of VA_VALKEY_POLICIES (2), and fails (1) without a readable .env, writing none: a
# .env holding only the policy would not start Valkey.
valkey_set_policy() {
  local env_file text line out="" found=""
  if ! valkey_policy_ok "${1:-}"; then
    echo "rc valkey policy: the policy is one of: $VA_VALKEY_POLICIES" >&2
    return 2
  fi
  env_file="$(app_data_dir)/.env"
  if [ ! -f "$env_file" ] || ! text="$(cat "$env_file")" || [ -z "$text" ]; then
    echo "rc valkey policy: $env_file is missing or cannot be read: nothing changed" >&2
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" == VALKEY_MAXMEMORY_POLICY=* ]]; then
      line="VALKEY_MAXMEMORY_POLICY=$1"
      found=yes
    fi
    out+="$line"$'\n'
  done <<<"$text"
  [ -n "$found" ] || out+="VALKEY_MAXMEMORY_POLICY=$1"$'\n'
  printf '%s' "$out" | write_atomic "$env_file" 0600 || return 1
  app_compose up -d valkey || return 1
  valkey_write_page_policy || return 1
  valkey_wait_ready
}

# --- The certificate (certsync.sh and its timer) ------------------------------------------------
#
# Valkey serves the certificate the proxy obtains for the server's own name (the page is a site on
# that name, so Caddy gets it and renews it). valkey_cert_sync, run as root by certsync.sh from its
# timers (twice a day and after boot) and by app_expose once, copies the pair for VA_HOST into tls/
# when it differs from the one there, exactly as mariadb_cert_sync does, with the same checks. Valkey
# then loads it by itself (tls-auto-reload-interval, compose.expose.yml) within five minutes, without
# a restart: open connections keep their session, new ones get the new certificate. A pair Valkey
# cannot load is logged and the old one stays (checked on 9.2.2), so no reload is asked for here.

# The proxy's Caddy data volume: caddy_data of the compose project vps-apps-proxy
# (base/proxy/compose.yml).
VA_VALKEY_CADDY_VOLUME=vps-apps-proxy_caddy_data
# A chain or key file larger than this is not one Caddy wrote: it is not read.
VA_VALKEY_CERT_MAX=65536

valkey_tls_dir() {
  printf '%s/tls' "$(app_data_dir)"
}

valkey_cert_expiry_file() {
  printf '%s/page-status/cert-expiry' "$(app_data_dir)"
}

# valkey_put_unit <path>: stdin as the unit file, mode 0644, replaced atomically, unless the file
# already holds exactly that with that mode. Sets VA_VALKEY_UNITS_WRITTEN=yes when it wrote.
valkey_put_unit() {
  local tmp
  tmp="$(mktemp "$(dirname "$1")/.unit.XXXXXX")" || return 1
  if ! cat >"$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  if [ -f "$1" ] && cmp -s "$tmp" "$1" && [ "$(stat -c %a "$1")" = 644 ]; then
    rm -f "$tmp"
    return 0
  fi
  if ! { chmod 0644 "$tmp" && mv -f "$tmp" "$1"; }; then
    rm -f "$tmp"
    return 1
  fi
  VA_VALKEY_UNITS_WRITTEN=yes
}

# valkey_units_settled <unit...>: no unit file was written by this run and systemd has every one of
# these units as it is on disk.
valkey_units_settled() {
  local u
  [ -z "${VA_VALKEY_UNITS_WRITTEN:-}" ] || return 1
  for u in "$@"; do
    [ "$(systemctl show --property=NeedDaemonReload --value "$u" 2>/dev/null)" != yes ] || return 1
  done
}

# valkey_unit_running <unit>: the unit active, started when it is not (a failed state cleared first).
valkey_unit_running() {
  systemctl is-active --quiet "$1" 2>/dev/null && return 0
  systemctl reset-failed "$1" >/dev/null 2>&1 || true
  systemctl start "$1"
}

# valkey_install_cert_units: the oneshot service that runs certsync.sh, and its two timers, enabled,
# as mariadb_install_cert_units: twice a day with a random delay, and two minutes after every boot.
# Exit 75 (the proxy has no certificate for the name yet) counts as a success.
valkey_install_cert_units() {
  local unit_dir timer
  unit_dir="$(p /etc/systemd/system)"
  mkdir -p "$unit_dir" || return 1
  VA_VALKEY_UNITS_WRITTEN=""
  valkey_put_unit "$unit_dir/vps-apps-valkey-cert.service" <<'UNIT' || return 1
[Unit]
Description=vps-apps: give Valkey the proxy's certificate for the server's name
After=docker.service

[Service]
Type=oneshot
ExecStart=/bin/bash /opt/vps-apps/current/apps/valkey/certsync.sh
SuccessExitStatus=75
UMask=0077
TimeoutStartSec=10min
UNIT
  valkey_put_unit "$unit_dir/vps-apps-valkey-cert.timer" <<'UNIT' || return 1
[Unit]
Description=vps-apps: check the proxy's certificate for Valkey twice a day

[Timer]
OnCalendar=*-*-* 00/12:00:00
RandomizedDelaySec=1h
Persistent=true
Unit=vps-apps-valkey-cert.service

[Install]
WantedBy=timers.target
UNIT
  valkey_put_unit "$unit_dir/vps-apps-valkey-cert-boot.timer" <<'UNIT' || return 1
[Unit]
Description=vps-apps: check the proxy's certificate for Valkey after boot

[Timer]
OnBootSec=2min
Unit=vps-apps-valkey-cert.service

[Install]
WantedBy=timers.target
UNIT
  if ! { valkey_units_settled vps-apps-valkey-cert.service vps-apps-valkey-cert.timer \
    vps-apps-valkey-cert-boot.timer &&
    systemctl is-enabled --quiet vps-apps-valkey-cert.timer 2>/dev/null &&
    systemctl is-enabled --quiet vps-apps-valkey-cert-boot.timer 2>/dev/null; }; then
    systemctl daemon-reload || return 1
    for timer in vps-apps-valkey-cert.timer vps-apps-valkey-cert-boot.timer; do
      systemctl enable --now "$timer" || return 1
    done
  fi
  for timer in vps-apps-valkey-cert.timer vps-apps-valkey-cert-boot.timer; do
    valkey_unit_running "$timer" || return 1
  done
}

# valkey_cert_log <message>: to the install log and to stderr (the unit's journal).
valkey_cert_log() {
  log "valkey: $*"
  printf 'valkey: %s\n' "$*" >&2
}

# valkey_caddy_certs: the directory where Caddy keeps its certificates, in the proxy's volume.
valkey_caddy_certs() {
  local mnt
  mnt="$(docker volume inspect --format '{{.Mountpoint}}' "$VA_VALKEY_CADDY_VOLUME" 2>/dev/null)" || return 1
  [[ "$mnt" == /* ]] || return 1
  printf '%s/caddy/certificates\n' "$mnt"
}

# valkey_cert_source_ok <storage> <file>: the file is a regular file inside the storage once every
# link is followed, and no larger than VA_VALKEY_CERT_MAX.
valkey_cert_source_ok() {
  local root real size
  root="$(realpath -e -- "$1" 2>/dev/null)" || return 1
  real="$(realpath -e -- "$2" 2>/dev/null)" || return 1
  [[ "$real" == "$root"/* ]] && [ -f "$real" ] || return 1
  size="$(stat -c %s -- "$real")" || return 1
  [ "$size" -le "$VA_VALKEY_CERT_MAX" ]
}

# valkey_cert_names <crt>: the DNS names the certificate is for, one per line: its subjectAltName
# DNS entries, or its subject's common name when it has none.
valkey_cert_names() {
  local san
  san="$(openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null | tail -n +2 | tr ',' '\n' |
    sed -n 's/^[[:space:]]*DNS://p')"
  if [ -n "$san" ]; then
    printf '%s\n' "$san"
    return
  fi
  openssl x509 -in "$1" -noout -subject -nameopt multiline 2>/dev/null |
    sed -n 's/^[[:space:]]*commonName[[:space:]]*= //p'
}

# valkey_cert_date <crt>: the certificate's notAfter as YYYY-MM-DD (UTC).
valkey_cert_date() {
  local end
  end="$(openssl x509 -in "$1" -noout -enddate 2>/dev/null)" || return 1
  [ -n "${end#notAfter=}" ] || return 1
  date -u -d "${end#notAfter=}" +%F 2>/dev/null
}

# valkey_ca_bundle: the host's CA bundle, the system trust store a customer's client also has.
valkey_ca_bundle() {
  p /etc/ssl/certs/ca-certificates.crt
}

# valkey_cert_verifies <crt>: the first certificate in the file chains to a root in the system's CA
# bundle through the intermediates stored after it (mariadb_cert_verifies says why).
valkey_cert_verifies() {
  local bundle
  bundle="$(valkey_ca_bundle)"
  [ -f "$bundle" ] || return 1
  openssl verify -no-CApath -no-CAstore -CAfile "$bundle" -untrusted "$1" -- "$1" >/dev/null 2>&1
}

# valkey_cert_check <crt> <key>: prints the certificate's notAfter in seconds since 1970 when the
# pair can serve VA_HOST: it parses, has not expired, names VA_HOST exactly, its public key is the
# key's, and it verifies against the system's CA bundle. Otherwise prints why not and fails.
valkey_cert_check() {
  local crt="$1" key="$2" end epoch names cpub kpub
  if ! end="$(openssl x509 -in "$crt" -noout -enddate 2>/dev/null)" || [ -z "${end#notAfter=}" ] ||
    ! epoch="$(date -u -d "${end#notAfter=}" +%s 2>/dev/null)"; then
    echo "it cannot be read as a certificate"
    return 1
  fi
  if ! openssl x509 -in "$crt" -noout -checkend 0 >/dev/null 2>&1; then
    echo "it has expired"
    return 1
  fi
  names="$(valkey_cert_names "$crt")"
  if ! grep -qxF -- "$VA_HOST" <<<"$names"; then
    echo "it is not for $VA_HOST"
    return 1
  fi
  cpub="$(openssl x509 -in "$crt" -noout -pubkey 2>/dev/null | openssl pkey -pubin -pubout 2>/dev/null)"
  kpub="$(openssl pkey -in "$key" -pubout 2>/dev/null)"
  if [ -z "$kpub" ] || [ "$kpub" != "$cpub" ]; then
    echo "its key does not match it"
    return 1
  fi
  if ! valkey_cert_verifies "$crt"; then
    echo "it does not verify against the system's CA certificates"
    return 1
  fi
  printf '%s\n' "$epoch"
}

# valkey_cert_expiry: the installed certificate's notAfter as YYYY-MM-DD; fails without one.
valkey_cert_expiry() {
  local crt
  crt="$(valkey_tls_dir)/server.crt"
  [ -f "$crt" ] || return 1
  valkey_cert_date "$crt"
}

# valkey_write_cert_expiry: page-status/cert-expiry, the installed certificate's expiry date for the
# page, replaced atomically; left alone when it already holds that date.
valkey_write_cert_expiry() {
  local f day
  f="$(valkey_cert_expiry_file)"
  day="$(valkey_cert_expiry)" || return 1
  [ "$(cat "$f" 2>/dev/null)" != "$day" ] || return 0
  mkdir -p "$(dirname "$f")" || return 1
  printf '%s\n' "$day" | write_atomic "$f" 0644
}

# valkey_cert_sync: give Valkey the proxy's certificate for VA_HOST. Returns 0 when tls/ holds the
# proxy's current pair (installed now, or there already), 1 when the proxy has no usable certificate
# for the name yet (tls/ is left as it is), 2 on an error. One run at a time (flock on fd 9).
valkey_cert_sync() {
  local lock rc=0
  lock="$(app_data_dir)/.certsync.lock"
  if ! { [ -d "$(app_data_dir)" ] && : >>"$lock"; } 2>/dev/null; then
    valkey_cert_log "cannot open the certificate sync's lock"
    return 2
  fi
  (
    if ! flock -w 300 9; then
      valkey_cert_log "another certificate sync still runs"
      exit 2
    fi
    valkey_cert_sync_locked
  ) 9>>"$lock" || rc=$?
  return "$rc"
}

# valkey_cert_issuer <storage> <crt>: the issuer directory the certificate is in, for the log, with
# any character outside A-Z a-z 0-9 . _ - shown as ?.
valkey_cert_issuer() {
  local i="${2#"$1"/}"
  i="${i%%/*}"
  printf '%s' "${i//[^A-Za-z0-9._-]/?}"
}

# valkey_cert_stage_dir: tls-stage/ in the data directory, root's, 0700, made when missing; prints
# its path. Fails when it is not a directory of its own or not on the file system of tls/.
valkey_cert_stage_dir() {
  local stage tls
  stage="$(app_data_dir)/tls-stage"
  tls="$(valkey_tls_dir)"
  if ! { { [ -d "$stage" ] && [ ! -L "$stage" ]; } || { [ ! -e "$stage" ] && [ ! -L "$stage" ] && mkdir "$stage"; }; } ||
    ! { chown root:root "$stage" && chmod 0700 "$stage"; }; then
    valkey_cert_log "cannot prepare the staging directory for the certificate"
    return 1
  fi
  if [ "$(stat -c %d -- "$stage")" != "$(stat -c %d -- "$tls")" ]; then
    valkey_cert_log "the staging directory is not on the TLS directory's file system"
    return 1
  fi
  printf '%s\n' "$stage"
}

# valkey_cert_sync_locked: valkey_cert_sync's work, under its lock, as mariadb_cert_sync_locked
# without the reload:
#   1. Every <issuer>/<VA_HOST>/<VA_HOST>.crt in Caddy's storage with its .key is a candidate; one
#      that fails valkey_cert_source_ok or valkey_cert_check is skipped, with the reason logged.
#   2. The candidate with the latest notAfter wins. Byte for byte the pair in tls/: nothing is
#      written; only copies a cut run left in tls-stage/ are removed.
#   3. Otherwise both files are copied to temp files in tls-stage/, checked again (the copies are
#      what gets installed), then given VALKEY_UID and their mode (key 0600, certificate 0644).
#   4. The key is renamed over server.key first, then the certificate over server.crt. Valkey's own
#      reload sees the new pair; one it reads between the two renames does not load, and it keeps
#      the old pair until its next look.
#   5. The expiry for the page.
valkey_cert_sync_locked() {
  local dir stage ids certs f key issuer out ok best="" best_end=-1 kt ct day
  if ! valid_hostname "${VA_HOST:-}"; then
    valkey_cert_log "no valid server name to look the certificate up for"
    return 2
  fi
  dir="$(valkey_tls_dir)"
  if ! ids="$(valkey_ids 2>/dev/null)" || [ ! -d "$dir" ]; then
    valkey_cert_log "the TLS directory or the .env's VALKEY_UID and VALKEY_GID are missing"
    return 2
  fi
  if ! certs="$(valkey_caddy_certs)"; then
    valkey_cert_log "cannot find the proxy's volume $VA_VALKEY_CADDY_VOLUME"
    return 2
  fi
  for f in "$certs"/*/"$VA_HOST/$VA_HOST.crt"; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    issuer="$(valkey_cert_issuer "$certs" "$f")"
    key="${f%.crt}.key"
    if ! valkey_cert_source_ok "$certs" "$f" || ! valkey_cert_source_ok "$certs" "$key"; then
      valkey_cert_log "skipped the certificate in $issuer: a file is missing, outside the proxy's storage or not a regular file"
      continue
    fi
    if ! out="$(valkey_cert_check "$f" "$key")"; then
      valkey_cert_log "skipped the certificate in $issuer: $out"
      continue
    fi
    if [ "$out" -gt "$best_end" ]; then
      best="$f"
      best_end="$out"
    fi
  done
  if [ -z "$best" ]; then
    valkey_cert_log "no certificate for $VA_HOST in the proxy's storage yet"
    return 1
  fi
  key="${best%.crt}.key"
  if cmp -s -- "$best" "$dir/server.crt" && cmp -s -- "$key" "$dir/server.key"; then
    if ! valkey_write_cert_expiry; then
      valkey_cert_log "cannot write the certificate's expiry for the page"
      return 2
    fi
    if compgen -G "$(app_data_dir)/tls-stage/.new.*" >/dev/null; then
      stage="$(valkey_cert_stage_dir)" || return 2
      rm -f -- "$stage"/.new.*
    fi
    return 0
  fi
  stage="$(valkey_cert_stage_dir)" || return 2
  rm -f -- "$stage"/.new.*
  kt="" ct=""
  if ! { kt="$(mktemp "$stage/.new.XXXXXX")" && ct="$(mktemp "$stage/.new.XXXXXX")" &&
    head -c "$((VA_VALKEY_CERT_MAX + 1))" -- "$key" >"$kt" &&
    head -c "$((VA_VALKEY_CERT_MAX + 1))" -- "$best" >"$ct"; }; then
    rm -f -- "$kt" "$ct"
    valkey_cert_log "cannot copy the certificate into the staging directory"
    return 2
  fi
  ok=no
  if [ "$(stat -c %s -- "$kt")" -gt "$VA_VALKEY_CERT_MAX" ] ||
    [ "$(stat -c %s -- "$ct")" -gt "$VA_VALKEY_CERT_MAX" ]; then
    out="a file is larger than $VA_VALKEY_CERT_MAX bytes"
  elif out="$(valkey_cert_check "$ct" "$kt")"; then
    ok=yes
  fi
  if [ "$ok" != yes ]; then
    rm -f -- "$kt" "$ct"
    valkey_cert_log "the certificate changed while it was copied ($out): the next run takes it"
    return 2
  fi
  if ! { chown "${ids% *}:${ids#* }" "$kt" && chmod 0600 "$kt" && chown "${ids% *}:${ids#* }" "$ct" && chmod 0644 "$ct"; }; then
    rm -f -- "$kt" "$ct"
    valkey_cert_log "cannot give the certificate's copies to Valkey's user"
    return 2
  fi
  if ! mv -fT "$kt" "$dir/server.key"; then
    rm -f -- "$kt" "$ct"
    valkey_cert_log "cannot put the new key in place"
    return 2
  fi
  if ! mv -fT "$ct" "$dir/server.crt"; then
    rm -f -- "$ct"
    valkey_cert_log "cannot put the new certificate in place, after its key: the next run puts the pair right"
    return 2
  fi
  day="$(valkey_cert_expiry)" || day=unknown
  issuer="$(valkey_cert_issuer "$certs" "$best")"
  valkey_cert_log "installed the certificate for $VA_HOST from $issuer, valid until $day; Valkey loads it within 5 minutes"
  if ! valkey_write_cert_expiry; then
    valkey_cert_log "cannot write the certificate's expiry for the page"
    return 2
  fi
  return 0
}

# --- Exposure (app_expose, app_ready_check, app_domain_added) ------------------------------------
#
# app_expose puts Valkey on the internet only after a client on the server's own address has proved
# what a customer gets there: app logs in over TLS with the certificate verified against the system's
# CA store and for the server's name, a client that does not log in runs nothing, and a connection
# without TLS is closed. The firewall opens 6379 last; until then the host's rules drop it from the
# outside even while Valkey publishes it.

# The page's path prefix on the server's names, and Valkey's port.
VA_VALKEY_PAGE_PREFIX=/_server
VA_VALKEY_PORT=6379

# valkey_page_exec <command...>: a command in the page's container.
valkey_page_exec() {
  app_compose exec -T page "$@"
}

# valkey_net_client <tls|tls-noauth|plain> [-e REDISCLI_AUTH]: valkey-cli as a client of the server's
# own address, PING. Prints the client's output and its errors. It runs in a one-off container of
# the image Valkey runs (pinned in the .env and on the host already: --pull never) on the host
# network, as mariadb_net_client does, so the connection takes the path a customer's takes. The
# client connects to VA_HOST, which --add-host points at VA_IP. The container runs as Valkey's uid
# with a read-only root, no capabilities and no way to gain privileges; the CA bundle is mounted
# read-only.
#   - tls: TLS with the certificate verified against the CA bundle, logged in as app with the
#     password in REDISCLI_AUTH (-e REDISCLI_AUTH, passed by name only).
#   - tls-noauth: the same TLS, logged in as nobody.
#   - plain: no TLS at all, logged in as nobody.
# valkey-cli checks the chain, not the name: valkey_name_verified checks the name. valkey-cli runs
# under timeout in the container (VA_VALKEY_CLI_TIMEOUT): a client that gets no answer ends, and the
# container with it, which --rm then removes.
valkey_net_client() {
  local mode="$1" image uid ca
  local -a env=() args=()
  if [ "$#" -eq 3 ] && [ "$2" = -e ] && [ "$3" = REDISCLI_AUTH ] && [ "$mode" = tls ]; then
    env=(-e REDISCLI_AUTH)
  elif [ "$#" -ne 1 ] || [ "$mode" = tls ]; then
    echo "error: valkey_net_client takes tls -e REDISCLI_AUTH, tls-noauth or plain"
    return 1
  fi
  case "$mode" in
    tls) args=(--tls --cacert /etc/vps-apps/ca.crt --sni "$VA_HOST" --user "$VA_VALKEY_USER") ;;
    tls-noauth) args=(--tls --cacert /etc/vps-apps/ca.crt --sni "$VA_HOST") ;;
    plain) args=() ;;
    *)
      echo "error: valkey_net_client takes tls -e REDISCLI_AUTH, tls-noauth or plain"
      return 1
      ;;
  esac
  image="$(valkey_env_get VALKEY_IMAGE)"
  uid="$(valkey_env_get VALKEY_UID)"
  ca="$(valkey_ca_bundle)"
  if ! [[ "$image" =~ ^[a-z0-9][a-z0-9./_-]*@sha256:[0-9a-f]{64}$ ]] || ! [[ "$uid" =~ ^[1-9][0-9]*$ ]]; then
    echo "error: the .env has no pinned Valkey image or no VALKEY_UID"
    return 1
  fi
  if ! valid_hostname "${VA_HOST:-}" || ! valid_ipv4 "${VA_IP:-}"; then
    echo "error: no valid server name or address"
    return 1
  fi
  if [ ! -f "$ca" ]; then
    echo "error: no CA bundle at $ca"
    return 1
  fi
  docker run --rm --pull never --network host --add-host "$VA_HOST:$VA_IP" --read-only --cap-drop ALL \
    --security-opt no-new-privileges --user "$uid" "${env[@]}" \
    --mount "type=bind,source=$ca,target=/etc/vps-apps/ca.crt,readonly" --entrypoint timeout "$image" \
    "$VA_VALKEY_CLI_TIMEOUT" valkey-cli -h "$VA_HOST" -p "$VA_VALKEY_PORT" "${args[@]}" -e PING 2>&1
}

# valkey_name_verified: the certificate Valkey serves on the server's address verifies against the
# CA bundle and is for VA_HOST, checked by openssl on the host (valkey-cli checks no name). Nothing
# secret is sent: the handshake alone.
valkey_name_verified() {
  local out
  out="$(timeout 15 openssl s_client -connect "$VA_IP:$VA_VALKEY_PORT" -servername "$VA_HOST" \
    -verify_hostname "$VA_HOST" -verify_return_error -no-CApath -no-CAstore -CAfile "$(valkey_ca_bundle)" \
    </dev/null 2>&1)" && grep -q 'Verify return code: 0 (ok)' <<<"$out" && return 0
  valkey_reason "$out" >&2
  return 1
}

# valkey_tls_run <password>: valkey_net_client tls with this password in REDISCLI_AUTH, exported only
# in the subshell that runs the client. Prints the output; returns the client's status.
valkey_tls_run() {
  (
    # shellcheck disable=SC2030,SC2031 # local to this subshell on purpose: it must not outlive the client
    export REDISCLI_AUTH="$1"
    valkey_net_client tls -e REDISCLI_AUTH
  )
}

# valkey_tls_login <password>: app logs in over TLS on the server's address with this password, the
# certificate verified against the CA bundle and for VA_HOST. On a failure the reason goes to stderr;
# only a password of the generated shape is tried.
valkey_tls_login() {
  local out rc=0
  [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]] || return 1
  valkey_name_verified || return 1
  out="$(valkey_tls_run "$1")" || rc=$?
  if [ "$rc" -eq 0 ] && [ "$(tail -n 1 <<<"$out")" = PONG ]; then
    return 0
  fi
  valkey_reason "$out" >&2
  return 1
}

# valkey_tls_noauth_refused: over the same TLS, a client that does not log in is answered NOAUTH:
# the default account runs nothing from the network.
valkey_tls_noauth_refused() {
  local out rc=0
  out="$(valkey_net_client tls-noauth)" || rc=$?
  if [ "$rc" -ne 0 ] && [[ "$out" == *"NOAUTH Authentication required."* ]]; then
    return 0
  fi
  if [ "$rc" -eq 0 ]; then
    echo "a client that did not log in got an answer" >&2
  else
    valkey_reason "$out" >&2
  fi
  return 1
}

# valkey_plain_refused: a connection without TLS to the same address reaches Valkey's TLS port and
# is closed by it: the client gets the connection reset or closed, never an answer. A connection that
# never reached a listener (refused, a timeout) proves nothing about the setting and does not count.
valkey_plain_refused() {
  local out rc=0
  out="$(valkey_net_client plain)" || rc=$?
  if [ "$rc" -ne 0 ] && [[ "$out" == *"Connection reset by peer"* || "$out" == *"Server closed the connection"* ]]; then
    return 0
  fi
  if [ "$rc" -eq 0 ] || [[ "$out" == *PONG* || "$out" == *NOAUTH* ]]; then
    echo "a connection without TLS got an answer" >&2
  else
    valkey_reason "$out" >&2
  fi
  return 1
}

# valkey_wait_cert: valkey_cert_sync until tls/ holds the proxy's certificate for VA_HOST,
# VA_VALKEY_CERT_TRIES times (60), VA_VALKEY_CERT_INTERVAL seconds apart (5). A sync that errors ends
# the wait at once.
valkey_wait_cert() {
  local i rc tries="${VA_VALKEY_CERT_TRIES:-60}"
  for ((i = 1; i <= tries; i++)); do
    rc=0
    valkey_cert_sync 2>/dev/null || rc=$?
    case "$rc" in
      0) return 0 ;;
      1) ;;
      *)
        log "valkey: the certificate for $VA_HOST could not be installed"
        return 1
        ;;
    esac
    [ "$i" -eq "$tries" ] || sleep "${VA_VALKEY_CERT_INTERVAL:-5}"
  done
  log "valkey: no certificate for $VA_HOST from the proxy after $tries tries"
  return 1
}

# valkey_open_port: list 6379/tcp in /etc/vps-apps/open-ports through the firewall's own apply, as
# mariadb_open_port does with 3306. Every port already listed is kept, never listed twice. On a
# failure nothing changes.
valkey_open_port() {
  local file cand current entry="$VA_VALKEY_PORT/tcp"
  file="$(p /etc/vps-apps/open-ports)"
  fw_lock
  current="$(fw_open_ports "$file")" || return 1
  if grep -qxF "$entry" <<<"$current"; then
    return 0
  fi
  mkdir -p "$(dirname "$file")" || return 1
  cand="$(mktemp "$(dirname "$file")/.open-ports.XXXXXX")" || return 1
  {
    [ -z "$current" ] || printf '%s\n' "$current"
    printf '%s\n' "$entry"
  } >"$cand"
  if ! firewall_apply "$cand"; then
    rm -f "$cand"
    log "valkey: the firewall did not take $entry"
    return 1
  fi
}

# valkey_back_to_setup: after a failure once the page went on the server's names, as
# mariadb_back_to_setup: the marker first, then the stack again from the setup file (Valkey on its
# socket only, publishing nothing; the page off the proxy's network), then the failed page. When that
# start fails, the stack is taken down. The firewall is left alone.
valkey_back_to_setup() {
  rm -f "$(app_data_dir)/exposed"
  if [ -e "$(app_data_dir)/exposed" ] || ! app_compose up -d; then
    log "valkey: cannot start the setup stack again, taking it down"
    app_compose down || true
  fi
  set_site_mode failed
}

# app_expose: refuses unless the password check answers, the server has a valid address and the
# credentials file holds the app password. Then, in this order:
#   1. the stack back in setup state, so a retry after a failed or cut run starts from the same place;
#   2. the page, asked in its own container, must answer a request without a session with the login
#      and nothing else (page_login_enforced_inside);
#   3. the marker, the site mode app, and the page recreated on the server's names, so the proxy
#      serves it and gets the certificate for VA_HOST;
#   4. the wait for that certificate, and its install in tls/ (valkey_wait_cert);
#   5. Valkey recreated from the expose file: TLS only with that certificate, 6379 published, still
#      closed to the outside by the firewall;
#   6. on the server's address: app logs in over TLS (the certificate verified, and for the name), a
#      client that does not log in is answered NOAUTH, a connection without TLS is closed;
#   7. over the socket: app is refused CONFIG SET and ACL (valkey_app_fenced);
#   8. 6379 opened in the firewall.
# A failure from step 3 on goes back to setup and leaves 6379 as it was.
app_expose() {
  local pw err
  if ! page_auth_ready; then
    log "valkey: refusing to expose, the password check does not answer"
    return 1
  fi
  if ! valid_ipv4 "${VA_IP:-}"; then
    log "valkey: refusing to expose, no valid server address"
    return 1
  fi
  if ! pw="$(valkey_password)"; then
    log "valkey: refusing to expose, no generated app password in the credentials file"
    return 1
  fi
  rm -f "$(app_data_dir)/exposed"
  if ! app_compose up -d; then
    log "valkey: cannot bring the setup stack up before exposing"
    return 1
  fi
  valkey_wait_ready || return 1
  if ! page_retry page_login_enforced_inside valkey_page_exec "$VA_VALKEY_PAGE_PREFIX"; then
    log "valkey: refusing to expose, the server page does not enforce its login or the password check does not answer"
    return 1
  fi
  if ! : >"$(app_data_dir)/exposed"; then
    log "valkey: cannot write the exposed marker"
    return 1
  fi
  set_site_mode app
  if ! app_compose up -d page; then
    log "valkey: starting the exposed page failed"
    valkey_back_to_setup
    return 1
  fi
  if ! valkey_wait_cert; then
    valkey_back_to_setup
    return 1
  fi
  if ! app_compose up -d valkey || ! valkey_wait_ready; then
    log "valkey: starting Valkey with TLS failed"
    valkey_back_to_setup
    return 1
  fi
  if ! err="$(valkey_tls_login "$pw" 2>&1 >/dev/null)"; then
    log "valkey: refusing to expose, app cannot log in over TLS on $VA_HOST:$VA_VALKEY_PORT${err:+ ($err)}"
    valkey_back_to_setup
    return 1
  fi
  if ! err="$(valkey_tls_noauth_refused 2>&1 >/dev/null)"; then
    log "valkey: refusing to expose, a client that does not log in is not refused${err:+ ($err)}"
    valkey_back_to_setup
    return 1
  fi
  if ! err="$(valkey_plain_refused 2>&1 >/dev/null)"; then
    log "valkey: refusing to expose, a connection without TLS is not closed${err:+ ($err)}"
    valkey_back_to_setup
    return 1
  fi
  if ! valkey_app_fenced; then
    log "valkey: refusing to expose, app is not refused CONFIG SET and ACL"
    valkey_back_to_setup
    return 1
  fi
  if ! valkey_open_port; then
    valkey_back_to_setup
    return 1
  fi
}

# app_ready_check: over HTTPS on the server's own name the page sends a visitor without a session to
# its login and the password check answers, and app logs in over TLS on the server's address with the
# recorded password.
app_ready_check() {
  local pw
  page_login_enforced_https "$VA_VALKEY_PAGE_PREFIX" || return 1
  pw="$(valkey_password)" || return 1
  valkey_tls_login "$pw"
}

# app_domain_added <domain>: rewrite the address list from the host and /etc/vps-apps/domains, and
# recreate the page with the new labels. Valkey is not restarted and keeps the certificate of the
# server's own name: an extra domain reaches the page only.
app_domain_added() {
  local env_file line out="" site_addrs
  env_file="$(app_data_dir)/.env"
  site_addrs="$(app_site_addrs)"
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" != VA_SITE_ADDRS=* ]] || line="VA_SITE_ADDRS=\"$site_addrs\""
    out+="$line"$'\n'
  done <"$env_file"
  printf '%s' "$out" | write_atomic "$env_file" 0600 || return 1
  app_compose up -d page
}

# --- A new password (newpass.sh and its units) --------------------------------------------------
#
# "Make a new password" on the server page drops an empty request into /run/vps-apps-valkey/inbox;
# the path unit vps-apps-valkey-newpass.path starts the root service that runs newpass.sh. The new
# password is written to a pending file (root 0600) before anything changes, then the ACL file gets
# its hash and Valkey reads it (ACL LOAD). The ACL file is what Valkey takes at every start, so a cut
# change is settled from it: the pending or the recorded password, whichever the file holds, is in
# force (valkey_recover_locked), at the next run and at every boot (newpass.sh --recover). One run at
# a time (a lock in the data directory). No password reaches a command line, a log line or the
# status.

VA_VALKEY_MAX_REQUEST=64
VA_VALKEY_NEWPASS_DONE="The new password is in force. Apps still connected keep their session; give the others the new password."
VA_VALKEY_NEWPASS_FAILED="The password was not changed. The old one still works."
VA_VALKEY_NEWPASS_DETAILS="Details: journalctl -u vps-apps-valkey-newpass"
VA_VALKEY_CHANGED_OUTSIDE="The password shown here no longer opens Valkey: its ACL file was changed outside this page. Make a new password to get one that works again."

valkey_pending_file() {
  printf '%s/password.pending' "$(app_data_dir)"
}

# valkey_install_newpass_units: the path unit on the inbox and the service it starts, and the
# oneshot that runs the check at boot, all as root, as mariadb_install_newpass_units.
valkey_install_newpass_units() {
  local unit_dir
  unit_dir="$(p /etc/systemd/system)"
  mkdir -p "$unit_dir" || return 1
  VA_VALKEY_UNITS_WRITTEN=""
  valkey_put_unit "$unit_dir/vps-apps-valkey-newpass.path" <<'UNIT' || return 1
[Unit]
Description=vps-apps: a new Valkey password asked for from the server page

[Path]
PathExists=/run/vps-apps-valkey/inbox/request
Unit=vps-apps-valkey-newpass.service

[Install]
WantedBy=multi-user.target
UNIT
  valkey_put_unit "$unit_dir/vps-apps-valkey-newpass.service" <<'UNIT' || return 1
[Unit]
Description=vps-apps: give the Valkey account app a new password and prove it
After=docker.service

[Service]
Type=oneshot
ExecStart=/bin/bash /opt/vps-apps/current/apps/valkey/newpass.sh
Environment=TMPDIR=/run/vps-apps-valkey/work
UMask=0077
TimeoutStartSec=10min
UNIT
  valkey_put_unit "$unit_dir/vps-apps-valkey-recover.service" <<'UNIT' || return 1
[Unit]
Description=vps-apps: make the Valkey password files agree with the password in force
After=docker.service

[Service]
Type=oneshot
ExecStart=/bin/bash /opt/vps-apps/current/apps/valkey/newpass.sh --recover
Environment=TMPDIR=/run/vps-apps-valkey/work
UMask=0077
TimeoutStartSec=10min

[Install]
WantedBy=multi-user.target
UNIT
  if ! { valkey_units_settled vps-apps-valkey-newpass.path vps-apps-valkey-newpass.service \
    vps-apps-valkey-recover.service &&
    systemctl is-enabled --quiet vps-apps-valkey-recover.service 2>/dev/null &&
    systemctl is-enabled --quiet vps-apps-valkey-newpass.path 2>/dev/null; }; then
    systemctl daemon-reload || return 1
    systemctl enable vps-apps-valkey-recover.service || return 1
    systemctl enable --now vps-apps-valkey-newpass.path || return 1
  fi
  valkey_unit_running vps-apps-valkey-newpass.path
}

# valkey_say <message>: one line on stdout, which the unit's journal keeps.
valkey_say() {
  printf 'valkey: %s\n' "$*"
}

# valkey_take_request: the page's request, moved out of the inbox into the root-only work directory,
# checked to be what the page writes (a regular file of the page user, one link, at most
# VA_VALKEY_MAX_REQUEST bytes) and deleted, whatever it is. 1 when there is none; 2 when there was
# one that is not what the page writes. A symlink or a hard link is never followed.
valkey_take_request() {
  local inbox work req info uid type owner links size
  inbox="$(valkey_run_dir)/inbox/request"
  work="$(valkey_run_dir)/work"
  req="$work/request"
  [ -e "$inbox" ] || [ -L "$inbox" ] || return 1
  if ! { mkdir -p "$work" && chmod 0700 "$work"; }; then
    rm -rf -- "$inbox"
    return 2
  fi
  rm -rf -- "$req"
  if ! mv -fT -- "$inbox" "$req" 2>/dev/null; then
    rm -rf -- "$inbox"
    return 2
  fi
  uid="$(id -u "$VA_PAGE_USER" 2>/dev/null)" || uid=""
  info="$(stat -c '%F|%u|%h|%s' -- "$req" 2>/dev/null)" || info=""
  IFS='|' read -r type owner links size <<<"$info"
  rm -rf -- "$req"
  if [[ "$type" != "regular file" && "$type" != "regular empty file" ]] || [ -z "$uid" ] || [ "$owner" != "$uid" ] ||
    [ "$links" != 1 ] || ! [[ "$size" =~ ^[0-9]+$ ]] || [ "$size" -gt "$VA_VALKEY_MAX_REQUEST" ]; then
    return 2
  fi
}

# valkey_read_pending: the pending password on stdout. 1 without a pending file, 2 with one that
# holds no password of the generated shape.
valkey_read_pending() {
  local f pw=""
  f="$(valkey_pending_file)"
  [ -e "$f" ] || [ -L "$f" ] || return 1
  if [ ! -f "$f" ] || [ -L "$f" ]; then
    return 2
  fi
  IFS= read -r pw <"$f" || [ -n "$pw" ] || return 2
  [[ "$pw" =~ ^[0-9a-f]{64}$ ]] || return 2
  printf '%s\n' "$pw"
}

# valkey_write_pending <password>: the pending file, root 0600, replaced atomically.
valkey_write_pending() {
  [[ "$1" =~ ^[0-9a-f]{64}$ ]] || return 1
  (
    umask 077
    printf '%s\n' "$1" | write_atomic "$(valkey_pending_file)" 0600
  )
}

# valkey_files_agree <password>: the credentials file and the page's copy both hold it.
valkey_files_agree() {
  local rec copy=""
  rec="$(valkey_password)" || return 1
  IFS= read -r copy 2>/dev/null <"$(valkey_page_password_file)" || [ -n "$copy" ] || return 1
  [ "$rec" = "$1" ] && [ "$copy" = "$1" ]
}

# valkey_tls_refused <password>: a TLS login on the server's address with this password is refused
# by Valkey for the password itself (WRONGPASS). A client that never reached Valkey proves nothing.
valkey_tls_refused() {
  local out rc=0
  [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]] || return 1
  out="$(valkey_tls_run "$1")" || rc=$?
  if [ "$rc" -ne 0 ] && valkey_refused_password "$out"; then
    return 0
  fi
  if [ "$rc" -eq 0 ]; then
    echo "the old password still logs in over TLS" >&2
  else
    valkey_reason "$out" >&2
  fi
  return 1
}

# valkey_with_lock <command...>: the command under the new-password lock (flock on fd 8), waiting at
# most VA_VALKEY_NEWPASS_LOCK_WAIT seconds (300) for a run that holds it. 1 when the lock cannot be
# had.
valkey_with_lock() {
  local lock rc=0
  lock="$(app_data_dir)/.newpass.lock"
  if ! { [ -d "$(app_data_dir)" ] && : >>"$lock"; } 2>/dev/null; then
    valkey_say "cannot open the new password's lock"
    return 1
  fi
  (
    if ! flock -w "${VA_VALKEY_NEWPASS_LOCK_WAIT:-300}" 8; then
      valkey_say "another run still changes or checks the password: this request waits for it"
      exit 1
    fi
    "$@"
  ) 8>>"$lock" || rc=$?
  return "$rc"
}

# valkey_container_state: the Valkey container's state as compose reports it, nothing when there is
# no container. Fails when compose does not answer.
valkey_container_state() {
  local out
  out="$(app_compose ps --all --format '{{.State}}' valkey 2>/dev/null)" || return 1
  printf '%s\n' "${out%%$'\n'*}"
}

# valkey_recover_locked [--boot]: the files made to agree with the password Valkey takes. The ACL
# file decides: Valkey reads it at every start, and a change writes it before its ACL LOAD.
#   1. A pending file that holds no generated password is dropped. Without a pending file and
#      before exposure there is nothing to check: the install owns the password then.
#   2. At boot (--boot), a stack with no Valkey container, or one stopped on purpose, is left alone.
#   3. Valkey must answer on its socket (valkey_wait_ready, bounded); else nothing changes.
#   4. The password in force is the one whose hash the ACL file holds: the pending one, else the
#      recorded one. With a pending file and neither (a change cut while it wrote the file), the
#      recorded one is written back. Without a pending file and not the recorded one, the ACL file
#      was changed outside the page: it is left alone, and the page says so.
#   5. Valkey reads the ACL file (ACL LOAD), and that password is proved over the socket.
#   6. The credentials file and the page's copy are written with it when either differs; then the
#      pending file goes, and the status says how a cut change ended.
valkey_recover_locked() {
  local pending="" rec="" target="" rc=0 how state file_hash
  valkey_read_pending >/dev/null || rc=$?
  if [ "$rc" -eq 2 ]; then
    valkey_say "dropped a pending password file that holds no generated password"
    rm -f -- "$(valkey_pending_file)" || return 1
  elif [ "$rc" -eq 0 ]; then
    pending="$(valkey_read_pending)" || return 1
  fi
  if [ -z "$pending" ] && [ ! -f "$(app_data_dir)/exposed" ]; then
    return 0
  fi
  if [ "${1:-}" = --boot ]; then
    if ! state="$(valkey_container_state)"; then
      valkey_say "cannot read the Valkey container's state: the password files are left as they are"
      return 1
    fi
    case "$state" in
      running | restarting | created) ;;
      "")
        valkey_say "there is no Valkey container: nothing to check"
        return 0
        ;;
      *)
        valkey_say "Valkey is stopped (${state//[^a-z]/}): nothing to check until it runs"
        return 0
        ;;
    esac
  fi
  if ! valkey_wait_ready; then
    valkey_say "Valkey is not ready on its socket: the password files are left as they are"
    return 1
  fi
  rec="$(valkey_password)" || rec=""
  file_hash="$(valkey_acl_app_hash)"
  if [ -n "$pending" ] && [ "$(valkey_hash "$pending")" = "$file_hash" ]; then
    target="$pending" how="the ACL file holds the pending password"
  elif [ -n "$rec" ] && [ "$(valkey_hash "$rec")" = "$file_hash" ]; then
    target="$rec" how="the ACL file holds the recorded password"
  elif [ -n "$pending" ] && [ -n "$rec" ]; then
    valkey_say "the ACL file holds neither the pending nor the recorded password: app gets the recorded one again"
    if ! valkey_write_acl "$rec"; then
      valkey_say "the ACL file could not be written: the password files are left as they are"
      return 1
    fi
    target="$rec" how="app has the recorded password again"
  elif [ -z "$rec" ]; then
    valkey_say "no password is recorded: nothing to check"
    return 1
  else
    valkey_say "the ACL file does not hold the recorded password: it was changed outside the page, and is left as it is"
    valkey_write_status failed "$VA_VALKEY_CHANGED_OUTSIDE"
    return 0
  fi
  if ! valkey_acl_load >/dev/null || ! valkey_socket_check "$target" 2>/dev/null; then
    valkey_say "Valkey did not take the password in the ACL file: the password files are left as they are"
    return 1
  fi
  if ! valkey_files_agree "$target"; then
    if ! valkey_write_credentials "$target"; then
      valkey_say "the credentials file and the page's copy could not be written"
      return 1
    fi
    valkey_say "$how: the credentials file and the page's copy now hold it"
  fi
  if [ -n "$pending" ]; then
    rm -f -- "$(valkey_pending_file)" || return 1
    if [ "$target" = "$pending" ]; then
      valkey_say "an interrupted change was finished: the pending password is in force"
      valkey_write_status "done" "$VA_VALKEY_NEWPASS_DONE"
    else
      valkey_say "an interrupted change was dropped: the pending password is not in force"
      valkey_write_status failed "$VA_VALKEY_NEWPASS_FAILED"
    fi
  elif [ "$(jq -r '.message // ""' "$(valkey_status_file)" 2>/dev/null)" = "$VA_VALKEY_CHANGED_OUTSIDE" ]; then
    valkey_write_status none ""
  fi
}

# valkey_newpass_change: the forward flow, after the check. Sets VALKEY_RESULT, the message the page
# shows.
#   1. The pending file with a new password (openssl rand, made here as root) before anything
#      changes.
#   2. The ACL file with its hash, and ACL LOAD.
#   3. Valkey asked, over its socket, which password app has now (valkey_socket_check): whatever ACL
#      LOAD answered, since a client that timed out may have left the load done. The page always
#      shows the password Valkey takes:
#        - the new one: the credentials file and the page's copy get it, and the pending file goes.
#          Then the new password is proved over TLS on the server's address (valkey_tls_login) and
#          the old one refused there (valkey_tls_refused). When that check does not pass (the
#          network, the certificate), the new password stays: it is the one in force, and the page
#          says the check over TLS did not pass.
#        - Valkey refuses the new one (WRONGPASS): it still runs the old rules. The ACL file gets the
#          old one back, and once the old one is proved over the socket the pending file goes.
#        - no answer (after a bounded wait): nothing more changes. The pending file and the ACL file
#          with the new password stay, and the next run or the check at boot settles the files from
#          the ACL file (valkey_recover_locked).
valkey_newpass_change() {
  local old new err="" rc
  VALKEY_RESULT="$VA_VALKEY_NEWPASS_FAILED"
  if [ ! -f "$(app_data_dir)/exposed" ]; then
    valkey_say "Valkey is not open to the network yet: no new password"
    VALKEY_RESULT="The password was not changed: the server is not ready yet."
    return 1
  fi
  if ! old="$(valkey_password)"; then
    valkey_say "no generated password in the credentials file: no new password"
    VALKEY_RESULT="The password was not changed: the current one cannot be read. $VA_VALKEY_NEWPASS_DETAILS"
    return 1
  fi
  if ! new="$(valkey_new_secret)" || [ "$new" = "$old" ]; then
    valkey_say "a new password could not be made"
    return 1
  fi
  if ! valkey_write_pending "$new"; then
    valkey_say "the pending password could not be written: nothing changed"
    return 1
  fi
  if ! valkey_write_acl "$new"; then
    valkey_say "the ACL file could not be written: nothing changed"
    rm -f -- "$(valkey_pending_file)"
    return 1
  fi
  valkey_acl_load >/dev/null || valkey_say "ACL LOAD did not answer OK: asking Valkey which password app has"
  rc=0
  valkey_socket_check "$new" 2>/dev/null || rc=$?
  if [ "$rc" -eq 2 ] && valkey_wait_ready; then
    rc=0
    valkey_socket_check "$new" 2>/dev/null || rc=$?
  fi
  case "$rc" in
    0)
      if ! valkey_write_credentials "$new" || ! rm -f -- "$(valkey_pending_file)"; then
        valkey_say "the new password is in force, but the credentials file or the page's copy could not be written"
        VALKEY_RESULT="The new password is in force, but this page could not be updated yet. Make a new password again. $VA_VALKEY_NEWPASS_DETAILS"
        return 1
      fi
      VALKEY_RESULT="$VA_VALKEY_NEWPASS_DONE"
      if err="$(valkey_tls_login "$new" 2>&1)" && err="$(valkey_tls_refused "$old" 2>&1)"; then
        return 0
      fi
      valkey_say "the new password is in force, but the check over TLS on the server's address did not pass${err:+ ($err)}"
      VALKEY_RESULT="$VA_VALKEY_NEWPASS_DONE But the check over TLS on the server's address did not pass: rc status on the server says more. $VA_VALKEY_NEWPASS_DETAILS"
      return 0
      ;;
    1)
      valkey_say "Valkey did not take the new password; the ACL file gets the old one back"
      # Valkey still runs the old rules: a failed ACL LOAD of the old file changes nothing.
      if valkey_write_acl "$old" && { valkey_acl_load >/dev/null || true; } &&
        valkey_socket_check "$old" 2>/dev/null && rm -f -- "$(valkey_pending_file)"; then
        return 1
      fi
      valkey_say "the old password could not be put back and proved: the pending file stays for the next run"
      VALKEY_RESULT="The password was not changed, and the old one could not be checked yet. Make a new password again in a minute. $VA_VALKEY_NEWPASS_DETAILS"
      return 1
      ;;
  esac
  valkey_say "Valkey did not answer after ACL LOAD: the pending file stays, and the next run or the next boot settles the password from the ACL file"
  VALKEY_RESULT="Valkey did not answer while the new password was checked. Make a new password again in a minute: the change is settled first. $VA_VALKEY_NEWPASS_DETAILS"
  return 1
}

# valkey_newpass_locked: one run of the newpass unit, under the lock.
valkey_newpass_locked() {
  local rc=0
  valkey_take_request || rc=$?
  case "$rc" in
    1) return 0 ;;
    2)
      valkey_say "a request that is not an empty file of the page user was dropped"
      valkey_write_status failed "The request could not be read. Try again."
      return 1
      ;;
  esac
  valkey_write_status working "The new password is being set and checked."
  if ! valkey_recover_locked; then
    valkey_write_status failed "The password was not changed: the current one could not be checked. Try again in a minute. $VA_VALKEY_NEWPASS_DETAILS"
    return 1
  fi
  valkey_write_status working "The new password is being set and checked."
  valkey_say "making a new password"
  VALKEY_RESULT=""
  rc=0
  valkey_newpass_change || rc=$?
  if [ "$rc" -eq 0 ]; then
    valkey_say "the new password is in force"
    valkey_write_status "done" "$VALKEY_RESULT"
    return 0
  fi
  valkey_write_status failed "${VALKEY_RESULT:-$VA_VALKEY_NEWPASS_FAILED}"
  return 1
}

# valkey_newpass_request: newpass.sh with no argument, the path unit's run.
valkey_newpass_request() {
  valkey_with_lock valkey_newpass_locked
}

# valkey_newpass_recover: newpass.sh --recover, the check at boot.
valkey_newpass_recover() {
  valkey_with_lock valkey_recover_boot
}

valkey_recover_boot() {
  valkey_recover_locked --boot || return 1
  valkey_newpass_interrupted
}

# valkey_newpass_interrupted: newpass.sh's exit trap, and the end of the check at boot. A run that
# ended while the status said "working" says so, so the page does not wait for ever.
valkey_newpass_interrupted() {
  local state
  state="$(jq -r '.state // ""' "$(valkey_status_file)" 2>/dev/null)" || return 0
  if [ "$state" = working ]; then
    valkey_write_status failed "Setting the new password was interrupted. Make a new password again."
  fi
}

# --- rc status and rc update ----------------------------------------------------------------------

# app_status: rc status's last lines: the eviction policy and memory limit, when the certificate
# Valkey serves expires, and a warning when that is under 14 days away or past.
app_status() {
  local crt day left when
  echo "Memory limit: $(valkey_env_get VALKEY_MAXMEMORY), eviction policy: $(valkey_policy) (rc valkey policy changes it)"
  crt="$(valkey_tls_dir)/server.crt"
  if [ ! -f "$crt" ]; then
    echo "TLS certificate: not installed yet"
    return 0
  fi
  if ! day="$(valkey_cert_expiry)"; then
    echo "TLS certificate: $crt cannot be read"
    return 0
  fi
  if ! openssl x509 -in "$crt" -noout -checkend 0 >/dev/null 2>&1; then
    echo "TLS certificate: expired on $day"
    echo "Warning: Valkey serves an expired certificate; check that the server's name still points here."
    return 0
  fi
  echo "TLS certificate: valid until $day"
  left=$((($(date -u -d "$day" +%s) - $(date -u -d "$(date -u +%F)" +%s)) / 86400))
  [ "$left" -lt 14 ] || return 0
  case "$left" in
    0) when="today" ;;
    1) when="in 1 day" ;;
    *) when="in $left days" ;;
  esac
  echo "Warning: the certificate expires $when; check that the server's name still points here."
}

# valkey_image_major <image>: the Valkey major version of an image pinned by digest, from
# VALKEY_VERSION in the image's config, which the official image sets (9.2.2, say). The image is
# pulled first when it is not on the server. Fails, printing nothing, when the version cannot be read.
valkey_image_major() {
  local img="$1" version
  [[ "$img" =~ ^[a-z0-9][a-z0-9./_-]*@sha256:[0-9a-f]{64}$ ]] || return 1
  if ! docker image inspect "$img" >/dev/null 2>&1 && ! docker pull -q "$img" >/dev/null 2>&1; then
    return 1
  fi
  version="$(docker image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$img" 2>/dev/null |
    sed -n 's/^VALKEY_VERSION=//p' | head -n 1)"
  [[ "$version" =~ ^([0-9]+)\.[0-9]+\.[0-9]+ ]] || return 1
  printf '%s\n' "${BASH_REMATCH[1]}"
}

# valkey_update_refused <why>: rc update's refusal, to the install log and to stderr.
valkey_update_refused() {
  log "valkey: rc update: $*"
  echo "rc update: $*" >&2
}

# app_update_env <env-file> <out-file>: rc update's hook. Every image re-resolved from its tag; the
# tag itself never changes. When the tag's newest Valkey digest differs from the one the server runs,
# both images' major versions are read, and rc update is refused unless both are VA_VALKEY_MAJOR: a
# new major can change the data files' format, and a move to it is the customer's own, with a backup
# first. Refused, or when either image cannot be read: fails, so rc update writes no .env and
# restarts nothing.
app_update_env() {
  local ref cur new have want
  resolve_env_images "$1" "$2" || return 1
  ref="$(sed -n 's/^VALKEY_IMAGE_REF=//p' "$2" | tail -n 1)"
  cur="$(sed -n 's/^VALKEY_IMAGE=//p' "$1" | tail -n 1)"
  new="$(sed -n 's/^VALKEY_IMAGE=//p' "$2" | tail -n 1)"
  [ "$new" != "$cur" ] || return 0
  if ! have="$(valkey_image_major "$cur")"; then
    valkey_update_refused "cannot tell the Valkey major version of the image this server runs (${cur:-none}): nothing changed, Valkey keeps the image it runs"
    return 1
  fi
  if ! want="$(valkey_image_major "$new")"; then
    valkey_update_refused "cannot tell the Valkey major version of the newest $ref ($new): nothing changed, Valkey keeps the image it runs"
    return 1
  fi
  if [ "$have" != "$want" ] || [ "$want" != "$VA_VALKEY_MAJOR" ]; then
    valkey_update_refused "the newest $ref is Valkey $want, and this server runs Valkey $have: nothing changed, Valkey keeps the image it runs. rc update stays on Valkey $VA_VALKEY_MAJOR: another major version is an upgrade of its own, with a backup first"
    return 1
  fi
  echo "rc update: Valkey moves to the newest $ref image, still Valkey $have"
}

# valkey_refresh_acl: the ACL file written again with this release's rules (VA_VALKEY_APP_DENIED),
# under the new-password lock, so they reach a server installed earlier. app keeps the password hash
# the file holds (valkey_acl_app_hash: a #<64 hex> anywhere on its line), written in the app's own
# form: a password the customer set in the file by hand lasts, and only the rules change. A line
# without one (a >plaintext password, say) gets the recorded password's hash. When Valkey runs it
# loads the file every time, changed or not, since what it holds in memory may differ from the file
# (edited by hand and never loaded). Unless a change is pending (the next run or the check at boot
# settles that), the page's "changed outside this page" notice then says what Valkey enforces, asked
# over its socket: cleared when the recorded password logs in, shown when Valkey refuses it, left as
# it is when Valkey does not answer. When Valkey is not running, the file decides: it is what Valkey
# loads when it starts.
valkey_refresh_acl() {
  local pw rec_hash hash text state msg rc=0
  pw="$(valkey_password)" || return 1
  rec_hash="$(valkey_hash "$pw")" || return 1
  hash="$(valkey_acl_app_hash)"
  [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || hash="$rec_hash"
  text="$(valkey_acl_text_for_hash "$hash")" || return 1
  valkey_install_acl "$text" || return 1
  state="$(valkey_container_state)" || return 1
  if [ "$state" = running ]; then
    valkey_wait_ready || return 1
    valkey_acl_load || return 1
  fi
  [ ! -e "$(valkey_pending_file)" ] || return 0
  if [ "$state" = running ]; then
    valkey_socket_check "$pw" 2>/dev/null || rc=$?
  elif [ "$hash" != "$rec_hash" ]; then
    rc=1
  fi
  msg="$(jq -r '.message // ""' "$(valkey_status_file)" 2>/dev/null)" || msg=""
  case "$rc" in
    0) [ "$msg" != "$VA_VALKEY_CHANGED_OUTSIDE" ] || valkey_write_status none "" ;;
    1) [ "$msg" = "$VA_VALKEY_CHANGED_OUTSIDE" ] || valkey_write_status failed "$VA_VALKEY_CHANGED_OUTSIDE" ;;
    *) log "valkey: rc update: Valkey did not answer app's check, so the page's notice is left as it is" ;;
  esac
}

# app_update_host: rc update's first hook. What the host keeps for this code: the data directory
# closed to all but root, the page's files, conf/ and tls/, the ACL file (valkey_refresh_acl), the
# policy for the page, and the certificate's and the new password's units, written and enabled only
# where they are missing or differ. The credentials and the page's copy of the password are never
# touched, and app's password hash in the ACL file is kept (valkey_refresh_acl).
app_update_host() {
  valkey_prepare_data_dir || return 1
  valkey_write_internal_password || return 1
  valkey_prepare_page || return 1
  valkey_prepare_dirs || return 1
  if ! valkey_with_lock valkey_refresh_acl; then
    log "valkey: rc update: cannot write the ACL file again"
    return 1
  fi
  valkey_write_page_policy || return 1
  valkey_install_cert_units || return 1
  valkey_install_newpass_units
}

# valkey_tls_answers <password>: Valkey answers app over TLS on the server's address with the
# certificate verified for VA_HOST: it lets the password in, or refuses that password itself
# (WRONGPASS), which the client only gets once the TLS session is up. Anything else fails, with the
# reason on stderr.
valkey_tls_answers() {
  local out rc=0
  [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]] || return 1
  valkey_name_verified || return 1
  out="$(valkey_tls_run "$1")" || rc=$?
  if [ "$rc" -eq 0 ] && [ "$(tail -n 1 <<<"$out")" = PONG ]; then
    return 0
  fi
  if [ "$rc" -ne 0 ] && valkey_refused_password "$out"; then
    return 0
  fi
  valkey_reason "$out" >&2
  return 1
}

# valkey_tls_try <password>: valkey_tls_answers for page_retry, its reason kept in VA_VALKEY_TLS_ERR.
valkey_tls_try() {
  local err
  err="$(valkey_tls_answers "$1" 2>&1 >/dev/null)" && return 0
  VA_VALKEY_TLS_ERR="$err"
  return 1
}

# app_update_check: rc update's last hook: the page's login over HTTPS (when it cannot be proven,
# the page is stopped and rc update fails), then Valkey over TLS on the server's address with the
# recorded password (valkey_tls_answers), each retried while the proxy and Valkey start again.
app_update_check() {
  local pw err
  if ! page_retry page_login_enforced_https "$VA_VALKEY_PAGE_PREFIX"; then
    log "valkey: the server page's login cannot be proven after rc update, the page is stopped"
    app_compose stop page || true
    return 1
  fi
  if ! pw="$(valkey_password)"; then
    log "valkey: no generated app password in the credentials file to check Valkey with after rc update"
    return 1
  fi
  VA_VALKEY_TLS_ERR=""
  page_retry valkey_tls_try "$pw" && return 0
  err="$VA_VALKEY_TLS_ERR"
  log "valkey: Valkey does not answer over TLS on $VA_HOST:$VA_VALKEY_PORT after rc update${err:+ ($err)}"
  return 1
}

# app_restart_check: rc restart's check, one try: the page's login over HTTPS, and Valkey answering
# app over verified TLS.
app_restart_check() {
  local pw
  page_login_enforced_https "$VA_VALKEY_PAGE_PREFIX" || return 1
  pw="$(valkey_password)" || return 1
  valkey_tls_answers "$pw"
}
