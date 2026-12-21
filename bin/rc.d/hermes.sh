#!/usr/bin/env bash
# rc hermes setup. Sourced by bin/rc.

# rc_hermes setup: Hermes Agent's own interactive setup (hermes setup), for what the setup page does
# not offer: other AI providers, more chat platforms and every other setting. It runs in a container
# of its own from the agent's image, as the user hermes, with the agent's data. Afterwards the
# lock-down settings are written again and checked (the setup may turn on the web app or the API
# server, which this app keeps off), the agent restarts, and the page shows the new settings
# (app.sh, hermes_setup). Only on a Hermes Agent server, once it serves, and in a terminal: the
# setup asks questions.
rc_hermes() {
  local status=""
  rc_load_env
  if [ "$VA_APP" != hermes ]; then
    echo "rc hermes: this is Hermes Agent's command, and this server runs $VA_APP" >&2
    exit 2
  fi
  if [ "$#" -ne 1 ] || [ "$1" != setup ]; then
    echo "usage: rc hermes setup" >&2
    exit 2
  fi
  status="$(status_read)"
  if [ "$status" = installing ]; then
    echo "rc hermes setup: the install is still running; use it once rc status says ready" >&2
    exit 1
  fi
  rc_load_app
  rc_require_serving
  if ! [ -t 0 ] || ! [ -t 1 ]; then
    echo "rc hermes setup: Hermes Agent's setup asks questions; run it in a terminal (ssh -t)" >&2
    exit 2
  fi
  hermes_setup || exit 1
}
