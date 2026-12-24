#!/usr/bin/env bash
# The unprivileged user an app on the server itself runs as (apps/python: the user python;
# apps/laravel: the user laravel; apps/nodejs: the user node, for its SSH keys). Sourced by such an
# app's app.sh after lib/common.sh, and run as a program by the unit that keeps the user's SSH keys in
# step with root's:
#   bash lib/host-user.sh sync-keys <node|python|laravel>
#
# Root never writes in that user's home: the user controls it, so a link the user planted there would
# turn a write of root's into one anywhere on the server. Everything that goes there is written by
# the user itself (host_user_as), from what root reads on the user's input, and only when nothing is
# there yet: from then on it is the customer's. The one exception is the block of root's SSH keys in
# the user's authorized_keys (host_user_sync_keys), which the user rewrites, again from its input,
# each time root's keys change. Root runs no chown or chmod in that home.
#
# apps/nodejs/app.sh has its own copies of some of these helpers for the user node (nodejs_as_node,
# nodejs_user_safe); they behave the same, for a system user. Root's SSH keys reach both users through
# host_user_keys_setup.

# What the user's commands find on PATH.
HOST_USER_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# host_user_as <user> <command...>: the command as <user>, from /, with only that user's HOME, USER,
# LOGNAME, PATH and the C locale (env -i: nothing root exported reaches it), and the firewall lock
# (fd 9) closed. It runs in a session of its own (setsid -w, which waits for it and returns its
# status): root's terminal is never its controlling terminal, so nothing the user runs can type into
# root's shell. The paths in the user's home are the command's arguments, so the tests run it under
# their root.
host_user_as() {
  local user="$1"
  shift
  (
    cd / && setsid -w runuser -u "$user" -- env -i HOME="/home/$user" USER="$user" LOGNAME="$user" PATH="$HOST_USER_PATH" \
      LC_ALL=C "$@" 9>&-
  )
}

# host_user_journal_persistent: the journal kept on disk, as Ubuntu's own systemd package sets it up,
# so journald writes the output of the user's services to the user's own journal file, which it may
# read with journalctl (journald splits the journal by user only on disk, once it has flushed to it,
# which it marks in /run/systemd/journal/flushed). Nothing when /var/log/journal is there and
# journald has flushed to it; else the directory is set up and journald told to flush.
host_user_journal_persistent() {
  if [ -d "$(p /var/log/journal)" ] && [ -e "$(p /run/systemd/journal/flushed)" ]; then
    return 0
  fi
  mkdir -p "$(p /var/log/journal)" || return 1
  systemd-tmpfiles --create --prefix /var/log/journal || return 1
  journalctl --flush || true
}

# host_user_make <user> <comment>: a regular user (useradd without --system, so a uid from 1000 up)
# with its own group, a home in /home/<user> and bash, made once. useradd locks its password.
host_user_make() {
  [ -z "$(getent passwd "$1")" ] || return 0
  useradd --user-group --create-home --home-dir "/home/$1" --shell /bin/bash --comment "$2" "$1"
}

# host_user_safe <user>: the user exists as host_user_make makes it: a regular user's uid, from 1000
# to 60000 (journald keeps the logs of a regular user's processes in a journal file that user may
# read; a system uid's go to the system journal), its home /home/<user>, a real directory (not a
# link) of that uid that no group and no other user may write to, no password anyone could log in
# with (x in /etc/passwd, so the shadow file holds it; there the field locked with "!", or "*"; an
# empty field is a password anyone can use), no group with rights over the server and no sudo rule.
host_user_safe() {
  local user="$1" entry pwfield uid home dir mode shadow pw group out
  entry="$(getent passwd "$user")" || entry=""
  if [ -z "$entry" ]; then
    echo "$user: there is no user $user" >&2
    return 1
  fi
  IFS=: read -r _ pwfield uid _ _ home _ <<<"$entry"
  if ! [[ "$uid" =~ ^[0-9]+$ ]] || [ "$uid" -lt 1000 ] || [ "$uid" -gt 60000 ] || [ "$home" != "/home/$user" ]; then
    echo "$user: the user $user has uid '$uid' and home '$home', not a regular user's uid (1000 to 60000) and /home/$user" >&2
    return 1
  fi
  dir="$(p "/home/$user")"
  if [ -L "$dir" ] || [ ! -d "$dir" ] || [ "$(stat -c %u "$dir")" != "$uid" ]; then
    echo "$user: the home of the user $user, /home/$user, is not a directory of its own (a link, missing, or another owner's)" >&2
    return 1
  fi
  mode="$(stat -c %a "$dir")" || return 1
  if (((8#$mode & 8#022) != 0)); then
    echo "$user: the home of the user $user, /home/$user, may be written by others (mode $mode)" >&2
    return 1
  fi
  shadow="$(getent shadow "$user")" || shadow=""
  IFS=: read -r _ pw _ <<<"$shadow"
  if [ "$pwfield" != x ] || [ -z "$shadow" ] || { [[ "$pw" != '!'* ]] && [ "$pw" != '*' ]; }; then
    echo "$user: the user $user has a password, or none at all: its login must stay key only" >&2
    return 1
  fi
  # Groups that are root in all but name: sudo and its kin, Docker, LXD and Incus, the password
  # hashes (shadow), raw disks (disk), every log (adm, systemd-journal) and virtual machines (kvm,
  # libvirt).
  for group in $(id -nG "$user"); do
    case "$group" in
      root | sudo | admin | wheel | docker | lxd | incus-admin | shadow | disk | adm | systemd-journal | kvm | libvirt)
        echo "$user: the user $user is in the group $group, which has rights over the server" >&2
        return 1
        ;;
    esac
  done
  if command -v sudo >/dev/null 2>&1; then
    # The C locale: the answer is matched by its English words.
    out="$(LC_ALL=C sudo -n -l -U "$user" 2>&1)" || true
    if [[ "$out" != *"is not allowed to run sudo"* ]]; then
      echo "$user: the user $user may run sudo" >&2
      return 1
    fi
  fi
}

# Root's SSH keys, for the user. The starter pages say "log in as node (or python) with the same SSH
# key as root", and a key added to root later (the hosting panel writes root's authorized_keys) must
# work for the user too. So the user's ~/.ssh/authorized_keys holds them in a block between two marker
# lines. The block holds exactly root's keys (the lines of root's file that are neither blank nor a
# comment); every line outside it is the customer's own and is kept as it is. A key removed from root
# leaves the block. The block is synced at install and by rc update (host_user_keys_setup, from the
# app's hooks), by a path unit each time /root/.ssh/authorized_keys changes, and at boot, for a change
# made while the server was off. Masking vps-apps-<user>-keys.path turns it off: nothing then writes
# the units again or syncs the block, at boot included.
HOST_USER_KEYS_BEGIN='# BEGIN vps-apps: root keys'
HOST_USER_KEYS_END='# END vps-apps: root keys'

# The user's new authorized_keys, from its current one (the input file, /dev/null when there is none)
# and root's keys (the environment variable KEYS): the block keeps its place, and a file without one
# gets it at its end and loses the lines equal to one of root's keys (the one-time copy of releases
# before the block), so those follow root from then on. A block whose end marker is gone runs to the
# end of the file. Run by the user, as awk's program text: nothing of root's code dir is readable to
# it.
HOST_USER_KEYS_AWK="$(
  cat <<'AWK'
BEGIN {
  nk = split(ENVIRON["KEYS"], raw, "\n")
  for (i = 1; i <= nk; i++) {
    line = raw[i]
    sub(/\r$/, "", line)
    if (line ~ /^[ \t]*$/ || line ~ /^[ \t]*#/) continue
    keys[n++] = line
    root[line] = 1
  }
}
{ lines[m++] = $0 }
function block(i) {
  print b
  print "# vps-apps keeps this block equal to root's keys: it is rewritten from /root/.ssh/authorized_keys on every change. Add your own keys outside it; without the END line below, every line after this one is dropped."
  for (i = 0; i < n; i++) print keys[i]
  print e
}
END {
  start = -1
  for (i = 0; i < m; i++) if (lines[i] == b) { start = i; break }
  if (start < 0) {
    for (i = 0; i < m; i++) if (!(lines[i] in root)) print lines[i]
    block()
    exit
  }
  stop = m - 1
  for (i = start + 1; i < m; i++) if (lines[i] == e) { stop = i; break }
  for (i = 0; i < start; i++) print lines[i]
  block()
  for (i = stop + 1; i < m; i++) print lines[i]
}
AWK
)"

# host_user_sync_keys_once <user>: the block of ~<user>/.ssh/authorized_keys made equal to root's
# keys, once. The user rewrites its own file, from root's file on its input (nothing when root has
# none): a temp file in its .ssh (umask 077: .ssh 0700, the file 0600) moved over the old one, and
# only when something changed. A link at .ssh or at the file is refused, and so, in plain words, is a
# file or a .ssh the user cannot read or write (one root or another user owns). With no key for root
# and no file for the user, nothing is made.
host_user_sync_keys_once() {
  local src=/dev/null
  [ ! -f "$(p /root/.ssh/authorized_keys)" ] || src="$(p /root/.ssh/authorized_keys)"
  # shellcheck disable=SC2016 # expanded by the user's shell
  host_user_as "$1" /bin/sh -c 'umask 077; cd "$1" || exit 1; k=.ssh/authorized_keys
    if [ -L .ssh ] || [ -L "$k" ]; then echo "~$2/.ssh or its authorized_keys is a link, the SSH keys are not synced" >&2; exit 1; fi
    if [ -e "$k" ] && [ ! -f "$k" ]; then echo "~$2/.ssh/authorized_keys is not a file, the SSH keys are not synced" >&2; exit 1; fi
    if [ -e "$k" ] && [ ! -r "$k" ]; then echo "~$2/.ssh/authorized_keys cannot be read by $2 (another user, root perhaps, owns it): root'"'"'s SSH keys are not synced until it is $2'"'"'s again (chown $2: ~$2/.ssh/authorized_keys)" >&2; exit 1; fi
    if [ -d .ssh ] && { [ ! -w .ssh ] || [ ! -x .ssh ]; }; then echo "~$2/.ssh cannot be written by $2 (another user, root perhaps, owns it): root'"'"'s SSH keys are not synced until it is $2'"'"'s again (chown $2: ~$2/.ssh)" >&2; exit 1; fi
    keys="$(cat)" || exit 1
    if [ ! -e "$k" ] && ! printf "%s\n" "$keys" | grep -qv -e "^[[:space:]]*\$" -e "^[[:space:]]*#"; then exit 0; fi
    mkdir -p .ssh && chmod 0700 .ssh || exit 1
    cur=/dev/null; [ ! -e "$k" ] || cur="$k"
    t="$(mktemp .ssh/.authorized_keys.XXXXXX)" || exit 1
    if KEYS="$keys" awk -v b="$3" -v e="$4" "$5" "$cur" >"$t" && chmod 0600 "$t"; then
      if [ "$cur" = "$k" ] && cmp -s "$t" "$k" && [ "$(stat -c %a "$k")" = 600 ]; then rm -f "$t"; exit 0; fi
      if mv -fT "$t" "$k"; then exit 0; fi
    fi
    rm -f "$t"; exit 1' sh "$(p "/home/$1")" "$1" "$HOST_USER_KEYS_BEGIN" "$HOST_USER_KEYS_END" "$HOST_USER_KEYS_AWK" <"$src" 8<&-
}

# host_user_keys_sum: a checksum of root's authorized_keys as it is now (the same for none and empty).
host_user_keys_sum() {
  { cat "$(p /root/.ssh/authorized_keys)" 2>/dev/null || true; } | sha256sum
}

# host_user_sync_keys <user>: the block synced (host_user_sync_keys_once) under a lock root holds in
# /run, so the path unit's run and rc update's never overlap: a second one waits up to
# VA_KEYS_LOCK_WAIT seconds (30, below the 60 second limit of both) and fails without writing. The
# lock's directory is 0700 and the lock 0600, both root's: an app user cannot open it, so it cannot
# hold it to stop every sync. When root's keys changed while a sync
# ran (a checksum taken before it, compared after), it runs again, three times at most: the path unit
# is started again by such a change anyway, so a sync never chases a file that keeps changing.
host_user_sync_keys() {
  local lock
  lock="$(p "/run/vps-apps/keys-$1.lock")"
  if ! (umask 077 && mkdir -p "$(dirname "$lock")" && chmod 0700 "$(dirname "$lock")" &&
    : >>"$lock" && chmod 0600 "$lock"); then
    echo "host user: cannot make the lock $lock, $1's SSH keys are not synced" >&2
    return 1
  fi
  (
    local before
    if ! flock -w "${VA_KEYS_LOCK_WAIT:-30}" 8; then
      echo "host user: another sync of $1's SSH keys still runs after ${VA_KEYS_LOCK_WAIT:-30} seconds, this one is skipped" >&2
      exit 1
    fi
    for _ in 1 2 3; do
      before="$(host_user_keys_sum)"
      host_user_sync_keys_once "$1" || exit 1
      [ "$(host_user_keys_sum)" != "$before" ] || exit 0
    done
    log "host user: root's SSH keys changed during each of 3 syncs for $1; the next change syncs them again"
  ) 8<"$lock"
}

# host_user_keys_units <user>: the path unit that starts the sync each time root's authorized_keys
# changes (PathChanged: written and closed, or replaced), and the oneshot it starts, which runs this
# file as a program from the current code, at most 60 seconds. The oneshot also runs at boot (for a
# change made while the server was off). Neither has a start limit: a burst of key changes must not
# stop them for good, as systemd's default (5 starts in 10 seconds) would. The path unit is enabled
# and started, the oneshot enabled. Only a plain user name makes units.
# They live in /usr/local/lib/systemd/system, not /etc/systemd/system: systemctl mask, the owner's
# opt-out, puts its /dev/null link in /etc and refuses when a unit file is there. A copy an earlier
# build left in /etc (one that says "Managed by vps-apps") is disabled and removed first; any other
# file there is the owner's and stays.
host_user_keys_units() {
  local user="$1" dir etc f
  local -a stale=()
  if ! [[ "$user" =~ ^[a-z][a-z0-9_-]{0,31}$ ]]; then
    echo "host user: '$user' is not a plain user name, no SSH key units are written" >&2
    return 1
  fi
  etc="$(p /etc/systemd/system)"
  for f in "vps-apps-$user-keys.path" "vps-apps-$user-keys.service"; do
    if [ -f "$etc/$f" ] && [ ! -L "$etc/$f" ] && grep -q '^# Managed by vps-apps' "$etc/$f"; then
      stale+=("$f")
    fi
  done
  if [ "${#stale[@]}" -gt 0 ]; then
    systemctl disable "${stale[@]}" || true
    for f in "${stale[@]}"; do rm -f "${etc:?}/$f" || return 1; done
  fi
  dir="$(p /usr/local/lib/systemd/system)"
  mkdir -p "$dir" || return 1
  write_atomic "$dir/vps-apps-$user-keys.service" 0644 <<EOF || return 1
# Managed by vps-apps: root's SSH keys copied into the block kept for them in
# ~$user/.ssh/authorized_keys, so $user logs in with root's keys (lib/host-user.sh). Started by
# vps-apps-$user-keys.path when root's keys change, and at boot.
[Unit]
Description=vps-apps: root's SSH keys for the user $user
StartLimitIntervalSec=0
ConditionPathExists=/opt/vps-apps/current/lib/host-user.sh

[Service]
Type=oneshot
TimeoutStartSec=60
ExecStart=/bin/bash /opt/vps-apps/current/lib/host-user.sh sync-keys $user

[Install]
WantedBy=multi-user.target
EOF
  write_atomic "$dir/vps-apps-$user-keys.path" 0644 <<EOF || return 1
# Managed by vps-apps: starts vps-apps-$user-keys.service each time root's SSH keys change.
[Unit]
Description=vps-apps: follow root's SSH keys for the user $user
StartLimitIntervalSec=0

[Path]
PathChanged=/root/.ssh/authorized_keys
Unit=vps-apps-$user-keys.service

[Install]
WantedBy=paths.target
EOF
  systemctl daemon-reload || return 1
  systemctl enable "vps-apps-$user-keys.service" || return 1
  systemctl enable --now "vps-apps-$user-keys.path"
}

# The path of this file, for the bounded sync below.
HOST_USER_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/host-user.sh"

# host_user_keys_setup <user> [bounded]: the key units, then the block synced now (install, and rc
# update with "bounded": the sync unit's program under a 60 second timeout, so rc update never hangs
# on it). When the owner masked vps-apps-<user>-keys.path, the opt-out, nothing is written (a unit
# written over the mask would undo it) and nothing is synced.
host_user_keys_setup() {
  case "$(systemctl is-enabled "vps-apps-$1-keys.path" 2>/dev/null || true)" in
    masked | masked-runtime)
      echo "vps-apps-$1-keys.path is masked: root's SSH keys are not synced to $1"
      return 0
      ;;
  esac
  host_user_keys_units "$1" || return 1
  if [ "${2:-}" = bounded ]; then
    timeout 60 bash "$HOST_USER_LIB" sync-keys "$1"
  else
    host_user_sync_keys "$1"
  fi
}

# host_user_write_once <user> <name> <mode>: what is on the input, as ~<user>/<name> with that mode,
# written by the user, only when nothing is there (a link counts as something: it is kept, never
# written through).
host_user_write_once() {
  # shellcheck disable=SC2016 # expanded by the user's shell
  host_user_as "$1" /bin/sh -c 'umask 077; cd "$1" || exit 1; if [ -e "$2" ] || [ -L "$2" ]; then cat >/dev/null; exit 0; fi
    t="$(mktemp ".$2.XXXXXX")" || exit 1
    if cat >"$t" && chmod "$3" "$t" && mv -fT "$t" "$2"; then exit 0; fi
    rm -f "$t"; exit 1' sh "$(p "/home/$1")" "$2" "$3"
}

# host_user_write_tree <user> <name> <source dir> <file...>: the files of <source dir> as the directory
# ~<user>/<name> (0755, its files 0644), only when nothing is there: whatever is there is the
# customer's. The user unpacks them from a tar stream into a directory of its own first, so a failure
# leaves no half tree.
host_user_write_tree() {
  local user="$1" name="$2" src="$3"
  local -a rc
  shift 3
  # shellcheck disable=SC2016 # expanded by the user's shell
  tar -C "$src" -cf - "$@" |
    host_user_as "$user" /bin/sh -c 'umask 022; cd "$1" || exit 1; t=""; if [ -e "$2" ] || [ -L "$2" ]; then cat >/dev/null; exit 0; fi
      t="$(mktemp -d ".$2-starter.XXXXXX")" && tar -xf - -C "$t" --no-same-owner --no-same-permissions &&
      chmod 0755 "$t" && find "$t" -mindepth 1 -type f -exec chmod 0644 {} + && mv -T "$t" "$2" && exit 0
      [ -z "$t" ] || rm -rf "$t"; exit 1' sh "$(p "/home/$user")" "$name"
  rc=("${PIPESTATUS[@]}")
  [ "${rc[0]}" -eq 0 ] && [ "${rc[1]}" -eq 0 ]
}

# Run as a program (vps-apps-<user>-keys.service, and rc update's bounded sync): the user's block
# synced with root's keys, for the users the host apps make only. Nothing when the owner masked
# vps-apps-<user>-keys.path (the opt-out; the boot run still starts), and nothing, said in the
# journal, when the user is gone (the app removed, its units left): the unit must not fail each boot.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -o pipefail
  VA_HOST_USER_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  # shellcheck source=lib/common.sh
  . "$VA_HOST_USER_ROOT/lib/common.sh"
  case "${1:-} ${2:-}" in
    "sync-keys node" | "sync-keys python" | "sync-keys laravel") ;;
    *)
      echo "usage: host-user.sh sync-keys <node|python|laravel>" >&2
      exit 2
      ;;
  esac
  case "$(systemctl is-enabled "vps-apps-$2-keys.path" 2>/dev/null || true)" in
    masked | masked-runtime) exit 0 ;;
  esac
  if [ -z "$(getent passwd "$2")" ]; then
    echo "host user: there is no user $2, no SSH keys to sync" >&2
    exit 0
  fi
  host_user_sync_keys "$2" || exit 1
fi
