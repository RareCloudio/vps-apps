#!/usr/bin/env bats
load test_helper

# Root's SSH keys, kept in a block of an app user's own authorized_keys (lib/host-user.sh): the
# nodejs and python apps tell the customer to log in as node or python with root's key, and a key
# added to root later (from the hosting panel) must reach that user too. The block holds exactly
# root's keys; every line outside it is the customer's and stays as it is.

setup() {
  ROOT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  # shellcheck source=../lib/common.sh
  . "$ROOT_DIR/lib/common.sh"
  # shellcheck source=../lib/host-user.sh
  . "$ROOT_DIR/lib/host-user.sh"
  CALLS="$STUB_TMP/calls.log"
  HOME_DIR="$(p /home/node)"
  KEYS="$HOME_DIR/.ssh/authorized_keys"
  mkdir -p "$(p /root/.ssh)" "$HOME_DIR"
  BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$BIN"
  # runuser logs its argv and runs the command as the test's own user: what node would do in its
  # home. setsid logs its argv and runs the command after -w.
  cat >"$BIN/runuser" <<SH
#!/usr/bin/env bash
printf 'runuser %s\n' "\$*" >>"$CALLS"
while [ "\$#" -gt 0 ] && [ "\$1" != -- ]; do shift; done
shift
exec "\$@"
SH
  cat >"$BIN/setsid" <<SH
#!/usr/bin/env bash
printf 'setsid %s\n' "\$*" >>"$CALLS"
[ "\$1" != -w ] || shift
exec "\$@"
SH
  cat >"$BIN/chown" <<SH
#!/usr/bin/env bash
printf 'chown %s\n' "\$*" >>"$CALLS"
SH
  chmod +x "$BIN"/*
  PATH="$BIN:$PATH"
  A='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAA customer@laptop'
  B='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBBBB customer@phone'
  MINE='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMine deploy@ci'
  BEGIN='# BEGIN vps-apps: root keys'
  END='# END vps-apps: root keys'
}

root_keys() { printf '%s\n' "$@" >"$(p /root/.ssh/authorized_keys)"; }

# block_of <file>: the lines between the markers, without the markers and the comment line.
block_of() { sed -n "/^$BEGIN\$/,/^$END\$/p" "$1" | sed '1d;$d' | grep -v '^#' || true; }

@test "with no file yet, node gets one holding root's keys in the block, 0600 in a 0700 .ssh, written by node" {
  root_keys "$A" "$B"
  host_user_sync_keys node
  [ -f "$KEYS" ] && [ ! -L "$KEYS" ]
  [ "$(block_of "$KEYS")" = "$(printf '%s\n%s' "$A" "$B")" ]
  [ "$(head -n 1 "$KEYS")" = "$BEGIN" ]
  [ "$(tail -n 1 "$KEYS")" = "$END" ]
  [ "$(stat -c %a "$KEYS")" = 600 ]
  [ "$(stat -c %a "$HOME_DIR/.ssh")" = 700 ]
  grep -qE '^setsid -w runuser -u node -- env -i HOME=/home/node ' "$CALLS"
  refute_grep -q '^chown' "$CALLS"
  [ -z "$(find "$HOME_DIR/.ssh" -mindepth 1 -name '.*')" ]
}

@test "a key added to root is added to the block" {
  root_keys "$A"
  host_user_sync_keys node
  root_keys "$A" "$B"
  host_user_sync_keys node
  [ "$(block_of "$KEYS")" = "$(printf '%s\n%s' "$A" "$B")" ]
}

@test "a key removed from root is removed from the block" {
  root_keys "$A" "$B"
  host_user_sync_keys node
  root_keys "$B"
  host_user_sync_keys node
  [ "$(block_of "$KEYS")" = "$B" ]
  refute_grep -qF "$A" "$KEYS"
}

@test "the customer's own lines, before and after the block, are kept byte for byte" {
  root_keys "$A"
  host_user_sync_keys node
  { printf '# my deploy key\n%s\n\n' "$MINE"; cat "$KEYS"; printf 'from="10.0.0.1" %s\n' "$MINE"; } >"$KEYS.new"
  mv "$KEYS.new" "$KEYS"
  root_keys "$B"
  host_user_sync_keys node
  [ "$(sed -n 1,3p "$KEYS")" = "$(printf '# my deploy key\n%s\n' "$MINE")" ]
  [ "$(sed -n 4p "$KEYS")" = "$BEGIN" ]
  [ "$(tail -n 1 "$KEYS")" = "from=\"10.0.0.1\" $MINE" ]
  [ "$(block_of "$KEYS")" = "$B" ]
  [ "$(grep -c "^$BEGIN\$" "$KEYS")" = 1 ]
}

@test "a file without a block keeps its lines, and the block is added at its end" {
  mkdir -p "$HOME_DIR/.ssh"
  printf '%s\n' "$MINE" >"$KEYS"
  chmod 0644 "$KEYS"
  root_keys "$A"
  host_user_sync_keys node
  [ "$(head -n 1 "$KEYS")" = "$MINE" ]
  [ "$(sed -n 2p "$KEYS")" = "$BEGIN" ]
  [ "$(block_of "$KEYS")" = "$A" ]
  [ "$(stat -c %a "$KEYS")" = 600 ]
}

@test "the one-time copy of earlier releases moves into the block, so a key root drops leaves node too" {
  # An earlier release copied root's file once, as it was: those lines become the block's.
  root_keys "$A" "$B"
  mkdir -p "$HOME_DIR/.ssh"
  printf '%s\n%s\n%s\n' "$A" "$MINE" "$B" >"$KEYS"
  host_user_sync_keys node
  [ "$(head -n 1 "$KEYS")" = "$MINE" ]
  [ "$(block_of "$KEYS")" = "$(printf '%s\n%s' "$A" "$B")" ]
  [ "$(grep -cF "$A" "$KEYS")" = 1 ]
  root_keys "$B"
  host_user_sync_keys node
  refute_grep -qF "$A" "$KEYS"
  grep -qxF "$MINE" "$KEYS"
}

@test "root's comments and blank lines are not keys and stay out of the block" {
  root_keys '# keys for this server' '' "$A" '   ' "$B"
  host_user_sync_keys node
  [ "$(block_of "$KEYS")" = "$(printf '%s\n%s' "$A" "$B")" ]
  refute_grep -qx '# keys for this server' "$KEYS"
}

@test "root's file missing: no file is made for node, and an existing block is emptied" {
  rm -f "$(p /root/.ssh/authorized_keys)"
  host_user_sync_keys node
  [ ! -e "$KEYS" ]
  root_keys "$A"
  host_user_sync_keys node
  printf '%s\n' "$MINE" >>"$KEYS"
  rm "$(p /root/.ssh/authorized_keys)"
  host_user_sync_keys node
  [ -z "$(block_of "$KEYS")" ]
  grep -qxF "$BEGIN" "$KEYS"
  grep -qxF "$MINE" "$KEYS"
}

@test "a sync that changes nothing rewrites nothing" {
  root_keys "$A"
  host_user_sync_keys node
  local inode
  inode="$(stat -c %i "$KEYS")"
  host_user_sync_keys node
  [ "$(stat -c %i "$KEYS")" = "$inode" ]
}

@test "a block whose end marker was deleted runs to the end of the file" {
  root_keys "$A"
  host_user_sync_keys node
  sed -i "/^$END\$/d" "$KEYS"
  printf '%s\n' "$B" >>"$KEYS"
  root_keys "$MINE"
  host_user_sync_keys node
  [ "$(block_of "$KEYS")" = "$MINE" ]
  [ "$(grep -c "^$BEGIN\$" "$KEYS")" = 1 ]
  [ "$(grep -c "^$END\$" "$KEYS")" = 1 ]
}

@test "root writes nothing through a link in node's home: .ssh or authorized_keys" {
  local link
  root_keys "$A"
  for link in .ssh .ssh/authorized_keys; do
    rm -rf "$HOME_DIR" "$BATS_TEST_TMPDIR/elsewhere"
    mkdir -p "$HOME_DIR/.ssh" "$BATS_TEST_TMPDIR/elsewhere"
    [ "$link" != .ssh ] || rmdir "$HOME_DIR/.ssh"
    ln -s "$BATS_TEST_TMPDIR/elsewhere" "$HOME_DIR/$link"
    run host_user_sync_keys node
    [ "$status" -ne 0 ]
    [ -z "$(ls -A "$BATS_TEST_TMPDIR/elsewhere")" ] || { echo "written through $link"; return 1; }
  done
}

@test "the units: a path unit on root's authorized_keys starts a oneshot that syncs the user's block" {
  host_user_keys_units node
  local d
  d="$(p /etc/systemd/system)"
  grep -qxF 'PathChanged=/root/.ssh/authorized_keys' "$d/vps-apps-node-keys.path"
  grep -qxF 'Unit=vps-apps-node-keys.service' "$d/vps-apps-node-keys.path"
  grep -qxF 'WantedBy=paths.target' "$d/vps-apps-node-keys.path"
  grep -qxF 'Type=oneshot' "$d/vps-apps-node-keys.service"
  grep -qxF 'ExecStart=/bin/bash /opt/vps-apps/current/lib/host-user.sh sync-keys node' "$d/vps-apps-node-keys.service"
  [ "$(stat -c %a "$d/vps-apps-node-keys.path")" = 644 ]
  [ "$(stat -c %a "$d/vps-apps-node-keys.service")" = 644 ]
  grep -qxF 'daemon-reload' "$BATS_TEST_TMPDIR/systemctl.log"
  grep -qxF 'enable --now vps-apps-node-keys.path' "$BATS_TEST_TMPDIR/systemctl.log"
}

@test "the units are written for a plain user name only" {
  run host_user_keys_units 'node/../x'
  [ "$status" -ne 0 ]
  [ -z "$(find "$(p /etc/systemd/system)" -name '*.path' 2>/dev/null)" ]
}

@test "the sync unit's program syncs node or python, and refuses any other user" {
  root_keys "$A"
  getent() { [ "$1 $2" = "passwd node" ] && echo 'node:x:998:998::/home/node:/bin/bash'; }
  export -f getent
  run bash "$ROOT_DIR/lib/host-user.sh" sync-keys node
  [ "$status" -eq 0 ]
  [ "$(block_of "$KEYS")" = "$A" ]
  run bash "$ROOT_DIR/lib/host-user.sh" sync-keys root
  [ "$status" -eq 2 ]
  run bash "$ROOT_DIR/lib/host-user.sh" sync-keys
  [ "$status" -eq 2 ]
  # python has no account here: nothing to sync, and it says so.
  run bash "$ROOT_DIR/lib/host-user.sh" sync-keys python
  [ "$status" -eq 1 ]
}
