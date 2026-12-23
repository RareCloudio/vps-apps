#!/usr/bin/env bash
# Node.js from NodeSource's signed apt repository, on one major version: the apps that install Node.js
# on the server itself (apps/nodejs, and apps/laravel for its asset build) write the same source,
# key and pin through these helpers. Sourced by such an app's app.sh after lib/common.sh.
#
# The source /etc/apt/sources.list.d/nodesource.sources on node_<major>.x, signed by the key shipped
# here (lib/nodesource.asc, its fingerprint in VA_NODESOURCE_SIGNER_FPR, checked by the tests) in
# /etc/apt/keyrings, and a pin in /etc/apt/preferences.d/nodesource that installs only versions of
# that major (never Ubuntu's own nodejs) and nothing else from NodeSource's repository. Unattended
# upgrades do not cover NodeSource's origin, so Node.js updates come with rc update.

# NodeSource's signing key (nodesource.asc): tests/app_nodejs.bats checks the file against it.
# shellcheck disable=SC2034 # read by the tests
VA_NODESOURCE_SIGNER_FPR=6F71F525282841EEDAF851B42F59B5F99B1BE0B4
VA_NODESOURCE_KEY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/nodesource.asc"

# nodesource_write_apt <major>: NodeSource's key, its source on <major> and the pin to that major.
# Writing the same content again changes nothing.
nodesource_write_apt() {
  local major="$1" keyrings sources prefs arch
  keyrings="$(p /etc/apt/keyrings)"
  sources="$(p /etc/apt/sources.list.d)"
  prefs="$(p /etc/apt/preferences.d)"
  mkdir -p "$keyrings" "$sources" "$prefs" || return 1
  arch="$(dpkg --print-architecture)" || return 1
  write_atomic "$keyrings/nodesource.asc" 0644 <"$VA_NODESOURCE_KEY" || return 1
  printf 'Types: deb\nURIs: https://deb.nodesource.com/node_%s.x\nSuites: nodistro\nComponents: main\nArchitectures: %s\nSigned-By: /etc/apt/keyrings/nodesource.asc\n' \
    "$major" "$arch" | write_atomic "$sources/nodesource.sources" 0644 || return 1
  # For nodejs the first of its own records that matches a version gives the priority: the major's
  # versions 600, every other nodejs (another major, Ubuntu's own) -1, never installed. A record
  # for one package wins over the one for every package, which keeps anything else in NodeSource's
  # repository from ever being installed (tests/app_nodejs.bats asks apt itself).
  printf 'Package: nodejs\nPin: version %s.*\nPin-Priority: 600\n\nPackage: nodejs\nPin: version *\nPin-Priority: -1\n\nPackage: *\nPin: origin deb.nodesource.com\nPin-Priority: -1\n' \
    "$major" | write_atomic "$prefs/nodesource" 0644
}

# nodesource_check_major <app> <major>: node is installed, of that major; else says so, as <app>.
nodesource_check_major() {
  local version=""
  version="$(node --version 2>/dev/null)" || version=""
  if ! [[ "$version" =~ ^v$2\.[0-9]+\.[0-9]+$ ]]; then
    echo "$1: node is '${version:-missing}', not a version of the major $2" >&2
    return 1
  fi
}
