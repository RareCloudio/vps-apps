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

@test "an app that asks for it has the automatic upgrades started later after ready, by a transient timer; a failure or no timer starts them now" {
  systemd-run() {
    printf '%s\n' "$*" >>"$BATS_TEST_TMPDIR/systemd-run.log"
    printf '%s\n' "${@: -1}" >"$BATS_TEST_TMPDIR/systemd-run.cmd"
  }
  apt_pause_auto_upgrades
  : >"$BATS_TEST_TMPDIR/systemctl.log"
  VA_APT_RESUME_DELAY=3600 apt_resume_auto_upgrades upgrade
  refute_grep -q '^start' "$BATS_TEST_TMPDIR/systemctl.log"
  [ "$(cat "$BATS_TEST_TMPDIR/systemd-run.log")" = "--unit=vps-apps-apt-resume --on-active=3600s -p Restart=on-failure -p RestartSec=300 -p StartLimitIntervalSec=2h -p StartLimitBurst=12 --description=vps-apps: the automatic upgrades started again after the app's first use /bin/sh -c $(cat "$BATS_TEST_TMPDIR/systemd-run.cmd")" ]
  grep -q 'apt: automatic upgrades resume in 3600 seconds (vps-apps-apt-resume.timer)' "$(p /var/log/vps-apps-install.log)"
  refute_grep -q '^disable\|^mask' "$BATS_TEST_TMPDIR/systemctl.log"
  # The marker says so and stays until the timer's service started them: a service that failed
  # (it starts again five minutes later), or a timer gone, never leaves them paused.
  [ "$(cat "$(p "$PAUSED")")" = delayed ]
  # While the timer is there, the install's way out and the after-finish step leave them to it.
  printf 'active\n' >"$BATS_TEST_TMPDIR/systemctl_is-active"
  : >"$BATS_TEST_TMPDIR/systemctl.log"
  apt_resume_auto_upgrades
  VA_APT_RESUME_DELAY=3600 apt_resume_auto_upgrades upgrade
  refute_grep -q '^start' "$BATS_TEST_TMPDIR/systemctl.log"
  grep -qxF 'is-active vps-apps-apt-resume.timer' "$BATS_TEST_TMPDIR/systemctl.log"
  [ "$(wc -l <"$BATS_TEST_TMPDIR/systemd-run.log")" = 1 ]
  [ "$(cat "$(p "$PAUSED")")" = delayed ]
  # The timer's service: every unit started, then the marker goes.
  sh -c "$(cat "$BATS_TEST_TMPDIR/systemd-run.cmd")"
  [ "$(grep '^start' "$BATS_TEST_TMPDIR/systemctl.log")" = "start --no-block apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service apt-daily-upgrade.service" ]
  [ ! -e "$(p "$PAUSED")" ]
  # A start that failed keeps the marker (systemd starts the service again).
  printf 'delayed\n' >"$(p "$PAUSED")"
  mkdir -p "$BATS_TEST_TMPDIR/failing"
  printf '#!/bin/sh\nexit 1\n' >"$BATS_TEST_TMPDIR/failing/systemctl"
  chmod +x "$BATS_TEST_TMPDIR/failing/systemctl"
  run env PATH="$BATS_TEST_TMPDIR/failing:$PATH" sh -c "$(cat "$BATS_TEST_TMPDIR/systemd-run.cmd")"
  [ "$status" -ne 0 ]
  [ -e "$(p "$PAUSED")" ]
  # Said in the service's journal; systemd stops starting it again after twelve tries in two hours
  # (StartLimitBurst above: review round 8), and the units stay enabled for the next boot.
  [ "$output" = "vps-apps: the automatic upgrades could not all be started again; systemd tries again in five minutes, twelve times at most, then the next boot does" ]
  # The timer gone (a reboot, or stopped), the marker still there: the next resume starts them now.
  printf 'inactive\n' >"$BATS_TEST_TMPDIR/systemctl_is-active"
  : >"$BATS_TEST_TMPDIR/systemctl.log"
  apt_resume_auto_upgrades
  grep -qxF 'start --no-block apt-daily.timer' "$BATS_TEST_TMPDIR/systemctl.log"
  [ ! -e "$(p "$PAUSED")" ]
  rm -f "$BATS_TEST_TMPDIR/systemctl_is-active"
  # After a failed install (no upgrade run), nothing waits.
  apt_pause_auto_upgrades
  : >"$BATS_TEST_TMPDIR/systemctl.log"
  : >"$BATS_TEST_TMPDIR/systemd-run.log"
  VA_APT_RESUME_DELAY=3600 apt_resume_auto_upgrades
  grep -qxF 'start --no-block apt-daily.timer' "$BATS_TEST_TMPDIR/systemctl.log"
  [ ! -s "$BATS_TEST_TMPDIR/systemd-run.log" ]
  # A timer that cannot be made: they start now.
  systemd-run() { return 1; }
  apt_pause_auto_upgrades
  : >"$BATS_TEST_TMPDIR/systemctl.log"
  VA_APT_RESUME_DELAY=3600 apt_resume_auto_upgrades upgrade
  [ "$(grep -c '^start --no-block ' "$BATS_TEST_TMPDIR/systemctl.log")" = 4 ]
  [ ! -e "$(p "$PAUSED")" ]
  grep -q 'apt: could not start the automatic upgrades later (systemd-run), so they start now' "$(p /var/log/vps-apps-install.log)"
}

@test "a reboot before the delayed resume keeps its upgrade run: a boot timer, enabled and not started, runs it ten minutes after the next boot" {
  local timer service cmd
  systemd-run() { printf '%s\n' "${@: -1}" >"$BATS_TEST_TMPDIR/systemd-run.cmd"; }
  timer="$(p /etc/systemd/system/vps-apps-apt-resume-boot.timer)"
  service="$(p /etc/systemd/system/vps-apps-apt-resume-boot.service)"
  apt_pause_auto_upgrades
  : >"$BATS_TEST_TMPDIR/systemctl.log"
  VA_APT_RESUME_DELAY=3600 apt_resume_auto_upgrades upgrade
  cmd="$(cat "$BATS_TEST_TMPDIR/systemd-run.cmd")"
  # The transient timer covers this boot; the boot timer only the next one: enabled for timers.target,
  # never started now (its OnBootSec is long past, so a start would run it at once).
  grep -qxF 'OnBootSec=10min' "$timer"
  grep -qxF 'WantedBy=timers.target' "$timer"
  grep -qxF "ConditionPathExists=$(p "$PAUSED")" "$service"
  grep -qxF 'Restart=on-failure' "$service"
  grep -qxF 'RestartSec=300' "$service"
  # Bounded as the transient one: twelve tries, then it stops until the boot after (review round 8).
  grep -qxF 'StartLimitIntervalSec=2h' "$service"
  grep -qxF 'StartLimitBurst=12' "$service"
  [ "$(grep -n 'StartLimitBurst=12' "$service" | cut -d: -f1)" -lt "$(grep -n '^\[Service\]' "$service" | cut -d: -f1)" ]
  # The same command as the transient timer's, which systemd reads as one argument.
  grep -qxF "ExecStart=/bin/sh -c \"$cmd\"" "$service"
  [[ "$cmd" != *[\"%\\\$]* ]]
  grep -qxF 'daemon-reload' "$BATS_TEST_TMPDIR/systemctl.log"
  grep -qxF 'enable vps-apps-apt-resume-boot.timer' "$BATS_TEST_TMPDIR/systemctl.log"
  refute_grep -q 'start.*vps-apps-apt-resume-boot\|--now' "$BATS_TEST_TMPDIR/systemctl.log"
  # Either service, once every unit started: the marker goes, then the boot timer and its files.
  : >"$BATS_TEST_TMPDIR/systemctl.log"
  sh -c "$cmd"
  [ ! -e "$(p "$PAUSED")" ]
  [ "$(cat "$BATS_TEST_TMPDIR/systemctl.log")" = "$(printf '%s\n' \
    'start --no-block apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service apt-daily-upgrade.service' \
    'disable --quiet vps-apps-apt-resume-boot.timer' daemon-reload)" ]
  [ ! -e "$timer" ]
  [ ! -e "$service" ]
  # A start that failed keeps the marker and the boot timer (systemd starts the service again).
  apt_pause_auto_upgrades
  VA_APT_RESUME_DELAY=3600 apt_resume_auto_upgrades upgrade
  mkdir -p "$BATS_TEST_TMPDIR/failing"
  printf '#!/bin/sh\nexit 1\n' >"$BATS_TEST_TMPDIR/failing/systemctl"
  chmod +x "$BATS_TEST_TMPDIR/failing/systemctl"
  run env PATH="$BATS_TEST_TMPDIR/failing:$PATH" sh -c "$cmd"
  [ "$status" -ne 0 ]
  [ -e "$(p "$PAUSED")" ]
  [ -f "$timer" ]
  # Started now (no transient timer could be made): no boot timer is left behind.
  systemd-run() { return 1; }
  apt_pause_auto_upgrades
  VA_APT_RESUME_DELAY=3600 apt_resume_auto_upgrades upgrade
  [ ! -e "$(p "$PAUSED")" ]
  [ ! -e "$timer" ]
  [ ! -e "$service" ]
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
