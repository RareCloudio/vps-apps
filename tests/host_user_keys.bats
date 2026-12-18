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
  # With $STUB_TMP/next_root_keys, root's file is replaced by it while the first sync runs (after the
  # sync opened the old one); with $STUB_TMP/always_change, a key is added to root's file during every
  # sync.
  cat >"$BIN/runuser" <<SH
#!/usr/bin/env bash
printf 'runuser %s\n' "\$*" >>"$CALLS"
if [ -f "$STUB_TMP/next_root_keys" ]; then mv "$STUB_TMP/next_root_keys" "$VPS_APPS_ROOT/root/.ssh/authorized_keys"; fi
if [ -f "$STUB_TMP/always_change" ]; then echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI\$RANDOM\$RANDOM more@keys" >>"$VPS_APPS_ROOT/root/.ssh/authorized_keys"; fi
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
  # timeout logs its argv, then runs the real one.
  cat >"$BIN/timeout" <<SH
#!/usr/bin/env bash
printf 'timeout %s\n' "\$*" >>"$CALLS"
exec /usr/bin/timeout "\$@"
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

# section_of <file> <section>: the lines of one [section] of a unit file.
section_of() { awk -v s="[$2]" '/^\[/ { on = ($0 == s); next } on && NF' "$1"; }

@test "the units: a path unit on root's authorized_keys starts a oneshot that syncs the user's block" {
  host_user_keys_units node
  local d
  d="$(p /usr/local/lib/systemd/system)"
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

@test "the units live in /usr/local/lib/systemd/system, so systemctl mask can put its link in /etc" {
  # systemctl mask writes /etc/systemd/system/<unit> -> /dev/null, and refuses ("already exists")
  # when a unit file is there: the documented opt-out only works with the units outside /etc.
  host_user_keys_units node
  [ -f "$(p /usr/local/lib/systemd/system/vps-apps-node-keys.path)" ]
  [ -f "$(p /usr/local/lib/systemd/system/vps-apps-node-keys.service)" ]
  [ ! -e "$(p /etc/systemd/system/vps-apps-node-keys.path)" ]
  [ ! -e "$(p /etc/systemd/system/vps-apps-node-keys.service)" ]
}

@test "a copy of the units left in /etc by an earlier build is disabled and removed, anything else there is kept" {
  local etc
  etc="$(p /etc/systemd/system)"
  mkdir -p "$etc"
  printf '# Managed by vps-apps: an earlier build\n[Path]\n' >"$etc/vps-apps-node-keys.path"
  printf '# Managed by vps-apps: an earlier build\n[Service]\n' >"$etc/vps-apps-node-keys.service"
  printf '[Service]\nExecStart=/bin/true\n' >"$etc/vps-apps-python-keys.service"
  host_user_keys_units node
  [ ! -e "$etc/vps-apps-node-keys.path" ]
  [ ! -e "$etc/vps-apps-node-keys.service" ]
  grep -qxF 'disable vps-apps-node-keys.path vps-apps-node-keys.service' "$BATS_TEST_TMPDIR/systemctl.log"
  # The earlier copy goes before the new units are enabled.
  [ "$(grep -nxF 'disable vps-apps-node-keys.path vps-apps-node-keys.service' "$BATS_TEST_TMPDIR/systemctl.log" | cut -d: -f1)" -lt \
    "$(grep -nxF 'enable --now vps-apps-node-keys.path' "$BATS_TEST_TMPDIR/systemctl.log" | cut -d: -f1)" ]
  # A unit file vps-apps did not write stays, whatever its name.
  host_user_keys_units python
  [ -f "$etc/vps-apps-python-keys.service" ]
  refute_grep -q '^disable vps-apps-python' "$BATS_TEST_TMPDIR/systemctl.log"
}

@test "the sync unit does not run once the code that it runs is gone" {
  host_user_keys_units node
  section_of "$(p /usr/local/lib/systemd/system/vps-apps-node-keys.service)" Unit |
    grep -qxF 'ConditionPathExists=/opt/vps-apps/current/lib/host-user.sh'
}

@test "a burst of key changes never stops the units: no start limit on either" {
  # systemd's default (5 starts in 10 seconds) would fail the service on a burst of writes, and the
  # path unit with it, for good.
  host_user_keys_units node
  local d
  d="$(p /usr/local/lib/systemd/system)"
  section_of "$d/vps-apps-node-keys.service" Unit | grep -qxF 'StartLimitIntervalSec=0'
  section_of "$d/vps-apps-node-keys.path" Unit | grep -qxF 'StartLimitIntervalSec=0'
}

@test "the sync also runs at boot, for a change made while the server was off, and never runs past 60 seconds" {
  host_user_keys_units node
  local d
  d="$(p /usr/local/lib/systemd/system)"
  section_of "$d/vps-apps-node-keys.service" Install | grep -qxF 'WantedBy=multi-user.target'
  section_of "$d/vps-apps-node-keys.service" Service | grep -qxF 'TimeoutStartSec=60'
  grep -qxF 'enable vps-apps-node-keys.service' "$BATS_TEST_TMPDIR/systemctl.log"
}

@test "a change to root's keys while a sync runs is synced too, before the sync ends" {
  root_keys "$A"
  printf '%s\n' "$A" "$B" >"$STUB_TMP/next_root_keys"
  host_user_sync_keys node
  [ "$(block_of "$KEYS")" = "$(printf '%s\n%s' "$A" "$B")" ]
  [ "$(grep -c '^runuser ' "$CALLS")" = 2 ]
}

@test "a sync with nothing changing under it runs once" {
  root_keys "$A"
  host_user_sync_keys node
  [ "$(grep -c '^runuser ' "$CALLS")" = 1 ]
}

@test "root's keys that never stop changing end the sync after three runs, which says so" {
  root_keys "$A"
  : >"$STUB_TMP/always_change"
  run host_user_sync_keys node
  [ "$status" -eq 0 ]
  [ "$(grep -c '^runuser ' "$CALLS")" = 3 ]
  grep -q "root's SSH keys changed during each of 3 syncs for node" "$(p /var/log/vps-apps-install.log)"
}

@test "two syncs never overlap: a second one waits for the lock, and gives up without writing" {
  root_keys "$A"
  local lock
  lock="$(p /run/vps-apps/keys-node.lock)"
  mkdir -p "$(dirname "$lock")"
  : >"$lock"
  flock "$lock" sleep 3 &
  sleep 0.5
  VA_KEYS_LOCK_WAIT=1 run host_user_sync_keys node
  wait
  [ "$status" -ne 0 ]
  [[ "$output" == *"another sync of node's SSH keys"* ]]
  [ ! -e "$KEYS" ]
  # Free again: the sync runs.
  host_user_sync_keys node
  [ "$(block_of "$KEYS")" = "$A" ]
}

@test "the lock is root's alone: /run/vps-apps 0700 and the lock file 0600, so an app user cannot hold it" {
  root_keys "$A"
  mkdir -p "$(p /run/vps-apps)"
  chmod 0755 "$(p /run/vps-apps)"
  host_user_sync_keys node
  [ "$(stat -c %a "$(p /run/vps-apps)")" = 700 ]
  [ "$(stat -c %a "$(p /run/vps-apps/keys-node.lock)")" = 600 ]
}

@test "a second sync waits 30 seconds for the lock by default, below the units' 60 second timeout" {
  grep -qF 'flock -w "${VA_KEYS_LOCK_WAIT:-30}" 8' "$ROOT_DIR/lib/host-user.sh"
  refute_grep -qF 'VA_KEYS_LOCK_WAIT:-60' "$ROOT_DIR/lib/host-user.sh"
}

@test "the block's own comment says it is rewritten from root's keys, and what a missing END line costs" {
  root_keys "$A"
  host_user_sync_keys node
  grep -qF "rewritten from /root/.ssh/authorized_keys" "$KEYS"
  grep -qF "without the END line below, every line after this one is dropped" "$KEYS"
}

@test "an authorized_keys node cannot read (another user's file) is reported in plain words" {
  [ "$(id -u)" != 0 ] || skip "root reads every file"
  root_keys "$A"
  mkdir -p "$HOME_DIR/.ssh"
  printf '%s\n' "$MINE" >"$KEYS"
  chmod 0000 "$KEYS"
  run host_user_sync_keys node
  chmod 0600 "$KEYS"
  [ "$status" -ne 0 ]
  [[ "$output" == *"~node/.ssh/authorized_keys cannot be read by node"* ]]
  [[ "$output" != *awk* ]]
  [ "$(cat "$KEYS")" = "$MINE" ]
}

@test "the rc update sync (bounded) runs the sync unit's program under a 60 second timeout" {
  root_keys "$A"
  getent() { [ "$1 $2" = "passwd node" ] && echo 'node:x:998:998::/home/node:/bin/bash'; }
  export -f getent
  host_user_keys_setup node bounded
  grep -qE "^timeout 60 bash [^ ]*/lib/host-user\.sh sync-keys node$" "$CALLS"
  [ "$(block_of "$KEYS")" = "$A" ]
}

@test "a masked path unit is the opt-out: no unit is written over the mask and no key is synced" {
  root_keys "$A"
  local etc
  etc="$(p /etc/systemd/system)"
  mkdir -p "$etc"
  # Where systemctl mask puts it.
  ln -s /dev/null "$etc/vps-apps-node-keys.path"
  printf 'masked\n' >"$STUB_TMP/systemctl_is-enabled"
  run host_user_keys_setup node
  [ "$status" -eq 0 ]
  [[ "$output" == *"vps-apps-node-keys.path is masked"* ]]
  [ "$(readlink "$etc/vps-apps-node-keys.path")" = /dev/null ]
  [ ! -e "$(p /usr/local/lib/systemd/system/vps-apps-node-keys.service)" ]
  [ ! -e "$(p /usr/local/lib/systemd/system/vps-apps-node-keys.path)" ]
  [ ! -e "$KEYS" ]
  refute_grep -q '^enable' "$BATS_TEST_TMPDIR/systemctl.log"
  # The boot run of a service enabled before the mask syncs nothing either.
  getent() { [ "$1 $2" = "passwd node" ] && echo 'node:x:998:998::/home/node:/bin/bash'; }
  export -f getent
  run bash "$ROOT_DIR/lib/host-user.sh" sync-keys node
  [ "$status" -eq 0 ]
  [ ! -e "$KEYS" ]
}

@test "the units are written for a plain user name only" {
  run host_user_keys_units 'node/../x'
  [ "$status" -ne 0 ]
  [ -z "$(find "$(p /etc/systemd/system)" "$(p /usr/local/lib/systemd/system)" -name '*.path' 2>/dev/null)" ]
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
  # python has no account here (the app was removed, its units were not): nothing to sync, which it
  # says, and the unit does not fail at every boot for it.
  run bash "$ROOT_DIR/lib/host-user.sh" sync-keys python
  [ "$status" -eq 0 ]
  [[ "$output" == *"there is no user python, no SSH keys to sync"* ]]
}
