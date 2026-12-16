#!/usr/bin/env bash
# The unprivileged user an app on the server itself runs as (apps/python: the user python). Sourced
# by such an app's app.sh after lib/common.sh, never executed.
#
# Root never writes in that user's home: the user controls it, so a link the user planted there would
# turn a write of root's into one anywhere on the server. Everything that goes there is written by
# the user itself (host_user_as), from what root reads on the user's input, and only when nothing is
# there yet: from then on it is the customer's. Root runs no chown or chmod in that home.
#
# apps/nodejs/app.sh has its own copies of these helpers for the user node (nodejs_as_node,
# nodejs_user_safe, nodejs_copy_keys); they behave the same, for a system user.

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

# host_user_copy_keys <user>: root's authorized_keys, when there is one, as the user's own copy,
# once: keys the user already has are kept. The user writes it, from root's file on its input (umask
# 077: .ssh 0700, the file 0600); a link where it would go is refused.
host_user_copy_keys() {
  local root_keys
  root_keys="$(p /root/.ssh/authorized_keys)"
  [ -f "$root_keys" ] || return 0
  # shellcheck disable=SC2016 # expanded by the user's shell
  host_user_as "$1" /bin/sh -c 'umask 077; cd "$1" || exit 1; k=.ssh/authorized_keys
    if [ -L .ssh ] || [ -L "$k" ]; then echo "~$2/.ssh or its authorized_keys is a link, the SSH keys are not copied" >&2; exit 1; fi
    [ ! -e "$k" ] || exit 0
    mkdir -p .ssh && chmod 0700 .ssh || exit 1
    t="$(mktemp .ssh/.authorized_keys.XXXXXX)" || exit 1
    if cat >"$t" && chmod 0600 "$t" && mv -fT "$t" "$k"; then exit 0; fi
    rm -f "$t"; exit 1' sh "$(p "/home/$1")" "$1" <"$root_keys"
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
