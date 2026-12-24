#!/usr/bin/env bats
load test_helper

setup() {
  # shellcheck source=../lib/common.sh
  . "$BATS_TEST_DIRNAME/../lib/common.sh"
  # shellcheck source=../lib/apt.sh
  . "$BATS_TEST_DIRNAME/../lib/apt.sh"
  # shellcheck source=/dev/null
  for f in "$BATS_TEST_DIRNAME"/../base/[0-9]*.sh; do . "$f"; done
  CALLS="$BATS_TEST_TMPDIR/calls.log"
  : >"$CALLS"
  mkdir -p "$(p /proc)" "$(p /etc)"
  # systemctl is-enabled answers "enabled" for every unit, as on a fresh server, unless a test says
  # otherwise.
  printf 'enabled\n' >"$BATS_TEST_TMPDIR/systemctl_is-enabled"
}

meminfo() { printf 'MemTotal:       %s kB\n' "$1" >"$(p /proc/meminfo)"; }

@test "apt_safe repairs an interrupted dpkg first" {
  apt_safe install foo
  apt_safe update
  [ "$(sed -n 1p "$CALLS")" = "dpkg --configure -a" ]
  [ "$(sed -n 2p "$CALLS")" = "apt-get -o DPkg::Lock::Timeout=600 -y install foo" ]
  [ "$(sed -n 3p "$CALLS")" = "dpkg --configure -a" ]
  [ "$(sed -n 4p "$CALLS")" = "apt-get -o DPkg::Lock::Timeout=600 -y update" ]
}

@test "apt_safe waits while another process holds the dpkg lock, then repairs dpkg" {
  echo 2 >"$BATS_TEST_TMPDIR/fuser_held"
  VA_APT_LOCK_INTERVAL=0 apt_safe install foo
  [ "$(wc -l <"$BATS_TEST_TMPDIR/fuser.log")" -eq 3 ]
  [ "$(sed -n 1p "$BATS_TEST_TMPDIR/fuser.log")" = "$(p /var/lib/dpkg/lock-frontend) $(p /var/lib/dpkg/lock) $(p /var/lib/apt/lists/lock) $(p /var/cache/apt/archives/lock)" ]
  [ "$(sed -n 1p "$CALLS")" = "dpkg --configure -a" ]
}

@test "the lock wait covers apt's lists and archives locks, not only dpkg's" {
  # An apt-get update of unattended-upgrades or apt-daily holds the lists lock without the dpkg lock.
  echo 1 >"$BATS_TEST_TMPDIR/fuser_held"
  VA_APT_LOCK_INTERVAL=0 apt_wait_lock
  grep -qF "$(p /var/lib/apt/lists/lock)" "$BATS_TEST_TMPDIR/fuser.log"
  grep -qF "$(p /var/cache/apt/archives/lock)" "$BATS_TEST_TMPDIR/fuser.log"
  [ "$(wc -l <"$BATS_TEST_TMPDIR/fuser.log")" -eq 2 ]
}

# --- the first-boot automatic upgrades, paused while the app installs ---------------------------

PAUSED=/var/lib/vps-apps/apt-paused

@test "pausing the automatic upgrades writes the marker first, stops the timers, then asks the services to stop without waiting, then waits for the locks" {
  # The marker exists before anything is stopped, so a resume always follows.
  systemctl() {
    [ -e "$(p "$PAUSED")" ] || echo "no marker yet" >>"$BATS_TEST_TMPDIR/order"
    printf 'systemctl %s\n' "$*" >>"$BATS_TEST_TMPDIR/order"
  }
  fuser() { echo fuser >>"$BATS_TEST_TMPDIR/order"; return 1; }
  apt_pause_auto_upgrades
  [ "$(cat "$BATS_TEST_TMPDIR/order")" = "$(printf '%s\n' \
    'systemctl stop apt-daily.timer apt-daily-upgrade.timer' \
    'systemctl stop --no-block apt-daily.service apt-daily-upgrade.service unattended-upgrades.service' \
    fuser)" ]
  [ -f "$(p "$PAUSED")" ]
  grep -q 'apt: automatic upgrades paused' "$(p /var/log/vps-apps-install.log)"
}

@test "pausing never kills anything: systemd's own stop, which unattended-upgrades ends between packages" {
  apt_pause_auto_upgrades
  refute_grep -qE '^(kill|stop --signal|.*(-9|SIGKILL|KILL))' "$BATS_TEST_TMPDIR/systemctl.log"
  refute_grep -qE '\b(kill|pkill|killall)\b' <(sed -n '/^apt_pause_auto_upgrades()/,/^}/p' "$BATS_TEST_DIRNAME/../lib/apt.sh" | grep -v '^ *#')
}

@test "a lock still held after the wait does not fail the pause: the first apt run waits again" {
  echo forever >"$BATS_TEST_TMPDIR/fuser_held"
  VA_APT_LOCK_WAIT=1 VA_APT_LOCK_INTERVAL=0.2 run apt_pause_auto_upgrades
  [ "$status" -eq 0 ]
  [ -f "$(p "$PAUSED")" ]
}

@test "without the marker nothing is paused: a resume could not follow" {
  mkdir -p "$(p /var/lib)"
  : >"$(p /var/lib/vps-apps)"
  run apt_pause_auto_upgrades
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/systemctl.log" ]
}

@test "resuming after ready starts the timers and unattended-upgrades again, then kicks one upgrade run in the background" {
  apt_pause_auto_upgrades
  : >"$BATS_TEST_TMPDIR/systemctl.log"
  apt_resume_auto_upgrades upgrade
  [ "$(grep -v '^is-enabled ' "$BATS_TEST_TMPDIR/systemctl.log")" = "$(printf '%s\n' \
    'start --no-block apt-daily.timer' \
    'start --no-block apt-daily-upgrade.timer' \
    'start --no-block unattended-upgrades.service' \
    'start --no-block apt-daily-upgrade.service')" ]
  [ ! -e "$(p "$PAUSED")" ]
  grep -q 'apt: automatic upgrades resumed' "$(p /var/log/vps-apps-install.log)"
}

@test "resuming after a failure starts the timers again but kicks no upgrade run" {
  apt_pause_auto_upgrades
  : >"$BATS_TEST_TMPDIR/systemctl.log"
  apt_resume_auto_upgrades
  grep -qxF 'start --no-block apt-daily.timer' "$BATS_TEST_TMPDIR/systemctl.log"
  grep -qxF 'start --no-block apt-daily-upgrade.timer' "$BATS_TEST_TMPDIR/systemctl.log"
  refute_grep -qxF 'start --no-block apt-daily-upgrade.service' "$BATS_TEST_TMPDIR/systemctl.log"
  [ ! -e "$(p "$PAUSED")" ]
}

@test "resuming does nothing when nothing was paused, so a second resume kicks no second run" {
  apt_pause_auto_upgrades
  apt_resume_auto_upgrades upgrade
  : >"$BATS_TEST_TMPDIR/systemctl.log"
  apt_resume_auto_upgrades upgrade
  [ ! -s "$BATS_TEST_TMPDIR/systemctl.log" ]
}

@test "resuming leaves a unit the owner disabled or masked alone" {
  apt_pause_auto_upgrades
  : >"$BATS_TEST_TMPDIR/systemctl.log"
  printf 'disabled\n' >"$BATS_TEST_TMPDIR/systemctl_is-enabled"
  apt_resume_auto_upgrades upgrade
  refute_grep -q '^start' "$BATS_TEST_TMPDIR/systemctl.log"
  [ ! -e "$(p "$PAUSED")" ]
}

@test "resuming skips a unit that cannot start (masked for this boot, or not found), so the marker never sticks" {
  local state
  for state in masked-runtime not-found; do
    apt_pause_auto_upgrades
    : >"$BATS_TEST_TMPDIR/systemctl.log"
    printf '%s\n' "$state" >"$BATS_TEST_TMPDIR/systemctl_is-enabled"
    apt_resume_auto_upgrades upgrade
    refute_grep -q '^start' "$BATS_TEST_TMPDIR/systemctl.log"
    [ ! -e "$(p "$PAUSED")" ] || { echo "marker kept for is-enabled '$state'"; return 1; }
  done
}

@test "an empty is-enabled answer counts as enabled: the units are started again" {
  # systemd 255 answers not-found for a unit it does not know; an empty answer says nothing, and a
  # pause must never be left in place on a guess.
  apt_pause_auto_upgrades
  : >"$BATS_TEST_TMPDIR/systemctl.log"
  : >"$BATS_TEST_TMPDIR/systemctl_is-enabled"
  apt_resume_auto_upgrades upgrade
  grep -qxF 'start --no-block apt-daily.timer' "$BATS_TEST_TMPDIR/systemctl.log"
  grep -qxF 'start --no-block apt-daily-upgrade.timer' "$BATS_TEST_TMPDIR/systemctl.log"
  grep -qxF 'start --no-block apt-daily-upgrade.service' "$BATS_TEST_TMPDIR/systemctl.log"
  [ ! -e "$(p "$PAUSED")" ]
}

@test "a unit that does not start again keeps the marker, so the after-finish step tries again" {
  apt_pause_auto_upgrades
  systemctl() {
    [ "$1" != is-enabled ] || { echo enabled; return 0; }
    printf '%s\n' "$*" >>"$BATS_TEST_TMPDIR/systemctl.log"
    [ "$*" != 'start --no-block apt-daily-upgrade.timer' ]
  }
  run apt_resume_auto_upgrades upgrade
  [ "$status" -ne 0 ]
  [ -f "$(p "$PAUSED")" ]
  # The others are still started.
  grep -qxF 'start --no-block apt-daily.timer' "$BATS_TEST_TMPDIR/systemctl.log"
  grep -qxF 'start --no-block unattended-upgrades.service' "$BATS_TEST_TMPDIR/systemctl.log"
  grep -q 'apt: could not start' "$(p /var/log/vps-apps-install.log)"
}

@test "a dpkg lock held past the wait fails apt_safe before dpkg runs" {
  echo forever >"$BATS_TEST_TMPDIR/fuser_held"
  VA_APT_LOCK_WAIT=1 VA_APT_LOCK_INTERVAL=0.2 run apt_safe install foo
  [ "$status" -ne 0 ]
  [ ! -s "$CALLS" ]
  grep -q 'apt: another process still holds the dpkg lock' "$(p /var/log/vps-apps-install.log)"
}

@test "packages are installed, auto-upgrades enabled and NTP switched on" {
  base_packages
  grep -qF "install unattended-upgrades fail2ban nftables bind9-dnsutils jq curl ca-certificates" "$CALLS"
  grep -qF 'APT::Periodic::Unattended-Upgrade "1";' "$(p /etc/apt/apt.conf.d/20auto-upgrades)"
  grep -qxF "timedatectl set-ntp true" "$CALLS"
}

# --- the updates the image lacks, installed during the install in one apt run -------------------

UPGRADE='apt-get -o DPkg::Lock::Timeout=600 -y --with-new-pkgs -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade'
SIMULATE='apt-get -s --with-new-pkgs upgrade'

# pending <n>: apt-get -s lists n packages to install, as on a server made from an older image.
pending() {
  local i
  : >"$BATS_TEST_TMPDIR/apt-get_simulate"
  for ((i = 1; i <= $1; i++)); do
    printf 'Inst pkg%s [1.0] (1.1 Ubuntu:24.04/noble-updates [amd64])\n' "$i" >>"$BATS_TEST_TMPDIR/apt-get_simulate"
  done
}

@test "the pending updates install in one apt run, after the package lists and before any package" {
  pending 3
  base_packages
  [ "$(grep '^apt-get ' "$CALLS")" = "$(printf '%s\n' \
    'apt-get -o DPkg::Lock::Timeout=600 -y update' \
    "$SIMULATE" \
    "$UPGRADE" \
    'apt-get -o DPkg::Lock::Timeout=600 -y install unattended-upgrades fail2ban nftables bind9-dnsutils jq curl ca-certificates')" ]
  # Through apt_safe: an interrupted dpkg (an install killed in the middle of the upgrade) is
  # repaired first, so a second run picks up where the first stopped.
  [ "$(grep -B1 -xF "$UPGRADE" "$CALLS" | head -1)" = "dpkg --configure -a" ]
  grep -q 'apt: installing 3 pending updates in one run' "$(p /var/log/vps-apps-install.log)"
  grep -qE 'apt: 3 pending updates installed in [0-9]+ seconds' "$(p /var/log/vps-apps-install.log)"
}

@test "the upgrade runs as every installer apt run: noninteractive, needrestart suspended, the lock waited for" {
  pending 1
  apt-get() {
    [ "${1:-}" != -s ] || { cat "$BATS_TEST_TMPDIR/apt-get_simulate"; return 0; }
    printf '%s|%s|%s\n' "${DEBIAN_FRONTEND:-}" "${NEEDRESTART_SUSPEND:-}" "$*" >>"$BATS_TEST_TMPDIR/env.log"
  }
  echo 1 >"$BATS_TEST_TMPDIR/fuser_held"
  VA_APT_LOCK_INTERVAL=0 apt_upgrade_pending
  grep -qxF "noninteractive|1|${UPGRADE#apt-get }" "$BATS_TEST_TMPDIR/env.log"
  [ "$(wc -l <"$BATS_TEST_TMPDIR/fuser.log")" -eq 2 ]
}

@test "the upgrade keeps phased updates phased, keeps changed config files and never reboots" {
  pending 2
  base_packages
  refute_grep -qi 'phased' "$CALLS"
  refute_grep -qE '^(reboot|shutdown|systemctl (reboot|kexec))' "$CALLS"
  grep -qxF "$UPGRADE" "$CALLS"
}

@test "a failed upgrade does not fail the install: a warning, and the base packages still install" {
  pending 2
  printf '%s' '-y --with-new-pkgs' >"$BATS_TEST_TMPDIR/apt-get_fail"
  run bash -c 'set -e; . "$1/../lib/common.sh"; . "$1/../lib/apt.sh"; . "$1/../base/10-packages.sh"
    timedatectl() { :; }; base_packages' _ "$BATS_TEST_DIRNAME"
  [ "$status" -eq 0 ]
  grep -qxF "$UPGRADE" "$CALLS"
  grep -qF 'install unattended-upgrades fail2ban' "$CALLS"
  grep -q 'apt: WARNING: the pending updates did not install' "$(p /var/log/vps-apps-install.log)"
}

@test "a simulation that fails is a warning too, and no upgrade runs" {
  pending 2
  printf '%s' '-s --with-new-pkgs' >"$BATS_TEST_TMPDIR/apt-get_fail"
  run bash -c 'set -e; . "$1/../lib/common.sh"; . "$1/../lib/apt.sh"; . "$1/../base/10-packages.sh"
    timedatectl() { :; }; base_packages' _ "$BATS_TEST_DIRNAME"
  [ "$status" -eq 0 ]
  refute_grep -qxF "$UPGRADE" "$CALLS"
  grep -qF 'install unattended-upgrades fail2ban' "$CALLS"
  grep -q 'apt: WARNING: cannot list the pending updates' "$(p /var/log/vps-apps-install.log)"
}

@test "with nothing pending (a second run, or an up-to-date image) no upgrade runs" {
  base_packages
  pending 0
  base_packages
  refute_grep -qxF "$UPGRADE" "$CALLS"
  [ "$(grep -c 'apt: no pending updates' "$(p /var/log/vps-apps-install.log)")" -eq 2 ]
}

@test "the swap size follows RAM" {
  local pair kb want
  for pair in 1:1 2:2 4:2 8:4; do
    kb=$(( ${pair%%:*} * 1048576 ))
    want="${pair##*:}"
    : >"$CALLS"
    rm -f "$(p /swapfile)"
    meminfo "$kb"
    base_swap
    grep -qxF "fallocate -l ${want}G $(p /swapfile).tmp" "$CALLS"
  done
}

@test "a 1 GiB VPS that reports slightly less than 1 GiB still gets 1 GiB" {
  meminfo 1015000
  base_swap
  grep -qF "fallocate -l 1G " "$CALLS"
}

@test "swap is private, in fstab once, and a second run changes nothing" {
  meminfo 2097152
  base_swap
  base_swap
  [ "$(grep -c '^/swapfile none swap sw 0 0$' "$(p /etc/fstab)")" = 1 ]
  [ "$(grep -c '^fallocate' "$CALLS")" = 1 ]
  [ "$(grep -c '^mkswap' "$CALLS")" = 1 ]
  [ -f "$(p /swapfile)" ]
  [ ! -e "$(p /swapfile).tmp" ]
  [ "$(stat -c %a "$(p /swapfile)")" = 600 ]
}

@test "sysctl baseline is installed and applied" {
  base_sysctl
  f="$(p /etc/sysctl.d/99-vps-apps.conf)"
  grep -qx 'net.ipv4.tcp_syncookies=1' "$f"
  grep -qx 'net.ipv4.conf.all.rp_filter=1' "$f"
  grep -qx 'net.ipv4.conf.all.accept_redirects=0' "$f"
  grep -qx 'net.ipv6.conf.all.accept_redirects=0' "$f"
  grep -qx 'kernel.kptr_restrict=2' "$f"
  grep -qxF "sysctl --system" "$CALLS"
}

@test "docker: repo, packages and daemon.json" {
  base_docker
  [ -s "$(p /etc/apt/keyrings/docker.asc)" ]
  grep -qx 'URIs: https://download.docker.com/linux/ubuntu' "$(p /etc/apt/sources.list.d/docker.sources)"
  grep -qxF "apt-get -o DPkg::Lock::Timeout=600 -y install docker-ce docker-ce-cli containerd.io docker-compose-plugin docker-buildx-plugin" "$CALLS"
  d="$(p /etc/docker/daemon.json)"
  [ "$(jq -r '."log-driver"' "$d")" = json-file ]
  [ "$(jq -r '."log-opts"."max-size"' "$d")" = 10m ]
  [ "$(jq -r '."log-opts"."max-file"' "$d")" = 3 ]
  [ "$(jq -r '."live-restore"' "$d")" = true ]
  [ "$(jq -r '."firewall-backend"' "$d")" = iptables ]
  grep -qx 'enable --now docker' "$BATS_TEST_TMPDIR/systemctl.log"
}

@test "docker: a second run leaves the config and the apt source identical" {
  base_docker
  cp "$(p /etc/docker/daemon.json)" "$BATS_TEST_TMPDIR/d1"
  cp "$(p /etc/apt/sources.list.d/docker.sources)" "$BATS_TEST_TMPDIR/s1"
  base_docker
  cmp "$(p /etc/docker/daemon.json)" "$BATS_TEST_TMPDIR/d1"
  cmp "$(p /etc/apt/sources.list.d/docker.sources)" "$BATS_TEST_TMPDIR/s1"
  [ "$(grep -c '^Types:' "$(p /etc/apt/sources.list.d/docker.sources)")" = 1 ]
}

@test "the prune timer is weekly" {
  base_docker
  d="$(p /etc/systemd/system)"
  grep -qx 'OnCalendar=weekly' "$d/vps-apps-docker-prune.timer"
  grep -qE '^ExecStart=.*docker image prune -f$' "$d/vps-apps-docker-prune.service"
  grep -qE '^ExecStart=.*docker builder prune -f --filter until=168h$' "$d/vps-apps-docker-prune.service"
  grep -qx 'enable --now vps-apps-docker-prune.timer' "$BATS_TEST_TMPDIR/systemctl.log"
}
