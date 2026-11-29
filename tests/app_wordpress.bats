#!/usr/bin/env bats
load test_helper

setup() {
  ROOT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  APP_DIR="$ROOT_DIR/apps/wordpress"
  # shellcheck source=../lib/common.sh
  . "$ROOT_DIR/lib/common.sh"
  # shellcheck source=../lib/compose.sh
  . "$ROOT_DIR/lib/compose.sh"
  # shellcheck source=../lib/images.sh
  . "$ROOT_DIR/lib/images.sh"
  # shellcheck source=../lib/steps.sh
  . "$ROOT_DIR/lib/steps.sh"
  # shellcheck source=../base/60-proxy.sh
  . "$ROOT_DIR/base/60-proxy.sh"
  # shellcheck source=../apps/wordpress/app.sh
  . "$APP_DIR/app.sh"
  VA_HOST=wp.example.com
  export VA_HOST
  unset VA_ADMIN_EMAIL
  DATA="$(p /opt/vps-apps-data/wordpress)"
  PWF="$BATS_TEST_TMPDIR/password"
  printf '%s' 'Secret123' >"$PWF"
  export VA_WP_WAIT=2 VA_WP_INTERVAL=0
  WP="$BATS_TEST_TMPDIR/wp"
  mkdir -p "$WP"
  # What a new WordPress 7.1 site has inactive: the two plugins and the two older default themes
  # that come with it (the newest default theme is the active one).
  printf '%s\n' akismet hello >"$WP/plugin.inactive"
  printf '%s\n' twentytwentythree twentytwentyfour >"$WP/theme.inactive"
  # The active theme (stylesheet) and its parent (template): the newest default theme, its own parent.
  printf '%s' twentytwentyfive >"$WP/option.stylesheet"
  printf '%s' twentytwentyfive >"$WP/option.template"
  # Every docker and curl call, in order, one line each.
  EVENTS="$BATS_TEST_TMPDIR/events"
  # Every docker argv entry on its own line, to look for the password in any single argument.
  DOCKER_ARGV="$BATS_TEST_TMPDIR/docker_argv"
  : >"$EVENTS"
  : >"$DOCKER_ARGV"
}

# stub_docker: a docker that records every call, and answers "compose ... run ... cli wp <args>"
# like WP-CLI on a WordPress site whose state lives in $WP:
#   core install        reads the password as WP-CLI's prompt does (one line) and stores it, unless
#                       the site is installed already ("WordPress is already installed.", exit 0).
#                       It echoes the line it read to stdout, as readline can on a pipe.
#   core is-installed   0 when installed
#   option get|update   the options in $WP/option.<name>; users_can_register is 0 by default
#   eval                0 when its stdin is, byte for byte, the stored password
#   user update         on an installed site, reads the password as the prompt does (one line),
#                       stores it and echoes the line to stdout; "No valid users found." otherwise
#   rewrite structure   stores the structure as the permalink_structure option
#   plugin|theme list   the names in $WP/plugin.inactive or $WP/theme.inactive, one per line
#   plugin|theme delete removes each name given from that file, and fails for a name not in it
# WP_INSTALL_RC, WP_EVAL_RC, WP_UPDATE_RC, WP_REWRITE_RC, WP_LIST_RC and WP_OPTION_GET override an
# answer; DOCKER_FAIL_MATCH
# fails any call whose command line contains it. The stdin of each run call is kept in $WP/stdin.<n>.
stub_docker() {
  docker() {
    local a seen=no n line
    local -a wp=()
    printf 'docker %s\n' "$*" >>"$EVENTS"
    printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
    printf '%s\n' "$@" >>"$DOCKER_ARGV"
    if [ -n "${DOCKER_FAIL_MATCH:-}" ] && [[ "$*" == *"$DOCKER_FAIL_MATCH"* ]]; then
      return 1
    fi
    [[ " $* " == *" run "* ]] || return 0
    for a in "$@"; do
      if [ "$seen" = yes ]; then
        wp+=("$a")
      elif [ "$a" = wp ]; then
        seen=yes
      fi
    done
    n=$(($(cat "$WP/runs" 2>/dev/null || echo 0) + 1))
    echo "$n" >"$WP/runs"
    cat >"$WP/stdin.$n"
    case "${wp[0]:-} ${wp[1]:-}" in
      "core install")
        if [ -n "${WP_INSTALL_RC:-}" ]; then
          # A PHP fatal error, whose stack trace shows call arguments (the password among them).
          line=""
          IFS= read -r line <"$WP/stdin.$n" || true
          printf '%s\n' "PHP Fatal error:  Uncaught Exception: boom in /var/www/html/wp-admin/includes/upgrade.php:80" \
            "Stack trace:" "#0 /var/www/html/wp-admin/includes/upgrade.php(80): wp_create_user('admin', '${line:0:15}...', 'a@b.c')" \
            "#1 {main}" "  thrown in /var/www/html/wp-admin/includes/upgrade.php on line 80" \
            "PHP   #2 wp_install('$line')" "Error: Error establishing a database connection." >&2
          return "$WP_INSTALL_RC"
        fi
        if [ -e "$WP/installed" ]; then
          echo "WordPress is already installed."
          return 0
        fi
        line=""
        IFS= read -r line <"$WP/stdin.$n" || true
        printf '1/1 --admin_password=<password>: %s\n' "$line"
        printf '%s' "$line" >"$WP/admin_password"
        : >"$WP/installed"
        echo "Success: WordPress installed successfully."
        ;;
      "core is-installed") [ -e "$WP/installed" ] ;;
      "option update") printf '%s' "${wp[3]}" >"$WP/option.${wp[2]}" ;;
      "option get")
        if [ -n "${WP_OPTION_GET+x}" ]; then
          printf '%s\n' "$WP_OPTION_GET"
        elif [ -f "$WP/option.${wp[2]}" ]; then
          cat "$WP/option.${wp[2]}"
          echo
        elif [ "${wp[2]}" = users_can_register ]; then
          echo 0
        else
          echo "Error: Could not get '${wp[2]}' option. Does it exist?" >&2
          return 1
        fi
        ;;
      "eval "*)
        if [ -n "${WP_EVAL_RC:-}" ]; then
          printf '%s\n' "PHP Warning:  odd in eval()'d code on line 1" "Stack trace:" \
            "#0 wp_check_password('$(cat "$WP/stdin.$n")')" "the password itself: $(cat "$WP/stdin.$n")" >&2
          return "$WP_EVAL_RC"
        fi
        [ -f "$WP/admin_password" ] && cmp -s "$WP/stdin.$n" "$WP/admin_password"
        ;;
      "user update")
        if [ -n "${WP_UPDATE_RC:-}" ]; then
          printf '%s\n' "Error: cannot update: $(cat "$WP/stdin.$n")" >&2
          return "$WP_UPDATE_RC"
        fi
        if [ ! -e "$WP/installed" ]; then
          echo "Error: No valid users found." >&2
          return 1
        fi
        line=""
        IFS= read -r line <"$WP/stdin.$n" || true
        printf '1/1 [--user_pass=<password>]: %s\n' "$line"
        printf '%s' "$line" >"$WP/admin_password"
        echo "Success: Updated user 1."
        ;;
      "rewrite structure")
        [ -z "${WP_REWRITE_RC:-}" ] || return "$WP_REWRITE_RC"
        printf '%s' "${wp[2]}" >"$WP/option.permalink_structure"
        echo "Success: Rewrite structure set."
        ;;
      "plugin list" | "theme list")
        [ -z "${WP_LIST_RC:-}" ] || return "$WP_LIST_RC"
        cat "$WP/${wp[0]}.inactive"
        ;;
      "plugin delete" | "theme delete")
        for line in "${wp[@]:2}"; do
          grep -qxF -- "$line" "$WP/${wp[0]}.inactive" || {
            echo "Warning: The '$line' ${wp[0]} could not be found." >&2
            return 1
          }
          grep -vxF -- "$line" "$WP/${wp[0]}.inactive" >"$WP/left" || true
          mv "$WP/left" "$WP/${wp[0]}.inactive"
          echo "Deleted '$line' ${wp[0]}."
        done
        ;;
    esac
  }
}

# stub_curl: the loopback probe fails as many times as the number in $WP/web_fail, then answers;
# the HTTPS call prints REST_BODY.
stub_curl() {
  curl() {
    local n
    printf 'curl %s\n' "$*" >>"$EVENTS"
    if [[ "$*" == *"http://127.0.0.1:8080/"* ]]; then
      n="$(cat "$WP/web_fail" 2>/dev/null || echo 0)"
      if [ "$n" = forever ] || [ "$n" -gt 0 ]; then
        [ "$n" = forever ] || echo $((n - 1)) >"$WP/web_fail"
        return 7
      fi
      return 0
    fi
    printf '%s' "${REST_BODY-}"
  }
}

# wp_runs <pattern>: the docker run calls (in $EVENTS) whose command line matches the ERE.
wp_runs() {
  grep -E "^docker .* run --rm -T cli wp $1" "$EVENTS"
}

# line_of <ERE>: the number of the first line in $EVENTS that matches.
line_of() {
  grep -nE "$1" "$EVENTS" | head -n1 | cut -d: -f1
}

# The real docker, when the machine has one (the stub is first on PATH): merged config checks.
real_docker() {
  local d
  while IFS= read -r d; do
    [ "$d" = "$BATS_TEST_DIRNAME/stubs" ] && continue
    [ -x "$d/docker" ] && {
      echo "$d/docker"
      return 0
    }
  done < <(tr ':' '\n' <<<"$PATH")
  return 1
}

# Docker Desktop reached from WSL is a Windows binary and wants Windows paths; elsewhere a no-op.
native_path() {
  if command -v wslpath >/dev/null; then wslpath -w "$1"; else echo "$1"; fi
}

# merged_config <file...>: the compose config as JSON, the cli profile included.
merged_config() {
  local docker f
  local -a args=()
  docker="$(real_docker)" || skip "no real docker on this machine"
  for f in "$@"; do args+=(-f "$(native_path "$APP_DIR/$f")"); done
  "$docker" compose "${args[@]}" --env-file "$(native_path "$DATA/.env")" --profile cli config --format json
}

SALTS=(WORDPRESS_AUTH_KEY WORDPRESS_SECURE_AUTH_KEY WORDPRESS_LOGGED_IN_KEY WORDPRESS_NONCE_KEY
  WORDPRESS_AUTH_SALT WORDPRESS_SECURE_AUTH_SALT WORDPRESS_LOGGED_IN_SALT WORDPRESS_NONCE_SALT)

# A password with every character a shell or a JSON or PHP string could trip on, and a space.
NASTY_PW=$'Ab1$"\x60\x27\\ x;&|<>(){}[]*?!#~%^=+,./:@'

@test "secrets are generated once, each different, and a second run keeps them byte-identical" {
  app_prepare
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  grep -Eq '^DB_PASSWORD=[0-9a-f]{48}$' "$DATA/.env"
  grep -Eq '^DB_ROOT_PASSWORD=[0-9a-f]{48}$' "$DATA/.env"
  for k in "${SALTS[@]}"; do
    grep -Eq "^$k=[0-9a-f]{64}\$" "$DATA/.env"
  done
  # Ten secrets, ten different values.
  [ "$(grep -E '^(DB_PASSWORD|DB_ROOT_PASSWORD|WORDPRESS_[A-Z_]+_(KEY|SALT))=' "$DATA/.env" | cut -d= -f2 | sort -u | wc -l)" -eq 10 ]
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/first"
  app_prepare
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/first"
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
}

@test "a second server gets other secrets" {
  app_prepare
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/first"
  rm "$DATA/.env"
  app_prepare
  for k in DB_PASSWORD DB_ROOT_PASSWORD "${SALTS[@]}"; do
    [ "$(grep "^$k=" "$DATA/.env")" != "$(grep "^$k=" "$BATS_TEST_TMPDIR/first")" ]
  done
}

@test "the .env pins WordPress, WP-CLI and MariaDB by digest, with the tag kept for rc update" {
  app_prepare
  grep -Eq '^WORDPRESS_IMAGE=wordpress@sha256:[0-9a-f]{64}$' "$DATA/.env"
  grep -Eq '^WPCLI_IMAGE=wordpress@sha256:[0-9a-f]{64}$' "$DATA/.env"
  grep -Eq '^MARIADB_IMAGE=mariadb@sha256:[0-9a-f]{64}$' "$DATA/.env"
  grep -qxF 'WORDPRESS_IMAGE_REF=wordpress:php8.4-apache' "$DATA/.env"
  grep -qxF 'WPCLI_IMAGE_REF=wordpress:cli-2-php8.4' "$DATA/.env"
  grep -qxF 'MARIADB_IMAGE_REF=mariadb:12.3' "$DATA/.env"
  for ref in wordpress:php8.4-apache wordpress:cli-2-php8.4 mariadb:12.3; do
    grep -qxF "buildx imagetools inspect $ref --format {{json .Manifest}}" "$STUB_TMP/docker.log"
    want="$(printf '%s' "$ref" | sha256sum | cut -d' ' -f1)"
    grep -qF "@sha256:$want" "$DATA/.env"
  done
}

@test "no image follows latest, and the compose defaults are the same tags" {
  grep -qF 'image: ${WORDPRESS_IMAGE:-wordpress:php8.4-apache}' "$APP_DIR/compose.yml"
  grep -qF 'image: ${WPCLI_IMAGE:-wordpress:cli-2-php8.4}' "$APP_DIR/compose.yml"
  grep -qF 'image: ${MARIADB_IMAGE:-mariadb:12.3}' "$APP_DIR/compose.yml"
  refute_grep -qE ':latest|:lts|wordpress:apache|wordpress:cli[^-]' "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl" "$APP_DIR/app.sh"
}

@test "rc update re-resolves every image from its own tag, so PHP, WP-CLI and MariaDB keep their major" {
  app_prepare
  resolve_env_images "$DATA/.env" "$BATS_TEST_TMPDIR/out"
  [ "$(grep -c '_IMAGE_REF=' "$BATS_TEST_TMPDIR/out")" -eq 3 ]
  diff <(grep '_IMAGE_REF=' "$DATA/.env") <(grep '_IMAGE_REF=' "$BATS_TEST_TMPDIR/out")
  # The default re-resolution is enough: no app_update_env changes what rc update does with the
  # images (app_fill_env only writes the mounted files).
  run declare -F app_update_env
  [ "$status" -ne 0 ]
}

@test "the host and the one site address come from VA_HOST" {
  app_prepare
  grep -qxF 'WP_HOST=wp.example.com' "$DATA/.env"
  grep -qxF 'VA_SITE_ADDRS="wp.example.com"' "$DATA/.env"
}

@test "app_prepare refuses a host that is not a plain DNS name, and writes no .env" {
  for bad in "" "Wp.Example.com" "x');system('id');//.example.com" "a b.example.com"; do
    VA_HOST="$bad" run app_prepare
    [ "$status" -ne 0 ]
    [ ! -e "$DATA/.env" ]
  done
}

@test "an image that cannot be resolved fails app_prepare and leaves no .env" {
  : >"$BATS_TEST_TMPDIR/inspect_fail"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/.env" ]
}

@test "the template substitution is literal for a value with an ampersand and a backslash" {
  resolve_image_digest() { printf '%s\n' 'x/y&z\w@sha256:abc'; }
  app_prepare
  grep -qxF 'WORDPRESS_IMAGE=x/y&z\w@sha256:abc' "$DATA/.env"
  grep -qxF 'MARIADB_IMAGE=x/y&z\w@sha256:abc' "$DATA/.env"
}

@test "the PHP upload limits are raised and the file is mounted read-only into PHP's conf.d" {
  app_prepare
  [ "$(stat -c %a "$DATA/php.ini")" = 644 ]
  grep -qxF 'upload_max_filesize = 64M' "$DATA/php.ini"
  grep -qxF 'post_max_size = 64M' "$DATA/php.ini"
  # It is written again on every run, without touching the .env.
  printf 'broken\n' >"$DATA/php.ini"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/env"
  app_prepare
  grep -qxF 'upload_max_filesize = 64M' "$DATA/php.ini"
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env"
  # Mounted read-only, and never as a directory Docker makes when the file is missing.
  for files in "compose.yml compose.setup.yml" "compose.yml compose.expose.yml"; do
    # shellcheck disable=SC2086 # two file names
    cfg="$(merged_config $files)"
    [ "$(jq -r '[.services.wordpress.volumes[] | select(.target == "/usr/local/etc/php/conf.d/vps-apps.ini") | "\(.type) \(.source) \(.read_only) \(.bind.create_host_path // false)"] | join(",")' <<<"$cfg")" = \
      "bind /opt/vps-apps-data/wordpress/php.ini true false" ]
  done
}

# The two files compose.yml mounts from the data directory. Docker's short bind syntax would make an
# empty directory at a missing source path and mount that; the long syntax with create_host_path:
# false makes the start fail instead. compose config prints a false create_host_path on some
# releases and leaves it out on others (the checks above read a missing one as false), so the syntax
# is pinned here, in compose.yml itself.
@test "compose.yml mounts php.ini and the plugin only as files that exist, never as a directory Docker makes" {
  [ "$(grep -c '^ *create_host_path: false$' "$APP_DIR/compose.yml")" -eq 3 ]
  refute_grep -qE '^ *- /opt/vps-apps-data/' "$APP_DIR/compose.yml"
}

@test "the login limit plugin is written on every run and mounted read-only as a must-use plugin" {
  app_prepare
  [ "$(stat -c %a "$DATA/vps-apps-login-limit.php")" = 644 ]
  cmp "$DATA/vps-apps-login-limit.php" "$APP_DIR/vps-apps-login-limit.php"
  # Written again on every run, without touching the .env.
  printf 'broken\n' >"$DATA/vps-apps-login-limit.php"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/env"
  app_prepare
  cmp "$DATA/vps-apps-login-limit.php" "$APP_DIR/vps-apps-login-limit.php"
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env"
  # In compose.yml, so every start mounts it: setup, exposure, rc update and rc domain add alike.
  # WordPress and WP-CLI load the same site.
  for files in "compose.yml compose.setup.yml" "compose.yml compose.expose.yml"; do
    # shellcheck disable=SC2086 # two file names
    cfg="$(merged_config $files)"
    for s in wordpress cli; do
      [ "$(jq -r --arg s "$s" '[.services[$s].volumes[] | select(.target == "/var/www/html/wp-content/mu-plugins/vps-apps-login-limit.php") | "\(.type) \(.source) \(.read_only) \(.bind.create_host_path // false)"] | join(",")' <<<"$cfg")" = \
        "bind /opt/vps-apps-data/wordpress/vps-apps-login-limit.php true false" ]
    done
  done
}

# moved_server: an exposed WordPress server that was installed by an earlier release and then moved
# to this code, as the README's "Move a server to newer code" leaves it right before rc update: its
# .env and the proxy's .env in place, this release's app under /opt/vps-apps/current, and neither
# the plugin nor (for a server older still) php.ini in the data directory.
moved_server() {
  local etc state proxy
  etc="$(p /etc/vps-apps)"
  state="$(p /var/lib/vps-apps)"
  proxy="$(p /opt/vps-apps-data/proxy)"
  CURRENT="$(p /opt/vps-apps/current/apps/wordpress)"
  mkdir -p "$etc" "$state" "$proxy" "$CURRENT"
  printf 'APP=wordpress\nVA_IP=203.0.113.7\nVA_HOST=wp.example.com\n' >"$etc/app.env"
  printf '%s' app >"$state/site-mode"
  printf 'CADDY_IMAGE=c@sha256:%s\nCADDY_IMAGE_REF=c/c:1\n' "$(printf '0%.0s' $(seq 64))" >"$proxy/.env"
  cp "$APP_DIR"/* "$CURRENT/"
  app_prepare
  rm -f "$DATA/vps-apps-login-limit.php" "$DATA/php.ini"
  : >"$DATA/exposed"
  : >"$STUB_TMP/docker.log"
}

# files_in_place: php.ini and the plugin are this release's, as regular files of mode 644.
files_in_place() {
  local f
  for f in php.ini vps-apps-login-limit.php; do
    [ -f "$DATA/$f" ] && [ ! -L "$DATA/$f" ] || return 1
    [ "$(stat -c %a "$DATA/$f")" = 644 ] || return 1
    cmp -s "$DATA/$f" "$APP_DIR/$f" || return 1
  done
}

@test "rc update on a server moved to newer code writes the plugin and php.ini, before the stack is recreated" {
  moved_server
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/env"
  # A docker in front of the stub notes, at every "up -d", whether the plugin is in place.
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat >"$BATS_TEST_TMPDIR/bin/docker" <<EOF
#!/usr/bin/env bash
case " \$* " in *" up -d "*) if [ -f "$DATA/vps-apps-login-limit.php" ]; then echo present; else echo missing; fi >>"$STUB_TMP/at_up" ;; esac
exec "$ROOT_DIR/tests/stubs/docker" "\$@"
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$ROOT_DIR/bin/rc" update
  echo "$output"
  [ "$status" -eq 0 ]
  files_in_place
  [ "$(sort -u "$STUB_TMP/at_up")" = present ]
  # The .env keeps every secret (the stub resolves the same digests again).
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env"
  grep -qE '^compose -f .*/wordpress/compose\.yml -f .*/wordpress/compose\.expose\.yml .* up -d$' "$STUB_TMP/docker.log"
}

@test "rc update replaces the empty directory Docker made at the plugin's path with the plugin" {
  moved_server
  mkdir "$DATA/vps-apps-login-limit.php" "$DATA/php.ini"
  run "$ROOT_DIR/bin/rc" update
  echo "$output"
  [ "$status" -eq 0 ]
  files_in_place
  # Nothing was written inside a directory on the way.
  [ -z "$(find "$DATA" -name '.tmp.*')" ]
}

@test "rc update refuses a directory with files in it at the plugin's path, keeps it, and pulls nothing" {
  moved_server
  mkdir "$DATA/vps-apps-login-limit.php"
  printf 'mine\n' >"$DATA/vps-apps-login-limit.php/notes.txt"
  run "$ROOT_DIR/bin/rc" update
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$DATA/vps-apps-login-limit.php is a directory with files in it"* ]]
  [ "$(cat "$DATA/vps-apps-login-limit.php/notes.txt")" = mine ]
  refute_grep -qE ' (pull|up -d)$' "$STUB_TMP/docker.log"
}

@test "app_fill_env is safe to run again: the same files, the .env untouched, and app_prepare uses the same code" {
  moved_server
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/env"
  app_fill_env "$DATA/.env"
  files_in_place
  printf 'broken\n' >"$DATA/vps-apps-login-limit.php"
  app_fill_env "$DATA/.env"
  app_fill_env "$DATA/.env"
  files_in_place
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env"
  # app_prepare on a server where Docker made the directory puts the file there too.
  rm "$DATA/vps-apps-login-limit.php"
  mkdir "$DATA/vps-apps-login-limit.php"
  app_prepare
  files_in_place
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env"
}

@test "the login limit plugin passes its unit test" {
  command -v php >/dev/null || skip "php is not installed"
  run php "$ROOT_DIR/tests/php/login-limit-test.php"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "all cases passed" ]
}

@test "the login limit plugin keeps to itself: no settings, no outside call, no way to turn it off from the admin" {
  f="$APP_DIR/vps-apps-login-limit.php"
  head -n 1 "$f" | grep -qxF '<?php'
  grep -qE '^ \* Plugin Name: ' "$f"
  grep -qxF ' * License: MIT' "$f"
  grep -qxF "defined( 'ABSPATH' ) || exit;" "$f"
  refute_grep -qE 'wp_remote_|curl_|fsockopen|file_get_contents|stream_socket|add_option|update_option|register_setting|add_menu_page|add_options_page|add_submenu_page|error_log|mail\(' "$f"
  # The limits it documents are the ones it applies.
  grep -qxF 'const VPS_APPS_LL_MAX_FAILS = 5;' "$f"
  grep -qxF 'const VPS_APPS_LL_WINDOW    = 10 * MINUTE_IN_SECONDS;' "$f"
  grep -qxF 'const VPS_APPS_LL_FIRST     = 10 * MINUTE_IN_SECONDS;' "$f"
  grep -qxF 'const VPS_APPS_LL_CAP       = HOUR_IN_SECONDS;' "$f"
  grep -qF "array( 'response' => 429 )" "$f"
}

@test "the compose files are base and setup, then base and expose once the marker exists" {
  app_prepare
  run app_compose_files
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[0]}" = "$APP_DIR/compose.yml" ]
  [ "${lines[1]}" = "$APP_DIR/compose.setup.yml" ]
  : >"$DATA/exposed"
  run app_compose_files
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[1]}" = "$APP_DIR/compose.expose.yml" ]
}

@test "the setup file publishes WordPress on loopback only and carries no caddy label" {
  grep -qF '"127.0.0.1:8080:80"' "$APP_DIR/compose.setup.yml"
  refute_grep -q caddy "$APP_DIR/compose.setup.yml"
  refute_grep -qE '^[[:space:]]+- "?[0-9]+:[0-9]+' "$APP_DIR"/compose*.yml
  refute_grep -q 'ports:' "$APP_DIR/compose.yml" "$APP_DIR/compose.expose.yml"
}

@test "the expose label is exactly the site address, with no scheme or port, and Apache's port 80" {
  grep -qF 'caddy: ${VA_SITE_ADDRS:?VA_SITE_ADDRS is not set}' "$APP_DIR/compose.expose.yml"
  grep -qF 'caddy.reverse_proxy: "{{upstreams 80}}"' "$APP_DIR/compose.expose.yml"
  # The comments may cite documentation links; the YAML itself names no scheme or port.
  refute_grep -qE 'https?://|:443' <(grep -vE '^[[:space:]]*#' "$APP_DIR/compose.expose.yml")
}

@test "merged setup config: loopback 8080 for WordPress only, no labels, nothing else published" {
  app_prepare
  cfg="$(merged_config compose.yml compose.setup.yml)"
  [ "$(jq -r '.services | keys | join(",")' <<<"$cfg")" = "cli,db,wordpress" ]
  [ "$(jq -r '.services.wordpress.ports | length' <<<"$cfg")" = 1 ]
  [ "$(jq -r '.services.wordpress.ports[0] | "\(.host_ip):\(.published):\(.target)"' <<<"$cfg")" = "127.0.0.1:8080:80" ]
  [ "$(jq -r '.services.wordpress.labels // {} | length' <<<"$cfg")" = 0 ]
  [ "$(jq -r '.services.wordpress.networks | keys | join(",")' <<<"$cfg")" = default ]
  for s in db cli; do
    [ "$(jq -r --arg s "$s" '.services[$s].ports // [] | length' <<<"$cfg")" = 0 ]
  done
}

@test "merged expose config: WordPress on default and web with the host label, no published port" {
  app_prepare
  cfg="$(merged_config compose.yml compose.expose.yml)"
  [ "$(jq -r '.services.wordpress.networks | keys | join(",")' <<<"$cfg")" = "default,web" ]
  [ "$(jq -r '.services.wordpress.labels.caddy' <<<"$cfg")" = wp.example.com ]
  [ "$(jq -r '.services.wordpress.labels["caddy.reverse_proxy"]' <<<"$cfg")" = "{{upstreams 80}}" ]
  for s in db wordpress cli; do
    [ "$(jq -r --arg s "$s" '.services[$s].ports // [] | length' <<<"$cfg")" = 0 ]
  done
  [ "$(jq -r '.services.db.networks | keys | join(",")' <<<"$cfg")" = default ]
}

@test "xmlrpc.php is refused with a 403 by Caddy, at the path and below it, for every method" {
  grep -qF 'caddy.@xmlrpc.path: "/xmlrpc.php /xmlrpc.php/*"' "$APP_DIR/compose.expose.yml"
  grep -qF 'caddy.respond: "@xmlrpc 403"' "$APP_DIR/compose.expose.yml"
  # A plain respond: Caddy sorts it ahead of reverse_proxy, so no route or handle block is needed.
  refute_grep -qE 'caddy\.(route|handle)' "$APP_DIR/compose.expose.yml"
}

@test "merged expose config: the xmlrpc.php matcher and its 403 sit next to the reverse proxy" {
  app_prepare
  cfg="$(merged_config compose.yml compose.expose.yml)"
  [ "$(jq -r '.services.wordpress.labels["caddy.@xmlrpc.path"]' <<<"$cfg")" = "/xmlrpc.php /xmlrpc.php/*" ]
  [ "$(jq -r '.services.wordpress.labels["caddy.respond"]' <<<"$cfg")" = "@xmlrpc 403" ]
  [ "$(jq -r '.services.wordpress.labels["caddy.reverse_proxy"]' <<<"$cfg")" = "{{upstreams 80}}" ]
  # The site address, the proxy, the matcher and the 403: nothing else rides along.
  [ "$(jq -r '.services.wordpress.labels | keys | join(",")' <<<"$cfg")" = "caddy,caddy.@xmlrpc.path,caddy.respond,caddy.reverse_proxy" ]
}

@test "merged config: WordPress knows its HTTPS address, and WP-CLI gets the same environment" {
  app_prepare
  cfg="$(merged_config compose.yml compose.expose.yml)"
  extra="$(jq -r '.services.wordpress.environment.WORDPRESS_CONFIG_EXTRA' <<<"$cfg")"
  grep -qxF "define('WP_HOME', 'https://wp.example.com');" <<<"$extra"
  grep -qxF "define('WP_SITEURL', 'https://wp.example.com');" <<<"$extra"
  [ "$(jq -r '.services.wordpress.environment.WORDPRESS_DB_HOST' <<<"$cfg")" = db ]
  [ "$(jq -r '.services.wordpress.environment.WORDPRESS_DB_PASSWORD' <<<"$cfg")" = "$(sed -n 's/^DB_PASSWORD=//p' "$DATA/.env")" ]
  [ "$(jq -r '.services.db.environment.MARIADB_PASSWORD' <<<"$cfg")" = "$(sed -n 's/^DB_PASSWORD=//p' "$DATA/.env")" ]
  for k in "${SALTS[@]}"; do
    [ "$(jq -r --arg k "$k" '.services.wordpress.environment[$k]' <<<"$cfg")" = "$(sed -n "s/^$k=//p" "$DATA/.env")" ]
  done
  # WP-CLI loads wp-config.php, which reads the environment: it needs every WordPress variable.
  [ "$(jq -c '.services.cli.environment | del(.HOME)' <<<"$cfg")" = "$(jq -c '.services.wordpress.environment' <<<"$cfg")" ]
  [ "$(jq -r '.services.cli.environment.HOME' <<<"$cfg")" = /tmp ]
  [ "$(jq -r '.services.cli.user' <<<"$cfg")" = "33:33" ]
  [ "$(jq -r '.services.cli.profiles | join(",")' <<<"$cfg")" = cli ]
  [ "$(jq -r '.services.cli.volumes[0].source' <<<"$cfg")" = "$(jq -r '.services.wordpress.volumes[0].source' <<<"$cfg")" ]
}

@test "a new install turns off the theme and plugin file editors (DISALLOW_FILE_EDIT), for WP-CLI too" {
  app_prepare
  grep -qxF 'WP_DISALLOW_FILE_EDIT=true' "$DATA/.env"
  cfg="$(merged_config compose.yml compose.expose.yml)"
  extra="$(jq -r '.services.wordpress.environment.WORDPRESS_CONFIG_EXTRA' <<<"$cfg")"
  grep -qxF "if (filter_var('true', FILTER_VALIDATE_BOOLEAN) && !defined('DISALLOW_FILE_EDIT')) { define('DISALLOW_FILE_EDIT', true); }" <<<"$extra"
  [ "$(jq -r '.services.cli.environment.WORDPRESS_CONFIG_EXTRA' <<<"$cfg")" = "$extra" ]
  # Not DISALLOW_FILE_MODS: that one would also stop plugin, theme and core installs and updates.
  refute_grep -qF DISALLOW_FILE_MODS <(grep -hv '^[[:space:]]*#' "$APP_DIR/compose.yml" "$APP_DIR/env.tmpl")
}

@test "a server installed before keeps its file editors: no WP_DISALLOW_FILE_EDIT line defines nothing" {
  app_prepare
  grep -vE '^WP_DISALLOW_FILE_EDIT=' "$DATA/.env" >"$BATS_TEST_TMPDIR/old.env"
  cat "$BATS_TEST_TMPDIR/old.env" >"$DATA/.env"
  cfg="$(merged_config compose.yml compose.expose.yml)"
  extra="$(jq -r '.services.wordpress.environment.WORDPRESS_CONFIG_EXTRA' <<<"$cfg")"
  grep -qxF "if (filter_var('false', FILTER_VALIDATE_BOOLEAN) && !defined('DISALLOW_FILE_EDIT')) { define('DISALLOW_FILE_EDIT', true); }" <<<"$extra"
  # The constant is only ever defined as true: a define with false would win over the site owner's
  # own define('DISALLOW_FILE_EDIT', true) further down wp-config.php, and over a hardening plugin's.
  refute_grep -qE "define\('DISALLOW_FILE_EDIT', *[^ t]" <<<"$extra"
  # And rc update adds nothing to the .env of such a server.
  stub_docker
  app_fill_env "$DATA/.env"
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/old.env"
}

# wp_config_extra_eval <env-value|-> <php-before> <php-after>: the WORDPRESS_CONFIG_EXTRA compose
# makes from the .env (WP_DISALLOW_FILE_EDIT set to <env-value>, or no line for -), run by PHP
# between <php-before> (what wp-config.php defined above it) and <php-after> (the owner's own lines
# below it), with every warning shown. Prints the warnings, then DISALLOW_FILE_EDIT as PHP sees it.
# The test checks for php and docker first: a skip inside "run" would not skip the test.
wp_config_extra_eval() {
  local extra
  [ -f "$DATA/.env" ] || app_prepare
  grep -vE '^WP_DISALLOW_FILE_EDIT=' "$DATA/.env" >"$BATS_TEST_TMPDIR/env.base"
  cat "$BATS_TEST_TMPDIR/env.base" >"$DATA/.env"
  [ "$1" = - ] || printf 'WP_DISALLOW_FILE_EDIT=%s\n' "$1" >>"$DATA/.env"
  extra="$(merged_config compose.yml compose.expose.yml | jq -r '.services.wordpress.environment.WORDPRESS_CONFIG_EXTRA')"
  printf '%s\n%s\n%s\n' "$2" "$extra" "$3" | php -d display_errors=stderr -d error_reporting=-1 -r \
    'eval(stream_get_contents(STDIN)); echo defined("DISALLOW_FILE_EDIT") ? var_export(DISALLOW_FILE_EDIT, true) : "undefined", "\n";' 2>&1
}

# needs_php_and_docker: skip the test unless both are here (CI has both).
needs_php_and_docker() {
  command -v php >/dev/null || skip "php is not installed"
  real_docker >/dev/null || skip "no real docker on this machine"
}

@test "PHP: DISALLOW_FILE_EDIT is true with true in the .env, and undefined with false or no line" {
  needs_php_and_docker
  run wp_config_extra_eval true '' ''
  [ "$output" = true ]
  run wp_config_extra_eval false '' ''
  [ "$output" = undefined ]
  run wp_config_extra_eval - '' ''
  [ "$output" = undefined ]
}

@test "PHP: the site owner's own DISALLOW_FILE_EDIT wins, above or below ours, without a warning" {
  needs_php_and_docker
  # A define above ours (or a hardening plugin's) is kept as it is.
  run wp_config_extra_eval true "define('DISALLOW_FILE_EDIT', false);" ''
  [ "$output" = false ]
  # Below ours, with false or no line in the .env: theirs is the only define.
  run wp_config_extra_eval false '' "define('DISALLOW_FILE_EDIT', true);"
  [ "$output" = true ]
  run wp_config_extra_eval - '' "defined('DISALLOW_FILE_EDIT') || define('DISALLOW_FILE_EDIT', true);"
  [ "$output" = true ]
}

@test "merged config: MariaDB root stays on localhost, upgrades itself and has a real healthcheck" {
  app_prepare
  cfg="$(merged_config compose.yml compose.setup.yml)"
  [ "$(jq -r '.services.db.environment.MARIADB_ROOT_HOST' <<<"$cfg")" = localhost ]
  [ "$(jq -r '.services.db.environment.MARIADB_AUTO_UPGRADE' <<<"$cfg")" = 1 ]
  [ "$(jq -r '.services.db.environment.MARIADB_ROOT_PASSWORD' <<<"$cfg")" = "$(sed -n 's/^DB_ROOT_PASSWORD=//p' "$DATA/.env")" ]
  [ "$(jq -c '.services.db.healthcheck.test' <<<"$cfg")" = '["CMD","healthcheck.sh","--connect","--innodb_initialized"]' ]
  [ "$(jq -r '.services.wordpress.depends_on.db.condition' <<<"$cfg")" = service_healthy ]
  [ "$(jq -r '.services.cli.depends_on.db.condition' <<<"$cfg")" = service_healthy ]
}

@test "the compose files carry no admin password, and only the database passwords from the .env" {
  run grep -hiE 'password' "$APP_DIR"/compose.yml "$APP_DIR"/compose.setup.yml "$APP_DIR"/compose.expose.yml
  [ -n "$output" ]
  while IFS= read -r line; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" == *'${DB_PASSWORD:?'* || "$line" == *'${DB_ROOT_PASSWORD:?'* ]]
  done <<<"$output"
  refute_grep -qiE 'admin_password|ADMIN_PASS|user_pass' "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl"
}

@test "no open signup: nothing turns registration on, and the admin step sets it off explicitly" {
  refute_grep -qiE 'users_can_register[^0-9]*1|WP_ALLOW_MULTISITE|default_role' "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl" "$APP_DIR/app.sh"
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  wp_runs 'option update users_can_register 0$'
  [ "$(cat "$WP/option.users_can_register")" = 0 ]
}

@test "a new site gets /%postname%/ links, set by WP-CLI after the install and before the login check" {
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  run wp_runs 'rewrite structure '
  [ "${#lines[@]}" -eq 1 ]
  [[ "$output" == *" run --rm -T cli wp rewrite structure /%postname%/" ]]
  [ "$(cat "$WP/option.permalink_structure")" = '/%postname%/' ]
  # A soft flush only: the image ships the .htaccess rules, and WP-CLI cannot see Apache's modules.
  refute_grep -qxF -- --hard "$DOCKER_ARGV"
  [ "$(line_of 'cli wp core install ')" -lt "$(line_of 'cli wp rewrite structure ')" ]
  [ "$(line_of 'cli wp rewrite structure ')" -lt "$(line_of 'cli wp eval ')" ]
}

@test "a permalink structure WP-CLI cannot set fails the step, before the login check" {
  app_prepare
  stub_docker
  stub_curl
  WP_REWRITE_RC=1 run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  grep -qF 'wordpress: cannot set the permalink structure' "$(p /var/log/vps-apps-install.log)"
  run wp_runs 'eval '
  [ -z "$output" ]
}

@test "a new site starts without the inactive plugins and themes Site Health asks to remove" {
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  wp_runs 'plugin list --status=inactive --field=name$'
  wp_runs 'theme list --status=inactive --field=name$'
  wp_runs 'plugin delete akismet hello$'
  wp_runs 'theme delete twentytwentythree twentytwentyfour$'
  [ ! -s "$WP/plugin.inactive" ]
  [ ! -s "$WP/theme.inactive" ]
  # The cleanup comes after the install and the permalinks, and before the login check.
  [ "$(line_of 'cli wp rewrite structure ')" -lt "$(line_of 'cli wp plugin list ')" ]
  [ "$(line_of 'cli wp theme delete ')" -lt "$(line_of 'cli wp eval ')" ]
}

@test "only Akismet and Hello Dolly are deleted from the plugins, never another inactive plugin" {
  printf '%s\n' akismet some-plugin hello >"$WP/plugin.inactive"
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  wp_runs 'plugin delete akismet hello$'
  [ "$(cat "$WP/plugin.inactive")" = some-plugin ]
}

@test "a rerun after the cleanup finished changes no link and deletes nothing, and passes" {
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  [ ! -e "$DATA/.new-site" ]
  app_create_admin "$PWF"
  [ "$(wp_runs 'plugin (list|delete) ' | wc -l)" -eq 2 ]
  [ "$(wp_runs 'theme (list|delete) ' | wc -l)" -eq 2 ]
  [ "$(wp_runs 'rewrite structure ' | wc -l)" -eq 1 ]
}

@test "a site that was installed before the step changes no permalink and loses no plugin or theme" {
  # WordPress installed already, with its own links and plugins: someone else's site, or one an
  # earlier run of this step finished with.
  : >"$WP/installed"
  printf '%s' 'x' >"$WP/admin_password"
  printf '%s' '/%year%/%postname%/' >"$WP/option.permalink_structure"
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  run wp_runs '(rewrite|plugin|theme) '
  [ -z "$output" ]
  [ "$(cat "$WP/option.permalink_structure")" = '/%year%/%postname%/' ]
  [ "$(cat "$WP/plugin.inactive")" = $'akismet\nhello' ]
  [ "$(cat "$WP/theme.inactive")" = $'twentytwentythree\ntwentytwentyfour' ]
  [ ! -e "$DATA/.new-site" ]
  # The admin password is still checked and repaired as before.
  [ "$(cat "$WP/admin_password")" = "$(cat "$PWF")" ]
}

@test "a retry after a cut that came after the install still sets the links and cleans up" {
  app_prepare
  stub_docker
  stub_curl
  # The first run installs WordPress, then stops before the links are set.
  WP_REWRITE_RC=1 run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  [ -e "$WP/installed" ]
  [ -e "$DATA/.new-site" ]
  # The retry sees an installed site, but the marker says this step installed it.
  app_create_admin "$PWF"
  [ "$(cat "$WP/option.permalink_structure")" = '/%postname%/' ]
  [ ! -s "$WP/plugin.inactive" ]
  [ ! -s "$WP/theme.inactive" ]
  [ ! -e "$DATA/.new-site" ]
}

@test "the theme cleanup deletes only inactive default themes, never the active theme's parent" {
  printf '%s\n' twentytwentythree my-theme twentytwentyfour >"$WP/theme.inactive"
  # The active theme is a child of twentytwentyfour.
  printf '%s' my-child >"$WP/option.stylesheet"
  printf '%s' twentytwentyfour >"$WP/option.template"
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  wp_runs 'theme delete twentytwentythree$'
  [ "$(cat "$WP/theme.inactive")" = $'my-theme\ntwentytwentyfour' ]
}

@test "no theme is deleted when the active theme or its parent cannot be read" {
  rm "$WP/option.template"
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  run wp_runs 'theme delete '
  [ -z "$output" ]
  grep -qF 'wordpress: could not read the active theme, leaving the themes as they are' "$(p /var/log/vps-apps-install.log)"
  wp_runs 'plugin delete akismet hello$'
}

@test "a cleanup that fails is logged and does not fail the install" {
  app_prepare
  stub_docker
  stub_curl
  WP_LIST_RC=1 app_create_admin "$PWF"
  grep -qF 'wordpress: could not list the inactive plugins, leaving them as they are' "$(p /var/log/vps-apps-install.log)"
  grep -qF 'wordpress: could not list the inactive themes, leaving them as they are' "$(p /var/log/vps-apps-install.log)"
  run wp_runs '(plugin|theme) delete '
  [ -z "$output" ]
  wp_runs 'eval '
}

@test "rc update never changes a live site's links, plugins or themes: app_fill_env runs no WP-CLI" {
  app_prepare
  stub_docker
  app_fill_env "$DATA/.env"
  run grep -F ' run ' "$EVENTS"
  [ -z "$output" ]
  refute_grep -qE 'rewrite|plugin (list|delete)|theme (list|delete)' <(sed -n '/^app_fill_env()/,/^}/p' "$APP_DIR/app.sh")
}

@test "app_up_setup starts the stack with the setup file" {
  app_prepare
  stub_docker
  app_up_setup
  grep -qxF "docker compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.setup.yml --env-file $DATA/.env up -d" "$EVENTS"
}

@test "the admin is created by wp core install on the loopback stack, with the documented arguments" {
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  run wp_runs 'core install '
  [ "${#lines[@]}" -eq 1 ]
  [[ "$output" == "docker compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.setup.yml --env-file $DATA/.env run --rm -T cli wp core install "* ]]
  for a in --url=https://wp.example.com '--title=My WordPress Site' --admin_user=admin \
    --admin_email=admin@wp.example.com --skip-email --prompt=admin_password; do
    grep -qxF -- "$a" "$DOCKER_ARGV"
  done
  refute_grep -qE -- '^--admin_pass(word)?=' "$DOCKER_ARGV"
}

@test "the admin email is the one install.sh settled on (VA_ADMIN_EMAIL), else admin@<host>" {
  app_prepare
  stub_docker
  stub_curl
  VA_ADMIN_EMAIL=owner@example.org app_create_admin "$PWF"
  grep -qxF -- --admin_email=owner@example.org "$DOCKER_ARGV"
}

@test "the password reaches WP-CLI's prompt on stdin, byte for byte, one line" {
  app_prepare
  stub_docker
  stub_curl
  printf '%s' "$NASTY_PW" >"$PWF"
  app_create_admin "$PWF"
  n="$(grep -nE ' run --rm -T cli wp core install ' "$EVENTS" | head -n1 | cut -d: -f1)"
  [ -n "$n" ]
  # The prompt reads one line: the exact bytes and a newline.
  printf '%s\n' "$NASTY_PW" >"$BATS_TEST_TMPDIR/want"
  install_run="$(grep -c ' run ' <(head -n "$n" "$EVENTS"))"
  cmp "$WP/stdin.$install_run" "$BATS_TEST_TMPDIR/want"
  printf '%s' "$NASTY_PW" >"$BATS_TEST_TMPDIR/stored"
  cmp "$WP/admin_password" "$BATS_TEST_TMPDIR/stored"
}

@test "the login is checked afterwards on another path: the raw password on stdin, as wp-login.php compares it" {
  app_prepare
  stub_docker
  stub_curl
  printf '%s' "$NASTY_PW" >"$PWF"
  app_create_admin "$PWF"
  run wp_runs 'eval '
  [ "${#lines[@]}" -eq 1 ]
  last="$(cat "$WP/runs")"
  cmp "$WP/stdin.$last" "$PWF"
  # The check is WordPress's own, for the admin login, with the slashes wp-login.php adds.
  [[ "$WP_ADMIN_CHECK_PHP" == *'get_user_by("login", "admin")'* ]]
  [[ "$WP_ADMIN_CHECK_PHP" == *'wp_check_password(wp_slash($p), $u->user_pass, $u->ID)'* ]]
  [[ "$WP_ADMIN_CHECK_PHP" == *'"administrator"'* ]]
  [[ "$WP_ADMIN_CHECK_PHP" == *'php://stdin'* ]]
}

@test "the password never reaches an argument, the .env, the compose files or the install log" {
  app_prepare
  stub_docker
  stub_curl
  printf '%s' 'Zq9UniqueSecret' >"$PWF"
  app_create_admin "$PWF"
  refute_grep -qF 'Zq9UniqueSecret' "$DOCKER_ARGV" "$EVENTS" "$DATA/.env" "$APP_DIR"/compose*.yml
  # The stub echoes the prompt answer to stdout, as readline can: that output is never kept.
  refute_grep -qF 'Zq9UniqueSecret' "$(p /var/log/vps-apps-install.log)"
  run grep -rlF 'Zq9UniqueSecret' "$DATA"
  [ -z "$output" ]
}

@test "the password stays out of the log when the install fails, even from a PHP stack trace" {
  app_prepare
  stub_docker
  stub_curl
  printf '%s' 'Zq9UniqueSecret' >"$PWF"
  WP_INSTALL_RC=1 run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  refute_grep -qF 'Zq9UniqueS' "$(p /var/log/vps-apps-install.log)"
  grep -qF 'Error establishing a database connection' "$(p /var/log/vps-apps-install.log)"
  grep -qF 'PHP Fatal error:  Uncaught Exception: boom' "$(p /var/log/vps-apps-install.log)"
}

@test "the password stays out of the log when the login check fails, even when echoed whole" {
  app_prepare
  stub_docker
  stub_curl
  printf '%s' 'Zq9UniqueSecret' >"$PWF"
  WP_EVAL_RC=1 run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  refute_grep -qF 'Zq9UniqueS' "$(p /var/log/vps-apps-install.log)"
  grep -qF 'the password itself: <password>' "$(p /var/log/vps-apps-install.log)"
}

@test "the error output is masked before it is cut: a password across the 400-byte cut leaks no part" {
  pw='Zq9UniqueSecret'
  printf '%s' "$pw" >"$PWF"
  # 390 bytes and the newline after the password: its last 9 bytes are inside the last 400.
  printf 'Error: rejected %s%s\n' "$pw" "$(printf 'y%.0s' $(seq 390))" >"$BATS_TEST_TMPDIR/err"
  wp_log_error "wp core install failed" "$BATS_TEST_TMPDIR/err" "$PWF"
  logf="$(p /var/log/vps-apps-install.log)"
  grep -qF 'wordpress: wp core install failed: ' "$logf"
  grep -qF 'yyyy' "$logf"
  for i in $(seq 0 $((${#pw} - 4))); do
    refute_grep -qF "${pw:$i:4}" "$logf"
  done
  # Still the end of the output, at most 400 bytes of it.
  msg="$(sed -n 's/^.* wordpress: wp core install failed: //p' "$logf")"
  [ "${#msg}" -le 400 ]
  [[ "$msg" == *y ]] || [[ "$msg" == *"y " ]]
}

@test "a short error output is logged whole, with the password masked" {
  printf '%s' 'Zq9UniqueSecret' >"$PWF"
  printf 'Error: rejected Zq9UniqueSecret\n' >"$BATS_TEST_TMPDIR/err"
  wp_log_error "wp core install failed" "$BATS_TEST_TMPDIR/err" "$PWF"
  grep -qF 'wordpress: wp core install failed: Error: rejected <password>' "$(p /var/log/vps-apps-install.log)"
}

@test "a failing wp core install fails the step, and nothing after it runs" {
  app_prepare
  stub_docker
  stub_curl
  WP_INSTALL_RC=1 run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  run wp_runs 'eval '
  [ -z "$output" ]
  run wp_runs 'option update'
  [ -z "$output" ]
}

@test "a login check that still fails after the password is set again fails the step, with one reset" {
  app_prepare
  stub_docker
  stub_curl
  WP_EVAL_RC=1 run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  grep -qF 'wordpress: the admin cannot log in' "$(p /var/log/vps-apps-install.log)"
  [ "$(wp_runs 'user update ' | wc -l)" -eq 1 ]
  [ "$(wp_runs 'eval ' | wc -l)" -eq 2 ]
}

@test "a docker failure on the registration setting fails the step" {
  app_prepare
  stub_docker
  stub_curl
  DOCKER_FAIL_MATCH='option update' run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
}

@test "a retry is idempotent: WordPress says it is installed, the admin keeps the first password" {
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  cp "$WP/admin_password" "$BATS_TEST_TMPDIR/first"
  app_create_admin "$PWF"
  cmp "$WP/admin_password" "$BATS_TEST_TMPDIR/first"
  [ "$(wp_runs 'core install ' | wc -l)" -eq 2 ]
  [ "$(wp_runs 'eval ' | wc -l)" -eq 2 ]
  # The login works, so the password is not set again.
  run wp_runs 'user update '
  [ -z "$output" ]
}

@test "a retry repairs a stored password that fails the login check, from the password file on stdin" {
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  # The site is installed, but the admin's stored password is not the one in the file.
  printf '%s' 'Broken-stored-1' >"$WP/admin_password"
  runs_before="$(cat "$WP/runs")"
  : >"$EVENTS"
  : >"$DOCKER_ARGV"
  app_create_admin "$PWF"
  cmp "$WP/admin_password" "$PWF"
  run wp_runs 'user update '
  [ "${#lines[@]}" -eq 1 ]
  [[ "$output" == *" run --rm -T cli wp user update admin --skip-email --prompt=user_pass" ]]
  refute_grep -qE -- '^--user_pass=' "$DOCKER_ARGV"
  # The stub echoes the prompt answer to stdout, as readline can: that output is never kept.
  refute_grep -qF 'Secret123' "$DOCKER_ARGV" "$EVENTS" "$(p /var/log/vps-apps-install.log)"
  # The prompt reads one line: the exact bytes and a newline.
  k="$(grep -c ' run ' <(head -n "$(line_of 'cli wp user update ')" "$EVENTS"))"
  printf '%s\n' 'Secret123' >"$BATS_TEST_TMPDIR/want"
  cmp "$WP/stdin.$((runs_before + k))" "$BATS_TEST_TMPDIR/want"
}

@test "after the password is set again the login is checked again, and only that check ends the step" {
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  printf '%s' 'Broken-stored-1' >"$WP/admin_password"
  : >"$EVENTS"
  app_create_admin "$PWF"
  [ "$(wp_runs 'eval ' | wc -l)" -eq 2 ]
  first_eval="$(line_of 'cli wp eval ')"
  reset="$(line_of 'cli wp user update ')"
  second_eval="$(grep -nE 'cli wp eval ' "$EVENTS" | tail -n1 | cut -d: -f1)"
  [ "$first_eval" -lt "$reset" ] && [ "$reset" -lt "$second_eval" ]
  # The last WP-CLI call is that check, with the raw password on stdin.
  [ "$(grep -n ' run ' "$EVENTS" | tail -n1 | cut -d: -f1)" -eq "$second_eval" ]
  cmp "$WP/stdin.$(cat "$WP/runs")" "$PWF"
}

@test "a retry with another password sets the admin to that password" {
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  printf '%s' 'Other12345' >"$PWF"
  app_create_admin "$PWF"
  [ "$(cat "$WP/admin_password")" = Other12345 ]
}

@test "a failing password reset fails the step, runs no second check and keeps the password out of the log" {
  app_prepare
  stub_docker
  stub_curl
  printf '%s' 'Zq9UniqueSecret' >"$PWF"
  app_create_admin "$PWF"
  printf '%s' 'Broken-stored-1' >"$WP/admin_password"
  : >"$EVENTS"
  WP_UPDATE_RC=1 run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  [ "$(wp_runs 'eval ' | wc -l)" -eq 1 ]
  grep -qF 'wordpress: setting the admin password again failed' "$(p /var/log/vps-apps-install.log)"
  grep -qF 'Error: cannot update: <password>' "$(p /var/log/vps-apps-install.log)"
  refute_grep -qF 'Zq9UniqueS' "$(p /var/log/vps-apps-install.log)"
}

@test "app_create_admin waits for WordPress on loopback, bounded, before any WP-CLI call" {
  app_prepare
  stub_docker
  stub_curl
  echo 2 >"$WP/web_fail"
  app_create_admin "$PWF"
  [ "$(grep -c '^curl .*http://127.0.0.1:8080/wp-login.php' "$EVENTS")" -eq 3 ]
  [ "$(line_of '^curl ')" -lt "$(line_of ' run --rm -T cli ')" ]
  grep -qF -- '--max-time 30' "$EVENTS"
}

@test "app_create_admin fails when WordPress never answers on loopback, and runs no WP-CLI" {
  app_prepare
  stub_docker
  stub_curl
  echo forever >"$WP/web_fail"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
  refute_grep -q ' run ' "$EVENTS"
}

@test "WordPress's own rule takes every password the order form allows, at 8 and 64 characters" {
  app_prepare
  stub_docker
  stub_curl
  for good in Abcdefg1 "$NASTY_PW" "A1$(printf 'x%.0s' $(seq 62))" 'Ab1 with spaces inside'; do
    rm -f "$WP/installed"
    printf '%s' "$good" >"$PWF"
    app_create_admin "$PWF"
    [ "$(cat "$WP/admin_password")" = "$good" ]
    [ ! -e "$(p /root/vps-apps-credentials.txt)" ]
  done
  [ "${#good}" -gt 8 ]
}

@test "a password WP-CLI's one-line prompt cannot carry is replaced by a generated one in the credentials file" {
  app_prepare
  stub_docker
  stub_curl
  cred="$(p /root/vps-apps-credentials.txt)"
  for bad in '' $'Pass\nword1X' $'Tab\tPass1' 'Pässword1x' ' Lead1space' 'Trail1space ' \
    "$(printf 'A1%.0s' $(seq 128))" NUL; do
    if [ "$bad" = NUL ]; then printf 'Abc1\0def' >"$PWF"; else printf '%s' "$bad" >"$PWF"; fi
    rm -f "$WP/installed" "$cred"
    : >"$DOCKER_ARGV"
    app_create_admin "$PWF"
    [ "$(stat -c %a "$cred")" = 600 ]
    sent="$(cat "$WP/admin_password")"
    [[ "$sent" =~ ^Rc9[0-9a-f]{32}$ ]]
    grep -qxF "Password: $sent" "$cred"
    grep -qxF 'Login: admin' "$cred"
    refute_grep -qF "$sent" "$DOCKER_ARGV" "$(p /var/log/vps-apps-install.log)"
  done
  grep -qF 'wordpress: the chosen password cannot be used for WordPress' "$(p /var/log/vps-apps-install.log)"
  # The generated password lives only in the credentials file: no copy is left in the data dir.
  run grep -rlF "$sent" "$DATA"
  [ -z "$output" ]
}

@test "a retry after a fallback keeps the credentials file and uses the password in it" {
  app_prepare
  stub_docker
  stub_curl
  cred="$(p /root/vps-apps-credentials.txt)"
  printf '%s' ' Lead1space' >"$PWF"
  app_create_admin "$PWF"
  cp "$cred" "$BATS_TEST_TMPDIR/cred1"
  sent="$(cat "$WP/admin_password")"
  # Even a password WordPress could take now: the file holds the login that works.
  printf '%s' 'Secret123' >"$PWF"
  app_create_admin "$PWF"
  cmp "$cred" "$BATS_TEST_TMPDIR/cred1"
  [ "$(cat "$WP/admin_password")" = "$sent" ]
  cmp "$WP/stdin.$(cat "$WP/runs")" <(printf '%s' "$sent")
}

@test "app_expose writes the marker, puts the site in app mode and starts the expose file" {
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  app_expose
  [ -f "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = app ]
  grep -qxF "docker compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.expose.yml --env-file $DATA/.env up -d" "$EVENTS"
}

@test "app_expose refuses while WordPress is not installed: install.php never goes public" {
  app_prepare
  stub_docker
  stub_curl
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  [ ! -e "$(p /var/lib/vps-apps/site-mode)" ]
  refute_grep -q compose.expose.yml "$EVENTS"
  wp_runs 'core is-installed$'
}

@test "app_expose refuses while registration is open or cannot be read" {
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  for v in 1 '' 'Error: something'; do
    WP_OPTION_GET="$v" run app_expose
    [ "$status" -ne 0 ]
    [ ! -e "$DATA/exposed" ]
    refute_grep -q compose.expose.yml "$EVENTS"
  done
  DOCKER_FAIL_MATCH='option get' run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
}

@test "app_expose brings the setup stack up and checks WordPress before the expose file starts" {
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  : >"$DATA/exposed"
  : >"$EVENTS"
  app_expose
  setup="$(line_of 'compose.setup.yml.* up -d$')"
  probe="$(line_of '^curl .*127.0.0.1:8080')"
  installed="$(line_of 'cli wp core is-installed$')"
  signup="$(line_of 'cli wp option get users_can_register$')"
  expose="$(line_of 'compose.expose.yml.* up -d$')"
  [ -n "$setup" ] && [ -n "$probe" ] && [ -n "$installed" ] && [ -n "$signup" ] && [ -n "$expose" ]
  [ "$setup" -lt "$probe" ] && [ "$probe" -lt "$installed" ] && [ "$installed" -lt "$signup" ] && [ "$signup" -lt "$expose" ]
}

@test "the whole app sequence: setup, then the admin, then exposure, and only then the labels" {
  app_prepare
  stub_docker
  stub_curl
  app_up_setup
  app_create_admin "$PWF"
  app_expose
  [ "$(line_of 'compose.setup.yml.* up -d$')" -lt "$(line_of 'cli wp core install ')" ]
  [ "$(line_of 'cli wp core install ')" -lt "$(line_of 'cli wp eval ')" ]
  [ "$(line_of 'cli wp eval ')" -lt "$(line_of 'compose.expose.yml.* up -d$')" ]
  # No call before the admin existed named the expose file.
  refute_grep -q compose.expose.yml <(head -n "$(line_of 'cli wp eval ')" "$EVENTS")
}

@test "a failed start in app_expose takes the stack down, drops the marker and shows the failed page" {
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  DOCKER_FAIL_MATCH='compose.expose.yml --env-file' run app_expose
  [ "$status" -ne 0 ]
  grep -q ' down$' "$EVENTS"
  [ ! -e "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = failed ]
  # A retry recovers.
  run app_expose
  [ "$status" -eq 0 ]
  [ -f "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = app ]
}

@test "app_expose fails without exposing when WordPress never answers after the setup stack is up" {
  app_prepare
  stub_docker
  stub_curl
  app_create_admin "$PWF"
  echo forever >"$WP/web_fail"
  : >"$EVENTS"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  refute_grep -q compose.expose.yml "$EVENTS"
}

REST_OK='{"name":"My WordPress Site","url":"https:\/\/wp.example.com","home":"https:\/\/wp.example.com","namespaces":["wp\/v2"]}'

@test "app_ready_check needs WordPress itself over HTTPS on the server's own name, at its HTTPS address" {
  stub_curl
  REST_BODY="$REST_OK" app_ready_check
  grep -qF -- "--resolve wp.example.com:443:127.0.0.1 https://wp.example.com/?rest_route=/" "$EVENTS"
  refute_grep -qE -- ' -k | --insecure' "$EVENTS"
  # WordPress believing it lives on http:// (no HTTPS behind the proxy) is not ready.
  REST_BODY='{"home":"http:\/\/wp.example.com"}' run app_ready_check
  [ "$status" -ne 0 ]
  REST_BODY='<html>installing</html>' run app_ready_check
  [ "$status" -ne 0 ]
  REST_BODY='' run app_ready_check
  [ "$status" -ne 0 ]
  curl() { printf '%s' "$REST_OK"; return 60; }
  run app_ready_check
  [ "$status" -ne 0 ]
}

@test "extra domains are refused with a clear message, and nothing changes" {
  app_prepare
  stub_docker
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/env"
  : >"$EVENTS"
  run app_domain_check www.example.org
  [ "$status" -ne 0 ]
  [[ "$output" == *"https://wp.example.com"* ]]
  [[ "$output" == *"WordPress"* ]]
  run app_domain_added www.example.org
  [ "$status" -ne 0 ]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/env"
  [ ! -s "$EVENTS" ]
}
