#!/usr/bin/env bash
# Base step 2: packages, automatic security updates and time sync. Sourced, never executed.

base_packages() {
  apt_safe update
  # The updates the image lacks, before any package of ours, so everything installs on an
  # up-to-date system. A failure is a warning and the install goes on (lib/apt.sh).
  apt_upgrade_pending || true
  apt_safe install unattended-upgrades fail2ban nftables bind9-dnsutils jq curl ca-certificates

  local f
  f="$(p /etc/apt/apt.conf.d/20auto-upgrades)"
  mkdir -p "$(dirname "$f")"
  cat >"$f" <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
CONF

  timedatectl set-ntp true
}
