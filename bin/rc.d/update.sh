#!/usr/bin/env bash
# rc update. Sourced by bin/rc.

# rc_update: re-resolve the digests of the app and the proxy (convention in lib/images.sh), then
# pull and bring both up.
#   1. An app with an app_fill_env hook first adds what a newer release of the app needs to its
#      .env, on its own: a failed image resolution afterwards never leaves the .env without a key
#      the app's compose files need.
#   2. An app with an app_update_env hook writes its own resolved .env (same contract as
#      resolve_env_images: write the new content to the second file, change nothing else, fail when
#      something cannot be resolved). Both .env files are resolved first and written only when both
#      resolved, so a failure leaves every image as it was and nothing is pulled or restarted.
#   3. An app with an app_update_host hook first brings what it keeps on the host (users, systemd
#      units) to what this code needs; a failure stops rc update before any image or .env changes.
#      An app with an app_update_check hook proves, once everything is up, that the app is still safe
#      (the server page's login, for the apps that serve one); a failure makes rc update fail, and the
#      hook itself leaves the app closed.
#   4. An app with an app_update_config hook writes the config files its containers read when they
#      start, once the new images are pulled and before the containers start again (Grafana's data
#      sources). A pull that fails (a Docker Hub limit) stops rc update before them, so no file ever
#      names a container that is not there yet; a failure of the hook stops it before any restart.
#      A hook that returns VA_UPDATE_KEPT (lib/common.sh) kept the app's previous release on purpose
#      (Hermes Agent's new release did not pass its check with the server's settings) and put its
#      .env back: rc update goes on with everything else, then fails at the end with what the hook
#      said on stderr. That reason is said once, last, also when a later step stops rc update (a
#      message of its own, or a command that fails under set -e): an EXIT trap says it then.
#   5. An app with an app_update_lock hook takes its own lock first, the one its other changes take
#      (Hermes Agent's page and timers), held until rc update ends, so no change of theirs runs in
#      between; a failure (another change holds it too long) stops rc update before anything. An
#      app with an app_apply_env hook writes the resolved images to its .env itself (only the image
#      lines, so a setting another change wrote meanwhile is kept), in place of apply_env_images.
#   6. An app with an app_update_code hook is brought to this code when no image can change (step 2
#      failed: a digest that could not be resolved, as at Docker Hub's pull limit, or a release the
#      app refused): a server moved to newer code runs rc update right after the move, and the
#      containers that mount the code (Hermes Agent's) would keep the code they started with. The
#      hook makes them again on the images they have, nothing pulled; rc update still fails, saying
#      no image changed. The base files (rc_update_base) are brought to this code then too: they need
#      no new image.
#   7. An app that brings its own proxy on 80 and 443 (app_own_proxy: Coolify, whose Traefik took the
#      ports from the base proxy) leaves the base proxy alone: its image is not resolved, pulled or
#      started, so it never comes back up against the app's proxy. An app with an app_self_update
#      hook updates itself the way it is made to (Coolify's own upgrade), once its containers are up
#      and before app_update_check; a failure makes rc update fail.
# The app's images and the proxy's are pulled together, before anything restarts. A pull that fails
# puts back the image lines both .env files had, and only those (app_apply_env when the app has it,
# else put_env_images, line by line: a setting another change wrote meanwhile is kept), so nothing
# that starts the app later (a reboot, rc restart, the next rc update when no digest resolves)
# starts an image whose config step 4 never wrote (Hermes Agent: a release whose check never ran
# here); rc update then fails and nothing was restarted.
# First, the needrestart exclusion of this code (lib/needrestart.sh): a server moved to newer code
# runs rc update, not install.sh. A failure there is reported and does not stop the update.
# Once the proxy is up again, rc_update_base brings the rest of the base steps' files to this code.

rc_update() {
  local proxy app_env tmp prev said resolve_app=resolve_env_images own_proxy=no config_rc=0 kept=""
  [ "$#" -eq 0 ] || rc_usage
  rc_load_app
  rc_require_serving
  if declare -F app_update_lock >/dev/null && ! app_update_lock; then
    exit 1
  fi
  needrestart_protect || echo "rc update: could not write $(p /etc/needrestart/conf.d/vps-apps.conf)" >&2
  proxy="$(p /opt/vps-apps-data/proxy)"
  app_env="$(p "/opt/vps-apps-data/$VA_APP/.env")"
  if declare -F app_update_host >/dev/null && ! app_update_host; then
    echo "rc update: could not bring the host side of $VA_APP up to date, nothing changed" >&2
    exit 1
  fi
  if declare -F app_fill_env >/dev/null && ! app_fill_env "$app_env"; then
    echo "rc update: could not add the new settings to $app_env, nothing changed" >&2
    exit 1
  fi
  if declare -F app_update_env >/dev/null; then
    resolve_app=app_update_env
  fi
  if declare -F app_own_proxy >/dev/null && app_own_proxy; then
    own_proxy=yes
  fi

  tmp="$(mktemp -d)"
  # What the hook says (on stdout) is held back until the images are pulled and the app is up again,
  # so it never announces a change that did not happen. What it says on stderr (why it
  # refused, for the apps that refuse a move) is held back too, so on a failure it comes last,
  # after the line that says nothing changed, where the customer reads it; it is printed in every
  # case, a failed pull included, so a hook says there what it has already done (Open WebUI's
  # database copy).
  if ! { "$resolve_app" "$app_env" "$tmp/app" >"$tmp/said" 2>"$tmp/why" &&
    { [ "$own_proxy" = yes ] || resolve_env_images "$proxy/.env" "$tmp/proxy"; }; }; then
    echo "rc update: could not resolve every image digest, or the app refused the update; no image changed" >&2
    cat "$tmp/why" >&2
    rm -rf "$tmp"
    rc_update_base
    if declare -F app_update_code >/dev/null && ! app_update_code "$app_env"; then
      echo "rc update: $VA_APP could not move to this server's code either; run rc update again" >&2
    fi
    exit 1
  fi
  # The .env files as they are before the new images go in: a pull that fails puts them back.
  prev="$tmp/prev"
  mkdir "$prev"
  cp -p "$app_env" "$prev/app"
  [ "$own_proxy" = yes ] || cp -p "$proxy/.env" "$prev/proxy"
  rc_update_images "$app_env" "$tmp/app" "$own_proxy" "$proxy/.env" "$tmp/proxy"
  cat "$tmp/why" >&2
  # What the hook said about the move is said once it happened: after a pull that failed, or a
  # release the app kept (VA_UPDATE_KEPT), it did not.
  said="$(cat "$tmp/said")"

  # An app that runs on the host (no compose file) has no image to pull: its app_self_update updates it.
  if { rc_has_stack && ! compose_run "$app_env" pull; } || { [ "$own_proxy" = no ] && ! proxy_compose pull; }; then
    if rc_restore_images "$app_env" "$prev/app" "$own_proxy" "$proxy/.env" "$prev/proxy"; then
      echo "rc update: the new images could not all be pulled; the .env files name the images they named before and nothing was restarted, run rc update again" >&2
    else
      echo "rc update: the new images could not all be pulled, and the images $app_env named before could not be put back; nothing was restarted, run rc update again before anything restarts $VA_APP" >&2
    fi
    rm -rf "$tmp"
    exit 1
  fi
  rm -rf "$tmp"
  if declare -F app_update_config >/dev/null; then
    tmp="$(mktemp)"
    app_update_config 2>"$tmp" || config_rc=$?
    if [ "$config_rc" -eq "$VA_UPDATE_KEPT" ]; then
      # Said once, at the end, where the customer reads it, whatever step ends rc update.
      kept="$(cat "$tmp")"
      [ -n "$kept" ] || kept="rc update: $VA_APP kept its previous release"
      RC_KEPT_REASON="$kept"
      trap rc_update_say_kept EXIT
    else
      cat "$tmp" >&2
    fi
    rm -f "$tmp"
    if [ "$config_rc" -ne 0 ] && [ "$config_rc" -ne "$VA_UPDATE_KEPT" ]; then
      echo "rc update: could not write the new config files of $VA_APP; the new images are pulled and nothing was restarted, run rc update again" >&2
      exit 1
    fi
  fi
  if rc_has_stack; then
    rc_compose up -d
  fi
  if [ "$own_proxy" = no ]; then
    proxy_compose up -d
  fi
  if [ -n "$said" ] && [ "$config_rc" -ne "$VA_UPDATE_KEPT" ]; then
    printf '%s\n' "$said"
  fi
  rc_update_base
  if declare -F app_self_update >/dev/null && ! app_self_update; then
    echo "rc update: $VA_APP could not update itself; see the lines above and $(p /var/log/vps-apps-install.log)" >&2
    exit 1
  fi
  if declare -F app_update_check >/dev/null && ! app_update_check; then
    echo "rc update: $VA_APP did not pass its check after the update and was left closed; see $(p /var/log/vps-apps-install.log)" >&2
    exit 1
  fi
  if [ -n "$kept" ]; then
    exit 1
  fi
  echo "updated"
}

# rc_update_say_kept: the EXIT trap rc_update sets once a hook kept the app's previous release; says
# the hook's reason (RC_KEPT_REASON) on stderr, once, as the last line, whichever step ended rc update.
rc_update_say_kept() {
  [ -z "${RC_KEPT_REASON:-}" ] || printf '%s\n' "$RC_KEPT_REASON" >&2
  RC_KEPT_REASON=""
}

# rc_update_images <app-env> <app-images> <own-proxy> <proxy-env> <proxy-images>: the image lines of
# <app-images> into the app's .env (app_apply_env when the app has it, else apply_env_images), and
# those of <proxy-images> into the proxy's unless the app brings its own proxy (<own-proxy> yes). Fails
# at the first file that could not be written.
rc_update_images() {
  if declare -F app_apply_env >/dev/null; then
    app_apply_env "$1" "$2" || return 1
  else
    apply_env_images "$1" "$2" || return 1
  fi
  [ "$3" = yes ] || apply_env_images "$4" "$5"
}

# rc_restore_images <app-env> <app-before> <own-proxy> <proxy-env> <proxy-before>: after a failed
# pull, the image lines the .env files had before into them, every other line kept as it is now
# (app_apply_env when the app has it, else put_env_images). Both files are tried; fails when either
# could not be written.
rc_restore_images() {
  local rc=0
  if declare -F app_apply_env >/dev/null; then
    app_apply_env "$1" "$2" || rc=1
  else
    put_env_images "$1" "$2" || rc=1
  fi
  [ "$3" = yes ] || put_env_images "$4" "$5" || rc=1
  return "$rc"
}

# rc_update_base: on a server moved to newer code, the base steps do not run again, so this writes
# what they left that this code changes: the login message (unless it was removed, and executable only
# when it was, so one the customer turned off with chmod -x stays off) and the proxy's
# base Caddyfile, rendered again in app mode (rc update runs only in app mode). Then a status file
# under its old name (lib/steps.sh) moves to the current one, once the proxy serves that name and
# nothing can write the old one; the old login message reads only the old name, so the move needs
# the new message in place. A failure is reported and does not stop the update: the old name keeps
# working for every reader until the next rc update.
rc_update_base() {
  local motd mode=0644 ok=1
  motd="$(p /etc/update-motd.d/99-vps-apps)"
  [ ! -x "$motd" ] || mode=0755
  if [ -e "$motd" ] && ! base_motd "$mode"; then
    echo "rc update: could not write $motd" >&2
    ok=0
  fi
  if ! set_site_mode app; then
    echo "rc update: could not write the proxy's Caddyfile in $(p /etc/vps-apps/caddy)" >&2
    ok=0
  fi
  [ -f "$(status_path_old)" ] || return 0
  if [ "$ok" -eq 0 ] || ! proxy_wait_status || ! status_migrate; then
    echo "rc update: the status file keeps its old name for now; it is served as before, and the next rc update moves it" >&2
  fi
}
