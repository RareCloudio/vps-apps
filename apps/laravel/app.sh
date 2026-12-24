#!/usr/bin/env bash
# The "laravel" app: a PHP server for the customer's own Laravel app. PHP 8.5 from the signed
# packages.sury.org repository, PHP-FPM behind Ubuntu's nginx on port 8000, Composer at one pinned
# version checked against a pinned sha256, Node.js from NodeSource for the Vite asset build, and a
# fresh Laravel app in /home/laravel/app run as the user laravel, with its queue worker and scheduler
# as hardened system units; the HTTPS proxy in front of it. Sourced by install.sh and by rc, never
# executed. It implements the hook contract described in apps/docker/app.sh.
#
# It runs on the host, not in a container: the customer deploys with git pull, composer install and
# php artisan, the way a Laravel server is run everywhere. The proxy reaches nginx on the web
# network's gateway, and the firewall lets only that network in on port 8000 (lib/host-app.sh): 8000
# is never open to the internet.
#
# PHP: the source /etc/apt/sources.list.d/sury-php.sources, signed by the key shipped here (sury.asc,
# its fingerprint in VA_LARAVEL_SURY_FPR, checked by the tests) in /etc/apt/keyrings, and a pin in
# /etc/apt/preferences.d/sury-php that takes from that repository only PHP 8.5's packages and those
# they need a newer version of than Ubuntu has (php-common, and every PCRE2 library, libpcre2-*, so
# they stay of one release), and nothing else. A future sury build that needs another library newer
# than Ubuntu's makes its upgrade fail (rc update) or wait (the automatic updates) until the pin names
# that library too. The PHP line is recorded once, in the app's .env (PHP_VERSION): newer code never
# moves a server to another line. /etc/apt/apt.conf.d/52vps-apps-sury-php adds sury's origin
# (deb.sury.org, its Release file's Origin) to the automatic security updates, so the pinned packages
# update as Ubuntu's do; the pin keeps them from taking anything else from it. rc update upgrades them
# too. OPcache is on, and checks a changed file every 2 seconds, so a deploy needs no restart.
#
# nginx: Ubuntu's, its default site removed, one site of ours on 0.0.0.0:8000 whose root is
# /home/laravel/app/public: it serves the files there, never a dotfile, and hands every other request
# to public/index.php, the only PHP file that runs (by $document_root: nginx needs no access to ~/app
# for PHP). Settings of the customer's own go in /etc/nginx/vps-apps-laravel.d/*.conf, which the site
# includes and rc update never writes. PHP-FPM runs one pool, as laravel, on a socket only nginx
# (www-data) may use; its service is hardened by a drop-in. All of it is root's: laravel cannot change
# it.
#
# What nginx may read: laravel's home carries POSIX ACLs that laravel sets itself (laravel_acl_home,
# and /usr/local/bin/laravel-nginx-access, a helper of root's that laravel runs): www-data may pass
# through /home/laravel and /home/laravel/app, read /home/laravel/app/public and
# /home/laravel/app/storage/app/public (the target of php artisan storage:link), and nothing else: a
# default ACL on the home denies www-data every file and directory made under it, .env, the database
# and the code included, whatever their mode. A directory made in public later inherits the grant. A
# new ~/app has none of it, so nginx serves none of its public files (PHP still runs) until laravel
# runs laravel-nginx-access; rc update runs it too, and rc status says when it is needed.
#
# Composer: /usr/local/bin/composer (root's, 0755), the composer.phar of VA_LARAVEL_COMPOSER_VERSION,
# refused unless its sha256 is the pinned one and it says that version. rc update moves it to the
# version this code pins.
#
# Node.js: from NodeSource (lib/nodesource.sh) on VA_LARAVEL_NODE_MAJOR, the nodejs app's major,
# recorded once in the app's .env (NODE_MAJOR); only for npm ci and npm run build.
#
# The starter: composer create-project laravel/laravel at VA_LARAVEL_SKELETON, run by laravel in its
# home, with SQLite, an APP_KEY, APP_ENV=production, APP_DEBUG=false, APP_URL on the server's name,
# the session cookie sent over HTTPS only, the proxy trusted for its X-Forwarded-* headers
# (bootstrap/app.php: trustProxies(at: '*'), as the proxy is the only peer that can reach port 8000),
# the assets built, the migrations run and the caches made (php artisan optimize): Laravel's own
# welcome page. Made only when /home/laravel/app is not there: from then on it is the customer's, and
# rc update never touches it.
#
# laravel-queue.service runs php artisan queue:work as laravel, restarted when it stops (queue:work
# stops by itself every hour, and on php artisan queue:restart, so a deploy reaches it);
# laravel-schedule.service runs php artisan schedule:work, which starts php artisan schedule:run every
# minute without waiting for the last one (as cron does), so a long task never holds up the next
# minute's, and a deploy reaches it at the next minute. Both are restarted when they stop and
# hardened as the python app's unit is, but share the system's /tmp with PHP-FPM.
# /etc/polkit-1/rules.d/50-vps-apps-laravel.rules lets laravel start, stop, restart, reload and
# try-restart laravel-queue.service, and nothing else. laravel is a regular user (uid from 1000), so
# journald writes both units' output to a journal file it may read: journalctl -u laravel-queue as
# laravel, rc logs queue as root.
#
# The user laravel: a regular user with its own group, a home in /home/laravel, bash, its password
# locked, no sudo and no group with rights over the server; app_prepare and app_expose refuse a user
# that does not look like that (host_user_safe). Root never writes in laravel's home and runs no chown
# or chmod there (lib/host-user.sh): laravel runs everything there itself. Root's SSH keys reach
# laravel in a block of its own authorized_keys (host_user_keys_setup).
#
# What app_prepare keeps under /opt/vps-apps-data/laravel: .env (PHP_VERSION and NODE_MAJOR, made
# once, 0644) and the exposed marker.

VA_APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# What this app calls that bin/rc does not load: apt_safe (lib/apt.sh), the host app's plumbing, the
# user laravel's helpers and NodeSource's apt source. install.sh loads lib/apt.sh too; loading it
# again changes nothing.
# shellcheck source=lib/apt.sh
. "$VA_APP_DIR/../../lib/apt.sh"
# shellcheck source=lib/host-app.sh
. "$VA_APP_DIR/../../lib/host-app.sh"
# shellcheck source=lib/host-user.sh
. "$VA_APP_DIR/../../lib/host-user.sh"
# shellcheck source=lib/nodesource.sh
. "$VA_APP_DIR/../../lib/nodesource.sh"
# The PHP line a new server gets.
VA_LARAVEL_PHP=8.5
# The PHP extensions installed, as php<line>-<name>. OPcache is built into PHP 8.5.
VA_LARAVEL_PHP_EXTENSIONS="fpm cli common mbstring xml curl zip intl bcmath gd sqlite3 mysql pgsql redis"
# packages.sury.org's signing key (sury.asc): tests/app_laravel.bats checks the file against it.
# shellcheck disable=SC2034 # read by the tests
VA_LARAVEL_SURY_FPR=15058500A0235D97F5D10063B188E2B695BD4743
# The Node.js major a new server gets: the nodejs app's (tests/app_laravel.bats checks they agree).
VA_LARAVEL_NODE_MAJOR=26
# Composer, at this exact version, and the sha256 of its composer.phar: the same on getcomposer.org
# (its .sha256sum) and in GitHub's own digest of the release asset.
VA_LARAVEL_COMPOSER_VERSION=2.11.4
VA_LARAVEL_COMPOSER_SHA256=564e8ef1c09f08d3e3244b652e61379ee5153a8ea014debce0490ac9f81ec8de
VA_LARAVEL_COMPOSER_URL=https://getcomposer.org/download
# The Laravel starter: one exact release of the skeleton, bumped on purpose (laravel_make_starter's
# edit of bootstrap/app.php expects its file).
VA_LARAVEL_SKELETON='laravel/laravel:13.11.0'
# The port nginx listens on, every address; the proxy and the firewall rule use it.
VA_LARAVEL_PORT=8000

app_data_dir() {
  p /opt/vps-apps-data/laravel
}

# app_compose_files: none. The app runs on the host, so rc skips compose for it (bin/rc).
app_compose_files() {
  :
}

# laravel_recorded <key> <default> <pattern>: the value of <key> in the app's .env; <default> before
# the .env exists. Fails when the .env holds no value matching <pattern>.
laravel_recorded() {
  local env value
  env="$(app_data_dir)/.env"
  if [ ! -f "$env" ]; then
    printf '%s\n' "$2"
    return 0
  fi
  value="$(sed -n "s/^$1=//p" "$env" | tail -n 1)"
  if ! [[ "$value" =~ $3 ]]; then
    echo "laravel: $env has no $1" >&2
    return 1
  fi
  printf '%s\n' "$value"
}

# laravel_php: the server's PHP line ("8.5"), as recorded.
laravel_php() {
  laravel_recorded PHP_VERSION "$VA_LARAVEL_PHP" '^[5-9]\.[0-9]$'
}

# laravel_node_major: the server's Node.js major, as recorded.
laravel_node_major() {
  laravel_recorded NODE_MAJOR "$VA_LARAVEL_NODE_MAJOR" '^[1-9][0-9]{0,2}$'
}

# laravel_php_packages <line>: the PHP packages, one line.
laravel_php_packages() {
  local x out=""
  for x in $VA_LARAVEL_PHP_EXTENSIONS; do
    out="$out php$1-$x"
  done
  printf '%s\n' "${out# }"
}

# laravel_write_apt <line>: sury's key, its source, the pin to that line's packages and sury's origin
# for the automatic updates. Writing the same content again changes nothing.
laravel_write_apt() {
  local keyrings sources prefs confd arch
  keyrings="$(p /etc/apt/keyrings)"
  sources="$(p /etc/apt/sources.list.d)"
  prefs="$(p /etc/apt/preferences.d)"
  confd="$(p /etc/apt/apt.conf.d)"
  mkdir -p "$keyrings" "$sources" "$prefs" "$confd" || return 1
  arch="$(dpkg --print-architecture)" || return 1
  write_atomic "$keyrings/sury-php.asc" 0644 <"$VA_APP_DIR/sury.asc" || return 1
  printf 'Types: deb\nURIs: https://packages.sury.org/php/\nSuites: noble\nComponents: main\nArchitectures: %s\nSigned-By: /etc/apt/keyrings/sury-php.asc\n' \
    "$arch" | write_atomic "$sources/sury-php.sources" 0644 || return 1
  # The line's packages, and those PHP 8.5 needs newer than Ubuntu's (php-common, and PCRE2: sury
  # builds PHP against 10.47 or later, Ubuntu 24.04 has 10.42; all of its libraries, so none is left
  # of another release), 600; everything else in that repository (other PHP lines, its own builds of
  # Ubuntu's libraries) -1, never installed. A record that names a package wins over the one for every
  # package (tests/app_laravel.bats asks apt and unattended-upgrade themselves).
  printf 'Package: php%s php%s-* php-common libpcre2-*\nPin: origin packages.sury.org\nPin-Priority: 600\n\nPackage: *\nPin: origin packages.sury.org\nPin-Priority: -1\n' \
    "$1" "$1" | write_atomic "$prefs/sury-php" 0644 || return 1
  # The automatic security updates (base/10-packages.sh) take sury's origin too; the pin above decides
  # which of its packages.
  write_atomic "$confd/52vps-apps-sury-php" 0644 <<'EOF'
// Managed by vps-apps (rc update writes it again): the automatic updates take PHP from
// packages.sury.org too; /etc/apt/preferences.d/sury-php decides which of its packages.
Unattended-Upgrade::Origins-Pattern {
	"origin=deb.sury.org,codename=${distro_codename}";
};
EOF
}

# laravel_php_version <line>: the version of the installed php<line> ("8.5.14"), empty when there is
# none or it is not of that line.
laravel_php_version() {
  local v
  v="$("php$1" -r 'echo PHP_VERSION;' 2>/dev/null)" || return 0
  [[ "$v" =~ ^${1//./\\.}\.[0-9]+$ ]] && printf '%s\n' "$v"
  return 0
}

# laravel_check_php <line>: php<line> is installed, of that line.
laravel_check_php() {
  if [ -z "$(laravel_php_version "$1")" ]; then
    echo "laravel: php$1 is not installed, or not PHP $1" >&2
    return 1
  fi
}

# laravel_composer_version: the version of the installed Composer, empty when there is none.
laravel_composer_version() {
  local out
  out="$(cd / && COMPOSER_ALLOW_SUPERUSER=1 "$(p /usr/local/bin/composer)" --no-interaction --no-plugins --version 2>/dev/null 9>&-)" || return 0
  [[ "$out" =~ ^Composer\ version\ ([0-9]+\.[0-9]+\.[0-9]+)( |$) ]] && printf '%s\n' "${BASH_REMATCH[1]}"
  return 0
}

# laravel_install_composer: Composer at VA_LARAVEL_COMPOSER_VERSION, unless it is that already. The
# composer.phar is downloaded over HTTPS only, and refused unless its sha256 is the pinned one and it
# says the pinned version; only then is /usr/local/bin/composer replaced. The firewall lock (fd 9) is
# never handed to curl or PHP.
laravel_install_composer() {
  local tmp out dir
  [ "$(laravel_composer_version)" != "$VA_LARAVEL_COMPOSER_VERSION" ] || return 0
  tmp="$(mktemp -d)" || return 1
  if ! curl -fsSL --proto =https --tlsv1.2 --retry 3 --max-time 300 -o "$tmp/composer.phar" \
    "$VA_LARAVEL_COMPOSER_URL/$VA_LARAVEL_COMPOSER_VERSION/composer.phar" 9>&-; then
    echo "laravel: cannot download Composer $VA_LARAVEL_COMPOSER_VERSION" >&2
    rm -rf "$tmp"
    return 1
  fi
  if ! printf '%s  %s\n' "$VA_LARAVEL_COMPOSER_SHA256" "$tmp/composer.phar" | sha256sum -c --status -; then
    echo "laravel: the Composer $VA_LARAVEL_COMPOSER_VERSION download does not match its pinned sha256, not installed" >&2
    rm -rf "$tmp"
    return 1
  fi
  out="$(cd "$tmp" && COMPOSER_ALLOW_SUPERUSER=1 php composer.phar --no-interaction --no-plugins --version 2>/dev/null 9>&-)" || out=""
  if ! [[ "$out" =~ ^Composer\ version\ ${VA_LARAVEL_COMPOSER_VERSION//./\\.}( |$) ]]; then
    echo "laravel: the Composer $VA_LARAVEL_COMPOSER_VERSION download does not say that version, not installed" >&2
    rm -rf "$tmp"
    return 1
  fi
  dir="$(p /usr/local/bin)"
  if ! mkdir -p "$dir" || ! write_atomic "$dir/composer" 0755 <"$tmp/composer.phar"; then
    echo "laravel: cannot install Composer in $dir" >&2
    rm -rf "$tmp"
    return 1
  fi
  rm -rf "$tmp"
}

# laravel_write_php <line>: PHP-FPM's one pool, as laravel, on a socket only nginx may use (Ubuntu's
# www pool removed), and our PHP settings for FPM: OPcache on, a changed file seen within 2 seconds,
# PHP's version not sent, uploads up to 64 MB (nginx takes the same).
laravel_write_php() {
  local fpm
  fpm="$(p "/etc/php/$1/fpm")"
  mkdir -p "$fpm/pool.d" "$fpm/conf.d" "$(p "/etc/systemd/system/php$1-fpm.service.d")" || return 1
  rm -f "$fpm/pool.d/www.conf" || return 1
  write_atomic "$fpm/pool.d/laravel.conf" 0644 <<EOF || return 1
; Managed by vps-apps (rc update writes it again): PHP-FPM's pool for your Laravel app, run as the
; user laravel. Only nginx (www-data) may use its socket.
[laravel]
user = laravel
group = laravel
listen = /run/php/php$1-fpm-laravel.sock
listen.owner = www-data
listen.group = www-data
listen.mode = 0660
pm = dynamic
pm.max_children = 8
pm.start_servers = 2
pm.min_spare_servers = 1
pm.max_spare_servers = 3
pm.max_requests = 500
security.limit_extensions = .php
catch_workers_output = yes
decorate_workers_output = no
EOF
  write_atomic "$fpm/conf.d/90-vps-apps.ini" 0644 <<'EOF'
; Managed by vps-apps (rc update writes it again): PHP-FPM's settings for your Laravel app.
expose_php = Off
opcache.enable = 1
opcache.validate_timestamps = 1
opcache.revalidate_freq = 2
upload_max_filesize = 64M
post_max_size = 64M
EOF
  # The python app's unit hardening that PHP-FPM's master (root, which starts the pool as laravel)
  # works with: /usr, /boot and /etc read-only, the other homes and /root hidden. /var (its sessions
  # and its log), /run (its socket) and /tmp stay writable, and /tmp the system's: the queue worker
  # and the scheduler share it.
  write_atomic "$(p "/etc/systemd/system/php$1-fpm.service.d/vps-apps.conf")" 0644 <<'EOF'
# Managed by vps-apps (rc update writes it again): PHP-FPM's service, hardened.
[Service]
NoNewPrivileges=yes
ProtectSystem=full
ProtectHome=tmpfs
BindPaths=/home/laravel
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
LockPersonality=yes
RestrictRealtime=yes
EOF
}

# laravel_write_nginx <line>: the one site, on 0.0.0.0:8000 (see the top of this file), the directory
# for the customer's own settings (made once, never written), and Ubuntu's default site out of
# sites-enabled.
laravel_write_nginx() {
  local d
  d="$(p /etc/nginx)"
  mkdir -p "$d/conf.d" "$d/vps-apps-laravel.d" || return 1
  rm -f "$d/sites-enabled/default" || return 1
  write_atomic "$d/conf.d/vps-apps-laravel.conf" 0644 <<EOF
# Managed by vps-apps (rc update writes it again): your Laravel app, /home/laravel/app/public, for the
# HTTPS proxy on port 8000. Files in public are served as they are; a dotfile never is; every other
# request goes to public/index.php, the only PHP file that runs. Settings of your own go in
# /etc/nginx/vps-apps-laravel.d/*.conf, which rc update never writes; the site includes them inside
# its server block, where they may set these three again.
charset utf-8;
server_tokens off;
client_max_body_size 64m;

server {
    listen 0.0.0.0:$VA_LARAVEL_PORT default_server;
    server_name _;
    root /home/laravel/app/public;
    index index.php;

    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;

    # The firewall lets only the proxy's network reach this port, so every peer is the proxy, which
    # sets X-Forwarded-For itself: the access log shows the visitor's address.
    set_real_ip_from 0.0.0.0/0;
    real_ip_header X-Forwarded-For;

    include /etc/nginx/vps-apps-laravel.d/*.conf;

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    location = /favicon.ico { access_log off; log_not_found off; }
    location = /robots.txt { access_log off; log_not_found off; }

    error_page 404 /index.php;

    location = /index.php {
        fastcgi_pass unix:/run/php/php$1-fpm-laravel.sock;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        include fastcgi_params;
        # The proxy sets X-Forwarded-For, -Proto and -Host itself, but passes a client's own
        # X-Forwarded-Port and X-Forwarded-Prefix on, and the app trusts the proxy's headers: dropped.
        fastcgi_param HTTP_X_FORWARDED_PORT "" if_not_empty;
        fastcgi_param HTTP_X_FORWARDED_PREFIX "" if_not_empty;
        fastcgi_hide_header X-Powered-By;
    }

    location ~ /\.(?!well-known/) {
        return 404;
    }

    location ~ \.php$ {
        return 404;
    }
}
EOF
}

# laravel_unit_hardening: the [Service] settings both units share with the python app's, but
# PrivateTmp: they share the system's /tmp with PHP-FPM, writable as /var/tmp is, which
# ProtectSystem=strict would make read-only.
laravel_unit_hardening() {
  cat <<'EOF'
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=/home/laravel /tmp /var/tmp
ProtectHome=tmpfs
BindPaths=/home/laravel
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
LockPersonality=yes
RestrictRealtime=yes
LimitCORE=0
LimitNOFILE=65536
EOF
}

# laravel_write_units <line>: laravel-queue.service and laravel-schedule.service.
laravel_write_units() {
  mkdir -p "$(p /etc/systemd/system)" || return 1
  {
    cat <<EOF
# Managed by vps-apps (rc update writes it again): your Laravel app's queue worker, run as the user
# laravel from /home/laravel/app. php artisan queue:restart (the deploy guide's last step) makes it
# start again on the new code. Its output goes to the journal: journalctl -u laravel-queue.
[Unit]
Description=Your Laravel app's queue worker (php artisan queue:work in /home/laravel/app)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=exec
User=laravel
Group=laravel
WorkingDirectory=/home/laravel/app
ExecStart=/usr/bin/php$1 artisan queue:work --sleep=3 --tries=3 --max-time=3600
Restart=always
RestartSec=5
EOF
    laravel_unit_hardening
    printf '\n[Install]\nWantedBy=multi-user.target\n'
  } | write_atomic "$(p /etc/systemd/system/laravel-queue.service)" 0644 || return 1
  {
    cat <<EOF
# Managed by vps-apps (rc update writes it again): your Laravel app's scheduler, php artisan
# schedule:work as the user laravel from /home/laravel/app. It starts php artisan schedule:run every
# minute without waiting for the last one, so a long task never holds up the next minute's. Its
# output goes to the journal: journalctl -u laravel-schedule.
[Unit]
Description=Your Laravel app's scheduler (php artisan schedule:work in /home/laravel/app)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=exec
User=laravel
Group=laravel
WorkingDirectory=/home/laravel/app
ExecStart=/usr/bin/php$1 artisan schedule:work
Restart=always
RestartSec=5
# A stop's SIGTERM goes to schedule:work alone, which waits for the tasks it started to finish (within
# the stop timeout) before it exits; the default would send it to those tasks too.
KillMode=mixed
EOF
    laravel_unit_hardening
    printf '\n[Install]\nWantedBy=multi-user.target\n'
  } | write_atomic "$(p /etc/systemd/system/laravel-schedule.service)" 0644
}

# laravel_write_polkit: the rule that lets laravel start, stop and restart laravel-queue.service and
# nothing else.
laravel_write_polkit() {
  mkdir -p "$(p /etc/polkit-1/rules.d)" || return 1
  write_atomic "$(p /etc/polkit-1/rules.d/50-vps-apps-laravel.rules)" 0644 <"$VA_APP_DIR/50-vps-apps-laravel.rules"
}

# laravel_acl_home: laravel lets nginx (www-data) pass through its home, and denies it, by a default
# ACL, everything made in it from then on (see the top of this file). Run by laravel.
laravel_acl_home() {
  host_user_as laravel setfacl -m u:www-data:x,d:u:www-data:- "$(p /home/laravel)"
}

# laravel_write_helper: /usr/local/bin/laravel-nginx-access, root's, 0755 (shipped beside this file).
laravel_write_helper() {
  mkdir -p "$(p /usr/local/bin)" || return 1
  write_atomic "$(p /usr/local/bin/laravel-nginx-access)" 0755 <"$VA_APP_DIR/laravel-nginx-access"
}

# laravel_acl_web: laravel runs laravel-nginx-access, which lets nginx pass through ~/app, read
# ~/app/public and ~/app/storage/app/public (a directory made there later inherits it), and pass
# through the two directories above the latter, refusing links. Nothing when ~/app is not there.
laravel_acl_web() {
  host_user_as laravel /bin/sh "$(p /usr/local/bin/laravel-nginx-access)" "$(p /home/laravel/app)"
}

# laravel_web_reads_public: nginx (www-data) may read ~/app/public/index.php.
laravel_web_reads_public() {
  (cd / && setsid -w runuser -u www-data -- test -r "$(p /home/laravel/app/public/index.php)" </dev/null 9>&-)
}

# The edit laravel makes to the starter's bootstrap/app.php: the proxy trusted for the X-Forwarded-*
# headers, as any peer (only the proxy can reach port 8000), in the skeleton's empty withMiddleware
# block, which must be there exactly once. Run by laravel, as awk's program text.
LARAVEL_TRUST_AWK="$(
  cat <<'AWK'
{ lines[n++] = $0 }
END {
  open = "    ->withMiddleware(function (Middleware $middleware): void {"
  for (i = 0; i + 2 < n; i++) {
    if (lines[i] == open && lines[i + 1] == "        //" && lines[i + 2] == "    })") { at = i; found++ }
  }
  if (found != 1) exit 1
  for (i = 0; i < n; i++) {
    if (i == at + 1) {
      print "        // The HTTPS proxy in front of this server (vps-apps): its X-Forwarded-* headers are trusted."
      print "        $middleware->trustProxies(at: '*');"
    } else print lines[i]
  }
}
AWK
)"

# laravel_make_starter: the starter (see the top of this file), made by laravel in ~/.app-starter:
# the assets built and the migrations run there, then moved to ~/app and its caches made there
# (Laravel's cached config holds absolute paths). When the caches cannot be made it goes back out of
# ~/app, so a failure leaves no half app and the next run starts again. Nothing when ~/app is there.
# Composer, npm and artisan run as laravel with laravel's own environment only.
laravel_make_starter() {
  # shellcheck disable=SC2016 # expanded by laravel's shell
  host_user_as laravel /bin/sh -c 'cd "$1" || exit 1
    if [ -e app ] || [ -L app ]; then exit 0; fi
    rm -rf .app-starter || exit 1
    composer create-project --no-interaction --no-progress --prefer-dist "$3" .app-starter || exit 1
    cd .app-starter || exit 1
    sed -i -e "s|^APP_ENV=.*|APP_ENV=production|" -e "s|^APP_DEBUG=.*|APP_DEBUG=false|" -e "s|^APP_URL=.*|APP_URL=https://$2|" \
      -e "/^SESSION_SECURE_COOKIE=/d" .env && printf "SESSION_SECURE_COOKIE=true\n" >>.env || exit 1
    t="$(mktemp bootstrap/.app.php.XXXXXX)" || exit 1
    if ! awk "$4" bootstrap/app.php >"$t" || ! mv -f "$t" bootstrap/app.php; then
      rm -f "$t"; echo "bootstrap/app.php is not the skeleton this code knows: the proxy is not trusted" >&2; exit 1
    fi
    npm install --no-audit --no-fund && npm run build || exit 1
    php artisan migrate --force || exit 1
    cd .. && mv -T .app-starter app || exit 1
    if ! (cd app && php artisan optimize); then
      mv -T app .app-starter; echo "php artisan optimize failed: the starter is not in place" >&2; exit 1
    fi' sh "$(p /home/laravel)" "$VA_HOST" "$VA_LARAVEL_SKELETON" "$LARAVEL_TRUST_AWK" </dev/null
}

# laravel_answers_loopback: the app answers on its port on this server (Laravel's health route).
laravel_answers_loopback() {
  curl -fsS -o /dev/null --max-time 10 "http://127.0.0.1:$VA_LARAVEL_PORT/up"
}

app_prepare() {
  local data php major
  data="$(app_data_dir)"
  mkdir -p "$data" || return 1
  if [ ! -f "$data/.env" ]; then
    printf 'PHP_VERSION=%s\nNODE_MAJOR=%s\n' "$VA_LARAVEL_PHP" "$VA_LARAVEL_NODE_MAJOR" | write_atomic "$data/.env" 0644 || return 1
  fi
  php="$(laravel_php)" || return 1
  major="$(laravel_node_major)" || return 1
  laravel_write_apt "$php" || return 1
  nodesource_write_apt "$major" || return 1
  apt_safe update || return 1
  # shellcheck disable=SC2046 # one word per package
  apt_safe install nginx $(laravel_php_packages "$php") nodejs git unzip acl rsync polkitd || return 1
  laravel_check_php "$php" || return 1
  nodesource_check_major laravel "$major" || return 1
  laravel_install_composer || return 1
  laravel_write_php "$php" || return 1
  laravel_write_nginx "$php" || return 1
  laravel_write_helper || return 1
  host_user_journal_persistent || return 1
  host_user_make laravel Laravel-apps || return 1
  host_user_safe laravel || return 1
  host_user_keys_setup laravel || return 1
  laravel_acl_home
}

# app_up_setup: the starter made by laravel (when ~/app is not there) and nginx's grants; then the units, the polkit rule, PHP-FPM and nginx on their new settings, the queue and
# the scheduler started, the app answering on loopback within VA_LARAVEL_WAIT seconds (120). Then the
# unit that keeps the host app on the web network.
app_up_setup() {
  local php deadline
  php="$(laravel_php)" || return 1
  if [ ! -d "$(p /home/laravel/app)" ] && ! laravel_make_starter; then
    log "laravel: the starter app could not be made in /home/laravel/app"
    return 1
  fi
  laravel_acl_web || return 1
  laravel_write_units "$php" || return 1
  laravel_write_polkit || return 1
  systemctl daemon-reload || return 1
  systemctl enable "php$php-fpm.service" nginx.service laravel-queue.service laravel-schedule.service || return 1
  systemctl restart "php$php-fpm.service" nginx.service || return 1
  systemctl start laravel-queue.service laravel-schedule.service || return 1
  deadline=$((SECONDS + ${VA_LARAVEL_WAIT:-120}))
  until laravel_answers_loopback; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      log "laravel: the app does not answer on 127.0.0.1:$VA_LARAVEL_PORT"
      return 1
    fi
    sleep 1
  done
  host_app_install_units
}

# app_create_admin: nothing to make; the customer logs in over SSH.
app_create_admin() {
  :
}

# app_expose: once laravel is still as it was made and the app answers on loopback, the firewall lets
# the web network in on 8000 and the proxy serves the server's name from it. A failure takes the rule
# out again and shows the failed page.
app_expose() {
  local data
  data="$(app_data_dir)"
  if ! host_user_safe laravel; then
    log "laravel: the user laravel is not as it was made, not exposed"
    return 1
  fi
  if ! laravel_answers_loopback; then
    log "laravel: the app does not answer on 127.0.0.1:$VA_LARAVEL_PORT, not exposed"
    return 1
  fi
  if ! host_app_sync "$VA_LARAVEL_PORT" || ! : >"$data/exposed" || ! set_site_mode app; then
    log "laravel: exposing the app failed"
    rm -f "$data/exposed"
    host_app_remove || true
    set_site_mode failed || true
    return 1
  fi
}

# app_ready_check: Laravel's welcome page and its health route over HTTPS on the server's name, and
# port 8000 closed to everyone but the web network in the rules the kernel has loaded.
app_ready_check() {
  local page
  page="$(curl -fsS --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/")" || return 1
  grep -qF '<title>Laravel</title>' <<<"$page" || return 1
  page="$(curl -fsS --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/up")" || return 1
  grep -qF 'Application up' <<<"$page" || return 1
  host_app_closed_outside
}

# app_restart_check: the customer's own app answers on the server's name with any code below 500;
# a 5xx (nothing behind the proxy) or no answer is a failure.
app_restart_check() {
  local code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$VA_HOST:443:127.0.0.1" \
    "https://$VA_HOST/")" || return 1
  [[ "$code" =~ ^[1-4][0-9][0-9]$ ]]
}

# app_domain_added: the site block names every recorded domain (base/60-proxy.sh).
app_domain_added() {
  set_site_mode app
}

# app_restart: rc restart restarts PHP-FPM (which empties OPcache), nginx and the queue worker; rc then
# waits for the app's answer. Settings that fail nginx -t (a file of the customer's own in
# vps-apps-laravel.d) would stop nginx for good on its restart: then nothing is restarted, and nginx
# keeps serving with the settings it has.
app_restart() {
  local php out
  php="$(laravel_php)" || return 1
  if ! out="$(nginx -t -q 2>&1)"; then
    printf '%s\n' "$out" >&2
    echo "rc restart: nginx's settings fail nginx -t (above), so nothing was restarted and nginx keeps running as it is; fix the file it names and run rc restart again" >&2
    return 1
  fi
  if ! systemctl restart "php$php-fpm.service" nginx.service laravel-queue.service; then
    echo "rc restart: PHP-FPM, nginx or the queue worker did not start again; rc status shows which" >&2
    return 1
  fi
}

# app_logs [queue]: without a name, the last 200 lines of the app's log file
# (~/app/storage/logs/laravel.log), then followed, read by laravel; with queue, the journal of the
# queue worker and the scheduler. tail runs as laravel in a session of its own, with no descriptor of
# root's terminal: its output and errors go through root's pipe, which drops control characters, so
# nothing in the file can drive root's terminal. Ctrl-C does not reach that session, so root's
# subshell stops it: setsid, started in the background of a shell without job control, is no process
# group leader, so it makes the session without forking and its pid is runuser's (the session's id),
# which passes a SIGTERM on to tail.
app_logs() {
  if [ "$#" -gt 1 ]; then
    echo "rc logs: a Laravel server takes at most one name, queue" >&2
    return 2
  fi
  case "${1:-}" in
    "")
      (
        cd / || exit 1
        setsid runuser -u laravel -- env -i HOME=/home/laravel USER=laravel LOGNAME=laravel PATH="$HOST_USER_PATH" \
          LC_ALL=C tail -n 200 -F "$(p /home/laravel/app/storage/logs/laravel.log)" </dev/null 2>&1 9>&- &
        pid=$!
        trap 'kill -TERM "$pid" 2>/dev/null; pkill -TERM -s "$pid" 2>/dev/null' INT TERM HUP EXIT
        wait "$pid"
      ) | LC_ALL=C tr -d '\000-\010\013-\037\177'
      ;;
    queue)
      journalctl -u laravel-queue.service -u laravel-schedule.service -n 200 -f
      ;;
    *)
      echo "rc logs: a Laravel server has the app's log (rc logs) and the queue's (rc logs queue), not '$1'" >&2
      return 2
      ;;
  esac
}

# laravel_framework_version: the version of Laravel in ~/app/vendor (from the framework's
# Application.php, read by laravel: nothing of laravel's runs). Only digits and dots are printed.
laravel_framework_version() {
  local out
  # shellcheck disable=SC2016 # expanded by laravel's shell
  out="$(host_user_as laravel timeout 10 /bin/sh -c 'cd "$1" 2>/dev/null && head -c 65536 vendor/laravel/framework/src/Illuminate/Foundation/Application.php' \
    sh "$(p /home/laravel/app)" </dev/null 2>/dev/null)" || out=""
  [[ "$out" =~ const\ VERSION\ =\ \'([0-9]+\.[0-9]+\.[0-9]+)\'\; ]] && printf '%s\n' "${BASH_REMATCH[1]}"
  return 0
}

# app_status: PHP's, Laravel's, Composer's and Node.js's versions, a warning when nginx cannot read
# ~/app/public, then the state of PHP-FPM, nginx, the queue worker and the scheduler.
app_status() {
  local php fw
  php="$(laravel_php)" || return 1
  fw="$(laravel_framework_version)"
  echo "PHP $(laravel_php_version "$php"), Laravel ${fw:-not installed in /home/laravel/app}, Composer $(laravel_composer_version), Node.js $(node --version 2>/dev/null)"
  if [ -d "$(p /home/laravel/app/public)" ] && ! laravel_web_reads_public; then
    echo "nginx cannot read /home/laravel/app/public: run laravel-nginx-access as laravel (or rc update), which gives it access again"
  fi
  systemctl --no-pager --lines=0 status "php$php-fpm.service" nginx.service laravel-queue.service laravel-schedule.service || true
}

# laravel_sum <file...>: one checksum of the files (none counts as empty).
laravel_sum() {
  local f
  for f in "$@"; do cat "$f" 2>/dev/null || true; done | sha256sum
}

# app_update_host: what this code keeps on the host, written again: the apt sources and pins, PHP-FPM's
# pool, settings and drop-in, nginx's site, laravel-nginx-access, the units and the polkit rule, the sync unit and its timer, the
# units that keep root's SSH keys in laravel's authorized_keys (that block synced, and nginx's grants
# in ~/app set again, both by laravel: a failure there is reported and the update goes on); then the
# host app synced with the web network. PHP-FPM, nginx, a running queue worker or scheduler is reloaded
# or restarted when its settings changed. Nothing else in laravel's home is touched.
app_update_host() {
  local php major fpm nginx units fpm_before nginx_before queue_before sched_before
  php="$(laravel_php)" || return 1
  major="$(laravel_node_major)" || return 1
  fpm="$(p "/etc/php/$php/fpm")"
  nginx="$(p /etc/nginx)"
  units="$(p /etc/systemd/system)"
  fpm_before="$(laravel_sum "$fpm/pool.d/www.conf" "$fpm/pool.d/laravel.conf" "$fpm/conf.d/90-vps-apps.ini" "$units/php$php-fpm.service.d/vps-apps.conf")"
  nginx_before="$(laravel_sum "$nginx/sites-enabled/default" "$nginx/conf.d/vps-apps-laravel.conf")"
  queue_before="$(laravel_sum "$units/laravel-queue.service")"
  sched_before="$(laravel_sum "$units/laravel-schedule.service")"
  laravel_write_apt "$php" || return 1
  nodesource_write_apt "$major" || return 1
  laravel_write_php "$php" || return 1
  laravel_write_nginx "$php" || return 1
  laravel_write_helper || return 1
  laravel_write_units "$php" || return 1
  laravel_write_polkit || return 1
  systemctl daemon-reload || return 1
  if [ "$fpm_before" != "$(laravel_sum "$fpm/pool.d/www.conf" "$fpm/pool.d/laravel.conf" "$fpm/conf.d/90-vps-apps.ini" "$units/php$php-fpm.service.d/vps-apps.conf")" ]; then
    echo "PHP-FPM has new settings: restarting it on them"
    systemctl try-restart "php$php-fpm.service" || return 1
  fi
  if [ "$nginx_before" != "$(laravel_sum "$nginx/sites-enabled/default" "$nginx/conf.d/vps-apps-laravel.conf")" ]; then
    echo "nginx has new settings: reloading it on them"
    systemctl try-reload-or-restart nginx.service || return 1
  fi
  if [ "$queue_before" != "$(laravel_sum "$units/laravel-queue.service")" ]; then
    echo "laravel-queue.service has new settings: restarting the queue worker on them"
    systemctl try-restart laravel-queue.service || return 1
  fi
  if [ "$sched_before" != "$(laravel_sum "$units/laravel-schedule.service")" ]; then
    echo "laravel-schedule.service has new settings: restarting the scheduler on them"
    systemctl try-restart laravel-schedule.service || return 1
  fi
  host_user_keys_setup laravel bounded || echo "rc update: root's SSH keys were not synced to laravel (see above); the update goes on" >&2
  laravel_acl_web || echo "rc update: nginx's access to /home/laravel/app/public was not set (see above); the update goes on" >&2
  host_app_install_units || return 1
  host_app_sync
}

# laravel_pcre2_installed: the PCRE2 libraries dpkg has installed, one per line. apt-get install
# --only-upgrade 'libpcre2-*' would name every PCRE2 package the lists know and print a "Skipping ...,
# it is not installed" line for each one that is not.
laravel_pcre2_installed() {
  # shellcheck disable=SC2016 # dpkg-query's own format fields, not the shell's
  dpkg-query -W -f='${db:Status-Status} ${Package}\n' 'libpcre2-*' 2>/dev/null | awk '$1 == "installed" { print $2 }' | sort -u
}

# app_self_update: rc update's update: PHP's packages, php-common, PCRE2 (each of its libraries that is
# installed) and Node.js to their newest versions on the recorded line and major, Composer to
# VA_LARAVEL_COMPOSER_VERSION, and the queue worker and the scheduler restarted on a new PHP (PHP-FPM's
# own package restarts it). The app is never touched.
app_self_update() {
  local php major php_before php_after node_before node_after c_before c_after
  php="$(laravel_php)" || return 1
  major="$(laravel_node_major)" || return 1
  php_before="$(laravel_php_version "$php")"
  node_before="$(node --version 2>/dev/null)" || node_before=none
  c_before="$(laravel_composer_version)"
  apt_safe update || return 1
  # shellcheck disable=SC2046 # one word per package
  apt_safe install --only-upgrade $(laravel_php_packages "$php") php-common $(laravel_pcre2_installed) nodejs || return 1
  laravel_check_php "$php" || return 1
  nodesource_check_major laravel "$major" || return 1
  php_after="$(laravel_php_version "$php")"
  node_after="$(node --version)"
  laravel_install_composer || return 1
  c_after="$(laravel_composer_version)"
  if [ "$php_before" = "$php_after" ] && [ "$node_before" = "$node_after" ] && [ "$c_before" = "$c_after" ]; then
    echo "PHP $php_after, Node.js $node_after and Composer $c_after are up to date"
    return 0
  fi
  [ "$php_before" = "$php_after" ] || echo "PHP ${php_before:-none} -> $php_after"
  [ "$node_before" = "$node_after" ] || echo "Node.js $node_before -> $node_after"
  [ "$c_before" = "$c_after" ] || echo "Composer ${c_before:-none} -> $c_after"
  if [ "$php_before" != "$php_after" ]; then
    systemctl try-restart laravel-queue.service laravel-schedule.service || return 1
  fi
}
