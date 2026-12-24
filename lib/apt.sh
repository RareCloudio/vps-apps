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
# for the next resume and this fails.
apt_resume_auto_upgrades() {
  local marker unit kick=no failed=0
  marker="$(p "$VA_APT_PAUSED")"
  [ -e "$marker" ] || return 0
  for unit in apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service; do
    case "$(systemctl is-enabled "$unit" 2>/dev/null || true)" in
      disabled | masked | masked-runtime | not-found) continue ;;
    esac
    [ "$unit" != apt-daily-upgrade.timer ] || kick=yes
    if ! systemctl start --no-block "$unit"; then
      log "apt: could not start $unit again"
      failed=1
    fi
  done
  if [ "${1:-}" = upgrade ] && [ "$kick" = yes ] && ! systemctl start --no-block apt-daily-upgrade.service; then
    log "apt: could not start an upgrade run (apt-daily-upgrade.service)"
    failed=1
  fi
  [ "$failed" -eq 0 ] || return 1
  rm -f "$marker"
  log "apt: automatic upgrades resumed"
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

# apt_upgrade_pending: the updates the image lacks, installed now in one apt run, so the customer's
# first hour is not spent behind them. Left to the automatic upgrades, a server made from an image
# months old spent 13 to more than 67 minutes in its first unattended-upgrade run on one vCPU (it
# upgrades in small steps), with apt locked and the vCPU busy all that time. One apt-get run does
# the same work at once. --with-new-pkgs takes the packages an upgrade needs that are new, such as a
# newer kernel. Phased updates stay phased (apt's default), a config file the server changed is kept
# (--force-confold; --force-confdef takes the package's choice where it has one), and nothing reboots:
# Ubuntu's own notice says when a reboot is needed. Through apt_safe, so a run killed in the middle is
# repaired and completed by the next. Never fatal to the install: a mirror down or a package that
# fails is a warning in the log, and the automatic upgrades bring the security updates later.
# Returns 1 after that warning, 0 otherwise.
apt_upgrade_pending() {
  local sim n start
  if ! sim="$(apt-get -s --with-new-pkgs upgrade 2>&1)"; then
    log "apt: WARNING: cannot list the pending updates; they are left to the automatic upgrades"
    return 1
  fi
  n="$(grep -c '^Inst ' <<<"$sim" || true)"
  if [ "$n" -eq 0 ]; then
    log "apt: no pending updates"
    return 0
  fi
  log "apt: installing $n pending updates in one run"
  start=$SECONDS
  if ! apt_safe --with-new-pkgs -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade; then
    log "apt: WARNING: the pending updates did not install; the install goes on and the automatic upgrades bring them later"
    return 1
  fi
  log "apt: $n pending updates installed in $((SECONDS - start)) seconds"
}
