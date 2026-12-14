#!/usr/bin/env bash
# Base step 9: the login message. Sourced after lib/common.sh, never executed.

VA_MOTD_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/files/99-vps-apps-motd"

# base_motd [mode]: installs one update-motd.d script, with <mode> (0755 by default; rc update keeps
# 0644 on a message the customer turned off with chmod -x). It reads the install status when a user
# logs in, so it is true at any time. It touches no other file of Ubuntu's login message.
base_motd() {
  local dir
  dir="$(p /etc/update-motd.d)"
  mkdir -p "$dir" || return 1
  write_atomic "$dir/99-vps-apps" "${1:-0755}" <"$VA_MOTD_SRC"
}
