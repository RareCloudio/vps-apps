#!/usr/bin/env bash
# apt wrapper shared by every step that installs packages. Sourced, never executed.

# apt_wait_lock: wait, up to VA_APT_LOCK_WAIT seconds (600) and checking every VA_APT_LOCK_INTERVAL
# seconds (5), while another process (on a fresh VPS, usually the first-boot unattended-upgrades)
# holds one of apt's locks: dpkg's two, the package lists' (an apt-get update holds it alone) and the
# download cache's. dpkg --configure -a has no lock timeout of its own and fails at once, which cost a
# whole bootstrap attempt, and apt-get update waits on no lock at all. Fails when a lock is still held
# at the end. Without fuser there is nothing to wait with, and dpkg reports a held lock itself.
apt_wait_lock() {
  local deadline=$((SECONDS + ${VA_APT_LOCK_WAIT:-600}))
  command -v fuser >/dev/null 2>&1 || return 0
  while fuser "$(p /var/lib/dpkg/lock-frontend)" "$(p /var/lib/dpkg/lock)" \
    "$(p /var/lib/apt/lists/lock)" "$(p /var/cache/apt/archives/lock)" >/dev/null 2>&1; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "apt: another process still holds the dpkg lock after ${VA_APT_LOCK_WAIT:-600} seconds"
      return 1
    fi
    sleep "${VA_APT_LOCK_INTERVAL:-5}"
  done
}

# The first-boot automatic upgrades. A server made from an image months old starts with hundreds of
# packages behind, and on its first boot apt-daily-upgrade.timer fires at once (Persistent=true, its
# last run is the image's). unattended-upgrades then holds the dpkg lock for twenty minutes or more
# on one vCPU, and the install waits behind it, so the app is ready in half an hour instead of
# minutes. The install pauses them while it runs and resumes them when it ends, ready or not: a
# server is never left with its automatic updates off.
#
# The marker /var/lib/vps-apps/apt-paused says they are paused. It is written before anything is
# stopped and removed only once everything is started again, so whatever ends the install, the next
# resume finds it: install.sh's own (when the app is ready, and on its way out, a failure or a
# SIGTERM included), else the after-finish step's (lib/after-finish.sh), for an install killed past
# its timeout. The units are stopped, never disabled or masked, so a reboot brings them back too.
VA_APT_PAUSED=/var/lib/vps-apps/apt-paused
# The transient timer (and its service) that starts them later after ready (apt_resume_auto_upgrades).
VA_APT_RESUME_UNIT=vps-apps-apt-resume
# Its stand-in after a reboot: a timer, enabled for the next boot and never started, whose service
# runs the same command ten minutes after that boot (apt_resume_boot_units).
VA_APT_RESUME_BOOT_UNIT=vps-apps-apt-resume-boot
# What either one's service says in its journal when a start failed.
VA_APT_RESUME_FAILED="vps-apps: the automatic upgrades could not all be started again; systemd tries again in five minutes, twelve times at most, then the next boot does"

# apt_pause_auto_upgrades: the marker, then the two timers stopped (nothing new starts), then the
# three services asked to stop without waiting for them: apt-daily (the package lists),
# apt-daily-upgrade (the upgrade run) and unattended-upgrades (its shutdown helper, which on its stop
# sends SIGTERM to a running unattended-upgrade and waits for it). unattended-upgrade stops between
# two packages, never in the middle of a dpkg run, and nothing here kills anything. A stop could take
# as long as the package being installed, so the wait is the lock wait above, bounded. Never fails:
# a lock still held is waited for again by the first apt run, and without the marker nothing is
# paused, since nothing could then resume it.
apt_pause_auto_upgrades() {
  local marker
  marker="$(p "$VA_APT_PAUSED")"
  if ! { mkdir -p "$(dirname "$marker")" && : >"$marker"; }; then
    log "apt: cannot write $marker, the automatic upgrades are not paused"
    return 0
  fi
  log "apt: automatic upgrades paused until the install ends"
  systemctl stop apt-daily.timer apt-daily-upgrade.timer || log "apt: the apt-daily timers did not stop"
  systemctl stop --no-block apt-daily.service apt-daily-upgrade.service unattended-upgrades.service ||
    log "apt: the automatic upgrade services were not asked to stop"
  apt_wait_lock || true
}

# apt_resume_auto_upgrades [upgrade]: when they are paused (the marker), the two timers and
# unattended-upgrades started again, each unless its owner disabled or masked it (for good or for
# this boot), or systemd does not know it (not-found): such a unit cannot be started, and a start
# that cannot succeed would keep the marker for ever. Any other answer, an empty one included, counts
# as enabled: a pause is never left in place on a guess. With "upgrade" (the app is ready), also one upgrade run, in the background, so the security updates the image lacks
# land at once. After a failure the bootstrap tries again a minute later and pauses them again, so
# no upgrade run is started for it. Every start is queued without waiting (--no-block): the install
# never waits on a unit. The marker goes only once every start was queued; when one failed, it stays
# for the next resume and this fails. An app may have them started later after ready
# (VA_APT_RESUME_DELAY, below): the marker then says "delayed" and stays until the transient timer's
# service started them, so while that timer is there every other resume (install.sh's on_exit, the
# after-finish step) leaves them to it, and once it is gone (a stop) the next resume starts them at
# once. A transient timer does not outlive a reboot: the boot timer (apt_resume_boot_units) then runs
# the same command ten minutes after the boot, so the upgrade run is not lost to the next daily slot.
# They are never left paused: the units stay enabled for a boot.
apt_resume_auto_upgrades() {
  local marker unit kick=no failed=0 delay="${VA_APT_RESUME_DELAY:-0}" cmd
  local -a units=()
  marker="$(p "$VA_APT_PAUSED")"
  [ -e "$marker" ] || return 0
  if [ "$(cat "$marker" 2>/dev/null)" = delayed ] &&
    [ "$(systemctl is-active "$VA_APT_RESUME_UNIT.timer" 2>/dev/null)" = active ]; then
    return 0
  fi
  for unit in apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service; do
    case "$(systemctl is-enabled "$unit" 2>/dev/null || true)" in
      disabled | masked | masked-runtime | not-found) continue ;;
    esac
    [ "$unit" != apt-daily-upgrade.timer ] || kick=yes
    units+=("$unit")
  done
  [ "${1:-}" != upgrade ] || [ "$kick" != yes ] || units+=(apt-daily-upgrade.service)
  # An app whose first minutes after ready are its customer's busiest (VA_APT_RESUME_DELAY, seconds,
  # set by its app.sh) has them all started that much later, by a transient timer of systemd's. Its
  # service removes the marker only once every start was queued, and starts again five minutes after
  # a failure, twelve times at most in two hours (StartLimitBurst: a start that keeps failing, a
  # masked unit, is not retried for ever; the units stay enabled, so the next boot starts them), then
  # takes the boot timer away (apt_resume_boot_units), which covers a reboot before then; that
  # clean-up never fails the service, which would only start them all again. A timer that cannot be
  # made falls back to starting them now.
  if [ "${1:-}" = upgrade ] && [[ "$delay" =~ ^[1-9][0-9]*$ ]] && [ "${#units[@]}" -gt 0 ] &&
    printf 'delayed\n' >"$marker"; then
    printf -v cmd '%q ' "${units[@]}"
    cmd="systemctl start --no-block ${cmd}&& rm -f -- $(printf '%q' "$marker") || { echo '$VA_APT_RESUME_FAILED' >&2; exit 1; };"
    cmd+=" systemctl disable --quiet $VA_APT_RESUME_BOOT_UNIT.timer;"
    cmd+=" rm -f -- $(printf '%q ' "$(apt_resume_boot_file timer)" "$(apt_resume_boot_file service)"); systemctl daemon-reload; exit 0"
    if systemd-run --unit="$VA_APT_RESUME_UNIT" --on-active="${delay}s" -p Restart=on-failure -p RestartSec=300 \
      -p StartLimitIntervalSec=2h -p StartLimitBurst=12 \
      --description="vps-apps: the automatic upgrades started again after the app's first use" \
      /bin/sh -c "$cmd" >/dev/null 2>&1; then
      log "apt: automatic upgrades resume in $delay seconds ($VA_APT_RESUME_UNIT.timer)"
      apt_resume_boot_units "$cmd" "$marker" ||
        log "apt: could not write $VA_APT_RESUME_BOOT_UNIT.timer; a reboot within $delay seconds leaves the upgrade run to the next daily one"
      return 0
    fi
    log "apt: could not start the automatic upgrades later (systemd-run), so they start now"
  fi
  for unit in "${units[@]}"; do
    if ! systemctl start --no-block "$unit"; then
      if [ "$unit" = apt-daily-upgrade.service ]; then
        log "apt: could not start an upgrade run (apt-daily-upgrade.service)"
      else
        log "apt: could not start $unit again"
      fi
      failed=1
    fi
  done
  [ "$failed" -eq 0 ] || return 1
  rm -f "$marker"
  if [ -e "$(apt_resume_boot_file timer)" ] || [ -e "$(apt_resume_boot_file service)" ]; then
    systemctl disable --quiet "$VA_APT_RESUME_BOOT_UNIT.timer" || true
    rm -f -- "$(apt_resume_boot_file timer)" "$(apt_resume_boot_file service)"
    systemctl daemon-reload || true
  fi
  log "apt: automatic upgrades resumed"
}

# apt_resume_boot_file <timer|service>: the boot timer's unit file, or its service's.
apt_resume_boot_file() {
  p "/etc/systemd/system/$VA_APT_RESUME_BOOT_UNIT.$1"
}

# apt_resume_boot_units <command> <marker>: the boot timer of a delayed resume. It is enabled for the
# next boot and never started: a timer started now whose OnBootSec is past would run at once. Ten
# minutes after that boot (the agent of an app such as Hermes has started by then), its service runs
# the delayed resume's command while the marker is there (ConditionPathExists), and like the transient
# one starts again five minutes after a failure, twelve times at most. The command holds only unit
# names, paths and a message in single quotes, none with a double quote, a percent sign, a backslash
# or a dollar, so systemd reads it as one argument.
apt_resume_boot_units() {
  local cmd="$1" marker="$2"
  [[ "$cmd" != *[\"%\\\$]* ]] || return 1
  mkdir -p "$(dirname "$(apt_resume_boot_file timer)")" || return 1
  printf '%s\n' '[Unit]' "Description=vps-apps: the automatic upgrades started again after a reboot before the app's first hour ended" \
    "ConditionPathExists=$marker" 'StartLimitIntervalSec=2h' 'StartLimitBurst=12' '' '[Service]' "ExecStart=/bin/sh -c \"$cmd\"" 'Restart=on-failure' 'RestartSec=300' |
    write_atomic "$(apt_resume_boot_file service)" 0644 || return 1
  printf '%s\n' '[Unit]' "Description=vps-apps: the automatic upgrades started again after a reboot before the app's first hour ended" \
    '' '[Timer]' 'OnBootSec=10min' '' '[Install]' 'WantedBy=timers.target' |
    write_atomic "$(apt_resume_boot_file timer)" 0644 || return 1
  systemctl daemon-reload && systemctl enable "$VA_APT_RESUME_BOOT_UNIT.timer"
}

# apt_safe <apt-get args...>
# Waits for the dpkg lock and repairs an interrupted dpkg first (a retry after a killed install
# otherwise fails on a half-configured package), then runs apt-get non-interactively and waits up
# to ten minutes for the dpkg lock (unattended-upgrades often holds it on a fresh VPS).
# NEEDRESTART_SUSPEND makes needrestart's apt hook (/usr/lib/needrestart/apt-pinvoke) skip its run,
# so our own apt runs restart no service in the middle of the install. The hook leaves its marker
# in place, and the next apt run without the variable that installs or upgrades a package (for
# example unattended-upgrades on a day it installs an update) makes those restarts. Until then, a
# service that uses a library one of our runs upgraded keeps the old copy.
apt_safe() {
  apt_wait_lock || return 1
  DEBIAN_FRONTEND=noninteractive dpkg --configure -a
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 apt-get -o DPkg::Lock::Timeout=600 -y "$@"
}
