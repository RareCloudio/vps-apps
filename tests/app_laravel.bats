#!/usr/bin/env bats
load test_helper

# The laravel app: PHP 8.5 from packages.sury.org's signed repository, pinned to that line's packages,
# PHP-FPM behind Ubuntu's nginx on port 8000, Composer at a pinned version and checksum, Node.js from
# NodeSource for the asset build, and a fresh Laravel app in /home/laravel/app made by the
# unprivileged user laravel, with its queue worker and scheduler as hardened system units and a polkit
# rule that lets laravel restart the worker. No container: the proxy reaches nginx on the web network's
# gateway, and the firewall lets only that network in on port 8000 (lib/host-app.sh).

setup() {
  ROOT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  APP_DIR="$ROOT_DIR/apps/laravel"
  # shellcheck source=../lib/common.sh
  . "$ROOT_DIR/lib/common.sh"
  # shellcheck source=../lib/steps.sh
  . "$ROOT_DIR/lib/steps.sh"
  # shellcheck source=../lib/apt.sh
  . "$ROOT_DIR/lib/apt.sh"
  # shellcheck source=../lib/images.sh
  . "$ROOT_DIR/lib/images.sh"
  # shellcheck source=../lib/compose.sh
  . "$ROOT_DIR/lib/compose.sh"
  # shellcheck source=../base/50-firewall.sh
  . "$ROOT_DIR/base/50-firewall.sh"
  # shellcheck source=../base/60-proxy.sh
  . "$ROOT_DIR/base/60-proxy.sh"
  # shellcheck source=../apps/laravel/app.sh
  . "$APP_DIR/app.sh"
  VA_HOST=lv.example.com
  VA_IP=203.0.113.7
  export VA_HOST VA_IP
  DATA="$(p /opt/vps-apps-data/laravel)"
  HOME_DIR="$(p /home/laravel)"
  ETC="$(p /etc/vps-apps)"
  CALLS="$STUB_TMP/calls.log"
  QUEUE="$(p /etc/systemd/system/laravel-queue.service)"
  SCHED="$(p /etc/systemd/system/laravel-schedule.service)"
  RULE="$(p /etc/polkit-1/rules.d/50-vps-apps-laravel.rules)"
  SITE="$(p /etc/nginx/conf.d/vps-apps-laravel.conf)"
  POOL="$(p /etc/php/8.5/fpm/pool.d/laravel.conf)"
  INI="$(p /etc/php/8.5/fpm/conf.d/90-vps-apps.ini)"
  PINNED_SHA="$VA_LARAVEL_COMPOSER_SHA256"
  TEST_UID="$(/usr/bin/id -u)"
  umask 022
  mkdir -p "$ETC" "$(p /var/lib/vps-apps)" "$(p /root/.ssh)" "$(p /var/log/journal)"
  : >"$ETC/open-ports"
  printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$(p /etc/os-release)"
  # What Ubuntu's packages leave: the www pool and nginx's default site.
  mkdir -p "$(p /etc/php/8.5/fpm/pool.d)" "$(p /etc/nginx/sites-enabled)"
  printf '[www]\nuser = www-data\n' >"$(p /etc/php/8.5/fpm/pool.d/www.conf)"
  ln -s /etc/nginx/sites-available/default "$(p /etc/nginx/sites-enabled/default)"
  BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$BIN"
  stubs
  PATH="$BIN:$PATH"
  # The composer.phar the tests download: a stand-in that says the pinned version, its checksum the
  # one the app checks against (the real one is pinned in app.sh, see the first tests).
  composer_fixture "$VA_LARAVEL_COMPOSER_VERSION"
  VA_LARAVEL_COMPOSER_SHA256="$(sha256sum "$STUB_TMP/composer.phar" | cut -d' ' -f1)"
  docker() {
    printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
    if [ "$1 $2 $3" = "network inspect web" ]; then
      jq -n '{Id: "0123456789abcdef", Options: {}, IPAM: {Config: [{Subnet: "172.18.0.0/16", Gateway: "172.18.0.1"}]}}'
    fi
  }
  # curl: a download of composer.phar gets the fixture; anything else answers with the page.
  curl() {
    local out="" prev="" a url="${!#}"
    printf '%s\n' "$*" >>"$STUB_TMP/curl.log"
    for a in "$@"; do
      [ "$prev" != -o ] || out="$a"
      prev="$a"
    done
    if [[ "$url" == "$VA_LARAVEL_COMPOSER_URL/"* ]]; then
      [ ! -e "$STUB_TMP/download_fail" ] || return 22
      cp "$STUB_TMP/composer.phar" "$out"
      return
    fi
    [ ! -e "$STUB_TMP/curl_fail" ] || return 7
    [ -z "$out" ] || return 0
    if [ -f "$STUB_TMP/page" ]; then cat "$STUB_TMP/page"; else printf '<title>Laravel</title>\nApplication up\n'; fi
  }
}

# composer_fixture <version>: a composer.phar that says "Composer version <version>" to --version.
composer_fixture() {
  printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = --version ] && echo "Composer version %s 2026-12-09 10:00:00"; done\nexit 0\n' \
    "$1" >"$STUB_TMP/composer.phar"
  chmod 0755 "$STUB_TMP/composer.phar"
}

# The skeleton's bootstrap/app.php, as laravel/laravel 13 ships it.
SKELETON_APP='<?php

use Illuminate\Foundation\Application;
use Illuminate\Foundation\Configuration\Exceptions;
use Illuminate\Foundation\Configuration\Middleware;
use Illuminate\Http\Request;

return Application::configure(basePath: dirname(__DIR__))
    ->withRouting(
        web: __DIR__."/../routes/web.php",
        commands: __DIR__."/../routes/console.php",
        health: "/up",
    )
    ->withMiddleware(function (Middleware $middleware): void {
        //
    })
    ->withExceptions(function (Exceptions $exceptions): void {
        //
    })->create();'

# stubs: the system commands the app runs, as stand-ins in $BIN that log to calls.log.
#   getent passwd|shadow laravel  from $STUB_TMP/passwd_laravel and shadow_laravel
#   useradd                       makes the user (the test's own uid): those files, and its home
#   id -nG laravel                $STUB_TMP/groups_laravel, else "laravel"
#   sudo -n -l -U laravel         not allowed, unless $STUB_TMP/sudo_allowed exists
#   runuser                       logs its argv, puts $BIN first on the PATH it is given, then runs
#                                 the command as the test's own user; as www-data it fails when
#                                 $STUB_TMP/www_denied exists
#   setsid                        logs its argv, then runs the command after -w
#   setfacl                       logs its argv and the directory it runs in
#   composer                      create-project makes the skeleton in its last argument (exits with
#                                 $STUB_TMP/composer_rc); --version says the pinned version
#   npm                           logs; run build makes public/build/manifest.json (exits with
#                                 $STUB_TMP/npm_rc)
#   php, php8.5                   PHP_VERSION from $STUB_TMP/php_version (8.5.14); artisan logs, exits
#                                 with $STUB_TMP/artisan_rc (optimize alone fails while
#                                 $STUB_TMP/artisan_fail_on exists); composer.phar runs the fixture
#   node                          --version from $STUB_TMP/node_version (v26.15.1)
#   tail -F                       prints what it was given and the file, once; while
#                                 $STUB_TMP/tail_follow exists it then keeps running (its pid in
#                                 $STUB_TMP/tail_pid)
#   journalctl, systemd-tmpfiles  log their argv
stubs() {
  local root="$VPS_APPS_ROOT"
  printf '%s\n' "$SKELETON_APP" >"$STUB_TMP/skeleton_default"
  cat >"$BIN/getent" <<SH
#!/usr/bin/env bash
printf 'getent %s\n' "\$*" >>"$STUB_TMP/calls.log"
f="$STUB_TMP/\${1}_\${2}"
[ -f "\$f" ] && cat "\$f"
SH
  cat >"$BIN/useradd" <<SH
#!/usr/bin/env bash
printf 'useradd %s\n' "\$*" >>"$STUB_TMP/calls.log"
[ ! -e "$STUB_TMP/useradd_fail" ] || exit 1
printf 'laravel:x:$TEST_UID:$TEST_UID:Laravel apps:/home/laravel:/bin/bash\n' >"$STUB_TMP/passwd_laravel"
printf 'laravel:!:20000::::::\n' >"$STUB_TMP/shadow_laravel"
mkdir -p "$root/home/laravel" && chmod 0750 "$root/home/laravel"
SH
  cat >"$BIN/setsid" <<SH
#!/usr/bin/env bash
printf 'setsid %s\n' "\$*" >>"$STUB_TMP/calls.log"
[ "\$1" != -w ] || shift
exec "\$@"
SH
  cat >"$BIN/id" <<SH
#!/usr/bin/env bash
if [ "\$*" = "-nG laravel" ]; then cat "$STUB_TMP/groups_laravel" 2>/dev/null || echo laravel; exit 0; fi
exec /usr/bin/id "\$@"
SH
  cat >"$BIN/sudo" <<SH
#!/usr/bin/env bash
printf 'sudo %s\n' "\$*" >>"$STUB_TMP/calls.log"
if [ -e "$STUB_TMP/sudo_allowed" ]; then echo "User laravel may run the following commands on h:"; echo "    (ALL) ALL"; exit 0; fi
echo "User laravel is not allowed to run sudo on h."
SH
  cat >"$BIN/chown" <<SH
#!/usr/bin/env bash
printf 'chown %s\n' "\$*" >>"$STUB_TMP/calls.log"
SH
  cat >"$BIN/journalctl" <<SH
#!/usr/bin/env bash
printf 'journalctl %s\n' "\$*" >>"$STUB_TMP/calls.log"
echo "laravel-queue.service: a journal line"
SH
  cat >"$BIN/systemd-tmpfiles" <<SH
#!/usr/bin/env bash
printf 'systemd-tmpfiles %s\n' "\$*" >>"$STUB_TMP/calls.log"
SH
  cat >"$BIN/setfacl" <<SH
#!/usr/bin/env bash
printf 'setfacl %s (in %s)\n' "\$*" "\$PWD" >>"$STUB_TMP/calls.log"
printf 'setfacl %s\n' "\$*" >>"$STUB_TMP/setfacl.log"
SH
  cat >"$BIN/runuser" <<SH
#!/usr/bin/env bash
printf 'runuser %s\n' "\$*" >>"$STUB_TMP/calls.log"
if [ "\$2" = www-data ] && [ -e "$STUB_TMP/www_denied" ]; then exit 1; fi
while [ "\$#" -gt 0 ] && [ "\$1" != -- ]; do shift; done
shift
a=()
for x in "\$@"; do
  case "\$x" in PATH=*) a+=("PATH=$BIN:\${x#PATH=}") ;; *) a+=("\$x") ;; esac
done
exec "\${a[@]}"
SH
  cat >"$BIN/composer" <<SH
#!/usr/bin/env bash
printf 'composer %s (in %s) HOME=%s\n' "\$*" "\$PWD" "\$HOME" >>"$STUB_TMP/calls.log"
env >"$STUB_TMP/composer_env"
for a in "\$@"; do [ "\$a" = --version ] && { echo "Composer version $VA_LARAVEL_COMPOSER_VERSION 2026-12-09 10:00:00"; exit 0; }; done
[ "\$1" = create-project ] || exit 0
[ ! -f "$STUB_TMP/composer_rc" ] || exit "\$(cat "$STUB_TMP/composer_rc")"
d="\${!#}"
mkdir -p "\$d/bootstrap" "\$d/public" "\$d/storage/app/public" "\$d/storage/logs" "\$d/database" \
  "\$d/vendor/laravel/framework/src/Illuminate/Foundation"
printf 'APP_NAME=Laravel\nAPP_ENV=local\nAPP_KEY=base64:c2VjcmV0\nAPP_DEBUG=true\nAPP_URL=http://localhost:8000\n\nDB_CONNECTION=sqlite\n' >"\$d/.env"
if [ -f "$STUB_TMP/skeleton_app" ]; then cp "$STUB_TMP/skeleton_app" "\$d/bootstrap/app.php"; else cp "$STUB_TMP/skeleton_default" "\$d/bootstrap/app.php"; fi
printf '<?php\n' >"\$d/public/index.php"
printf '#!/usr/bin/env php\n' >"\$d/artisan"
printf '{"private": true}\n' >"\$d/package.json"
: >"\$d/database/database.sqlite"
printf "<?php\nclass Application\n{\n    const VERSION = '13.49.0';\n}\n" >"\$d/vendor/laravel/framework/src/Illuminate/Foundation/Application.php"
SH
  cat >"$BIN/npm" <<SH
#!/usr/bin/env bash
printf 'npm %s (in %s)\n' "\$*" "\$PWD" >>"$STUB_TMP/calls.log"
[ ! -f "$STUB_TMP/npm_rc" ] || exit "\$(cat "$STUB_TMP/npm_rc")"
if [ "\$*" = "run build" ]; then mkdir -p public/build && echo '{}' >public/build/manifest.json; fi
exit 0
SH
  cat >"$BIN/php" <<SH
#!/usr/bin/env bash
printf '%s %s (in %s)\n' "\${0##*/}" "\$*" "\$PWD" >>"$STUB_TMP/calls.log"
case "\$1" in
  -r) cat "$STUB_TMP/php_version" 2>/dev/null || printf 8.5.14 ;;
  artisan)
    [ ! -f "$STUB_TMP/artisan_rc" ] || exit "\$(cat "$STUB_TMP/artisan_rc")"
    [ ! -f "$STUB_TMP/artisan_fail_on" ] || [ "\$2" != optimize ] || exit 1 ;;
  composer.phar) shift; exec ./composer.phar "\$@" ;;
esac
exit 0
SH
  cp "$BIN/php" "$BIN/php8.5"
  # dpkg-query: what dpkg knows of the PCRE2 libraries (STUB_TMP/pcre2_status, else only the 8-bit
  # one installed, as on Ubuntu 24.04 with PHP).
  cat >"$BIN/dpkg-query" <<SH
#!/usr/bin/env bash
printf 'dpkg-query %s\n' "\$*" >>"$STUB_TMP/calls.log"
if [ -f "$STUB_TMP/pcre2_status" ]; then cat "$STUB_TMP/pcre2_status"; exit 0; fi
printf '%s\n' 'installed libpcre2-8-0' 'not-installed libpcre2-16-0' 'not-installed libpcre2-32-0' 'config-files libpcre2-posix3' 'not-installed libpcre2-dev'
SH
  cat >"$BIN/nginx" <<SH
#!/usr/bin/env bash
printf 'nginx %s\n' "\$*" >>"$STUB_TMP/calls.log"
[ -e "$STUB_TMP/nginx_t_fail" ] || exit 0
echo 'nginx: [emerg] "client_max_body_size" directive is duplicate in /etc/nginx/vps-apps-laravel.d/uploads.conf:1' >&2
echo 'nginx: configuration file /etc/nginx/nginx.conf test failed' >&2
exit 1
SH
  cat >"$BIN/node" <<SH
#!/usr/bin/env bash
cat "$STUB_TMP/node_version" 2>/dev/null || echo v26.15.1
SH
  cat >"$BIN/tail" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -F "*)
    printf 'tail %s\n' "\$*" >>"$STUB_TMP/calls.log"; cat "\${!#}"
    [ -e "$STUB_TMP/tail_follow" ] || exit 0
    echo "\$\$" >"$STUB_TMP/tail_pid"; exec sleep 600 ;;
esac
exec /usr/bin/tail "\$@"
SH
  chmod +x "$BIN"/*
}

# root_keys <text>: root's authorized_keys.
root_keys() {
  printf '%s\n' "$1" >"$(p /root/.ssh/authorized_keys)"
}

# installed: the app prepared and started, as the install leaves it before app_expose.
installed() {
  app_prepare
  app_up_setup
}

# tree_sum <dir>: a checksum of every file's path, mode and content under the directory.
tree_sum() {
  (cd "$1" && find . -printf '%p %m\n' | sort && find . -type f -print0 | sort -z | xargs -0 -r sha256sum)
}

# real_tool <name>: the path of the machine's own <name>, past this file's stubs in $BIN and the shared
# ones in tests/stubs.
real_tool() {
  local d
  while IFS= read -r d; do
    [ "$d" = "$BIN" ] || [ "$d" = "$BATS_TEST_DIRNAME/stubs" ] && continue
    [ -x "$d/$1" ] && { echo "$d/$1"; return 0; }
  done < <(tr ':' '\n' <<<"$PATH")
  return 1
}

# line_of <pattern>: the number of the first line of calls.log that holds <pattern>.
line_of() {
  grep -nF -- "$1" "$CALLS" | head -n 1 | cut -d: -f1
}

# --- PHP from packages.sury.org -----------------------------------------------------------------

@test "the PHP line is 8.5, with the extensions Laravel uses, named in one place" {
  [ "$VA_LARAVEL_PHP" = 8.5 ]
  [ "$(grep -c '^VA_LARAVEL_PHP=' "$APP_DIR/app.sh")" = 1 ]
  [ "$(laravel_php_packages 8.5)" = 'php8.5-fpm php8.5-cli php8.5-common php8.5-mbstring php8.5-xml php8.5-curl php8.5-zip php8.5-intl php8.5-bcmath php8.5-gd php8.5-sqlite3 php8.5-mysql php8.5-pgsql php8.5-redis' ]
  refute_grep -qE 'php8\.[0-46-9]' "$APP_DIR/app.sh"
}

@test "app_prepare writes sury's source with its key, signed-by, and a pin to PHP 8.5's packages" {
  app_prepare
  local src keyring pin
  src="$(p /etc/apt/sources.list.d/sury-php.sources)"
  keyring="$(p /etc/apt/keyrings/sury-php.asc)"
  pin="$(p /etc/apt/preferences.d/sury-php)"
  cmp "$keyring" "$APP_DIR/sury.asc"
  [ "$(stat -c %a "$keyring")" = 644 ]
  [ "$(cat "$src")" = "$(printf '%s\n' 'Types: deb' 'URIs: https://packages.sury.org/php/' 'Suites: noble' \
    'Components: main' 'Architectures: amd64' 'Signed-By: /etc/apt/keyrings/sury-php.asc')" ]
  [ "$(cat "$pin")" = "$(printf '%s\n' 'Package: php8.5 php8.5-* php-common libpcre2-*' 'Pin: origin packages.sury.org' \
    'Pin-Priority: 600' '' 'Package: *' 'Pin: origin packages.sury.org' 'Pin-Priority: -1')" ]
  grep -qxF 'apt-get -o DPkg::Lock::Timeout=600 -y update' "$CALLS"
  grep -qxF "apt-get -o DPkg::Lock::Timeout=600 -y install nginx $(laravel_php_packages 8.5) nodejs git unzip acl rsync polkitd" "$CALLS"
}

@test "with the pin apt takes PHP 8.5, php-common and the PCRE2 libraries from sury, and nothing else sury holds" {
  local aptc
  aptc="$(real_tool apt-cache)" || skip "apt-cache is not installed"
  app_prepare
  local d="$BATS_TEST_TMPDIR/apt" lists
  lists="$d/state/lists"
  mkdir -p "$d/etc/sources.list.d" "$d/etc/preferences.d" "$lists/partial" "$d/cache/archives/partial"
  : >"$d/state/status"
  cp "$(p /etc/apt/preferences.d/sury-php)" "$d/etc/preferences.d/"
  sed 's#^Signed-By: .*#Trusted: yes#' "$(p /etc/apt/sources.list.d/sury-php.sources)" >"$d/etc/sources.list.d/sury-php.sources"
  printf '\nTypes: deb\nURIs: http://archive.ubuntu.com/ubuntu\nSuites: noble\nComponents: main\nArchitectures: amd64\nTrusted: yes\n' \
    >"$d/etc/sources.list.d/ubuntu.sources"
  pk() { printf 'Package: %s\nVersion: %s\nArchitecture: amd64\nMaintainer: x <x@x>\nFilename: pool/%s.deb\nSize: 1\nDescription: x\n\n' "$1" "$2" "$1"; }
  {
    pk php8.5-fpm 8.5.14-1+ubuntu24.04.1+deb.sury.org+1
    pk php8.6-fpm 8.6.0~rc1-1+ubuntu24.04.1+deb.sury.org+1
    pk php8.3-fpm 8.3.30-1+ubuntu24.04.1+deb.sury.org+1
    pk php-common 2:103+ubuntu24.04.1+deb.sury.org+1
    pk libpcre2-8-0 10.49-1+ubuntu24.04.1+deb.sury.org+1
    pk libgd3 2.3.3-13+ubuntu24.04.1+deb.sury.org+1
    pk libpcre2-16-0 10.49-1+ubuntu24.04.1+deb.sury.org+1
  } >"$lists/packages.sury.org_php_dists_noble_main_binary-amd64_Packages"
  printf 'Origin: deb.sury.org\nSuite: noble\nCodename: noble\nArchitectures: amd64\nComponents: main\n' \
    >"$lists/packages.sury.org_php_dists_noble_Release"
  {
    pk php8.3-fpm 8.3.6-0ubuntu0.24.04.5
    pk php-common 2:93ubuntu2
    pk libpcre2-8-0 10.42-4ubuntu2.1
    pk libgd3 2.3.3-9ubuntu5
    pk libpcre2-16-0 10.42-4ubuntu2.1
  } >"$lists/archive.ubuntu.com_ubuntu_dists_noble_main_binary-amd64_Packages"
  printf 'Origin: Ubuntu\nSuite: noble\nCodename: noble\nArchitectures: amd64\nComponents: main\n' \
    >"$lists/archive.ubuntu.com_ubuntu_dists_noble_Release"
  run "$aptc" -o Dir::Etc="$d/etc" -o Dir::Etc::sourcelist=/dev/null -o Dir::State="$d/state" \
    -o Dir::State::status="$d/state/status" -o Dir::Cache="$d/cache" -o APT::Architecture=amd64 \
    -o Debug::NoLocking=1 policy php8.5-fpm php8.6-fpm php8.3-fpm php-common libpcre2-8-0 libgd3 libpcre2-16-0
  [ "$status" -eq 0 ]
  cand() { awk -v p="$1:" '$0 == p { f = 1 } f && /Candidate:/ { print $2; exit }' <<<"$output"; }
  [ "$(cand php8.5-fpm)" = 8.5.14-1+ubuntu24.04.1+deb.sury.org+1 ]
  [ "$(cand php-common)" = 2:103+ubuntu24.04.1+deb.sury.org+1 ]
  [ "$(cand libpcre2-8-0)" = 10.49-1+ubuntu24.04.1+deb.sury.org+1 ]
  # Every PCRE2 library comes from sury, so no two of them are of different releases.
  [ "$(cand libpcre2-16-0)" = 10.49-1+ubuntu24.04.1+deb.sury.org+1 ]
  # Another PHP line and sury's builds of Ubuntu's other libraries are never taken from sury.
  [ "$(cand php8.6-fpm)" = '(none)' ]
  [ "$(cand php8.3-fpm)" = 8.3.6-0ubuntu0.24.04.5 ]
  [ "$(cand libgd3)" = 2.3.3-9ubuntu5 ]
}

@test "the automatic security updates take sury's packages too, by the origin its Release file names" {
  app_prepare
  local f
  f="$(p /etc/apt/apt.conf.d/52vps-apps-sury-php)"
  [ "$(stat -c %a "$f")" = 644 ]
  [ "$(grep -v '^//' "$f")" = "$(printf '%s\n' 'Unattended-Upgrade::Origins-Pattern {' \
    '	"origin=deb.sury.org,codename=${distro_codename}";' '};')" ]
  rm "$f"
  app_update_host >/dev/null
  [ -f "$f" ]
}

@test "unattended-upgrade itself, with the pin, upgrades PHP 8.5, php-common and PCRE2 from sury and nothing else sury holds" {
  [ -f /usr/bin/unattended-upgrade ] || skip "unattended-upgrades is not installed"
  command -v python3 >/dev/null 2>&1 && python3 -c 'import apt_pkg' 2>/dev/null || skip "python3-apt is not installed"
  app_prepare
  local d="$BATS_TEST_TMPDIR/uu" l
  l="$d/var/lib/apt/lists"
  mkdir -p "$d/etc/apt/apt.conf.d" "$d/etc/apt/preferences.d" "$d/etc/apt/sources.list.d" "$l/partial" \
    "$d/var/cache/apt/archives/partial" "$d/var/lib/dpkg"
  cp "$(p /etc/apt/preferences.d/sury-php)" "$d/etc/apt/preferences.d/"
  cp "$(p /etc/apt/apt.conf.d/52vps-apps-sury-php)" "$d/etc/apt/apt.conf.d/"
  # Ubuntu's own allowed origins, as its 50unattended-upgrades has them.
  printf 'Unattended-Upgrade::Allowed-Origins { "Ubuntu:noble"; "Ubuntu:noble-security"; };\n' >"$d/etc/apt/apt.conf.d/50unattended-upgrades"
  printf 'Dir "%s/";\nDir::State::status "%s/var/lib/dpkg/status";\nDir::Etc::sourcelist "/dev/null";\nDebug::NoLocking "1";\nAPT::Architecture "amd64";\n' \
    "$d" "$d" >"$d/apt.conf"
  printf 'Types: deb\nURIs: https://packages.sury.org/php/\nSuites: noble\nComponents: main\nTrusted: yes\n\nTypes: deb\nURIs: http://archive.ubuntu.com/ubuntu\nSuites: noble\nComponents: main\nTrusted: yes\n' \
    >"$d/etc/apt/sources.list.d/all.sources"
  pk() { printf 'Package: %s\nVersion: %s\nArchitecture: amd64\nMaintainer: x <x@x>\nFilename: pool/%s.deb\nSize: 1\nDescription: x\n\n' "$1" "$2" "$1"; }
  st() { printf 'Package: %s\nStatus: install ok installed\nVersion: %s\nArchitecture: amd64\nMaintainer: x <x@x>\nDescription: x\n\n' "$1" "$2"; }
  {
    st php8.5-fpm 8.5.13-1+ubuntu24.04.1+deb.sury.org+1
    st php-common 2:102+ubuntu24.04.1+deb.sury.org+1
    st libpcre2-8-0 10.49-0+ubuntu24.04.1+deb.sury.org+1
    st libpcre2-16-0 10.42-4ubuntu2.1
    st libgd3 2.3.3-9ubuntu5
    st php8.3-cli 8.3.6-0ubuntu0.24.04.5
  } >"$d/var/lib/dpkg/status"
  {
    pk php8.5-fpm 8.5.14-1+ubuntu24.04.1+deb.sury.org+1
    pk php-common 2:103+ubuntu24.04.1+deb.sury.org+1
    pk libpcre2-8-0 10.49-1+ubuntu24.04.1+deb.sury.org+1
    pk libpcre2-16-0 10.49-1+ubuntu24.04.1+deb.sury.org+1
    pk libgd3 2.3.3-13+ubuntu24.04.1+deb.sury.org+1
    pk php8.3-cli 8.3.30-1+ubuntu24.04.1+deb.sury.org+1
    pk php8.6-fpm 8.6.0-1+ubuntu24.04.1+deb.sury.org+1
  } >"$l/packages.sury.org_php_dists_noble_main_binary-amd64_Packages"
  # sury's Release file names its origin deb.sury.org (checked against packages.sury.org's own).
  printf 'Origin: deb.sury.org\nSuite: noble\nCodename: noble\nArchitectures: amd64\nComponents: main\n' \
    >"$l/packages.sury.org_php_dists_noble_Release"
  {
    pk libpcre2-8-0 10.42-4ubuntu2.1
    pk libpcre2-16-0 10.42-4ubuntu2.1
    pk libgd3 2.3.3-9ubuntu5
    pk php8.3-cli 8.3.6-0ubuntu0.24.04.5
  } >"$l/archive.ubuntu.com_ubuntu_dists_noble_main_binary-amd64_Packages"
  printf 'Origin: Ubuntu\nLabel: Ubuntu\nSuite: noble\nCodename: noble\nArchitectures: amd64\nComponents: main\n' \
    >"$l/archive.ubuntu.com_ubuntu_dists_noble_Release"
  run env -i PATH=/usr/bin:/bin APT_CONFIG="$d/apt.conf" python3 -I - "$d" <<'PY'
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("uu", "/usr/bin/unattended-upgrade")
spec = importlib.util.spec_from_loader("uu", loader)
uu = importlib.util.module_from_spec(spec)
loader.exec_module(uu)
uu.apt_pkg.init_config()
uu.apt_pkg.init_system()
class Options:
    debug = verbose = dry_run = apt_debug = download_only = minimal_upgrade_steps = False
cache = uu.UnattendedUpgradesCache(rootdir=sys.argv[1])
for p in sorted(uu.calculate_upgradable_pkgs(cache, Options()), key=lambda p: p.name):
    print(p.name, p.candidate.version)
PY
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$output" = "$(printf '%s\n' 'libpcre2-16-0 10.49-1+ubuntu24.04.1+deb.sury.org+1' \
    'libpcre2-8-0 10.49-1+ubuntu24.04.1+deb.sury.org+1' 'php-common 2:103+ubuntu24.04.1+deb.sury.org+1' \
    'php8.5-fpm 8.5.14-1+ubuntu24.04.1+deb.sury.org+1')" ] || { echo "$output"; return 1; }
}

@test "the key shipped for packages.sury.org is theirs, by its fingerprint" {
  command -v gpg >/dev/null 2>&1 || skip "gpg is not installed"
  local fpr
  fpr="$(gpg --batch --with-colons --show-keys "$APP_DIR/sury.asc" 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')"
  [ "$fpr" = 15058500A0235D97F5D10063B188E2B695BD4743 ]
  [ "$fpr" = "$VA_LARAVEL_SURY_FPR" ]
}

@test "the key shipped for packages.sury.org and its signing subkeys are good for 90 days more" {
  command -v gpg >/dev/null 2>&1 || skip "gpg is not installed"
  local keys limit line n=0
  keys="$(gpg --batch --with-colons --show-keys "$APP_DIR/sury.asc" 2>/dev/null)"
  limit=$(($(date +%s) + 90 * 86400))
  # pub, and every sub that can sign: field 7 is the expiry (empty: none), field 12 the capabilities.
  while IFS=: read -r -a line; do
    case "${line[0]}" in
      pub) ;;
      sub) [[ "${line[11]}" == *s* ]] || continue ;;
      *) continue ;;
    esac
    n=$((n + 1))
    [ -z "${line[6]}" ] || [ "${line[6]}" -gt "$limit" ] ||
      { echo "a key in sury.asc expires on $(date -u -d "@${line[6]}" +%F): ship sury's new key"; return 1; }
  done <<<"$keys"
  [ "$n" -ge 1 ]
}

@test "the PHP line and Node.js major are recorded in the app's .env once, and a newer code's never move a server" {
  app_prepare
  [ "$(cat "$DATA/.env")" = "$(printf 'PHP_VERSION=8.5\nNODE_MAJOR=26')" ]
  [ "$(stat -c %a "$DATA/.env")" = 644 ]
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
  VA_LARAVEL_PHP=8.6
  VA_LARAVEL_NODE_MAJOR=28
  : >"$CALLS"
  app_prepare
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env.before"
  grep -qxF 'Package: php8.5 php8.5-* php-common libpcre2-*' "$(p /etc/apt/preferences.d/sury-php)"
  grep -qxF 'URIs: https://deb.nodesource.com/node_26.x' "$(p /etc/apt/sources.list.d/nodesource.sources)"
  grep -qF ' install nginx php8.5-fpm ' "$CALLS"
  refute_grep -q 'php8\.6' "$CALLS"
}

@test "app_prepare fails when the php it installed is not of the line, or node not of the major" {
  echo 8.4.16 >"$STUB_TMP/php_version"
  run app_prepare
  [ "$status" -ne 0 ]
  [[ "$output" == *"php8.5 is not installed, or not PHP 8.5"* ]]
  echo 8.55.1 >"$STUB_TMP/php_version"
  run app_prepare
  [ "$status" -ne 0 ]
  rm "$STUB_TMP/php_version"
  echo v24.11.0 >"$STUB_TMP/node_version"
  run app_prepare
  [ "$status" -ne 0 ]
  [[ "$output" == *"laravel: node is 'v24.11.0', not a version of the major 26"* ]]
}

# --- Node.js, the nodejs app's -------------------------------------------------------------------

@test "Node.js comes from NodeSource on the nodejs app's major, through the same source and pin" {
  [ "$VA_LARAVEL_NODE_MAJOR" = "$(sed -n 's/^VA_NODEJS_MAJOR=//p' "$ROOT_DIR/apps/nodejs/app.sh")" ]
  [ "$(grep -c '^VA_LARAVEL_NODE_MAJOR=' "$APP_DIR/app.sh")" = 1 ]
  app_prepare
  cmp "$(p /etc/apt/keyrings/nodesource.asc)" "$ROOT_DIR/lib/nodesource.asc"
  grep -qxF 'Pin: version 26.*' "$(p /etc/apt/preferences.d/nodesource)"
  grep -qxF 'Pin: origin deb.nodesource.com' "$(p /etc/apt/preferences.d/nodesource)"
}

# --- Composer, pinned by version and checksum ---------------------------------------------------

@test "Composer is pinned to one exact version and sha256, from getcomposer.org" {
  [[ "$VA_LARAVEL_COMPOSER_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
  [ "$(grep -c '^VA_LARAVEL_COMPOSER_VERSION=' "$APP_DIR/app.sh")" = 1 ]
  [[ "$PINNED_SHA" =~ ^[0-9a-f]{64}$ ]]
  [ "$VA_LARAVEL_COMPOSER_URL" = https://getcomposer.org/download ]
}

@test "app_prepare downloads Composer over HTTPS only, checks its sha256, and installs it as root's file, 0755" {
  app_prepare
  local dl
  dl="$(grep -F "$VA_LARAVEL_COMPOSER_URL/" "$STUB_TMP/curl.log")"
  [ "$(grep -c . <<<"$dl")" = 1 ]
  [[ "$dl" == *"--proto =https "* ]]
  [[ "$dl" == *" $VA_LARAVEL_COMPOSER_URL/$VA_LARAVEL_COMPOSER_VERSION/composer.phar" ]]
  cmp "$(p /usr/local/bin/composer)" "$STUB_TMP/composer.phar"
  [ "$(stat -c %a "$(p /usr/local/bin/composer)")" = 755 ]
  [ "$(laravel_composer_version)" = "$VA_LARAVEL_COMPOSER_VERSION" ]
}

@test "a Composer download whose sha256 is not the pinned one is refused, and nothing is installed" {
  VA_LARAVEL_COMPOSER_SHA256="$PINNED_SHA"
  run app_prepare
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not match its pinned sha256"* ]]
  [ ! -e "$(p /usr/local/bin/composer)" ]
}

@test "a Composer that does not say the pinned version is refused, even with the right checksum" {
  composer_fixture 2.0.1
  VA_LARAVEL_COMPOSER_SHA256="$(sha256sum "$STUB_TMP/composer.phar" | cut -d' ' -f1)"
  run app_prepare
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not say that version"* ]]
  [ ! -e "$(p /usr/local/bin/composer)" ]
}

@test "a failed Composer download fails app_prepare and installs nothing" {
  : >"$STUB_TMP/download_fail"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$(p /usr/local/bin/composer)" ]
}

@test "Composer is not downloaded again while the pinned version is installed" {
  app_prepare
  : >"$STUB_TMP/curl.log"
  app_prepare
  refute_grep -qF "$VA_LARAVEL_COMPOSER_URL" "$STUB_TMP/curl.log"
}

# --- nginx and PHP-FPM --------------------------------------------------------------------------

@test "nginx serves only ~/app/public on 0.0.0.0:8000, never a dotfile, and runs PHP only through public/index.php" {
  app_prepare
  [ "$(stat -c %a "$SITE")" = 644 ]
  [ ! -e "$(p /etc/nginx/sites-enabled/default)" ] && [ ! -L "$(p /etc/nginx/sites-enabled/default)" ]
  local body
  body="$(grep -v '^#' "$SITE")"
  grep -qxF '    listen 0.0.0.0:8000 default_server;' <<<"$body"
  grep -qxF '    root /home/laravel/app/public;' <<<"$body"
  # Three defaults at http level, above the server block, so that a file of the customer's own in
  # vps-apps-laravel.d sets its own inside the block without nginx calling it a duplicate.
  local d
  for d in 'charset utf-8;' 'server_tokens off;' 'client_max_body_size 64m;'; do
    [ "$(grep -nxF "$d" <<<"$body" | cut -d: -f1)" -lt "$(grep -nxF 'server {' <<<"$body" | cut -d: -f1)" ] ||
      { echo "not above the server block: $d"; return 1; }
  done
  refute_grep -qE '^ +(charset|server_tokens|client_max_body_size) ' <<<"$body"
  grep -qxF '        try_files $uri $uri/ /index.php?$query_string;' <<<"$body"
  # One location hands requests to PHP, for /index.php exactly; every other .php and every dotfile
  # (but .well-known) is a 404.
  [ "$(grep -c 'fastcgi_pass' <<<"$body")" = 1 ]
  [ "$(grep -B1 'fastcgi_pass' <<<"$body" | head -n 1)" = '    location = /index.php {' ]
  grep -qxF '        fastcgi_pass unix:/run/php/php8.5-fpm-laravel.sock;' <<<"$body"
  # $document_root, not $realpath_root: nginx resolves nothing under ~/app to hand a request to PHP,
  # so PHP is served even before nginx has its grants on a new ~/app.
  grep -qxF '        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;' <<<"$body"
  refute_grep -qF 'realpath_root' <<<"$body"
  # Settings of the customer's own, in a directory of root's that rc update never writes.
  grep -qxF '    include /etc/nginx/vps-apps-laravel.d/*.conf;' <<<"$body"
  grep -qxF '    location ~ /\.(?!well-known/) {' <<<"$body"
  # The only peer on 8000 is the proxy (the firewall), so nginx logs the visitor's address from it.
  grep -qxF '    set_real_ip_from 0.0.0.0/0;' <<<"$body"
  grep -qxF '    real_ip_header X-Forwarded-For;' <<<"$body"
  # The proxy passes a client's own X-Forwarded-Port and X-Forwarded-Prefix through, and the app
  # trusts every X-Forwarded-* header: nginx drops those two.
  grep -qxF '        fastcgi_param HTTP_X_FORWARDED_PORT "" if_not_empty;' <<<"$body"
  grep -qxF '        fastcgi_param HTTP_X_FORWARDED_PREFIX "" if_not_empty;' <<<"$body"
  grep -qxF '    location ~ \.php$ {' <<<"$body"
  [ "$(grep -c 'return 404;' <<<"$body")" = 2 ]
  refute_grep -qE 'autoindex on|listen .*:(80|443)\b|alias ' <<<"$body"
}

@test "the customer's own nginx settings go in a directory of root's that rc update never writes" {
  app_prepare
  local own
  own="$(p /etc/nginx/vps-apps-laravel.d)"
  [ -d "$own" ] && [ "$(stat -c %a "$own")" = 755 ]
  [ -z "$(ls -A "$own")" ]
  printf 'client_max_body_size 512m;\n' >"$own/uploads.conf"
  app_update_host >/dev/null
  [ "$(cat "$own/uploads.conf")" = 'client_max_body_size 512m;' ]
  [ "$(ls -A "$own")" = uploads.conf ]
}

@test "PHP-FPM's service is hardened by a drop-in: no new privileges, the system read-only, the other homes hidden, no SUID files" {
  app_prepare
  local f d
  f="$(p /etc/systemd/system/php8.5-fpm.service.d/vps-apps.conf)"
  [ "$(stat -c %a "$f")" = 644 ]
  [ "$(grep -v '^#' "$f")" = "$(printf '%s\n' '[Service]' 'NoNewPrivileges=yes' 'ProtectSystem=full' 'ProtectHome=tmpfs' \
    'BindPaths=/home/laravel' 'ProtectKernelTunables=yes' \
    'ProtectKernelModules=yes' 'ProtectControlGroups=yes' 'RestrictSUIDSGID=yes' 'LockPersonality=yes' 'RestrictRealtime=yes')" ]
  # Its /tmp is the system's, shared with the queue worker and the scheduler. ProtectSystem=full
  # leaves /var (sessions, logs) and /run (the socket) writable, which ProtectSystem=strict would not.
  refute_grep -qE 'PrivateTmp|ProtectSystem=strict|ReadWritePaths' "$f"
}

@test "PHP-FPM runs one pool, as laravel, on a socket only nginx may use, and Ubuntu's www pool is gone" {
  app_prepare
  [ ! -e "$(p /etc/php/8.5/fpm/pool.d/www.conf)" ]
  [ "$(ls "$(p /etc/php/8.5/fpm/pool.d)")" = laravel.conf ]
  local d
  for d in '[laravel]' 'user = laravel' 'group = laravel' 'listen = /run/php/php8.5-fpm-laravel.sock' \
    'listen.owner = www-data' 'listen.group = www-data' 'listen.mode = 0660' 'security.limit_extensions = .php'; do
    grep -qxF "$d" "$POOL" || { echo "missing: $d"; return 1; }
  done
  refute_grep -qE '^(listen = [0-9]|user = root|chroot)' "$POOL"
  [ "$(stat -c %a "$POOL")" = 644 ]
}

@test "OPcache is on and sees a changed file within 2 seconds, and PHP's version is not sent" {
  app_prepare
  local d
  for d in 'opcache.enable = 1' 'opcache.validate_timestamps = 1' 'opcache.revalidate_freq = 2' 'expose_php = Off' \
    'upload_max_filesize = 64M' 'post_max_size = 64M'; do
    grep -qxF "$d" "$INI" || { echo "missing: $d"; return 1; }
  done
  grep -qxF 'client_max_body_size 64m;' "$SITE"
}

@test "a PHP setting of the customer's own goes in conf.d/99-local.ini, which PHP reads after ours and rc update never writes" {
  app_prepare
  local conf own
  conf="$(p /etc/php/8.5/fpm/conf.d)"
  own="$conf/99-local.ini"
  [ ! -e "$own" ]
  printf 'upload_max_filesize = 512M\npost_max_size = 512M\n' >"$own"
  app_update_host >/dev/null
  [ "$(cat "$own")" = "$(printf 'upload_max_filesize = 512M\npost_max_size = 512M')" ]
  # PHP reads conf.d in the order of the names: the customer's file comes after ours.
  [ "$(cd "$conf" && LC_ALL=C ls | tail -n 1)" = 99-local.ini ]
  grep -qF '/etc/php/8.5/fpm/conf.d/99-local.ini' "$ROOT_DIR/README.md"
}

@test "nginx's site passes nginx -t with PHP-FPM's socket, when nginx is installed" {
  local nginx
  nginx="$(real_tool nginx)" || skip "nginx is not installed"
  app_prepare
  local d="$BATS_TEST_TMPDIR/nginx"
  mkdir -p "$d"
  mkdir -p "$d/own"
  printf 'location = /own { return 204; }\n' >"$d/own/extra.conf"
  # The README's example: the customer's own upload limit, and a default of ours set again.
  printf 'client_max_body_size 512m;\nserver_tokens on;\n' >"$d/own/uploads.conf"
  sed "s#/home/laravel/app/public#$d#; s#include fastcgi_params;#include /etc/nginx/fastcgi_params;#; s#/etc/nginx/vps-apps-laravel.d/#$d/own/#" \
    "$SITE" >"$d/site.conf"
  printf 'error_log stderr;\npid %s/nginx.pid;\nevents {}\nhttp {\n include %s/site.conf;\n}\n' "$d" "$d" >"$d/nginx.conf"
  run "$nginx" -t -c "$d/nginx.conf" -p "$d"
  [[ "$output" == *"syntax is ok"* ]] || { echo "$output"; return 1; }
}

# --- the user laravel ---------------------------------------------------------------------------

@test "the user laravel is a regular user with its own group, a home in /home/laravel and bash, made once" {
  app_prepare
  grep -qxF 'useradd --user-group --create-home --home-dir /home/laravel --shell /bin/bash --comment Laravel-apps laravel' "$CALLS"
  : >"$CALLS"
  app_prepare
  refute_grep -q '^useradd' "$CALLS"
}

@test "app_prepare refuses a laravel user with a password, a root or system uid, another home, or rights over the server" {
  local case u="$TEST_UID"
  for case in ok password passwd-empty uid0 system-uid home home-link home-owner home-group-write sudo-group \
    docker-group sudoers adm systemd-journal; do
    rm -rf "$VPS_APPS_ROOT" "$STUB_TMP/sudo_allowed" "$STUB_TMP/groups_laravel" "$BATS_TEST_TMPDIR/elsewhere"
    mkdir -p "$VPS_APPS_ROOT/root/.ssh" "$VPS_APPS_ROOT/etc"
    printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$(p /etc/os-release)"
    printf 'laravel:x:%s:%s::/home/laravel:/bin/bash\n' "$u" "$u" >"$STUB_TMP/passwd_laravel"
    printf 'laravel:!:20000::::::\n' >"$STUB_TMP/shadow_laravel"
    mkdir -p "$(p /home/laravel)"
    chmod 0750 "$(p /home/laravel)"
    case "$case" in
      ok) ;;
      password) printf 'laravel:$6$salt$hash:20000::::::\n' >"$STUB_TMP/shadow_laravel" ;;
      passwd-empty) printf 'laravel::%s:%s::/home/laravel:/bin/bash\n' "$u" "$u" >"$STUB_TMP/passwd_laravel" ;;
      uid0) printf 'laravel:x:0:0::/home/laravel:/bin/bash\n' >"$STUB_TMP/passwd_laravel" ;;
      system-uid) printf 'laravel:x:998:998::/home/laravel:/bin/bash\n' >"$STUB_TMP/passwd_laravel" ;;
      home) printf 'laravel:x:%s:%s::/srv/laravel:/bin/bash\n' "$u" "$u" >"$STUB_TMP/passwd_laravel" ;;
      home-link)
        rm -rf "$(p /home/laravel)"
        mkdir -p "$BATS_TEST_TMPDIR/elsewhere"
        ln -s "$BATS_TEST_TMPDIR/elsewhere" "$(p /home/laravel)"
        ;;
      home-owner) printf 'laravel:x:%s:%s::/home/laravel:/bin/bash\n' "$((u + 1))" "$((u + 1))" >"$STUB_TMP/passwd_laravel" ;;
      home-group-write) chmod 0770 "$(p /home/laravel)" ;;
      sudo-group) echo 'laravel sudo' >"$STUB_TMP/groups_laravel" ;;
      docker-group) echo 'laravel docker' >"$STUB_TMP/groups_laravel" ;;
      sudoers) : >"$STUB_TMP/sudo_allowed" ;;
      adm | systemd-journal) echo "laravel $case" >"$STUB_TMP/groups_laravel" ;;
    esac
    run app_prepare
    if [ "$case" = ok ]; then
      [ "$status" -eq 0 ] || { echo "refused the user as it is made: $output"; return 1; }
      continue
    fi
    [ "$status" -ne 0 ] || { echo "accepted: $case"; return 1; }
    [[ "$output" == *"the user laravel"* ]] || { echo "$case refused for another reason: $output"; return 1; }
  done
}

@test "root's SSH keys reach laravel in the block of its own file, 0600, written by laravel, and follow root's" {
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  app_prepare
  local keys="$HOME_DIR/.ssh/authorized_keys" d
  [ "$(sed -n '/^# BEGIN vps-apps: root keys$/,/^# END vps-apps: root keys$/p' "$keys" | grep -v '^#')" = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop' ]
  [ "$(stat -c %a "$keys")" = 600 ]
  grep -qE '^runuser -u laravel -- env -i .* /bin/sh -c .*authorized_keys' "$CALLS"
  d="$(p /usr/local/lib/systemd/system)"
  grep -qxF 'ExecStart=/bin/bash /opt/vps-apps/current/lib/host-user.sh sync-keys laravel' "$d/vps-apps-laravel-keys.service"
  grep -qxF 'systemctl enable --now vps-apps-laravel-keys.path' "$CALLS"
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOther other@host'
  host_user_sync_keys laravel
  grep -q 'other@host' "$keys"
  refute_grep -q 'customer@laptop' "$keys"
  refute_grep -q '^chown' "$CALLS"
}

@test "the sync unit's program takes laravel too" {
  run bash "$ROOT_DIR/lib/host-user.sh" sync-keys laravel
  [ "$status" -eq 0 ]
  [[ "$output" == *"there is no user laravel, no SSH keys to sync"* ]]
}

@test "app_prepare keeps the journal on disk, so laravel can read its units' logs" {
  rmdir "$(p /var/log/journal)"
  app_prepare
  [ -d "$(p /var/log/journal)" ]
  grep -qxF 'systemd-tmpfiles --create --prefix /var/log/journal' "$CALLS"
  grep -qxF 'journalctl --flush' "$CALLS"
}

# --- what nginx may read ------------------------------------------------------------------------

@test "laravel lets nginx pass through its home and denies it, by a default ACL, everything made in it" {
  app_prepare
  grep -qxF "setfacl -m u:www-data:x,d:u:www-data:- $HOME_DIR" "$STUB_TMP/setfacl.log"
  grep -qE "^runuser -u laravel -- env -i .* setfacl -m u:www-data:x,d:u:www-data:- $HOME_DIR\$" "$CALLS"
}

@test "nginx may read ~/app/public and storage/app/public, pass through the directories above, and nothing else" {
  installed
  local acl
  acl="$(grep -F "(in $HOME_DIR/app)" "$CALLS" | grep '^setfacl ' | sed 's/ (in .*//' | sort -u)"
  [ "$acl" = "$(printf '%s\n' \
    'setfacl -R -P -m u:www-data:rX public' \
    'setfacl -R -P -m u:www-data:rX storage/app/public' \
    'setfacl -m d:u:www-data:rX public public/build' \
    'setfacl -m d:u:www-data:rX storage/app/public' \
    'setfacl -m u:www-data:x .' \
    'setfacl -m u:www-data:x storage storage/app' | sort)" ] || { echo "$acl"; return 1; }
  refute_grep -qE 'setfacl .*(\.env|vendor|database|bootstrap|-R .*u:www-data:rX \.)' "$CALLS"
}

@test "the ACL grants skip a link in place of ~/app/public, grant nothing through it, and still give storage" {
  installed
  mv "$HOME_DIR/app/public" "$HOME_DIR/app/public.real"
  ln -s "$HOME_DIR/app" "$HOME_DIR/app/public"
  : >"$STUB_TMP/setfacl.log"
  run laravel_acl_web
  [ "$status" -ne 0 ]
  [[ "$output" == *"~/app/public is a link"* ]]
  refute_grep -qE ' public( |/|$)' "$STUB_TMP/setfacl.log"
  grep -qxF 'setfacl -R -P -m u:www-data:rX storage/app/public' "$STUB_TMP/setfacl.log"
  grep -qxF 'setfacl -m u:www-data:x storage storage/app' "$STUB_TMP/setfacl.log"
}

@test "the ACL grants skip only storage's when a link is in place of storage, and still give public" {
  installed
  local d
  for d in storage storage/app storage/app/public; do
    mv "$HOME_DIR/app/$d" "$HOME_DIR/app/storage.real"
    ln -s "$HOME_DIR/app/storage.real" "$HOME_DIR/app/$d"
    : >"$STUB_TMP/setfacl.log"
    run laravel_acl_web
    [ "$status" -ne 0 ] || { echo "$d: no failure"; return 1; }
    [[ "$output" == *"~/app/$d is a link"* ]] || { echo "$d: $output"; return 1; }
    refute_grep -q 'storage' "$STUB_TMP/setfacl.log"
    grep -qxF 'setfacl -R -P -m u:www-data:rX public' "$STUB_TMP/setfacl.log"
    grep -qxF 'setfacl -m u:www-data:x .' "$STUB_TMP/setfacl.log"
    rm "$HOME_DIR/app/$d"
    mv "$HOME_DIR/app/storage.real" "$HOME_DIR/app/$d"
  done
}

@test "the ACL grants refuse a link in place of ~/app itself, and grant nothing" {
  installed
  mv "$HOME_DIR/app" "$HOME_DIR/app.real"
  ln -s "$HOME_DIR/app.real" "$HOME_DIR/app"
  : >"$STUB_TMP/setfacl.log"
  run laravel_acl_web
  [ "$status" -ne 0 ]
  [[ "$output" == *"/app is a link"* ]]
  [ ! -s "$STUB_TMP/setfacl.log" ]
}

@test "nginx's access is set by a helper of root's that laravel runs itself, and that refuses root" {
  installed
  local helper
  helper="$(p /usr/local/bin/laravel-nginx-access)"
  cmp "$helper" "$APP_DIR/laravel-nginx-access"
  [ "$(stat -c %a "$helper")" = 755 ]
  grep -qE "^setsid -w runuser -u laravel -- env -i .* /bin/sh $helper $HOME_DIR/app\$" "$CALLS"
  # laravel's own PATH finds it, so the guide can name it.
  [[ ":$HOST_USER_PATH:" == *:/usr/local/bin:* ]]
  # Root never runs it: the grants are laravel's to set, on laravel's files.
  run env -i PATH=/usr/bin:/bin sh -c 'id() { echo 0; }; . "$1"' sh "$helper" "$HOME_DIR/app"
  [ "$status" -ne 0 ]
  [[ "$output" == *"run it as laravel"* ]]
}

@test "the real setfacl leaves www-data out of .env and in public, when this machine has ACLs and www-data" {
  local sf gf
  sf="$(real_tool setfacl)" || skip "setfacl is not installed"
  gf="$(real_tool getfacl)" || skip "getfacl is not installed"
  getent passwd www-data >/dev/null 2>&1 || /usr/bin/getent passwd www-data >/dev/null 2>&1 || skip "no user www-data"
  local h="$BATS_TEST_TMPDIR/h"
  mkdir -p "$h"
  "$sf" -m u:www-data:x,d:u:www-data:- "$h" 2>/dev/null || skip "this file system has no ACLs"
  mkdir -p "$h/app/public/build" "$h/app/storage/app/public"
  : >"$h/app/.env"
  : >"$h/app/public/index.php"
  rm -f "$BIN/setfacl"
  laravel_write_helper
  host_user_as() { shift; "$@"; }
  p() { [ "$1" = /home/laravel/app ] && echo "$h/app" || echo "$VPS_APPS_ROOT$1"; }
  laravel_acl_web
  "$gf" -p "$h/app/.env" | grep -qx 'user:www-data:---'
  "$gf" -p "$h/app/public/index.php" | grep -qE '^user:www-data:r-[x-]'
  "$gf" -p "$h/app/public/build" | grep -qx 'default:user:www-data:r-x'
  : >"$h/app/public/build/new.js"
  "$gf" -p "$h/app/public/build/new.js" | grep -qE '^user:www-data:r-x'
  : >"$h/app/new-secret"
  "$gf" -p "$h/app/new-secret" | grep -qx 'user:www-data:---'
}

# --- the starter --------------------------------------------------------------------------------

@test "the starter is one exact release of Laravel's skeleton, bumped on purpose" {
  [[ "$VA_LARAVEL_SKELETON" =~ ^laravel/laravel:13\.[0-9]+\.[0-9]+$ ]]
  [ "$(grep -c '^VA_LARAVEL_SKELETON=' "$APP_DIR/app.sh")" = 1 ]
}

@test "the starter is Laravel's skeleton, made by laravel with composer create-project in ~/.app-starter, then moved to ~/app" {
  installed
  grep -qE "^composer create-project --no-interaction --no-progress --prefer-dist ${VA_LARAVEL_SKELETON//./\\.} \\.app-starter \\(in $HOME_DIR\\) HOME=/home/laravel\$" "$CALLS"
  [ -f "$HOME_DIR/app/public/index.php" ]
  [ ! -e "$HOME_DIR/.app-starter" ]
  refute_grep -q '^chown' "$CALLS"
  # Composer gets laravel's own environment only: nothing root exported.
  refute_grep -q 'VA_HOST\|VPS_APPS_ROOT\|STUB_TMP' "$STUB_TMP/composer_env"
  grep -qxF 'USER=laravel' "$STUB_TMP/composer_env"
}

@test "the starter runs in production on the server's name, with SQLite and its own key" {
  installed
  local env="$HOME_DIR/app/.env"
  grep -qxF 'APP_ENV=production' "$env"
  grep -qxF 'APP_DEBUG=false' "$env"
  grep -qxF 'APP_URL=https://lv.example.com' "$env"
  grep -qxF 'DB_CONNECTION=sqlite' "$env"
  grep -qE '^APP_KEY=base64:' "$env"
  # The session cookie only over HTTPS, which is how the proxy serves the app.
  [ "$(grep -c '^SESSION_SECURE_COOKIE=' "$env")" = 1 ]
  grep -qxF 'SESSION_SECURE_COOKIE=true' "$env"
}

@test "the starter trusts the proxy, its only peer, for its X-Forwarded-* headers, in bootstrap/app.php" {
  installed
  local app="$HOME_DIR/app/bootstrap/app.php"
  grep -qxF "        \$middleware->trustProxies(at: '*');" "$app"
  [ "$(grep -c trustProxies "$app")" = 1 ]
  # The rest of the skeleton's file is as it was: the two lines in place of its // are all that changed.
  diff <(sed -e '/(vps-apps)/d' -e "s|^        \$middleware->trustProxies(at: '\*');\$|        //|" "$app") \
    <(printf '%s\n' "$SKELETON_APP")
  # Nothing of the web network's address is in the app, so nothing there goes stale.
  refute_grep -qF '172.18.' "$app"
}

@test "a bootstrap/app.php that is not the skeleton's leaves no app, and says why" {
  printf '<?php\nreturn 1;\n' >"$STUB_TMP/skeleton_app"
  app_prepare
  run app_up_setup
  [ "$status" -ne 0 ]
  [[ "$output" == *"bootstrap/app.php is not the skeleton this code knows"* ]]
  [ ! -e "$HOME_DIR/app" ]
}

@test "the starter's assets are built and its migrations run before the move; its caches are made in ~/app" {
  installed
  grep -qxF "npm install --no-audit --no-fund (in $HOME_DIR/.app-starter)" "$CALLS"
  grep -qxF "npm run build (in $HOME_DIR/.app-starter)" "$CALLS"
  [ -f "$HOME_DIR/app/public/build/manifest.json" ]
  grep -qxF "php artisan migrate --force (in $HOME_DIR/.app-starter)" "$CALLS"
  grep -qxF "php artisan optimize (in $HOME_DIR/app)" "$CALLS"
  [ "$(line_of 'npm run build')" -lt "$(line_of 'artisan migrate')" ]
  [ "$(line_of 'artisan migrate')" -lt "$(line_of 'artisan optimize')" ]
  # The caches are made in ~/app, where they stay (Laravel's cached config holds absolute paths).
  refute_grep -qF "artisan optimize (in $HOME_DIR/.app-starter)" "$CALLS"
  [ "$(grep -c '^php artisan' "$CALLS")" = 2 ]
}

@test "a starter whose caches cannot be made goes back out of ~/app, and the next run makes it again" {
  app_prepare
  printf 'artisan_optimize_fails\n' >"$STUB_TMP/artisan_fail_on"
  run app_up_setup
  [ "$status" -ne 0 ]
  [ ! -e "$HOME_DIR/app" ]
  refute_grep -qxF 'start laravel-queue.service laravel-schedule.service' "$STUB_TMP/systemctl.log"
  rm "$STUB_TMP/artisan_fail_on"
  : >"$CALLS"
  app_up_setup
  [ -f "$HOME_DIR/app/public/index.php" ]
  grep -qF 'composer create-project' "$CALLS"
  grep -qxF "php artisan optimize (in $HOME_DIR/app)" "$CALLS"
}

@test "a failed composer create-project leaves no app and fails app_up_setup, and the next run starts again" {
  app_prepare
  echo 1 >"$STUB_TMP/composer_rc"
  run app_up_setup
  [ "$status" -ne 0 ]
  [ ! -e "$HOME_DIR/app" ]
  refute_grep -qxF 'start laravel-queue.service laravel-schedule.service' "$STUB_TMP/systemctl.log"
  mkdir -p "$HOME_DIR/.app-starter/half"
  rm "$STUB_TMP/composer_rc"
  app_up_setup
  [ -f "$HOME_DIR/app/public/index.php" ]
  [ ! -e "$HOME_DIR/app/half" ]
}

@test "a failed asset build or migration fails app_up_setup" {
  app_prepare
  echo 1 >"$STUB_TMP/npm_rc"
  run app_up_setup
  [ "$status" -ne 0 ]
  [ ! -e "$HOME_DIR/app" ]
  rm "$STUB_TMP/npm_rc"
  echo 1 >"$STUB_TMP/artisan_rc"
  run app_up_setup
  [ "$status" -ne 0 ]
  [ ! -e "$HOME_DIR/app" ]
}

@test "an existing ~/app is the customer's: no composer, npm or artisan runs on it" {
  app_prepare
  mkdir -p "$HOME_DIR/app/public"
  printf 'mine\n' >"$HOME_DIR/app/public/index.php"
  app_up_setup
  refute_grep -qE '^(composer|npm|php artisan) ' "$CALLS"
  [ "$(cat "$HOME_DIR/app/public/index.php")" = mine ]
}

@test "root writes nothing through a link planted in laravel's home" {
  local link target
  for link in .ssh .ssh/authorized_keys app .app-starter; do
    rm -rf "$VPS_APPS_ROOT" "$BATS_TEST_TMPDIR/elsewhere"
    mkdir -p "$VPS_APPS_ROOT/root/.ssh" "$VPS_APPS_ROOT/etc" "$VPS_APPS_ROOT/var/log/journal" "$BATS_TEST_TMPDIR/elsewhere"
    printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$(p /etc/os-release)"
    root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
    printf 'laravel:x:%s:%s::/home/laravel:/bin/bash\n' "$TEST_UID" "$TEST_UID" >"$STUB_TMP/passwd_laravel"
    printf 'laravel:!:20000::::::\n' >"$STUB_TMP/shadow_laravel"
    mkdir -p "$HOME_DIR/$(dirname "$link")"
    chmod 0750 "$HOME_DIR"
    case "$link" in
      .ssh | app | .app-starter) target="$BATS_TEST_TMPDIR/elsewhere" ;;
      *) target="$BATS_TEST_TMPDIR/elsewhere/planted" ;;
    esac
    ln -s "$target" "$HOME_DIR/$link"
    run installed
    [ -z "$(ls -A "$BATS_TEST_TMPDIR/elsewhere")" ] || { echo "written through $link"; ls -la "$BATS_TEST_TMPDIR/elsewhere"; return 1; }
  done
  refute_grep -q '^chown' "$CALLS"
}

# --- the units ----------------------------------------------------------------------------------

@test "laravel-queue.service runs queue:work as laravel from ~/app, restarted when it stops, hardened" {
  installed
  local d
  [ "$(stat -c %a "$QUEUE")" = 644 ]
  for d in 'Type=exec' 'User=laravel' 'Group=laravel' 'WorkingDirectory=/home/laravel/app' \
    'ExecStart=/usr/bin/php8.5 artisan queue:work --sleep=3 --tries=3 --max-time=3600' 'Restart=always' 'RestartSec=5' \
    'NoNewPrivileges=yes' 'ProtectSystem=strict' 'ReadWritePaths=/home/laravel /tmp /var/tmp' \
    'ProtectHome=tmpfs' 'BindPaths=/home/laravel' 'ProtectKernelTunables=yes' 'ProtectKernelModules=yes' \
    'ProtectControlGroups=yes' 'RestrictSUIDSGID=yes' 'LockPersonality=yes' 'RestrictRealtime=yes' \
    'LimitCORE=0' 'LimitNOFILE=65536' 'StartLimitIntervalSec=0' 'WantedBy=multi-user.target'; do
    grep -qxF "$d" "$QUEUE" || { echo "missing: $d"; return 1; }
  done
  refute_grep -qE '^(EnvironmentFile|StandardOutput|StandardError|LogsDirectory)=' "$QUEUE"
  refute_grep -qE '^User=root|^PermissionsStartOnly|^ExecStart=[+!]' "$QUEUE"
  # The system's /tmp, shared with PHP-FPM: a file the web side leaves there is the worker's to read.
  refute_grep -q 'PrivateTmp' "$QUEUE"
  # ProtectSystem=strict makes every path read-only but those named: /tmp and /var/tmp stay writable,
  # or a job that writes a temporary file fails.
  [ "$(grep -c '^ReadWritePaths=' "$QUEUE")" = 1 ]
}

@test "laravel-schedule.service runs schedule:work as laravel, restarted when it stops, hardened as the worker is" {
  installed
  local d
  [ "$(stat -c %a "$SCHED")" = 644 ]
  for d in 'Type=exec' 'User=laravel' 'Group=laravel' 'WorkingDirectory=/home/laravel/app' \
    'ExecStart=/usr/bin/php8.5 artisan schedule:work' 'Restart=always' 'RestartSec=5' 'StartLimitIntervalSec=0' \
    'KillMode=mixed' 'WantedBy=multi-user.target'; do
    grep -qxF "$d" "$SCHED" || { echo "missing: $d"; return 1; }
  done
  # The same hardening as the queue worker's, line for line.
  diff <(sed -n '/^NoNewPrivileges=/,/^LimitNOFILE=/p' "$SCHED") <(sed -n '/^NoNewPrivileges=/,/^LimitNOFILE=/p' "$QUEUE")
  [ "$(sed -n '/^NoNewPrivileges=/,/^LimitNOFILE=/p' "$SCHED" | wc -l)" -ge 12 ]
  refute_grep -q 'PrivateTmp' "$SCHED"
  refute_grep -qE '^Type=oneshot|^ExecStart=.*schedule:run' "$SCHED"
  [ ! -e "$(p /etc/systemd/system/laravel-schedule.timer)" ]
}

@test "app_up_setup enables PHP-FPM, nginx, the queue and the scheduler, restarts FPM and nginx on their settings, and waits for /up" {
  installed
  grep -qxF 'enable php8.5-fpm.service nginx.service laravel-queue.service laravel-schedule.service' "$STUB_TMP/systemctl.log"
  grep -qxF 'restart php8.5-fpm.service nginx.service' "$STUB_TMP/systemctl.log"
  grep -qxF 'start laravel-queue.service laravel-schedule.service' "$STUB_TMP/systemctl.log"
  grep -qF 'http://127.0.0.1:8000/up' "$STUB_TMP/curl.log"
  [ "$(line_of 'artisan optimize')" -lt "$(line_of 'systemctl restart php8.5-fpm.service')" ]
  [ -f "$(p /etc/systemd/system/vps-apps-host-app.timer)" ]
}

@test "app_up_setup fails when the app never answers on port 8000" {
  app_prepare
  : >"$STUB_TMP/curl_fail"
  VA_LARAVEL_WAIT=1
  run app_up_setup
  [ "$status" -ne 0 ]
}

# --- the polkit rule ----------------------------------------------------------------------------

@test "the polkit rule is written 0644 to /etc/polkit-1/rules.d, as shipped" {
  installed
  cmp "$RULE" "$APP_DIR/50-vps-apps-laravel.rules"
  [ "$(stat -c %a "$RULE")" = 644 ]
}

@test "the polkit rule, word for word: laravel may start, stop, restart, reload and try-restart laravel-queue.service, nothing else" {
  local r="$APP_DIR/50-vps-apps-laravel.rules"
  [ "$(grep -v '^//' "$r")" = "$(cat <<'JS'
polkit.addRule(function (action, subject) {
  var verbs = ["start", "stop", "restart", "reload", "try-restart"];
  if (action.id === "org.freedesktop.systemd1.manage-units" && subject.user === "laravel" &&
      action.lookup("unit") === "laravel-queue.service" && verbs.indexOf(action.lookup("verb")) >= 0) {
    return polkit.Result.YES;
  }
});
JS
)" ]
  grep -v '^//' "$r" | refute_grep -qE '\blet\b|\bconst\b|=>|`'
}

@test "the polkit rule, run in a JavaScript engine, says yes only to laravel's start, stop, restart, reload and try-restart of its queue" {
  local node
  node="$(real_tool node)" || skip "node is not installed"
  run "$node" - "$APP_DIR/50-vps-apps-laravel.rules" <<'JS'
const fs = require('fs');
const vm = require('vm');
const rules = [];
const polkit = { Result: { YES: 'yes', NO: 'no', AUTH_ADMIN: 'auth_admin' }, addRule: (f) => rules.push(f), log: () => {} };
vm.runInNewContext(fs.readFileSync(process.argv[2], 'utf8'), { polkit });
const decide = (id, user, unit, verb) => {
  const action = { id, lookup: (k) => ({ unit, verb })[k] };
  const subject = { user, isInGroup: () => false };
  for (const rule of rules) {
    const r = rule(action, subject);
    if (r !== undefined && r !== null) return r;
  }
  return 'default';
};
const M = 'org.freedesktop.systemd1.manage-units';
const Q = 'laravel-queue.service';
const out = [];
for (const verb of ['start', 'stop', 'restart', 'reload', 'try-restart']) out.push(['yes', M, 'laravel', Q, verb]);
for (const verb of ['reload-or-restart', 'kill', 'reset-failed', 'set-property', undefined]) out.push(['default', M, 'laravel', Q, verb]);
for (const unit of ['php8.5-fpm.service', 'nginx.service', 'laravel-schedule.service', 'laravel-schedule.timer', 'ssh.service', 'app.service', undefined]) out.push(['default', M, 'laravel', unit, 'restart']);
for (const user of ['root', 'www-data', 'python', 'laravelx', '']) out.push(['default', M, user, Q, 'restart']);
for (const id of ['org.freedesktop.systemd1.manage-unit-files', 'org.freedesktop.systemd1.reload-daemon', 'org.freedesktop.login1.reboot']) out.push(['default', id, 'laravel', Q, 'restart']);
let bad = 0;
for (const [want, id, user, unit, verb] of out) {
  const got = decide(id, user, unit, verb);
  if (got !== want) { bad++; console.log(`${id} ${user} ${unit} ${verb}: ${got}, not ${want}`); }
}
console.log(`${out.length} cases, ${bad} wrong`);
process.exit(bad ? 1 : 0);
JS
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *" 0 wrong"* ]]
}

# --- the guide ----------------------------------------------------------------------------------

# The deploy guide's commands, word for word in the login message, the README and the smoke test
# (there with its own repository). The first deploy copies the repository over ~/app in place, so
# ~/app, public and nginx's grants on them stay, and so does .env.
FIRST='cd && rm -rf ~/new && git clone <your repository> ~/new && rsync -a --delete --exclude /.env --exclude /database/database.sqlite ~/new/ ~/app/ && rm -rf ~/new'
UPDATE='cd ~/app && git pull && composer install --no-dev --optimize-autoloader && php artisan migrate --force && php artisan optimize && npm ci && npm run build && php artisan queue:restart'
BUILD='cd ~/app && composer install --no-dev --optimize-autoloader && php artisan migrate --force && php artisan optimize && npm ci && npm run build && php artisan queue:restart'

# guide_has <file>: the short deploy guide, in the login message and the README alike.
guide_has() {
  local s text
  text="$(sed 's/&lt;/</g; s/&gt;/>/g; s/&amp;/\&/g' "$1")"
  for s in "$FIRST" "$UPDATE" "$BUILD" '/home/laravel/app' 'su - laravel' 'trustProxies' \
    'ssh-keygen -t ed25519' '~/.ssh/id_ed25519.pub' 'read-only deploy key' 'rc domain add' \
    'journalctl -u laravel-queue' 'rc logs' 'storage/logs/laravel.log' 'laravel-nginx-access'; do
    grep -qF -- "$s" <<<"$text" || { echo "missing in $1: $s"; return 1; }
  done
  for s in 'sudo systemctl' 'zero downtime' 'zero-downtime' 'rm -rf ~/app' 'chmod -R 777' 'APP_DEBUG=true'; do
    refute_grep -qiF -- "$s" <<<"$text" || { echo "$1 says: $s"; return 1; }
  done
}

@test "the README's laravel section carries the guide" {
  sed -n '/^### laravel$/,/^### /p' "$ROOT_DIR/README.md" >"$BATS_TEST_TMPDIR/readme"
  [ -s "$BATS_TEST_TMPDIR/readme" ]
  guide_has "$BATS_TEST_TMPDIR/readme"
}

@test "the README says deploys that switch a current link between releases are not supported" {
  sed -n '/^### laravel$/,/^### /p' "$ROOT_DIR/README.md" >"$BATS_TEST_TMPDIR/readme"
  grep -qF 'a `current` symlink' "$BATS_TEST_TMPDIR/readme"
  grep -qF 'are not supported' "$BATS_TEST_TMPDIR/readme"
}

@test "the login message carries the same guide, the trustProxies line and the server's recorded PHP line" {
  mkdir -p "$ETC" "$DATA"
  printf 'APP=laravel\nMODE=\nVA_HOST=lv.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  printf 'PHP_VERSION=8.6\nNODE_MAJOR=26\n' >"$DATA/.env"
  "$ROOT_DIR/base/files/99-vps-apps-motd" >"$BATS_TEST_TMPDIR/motd"
  guide_has "$BATS_TEST_TMPDIR/motd"
  grep -qF "\$middleware->trustProxies(at: '*');" "$BATS_TEST_TMPDIR/motd"
  grep -qF 'PHP-FPM runs PHP 8.6' "$BATS_TEST_TMPDIR/motd"
  refute_grep -qF 'PHP 8.5' "$BATS_TEST_TMPDIR/motd"
  refute_grep -q 'password you set' "$BATS_TEST_TMPDIR/motd"
  # A recorded value that is not a PHP line is not printed.
  printf 'PHP_VERSION=$(id)\n' >"$DATA/.env"
  "$ROOT_DIR/base/files/99-vps-apps-motd" >"$BATS_TEST_TMPDIR/motd"
  refute_grep -qF '$(id)' "$BATS_TEST_TMPDIR/motd"
  grep -qF 'PHP-FPM runs PHP,' "$BATS_TEST_TMPDIR/motd"
}

@test "the smoke test runs the guide's own commands as laravel, with its own repository" {
  local smoke="$ROOT_DIR/tests/e2e/vps-smoke.sh"
  # shellcheck disable=SC2088 # the literal ~ of the command laravel runs
  local repo='~/e2e.git'
  grep -qF -- "${FIRST//<your repository>/$repo} && $BUILD" "$smoke"
  grep -qF -- "$UPDATE" "$smoke"
}

# --- exposure -----------------------------------------------------------------------------------

@test "app_compose_files names no compose file, and app_create_admin does nothing" {
  run app_compose_files
  [ "$status" -eq 0 ] && [ -z "$output" ]
  app_create_admin "$BATS_TEST_TMPDIR/password"
  [ ! -s "$CALLS" ]
}

@test "app_expose opens 8000 to the web network only, puts the site in app mode, and proxies the name to the gateway" {
  installed
  app_expose
  [ -f "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = app ]
  grep -qxF 'PORT=8000' "$ETC/host-app"
  grep -qxF '    iifname "br-0123456789ab" ip saddr 172.18.0.0/16 tcp dport 8000 accept' "$ETC/vps-apps.nft"
  refute_grep -q 8000 "$ETC/open-ports"
  grep -qxF 'lv.example.com {' "$ETC/caddy/Caddyfile"
  grep -qxF $'\treverse_proxy 172.18.0.1:8000' "$ETC/caddy/Caddyfile"
}

@test "app_expose refuses while the app does not answer, or when laravel gained a password, and changes nothing" {
  installed
  : >"$STUB_TMP/curl_fail"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$ETC/host-app" ] && [ ! -e "$DATA/exposed" ]
  rm "$STUB_TMP/curl_fail"
  printf 'laravel:$6$salt$hash:20000::::::\n' >"$STUB_TMP/shadow_laravel"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$ETC/host-app" ]
}

@test "a failed firewall apply in app_expose takes the rule out, drops the marker and shows the failed page" {
  installed
  : >"$STUB_TMP/fail_nft_load"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$ETC/host-app" ] && [ ! -e "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = failed ]
}

@test "app_domain_added serves the app on every recorded domain too" {
  installed
  app_expose
  printf 'shop.example.org\n' >"$ETC/domains"
  app_domain_added shop.example.org
  grep -qxF 'lv.example.com, shop.example.org {' "$ETC/caddy/Caddyfile"
}

# loaded_rules: what nft list chain answers for the input chain once the app is exposed.
loaded_rules() {
  nft() {
    if [ "$*" = "list chain inet vps_apps input" ]; then
      printf '%s\n' 'table inet vps_apps {' '	chain input {' \
        '		type filter hook input priority filter; policy drop;' \
        '		tcp dport { 22, 80, 443 } accept' \
        '		iifname "br-0123456789ab" ip saddr 172.18.0.0/16 tcp dport 8000 accept' \
        "$(cat "$STUB_TMP/extra_rule" 2>/dev/null)" '	}' '}'
    else
      command nft "$@"
    fi
  }
}

@test "app_ready_check needs Laravel's page and /up over HTTPS on the server's name, and 8000 closed from outside" {
  installed
  app_expose
  loaded_rules
  app_ready_check
  grep -qF -- '--resolve lv.example.com:443:127.0.0.1 https://lv.example.com/' "$STUB_TMP/curl.log"
  grep -qF -- '--resolve lv.example.com:443:127.0.0.1 https://lv.example.com/up' "$STUB_TMP/curl.log"
  printf 'something else' >"$STUB_TMP/page"
  run app_ready_check
  [ "$status" -ne 0 ]
  printf '<title>Laravel</title>\n' >"$STUB_TMP/page"
  run app_ready_check
  [ "$status" -ne 0 ]
  rm "$STUB_TMP/page"
  printf '		tcp dport 8000 accept\n' >"$STUB_TMP/extra_rule"
  run app_ready_check
  [ "$status" -ne 0 ]
}

@test "app_restart_check takes any answer of the customer's own app, and no answer or a 5xx is a failure" {
  curl() { cat "$STUB_TMP/code"; }
  printf 404 >"$STUB_TMP/code"
  app_restart_check
  printf 502 >"$STUB_TMP/code"
  run app_restart_check
  [ "$status" -ne 0 ]
}

# --- rc -----------------------------------------------------------------------------------------

@test "app_restart restarts PHP-FPM, nginx and the queue worker, and says where to look when one does not start" {
  installed
  : >"$CALLS"
  app_restart
  [ "$(grep -E '^(nginx|systemctl restart) ' "$CALLS")" = "$(printf '%s\n' 'nginx -t -q' \
    'systemctl restart php8.5-fpm.service nginx.service laravel-queue.service')" ]
  systemctl() { return 1; }
  run app_restart
  [ "$status" -ne 0 ]
  [[ "$output" == *"rc status"* ]]
}

@test "app_restart restarts nothing while nginx's settings fail nginx -t, and says what nginx found" {
  installed
  touch "$STUB_TMP/nginx_t_fail"
  : >"$CALLS"
  run app_restart
  [ "$status" -ne 0 ]
  [[ "$output" == *'"client_max_body_size" directive is duplicate in /etc/nginx/vps-apps-laravel.d/uploads.conf:1'* ]]
  [[ "$output" == *"nothing was restarted"* ]]
  grep -qxF 'nginx -t -q' "$CALLS"
  refute_grep -q '^systemctl' "$CALLS"
}

@test "app_logs shows the app's log file as laravel, without what would drive root's terminal; queue shows the units' journal" {
  installed
  printf 'line one\n\e]0;owned\a\e[2Jline two\r\n' >"$HOME_DIR/app/storage/logs/laravel.log"
  : >"$CALLS"
  run app_logs
  [ "$status" -eq 0 ]
  grep -qE "^setsid runuser -u laravel -- env -i .* tail -n 200 -F $HOME_DIR/app/storage/logs/laravel.log\$" "$CALLS"
  [[ "$output" == *"line one"* ]] && [[ "$output" == *"line two"* ]]
  [[ "$output" != *$'\e'* ]] && [[ "$output" != *$'\a'* ]] && [[ "$output" != *$'\r'* ]]
  : >"$CALLS"
  app_logs queue
  grep -qxF 'journalctl -u laravel-queue.service -u laravel-schedule.service -n 200 -f' "$CALLS"
  run app_logs other
  [ "$status" -eq 2 ]
  run app_logs queue more
  [ "$status" -eq 2 ]
}

@test "app_status shows PHP's, Laravel's, Composer's and Node.js's versions and the four services, reading the app as laravel" {
  installed
  : >"$CALLS"
  run app_status
  [ "$status" -eq 0 ]
  [[ "$output" == *"PHP 8.5.14, Laravel 13.49.0, Composer $VA_LARAVEL_COMPOSER_VERSION, Node.js v26.15.1"* ]]
  grep -qE '^runuser -u laravel -- env -i .*Application\.php' "$CALLS"
  refute_grep -q "php artisan" "$CALLS"
  grep -qxF 'systemctl --no-pager --lines=0 status php8.5-fpm.service nginx.service laravel-queue.service laravel-schedule.service' "$CALLS"
  [[ "$output" != *"nginx cannot read"* ]]
  # A version that is not digits and dots is not printed.
  printf "<?php\n    const VERSION = '13.1.0\e]0;x\a';\n" >"$HOME_DIR/app/vendor/laravel/framework/src/Illuminate/Foundation/Application.php"
  run app_status
  [[ "$output" != *$'\e'* ]]
  [[ "$output" == *"Laravel not installed in /home/laravel/app"* ]]
}

@test "app_status says when nginx cannot read ~/app/public, and how to give it access again" {
  installed
  : >"$STUB_TMP/www_denied"
  run app_status
  [ "$status" -eq 0 ]
  [[ "$output" == *"nginx cannot read /home/laravel/app/public: run laravel-nginx-access as laravel"* ]]
}

@test "every command laravel runs for root is in a session of its own, the log follow too" {
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  installed
  app_status >/dev/null
  printf 'a line\n' >"$HOME_DIR/app/storage/logs/laravel.log"
  app_logs >/dev/null
  local runs sessions
  runs="$(grep -c '^runuser -u laravel ' "$CALLS")"
  sessions="$(grep -cE '^setsid (-w )?runuser -u laravel ' "$CALLS")"
  [ "$runs" -ge 6 ]
  [ "$runs" = "$sessions" ] || { echo "runuser $runs, under setsid $sessions"; return 1; }
  # In the code, every runuser is under setsid: none ever gets root's terminal.
  [ "$(grep -v '^[[:space:]]*#' "$APP_DIR/app.sh" | grep -E '(^|[^-])runuser ' | grep -vcE 'setsid (-w )?runuser ')" = 0 ]
}

@test "Ctrl-C on rc logs stops laravel's tail, which runs in a session of its own" {
  installed
  printf 'a line\n' >"$HOME_DIR/app/storage/logs/laravel.log"
  # The tail keeps following, as the real one does, and says its process id.
  : >"$STUB_TMP/tail_follow"
  # Ctrl-C: SIGINT to the process group of the terminal's job, which laravel's tail, in its own
  # session, is not in.
  run timeout -s INT 3 bash -c '. "$1"; . "$2"; app_logs' sh "$ROOT_DIR/lib/common.sh" "$APP_DIR/app.sh"
  [ -s "$STUB_TMP/tail_pid" ] || { echo "the tail never ran: $output"; return 1; }
  local pid i
  pid="$(cat "$STUB_TMP/tail_pid")"
  for i in $(seq 1 30); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "$pid" 2>/dev/null; then kill "$pid"; echo "the tail outlived Ctrl-C"; return 1; fi
}

@test "app_self_update upgrades PHP, php-common, PCRE2 and Node.js within their line, and restarts the worker and scheduler on a new PHP" {
  installed
  app_expose
  tree_sum "$HOME_DIR" >"$BATS_TEST_TMPDIR/home.before"
  # The upgrade brings PHP 8.5.15.
  apt-get() {
    printf 'apt-get %s\n' "$*" >>"$CALLS"
    [[ "$*" != *--only-upgrade* ]] || echo 8.5.15 >"$STUB_TMP/php_version"
  }
  : >"$CALLS"
  run app_self_update
  [[ "$output" == *"PHP 8.5.14 -> 8.5.15"* ]]
  [ "$status" -eq 0 ]
  grep -qxF "apt-get -o DPkg::Lock::Timeout=600 -y install --only-upgrade $(laravel_php_packages 8.5) php-common libpcre2-8-0 nodejs" "$CALLS"
  grep -qxF 'systemctl try-restart laravel-queue.service laravel-schedule.service' "$CALLS"
  tree_sum "$HOME_DIR" | diff - "$BATS_TEST_TMPDIR/home.before"
  refute_grep -qE '^(composer|npm|php artisan) ' "$CALLS"
}

@test "app_self_update names only the PCRE2 libraries dpkg has installed, so apt skips none of them aloud" {
  installed
  printf '%s\n' 'installed libpcre2-8-0' 'installed libpcre2-posix3' 'config-files libpcre2-16-0' 'not-installed libpcre2-32-0' \
    'installed libpcre2-8-0' >"$STUB_TMP/pcre2_status"
  : >"$CALLS"
  app_self_update >/dev/null
  grep -qxF "dpkg-query -W -f=\${db:Status-Status} \${Package}\\n libpcre2-*" "$CALLS"
  grep -qxF "apt-get -o DPkg::Lock::Timeout=600 -y install --only-upgrade $(laravel_php_packages 8.5) php-common libpcre2-8-0 libpcre2-posix3 nodejs" "$CALLS"
  refute_grep -qF 'libpcre2-*' <(grep '^apt-get' "$CALLS")
  # None installed (dpkg answering nothing): no PCRE2 name at all.
  : >"$STUB_TMP/pcre2_status"
  : >"$CALLS"
  app_self_update >/dev/null
  grep -qxF "apt-get -o DPkg::Lock::Timeout=600 -y install --only-upgrade $(laravel_php_packages 8.5) php-common nodejs" "$CALLS"
}

@test "the real dpkg-query lists the installed PCRE2 libraries the way app_self_update reads them, when dpkg is there" {
  local dq
  dq="$(real_tool dpkg-query)" || skip "dpkg-query is not installed"
  rm -f "$BIN/dpkg-query"
  "$dq" -W -f='${db:Status-Status} ${Package}\n' 'libpcre2-8-0' >/dev/null 2>&1 || skip "dpkg knows no libpcre2-8-0 here"
  run laravel_pcre2_installed
  [ "$status" -eq 0 ]
  [[ "$output" == *libpcre2-8-0* ]]
  refute_grep -qvE '^libpcre2-[a-z0-9.+-]+$' <<<"$output"
}

@test "app_self_update with everything current changes nothing and says so" {
  installed
  : >"$CALLS"
  run app_self_update
  [ "$status" -eq 0 ]
  [[ "$output" == *"PHP 8.5.14, Node.js v26.15.1 and Composer $VA_LARAVEL_COMPOSER_VERSION are up to date"* ]]
  refute_grep -q 'try-restart' "$CALLS"
}

@test "app_self_update moves Composer to the pinned version, and keeps the old one when the download does not match" {
  installed
  printf '#!/bin/sh\necho "Composer version 2.10.0 2026-01-01 00:00:00"\n' >"$(p /usr/local/bin/composer)"
  run app_self_update
  [ "$status" -eq 0 ]
  [[ "$output" == *"Composer 2.10.0 -> $VA_LARAVEL_COMPOSER_VERSION"* ]]
  printf '#!/bin/sh\necho "Composer version 2.10.0 2026-01-01 00:00:00"\n' >"$(p /usr/local/bin/composer)"
  VA_LARAVEL_COMPOSER_SHA256="$PINNED_SHA"
  run app_self_update
  [ "$status" -ne 0 ]
  [ "$(laravel_composer_version)" = 2.10.0 ]
}

@test "app_update_host writes the apt files, nginx, PHP-FPM, the units and the rule again, sets nginx's grants, and syncs the host app" {
  installed
  app_expose
  tree_sum "$HOME_DIR" >"$BATS_TEST_TMPDIR/home.before"
  rm "$RULE" "$(p /etc/apt/preferences.d/sury-php)" "$(p /etc/apt/preferences.d/nodesource)" "$(p /usr/local/bin/laravel-nginx-access)"
  : >"$CALLS"
  : >"$STUB_TMP/setfacl.log"
  app_update_host
  cmp "$RULE" "$APP_DIR/50-vps-apps-laravel.rules"
  [ -f "$(p /usr/local/bin/laravel-nginx-access)" ] && [ -f "$(p /etc/apt/preferences.d/sury-php)" ] && [ -f "$(p /etc/apt/preferences.d/nodesource)" ]
  grep -qxF 'setfacl -m u:www-data:x .' "$STUB_TMP/setfacl.log"
  grep -q 'network inspect web' "$STUB_TMP/docker.log"
  # The same settings as before: nothing is restarted or reloaded.
  refute_grep -qE '^systemctl (try-restart|restart|try-reload-or-restart|reload)' "$CALLS"
  tree_sum "$HOME_DIR" | diff - "$BATS_TEST_TMPDIR/home.before"
}

@test "app_update_host restarts or reloads what changed: PHP-FPM, nginx, the queue worker, the scheduler" {
  installed
  app_expose
  sed -i '/^opcache.revalidate_freq/d' "$INI"
  printf 'server {}\n' >"$SITE"
  sed -i '/^LockPersonality=yes$/d' "$QUEUE"
  sed -i '/^LockPersonality=yes$/d' "$SCHED"
  ln -s /etc/nginx/sites-available/default "$(p /etc/nginx/sites-enabled/default)"
  : >"$CALLS"
  run app_update_host
  [ "$status" -eq 0 ]
  grep -qxF 'systemctl try-restart php8.5-fpm.service' "$CALLS"
  grep -qxF 'systemctl try-reload-or-restart nginx.service' "$CALLS"
  grep -qxF 'systemctl try-restart laravel-queue.service' "$CALLS"
  grep -qxF 'systemctl try-restart laravel-schedule.service' "$CALLS"
  [ ! -L "$(p /etc/nginx/sites-enabled/default)" ]
  [ "$(line_of 'daemon-reload')" -lt "$(line_of 'try-restart laravel-queue.service')" ]
}

@test "a changed drop-in for PHP-FPM restarts it in rc update, after systemd has read it again" {
  installed
  app_expose
  sed -i '/^LockPersonality=yes$/d' "$(p /etc/systemd/system/php8.5-fpm.service.d/vps-apps.conf)"
  : >"$CALLS"
  run app_update_host
  [ "$status" -eq 0 ]
  grep -qxF 'LockPersonality=yes' "$(p /etc/systemd/system/php8.5-fpm.service.d/vps-apps.conf)"
  grep -qxF 'systemctl try-restart php8.5-fpm.service' "$CALLS"
  [ "$(line_of 'daemon-reload')" -lt "$(line_of 'try-restart php8.5-fpm.service')" ]
  refute_grep -qF 'try-reload-or-restart nginx.service' "$CALLS"
}

@test "a key sync or an ACL grant that fails in rc update is reported and does not stop the update" {
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  installed
  app_expose
  rm -rf "$HOME_DIR/.ssh"
  mkdir -p "$BATS_TEST_TMPDIR/elsewhere"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$HOME_DIR/.ssh"
  mv "$HOME_DIR/app/public" "$HOME_DIR/app/public.real"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$HOME_DIR/app/public"
  run app_update_host
  [ "$status" -eq 0 ]
  [[ "$output" == *"root's SSH keys were not synced to laravel"* ]]
  [[ "$output" == *"nginx's access to /home/laravel/app/public was not set"* ]]
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/elsewhere")" ]
}

# --- the whole install, twice -------------------------------------------------------------------

@test "a second run of every hook changes no file, makes no second user, downloads nothing and makes no second app" {
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  installed
  app_expose
  (cd "$VPS_APPS_ROOT" && tree_sum . | grep -v '/var/log/') >"$BATS_TEST_TMPDIR/first"
  : >"$CALLS"
  : >"$STUB_TMP/curl.log"
  installed
  app_expose
  (cd "$VPS_APPS_ROOT" && tree_sum . | grep -v '/var/log/') | diff - "$BATS_TEST_TMPDIR/first"
  refute_grep -q '^useradd' "$CALLS"
  refute_grep -q '^composer create-project' "$CALLS"
  refute_grep -qF "$VA_LARAVEL_COMPOSER_URL" "$STUB_TMP/curl.log"
}
