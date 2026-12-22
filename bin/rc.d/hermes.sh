#!/usr/bin/env bash
# rc hermes. Sourced by bin/rc.

rc_hermes_usage() {
  {
    echo "usage: rc hermes setup                Hermes Agent's own setup, for what the server page does not offer"
    echo "       rc hermes page                 a single-use link that opens the server page (10 minutes)"
    echo "       rc hermes webapp public        the Webapp at https://<server>/app/, once a sign-in through Nous Portal or OIDC is set up"
    echo "       rc hermes webapp private       the Webapp through an SSH tunnel only"
    echo "       rc hermes webapp off           no Webapp"
    echo "       rc hermes webapp nous          sign in to the Webapp with Nous Portal (public mode)"
    echo "       rc hermes webapp cancel        stop a Nous Portal sign-in that waits for you"
    echo "       rc hermes webapp password      a password sign-in (private mode only)"
    echo "       rc hermes webapp sign-out      sign every browser out of the Webapp"
    echo "       rc hermes webapp status        the Webapp's mode and sign-in"
    echo "       rc hermes update               Hermes Agent's image to the newest v1 release (daily, by a timer)"
    echo "       rc hermes watch                the start guard's check on the running agent (every fifteen minutes, by a timer)"
    echo "       rc hermes guard                the server page told when the agent's own start passed its guard (run at each start)"
  } >&2
  exit 2
}

# rc_hermes setup: Hermes Agent's own interactive setup (hermes setup), for what the setup page does
# not offer: other AI providers, more chat platforms and every other setting. It runs in a container
# of its own from the agent's image, as the user hermes, with the agent's data. Afterwards the
# lock-down settings are written again and checked (the setup may turn on what the start guard
# refuses), the agent restarts, and the page shows the new settings (app.sh, hermes_setup). Only on a
# Hermes Agent server, once it serves, and in a terminal: the setup asks questions. It holds the lock
# from start to end (hermes_with_lock), so the page's changes wait and the watch skips its turn while
# the customer answers.
# rc_hermes webapp ...: the Webapp's mode and sign-in, as the server page sets them (app.sh), one
# change at a time with the page's (hermes_with_lock). rc_hermes update: app.sh, hermes_update_image.
# rc_hermes page: a single-use link to the server page (app.sh, hermes_page_link), the way in once the
# Webapp has been on the internet (the page no longer takes the root password then).
# rc_hermes watch: the timer's check (app.sh, hermes_watch), quiet and successful while the install
# runs or before the app serves: there is nothing to watch yet. rc_hermes guard: the same, for
# vps-apps-hermes-guard.service (app.sh, hermes_guard_event).
rc_hermes() {
  local status=""
  rc_load_env
  if [ "$VA_APP" != hermes ]; then
    echo "rc hermes: this is Hermes Agent's command, and this server runs $VA_APP" >&2
    exit 2
  fi
  case "${1:-} ${2:-} $#" in
    "setup  1" | "update  1" | "page  1" | "watch  1" | "guard  1" | "webapp public 2" | "webapp private 2" | "webapp off 2" | \
      "webapp nous 2" | "webapp cancel 2" | "webapp password 2" | "webapp sign-out 2" | "webapp status 2") ;;
    *) rc_hermes_usage ;;
  esac
  status="$(status_read)"
  if { [ "$1" = watch ] || [ "$1" = guard ]; } && { [ "$status" = installing ] || [ "$(cat "$(p /var/lib/vps-apps/site-mode)" 2>/dev/null)" != app ]; }; then
    exit 0
  fi
  if [ "$status" = installing ]; then
    echo "rc hermes: the install is still running; use it once rc status says ready" >&2
    exit 1
  fi
  rc_load_app
  rc_require_serving
  case "$1" in
    setup)
      if ! [ -t 0 ] || ! [ -t 1 ]; then
        echo "rc hermes setup: Hermes Agent's setup asks questions; run it in a terminal (ssh -t)" >&2
        exit 2
      fi
      hermes_with_lock hermes_setup || exit 1
      ;;
    update) hermes_with_lock hermes_update_image || exit 1 ;;
    page)
      hermes_page_link || exit 1
      echo "Open it within 10 minutes; it works once, in one browser. Run rc hermes page again for another."
      ;;
    watch) hermes_with_lock_now hermes_watch || exit 1 ;;
    guard) hermes_with_lock_now hermes_guard_event || exit 1 ;;
    webapp) rc_hermes_webapp "$2" ;;
  esac
}

rc_hermes_webapp() {
  local rc=0 settings
  case "$1" in
    status)
      settings="$(hermes_ctl describe </dev/null 2>/dev/null)" || settings=""
      if ! jq -e '.webapp | type == "object"' >/dev/null 2>&1 <<<"$settings"; then
        echo "rc hermes webapp: the agent's settings cannot be read right now (rc status says why)" >&2
        exit 1
      fi
      # shellcheck disable=SC2016 # a jq program, not shell
      jq -r --arg url "https://$VA_HOST$VA_HERMES_WEBAPP_PATH" '.webapp | "mode: " + .mode + "\non: " + (if .enabled then "yes" else "no" end)
        + "\nsign-in: " + ((.signin // []) | if length == 0 then "none" else join(", ") end)
        + (if .mode == "public" then "\naddress: " + $url + "/\nsign-in callback: " + $url + "/auth/callback" else "" end)' <<<"$settings"
      return 0
      ;;
    password)
      if [ "$(hermes_env_get "$(app_data_dir)/.env" HERMES_WEBAPP)" != private ]; then
        echo "rc hermes webapp password: a password sign-in works only in private mode (rc hermes webapp private)" >&2
        exit 1
      fi
      if ! [ -t 0 ] || ! [ -t 1 ]; then
        echo "rc hermes webapp password: it asks for the password; run it in a terminal (ssh -t)" >&2
        exit 2
      fi
      hermes_with_lock rc_hermes_password || rc=$?
      ;;
    nous) hermes_with_lock rc_hermes_nous || rc=$? ;;
    cancel)
      # No lock: the sign-in's wait holds none, and watches for this marker.
      if ! jq -e '.nous' >/dev/null 2>&1 "$(hermes_status_file)"; then
        echo "No Nous Portal sign-in is waiting."
        return 0
      fi
      : >"$(hermes_nous_cancel_marker)" || exit 1
      echo "The Nous Portal sign-in stops within a few seconds."
      ;;
    sign-out)
      hermes_with_lock hermes_signout || rc=$?
      echo "$HERMES_MESSAGE"
      ;;
    *)
      hermes_with_lock hermes_set_mode "$1" || rc=$?
      echo "$HERMES_MESSAGE"
      hermes_refresh_status "Changed over SSH (rc hermes webapp $1)."
      ;;
  esac
  [ "$rc" -eq 0 ] || exit 1
}

# rc_hermes_password: Hermes's own password command in the agent's container, in the terminal (it asks
# for the password twice, and stores a hash), then the agent restarted to serve it.
rc_hermes_password() {
  local rc=0
  app_compose exec --user "$VA_HERMES_UID:$VA_HERMES_UID" -e HOME=/opt/data hermes \
    /opt/hermes/bin/hermes webapp password || return 1
  hermes_restart_agent || rc=$?
  hermes_refresh_status "Changed over SSH (rc hermes webapp password)."
  [ "$rc" -eq 0 ] || { echo "rc hermes webapp password: the agent did not keep running after its restart (rc status says why)" >&2; return 1; }
  echo "The password sign-in is set. Open the Webapp through the SSH tunnel: ssh -N -L 9120:$VA_HERMES_WEB_ADDRESS:9120 root@$VA_HOST, then http://localhost:9120"
}

# rc_hermes_nous: the Nous Portal sign-in (app.sh, hermes_nous_signin), its link and code shown here.
rc_hermes_nous() {
  local rc=0
  echo "Starting the Nous Portal sign-in; the link and the code also show on the server page."
  hermes_nous_signin_tty || rc=$?
  echo "$HERMES_MESSAGE"
  hermes_refresh_status "Changed over SSH (rc hermes webapp nous)."
  return "$rc"
}

# hermes_nous_signin_tty: hermes_nous_signin, printing the link and the code once they are known.
hermes_nous_signin_tty() {
  local f rc=0
  f="$(hermes_status_file)"
  ( for _ in $(seq 1 120); do
      if jq -e '.nous.link' >/dev/null 2>&1 "$f"; then
        jq -r '"Open " + .nous.link + " and enter the code " + .nous.code' "$f"
        exit 0
      fi
      sleep 1
    done ) &
  hermes_nous_signin || rc=$?
  wait || true
  return "$rc"
}
