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
# First, the needrestart exclusion of this code (lib/needrestart.sh): a server moved to newer code
# runs rc update, not install.sh. A failure there is reported and does not stop the update.
# Once the proxy is up again, rc_update_base brings the rest of the base steps' files to this code.

rc_update() {
  local proxy app_env tmp resolve_app=resolve_env_images
  [ "$#" -eq 0 ] || rc_usage
  rc_load_app
  rc_require_serving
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

  tmp="$(mktemp -d)"
  # What the hook says (on stdout) is held back until every image resolved and both files are
  # written, so it never announces a change that did not happen. What it says on stderr (why it
  # refused, for the apps that refuse a move) is held back too, so on a failure it comes last,
  # after the line that says nothing changed, where the customer reads it.
  if ! { "$resolve_app" "$app_env" "$tmp/app" >"$tmp/said" 2>"$tmp/why" && resolve_env_images "$proxy/.env" "$tmp/proxy"; }; then
    echo "rc update: could not resolve every image digest, or the app refused the update; no image changed" >&2
    cat "$tmp/why" >&2
    rm -rf "$tmp"
    exit 1
  fi
  apply_env_images "$app_env" "$tmp/app"
  apply_env_images "$proxy/.env" "$tmp/proxy"
  cat "$tmp/why" >&2
  cat "$tmp/said"
  rm -rf "$tmp"

  rc_compose pull
  if declare -F app_update_config >/dev/null && ! app_update_config; then
    echo "rc update: could not write the new config files of $VA_APP; the new images are pulled and nothing was restarted, run rc update again" >&2
    exit 1
  fi
  rc_compose up -d
  docker compose -f "$proxy/compose.yml" --env-file "$proxy/.env" pull
  docker compose -f "$proxy/compose.yml" --env-file "$proxy/.env" up -d
  rc_update_base
  if declare -F app_update_check >/dev/null && ! app_update_check; then
    echo "rc update: $VA_APP did not pass its check after the update and was left closed; see $(p /var/log/vps-apps-install.log)" >&2
    exit 1
  fi
  echo "updated"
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
