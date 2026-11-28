#!/usr/bin/env bash
# needrestart: the vps-apps units it must leave alone. Sourced, never executed.
#
# On Ubuntu 24.04, needrestart runs at the end of every apt run (DPkg::Post-Invoke) and restarts,
# without asking, each service that still uses a replaced library. When another process's apt run
# (unattended-upgrades, or a provider's first-boot script) asks for a restart of the oneshot
# vps-apps-install.service, systemctl waits until the new run of the installer has finished, and
# that run waits for the dpkg lock the calling apt run still holds: neither ever finishes.
# base/files/needrestart-vps-apps.conf names the units needrestart must skip. The first-boot recipe
# writes the same bytes before it starts the installer; install.sh and rc update write them again,
# so a resumed install and a server moved to newer code have the current list.

VA_NEEDRESTART_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/base/files/needrestart-vps-apps.conf"

# needrestart_protect: /etc/needrestart/conf.d/vps-apps.conf as in this code, mode 0644, replaced
# atomically on every call. It works before needrestart is installed too: the package keeps a
# directory that is already there. write_atomic's temp file is named .tmp.*, which needrestart's
# conf.d/*.conf never reads.
needrestart_protect() {
  local dir
  dir="$(p /etc/needrestart/conf.d)"
  (umask 022 && mkdir -p "$dir") || return 1
  write_atomic "$dir/vps-apps.conf" 0644 <"$VA_NEEDRESTART_SRC"
}
