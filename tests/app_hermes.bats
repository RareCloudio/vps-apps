#!/usr/bin/env bats
# The hermes app: Hermes Agent, its setup page (the shared server page, apps/_page-common), the root
# unit that applies the page's requests, and rc update. The settings code that runs inside the
# agent's container (hermesctl.py, rules.py) and the page itself are unit-tested in
# tests/py/test_hermes.py and tests/py/test_hermes_page.py, run at the end of this file.
load test_helper
load page_helper

setup() {
  root_shadow '!'
  ROOT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  APP_DIR="$ROOT_DIR/apps/hermes"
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
  # shellcheck source=../apps/hermes/app.sh
  . "$APP_DIR/app.sh"
  VA_HOST=hermes-ab12cd.example.com
  export VA_HOST
  DATA="$(p /opt/vps-apps-data/hermes)"
  RUN="$(p /run/vps-apps-hermes)"
  F="$BATS_TEST_TMPDIR/f"
  mkdir -p "$F"
  PWF="$BATS_TEST_TMPDIR/password"
  printf '%s' 'Secret123' >"$PWF"
  # Built at run time, so the CI secret scan does not read a fixture as a real token.
  TG_TOKEN="7123456789:AAH$(printf 'x%.0s' $(seq 32))"
  fake_host
  PAGE_HOST=hermes.example.com
  # The releases Docker Hub lists by default: none past v1.0.8.
  hub_tags v1.0.7 v1.0.8
  # A server with 4 GB of RAM, as the smallest plan (2 vCPU, 4 GB).
  mkdir -p "$(p /proc)"
  printf 'MemTotal:        4015000 kB\nMemFree:          912000 kB\n' >"$(p /proc)/meminfo"
  export VA_HERMES_SETTLE=0 VA_HERMES_POLL=0 VA_HERMES_START_TRIES=5 VA_HERMES_CONNECT_INTERVAL=0 VA_HERMES_CONNECT_TRIES=4
}

# connections <telegram-json>: a describe answer with Telegram set up and this connection.
connections() {
  printf '{"provider":{"name":"openrouter","model":"m","base_url":"","key_set":true},"platforms":{"telegram":{"token_set":true,"allowed_users":["12345"]}},"connections":{"telegram":%s}}\n' "$1"
}

# hub_tags <tag...>: what Docker Hub's tags API lists for the agent's repository, two tags a page,
# through the curl function below, which logs every call in curl.log. It fails with $F/hub_fail, and
# answers $F/hub_body as it is when that file exists.
hub_tags() {
  printf '%s\n' "$@" >"$F/hub_tags"
}

curl() {
  local url="${*: -1}" page=1 re='[?&]page=([0-9]+)'
  printf '%s\n' "$*" >>"$STUB_TMP/curl.log"
  if [[ "$url" != https://hub.docker.com/* ]]; then
    command curl "$@"
    return
  fi
  [ ! -e "$F/hub_fail" ] || return 22
  if [ -e "$F/hub_body" ]; then
    cat "$F/hub_body"
    return
  fi
  [[ ! "$url" =~ $re ]] || page="${BASH_REMATCH[1]}"
  # shellcheck disable=SC2016 # a jq program, not shell
  jq -Rn --argjson page "$page" --arg base "${url%%&page=*}" '[inputs] as $t
    | {count: ($t | length),
       next: (if $page * 2 < ($t | length) then "\($base)&page=\($page + 1)" else null end),
       results: [$t[($page - 1) * 2:$page * 2][] | {name: .}]}' <"$F/hub_tags"
}

teardown() {
  if [ -n "${PAGE_PID:-}" ]; then
    kill "$PAGE_PID" 2>/dev/null || true
    wait "$PAGE_PID" 2>/dev/null || true
  fi
  stop_auth
}

# real_curl: the system curl (the stub is first on PATH).
real_curl() {
  local d
  while IFS= read -r d; do
    [ "$d" = "$BATS_TEST_DIRNAME/stubs" ] && continue
    [ -x "$d/curl" ] && { "$d/curl" "$@"; return; }
  done < <(tr ':' '\n' <<<"$PATH")
  return 127
}

# fake_host: users, ownership and privilege changes as functions, since the tests do not run as
# root (as in tests/app_ghrunner.bats).
fake_host() {
  USERS="$BATS_TEST_TMPDIR/users"
  mkdir -p "$USERS"
  ME_UID="$(command id -u)"
  ME_GID="$(command id -g)"
  useradd() {
    printf 'useradd %s\n' "$*" >>"$STUB_TMP/calls.log"
    : >"$USERS/${*: -1}"
  }
  usermod() { printf 'usermod %s\n' "$*" >>"$STUB_TMP/calls.log"; }
  chown() { printf 'chown %s\n' "$*" >>"$STUB_TMP/calls.log"; }
  # The firewall itself is tested in tests/firewall.bats; here only that it is applied again.
  firewall_apply() {
    printf 'firewall_apply %s\n' "$*" >>"$STUB_TMP/calls.log"
    [ ! -e "$F/firewall_fail" ]
  }
  id() {
    if [ "$#" -eq 2 ] && { [ "$1" = -u ] || [ "$1" = -g ]; }; then
      [ -e "$USERS/$2" ] || return 1
      if [ "$1" = -u ]; then echo "$ME_UID"; else echo "$ME_GID"; fi
      return 0
    fi
    command id "$@"
  }
}

# stub_agent: docker is the stub on PATH, except what runs in the agent's image, answered here and
# logged in docker.log like every call:
#   hermesctl.py apply     its stdin saved in $F/apply_stdin, the pinned allow-lists of the managed
#                          .env at that moment in $F/lists_at_apply; prints a line of Hermes's own
#                          output with the request in it (which must go nowhere), then its message; fails
#                          with a message when $F/apply_fail exists, without one when
#                          $F/apply_silent exists
#   hermesctl.py describe  $F/describe.json, or a default; fails when $F/describe_fail exists.
#                          With $F/describe.seq (one JSON a line), its next line at each call
#                          (the last one again when none is left)
#   hermesctl.py harden,   logged in $F/order; check and precheck refuse (78), with a reason, when
#   check and precheck     $F/check_fail exists, cannot run (1) when $F/check_broken exists, and
#                          cannot check (70: Hermes's code is not what it knows) when
#                          $F/check_unchecked exists; with $F/lockdown_drift (a lock-down key changed
#                          over SSH) check refuses, and harden and precheck (harden first, as the
#                          start) remove it; harden fails, and precheck refuses with the reason (78),
#                          when $F/harden_fail exists
#   hermesctl.py watch     logged in $F/order: the guard's state ($F/watch_guard, or passed), then
#                          as check does (check_fail: 78 with a reason, check_broken, check_unchecked,
#                          check_later: 75, the settings could not be checked this time),
#                          the Webapp's mode and whether it is on from $F/describe.json, and when it
#                          passes the fingerprint (stub_fingerprint)
#   hermesctl.py           logged in $F/order: the guard's state and stub_fingerprint; fails when
#   fingerprint            $F/fingerprint_broken exists
#   hermesctl.py names     logged in $F/order as names, the image it runs from (HERMES_IMAGE) in
#                          $F/names_image; prints $F/names_out, else stub_names; exits with
#                          $F/names_fail's number when it exists
#   python3 in the page    (hermes_password_hash) its stdin in $F/hash_stdin; prints a hash of
#                          Hermes's format ($F/hash_out when it exists); fails when $F/hash_fail exists
#   volume inspect         the agent's data volume's mountpoint: $F/volume when it exists, else fails
#   hermesctl.py           logged in $F/order; the Webapp answers once it was asked more times than
#   webapp-ready           $F/webapp_ready_after says (0: at once)
#   ps -aq ... hermes      (a container of the agent, stopped ones too) 0123abcd, unless $F/agent_gone
#   ps ... service=hermes  (the docker CLI, by its compose labels) 0123abcd, unless $F/agent_down
#   hermesctl.py           logged in $F/order; model-save fails when $F/model_save_fail exists,
#   model-save and         model-restore says it restored something when $F/model_changed exists, and
#                          fails, saying so on stderr, when $F/model_restore_fail exists
#   model-restore
#   hermes backup          (hermesctl.py backup) logged in $F/order, the image it runs from (HERMES_IMAGE) in
#                          $F/backup_image; prints what the real one prints, its archive
#                          hermes-backup-<n>.zip (n counting the backups), or $F/backup_out; fails
#                          when $F/backup_fail exists; rm of one is logged only
#   ps ... hermes          an id, unless $F/agent_down exists
#   cat of the guard file  $F/guard (one state a line, the next one at each call, the last one
#                          again when none is left; refused is followed by $F/guard_reasons),
#                          or "passed"
#   restart hermes         logged in $F/order; fails when $F/restart_fail exists
#   inspect (the start)    "<started at> <restart count>": $F/started, else 2099-01-01T00:00:00Z 0; once
#                          the watch ran and $F/started_after exists, that (Docker restarted it meanwhile)
#   inspect (the state)    "<running> <restarting> <restart count>": $F/state_now when it exists;
#                          once the agent was restarted and $F/state_after exists, its next line at each call (the last one
#                          again when none is left), else "true false 0"
#   inspect (the image)    the image the agent runs: $F/agent_image, else the one the .env names;
#                          its label vps-apps.image-ref: $F/agent_ref when $F/agent_image exists
#                          (none: a container made before the label), else the .env's tag
#   up -d hermes           logged in $F/order as recreate; fails when $F/restart_fail exists
#   up -d (hermes too)     the image the agent is started from (HERMES_IMAGE as compose gets it)
#                          appended to $F/up_image
#   the Webapp's network   network inspect prints $F/web_network (absent: no such network);
#                          network create writes it as Docker would report the network made, and
#                          fails when $F/web_create_fail exists
#   the proxy's container  ps by its compose labels prints 5678ef01, unless $F/proxy_down exists;
#                          its address on the Webapp's network is $F/proxy_ip (empty: not on it);
#                          network connect --ip and disconnect change it, connect fails when
#                          $F/connect_fail exists
#   the route's container  ps (-q or -aq) by its compose labels prints 9a8b7c6d while $F/route_up
#                          exists; up -d route (logged in $F/order as route) makes it, and fails
#                          when $F/route_fail exists; rm -f 9a8b7c6d removes it
# stub_fingerprint: hermesctl.py fingerprint's answer in the stub: what the check reads, as the
# stub keeps it (the Webapp's settings, $F/settings, and the check's own outcome).
stub_fingerprint() {
  { cat "$F/describe.json" "$F/settings" 2>/dev/null; ls "$F" | grep -x 'check_fail\|check_unchecked\|check_broken\|check_later'; } |
    sha256sum | cut -d ' ' -f 1
}

# stub_names: what hermesctl.py names prints by default in the stub: access names of the floor and of a
# platform the floor does not have (zulip), then the platforms.
stub_names() {
  printf '%s\n' TELEGRAM_ALLOWED_USERS TELEGRAM_ALLOW_ALL_USERS ZULIP_ALLOWED_USERS ZULIP_ALLOW_ALL_USERS ZULIP_DM_POLICY \
    platform:telegram platform:zulip
}

# stub_hash: a hash of the format Hermes's basic provider checks (hash_password, v1.0.8).
stub_hash() {
  printf 'scrypt$16384$8$1$%s==$%s=\n' "$(printf 'A%.0s' $(seq 22))" "$(printf 'B%.0s' $(seq 43))"
}

# start_mark <file>: the start the stub's inspect says, from <file> or its default.
start_mark() {
  cat "$1" 2>/dev/null || echo "2099-01-01T00:00:00Z 0"
}

stub_agent() {
  docker() {
    case "$*" in
      *"/hermesctl.py apply")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        cat >"$F/apply_stdin"
        grep -E '^(TELEGRAM|DISCORD|SLACK)_ALLOWED_USERS=' "$DATA/managed/.env" >"$F/lists_at_apply" 2>/dev/null || true
        printf 'hermes says: %s\n' "$(cat "$F/apply_stdin")"
        [ ! -e "$F/apply_silent" ] || return 1
        if [ -e "$F/apply_fail" ]; then
          echo "hermesctl: Paste the Telegram token: none is saved yet."
          return 1
        fi
        echo "hermesctl: Telegram is set up for 1 allowed user(s)."
        ;;
      *"/hermesctl.py describe")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        [ ! -e "$F/describe_fail" ] || return 1
        if [ -e "$F/describe.seq" ]; then
          echo x >>"$F/described"
          sed -n "$(wc -l <"$F/described")p" "$F/describe.seq" | grep . || tail -n 1 "$F/describe.seq"
          return 0
        fi
        cat "$F/describe.json" 2>/dev/null ||
          echo '{"provider":{"name":"openrouter","model":"m","base_url":"","key_set":true},"platforms":{"telegram":{"token_set":true,"allowed_users":["12345"]}}}'
        ;;
      *"/hermesctl.py model-save" | *"/hermesctl.py model-restore")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        echo "${*: -1}" >>"$F/order"
        if [ "${*: -1}" = model-save ]; then
          [ ! -e "$F/model_save_fail" ]
          return
        fi
        if [ -e "$F/model_restore_fail" ]; then
          echo "hermesctl: the AI provider could not be put back (OSError); its snapshot is kept for the next try (the next apply or start)" >&2
          return 1
        fi
        [ ! -e "$F/model_changed" ] || echo "hermesctl: restored the model settings and the active provider"
        ;;
      *"/hermesctl.py harden" | *"/hermesctl.py check" | *"/hermesctl.py precheck")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        echo "${*: -1}" >>"$F/order"
        if [ "${*: -1}" != check ]; then
          # harden, and precheck, which runs harden first as the start does.
          if [ -e "$F/harden_fail" ]; then
            [ "${*: -1}" = precheck ] || return 1
            echo "vps-apps: refusing to start Hermes Agent: the lock-down settings could not be written into config.yaml (SystemExit)" >&2
            return 78
          fi
          rm -f "$F/lockdown_drift"
          [ "${*: -1}" = precheck ] || return 0
        fi
        if [ -e "$F/check_broken" ]; then
          echo "OCI runtime exec failed" >&2
          return 1
        fi
        if [ -e "$F/check_unchecked" ]; then
          echo "vps-apps: the settings could not be checked: Hermes Agent's code is not what this check knows (ImportError: x)" >&2
          return 70
        fi
        if [ -e "$F/check_later" ] && [ "${*: -1}" = precheck ]; then
          echo "vps-apps: the settings could not be checked this time (OSError); try again" >&2
          return 75
        fi
        if [ -e "$F/check_fail" ]; then
          echo "vps-apps: refusing to start Hermes Agent: strangers get an answer (unauthorized_dm_behavior is not ignore)" >&2
          return 78
        fi
        if [ -e "$F/lockdown_drift" ]; then
          echo "vps-apps: refusing to start Hermes Agent: a lock-down setting was changed: security.redact_secrets is not true (each start sets it back)" >&2
          return 78
        fi
        ;;
      *"/hermesctl.py names")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        echo names >>"$F/order"
        printf '%s\n' "${HERMES_IMAGE:-}" >>"$F/names_image"
        if [ -e "$F/names_fail" ]; then
          echo "vps-apps: the settings could not be checked: Hermes Agent's code is not what this file knows (x)" >&2
          return "$(cat "$F/names_fail")"
        fi
        cat "$F/names_out" 2>/dev/null || stub_names
        ;;
      *" exec -T page python3 -I -c "*)
        local all="$*"
        printf '%s\n' "${all%% -c *} -c <code>" >>"$STUB_TMP/docker.log"
        cat >"$F/hash_stdin"
        [ ! -e "$F/hash_fail" ] || return 3
        cat "$F/hash_out" 2>/dev/null || stub_hash
        ;;
      "volume inspect -f {{.Mountpoint}} vps-apps-hermes_data")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        cat "$F/volume" 2>/dev/null
        ;;
      "inspect --format {{.State.StartedAt}} {{.RestartCount}} 0123abcd")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        start_mark "$F/started"
        ;;
      "inspect --format {{.State.Running}} {{.State.Restarting}} {{.State.StartedAt}} {{.RestartCount}} 0123abcd")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        local run_state
        run_state="$(cut -d ' ' -f 1,2 "$F/state_now" 2>/dev/null)" || true
        if [ -e "$F/started_after" ] && grep -qx watch "$F/order" 2>/dev/null; then
          echo "${run_state:-true false} $(start_mark "$F/started_after")"
        else
          echo "${run_state:-true false} $(start_mark "$F/started")"
        fi
        ;;
      *"/hermesctl.py webapp-ready")
        echo webapp-ready >>"$F/order"
        echo x >>"$F/webapp_asked"
        [ "$(wc -l <"$F/webapp_asked")" -gt "$(cat "$F/webapp_ready_after" 2>/dev/null || echo 0)" ]
        ;;
      *"/hermesctl.py fingerprint")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        echo fingerprint >>"$F/order"
        [ ! -e "$F/fingerprint_broken" ] || return 1
        jq -cn --arg g "$(cat "$F/watch_guard" 2>/dev/null || echo passed)" --arg f "$(stub_fingerprint)" '{guard: $g, fingerprint: $f}'
        ;;
      *"/hermesctl.py watch")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        echo watch >>"$F/order"
        # The container stopped while the check ran: docker exec fails, and no container of it runs.
        if [ -e "$F/gone_on_watch" ]; then
          : >"$F/agent_down"
          echo "Error response from daemon: container 0123abcd is not running" >&2
          return 1
        fi
        [ ! -e "$F/check_broken" ] || return 1
        # Killed (137, the OOM killer) or any other exit, with no outcome printed.
        [ ! -e "$F/watch_exit" ] || return "$(cat "$F/watch_exit")"
        # Bytes before the outcome (a line Hermes's code printed): only the last line is the JSON.
        [ ! -e "$F/watch_prefix" ] || cat "$F/watch_prefix"
        local wg
        wg="$(cat "$F/watch_guard" 2>/dev/null || echo passed)"
        if [ -e "$F/check_later" ] && [ "$wg" = passed ]; then
          echo "vps-apps: the settings could not be checked this time: the check took longer than 300 seconds and was stopped (a file it reads may never answer); try again" >&2
          echo '{"guard":"passed","reasons":[],"unchecked":"the settings could not be checked this time: the check took longer than 300 seconds and was stopped (a file it reads may never answer)","webapp":{"mode":"","enabled":false}}'
          return 75
        fi
        if [ -e "$F/check_unchecked" ] && [ "$wg" = passed ]; then
          echo "vps-apps: the settings could not be checked: Hermes Agent's code is not what this check knows (gateway.config.load_gateway_config is gone)" >&2
          echo '{"guard":"passed","reasons":[],"unchecked":"the settings could not be checked: Hermes Agent'"'"'s code is not what this check knows (gateway.config.load_gateway_config is gone)","webapp":{"mode":"","enabled":false}}'
          return 70
        fi
        if [ "$wg" != passed ]; then
          jq -cn --arg g "$wg" '{guard: $g, reasons: [], webapp: {mode: "", enabled: false}}'
          return 0
        fi
        if [ -e "$F/check_fail" ]; then
          echo '{"guard":"passed","reasons":["strangers get an answer (unauthorized_dm_behavior is not ignore)"],"webapp":{"mode":"public","enabled":true}}'
          return 78
        fi
        jq -c --arg f "$(stub_fingerprint)" '{guard: "passed", reasons: [], fingerprint: $f,
          webapp: {mode: (.webapp.mode // "off"), enabled: (.webapp.enabled // false)}}' "$F/describe.json" 2>/dev/null ||
          jq -cn --arg f "$(stub_fingerprint)" '{guard: "passed", reasons: [], fingerprint: $f, webapp: {mode: "off", enabled: false}}'
        ;;
      "ps -q --filter label=com.docker.compose.project=vps-apps-hermes --filter label=com.docker.compose.service=hermes")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        [ -e "$F/agent_down" ] || echo 0123abcd
        ;;
      "ps -aq --filter label=com.docker.compose.project=vps-apps-hermes --filter label=com.docker.compose.service=hermes")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        [ -e "$F/agent_gone" ] || echo 0123abcd
        ;;
      *" hermes-run -I /opt/vps-apps/hermesctl.py backup")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        echo backup >>"$F/order"
        printf '%s\n' "${HERMES_IMAGE:-}" >>"$F/backup_image"
        if [ -e "$F/backup_fail" ]; then
          echo "Error: [Errno 28] No space left on device: '/opt/data/hermes-backup-x.zip'"
          return 1
        fi
        if [ -e "$F/backup_out" ]; then
          cat "$F/backup_out"
          return 0
        fi
        # As hermes backup -k 3 prints it (v1.0.8, checked on the real image): the archive it made,
        # then, past the third, a count of the older ones it pruned, never their names.
        n="$(wc -l <"$F/backup_image")"
        printf 'Scanning ~/. ...\nBacking up 6 files ...\n\nBackup complete: /opt/data/backups/hermes-backup-%s.zip\n  Files:       6\n\n  Excluded directories:\n    backups/\n\nRestore with: hermes import hermes-backup-%s.zip\n' "$n" "$n"
        [ "$n" -le 3 ] || echo "  Pruned 1 older hermes-backup-*.zip (keeping 3)."
        ;;
      *" --entrypoint rm hermes-run -f -- /opt/data/"*)
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        ;;
      *" exec -T hermes cat /opt/vps-apps-state/guard")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        [ ! -e "$F/agent_down" ] || return 1
        if [ -e "$F/guard" ]; then
          echo x >>"$F/guarded"
          local state
          state="$(sed -n "$(wc -l <"$F/guarded")p" "$F/guard")"
          [ -n "$state" ] || state="$(tail -n 1 "$F/guard")"
          echo "$state"
          [ "$state" != refused ] || cat "$F/guard_reasons" 2>/dev/null
          return 0
        fi
        echo passed
        ;;
      *" ps -q hermes")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        [ -e "$F/agent_down" ] || echo 0123abcd
        ;;
      # The code the running agent and page mount: this code's, else $F/agent_code and $F/page_code.
      *" exec -T hermes cat /opt/vps-apps/hermesctl.py /opt/vps-apps/rules.py")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        [ ! -e "$F/agent_down" ] || return 1
        cat "$F/agent_code" 2>/dev/null || cat "$APP_DIR/hermesctl.py" "$APP_DIR/rules.py"
        ;;
      *" exec -T page cat /app/hermes/page.py /app/hermes/rules.py /app/_page-common/pagelib.py")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        cat "$F/page_code" 2>/dev/null || cat "$APP_DIR/page.py" "$APP_DIR/rules.py" "$APP_DIR/../_page-common/pagelib.py"
        ;;
      "inspect --format {{.State.Running}} {{.State.Restarting}} {{.RestartCount}} 0123abcd")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        if [ -e "$F/state_now" ]; then
          cat "$F/state_now"
        elif [ -e "$F/state_after" ] && grep -qx restart "$F/order" 2>/dev/null; then
          echo x >>"$F/inspected"
          sed -n "$(wc -l <"$F/inspected")p" "$F/state_after" | grep . || tail -n 1 "$F/state_after"
        else
          echo "true false 0"
        fi
        ;;
      "inspect --format {{.Config.Image}} 0123abcd")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        cat "$F/agent_image" 2>/dev/null || hermes_env_get "$DATA/.env" HERMES_IMAGE
        ;;
      "inspect --format {{index .Config.Labels \"vps-apps.image-ref\"}} 0123abcd")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        if [ -e "$F/agent_image" ]; then
          cat "$F/agent_ref" 2>/dev/null || echo "<no value>"
        else
          hermes_env_get "$DATA/.env" HERMES_IMAGE_REF
        fi
        ;;
      *" hermes-run setup")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        echo setup >>"$F/order"
        ;;
      *" ps --status running -q hermes")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        [ -e "$F/agent_down" ] || echo 0123abcd
        ;;
      *" restart hermes")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        echo restart >>"$F/order"
        [ ! -e "$F/restart_fail" ]
        ;;
      *" pull hermes")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        [ ! -e "$F/pull_fail" ]
        ;;
      *" up -d hermes")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        echo recreate >>"$F/order"
        printf '%s\n' "${HERMES_IMAGE:-$(hermes_env_get "$DATA/.env" HERMES_IMAGE)}" >>"$F/up_image"
        [ ! -e "$F/restart_fail" ]
        ;;
      "network inspect --format "*" vps-apps-hermes-web")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        cat "$F/web_network" 2>/dev/null
        ;;
      "network create "*" vps-apps-hermes-web")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        [ ! -e "$F/web_create_fail" ] || return 1
        echo "true 172.30.255.0/29 172.30.255.1 vps-hermes1" >"$F/web_network"
        ;;
      "ps -q --filter label=com.docker.compose.project=vps-apps-proxy --filter label=com.docker.compose.service=caddy")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        [ -e "$F/proxy_down" ] || echo 5678ef01
        ;;
      "inspect --format {{with index .NetworkSettings.Networks \"vps-apps-hermes-web\"}}{{.IPAddress}}{{end}} 5678ef01")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        cat "$F/proxy_ip" 2>/dev/null || true
        ;;
      "network connect --ip "*" vps-apps-hermes-web 5678ef01")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        [ ! -e "$F/connect_fail" ] || return 1
        printf '%s\n' "$4" >"$F/proxy_ip"
        ;;
      "network disconnect -f vps-apps-hermes-web 5678ef01")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        rm -f "$F/proxy_ip"
        ;;
      "ps -q --filter label=com.docker.compose.project=vps-apps-hermes --filter label=com.docker.compose.service=route" | \
        "ps -aq --filter label=com.docker.compose.project=vps-apps-hermes --filter label=com.docker.compose.service=route")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        [ ! -e "$F/route_up" ] || echo 9a8b7c6d
        ;;
      *" up -d")
        printf '%s\n' "${HERMES_IMAGE:-$(hermes_env_get "$DATA/.env" HERMES_IMAGE)}" >>"$F/up_image"
        command docker "$@"
        ;;
      *" up -d route")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        echo route >>"$F/order"
        [ ! -e "$F/route_fail" ] || return 1
        : >"$F/route_up"
        ;;
      "rm -f 9a8b7c6d")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        rm -f "$F/route_up"
        ;;
      *) command docker "$@" ;;
    esac
  }
}

# Docker Desktop reached from WSL is a Windows binary and wants Windows paths; elsewhere a no-op.
native_path() {
  if command -v wslpath >/dev/null; then wslpath -w "$1"; else echo "$1"; fi
}

# merged_config <file...>: the compose files as docker compose merges them; with MERGED_PROFILE set,
# with that profile on (the route's, webapp).
merged_config() {
  local docker f
  local -a args=()
  docker="$(real_docker)" || { echo "merged_config needs a real docker: start the test with need_real_docker" >&2; return 1; }
  for f in "$@"; do args+=(-f "$(native_path "$APP_DIR/$f")"); done
  [ -z "${MERGED_PROFILE:-}" ] || args+=(--profile "$MERGED_PROFILE")
  "$docker" compose "${args[@]}" --env-file "$(native_path "$DATA/.env")" config --format json
}

# label <cfg> <name> [service]: a label of the page (or the service named) as Docker gets it
# (compose config writes $ as $$).
label() {
  jq -r --arg l "$2" --arg s "${3:-page}" '.services[$s].labels[$l] // "" | gsub("\\$\\$"; "$")' <<<"$1"
}

prepared() {
  stub_agent
  app_prepare
}

with_login() {
  prepared
  app_create_admin "$PWF"
}

# start_page: page.py on 127.0.0.1, a free port, with the real password check, its inbox and status
# in the test's directory. VA_PAGE_PORT is its port, for page_exec_here.
start_page() {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  start_auth "$(p /run/vps-apps-auth/auth.sock)"
  PAGE_INBOX="$BATS_TEST_TMPDIR/inbox"
  PAGE_LOG="$BATS_TEST_TMPDIR/page.log"
  mkdir -p "$PAGE_INBOX"
  HERMES_PAGE_INBOX="$PAGE_INBOX" HERMES_PAGE_STATUS="$BATS_TEST_TMPDIR/status.json" HERMES_PAGE_BIND=127.0.0.1 \
    HERMES_PAGE_PORT=0 PAGE_AUTH_SOCKET="$(p /run/vps-apps-auth/auth.sock)" \
    python3 -I "$APP_DIR/page.py" 2>"$PAGE_LOG" 3>&- &
  PAGE_PID=$!
  wait_listening "$PAGE_LOG"
  PAGE_URL="http://127.0.0.1:$PAGE_PORT"
  VA_PAGE_PORT="$PAGE_PORT"
  export VA_PAGE_PORT
}

# page_exec_here: "docker compose ... exec -T page <command...>" runs the command here, against the
# page start_page started; everything else goes to stub_agent.
page_exec_here() {
  stub_agent
  eval "agent_$(declare -f docker)"
  docker() {
    if [[ " $* " == *" exec -T page "* ]]; then
      local -a rest=("$@")
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      while [ "${#rest[@]}" -gt 0 ] && [ "${rest[0]}" != page ]; do rest=("${rest[@]:1}"); done
      "${rest[@]:1}"
      return
    fi
    agent_docker "$@"
  }
}

# queue_request <json>: a request in the inbox, as the page writes it.
queue_request() {
  printf '%s' "$1" >"$RUN/inbox/request"
  chmod 0600 "$RUN/inbox/request"
}

status_field() {
  jq -r ".$1" "$DATA/status/status.json"
}

# --- Install --------------------------------------------------------------------------------

@test "app_prepare writes a 0600 .env with Hermes and the page pinned by digest, their refs, the page user and the host" {
  prepared
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  want="$(printf '%s' nousresearch/hermes-agent:v1.0.8 | sha256sum | cut -d' ' -f1)"
  grep -qxF "HERMES_IMAGE=nousresearch/hermes-agent@sha256:$want" "$DATA/.env"
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.8' "$DATA/.env"
  want="$(printf '%s' python:3.14-alpine | sha256sum | cut -d' ' -f1)"
  grep -qxF "PAGE_IMAGE=python@sha256:$want" "$DATA/.env"
  grep -qxF 'PAGE_IMAGE_REF=python:3.14-alpine' "$DATA/.env"
  grep -qxF "PAGE_UID=$ME_UID" "$DATA/.env"
  grep -qxF "PAGE_GID=$ME_GID" "$DATA/.env"
  grep -qxF 'VA_SITE_ADDRS="hermes-ab12cd.example.com"' "$DATA/.env"
  # The agent's memory limit: the server's RAM (3920 MB) less 512 MB for the host and the page.
  grep -qxF 'HERMES_MEM_LIMIT=3408m' "$DATA/.env"
  # The Webapp: public by default, at the server's own name, which its route serves (VA_HOST).
  grep -qxF 'HERMES_WEBAPP=public' "$DATA/.env"
  grep -qxF 'HERMES_WEBAPP_URL=https://hermes-ab12cd.example.com/app' "$DATA/.env"
  grep -qxF 'VA_HOST=hermes-ab12cd.example.com' "$DATA/.env"
  refute_grep -q '^HERMES_ROOT_UPSTREAM=' "$DATA/.env"
  refute_grep -q '@[A-Z_]*@' "$DATA/.env"
  # The code the agent's and the page's containers mount, by its SHA-256 (compose.yml, VPS_APPS_CODE).
  grep -qxF "HERMES_CODE=$(hermes_check_code)" "$DATA/.env"
  grep -qxF "PAGE_CODE=$(hermes_page_code)" "$DATA/.env"
  # No secret of any kind: the agent's own live in its volume.
  [ "$(grep -c . "$DATA/.env")" = 13 ]
}

@test "a second app_prepare keeps the .env byte for byte and resolves nothing" {
  with_login
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/first"
  : >"$STUB_TMP/docker.log"
  app_prepare
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/first"
  refute_grep -q imagetools "$STUB_TMP/docker.log"
}

@test "hermes_env_set sets every key given in one write: never a .env with one image line new and the other old" {
  printf 'A=1\nHERMES_IMAGE=old@sha256:1\nB=2\nHERMES_IMAGE_REF=old:v1.0.8\n' >"$F/env"
  chmod 644 "$F/env"
  inode="$(stat -c %i "$F/env")"
  # Count the renames into place: one, so nothing ever reads the pair half written.
  write_atomic() { echo x >>"$F/writes"; command cat >"$F/.w" && chmod "$2" "$F/.w" && mv -f "$F/.w" "$1"; }
  hermes_env_set "$F/env" HERMES_IMAGE new@sha256:2 HERMES_IMAGE_REF new:v1.0.9
  [ "$(wc -l <"$F/writes")" -eq 1 ]
  [ "$(cat "$F/env")" = "A=1
HERMES_IMAGE=new@sha256:2
B=2
HERMES_IMAGE_REF=new:v1.0.9" ]
  [ "$(stat -c %a "$F/env")" = 600 ]
  [ "$(stat -c %i "$F/env")" != "$inode" ]
  # A value with a slash, an ampersand or a backslash is kept as it is; an odd count of arguments fails.
  hermes_env_set "$F/env" B 'a/b&c\d'
  grep -qxF 'B=a/b&c\d' "$F/env"
  run hermes_env_set "$F/env" A 1 B
  [ "$status" -ne 0 ]
}

@test "a new server gets the highest v1.x.y release Docker Hub lists, across its pages; never v2, a pre-release, latest or stable" {
  hub_tags latest stable v1.0.8 v1.0.10 v1.2.0-rc1 v2.0.0 v1.0.9 v1.1.3 v1.1.12 main v10.0.0 v1.1.12.1
  prepared
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.1.12' "$DATA/.env"
  want="$(printf '%s' nousresearch/hermes-agent:v1.1.12 | sha256sum | cut -d' ' -f1)"
  grep -qxF "HERMES_IMAGE=nousresearch/hermes-agent@sha256:$want" "$DATA/.env"
  # The tags API, filtered to v1. names, every page read (six pages of two).
  grep -qxF 'https://hub.docker.com/v2/repositories/nousresearch/hermes-agent/tags?page_size=100&name=v1.&page=6' \
    <(sed 's/.* //' "$STUB_TMP/curl.log")
  grep -qF -- '--max-time' "$STUB_TMP/curl.log"
  refute_grep -qE 'hermes-agent:(v?2|v10|latest|stable|main|canary|v1\.2\.0-rc1)' "$STUB_TMP/docker.log"
  refute_grep -qE 'hermes-agent:(latest|stable)|:latest' "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl" "$APP_DIR/app.sh"
  grep -qF 'image: ${HERMES_IMAGE:-nousresearch/hermes-agent:v1.0.8}' "$APP_DIR/compose.yml"
}

@test "the lookup never moves back, stays where it is and says so when Docker Hub cannot be listed, and fails off the v1 line" {
  stub_agent
  hub_tags v1.0.8 v1.0.9
  out="$(hermes_newest nousresearch/hermes-agent:v1.1.0 2>"$F/err")"
  [ "${out%% *}" = nousresearch/hermes-agent:v1.1.0 ]
  [ ! -s "$F/err" ]
  : >"$F/hub_fail"
  out="$(hermes_newest nousresearch/hermes-agent:v1.0.8 2>"$F/err")"
  [ "${out%% *}" = nousresearch/hermes-agent:v1.0.8 ]
  [ "$(cat "$F/err")" = "hermes: could not list Hermes Agent's releases on Docker Hub, so it stays at nousresearch/hermes-agent:v1.0.8" ]
  # A new server still installs, on the release this code names.
  prepared
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.8' "$DATA/.env"
  rm -f "$F/hub_fail"
  # A page that is not the API's answer, or a next page off Docker Hub, is a listing that failed.
  for body in 'not json' '{"results":"v1.9.9"}' '{"next":null}' \
    '{"results":[{"name":"v1.9.9"}],"next":"https://example.com/v2/repositories/x/tags?page=2"}'; do
    printf '%s\n' "$body" >"$F/hub_body"
    out="$(hermes_newest nousresearch/hermes-agent:v1.0.8 2>"$F/err")"
    [ "${out%% *}" = nousresearch/hermes-agent:v1.0.8 ]
    grep -qF 'could not list' "$F/err"
  done
  run hermes_newest nousresearch/hermes-agent:v2.0.0
  [ "$status" -ne 0 ]
  : >"$STUB_TMP/inspect_fail"
  run hermes_newest nousresearch/hermes-agent:v1.0.8
  [ "$status" -ne 0 ]
}

@test "a listed release whose digest does not resolve keeps the one there" {
  stub_agent
  hub_tags v1.0.8 v1.0.9
  printf 'agent:v1.0.9\n' >"$STUB_TMP/inspect_fail_match_tags"
  out="$(hermes_newest nousresearch/hermes-agent:v1.0.8 2>"$F/err")"
  [ "${out%% *}" = nousresearch/hermes-agent:v1.0.8 ]
  grep -qF 'nousresearch/hermes-agent:v1.0.9 cannot be resolved, so it stays at nousresearch/hermes-agent:v1.0.8' "$F/err"
}

@test "an image that cannot be resolved fails app_prepare and leaves no .env" {
  stub_agent
  : >"$STUB_TMP/inspect_fail"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/.env" ]
}

@test "the agent's memory limit is the server's RAM less 512 MB, at least 256 MB, with 1024 processes at most" {
  printf 'MemTotal:         524288 kB\n' >"$(p /proc)/meminfo"
  prepared
  grep -qxF 'HERMES_MEM_LIMIT=256m' "$DATA/.env"
  grep -qxF '  mem_limit: ${HERMES_MEM_LIMIT:-3328m}' "$APP_DIR/compose.yml"
  [ "$(grep -c '^  pids_limit: 1024$' "$APP_DIR/compose.yml")" = 1 ]
  # Chromium, for the agent's web tools, needs more shared memory than Docker's 64 MB.
  [ "$(grep -c '^  shm_size: 1g$' "$APP_DIR/compose.yml")" = 1 ]
  grep -qxF 'HERMES_MEM_LIMIT=@HERMES_MEM_LIMIT@' "$APP_DIR/env.tmpl"
  # Without the RAM to go by, nothing is written.
  rm -f "$DATA/.env" "$(p /proc)/meminfo"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/.env" ]
}

@test "app_fill_env adds the memory limit and the Webapp's keys to a server installed before them, keeps every other line, and changes nothing twice" {
  prepared
  grep -v '^HERMES_MEM_LIMIT=\|^HERMES_WEBAPP\|^VA_HOST=' "$DATA/.env" >"$F/old"
  cp "$F/old" "$DATA/.env"
  printf 'MemTotal:        4030000 kB\n' >"$(p /proc)/meminfo"
  app_fill_env "$DATA/.env"
  grep -qxF 'HERMES_MEM_LIMIT=3423m' "$DATA/.env"
  grep -qxF 'HERMES_WEBAPP=public' "$DATA/.env"
  grep -qxF 'HERMES_WEBAPP_URL=https://hermes-ab12cd.example.com/app' "$DATA/.env"
  grep -qxF 'VA_HOST=hermes-ab12cd.example.com' "$DATA/.env"
  diff <(grep -v '^HERMES_MEM_LIMIT=\|^HERMES_WEBAPP\|^VA_HOST=' "$DATA/.env") "$F/old"
  # The page's root login stays open: the Webapp was never served here.
  [ ! -e "$DATA/status/root-login-closed" ]
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  cp "$DATA/.env" "$F/second"
  printf 'MemTotal:        8000000 kB\n' >"$(p /proc)/meminfo"
  app_fill_env "$DATA/.env"
  cmp "$DATA/.env" "$F/second"
}

@test "rc update records the code the containers mount with the images, so its compose up recreates them when it changed, and only then" {
  prepared
  # A server installed before the code was recorded gets it, with the image lines (app_apply_env),
  # past every step that can stop rc update; app_fill_env, which runs before them, leaves it alone.
  grep -v '^HERMES_CODE=\|^PAGE_CODE=' "$DATA/.env" >"$F/old"
  cp "$F/old" "$DATA/.env"
  app_fill_env "$DATA/.env"
  cmp "$DATA/.env" "$F/old"
  grep -E '^[A-Z_]+_IMAGE(_REF)?=' "$DATA/.env" >"$F/resolved"
  app_apply_env "$DATA/.env" "$F/resolved"
  grep -qxF "HERMES_CODE=$(hermes_check_code)" "$DATA/.env"
  grep -qxF "PAGE_CODE=$(hermes_page_code)" "$DATA/.env"
  diff <(grep -v '^HERMES_CODE=\|^PAGE_CODE=' "$DATA/.env") "$F/old"
  # New code (the current link moved, then rc update): both recorded anew, each once.
  hermes_env_set "$DATA/.env" HERMES_CODE old PAGE_CODE old
  app_fill_env "$DATA/.env"
  grep -qxF HERMES_CODE=old "$DATA/.env"
  # Written even when no image line is (a resolved file without one).
  : >"$F/none"
  app_apply_env "$DATA/.env" "$F/none"
  [ "$(grep -c '^HERMES_CODE=' "$DATA/.env")" = 1 ]
  [ "$(grep -c '^PAGE_CODE=' "$DATA/.env")" = 1 ]
  grep -qxF "HERMES_CODE=$(hermes_check_code)" "$DATA/.env"
  grep -qxF "PAGE_CODE=$(hermes_page_code)" "$DATA/.env"
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  # The same code: the .env is not written again.
  inode="$(stat -c %i "$DATA/.env")"
  app_apply_env "$DATA/.env" "$F/none"
  [ "$(stat -c %i "$DATA/.env")" = "$inode" ]
}

@test "each container's code hash covers every file it mounts, and the containers get it, so new code means a new container" {
  need_real_docker
  prepared
  cfg="$(merged_config compose.yml)"
  [ "$(jq -r '.services.hermes.environment.VPS_APPS_CODE' <<<"$cfg")" = "$(hermes_check_code)" ]
  # The tag the agent's image was resolved from, on its container (hermes_agent_ref).
  [ "$(label "$cfg" vps-apps.image-ref hermes)" = "$(hermes_env_get "$DATA/.env" HERMES_IMAGE_REF)" ]
  [ "$(jq -r '.services.page.environment.VPS_APPS_CODE' <<<"$cfg")" = "$(hermes_page_code)" ]
  # Each bind-mounted file, changed in a copy of the code: its container's hash changes.
  mkdir -p "$F/code/apps"
  for svc in hermes:hermes_check_code page:hermes_page_code; do
    # Its code: the bind mounts read from vps-apps (the page's status, socket, inbox and links are
    # under /run and /opt/vps-apps-data).
    sources="$(jq -r --arg s "${svc%%:*}" '.services[$s].volumes[] | select(.type == "bind") | .source
      | select(test("^/(run|opt)/") | not)' <<<"$cfg")"
    [ "$(wc -l <<<"$sources")" = "$([ "${svc%%:*}" = hermes ] && echo 2 || echo 3)" ]
    while IFS= read -r src; do
      # Docker Desktop from WSL gives Windows paths.
      src="${src//\\//}"
      rel="$(basename "$(dirname "$src")")/$(basename "$src")"
      [ -f "$ROOT_DIR/apps/$rel" ]
      rm -rf "$F/code/apps"/*
      cp -r "$ROOT_DIR/apps/hermes" "$ROOT_DIR/apps/_page-common" "$F/code/apps/"
      before="$(VA_APP_DIR="$F/code/apps/hermes" "${svc#*:}")"
      echo "# changed" >>"$F/code/apps/$rel"
      after="$(VA_APP_DIR="$F/code/apps/hermes" "${svc#*:}")"
      [ "$before" != "$after" ] || { echo "${svc%%:*}: $rel is not in its code hash" >&2; false; }
    done <<<"$sources"
  done
}

@test "app_fill_env moves a Webapp address at the site's root (before the Webapp moved under /app) to /app, and no other" {
  prepared
  hermes_env_set "$DATA/.env" HERMES_WEBAPP_URL https://hermes-ab12cd.example.com
  app_fill_env "$DATA/.env"
  [ "$(grep -c '^HERMES_WEBAPP_URL=' "$DATA/.env")" = 1 ]
  grep -qxF 'HERMES_WEBAPP_URL=https://hermes-ab12cd.example.com/app' "$DATA/.env"
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  # Another address is not this file's to move.
  hermes_env_set "$DATA/.env" HERMES_WEBAPP_URL https://elsewhere.example.com
  app_fill_env "$DATA/.env"
  grep -qxF 'HERMES_WEBAPP_URL=https://elsewhere.example.com' "$DATA/.env"
}

@test "app_fill_env closes the page's root login on a server whose site's root already went to the Webapp (the release before the route's container)" {
  prepared
  echo 'HERMES_ROOT_UPSTREAM="{{upstreams 8080}}"' >>"$DATA/.env"
  app_fill_env "$DATA/.env"
  [ ! -e "$DATA/status/root-login-closed" ]
  echo 'HERMES_ROOT_UPSTREAM=172.30.255.2:9120' >>"$DATA/.env"
  app_fill_env "$DATA/.env"
  [ -f "$DATA/status/root-login-closed" ]
  [ "$(stat -c %a "$DATA/status/root-login-closed")" = 644 ]
  grep -qF 'the page no longer takes the root password' "$(p /var/log/vps-apps-install.log)"
}

@test "the agent's network is the bridge vps-hermes0, fenced by the host firewall at install and at every rc update" {
  prepared
  grep -qxF vps-hermes0 "$(p /etc/vps-apps/fenced-bridges)"
  [ "$(grep -c '^firewall_apply' "$STUB_TMP/calls.log")" = 1 ]
  grep -qxF '      com.docker.network.bridge.name: vps-hermes0' "$APP_DIR/compose.yml"
  app_update_host
  [ "$(grep -cx vps-hermes0 "$(p /etc/vps-apps/fenced-bridges)")" = 1 ]
  [ "$(grep -c '^firewall_apply' "$STUB_TMP/calls.log")" = 2 ]
  : >"$F/firewall_fail"
  run app_update_host
  [ "$status" -ne 0 ]
  # The rules the record makes (tests/firewall.bats tests them whole): no cloud metadata, no port of
  # the host, by its addresses or through Docker's published ports.
  : >"$F/ports"
  rules="$(. "$ROOT_DIR/base/50-firewall.sh" && render_docker_user eth0 "$F/ports")"
  grep -qxF -- '-A DOCKER-USER -i vps-hermes0 -d 169.254.0.0/16 -j DROP' <<<"$rules"
  grep -qxF -- '-A DOCKER-USER -i vps-hermes0 -m conntrack --ctstate DNAT -j DROP' <<<"$rules"
}

@test "app_prepare makes the page user and the password check's user, nobody with a login shell, no user for the agent" {
  prepared
  grep -qxF 'useradd --system --user-group --shell /usr/sbin/nologin --no-create-home --home-dir /nonexistent vps-apps-page' "$STUB_TMP/calls.log"
  grep -qxF 'useradd --system --user-group --shell /usr/sbin/nologin --no-create-home --home-dir /nonexistent vps-apps-auth' "$STUB_TMP/calls.log"
  [ "$(grep -c '^useradd' "$STUB_TMP/calls.log")" = 2 ]
  refute_grep -q 'usermod.*docker' "$STUB_TMP/calls.log"
}

@test "the inbox and the links belong to the page user and the work directory to root, all 0700 on /run, now and at every boot" {
  prepared
  [ "$(stat -c %a "$RUN")" = 755 ]
  [ "$(stat -c %a "$RUN/inbox")" = 700 ]
  [ "$(stat -c %a "$RUN/links")" = 700 ]
  [ "$(stat -c %a "$RUN/work")" = 700 ]
  grep -qxF "chown $ME_UID:$ME_GID $RUN/inbox $RUN/links" "$STUB_TMP/calls.log"
  conf="$(p /etc/tmpfiles.d/vps-apps-hermes.conf)"
  grep -qxF 'd /run/vps-apps-hermes 0755 root root -' "$conf"
  grep -qxF 'd /run/vps-apps-hermes/inbox 0700 vps-apps-page vps-apps-page -' "$conf"
  grep -qxF 'd /run/vps-apps-hermes/links 0700 vps-apps-page vps-apps-page -' "$conf"
  grep -qxF 'd /run/vps-apps-hermes/work 0700 root root -' "$conf"
}

@test "the status starts as nothing set up, readable by the page, and a second run keeps it" {
  prepared
  st="$DATA/status/status.json"
  [ "$(stat -c %a "$DATA/status")" = 755 ]
  [ "$(stat -c %a "$st")" = 644 ]
  [ "$(status_field state)" = none ]
  [ "$(status_field message)" = "Nothing is set up yet." ]
  [ "$(status_field settings)" = "{}" ]
  hermes_write_status "done" "Saved." '{"provider":{"name":"openai"}}'
  app_prepare
  [ "$(status_field state)" = done ]
  [ "$(status_field settings.provider.name)" = openai ]
}

@test "the path unit watches the inbox request and starts the root apply service, enabled at once" {
  prepared
  path="$(p /etc/systemd/system/vps-apps-hermes-apply.path)"
  svc="$(p /etc/systemd/system/vps-apps-hermes-apply.service)"
  grep -qxF 'PathExists=/run/vps-apps-hermes/inbox/request' "$path"
  grep -qxF 'Unit=vps-apps-hermes-apply.service' "$path"
  grep -qxF 'Type=oneshot' "$svc"
  grep -qxF 'ExecStart=/bin/bash /opt/vps-apps/current/apps/hermes/apply.sh' "$svc"
  grep -qxF 'Environment=TMPDIR=/run/vps-apps-hermes/work' "$svc"
  grep -qxF 'UMask=0077' "$svc"
  refute_grep -q '^User=' "$svc"
  grep -qxF 'daemon-reload' "$STUB_TMP/systemctl.log"
  grep -qxF 'enable --now vps-apps-hermes-apply.path' "$STUB_TMP/systemctl.log"
  # The request's worst case fits its run with ten minutes to spare: the change before it (15
  # minutes), a Nous Portal sign-in waiting for the customer (15) and for the lock again (5), the
  # agent's restart (up to 10) and the Webapp's first answer (4).
  grep -qxF 'TimeoutStartSec=80min' "$svc"
  [ "$VA_HERMES_LOCK_WAIT" = 900 ]
  [ "$VA_HERMES_RELOCK_WAIT" = 300 ]
  [ $((VA_HERMES_LOCK_WAIT + 900 + VA_HERMES_RELOCK_WAIT + 600 + VA_HERMES_WEBAPP_WAIT)) -le $((60 * 60 - 600)) ]
  [ "$(awk '/^hermes_nous_wait\(\)/,/^}/' "$APP_DIR/app.sh" | grep -c 'flock -w "\$VA_HERMES_RELOCK_WAIT" 8')" = 1 ]
  [ -f "$APP_DIR/apply.sh" ]
}

@test "a daily timer moves Hermes's image along its v1 line (rc hermes update), and runs at boot when a day was missed" {
  prepared
  svc="$(p /etc/systemd/system/vps-apps-hermes-update.service)"
  timer="$(p /etc/systemd/system/vps-apps-hermes-update.timer)"
  grep -qxF 'Type=oneshot' "$svc"
  grep -qxF 'ExecStart=/opt/vps-apps/current/bin/rc hermes update' "$svc"
  grep -qxF 'TimeoutStartSec=2h' "$svc"
  refute_grep -q '^User=' "$svc"
  grep -qxF 'OnCalendar=daily' "$timer"
  grep -qxF 'RandomizedDelaySec=4h' "$timer"
  grep -qxF 'Persistent=true' "$timer"
  grep -qxF 'WantedBy=timers.target' "$timer"
  grep -qxF 'enable --now vps-apps-hermes-update.timer' "$STUB_TMP/systemctl.log"
}

@test "the automatic upgrades the install paused start again an hour after ready, so the customer's first changes are not slowed by them" {
  # lib/apt.sh, apt_resume_auto_upgrades, loaded by install.sh with this file.
  [ "$VA_APT_RESUME_DELAY" = 3600 ]
  grep -qF '"$VA_ROOT/apps/$VA_APP/app.sh"' "$ROOT_DIR/install.sh"
  grep -qF 'apt_resume_auto_upgrades upgrade' "$ROOT_DIR/install.sh"
}

@test "a timer runs the watch every fifteen minutes (rc hermes watch), as root, from five minutes after boot" {
  prepared
  svc="$(p /etc/systemd/system/vps-apps-hermes-watch.service)"
  timer="$(p /etc/systemd/system/vps-apps-hermes-watch.timer)"
  grep -qxF 'Type=oneshot' "$svc"
  grep -qxF 'ExecStart=/opt/vps-apps/current/bin/rc hermes watch' "$svc"
  # The timer's run is quiet when another change holds the lock; a run by hand says so (hermes_with_lock_now).
  grep -qxF 'Environment=VA_HERMES_WATCH_TIMER=yes' "$svc"
  # Room for the longest check hermesctl.py allows (CHECK_TIMEOUT_MAX) and what follows it: the
  # Webapp's route taken away, the agent's restart and its start guard waited for, the status.
  grep -qxF 'TimeoutStartSec=20min' "$svc"
  max="$(sed -n 's/^CHECK_TIMEOUT_MAX = \([0-9]*\)$/\1/p' "$APP_DIR/hermesctl.py")"
  [ -n "$max" ] && [ $((max + 60 * 3 + 2 * 60)) -le $((20 * 60)) ]
  refute_grep -q '^User=' "$svc"
  grep -qxF 'OnBootSec=5min' "$timer"
  grep -qxF 'OnUnitActiveSec=15min' "$timer"
  grep -qxF 'WantedBy=timers.target' "$timer"
  grep -qxF 'enable --now vps-apps-hermes-watch.timer' "$STUB_TMP/systemctl.log"
}

@test "app_prepare sets up the page's password check: its socket listening, its service, the socket's directory" {
  prepared
  [ -f "$(p /etc/systemd/system/vps-apps-auth.socket)" ]
  grep -qxF 'User=vps-apps-auth' "$(p /etc/systemd/system/vps-apps-auth.service)"
  grep -qxF 'enable --now vps-apps-auth.socket' "$STUB_TMP/systemctl.log"
}

@test "the compose files are the base one, then the base and expose ones once the marker exists" {
  prepared
  run app_compose_files
  [ "${#lines[@]}" -eq 1 ]
  [ "${lines[0]}" = "$APP_DIR/compose.yml" ]
  : >"$DATA/exposed"
  run app_compose_files
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[1]}" = "$APP_DIR/compose.expose.yml" ]
}

@test "app_up_setup makes the pairing lock and writes the server's pinned settings before the agent starts, with the floor's names alone" {
  prepared
  : >"$STUB_TMP/docker.log"
  : >"$STUB_TMP/calls.log"
  app_up_setup
  grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env up -d" "$STUB_TMP/docker.log"
  [ ! -e "$DATA/exposed" ]
  # No agent runs yet: hermesctl.py names is not asked, the floor's names are pinned.
  refute_grep -q 'hermesctl.py names' "$STUB_TMP/docker.log"
  [ "$(head -n 1 "$DATA/managed/.env")" = "$VA_HERMES_MANAGED_MARKER" ]
  for name in "${VA_HERMES_ACCESS_FLOOR[@]}"; do grep -q "^$name=" "$DATA/managed/.env"; done
  [ -f "$DATA/managed/config.yaml" ]
  # The pairing lock: root's folder, 0755, one README, 0644, which compose.yml mounts read-only.
  [ "$(stat -c %a "$DATA/pairing")" = 755 ]
  grep -qxF "chown 0:0 $DATA/pairing" "$STUB_TMP/calls.log"
  [ "$(cat "$DATA/pairing/README")" = "Pairing is off on this server: allow-lists are set on the server page or with rc hermes allow." ]
  [ "$(stat -c %a "$DATA/pairing/README")" = 644 ]
  [ "$(ls -A "$DATA/pairing")" = README ]
  # Pins that cannot be written (their folder a link): nothing starts.
  rm -rf "$DATA/managed"
  ln -s "$BATS_TEST_TMPDIR" "$DATA/managed"
  : >"$STUB_TMP/docker.log"
  run app_up_setup
  [ "$status" -ne 0 ]
  refute_grep -q ' up -d' "$STUB_TMP/docker.log"
  # Nor without the lock (a link where it goes).
  rm -f "$DATA/managed"
  rm -rf "$DATA/pairing"
  ln -s "$BATS_TEST_TMPDIR" "$DATA/pairing"
  run app_up_setup
  [ "$status" -ne 0 ]
  refute_grep -q ' up -d' "$STUB_TMP/docker.log"
  [ ! -e "$BATS_TEST_TMPDIR/README" ]
}

@test "the server's pinned settings: root writes the managed .env and config.yaml from values it decides, 0644 in a 0755 folder" {
  prepared
  hermes_managed_write floor
  env="$DATA/managed/.env"
  cfg="$DATA/managed/config.yaml"
  [ "$(stat -c %a "$DATA/managed")" = 755 ]
  [ "$(stat -c %a "$env")" = 644 ]
  [ "$(stat -c %a "$cfg")" = 644 ]
  # Each file written whole beside nothing else: no temporary file left in the folder.
  [ "$(ls -A "$DATA/managed" | tr '\n' ' ')" = ".env config.yaml " ]
  [ "$(head -n 1 "$env")" = "$VA_HERMES_MANAGED_MARKER" ]
  grep -v '^#' "$env" | LC_ALL=C sort -c
  for k in "${!VA_HERMES_PINNED[@]}"; do grep -qxF "$k=${VA_HERMES_PINNED[$k]}" "$env"; done
  # Each access name's value from its kind alone.
  grep -qxF TELEGRAM_ALLOW_ALL_USERS=false "$env"
  grep -qxF TELEGRAM_ALLOW_BOTS=none "$env"
  grep -qxF WHATSAPP_DM_POLICY= "$env"
  grep -qxF TELEGRAM_ALLOWED_USERS= "$env"
  for k in "${VA_HERMES_PASSWORD_KEYS[@]}"; do grep -qxF "$k=" "$env"; done
  [ "$(grep -vc '^#' "$env")" -eq $((${#VA_HERMES_PINNED[@]} + ${#VA_HERMES_ACCESS_FLOOR[@]} + 4)) ]
  # An allow-list given is kept by the next write that gives none.
  hermes_managed_write floor TELEGRAM_ALLOWED_USERS=12345,67890
  hermes_managed_write floor
  grep -qxF TELEGRAM_ALLOWED_USERS=12345,67890 "$env"
  # config.yaml: the lock-down, the Webapp's session token off, and every pinned platform's lists.
  for line in 'updates:' '  check: false' '  auto_update_check_hours: 0' '  auto_apply: false' '  allow_lazy_installs: false' \
    '  redact_secrets: true' 'gateway:' '  allow_all_users: false' 'allow_all_users: false' "unauthorized_dm_behavior: 'ignore'" \
    '  session_token_auth:' '    enabled: false'; do
    grep -qxF -- "$line" "$cfg"
  done
  [ "$(grep -c '^    extra:$' "$cfg")" -eq "${#VA_HERMES_PINNED_PLATFORMS[@]}" ]
  refute_grep -qx '  whatsapp:' "$cfg"
  diff <(sed -n '/^  telegram:$/,/^      unauthorized_dm_behavior/p' "$cfg") <(printf '%s\n' '  telegram:' '    extra:' \
    "      allow_from: ['12345', '67890']" '      group_allow_from: []' '      group_allowed_chats: []' '      allowed_chats: []' \
    "      allowed_users: ['12345', '67890']" "      allow_bots: 'none'" "      unauthorized_dm_behavior: 'ignore'")
  # No policy and nothing of the Webapp's sign-ins is pinned there.
  refute_grep -qE 'dm_policy|group_policy|basic_auth|oidc|nous' "$cfg"
  grep -qF "hermes: the server's pinned settings for Hermes Agent were written ($DATA/managed" "$(p /var/log/vps-apps-install.log)"
}

@test "the server writes nothing its validation refuses: a fixed value changed, a list of another shape, a name it does not pin, a password sign-in half set" {
  prepared
  hermes_managed_write floor TELEGRAM_ALLOWED_USERS=12345
  good="$DATA/managed/.env"
  hermes_managed_valid <"$good"
  for bad in 'GATEWAY_ALLOW_ALL_USERS=true' 'SIGNAL_ALLOW_ALL_USERS=1' 'TELEGRAM_ALLOW_BOTS=all' 'WHATSAPP_DM_POLICY=open' \
    'TELEGRAM_ALLOWED_USERS=$(id)' 'TELEGRAM_ALLOWED_USERS=a b' "TELEGRAM_ALLOWED_USERS='1'" 'TELEGRAM_ALLOWED_USERS=*' \
    'TELEGRAM_ALLOWED_USERS=1,,2' 'TELEGRAM_ALLOWED_USERS=,1' 'TELEGRAM_ALLOWED_USERS=1,' 'HERMES_CONFIG_BACKEND=remote' \
    'API_SERVER_HOST=0.0.0.0' 'HERMES_REDACT_SECRETS=false' 'GATEWAY_RELAY_URL=https://relay.example' 'lower=1' 'export X=1' \
    'OTHER_SETTING=1' 'HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=plain' 'HERMES_DASHBOARD_BASIC_AUTH_USERNAME=admin'; do
    run hermes_managed_valid < <(grep -v "^${bad%%=*}=" "$good"; printf '%s\n' "$bad")
    [ "$status" -ne 0 ]
  done
  # Its marker, a fixed key or a floor name missing, a name twice.
  run hermes_managed_valid < <(tail -n +2 "$good")
  [ "$status" -ne 0 ]
  [ "$output" = "its first line is not $VA_HERMES_MANAGED_MARKER" ]
  run hermes_managed_valid < <(grep -v '^HERMES_REDACT_SECRETS=' "$good")
  [ "$output" = "HERMES_REDACT_SECRETS is missing" ]
  run hermes_managed_valid < <(grep -v '^IRC_ALLOWED_USERS=' "$good")
  [ "$output" = "IRC_ALLOWED_USERS is missing" ]
  run hermes_managed_valid < <(cat "$good"; echo TELEGRAM_ALLOWED_USERS=1)
  [ "$output" = "TELEGRAM_ALLOWED_USERS twice" ]
  # A list: at most 100 ids of at most 256 characters.
  long="$(printf 'a%.0s' $(seq 256))"
  ok="$(for i in $(seq 100); do printf '%s,' "$long"; done)"
  run hermes_managed_valid < <(grep -v '^IRC_ALLOWED_USERS=' "$good"; echo "IRC_ALLOWED_USERS=${ok%,}")
  [ "$status" -eq 0 ]
  run hermes_managed_valid < <(grep -v '^IRC_ALLOWED_USERS=' "$good"; echo "IRC_ALLOWED_USERS=${ok}b")
  [ "$status" -ne 0 ]
  run hermes_managed_valid < <(grep -v '^IRC_ALLOWED_USERS=' "$good"; echo "IRC_ALLOWED_USERS=${long}b")
  [ "$status" -ne 0 ]
  # A password sign-in: a user name, a hash of Hermes's format, no plain password, a 64-hex secret.
  secret="$(printf 'ab%.0s' $(seq 32))"
  signin() {
    grep -v '^HERMES_DASHBOARD_BASIC_AUTH_' "$good"
    printf '%s\n' "HERMES_DASHBOARD_BASIC_AUTH_USERNAME=$1" "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=" \
      "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH=$2" "HERMES_DASHBOARD_BASIC_AUTH_SECRET=$3"
  }
  hermes_managed_valid < <(signin admin "$(stub_hash)" "$secret")
  for args in "admin x $secret" "admin scrypt\$1\$1\$1\$x\$y $secret" "a/b $(stub_hash) $secret" "admin $(stub_hash) short" " $(stub_hash) $secret"; do
    read -r u h s <<<"$args"
    run hermes_managed_valid < <(signin "$u" "$h" "$s")
    [ "$status" -ne 0 ]
  done
  # A write it refuses leaves the file as it was, and says why in the log.
  cp "$good" "$F/good"
  run hermes_managed_write floor 'TELEGRAM_ALLOWED_USERS=*'
  [ "$status" -ne 0 ]
  cmp "$good" "$F/good"
  grep -qF "hermes: the server's pinned settings were not written: TELEGRAM_ALLOWED_USERS is not an allow-list the server writes" "$(p /var/log/vps-apps-install.log)"
}

@test "the names the agent reports are pinned with values root decides; a line that is not an access name is dropped and logged; names that fail write nothing" {
  prepared
  printf '%s\n' ZULIP_ALLOWED_USERS ZULIP_ALLOW_BOTS ZULIP_TOKEN lower_ALLOWED_USERS 'EVIL_ALLOWED_USERS=1' \
    'X_ALLOWED_USERS; rm -rf /' platform:zulip platform:telegram 'platform:Bad' >"$F/names_out"
  : >"$STUB_TMP/docker.log"
  hermes_managed_write agent
  # In the agent that runs, as the user hermes.
  grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env exec -T --user 10000:10000 -e HOME=/opt/data hermes /opt/hermes/.venv/bin/python -I /opt/vps-apps/hermesctl.py names" "$STUB_TMP/docker.log"
  env="$DATA/managed/.env"
  grep -qxF ZULIP_ALLOWED_USERS= "$env"
  grep -qxF ZULIP_ALLOW_BOTS=none "$env"
  refute_grep -qE '^(ZULIP_TOKEN|lower|EVIL|X_ALLOWED)' "$env"
  log="$(p /var/log/vps-apps-install.log)"
  grep -qF "hermes: hermesctl.py names reported ZULIP_TOKEN, which is not an access name: dropped" "$log"
  grep -qF "hermes: hermesctl.py names reported EVIL_ALLOWED_USERS=1, which is not an access name: dropped" "$log"
  grep -qF "hermes: Hermes Agent knows the platform zulip, which the server's pinned config.yaml does not pin; the check refuses an allow-list in its YAML" "$log"
  refute_grep -qF "the platform telegram," "$log"
  # A name pinned once stays pinned, its ids kept.
  hermes_managed_write floor ZULIP_ALLOWED_USERS=someone@example.org
  rm -f "$F/names_out"
  hermes_managed_write agent
  grep -qxF ZULIP_ALLOWED_USERS=someone@example.org "$env"
  # names that fail: nothing written, its exit kept (70: Hermes's code is not what it knows).
  cp "$env" "$F/good"
  echo 70 >"$F/names_fail"
  run hermes_managed_write agent
  [ "$status" -eq 70 ]
  cmp "$env" "$F/good"
  grep -qF "hermes: hermesctl.py names failed (exit 70), so the server's pinned settings stay as they were" "$log"
  # rc update asks a container of the new image.
  rm -f "$F/names_fail"
  : >"$STUB_TMP/docker.log"
  hermes_managed_write image
  grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env run --rm --no-deps -T --user 10000:10000 -e HOME=/opt/data --entrypoint /opt/hermes/.venv/bin/python hermes-run -I /opt/vps-apps/hermesctl.py names" "$STUB_TMP/docker.log"
}

# as_hermes: stat reports the test's own user as the user hermes (the tests do not run as root).
as_hermes() {
  stat() { command stat "$@" | sed "s/|$ME_UID|/|$VA_HERMES_UID|/"; }
}

@test "rc update takes the allow-lists over once from the agent's .env in its volume, and takes the access names out of that .env, every other line byte for byte" {
  prepared
  vol="$BATS_TEST_TMPDIR/volume"
  mkdir -p "$vol"
  echo "$vol" >"$F/volume"
  as_hermes
  printf '%s\n' '# Hermes' 'MODEL_NAME=m' "TELEGRAM_ALLOWED_USERS='12345, 67890'" 'export MATRIX_ALLOWED_USERS="@a:example.org"' \
    'TELEGRAM_ALLOW_ALL_USERS=true' 'SLACK_ALLOWED_USERS=' '  OTHER = x  ' >"$vol/.env"
  chmod 0600 "$vol/.env"
  : >"$STUB_TMP/calls.log"
  run hermes_managed_migrate
  [ "$status" -eq 0 ]
  env="$DATA/managed/.env"
  [ "$(head -n 1 "$env")" = "$VA_HERMES_MANAGED_MARKER" ]
  grep -qxF TELEGRAM_ALLOWED_USERS=12345,67890 "$env"
  grep -qxF MATRIX_ALLOWED_USERS=@a:example.org "$env"
  grep -qxF TELEGRAM_ALLOW_ALL_USERS=false "$env"
  diff "$vol/.env" <(printf '%s\n' '# Hermes' 'MODEL_NAME=m' '  OTHER = x  ')
  [ "$(stat -c %a "$vol/.env")" = 600 ]
  grep -qE "^chown $VA_HERMES_UID:$VA_HERMES_UID $vol/\.env\.vps-apps\.[A-Za-z0-9]+$" "$STUB_TMP/calls.log"
  [ "$(ls -A "$vol")" = .env ]
  log="$(p /var/log/vps-apps-install.log)"
  grep -qF "hermes: taken out of the agent's .env, where they have no effect: MATRIX_ALLOWED_USERS SLACK_ALLOWED_USERS TELEGRAM_ALLOWED_USERS TELEGRAM_ALLOW_ALL_USERS" "$log"
  grep -qF "hermes: the server pins Hermes Agent's access settings from now on; 2 allow-list(s) taken over" "$log"
  # Once: the file this code wrote is written again with its own lists, the agent's .env not read.
  printf 'TELEGRAM_ALLOWED_USERS=99999\n' >>"$vol/.env"
  hermes_managed_migrate
  grep -qxF TELEGRAM_ALLOWED_USERS=12345,67890 "$env"
  grep -qxF TELEGRAM_ALLOWED_USERS=99999 "$vol/.env"
  # Round 14's managed file (no marker): its lists win, being what the agent ran with.
  printf '%s\n' "# Hermes Agent's pinned settings" 'GATEWAY_ALLOW_ALL_USERS=false' 'TELEGRAM_ALLOWED_USERS=55555' >"$env"
  hermes_managed_migrate
  grep -qxF TELEGRAM_ALLOWED_USERS=55555 "$env"
  refute_grep -q TELEGRAM "$vol/.env"
}

@test "a * or an entry the server does not take is not dropped: with a managed file from before rc update stops and keeps it, without one that list is pinned empty and said" {
  prepared
  vol="$BATS_TEST_TMPDIR/volume"
  mkdir -p "$vol"
  echo "$vol" >"$F/volume"
  as_hermes
  printf '%s\n' 'TELEGRAM_ALLOWED_USERS=12345' 'SLACK_ALLOWED_USERS=*' >"$vol/.env"
  mkdir -p "$DATA/managed"
  printf '%s\n' "# Hermes Agent's pinned settings" 'GATEWAY_ALLOW_ALL_USERS=false' 'MATRIX_ALLOWED_USERS=@b:example.org' >"$DATA/managed/.env"
  cp "$DATA/managed/.env" "$F/before"
  cp "$vol/.env" "$F/agent"
  why="SLACK_ALLOWED_USERS in the agent's .env holds *, which is not an id the server takes"
  run hermes_managed_migrate
  [ "$status" -ne 0 ]
  cmp "$DATA/managed/.env" "$F/before"
  cmp "$vol/.env" "$F/agent"
  [[ "$output" == *"rc update: Hermes Agent's allow-lists were not taken over ($why), so nothing changed; set each list on the server page or with rc hermes allow <platform> <ids>"* ]]
  grep -qF "hermes: the allow-lists were not taken over: $why" "$(p /var/log/vps-apps-install.log)"
  # rc update's first hook stops with it, before anything makes the agent again.
  : >"$STUB_TMP/docker.log"
  run app_update_host
  [ "$status" -ne 0 ]
  refute_grep -q ' up -d' "$STUB_TMP/docker.log"
  # An entry of another shape is named the same way.
  printf 'IRC_ALLOWED_USERS=a b\n' >"$vol/.env"
  run hermes_managed_migrate
  [ "$status" -ne 0 ]
  [[ "$output" == *"IRC_ALLOWED_USERS in the agent's .env holds a b, which is not an id the server takes"* ]]
  # Without a managed file from before: the rest taken over, that list pinned empty, said on the
  # screen and in the log.
  cp "$F/agent" "$vol/.env"
  rm -rf "$DATA/managed"
  run hermes_managed_migrate
  [ "$status" -eq 0 ]
  [[ "$output" == *"rc update: these allow-lists of Hermes Agent were not taken over and are empty now ($why); set them on the server page or with rc hermes allow <platform> <ids>"* ]]
  grep -qxF TELEGRAM_ALLOWED_USERS=12345 "$DATA/managed/.env"
  grep -qxF SLACK_ALLOWED_USERS= "$DATA/managed/.env"
  [ ! -s "$vol/.env" ]
}

@test "rc update reads the agent's .env only as a regular file of the user hermes of at most 64 KiB, never through a link" {
  prepared
  vol="$BATS_TEST_TMPDIR/volume"
  mkdir -p "$vol"
  echo "$vol" >"$F/volume"
  printf 'TELEGRAM_ALLOWED_USERS=12345\n' >"$F/target"
  as_hermes
  ln -s "$F/target" "$vol/.env"
  run hermes_managed_migrate
  [ "$status" -eq 0 ]
  [[ "$output" == *"(the agent's .env is a link, so its allow-lists were not read)"* ]]
  grep -qxF TELEGRAM_ALLOWED_USERS= "$DATA/managed/.env"
  [ -L "$vol/.env" ]
  [ "$(cat "$F/target")" = TELEGRAM_ALLOWED_USERS=12345 ]
  rm -f "$vol/.env"
  head -c 70000 /dev/zero | tr '\0' '#' >"$vol/.env"
  rm -rf "$DATA/managed"
  run hermes_managed_migrate
  [[ "$output" == *"(the agent's .env is larger than 65536 bytes, so its allow-lists were not read)"* ]]
  rm -f "$vol/.env"
  mkdir "$vol/.env"
  rm -rf "$DATA/managed"
  run hermes_managed_migrate
  [[ "$output" == *"(the agent's .env is not a regular file, so its allow-lists were not read)"* ]]
  rmdir "$vol/.env"
  unset -f stat
  cp "$F/target" "$vol/.env"
  rm -rf "$DATA/managed"
  run hermes_managed_migrate
  [[ "$output" == *"(the agent's .env is not the user hermes's, so its allow-lists were not read)"* ]]
  [ "$(cat "$vol/.env")" = TELEGRAM_ALLOWED_USERS=12345 ]
  # No volume (a new server): nothing to take over.
  rm -f "$F/volume"
  rm -rf "$DATA/managed"
  run hermes_managed_migrate
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "rc update's first hook makes the pairing lock and takes the allow-lists over before anything makes the agent again" {
  prepared
  rm -rf "$DATA/managed" "$DATA/pairing"
  : >"$STUB_TMP/docker.log"
  app_update_host
  [ -f "$DATA/pairing/README" ]
  [ "$(head -n 1 "$DATA/managed/.env")" = "$VA_HERMES_MANAGED_MARKER" ]
  refute_grep -q 'hermesctl.py names' "$STUB_TMP/docker.log"
  refute_grep -q ' up -d' "$STUB_TMP/docker.log"
  rm -rf "$DATA/pairing"
  ln -s "$BATS_TEST_TMPDIR" "$DATA/pairing"
  run app_update_host
  [ "$status" -ne 0 ]
}

# --- The containers ------------------------------------------------------------------------------

@test "the agent publishes no port, has no proxy label, no Docker socket, and is on its own two networks only, before and after exposure" {
  need_real_docker
  prepared
  for files in "compose.yml" "compose.yml compose.expose.yml"; do
    # shellcheck disable=SC2086 # one file per word
    cfg="$(merged_config $files)"
    # hermes-run is the agent for one-off commands, started only by name (profile run).
    [ "$(jq -r '.services | keys | join(",")' <<<"$cfg")" = hermes,page ]
    [ "$(jq -r '.services.hermes.ports // [] | length' <<<"$cfg")" = 0 ]
    [ "$(jq -r '.services.hermes.expose // [] | length' <<<"$cfg")" = 0 ]
    # One label, the tag its image was resolved from (hermes_agent_ref); none the proxy reads.
    [ "$(jq -r '.services.hermes.labels // {} | keys | join(",")' <<<"$cfg")" = vps-apps.image-ref ]
    [ "$(jq -r '.services.hermes.networks | keys | join(",")' <<<"$cfg")" = agent,webapp ]
    [ "$(jq -r '.services.hermes.networks.webapp.ipv4_address' <<<"$cfg")" = 172.30.255.2 ]
    [ "$(jq -r '.networks.agent.driver_opts["com.docker.network.bridge.name"]' <<<"$cfg")" = vps-hermes0 ]
    # The Webapp's network is app.sh's (hermes_web_network), never compose's.
    [ "$(jq -r '.networks.webapp | "\(.external) \(.name)"' <<<"$cfg")" = "true vps-apps-hermes-web" ]
    [ "$(jq -r '.services.hermes.environment | "\(.VPS_APPS_WEBAPP) \(.VPS_APPS_WEBAPP_URL) \(.VPS_APPS_WEBAPP_ADDRESS) \(.VPS_APPS_WEBAPP_PROXY)"' <<<"$cfg")" = \
      "public https://hermes-ab12cd.example.com/app 172.30.255.2 172.30.255.3" ]
    [ "$(jq -r '.services.hermes.pids_limit' <<<"$cfg")" = 1024 ]
    [ "$(jq -r '.services.hermes.shm_size' <<<"$cfg")" = "$((1024 * 1024 * 1024))" ]
    [ "$(jq -r '.services.hermes.mem_limit' <<<"$cfg")" = "$((3408 * 1024 * 1024))" ]
    [ "$(jq -r '.services.hermes.network_mode // ""' <<<"$cfg")" = "" ]
    [ "$(jq -r '[.services.hermes.volumes[].source | select(test("docker"))] | length' <<<"$cfg")" = 0 ]
    [ "$(jq -r '.services.page.ports // [] | length' <<<"$cfg")" = 0 ]
  done
  # The one-off agent: the agent's container on the agent's network only, so it never takes the
  # agent's address on the Webapp's network.
  cfg="$(COMPOSE_PROFILES=run merged_config compose.yml)"
  [ "$(jq -r '.services["hermes-run"].networks | keys | join(",")' <<<"$cfg")" = agent ]
  [ "$(jq -r '.services["hermes-run"].image' <<<"$cfg")" = "$(jq -r '.services.hermes.image' <<<"$cfg")" ]
  [ "$(jq -r '.services["hermes-run"].volumes | length' <<<"$cfg")" = 5 ]
  [ "$(jq -r '.services["hermes-run"].cap_drop | join(",")' <<<"$cfg")" = ALL ]
  [ "$(jq -r '.services["hermes-run"].ports // [] | length' <<<"$cfg")" = 0 ]
  refute_grep -q 'docker.sock' "$APP_DIR/compose.yml" "$APP_DIR/compose.expose.yml"
  refute_grep -qE '^\s+ports:' "$APP_DIR/compose.yml" "$APP_DIR/compose.expose.yml"
}

@test "the agent drops every capability but its init's, gains no privilege, and starts through hermesctl.py" {
  need_real_docker
  prepared
  cfg="$(merged_config compose.yml)"
  [ "$(jq -r '.services.hermes.cap_drop | join(",")' <<<"$cfg")" = ALL ]
  [ "$(jq -r '.services.hermes.cap_add | sort | join(",")' <<<"$cfg")" = CHOWN,DAC_OVERRIDE,FOWNER,KILL,SETGID,SETUID ]
  [ "$(jq -r '.services.hermes.security_opt | join(",")' <<<"$cfg")" = no-new-privileges:true ]
  [ "$(jq -r '.services.hermes.privileged // false' <<<"$cfg")" = false ]
  [ "$(jq -r '.services.hermes.entrypoint | join(" ")' <<<"$cfg")" = "/opt/hermes/.venv/bin/python -I /opt/vps-apps/hermesctl.py start" ]
  [ "$(jq -r '.services.hermes.command | join(" ")' <<<"$cfg")" = "gateway run" ]
  # The start guard's state: a tmpfs, empty at every start of the container, root's.
  [ "$(jq -r '.services.hermes.tmpfs | join(" ")' <<<"$cfg")" = "/opt/vps-apps-state:size=64k,mode=0755" ]
  [ "$(jq -r '.services.hermes.environment.HERMES_DISABLE_LAZY_INSTALLS' <<<"$cfg")" = 1 ]
  [ "$(jq -r '.services.hermes.environment.HERMES_DASHBOARD // "unset"' <<<"$cfg")" = unset ]
  want="$(printf '%s' nousresearch/hermes-agent:v1.0.8 | sha256sum | cut -d' ' -f1)"
  [ "$(jq -r .services.hermes.image <<<"$cfg")" = "nousresearch/hermes-agent@sha256:$want" ]
}

@test "the agent's data is a named volume, and its code mounts are read-only and never created" {
  need_real_docker
  prepared
  cfg="$(merged_config compose.yml)"
  [ "$(jq -r '.services.hermes.volumes | length' <<<"$cfg")" = 5 ]
  [ "$(jq -r '.services.hermes.volumes[0] | "\(.type) \(.source) \(.target)"' <<<"$cfg")" = "volume data /opt/data" ]
  [ "$(jq -r '.volumes | keys | join(",")' <<<"$cfg")" = data ]
  for i in 1 2 3 4; do
    [ "$(jq -r ".services.hermes.volumes[$i] | \"\(.type) \(.read_only)\"" <<<"$cfg")" = "bind true" ]
  done
  [ "$(jq -r '.services.hermes.volumes[1].target' <<<"$cfg")" = /opt/vps-apps/hermesctl.py ]
  [ "$(jq -r '.services.hermes.volumes[2].target' <<<"$cfg")" = /opt/vps-apps/rules.py ]
  # The server's pinned settings: root's folder, read-only, named to Hermes by the container's
  # environment alone.
  [ "$(jq -r '.services.hermes.volumes[3] | "\(.source) \(.target)"' <<<"$cfg")" = "/opt/vps-apps-data/hermes/managed /opt/vps-apps-managed" ]
  [ "$(jq -r '.services.hermes.environment.HERMES_MANAGED_DIR' <<<"$cfg")" = /opt/vps-apps-managed ]
  # The pairing lock: root's folder, read-only, where Hermes keeps its pairing store, so no approval
  # can be written.
  [ "$(jq -r '.services.hermes.volumes[4] | "\(.source) \(.target)"' <<<"$cfg")" = "/opt/vps-apps-data/hermes/pairing /opt/data/pairing" ]
  [ "$(jq -r '[.services[].volumes[] | select(.type == "bind") | .bind.create_host_path // false] | unique | join(",")' <<<"$cfg")" = false ]
}

@test "the page runs unprivileged with only its code, the status, the auth socket, the inbox and the links" {
  need_real_docker
  prepared
  cfg="$(merged_config compose.yml)"
  [ "$(jq -r .services.page.user <<<"$cfg")" = "$ME_UID:$ME_GID" ]
  [ "$(jq -r .services.page.read_only <<<"$cfg")" = true ]
  [ "$(jq -r '.services.page.cap_drop | join(",")' <<<"$cfg")" = ALL ]
  [ "$(jq -r '.services.page.cap_add // [] | length' <<<"$cfg")" = 0 ]
  [ "$(jq -r '.services.page.security_opt | join(",")' <<<"$cfg")" = no-new-privileges:true ]
  [ "$(jq -r .services.page.mem_limit <<<"$cfg")" = 67108864 ]
  [ "$(jq -r .services.page.pids_limit <<<"$cfg")" = 32 ]
  [ "$(jq -r '.services.page.command | join(" ")' <<<"$cfg")" = "python3 -I /app/hermes/page.py" ]
  [ "$(jq -r '[.services.page.volumes[] | "\(.target) \(.read_only // false)"] | join(",")' <<<"$cfg")" = \
    "/app/hermes/page.py true,/app/hermes/rules.py true,/app/_page-common/pagelib.py true,/inbox false,/status true,/links false,/auth true" ]
  [ "$(jq -r '.services.page.volumes[3].source' <<<"$cfg")" = /run/vps-apps-hermes/inbox ]
  [ "$(jq -r '.services.page.volumes[4].source' <<<"$cfg")" = /opt/vps-apps-data/hermes/status ]
  [ "$(jq -r '.services.page.volumes[5].source' <<<"$cfg")" = /run/vps-apps-hermes/links ]
  [ "$(jq -r '.services.page.volumes[6].source' <<<"$cfg")" = /run/vps-apps-auth ]
  [ "$(jq -r '.services.page.networks | keys | join(",")' <<<"$cfg")" = default ]
}

@test "after exposure the page alone is on the proxy network: /_server* to the page, the agent's network cut off, the root on the page" {
  need_real_docker
  mkdir -p "$(p /etc/vps-apps)"
  printf 'agent.example.org\n' >"$(p /etc/vps-apps/domains)"
  with_login
  cfg="$(merged_config compose.yml compose.expose.yml)"
  [ "$(jq -r '.services.page.networks | keys | join(",")' <<<"$cfg")" = web ]
  [ "$(jq -r '.networks.web.external' <<<"$cfg")" = true ]
  [ "$(label "$cfg" caddy)" = "hermes-ab12cd.example.com agent.example.org" ]
  # The agent's network (the Webapp's /29, where the agent and what it runs sit) gets no answer at all,
  # on /_server* too.
  [ "$(label "$cfg" caddy.@hermes_inside.remote_ip)" = 172.30.255.0/29 ]
  [ "$(label "$cfg" caddy.abort)" = "@hermes_inside" ]
  [ "$(label "$cfg" caddy.handle.abort)" = "@hermes_inside" ]
  [ "$(label "$cfg" caddy.handle)" = "/_server*" ]
  [ "$(label "$cfg" caddy.handle.reverse_proxy)" = "{{upstreams 8080}}" ]
  [ "$(label "$cfg" caddy.handle.reverse_proxy.request_buffers)" = 16KiB ]
  [ "$(label "$cfg" caddy.reverse_proxy)" = "{{upstreams 8080}}" ]
  [ "$(jq -r '.services.page.labels | keys | join(",")' <<<"$cfg")" = \
    "caddy,caddy.@hermes_inside.remote_ip,caddy.abort,caddy.handle,caddy.handle.abort,caddy.handle.reverse_proxy,caddy.handle.reverse_proxy.request_buffers,caddy.reverse_proxy" ]
  # Without its profile, the route is not part of the stack: docker compose up -d leaves it alone.
  [ "$(jq -r '.services | keys | join(",")' <<<"$cfg")" = hermes,page ]
  refute_grep -qi 'basic_auth\|8642\|9119' "$APP_DIR"/compose*.yml "$APP_DIR/env.tmpl"
}

@test "the Webapp's route is a container of labels alone: /app/* on the server's own name to 172.30.255.2:9120 without /app, / and /app to /app/, without the page's cookies" {
  need_real_docker
  mkdir -p "$(p /etc/vps-apps)"
  printf 'agent.example.org\n' >"$(p /etc/vps-apps/domains)"
  with_login
  cfg="$(MERGED_PROFILE=webapp merged_config compose.yml compose.expose.yml)"
  [ "$(jq -r '.services | keys | join(",")' <<<"$cfg")" = hermes,page,route ]
  [ "$(jq -r '.services.route.profiles | join(",")' <<<"$cfg")" = webapp ]
  # Nothing to reach and nothing it can do: no network, no capability, read-only, a pause.
  [ "$(jq -r '.services.route.network_mode' <<<"$cfg")" = none ]
  [ "$(jq -r '.services.route.ports // [] | length' <<<"$cfg")" = 0 ]
  [ "$(jq -r '.services.route.volumes // [] | length' <<<"$cfg")" = 0 ]
  [ "$(jq -r .services.route.user <<<"$cfg")" = "$ME_UID:$ME_GID" ]
  [ "$(jq -r .services.route.read_only <<<"$cfg")" = true ]
  [ "$(jq -r '.services.route.cap_drop | join(",")' <<<"$cfg")" = ALL ]
  [ "$(jq -r '.services.route.security_opt | join(",")' <<<"$cfg")" = no-new-privileges:true ]
  [ "$(jq -r .services.route.image <<<"$cfg")" = "$(jq -r .services.page.image <<<"$cfg")" ]
  # The same sites as the page, so the proxy merges them into one site block.
  [ "$(label "$cfg" caddy route)" = "$(label "$cfg" caddy)" ]
  # On the server's own name alone (the Webapp's public_url is https://<server>/app); an extra domain
  # keeps the page. Under /app only, so no script the Webapp serves can claim a service worker scope
  # that covers /_server/; never from inside the Webapp's network.
  [ "$(label "$cfg" caddy.@hermes_webapp_root.host route)" = hermes-ab12cd.example.com ]
  [ "$(label "$cfg" caddy.@hermes_webapp_root.path route)" = "/ /app" ]
  [ "$(label "$cfg" caddy.@hermes_webapp_root.not route)" = "remote_ip 172.30.255.0/29" ]
  [ "$(label "$cfg" caddy.redir route)" = "@hermes_webapp_root /app/ 302" ]
  [ "$(label "$cfg" caddy.@hermes_webapp.host route)" = hermes-ab12cd.example.com ]
  # Nothing at a root-level path: /favicon.ico, which the Webapp's sign-in page has the browser ask
  # for at the root, is the proxy's own 204 (review round 9: a script the Webapp served there could
  # take /_server/ over as a service worker).
  [ "$(label "$cfg" caddy.@hermes_webapp.path route)" = "/app/*" ]
  [ "$(label "$cfg" caddy.@hermes_favicon.host route)" = hermes-ab12cd.example.com ]
  [ "$(label "$cfg" caddy.@hermes_favicon.path route)" = /favicon.ico ]
  [ "$(label "$cfg" caddy.respond route)" = "@hermes_favicon 204" ]
  [ "$(jq -r '[.services.route.labels | to_entries[] | select(.value | contains("/favicon.ico"))] | length' <<<"$cfg")" = 1 ]
  [ "$(label "$cfg" caddy.@hermes_webapp.not route)" = "remote_ip 172.30.255.0/29" ]
  # The path as the client sent it, before any unescaping or case folding: /app%2fx, /APP/x, //app/x
  # and /%61pp/x stay on the page.
  [ "$(label "$cfg" caddy.@hermes_webapp.expression route)" = "{http.request.orig_uri}.matches('^/app/')" ]
  [ "$(label "$cfg" caddy.handle route)" = "@hermes_webapp" ]
  [ "$(label "$cfg" caddy.handle.uri route)" = "strip_prefix /app" ]
  [ "$(label "$cfg" caddy.handle.reverse_proxy route)" = "172.30.255.2:9120" ]
  # The page's cookies never reach it, nor the headers that name another address; the prefix is the
  # proxy's, whatever the client sent. It cannot set the page's cookies, widen a service worker's
  # scope or join the page's browsing context group. No empty "" token: the proxy drops it.
  [ "$(label "$cfg" caddy.handle.reverse_proxy.header_up_0 route)" = 'Cookie "__Host-vps_[a-z]+=[^;]*(?:; )?()" "$1"' ]
  [ "$(label "$cfg" caddy.handle.reverse_proxy.header_up_1 route)" = "X-Forwarded-Prefix /app" ]
  [ "$(label "$cfg" caddy.handle.reverse_proxy.header_up_2 route)" = -Forwarded ]
  [ "$(label "$cfg" caddy.handle.reverse_proxy.header_up_3 route)" = -X-Real-IP ]
  [ "$(label "$cfg" caddy.handle.reverse_proxy.header_down_0 route)" = -Service-Worker-Allowed ]
  [ "$(label "$cfg" caddy.handle.reverse_proxy.header_down_1 route)" = 'Set-Cookie "^__Host-vps_.*$()" "$1"' ]
  [ "$(label "$cfg" caddy.handle.reverse_proxy.header_down_2 route)" = -Cross-Origin-Opener-Policy ]
  [ "$(jq -r '[.services.route.labels[] | select(test("\"\"$"))] | length' <<<"$cfg")" = 0 ]
  # While the Webapp cannot answer (502 from the proxy or from Hermes, 503 from Hermes as it starts),
  # /app/* gets the starting page, which reloads itself, and none of what the Webapp sent
  # (scripts/check-hermes-proxy.sh runs it in the real proxy).
  [ "$(label "$cfg" caddy.handle.reverse_proxy.@hermes_starting.status route)" = "502 503" ]
  [ "$(label "$cfg" caddy.handle.reverse_proxy.handle_response route)" = "@hermes_starting" ]
  # For a navigation only (review round 9): an API call gets the Webapp's status as it is.
  nav="{http.request.header.Sec-Fetch-Mode} == 'navigate' || {http.request.method} == 'GET' && {http.request.header.Accept}.contains('text/html')"
  [ "$(label "$cfg" caddy.handle.reverse_proxy.handle_response.@hermes_navigation.expression route)" = "$nav" ]
  [ "$(label "$cfg" caddy.handle.reverse_proxy.handle_response.handle route)" = "@hermes_navigation" ]
  [ "$(jq -r '.services.route.labels["caddy.handle.reverse_proxy.handle_response.copy_response"]' <<<"$cfg")" = "" ]
  [ "$(label "$cfg" caddy.handle_errors.@hermes_starting.host route)" = hermes-ab12cd.example.com ]
  [ "$(label "$cfg" caddy.handle_errors.@hermes_starting.expression route)" = "{err.status_code} in [502, 503] && {http.request.orig_uri}.matches('^/app/') && ($nav)" ]
  [ "$(label "$cfg" caddy.handle_errors.handle route)" = "@hermes_starting" ]
  for at in caddy.handle.reverse_proxy.handle_response.handle caddy.handle_errors.handle; do
    [ "$(label "$cfg" "$at.header.Content-Type" route)" = '"text/html; charset=utf-8"' ]
    [ "$(label "$cfg" "$at.header.Cache-Control" route)" = no-store ]
    starting="$(label "$cfg" "$at.respond" route)"
    [[ "$starting" == '`<!DOCTYPE html>'*'<meta http-equiv="refresh" content="10">'*'<title>Hermes Agent is starting</title>'*'</html>` 503' ]]
    [[ "$starting" != *'<script'* && "$starting" != *'{'* ]]
  done
  [ "$(label "$cfg" caddy.handle.reverse_proxy.handle_response.handle.respond route)" = "$(label "$cfg" caddy.handle_errors.handle.respond route)" ]
  [ "$(jq -r '.services.route.labels | keys | length' <<<"$cfg")" = 36 ]
  # The page mounts its links directory once.
  [ "$(jq -r '[.services.page.volumes[] | select(.target == "/links")] | length' <<<"$cfg")" = 1 ]
}

# --- The login and exposure ----------------------------------------------------------------------

@test "app_create_admin keeps the install password's hash for the password check, and the password nowhere" {
  with_login
  [ -f "$(p /etc/vps-apps-auth/install.hash)" ]
  refute_grep -rqF Secret123 "$(p /etc)" "$DATA" "$STUB_TMP/docker.log"
}

@test "app_expose refuses while the password check does not answer or the page does not enforce its login" {
  prepared
  export VA_PAGE_CHECK_TRIES=2 VA_PAGE_CHECK_INTERVAL=0
  : >"$STUB_TMP/docker.log"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  [ ! -s "$STUB_TMP/docker.log" ]
  grep -qF 'hermes: refusing to expose, the password check does not answer' "$(p /var/log/vps-apps-install.log)"
  start_auth "$(p /run/vps-apps-auth/auth.sock)"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  refute_grep -q compose.expose.yml "$STUB_TMP/docker.log"
}

@test "app_expose refuses a page that shows its content without a session" {
  prepared
  export VA_PAGE_CHECK_TRIES=1 VA_PAGE_CHECK_INTERVAL=0
  start_auth "$(p /run/vps-apps-auth/auth.sock)"
  docker() {
    if [[ " $* " == *" exec -T page "* ]]; then
      printf 'HTTP/1.1 200 x\nLocation: \n\n<form action="/provider"><input name="api_key"></form>'
      return 0
    fi
    command docker "$@"
  }
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
}

@test "app_expose brings the setup stack up, proves the page's login in its container, then exposes" {
  with_login
  start_page
  page_exec_here
  : >"$STUB_TMP/docker.log"
  app_expose
  [ -f "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = app ]
  setup="$(grep -nxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env up -d" "$STUB_TMP/docker.log" | cut -d: -f1)"
  probe="$(grep -nF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env exec -T page python3 -I -c" "$STUB_TMP/docker.log" | head -n 1 | cut -d: -f1)"
  expose="$(grep -nxF "compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.expose.yml --env-file $DATA/.env up -d" "$STUB_TMP/docker.log" | cut -d: -f1)"
  [ -n "$setup" ] && [ -n "$probe" ] && [ -n "$expose" ]
  [ "$setup" -lt "$probe" ]
  [ "$probe" -lt "$expose" ]
}

@test "the real page shows nothing without a session, and its forms only with the root password" {
  start_page
  # The site's root, until the Webapp takes it, sends a visitor to the page at /_server/.
  head="$(real_curl -sS -D - -o /dev/null -H "Host: $PAGE_HOST" "$PAGE_URL/")"
  [[ "$head" == "HTTP/1.0 302 "* ]]
  grep -qi '^location: /_server/'$'\r''\?$' <<<"$head"
  PAGE_URL="$PAGE_URL/_server"
  head="$(real_curl -sS -D - -o "$F/page.html" -H "Host: $PAGE_HOST" "$PAGE_URL/")"
  [[ "$head" == "HTTP/1.0 303 "* ]]
  grep -qi '^location: /_server/login' <<<"$head"
  refute_grep -qF 'AI provider' "$F/page.html"
  code="$(real_curl -sS -o /dev/null -w '%{http_code}' -H "Host: $PAGE_HOST" -H "Origin: https://$PAGE_HOST" \
    --data-urlencode 'csrf=x' --data-urlencode "token=$TG_TOKEN" --data-urlencode 'allowed_users=12345' "$PAGE_URL/telegram")"
  [ "$code" = 303 ]
  [ -z "$(ls -A "$PAGE_INBOX")" ]
  page_login "$PAGE_URL" "" wrong-password
  [ "$LOGIN_CODE" = 401 ]
  page_login "$PAGE_URL" ""
  [ "$LOGIN_CODE" = 303 ]
  real_curl -sS -o "$F/page.html" -b "$COOKIE" -H "Host: $PAGE_HOST" "$PAGE_URL/"
  grep -qF '<h2>AI provider</h2>' "$F/page.html"
  # CSRF: a form without the session's value queues nothing; with it, one request.
  code="$(real_curl -sS -o /dev/null -w '%{http_code}' -b "$COOKIE" -H "Host: $PAGE_HOST" -H "Origin: https://$PAGE_HOST" \
    --data-urlencode 'csrf=x' --data-urlencode "token=$TG_TOKEN" --data-urlencode 'allowed_users=12345' "$PAGE_URL/telegram")"
  [ "$code" = 403 ]
  [ -z "$(ls -A "$PAGE_INBOX")" ]
  code="$(real_curl -sS -o /dev/null -w '%{http_code}' -b "$COOKIE" -H "Host: $PAGE_HOST" -H "Origin: https://$PAGE_HOST" \
    --data-urlencode "csrf=$(csrf_of "$F/page.html")" --data-urlencode "token=$TG_TOKEN" --data-urlencode 'allowed_users=12345' \
    "$PAGE_URL/telegram")"
  [ "$code" = 303 ]
  [ "$(jq -c . "$PAGE_INBOX/request")" = "{\"section\":\"telegram\",\"token\":\"$TG_TOKEN\",\"allowed_users\":[\"12345\"]}" ]
  # The token is in no log line and never on the page again.
  refute_grep -qF "$TG_TOKEN" "$PAGE_LOG"
  real_curl -sS -o "$F/page.html" -b "$COOKIE" -H "Host: $PAGE_HOST" "$PAGE_URL/"
  refute_grep -qF "$TG_TOKEN" "$F/page.html"
}

# ready_curl: a curl for app_ready_check over HTTPS (as in tests/app_ghrunner.bats).
ready_curl() {
  curl() {
    printf '%s\n' "$*" >>"$F/ready_argv"
    [ -z "${READY_RC:-}" ] || return "$READY_RC"
    case "${*: -1}" in
      */healthz) printf '%s' "${READY_HEALTH-ok}" ;;
      */_server/login) printf '%s' "${READY_LOGIN-<form method=\"post\" action=\"/_server/login\"><input name=\"password\" type=\"password\"></form>}" ;;
      */_server/) printf '%s' "${READY_HEAD-$'HTTP/1.1 303 See Other\r\nLocation: /_server/login\r\n\r\n'}" ;;
      *) return 22 ;;
    esac
  }
}

@test "the agent is ready once its start guard passed: never while it checks, or when it refused" {
  prepared
  ready_curl
  start_auth "$(p /run/vps-apps-auth/auth.sock)"
  app_ready_check
  grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env exec -T hermes cat /opt/vps-apps-state/guard" "$STUB_TMP/docker.log"
  for state in checking refused ''; do
    printf '%s\n' "$state" >"$F/guard"
    rm -f "$F/guarded"
    run app_ready_check
    [ "$status" -ne 0 ]
  done
  # rc restart: a refusal ends the wait at once (VA_RESTART_REFUSED), with the reasons; a check still
  # running waits.
  printf 'refused\n' >"$F/guard"
  printf 'strangers get an answer (unauthorized_dm_behavior is not ignore)\nGATEWAY_ALLOW_ALL_USERS is true\n' >"$F/guard_reasons"
  rm -f "$F/guarded"
  run app_restart_check
  [ "$status" -eq "$VA_RESTART_REFUSED" ]
  [ "${lines[0]}" = "rc restart: Hermes Agent does not start with its settings; change them (rc hermes setup, or the server page), then run rc restart:" ]
  [ "${lines[1]}" = "  - strangers get an answer (unauthorized_dm_behavior is not ignore)" ]
  [ "${lines[2]}" = "  - GATEWAY_ALLOW_ALL_USERS is true" ]
  printf 'checking\n' >"$F/guard"
  rm -f "$F/guarded"
  run app_restart_check
  [ "$status" -eq 1 ]
  rm -f "$F/guard"
  run app_restart_check
  [ "$status" -eq 0 ]
  # A page that says the agent does not run (stopped by hand) or does not start: once rc restart's
  # wait passes, rc restart itself says it runs again, never the watch as the guard's own next try.
  hermes_status_agent_gone
  app_restart_check
  [ "$(status_field state)" = done ]
  [ "$(status_field message)" = "The agent was restarted over SSH (rc restart), and it runs again." ]
  [ ! -e "$(hermes_agent_down_marker)" ]
  grep -qF "hermes: rc restart restarted the agent, and it runs again" "$(p /var/log/vps-apps-install.log)"
  # Nothing is written when the page said nothing of the agent being down.
  hermes_write_status done "Saved."
  app_restart_check
  [ "$(status_field message)" = "Saved." ]
  stop_auth
}

@test "app_ready_check needs the page's login over HTTPS, the password check, and the agent running" {
  prepared
  ready_curl
  start_auth "$(p /run/vps-apps-auth/auth.sock)"
  app_ready_check
  grep -qF -- "--resolve hermes-ab12cd.example.com:443:127.0.0.1 https://hermes-ab12cd.example.com/_server/healthz" "$F/ready_argv"
  refute_grep -qE -- '(^| )(-k|--insecure)( |$)' "$F/ready_argv"
  READY_HEAD=$'HTTP/1.1 200 OK\r\n\r\n' run app_ready_check
  [ "$status" -ne 0 ]
  READY_HEALTH='nope' run app_ready_check
  [ "$status" -ne 0 ]
  : >"$F/agent_down"
  run app_ready_check
  [ "$status" -ne 0 ]
  rm -f "$F/agent_down"
  stop_auth
  run app_ready_check
  [ "$status" -ne 0 ]
}

@test "app_domain_added serves every name, keeps every other line of the .env and recreates the stack" {
  with_login
  : >"$STUB_TMP/docker.log"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/before"
  mkdir -p "$(p /etc/vps-apps)"
  printf 'agent.example.org\n' >"$(p /etc/vps-apps/domains)"
  : >"$DATA/exposed"
  app_domain_added agent.example.org
  grep -qxF 'VA_SITE_ADDRS="hermes-ab12cd.example.com agent.example.org"' "$DATA/.env"
  diff <(grep -v '^VA_SITE_ADDRS=' "$BATS_TEST_TMPDIR/before") <(grep -v '^VA_SITE_ADDRS=' "$DATA/.env")
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  grep -qxF "compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.expose.yml --env-file $DATA/.env up -d" "$STUB_TMP/docker.log"
}

# --- A request from the page (the apply unit) ------------------------------------------------------

@test "no request: nothing happens and the status stays" {
  prepared
  cp "$DATA/status/status.json" "$BATS_TEST_TMPDIR/before"
  : >"$STUB_TMP/docker.log"
  hermes_handle_request
  cmp "$DATA/status/status.json" "$BATS_TEST_TMPDIR/before"
  [ ! -s "$STUB_TMP/docker.log" ]
}

@test "a chat platform's change pins its allow-list first, root checking the ids by the page's rules, then hermesctl.py writes the token; a removal empties the list first" {
  prepared
  env="$DATA/managed/.env"
  hermes_managed_write floor
  queue_request "{\"section\":\"telegram\",\"token\":\"$TG_TOKEN\",\"allowed_users\":[\"12345\",\"67890\"]}"
  run hermes_handle_request
  [ "$status" -eq 0 ]
  # The list is the server's before hermesctl.py runs; then the check and the restart.
  grep -qxF TELEGRAM_ALLOWED_USERS=12345,67890 "$F/lists_at_apply"
  [ "$(tr '\n' ' ' <"$F/order")" = "precheck restart " ]
  grep -qxF TELEGRAM_ALLOWED_USERS=12345,67890 "$env"
  grep -qxF "      allow_from: ['12345', '67890']" "$DATA/managed/config.yaml"
  # A removal empties that platform's list before hermesctl.py takes the token away.
  rm -f "$F/order"
  queue_request '{"section":"remove","platform":"telegram"}'
  run hermes_handle_request
  [ "$status" -eq 0 ]
  grep -qxF TELEGRAM_ALLOWED_USERS= "$F/lists_at_apply"
  grep -qxF TELEGRAM_ALLOWED_USERS= "$env"
  # Any other section changes no allow-list.
  hermes_managed_write floor TELEGRAM_ALLOWED_USERS=12345
  cp "$env" "$F/before"
  queue_request '{"section":"provider","provider":"openrouter","model":"m","base_url":"","api_key":""}'
  run hermes_handle_request
  cmp "$env" "$F/before"
  # Ids the server does not take: dropped before anything is written or applied.
  many="$(printf '"%s",' $(seq 10001 10021))"
  for ids in '["123"]' '["12345","12345"]' '["0012345"]' '[]' '"12345"' '[12345]' '["12345\n6"]' "[${many%,}]"; do
    rm -f "$F/order" "$F/apply_stdin"
    queue_request "{\"section\":\"telegram\",\"token\":\"\",\"allowed_users\":$ids}"
    run hermes_handle_request
    [ "$status" -ne 0 ]
    [[ "$(status_field message)" == "The allow-list is not one the server takes ("*"). Send the form again." ]]
    [ ! -e "$F/apply_stdin" ]
    [ ! -e "$F/order" ]
    cmp "$env" "$F/before"
  done
  # hermesctl.py refuses: the list before is pinned again.
  : >"$F/apply_fail"
  queue_request "{\"section\":\"telegram\",\"token\":\"\",\"allowed_users\":[\"67890\"]}"
  run hermes_handle_request
  [ "$status" -ne 0 ]
  grep -qxF TELEGRAM_ALLOWED_USERS=67890 "$F/lists_at_apply"
  grep -qxF TELEGRAM_ALLOWED_USERS=12345 "$env"
  rm -f "$F/apply_fail" "$F/apply_stdin" "$F/order"
  # A pin that cannot be written: nothing applied, nothing restarted, and the page says so.
  rm -rf "$DATA/managed"
  ln -s "$BATS_TEST_TMPDIR" "$DATA/managed"
  queue_request "{\"section\":\"telegram\",\"token\":\"$TG_TOKEN\",\"allowed_users\":[\"12345\"]}"
  run hermes_handle_request
  [ "$status" -ne 0 ]
  [ ! -e "$F/apply_stdin" ]
  [ ! -e "$F/order" ]
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "The server could not pin the allow-list for the agent, so nothing was saved and the agent runs with the settings before. Send the form again; if it happens again, /var/log/vps-apps-install.log says why." ]
}

@test "the page's password form: root hashes the password in the page's container, never the agent's, and pins the user name, the hash and a secret, in private mode only" {
  prepared
  env="$DATA/managed/.env"
  hermes_managed_write floor
  hermes_env_set "$DATA/.env" HERMES_WEBAPP private
  pw='correct horse battery'
  : >"$STUB_TMP/docker.log"
  queue_request "{\"section\":\"password\",\"username\":\"admin\",\"password\":\"$pw\"}"
  run hermes_handle_request
  [ "$status" -eq 0 ]
  grep -qxF HERMES_DASHBOARD_BASIC_AUTH_USERNAME=admin "$env"
  grep -qxF "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH=$(stub_hash)" "$env"
  grep -qxF HERMES_DASHBOARD_BASIC_AUTH_PASSWORD= "$env"
  grep -qE '^HERMES_DASHBOARD_BASIC_AUTH_SECRET=[0-9a-f]{64}$' "$env"
  # The password went to the page's container on stdin, and nowhere else.
  [ "$(cat "$F/hash_stdin")" = "$pw" ]
  grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env exec -T page python3 -I -c <code>" "$STUB_TMP/docker.log"
  refute_grep -qF "$pw" "$STUB_TMP/docker.log"
  refute_grep -rqF "$pw" "$DATA" "$RUN"
  [[ "$output" != *"$pw"* ]]
  refute_grep -q 'hermesctl.py apply' "$STUB_TMP/docker.log"
  [ "$(tr '\n' ' ' <"$F/order")" = "precheck restart " ]
  [ "$(status_field state)" = done ]
  [ "$(status_field message)" = "The password sign-in is set: open the Webapp through an SSH tunnel and sign in with admin. The agent restarted with it." ]
  # A new password keeps the session secret.
  secret="$(grep '^HERMES_DASHBOARD_BASIC_AUTH_SECRET=' "$env")"
  queue_request "{\"section\":\"password\",\"username\":\"ops\",\"password\":\"$pw\"}"
  run hermes_handle_request
  grep -qxF "$secret" "$env"
  grep -qxF HERMES_DASHBOARD_BASIC_AUTH_USERNAME=ops "$env"
  # A hash of another shape, a password the page's rules refuse there, or a user name root refuses:
  # nothing pinned, nothing restarted.
  cp "$env" "$F/before"
  for fault in hash_out hash_fail username; do
    rm -f "$F/order" "$F/hash_out" "$F/hash_fail"
    user=admin
    case "$fault" in
      hash_out) printf 'scrypt$1$1$1$x$y\n' >"$F/hash_out" ;;
      hash_fail) : >"$F/hash_fail" ;;
      username) user='a b' ;;
    esac
    queue_request "{\"section\":\"password\",\"username\":\"$user\",\"password\":\"$pw\"}"
    run hermes_handle_request
    [ "$status" -ne 0 ]
    cmp "$env" "$F/before"
    [ ! -e "$F/order" ]
    [ "$(status_field state)" = failed ]
  done
  [ "$(status_field message)" = "Enter a user name of letters, digits, dots, dashes and underscores." ]
  # Not in private mode: refused, nothing pinned.
  hermes_env_set "$DATA/.env" HERMES_WEBAPP off
  queue_request "{\"section\":\"password\",\"username\":\"admin\",\"password\":\"$pw\"}"
  run hermes_handle_request
  [ "$status" -ne 0 ]
  cmp "$env" "$F/before"
  [ "$(status_field message)" = "A password sign-in works only in private mode, through an SSH tunnel: switch the Webapp to private first." ]
  [ -z "$(ls -A "$RUN/work" | grep -v '^\.lock$')" ]
}

@test "the pinned password sign-in is taken away when the Webapp leaves private mode, and by the page's removal before hermesctl.py takes away an old one" {
  prepared
  env="$DATA/managed/.env"
  pinned() {
    hermes_env_set "$DATA/.env" HERMES_WEBAPP private
    hermes_managed_write floor HERMES_DASHBOARD_BASIC_AUTH_USERNAME=admin "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH=$(stub_hash)"
    grep -qxF HERMES_DASHBOARD_BASIC_AUTH_USERNAME=admin "$env"
  }
  emptied() {
    for k in "${VA_HERMES_PASSWORD_KEYS[@]}"; do grep -qxF "$k=" "$env"; done
  }
  for mode in off public; do
    pinned
    run hermes_set_mode "$mode"
    emptied
  done
  pinned
  run hermes_set_mode private
  grep -qxF HERMES_DASHBOARD_BASIC_AUTH_USERNAME=admin "$env"
  queue_request '{"section":"signin_remove","provider":"password"}'
  run hermes_handle_request
  emptied
  [ "$(cat "$F/apply_stdin")" = '{"section":"signin_remove","provider":"password"}' ]
}

@test "rc hermes allow sets a platform's allow-list as root: the page's rules for its three platforms, the generic id rule for another pinned one, none to empty it; then the check and the restart" {
  prepared
  # shellcheck source=../bin/rc.d/hermes.sh
  . "$ROOT_DIR/bin/rc.d/hermes.sh"
  env="$DATA/managed/.env"
  hermes_managed_write floor
  run rc_hermes_allow telegram 12345 67890
  [ "$status" -eq 0 ]
  grep -qxF TELEGRAM_ALLOWED_USERS=12345,67890 "$env"
  grep -qxF "      allow_from: ['12345', '67890']" "$DATA/managed/config.yaml"
  [ "$(tr '\n' ' ' <"$F/order")" = "precheck restart " ]
  [ "$output" = "The allow-list of telegram is set (2 id(s)). The agent restarted with it." ]
  [ "$(status_field message)" = "Changed over SSH (rc hermes allow telegram)." ]
  # Another platform whose list the server pins: the generic id rule.
  run rc_hermes_allow matrix @a:example.org
  [ "$status" -eq 0 ]
  grep -qxF MATRIX_ALLOWED_USERS=@a:example.org "$env"
  # No id: nobody.
  run rc_hermes_allow telegram
  [ "$status" -eq 0 ]
  grep -qxF TELEGRAM_ALLOWED_USERS= "$env"
  [ "$output" = "The allow-list of telegram is empty: nobody can talk to the agent there. The agent restarted with it." ]
  # Refused, nothing changed, nothing restarted.
  cp "$env" "$F/before"
  for args in "telegram 123" "telegram 12345 12345" "nosuch 1" "matrix *" "Telegram 12345" "matrix a,b" "slack U123" \
    "telegram $(seq -s ' ' 10001 10021)"; do
    rm -f "$F/order"
    set -f
    # shellcheck disable=SC2086 # one argument a word
    run rc_hermes_allow $args
    set +f
    [ "$status" -eq 2 ]
    [[ "$output" == "rc hermes allow: "* ]]
    cmp "$env" "$F/before"
    [ ! -e "$F/order" ]
  done
  # Settings the agent would not start with: pinned, not restarted, said.
  : >"$F/check_fail"
  run rc_hermes_allow telegram 12345
  [ "$status" -eq 1 ]
  [[ "$output" == "rc hermes allow: The allow-list of telegram is set (1 id(s)). Hermes Agent would not start with these settings ("*"), so it was not restarted and runs with the ones before." ]]
  refute_grep -qx restart "$F/order"
}

@test "rc hermes webapp password asks for a user name and the password twice and pins them as the page's form does" {
  prepared
  # shellcheck source=../bin/rc.d/hermes.sh
  . "$ROOT_DIR/bin/rc.d/hermes.sh"
  hermes_env_set "$DATA/.env" HERMES_WEBAPP private
  hermes_managed_write floor
  mkdir -p "$RUN/work"
  pw='correct horse battery'
  printf 'admin\n%s\n%s\n' "$pw" "$pw" >"$F/answers"
  : >"$STUB_TMP/docker.log"
  run rc_hermes_password <"$F/answers"
  [ "$status" -eq 0 ]
  grep -qxF HERMES_DASHBOARD_BASIC_AUTH_USERNAME=admin "$DATA/managed/.env"
  [ "$(cat "$F/hash_stdin")" = "$pw" ]
  [[ "$output" == *"The password sign-in is set: open the Webapp through an SSH tunnel and sign in with admin. The agent restarted with it."* ]]
  [[ "$output" != *"$pw"* ]]
  refute_grep -qF "$pw" "$STUB_TMP/docker.log"
  refute_grep -q 'webapp password' "$STUB_TMP/docker.log"
  [ ! -e "$RUN/work/password" ]
  # Two passwords that differ: nothing changes.
  cp "$DATA/managed/.env" "$F/before"
  printf 'ops\n%s\n%s\n' "$pw" "another password" >"$F/answers"
  run rc_hermes_password <"$F/answers"
  [ "$status" -ne 0 ]
  [[ "$output" == *"the two passwords differ, so nothing changed"* ]]
  cmp "$DATA/managed/.env" "$F/before"
}

@test "the watch takes an agent Docker restarted while its check ran (a new start time or restart count, its state the same) as one that was not checked" {
  prepared
  : >"$DATA/exposed"
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  echo 172.30.255.3 >"$F/proxy_ip"
  : >"$F/route_up"
  echo 1 >"$F/watch_exit"
  echo "2099-01-01T00:05:00Z 1" >"$F/started_after"
  : >"$STUB_TMP/docker.log"
  rm -f "$F/order"
  run hermes_watch
  [ "$status" -eq 0 ]
  [[ "$output" == *"rc hermes watch: the agent's container stopped or restarted while it was checked, so nothing was checked"* ]]
  [ ! -e "$(hermes_watch_later_record)" ]
  [ ! -e "$F/route_up" ]
  grep -qxF 'inspect --format {{.State.StartedAt}} {{.RestartCount}} 0123abcd' "$STUB_TMP/docker.log"
  # The same start: a check that could not run this time, counted toward the restart.
  rm -f "$F/started_after" "$F/order"
  run hermes_watch
  [ "$status" -ne 0 ]
  [ "$(cat "$(hermes_watch_later_record)")" = 1 ]
}

@test "a request reaches hermesctl.py on stdin, as the user hermes; the agent restarts; the page gets the message and the settings" {
  prepared
  req="{\"section\":\"telegram\",\"token\":\"$TG_TOKEN\",\"allowed_users\":[\"12345\"]}"
  queue_request "$req"
  : >"$STUB_TMP/docker.log"
  run hermes_handle_request
  [ "$status" -eq 0 ]
  [ "$(cat "$F/apply_stdin")" = "$req" ]
  # Into the agent that runs (no second container of a 6 GB image), stdin passed on.
  grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env exec -T --user 10000:10000 -e HOME=/opt/data hermes /opt/hermes/.venv/bin/python -I /opt/vps-apps/hermesctl.py apply" "$STUB_TMP/docker.log"
  refute_grep -qF -- "run --rm" "$STUB_TMP/docker.log"
  # The settings are checked before the agent restarts (as its next start sees them, precheck), and
  # the agent is seen running after.
  [ "$(tr '\n' ' ' <"$F/order")" = "precheck restart " ]
  grep -qxF 'inspect --format {{.State.Running}} {{.State.Restarting}} {{.RestartCount}} 0123abcd' "$STUB_TMP/docker.log"
  [ "$(status_field state)" = done ]
  # No word from the gateway on Telegram within the wait (this describe has no connections).
  [ "$(status_field message)" = "Telegram is set up for 1 allowed user(s). The agent restarted with it; it has not connected to Telegram yet (rc status says when it does)." ]
  [ "$(status_field settings.platforms.telegram.allowed_users[0])" = 12345 ]
  # The secret is on no command line, in no line the unit logs, in no file left behind.
  refute_grep -qF "$TG_TOKEN" "$STUB_TMP/docker.log"
  [[ "$output" != *"$TG_TOKEN"* ]]
  [[ "$output" == "hermes: applying the telegram settings"*"hermes: the telegram settings were applied and the agent restarted; not connected yet" ]]
  refute_grep -rqF "$TG_TOKEN" "$DATA" "$RUN"
  [ -z "$(ls -A "$RUN/inbox")" ]
  [ -z "$(ls "$RUN/work")" ]
}

@test "hermesctl.py runs in the agent that runs, and in a container of its own from the image only when it is down" {
  prepared
  : >"$STUB_TMP/docker.log"
  hermes_ctl describe >/dev/null
  grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env exec -T --user 10000:10000 -e HOME=/opt/data hermes /opt/hermes/.venv/bin/python -I /opt/vps-apps/hermesctl.py describe" "$STUB_TMP/docker.log"
  refute_grep -qF -- "run --rm" "$STUB_TMP/docker.log"
  : >"$F/agent_down"
  : >"$STUB_TMP/docker.log"
  hermes_ctl describe >/dev/null
  grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env run --rm --no-deps -T --user 10000:10000 -e HOME=/opt/data --entrypoint /opt/hermes/.venv/bin/python hermes-run -I /opt/vps-apps/hermesctl.py describe" "$STUB_TMP/docker.log"
  refute_grep -qF -- " exec " "$STUB_TMP/docker.log"
}

@test "the status says working before the request leaves the inbox, so the page never shows the last outcome as the new one" {
  prepared
  hermes_write_status "done" "The last change."
  queue_request '{"section":"remove","platform":"slack"}'
  # The rename out of the inbox, with the status the page reads at that moment.
  mv() {
    if [ "$1" = -fT ]; then jq -r .state "$DATA/status/status.json" >>"$F/state_at_take"; fi
    command mv "$@"
  }
  hermes_handle_request
  [ "$(cat "$F/state_at_take")" = working ]
  [ "$(status_field state)" = done ]
}

@test "a request hermesctl.py refuses fails with its message alone, and the agent is not restarted" {
  prepared
  : >"$F/apply_fail"
  queue_request "{\"section\":\"telegram\",\"token\":\"\",\"allowed_users\":[\"12345\"]}"
  run hermes_handle_request
  [ "$status" -ne 0 ]
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "Paste the Telegram token: none is saved yet." ]
  [ ! -e "$F/order" ]
  [ "$(status_field settings.provider.name)" = openrouter ]
}

@test "a lock-down key changed over SSH does not hold the page's change back; a check that could not run says so" {
  prepared
  queue_request "{\"section\":\"telegram\",\"token\":\"$TG_TOKEN\",\"allowed_users\":[\"12345\"]}"
  : >"$F/lockdown_drift"
  run hermes_handle_request
  [ "$status" -eq 0 ]
  [ "$(tr '\n' ' ' <"$F/order")" = "precheck restart " ]
  [ "$(status_field state)" = done ]
  # The check could not run (70: Hermes's code is not what it knows): nothing restarted, and the page
  # does not blame the settings, nor promise that a few minutes put it right.
  rm -f "$F/order"
  : >"$F/check_unchecked"
  queue_request "{\"section\":\"telegram\",\"token\":\"$TG_TOKEN\",\"allowed_users\":[\"12345\"]}"
  run hermes_handle_request
  [ "$status" -eq 1 ]
  [ "$(tr '\n' ' ' <"$F/order")" = "precheck " ]
  [ "$(status_field state)" = failed ]
  [[ "$(status_field message)" == *"The settings could not be checked (Hermes Agent's code is not what the check knows), so the agent was not restarted and runs with the ones before. rc status and rc logs hermes say more." ]]
  [[ "$(status_field message)" != *"would not start"* ]]
  [[ "$(status_field message)" != *"few minutes"* ]]
  # The check could not run this time (75: a full disk, a check that took too long): nothing
  # restarted, and the page says to send the form again, without promising that a while fixes it.
  rm -f "$F/order" "$F/check_unchecked"
  : >"$F/check_later"
  queue_request "{\"section\":\"telegram\",\"token\":\"$TG_TOKEN\",\"allowed_users\":[\"12345\"]}"
  run hermes_handle_request
  [ "$status" -eq 1 ]
  [ "$(tr '\n' ' ' <"$F/order")" = "precheck " ]
  [ "$(status_field state)" = failed ]
  [[ "$(status_field message)" == *"The settings could not be checked this time, so the agent was not restarted and runs with the ones before. Send the form again; if it happens again, rc logs hermes says why." ]]
  [[ "$(status_field message)" != *"would not start"* ]]
  [[ "$(status_field message)" != *"few minutes"* ]]
}

@test "an agent that does not restart is said on the page" {
  prepared
  : >"$F/restart_fail"
  queue_request "{\"section\":\"remove\",\"platform\":\"slack\"}"
  run hermes_handle_request
  [ "$status" -ne 0 ]
  [ "$(status_field state)" = failed ]
  [[ "$(status_field message)" == *"The agent did not restart: rc status and rc logs hermes say why. $VA_HERMES_AGENT_DOWN_NOTE" ]]
}

@test "settings the agent would not start with are saved, the agent is not restarted, and the page says so" {
  prepared
  : >"$F/check_fail"
  queue_request '{"section":"remove","platform":"slack"}'
  run hermes_handle_request
  [ "$status" -ne 0 ]
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "Telegram is set up for 1 allowed user(s). Hermes Agent would not start with these settings (strangers get an answer (unauthorized_dm_behavior is not ignore)), so it was not restarted and runs with the ones before. Change them and send the form again." ]
  refute_grep -qx restart "$F/order"
}

@test "an agent that stops, or that Docker restarts again and again, after its restart is said on the page" {
  prepared
  for after in 'true false 2' 'false false 0' 'true true 0'; do
    rm -f "$F/order" "$F/inspected"
    printf 'true false 0\n%s\n' "$after" >"$F/state_after"
    queue_request '{"section":"remove","platform":"slack"}'
    run hermes_handle_request
    [ "$status" -ne 0 ]
    [ "$(status_field state)" = failed ]
    [ "$(status_field message)" = "Telegram is set up for 1 allowed user(s). The agent did not keep running after its restart: rc status and rc logs hermes say why. $VA_HERMES_AGENT_DOWN_NOTE" ]
  done
}

@test "after its restart the agent is waited for until its start guard passed, and a refusal is said with its reason" {
  prepared
  printf 'checking\nchecking\npassed\n' >"$F/guard"
  queue_request '{"section":"remove","platform":"slack"}'
  run hermes_handle_request
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$F/guarded")" -eq 3 ]
  [ "$(status_field state)" = done ]
  # Refused at its start (changed by hand while the request ran): the first reason on the page.
  rm -f "$F/guarded" "$F/order"
  printf 'checking\nrefused\n' >"$F/guard"
  printf 'strangers get an answer\nthe second reason\n' >"$F/guard_reasons"
  queue_request '{"section":"remove","platform":"slack"}'
  run hermes_handle_request
  [ "$status" -ne 0 ]
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "Telegram is set up for 1 allowed user(s). Hermes Agent refuses to start with these settings: strangers get an answer. rc status lists every reason. $VA_HERMES_AGENT_DOWN_NOTE" ]
  # A check that never ends within the wait.
  rm -f "$F/guarded" "$F/order"
  printf 'checking\n' >"$F/guard"
  queue_request '{"section":"remove","platform":"slack"}'
  run hermes_handle_request
  [ "$status" -ne 0 ]
  [ "$(wc -l <"$F/guarded")" -eq "$VA_HERMES_START_TRIES" ]
  [ "$(status_field state)" = checking ]
  [ "$(status_field message)" = "Telegram is set up for 1 allowed user(s). $VA_HERMES_STILL_CHECKING" ]
  [ "$VA_HERMES_STILL_CHECKING" = "The agent restarted, and its start guard is still checking its settings; the page says what came of it after the server's next check, within 15 minutes." ]
  [ -e "$(hermes_agent_down_marker)" ]
  [ -e "$(hermes_agent_pending_marker)" ]
}

@test "a request that fails without a word from hermesctl.py says the settings may be partly applied" {
  prepared
  : >"$F/apply_silent"
  queue_request '{"section":"remove","platform":"slack"}'
  run hermes_handle_request
  [ "$status" -ne 0 ]
  [ "$(status_field message)" = "The settings could not all be saved, so they may be partly applied. Send the form again." ]
  [ ! -e "$F/order" ]
}

@test "after a chat platform's change the page says whether Hermes connected it, never Hermes's own words" {
  prepared
  req="{\"section\":\"telegram\",\"token\":\"$TG_TOKEN\",\"allowed_users\":[\"12345\"]}"
  base="Telegram is set up for 1 allowed user(s)."
  # outcome <connection-json...>: describe answers these in turn after the request.
  outcome() {
    rm -f "$F/described" "$F/order"
    : >"$F/describe.seq"
    for c in "$@"; do connections "$c" >>"$F/describe.seq"; done
    queue_request "$req"
    run hermes_handle_request
  }
  outcome '{"state":"connecting","reason":"","at":""}' '{"state":"connecting","reason":"","at":""}' \
    '{"state":"failed","reason":"token","at":"2099-01-01T00:00:00"}'
  [ "$status" -ne 0 ]
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "$base The agent restarted, but Hermes could not connect to Telegram: the token was refused. Paste the bot's token again." ]
  [ "$(status_field settings.connections.telegram.reason)" = token ]
  outcome '{"state":"connected","reason":"","at":"2099-01-01T00:00:00"}'
  [ "$status" -eq 0 ]
  [ "$(status_field state)" = done ]
  [ "$(status_field message)" = "$base The agent restarted with it and is connected to Telegram." ]
  outcome '{"state":"failed","reason":"missing","at":"2099-01-01T00:00:00"}'
  [ "$(status_field message)" = "$base The agent restarted, but Hermes could not connect to Telegram: a token it needs is not saved." ]
  outcome '{"state":"failed","reason":"other","at":"2099-01-01T00:00:00"}'
  [ "$(status_field message)" = "$base The agent restarted, but Hermes could not connect to Telegram: rc logs hermes says why." ]
  # What an earlier gateway wrote, or nothing yet, within the wait: said as not yet connected.
  outcome '{"state":"failed","reason":"token","at":"2000-01-01T00:00:00"}'
  [ "$status" -eq 0 ]
  [ "$(status_field state)" = done ]
  [ "$(status_field message)" = "$base The agent restarted with it; it has not connected to Telegram yet (rc status says when it does)." ]
  [ "$(wc -l <"$F/described")" -eq $((VA_HERMES_CONNECT_TRIES + 1)) ]
  # A provider change or a platform turned off waits for no connection.
  rm -f "$F/described"
  queue_request '{"section":"remove","platform":"slack"}'
  run hermes_handle_request
  [ "$(wc -l <"$F/described")" -eq 1 ]
}

@test "requests that are not the page's are dropped before they reach the agent" {
  prepared
  # The API server is never one of the page's (it is turned on over SSH only), and the Webapp takes
  # one of its three modes and nothing else.
  for bad in 'not json' '[]' '{"section":"webapp","enabled":true}' '{"section":"webapp","mode":"api"}' \
    '{"section":"api_server","enabled":true}' '{"section":"api_server","key":"k"}' '{"section":1}' '"telegram"'; do
    queue_request "$bad"
    : >"$STUB_TMP/docker.log"
    run hermes_handle_request
    [ "$status" -ne 0 ]
    [ "$(status_field state)" = failed ]
    [ "$(status_field message)" = "The request is not valid. Send the form again." ]
    refute_grep -q hermesctl "$STUB_TMP/docker.log"
    [ -z "$(ls -A "$RUN/inbox")" ]
  done
}

@test "a symlink, a hard link, a directory, an oversized request or another user's is dropped and never followed" {
  prepared
  printf 'secret' >"$F/target"
  ln -s "$F/target" "$RUN/inbox/request"
  run hermes_handle_request
  [ "$status" -ne 0 ]
  [ "$(status_field message)" = "The request could not be read. Send the form again." ]
  [ -f "$F/target" ]
  ln "$F/target" "$RUN/inbox/request"
  run hermes_handle_request
  [ "$status" -ne 0 ]
  [ "$(cat "$F/target")" = secret ]
  mkdir "$RUN/inbox/request"
  run hermes_handle_request
  [ "$status" -ne 0 ]
  head -c 5000 /dev/zero | tr '\0' a >"$RUN/inbox/request"
  run hermes_handle_request
  [ "$status" -ne 0 ]
  sed -i 's/^PAGE_UID=.*/PAGE_UID=4242/' "$DATA/.env"
  queue_request '{"section":"remove","platform":"slack"}'
  run hermes_handle_request
  [ "$status" -ne 0 ]
  refute_grep -q hermesctl "$STUB_TMP/docker.log"
  [ -z "$(ls -A "$RUN/inbox")" ]
}

@test "apply.sh refuses when Hermes Agent is not the installed app, and does nothing without a request" {
  run bash "$APP_DIR/apply.sh"
  [ "$status" -eq 2 ]
  mkdir -p "$(p /etc/vps-apps)"
  printf 'APP=ghrunner\nMODE=\nVA_HOST=x.example.com\nVA_IP=203.0.113.9\nADMIN_EMAIL=\n' >"$(p /etc/vps-apps/app.env)"
  run bash "$APP_DIR/apply.sh"
  [ "$status" -eq 2 ]
  prepared
  printf 'APP=hermes\nMODE=\nVA_HOST=%s\nVA_IP=203.0.113.9\nADMIN_EMAIL=\n' "$VA_HOST" >"$(p /etc/vps-apps/app.env)"
  cp "$DATA/status/status.json" "$BATS_TEST_TMPDIR/before"
  run bash "$APP_DIR/apply.sh"
  [ "$status" -eq 0 ]
  cmp "$DATA/status/status.json" "$BATS_TEST_TMPDIR/before"
}

@test "apply.sh stopped by systemd (SIGTERM) while working leaves the status failed" {
  prepared
  mkdir -p "$(p /etc/vps-apps)" "$BATS_TEST_TMPDIR/bin"
  printf 'APP=hermes\nMODE=\nVA_HOST=%s\nVA_IP=203.0.113.9\nADMIN_EMAIL=\n' "$VA_HOST" >"$(p /etc/vps-apps/app.env)"
  hermes_write_status working "Applying the telegram settings."
  # What a run leaves in the work directory while it works: the request and hermesctl.py's output.
  printf '{"section":"telegram","token":"%s"}' "$TG_TOKEN" >"$RUN/work/request"
  printf 'hermes says: %s\n' "$TG_TOKEN" >"$RUN/work/out"
  printf '#!/bin/sh\n: >"%s/hung"\nexec sleep 30\n' "$F" >"$BATS_TEST_TMPDIR/bin/flock"
  chmod +x "$BATS_TEST_TMPDIR/bin/flock"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$APP_DIR/apply.sh" 3>&- &
  pid=$!
  for _ in $(seq 100); do
    [ ! -e "$F/hung" ] || break
    sleep 0.05
  done
  [ -e "$F/hung" ]
  # shellcheck disable=SC2046 # one pid per word
  kill -TERM "$pid" $(pgrep -P "$pid")
  wait "$pid" || true
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "Applying the settings was interrupted. Send the form again." ]
  # Nothing of the request is left behind on the tmpfs.
  [ ! -e "$RUN/work/request" ]
  [ ! -e "$RUN/work/out" ]
}

@test "hermes_message keeps hermesctl.py's own line only, printable and short" {
  printf 'noise\nhermesctl: first\nmore noise with a token\nhermesctl: The agent uses m from OpenAI.\x1b[31m\n' >"$F/out"
  [ "$(hermes_message "$F/out")" = "The agent uses m from OpenAI.[31m" ]
  printf 'hermesctl: %s\n' "$(printf 'a%.0s' $(seq 400))" >"$F/out"
  [ "$(hermes_message "$F/out" | wc -c)" = 300 ]
  printf 'only noise\n' >"$F/out"
  [ -z "$(hermes_message "$F/out")" ]
}

# --- rc update, rc status, rc hermes setup ----------------------------------------------------------

# updated <tag...>: rc update up to app_update_config, with Docker Hub listing these tags: the .env
# resolved by app_update_env, then applied.
updated() {
  hub_tags "$@"
  app_update_env "$DATA/.env" "$F/out" >/dev/null
  apply_env_images "$DATA/.env" "$F/out"
}

@test "rc update moves to the newest v1 release, backed up from the image that runs now once the new one is pulled, right before its check" {
  prepared
  hub_tags v1.0.8 v1.0.9
  old="$(grep '^HERMES_IMAGE=' "$DATA/.env")"
  : >"$STUB_TMP/docker.log"
  run app_update_env "$DATA/.env" "$F/out"
  [ "$status" -eq 0 ]
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.9' "$F/out"
  want="$(printf '%s' nousresearch/hermes-agent:v1.0.9 | sha256sum | cut -d' ' -f1)"
  grep -qxF "HERMES_IMAGE=nousresearch/hermes-agent@sha256:$want" "$F/out"
  # What rc update prints once the move happened (never before: bin/rc.d/update.sh).
  [ "$output" = "rc update: Hermes Agent moved to nousresearch/hermes-agent:v1.0.9; its data was backed up first, to /opt/data/backups/hermes-backup-<time>.zip in its volume (the newest three are kept)" ]
  # No backup before the pull: a pull that fails makes none.
  [ ! -e "$F/order" ]
  # The image it replaces, for app_update_config, root's only.
  [ "$(cat "$DATA/update-previous")" = "$old
HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.8
HERMES_IMAGE_NEW=nousresearch/hermes-agent@sha256:$want
HERMES_BACKUP_PENDING=yes
HERMES_ENV_IMAGE=${old#HERMES_IMAGE=}
HERMES_ENV_REF=nousresearch/hermes-agent:v1.0.8" ]
  [ "$(stat -c %a "$DATA/update-previous")" = 600 ]
  # The .env itself is not written by the hook, and every line but the images stays.
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.8' "$DATA/.env"
  diff <(grep -v '_IMAGE=\|_IMAGE_REF=' "$DATA/.env") <(grep -v '_IMAGE=\|_IMAGE_REF=' "$F/out")
  # Pulled: the backup, from the image the agent runs now named to compose over the .env's, then the
  # check.
  apply_env_images "$DATA/.env" "$F/out"
  run app_update_config
  [ "$status" -eq 0 ]
  [ "$(tr '\n' ' ' <"$F/order")" = "backup names precheck " ]
  # The pins are written with the names the new release reports (its registry), in a container of
  # it: no image is named over the .env's, which names the new one, as for the precheck.
  [ "$(cat "$F/names_image")" = "" ]
  grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env run --rm --no-deps -T --user 10000:10000 -e HOME=/opt/data --entrypoint /opt/hermes/.venv/bin/python hermes-run -I /opt/vps-apps/hermesctl.py names" "$STUB_TMP/docker.log"
  grep -qxF "HERMES_IMAGE=nousresearch/hermes-agent@sha256:$want" "$DATA/.env"
  grep -qxF ZULIP_ALLOWED_USERS= "$DATA/managed/.env"
  grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env run --rm --no-deps -T --user 10000:10000 -e HOME=/opt/data --entrypoint /opt/hermes/.venv/bin/python hermes-run -I /opt/vps-apps/hermesctl.py backup" "$STUB_TMP/docker.log"
  [ "$(cat "$F/backup_image")" = "${old#HERMES_IMAGE=}" ]
  # What the backup said (paths only) is in the install log.
  grep -qE 'hermes: hermes backup: Scanning .* Backup complete: /opt/data/backups/hermes-backup-1\.zip ' "$(p /var/log/vps-apps-install.log)"
}

@test "the backup's name is the archive hermes backup says it made, whatever else its output names" {
  prepared
  hermes_backup img1
  [ "$HERMES_BACKUP_NAME" = hermes-backup-1.zip ]
  # Past the third, the prune line follows; the name is still the archive made.
  for i in 2 3 4; do hermes_backup img1; done
  [ "$HERMES_BACKUP_NAME" = hermes-backup-4.zip ]
  # Any other archive name in the output (a folder the backup skipped, a later line) is not it.
  printf 'Scanning ~/. ...\n\nBackup complete: /opt/data/backups/hermes-backup-2026-12-23-014716.zip\n\n  Excluded directories:\n    plugins/hermes-backup-9999.zip/\n\nRestore with: hermes import hermes-backup-2026-12-23-014716.zip\n  Pruned hermes-backup-0001.zip\n' >"$F/backup_out"
  hermes_backup img1
  [ "$HERMES_BACKUP_NAME" = hermes-backup-2026-12-23-014716.zip ]
  # One written at the top of /opt/data (as before live test 8, where each held every earlier one)
  # is not one hermesctl.py backup made: nothing to replace later.
  printf 'Backup complete: /opt/data/hermes-backup-2026-12-23-015000.zip\n' >"$F/backup_out"
  hermes_backup img1
  [ -z "$HERMES_BACKUP_NAME" ]
  # An incomplete backup (errors) names nothing to replace later, and the log says so.
  printf 'Backup incomplete: /opt/data/backups/hermes-backup-2026-12-23-020000.zip\n' >"$F/backup_out"
  hermes_backup img1
  [ -z "$HERMES_BACKUP_NAME" ]
  grep -qF "hermes: hermes backup did not say it completed an archive" "$(p /var/log/vps-apps-install.log)"
}

@test "tries of the same move that fail again replace their own backup, so the newest three stay ones worth keeping" {
  prepared
  updated v1.0.8 v1.0.9
  : >"$F/check_later"
  run app_update_config
  [ "$status" -eq "$VA_UPDATE_KEPT" ]
  refute_grep -q -- '--entrypoint rm' "$STUB_TMP/docker.log"
  # The next try of the same move: the first try's backup removed, then a new one.
  : >"$STUB_TMP/docker.log"
  updated v1.0.8 v1.0.9
  run app_update_config
  [ "$status" -eq "$VA_UPDATE_KEPT" ]
  rm_at="$(grep -n -- '--entrypoint rm hermes-run -f -- /opt/data/backups/hermes-backup-1.zip$' "$STUB_TMP/docker.log" | cut -d: -f1)"
  backup_at="$(grep -n 'hermes-run -I /opt/vps-apps/hermesctl.py backup$' "$STUB_TMP/docker.log" | cut -d: -f1)"
  [ -n "$rm_at" ]
  [ "$rm_at" -lt "$backup_at" ]
  # It passes; a later move to another release keeps this one's backup.
  rm -f "$F/check_later"
  updated v1.0.8 v1.0.9
  app_update_config
  : >"$STUB_TMP/docker.log"
  updated v1.0.8 v1.0.9 v1.0.10
  app_update_config
  grep -q 'hermes-run -I /opt/vps-apps/hermesctl.py backup$' "$STUB_TMP/docker.log"
  refute_grep -q -- '--entrypoint rm' "$STUB_TMP/docker.log"
}

@test "a move that completed is no earlier try: a later move to the same release keeps that move's backup" {
  prepared
  old="$(grep '^HERMES_IMAGE=' "$DATA/.env")"
  updated v1.0.8 v1.0.9
  app_update_config
  # The move completed: its record is gone, so nothing later takes its backup for an unfinished try's.
  [ ! -e "$(hermes_move_backup_record)" ]
  # Back on v1.0.8 by hand, then moved to v1.0.9 again: the first move's backup stays.
  sed -i "s#^HERMES_IMAGE=.*#$old#; s#^HERMES_IMAGE_REF=.*#HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.8#" "$DATA/.env"
  : >"$STUB_TMP/docker.log"
  updated v1.0.8 v1.0.9
  app_update_config
  grep -q 'hermes-run -I /opt/vps-apps/hermesctl.py backup$' "$STUB_TMP/docker.log"
  refute_grep -q -- '--entrypoint rm' "$STUB_TMP/docker.log"
  # The daily update: a try whose new release does not start is unfinished, so its record stays and the
  # next try replaces that try's backup; the try that completes clears the record.
  sed -i "s#^HERMES_IMAGE=.*#$old#; s#^HERMES_IMAGE_REF=.*#HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.8#" "$DATA/.env"
  hub_tags v1.0.8 v1.0.9
  printf 'checking\nrefused\npassed\n' >"$F/guard"
  printf "the settings could not be checked: the check could not run (exit 70); rc logs hermes says why\n" >"$F/guard_reasons"
  rm -f "$F/order"
  run hermes_update_image
  [ "$status" -ne 0 ]
  grep -qxF "$old" "$DATA/.env"
  tried="$(hermes_env_get "$(hermes_move_backup_record)" HERMES_BACKUP)"
  [[ "$tried" =~ ^hermes-backup-[0-9]+\.zip$ ]]
  rm -f "$F/guard" "$F/guarded" "$F/order"
  : >"$STUB_TMP/docker.log"
  run hermes_update_image
  [ "$status" -eq 0 ]
  grep -q -- "--entrypoint rm hermes-run -f -- /opt/data/backups/$tried\$" "$STUB_TMP/docker.log"
  [ ! -e "$(hermes_move_backup_record)" ]
}

@test "rc update moves from the image the agent runs when the .env names one it never ran, so that image is checked first" {
  prepared
  hub_tags v1.0.8
  # The .env names the release the tag resolves to, but the agent runs another one (an rc update
  # that stopped between its .env and its pull, or a hand edit): that release's check never ran here.
  running="nousresearch/hermes-agent@sha256:$(printf 'a%.0s' $(seq 64))"
  printf '%s\n' "$running" >"$F/agent_image"
  echo nousresearch/hermes-agent:v1.0.7 >"$F/agent_ref"
  want="$(printf '%s' nousresearch/hermes-agent:v1.0.8 | sha256sum | cut -d' ' -f1)"
  sed -i "s#^HERMES_IMAGE=.*#HERMES_IMAGE=nousresearch/hermes-agent@sha256:$want#" "$DATA/.env"
  run app_update_env "$DATA/.env" "$F/out"
  [ "$status" -eq 0 ]
  grep -qxF "HERMES_IMAGE=nousresearch/hermes-agent@sha256:$want" "$F/out"
  # A move from the image it runs: recorded for app_update_config's backup and check with that image's
  # own tag (its container's label), so a rollback names what it runs.
  [ "$(cat "$DATA/update-previous")" = "HERMES_IMAGE=$running
HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.7
HERMES_IMAGE_NEW=nousresearch/hermes-agent@sha256:$want
HERMES_BACKUP_PENDING=yes
HERMES_ENV_IMAGE=nousresearch/hermes-agent@sha256:$want
HERMES_ENV_REF=nousresearch/hermes-agent:v1.0.8" ]
  cp "$DATA/update-previous" "$F/record"
  cp "$DATA/.env" "$F/env-before"
  apply_env_images "$DATA/.env" "$F/out"
  run app_update_config
  [ "$(cat "$F/backup_image")" = "$running" ]
  cp "$F/env-before" "$DATA/.env"
  cp "$F/record" "$DATA/update-previous"
  # A container made before the label: the .env's tag.
  rm -f "$F/agent_ref" "$F/order" "$DATA/update-previous"
  run app_update_env "$DATA/.env" "$F/out"
  [ "$status" -eq 0 ]
  [ "$(hermes_env_get "$DATA/update-previous" HERMES_IMAGE_REF)" = nousresearch/hermes-agent:v1.0.8 ]
  grep -qF "hermes: the agent runs $running, not the image $DATA/.env names" "$(p /var/log/vps-apps-install.log)"
  # The agent runs what the .env names: no move, no backup, no record.
  rm -f "$F/agent_image" "$F/order" "$DATA/update-previous"
  run app_update_env "$DATA/.env" "$F/out"
  [ "$status" -eq 0 ]
  [ ! -e "$F/order" ]
  [ ! -e "$DATA/update-previous" ]
}

@test "the image the agent runs is read from its container even once it stopped; with none at all, the .env's, said in the log" {
  prepared
  running="nousresearch/hermes-agent@sha256:$(printf 'a%.0s' $(seq 64))"
  printf '%s\n' "$running" >"$F/agent_image"
  echo nousresearch/hermes-agent:v1.0.7 >"$F/agent_ref"
  # Stopped (its start guard refused, Docker gave up): still the image it ran.
  : >"$F/agent_down"
  hermes_from "$DATA/.env"
  [ "$HERMES_FROM" = "$running" ]
  [ "$HERMES_FROM_REF" = nousresearch/hermes-agent:v1.0.7 ]
  # No container at all: the .env's, and the log says the image the agent runs could not be read.
  : >"$F/agent_gone"
  hermes_from "$DATA/.env"
  [ "$HERMES_FROM" = "$(hermes_env_get "$DATA/.env" HERMES_IMAGE)" ]
  grep -qF "hermes: no container of the agent to read the image it runs from; the one $DATA/.env names ($(hermes_env_get "$DATA/.env" HERMES_IMAGE_REF)) is taken" "$(p /var/log/vps-apps-install.log)"
  # The watch still looks only at a running agent.
  : >"$DATA/exposed"
  : >"$STUB_TMP/docker.log"
  run hermes_watch
  refute_grep -q 'hermesctl.py watch' "$STUB_TMP/docker.log"
}

@test "rc update that rolls back onto another image or tag than the .env had (set by hand) says so, on screen and in the log" {
  prepared
  hub_tags v1.0.8 v1.0.9
  running="nousresearch/hermes-agent@sha256:$(printf 'a%.0s' $(seq 64))"
  printf '%s\n' "$running" >"$F/agent_image"
  echo nousresearch/hermes-agent:v1.0.7 >"$F/agent_ref"
  hand="nousresearch/hermes-agent@sha256:$(printf 'c%.0s' $(seq 64))"
  sed -i -e "s#^HERMES_IMAGE=.*#HERMES_IMAGE=$hand#" -e "s#^HERMES_IMAGE_REF=.*#HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.8#" "$DATA/.env"
  updated v1.0.8 v1.0.9
  # Its check could not run (not a refusal, so the next update tries it again).
  : >"$F/check_later"
  run app_update_config
  [ "$status" -eq "$VA_UPDATE_KEPT" ]
  grep -qxF "HERMES_IMAGE=$running" "$DATA/.env"
  [[ "$output" == *"rc update: $DATA/.env named nousresearch/hermes-agent:v1.0.8, an image the agent does not run; it now names nousresearch/hermes-agent:v1.0.7, the one it runs"* ]]
  grep -qF "hermes: $DATA/.env named nousresearch/hermes-agent:v1.0.8, an image the agent does not run; it now names nousresearch/hermes-agent:v1.0.7, the one it runs" "$(p /var/log/vps-apps-install.log)"
  # The .env named what the agent runs: a rollback onto it says nothing more.
  rm -f "$F/agent_image" "$F/agent_ref"
  updated v1.0.8 v1.0.9
  run app_update_config
  [ "$status" -eq "$VA_UPDATE_KEPT" ]
  [[ "$output" != *"an image the agent does not run"* ]]
}

@test "a backup that fails keeps the release that runs and says where its output is; no new image means no backup" {
  prepared
  cp "$DATA/.env" "$F/before"
  updated v1.0.8 v1.0.9
  : >"$F/backup_fail"
  run app_update_config
  [ "$status" -eq "$VA_UPDATE_KEPT" ]
  [ "$output" = "rc update: Hermes Agent's backup (hermes backup) failed, so it stays on nousresearch/hermes-agent:v1.0.8; the next update tries nousresearch/hermes-agent:v1.0.9 again. What it said is in $(p /var/log/vps-apps-install.log)" ]
  grep -qF "hermes: hermes backup failed (exit 1): Error: [Errno 28] No space left on device: '/opt/data/hermes-backup-x.zip'" "$(p /var/log/vps-apps-install.log)"
  [ "$(cat "$F/order")" = backup ]
  cmp "$DATA/.env" "$F/before"
  [ ! -e "$DATA/update-previous" ]
  rm -f "$F/backup_fail" "$F/order"
  hub_tags v1.0.8
  run app_update_env "$DATA/.env" "$F/out"
  [ "$status" -eq 0 ]
  [ ! -e "$F/order" ]
  [ ! -e "$DATA/update-previous" ]
  cmp <(grep HERMES "$DATA/.env") <(grep HERMES "$F/out")
}

@test "rc update resolves each of Hermes's images once, by a HEAD on the registry when it answers one" {
  prepared
  hub_tags v1.0.8
  : >"$STUB_TMP/docker.log"
  app_update_env "$DATA/.env" "$F/out" >/dev/null
  [ "$(grep -c 'imagetools inspect nousresearch/hermes-agent:v1.0.8 ' "$STUB_TMP/docker.log")" -eq 1 ]
  [ "$(grep -c 'imagetools inspect python:3.14-alpine ' "$STUB_TMP/docker.log")" -eq 1 ]
  grep -qxF "HERMES_IMAGE=nousresearch/hermes-agent@sha256:$(printf '%s' nousresearch/hermes-agent:v1.0.8 | sha256sum | cut -d' ' -f1)" "$F/out"
  # A registry that answers HEAD: two requests an image (its challenge, then the digest), no GET of
  # a manifest, no buildx.
  : >"$STUB_TMP/registry"
  : >"$STUB_TMP/registry.log"
  : >"$STUB_TMP/docker.log"
  app_update_env "$DATA/.env" "$F/out" >/dev/null
  refute_grep -q imagetools "$STUB_TMP/docker.log"
  [ "$(grep -c '/manifests/' "$STUB_TMP/registry.log")" -eq 4 ]
  [ "$(grep -c -- '-I .*/manifests/' "$STUB_TMP/registry.log")" -eq 4 ]
  grep -qxF "HERMES_IMAGE=nousresearch/hermes-agent@sha256:$(printf '%s' registry-1.docker.io/nousresearch/hermes-agent:v1.0.8 | sha256sum | cut -d' ' -f1)" "$F/out"
}

@test "app_update_code makes the agent and the page again for this server's code when rc update can change no image" {
  prepared
  app_update_check() { echo check >>"$F/order"; }
  : >"$STUB_TMP/docker.log"
  # Nothing moved: nothing is made again.
  app_update_code "$DATA/.env"
  refute_grep -q ' up -d' "$STUB_TMP/docker.log"
  [ ! -e "$F/order" ]
  # The code moved (a server moved to newer code): the codes are written, the stack comes up on the
  # images it has, nothing is pulled, and the page's login is proven.
  sed -i 's/^HERMES_CODE=.*/HERMES_CODE=old/; s/^PAGE_CODE=.*/PAGE_CODE=old/' "$DATA/.env"
  cp "$DATA/.env" "$F/before"
  app_update_code "$DATA/.env"
  grep -qxF "HERMES_CODE=$(hermes_check_code)" "$DATA/.env"
  grep -qxF "PAGE_CODE=$(hermes_page_code)" "$DATA/.env"
  diff <(grep '_IMAGE' "$F/before") <(grep '_IMAGE' "$DATA/.env")
  grep -qE -- "--env-file $DATA/.env up -d$" "$STUB_TMP/docker.log"
  refute_grep -q ' pull' "$STUB_TMP/docker.log"
  [ "$(cat "$F/order")" = check ]
  grep -qF "hermes: rc update changes no image; the agent and the page are made again on the images they have, for this server's code" "$(p /var/log/vps-apps-install.log)"
  # The .env names this code already, but a container still runs other code: made again too.
  rm "$F/order"
  : >"$STUB_TMP/docker.log"
  printf 'old code\n' >"$F/agent_code"
  app_update_code "$DATA/.env"
  grep -qE -- "--env-file $DATA/.env up -d$" "$STUB_TMP/docker.log"
  [ "$(cat "$F/order")" = check ]
  # A check that fails fails the hook.
  app_update_check() { return 1; }
  run app_update_code "$DATA/.env"
  [ "$status" -ne 0 ]
  # The .env names another image than the one the agent runs (an rc update that stopped before its
  # check, or a hand edit): starting it would run a release whose check never ran here, so nothing
  # is made again, and the hook says why.
  app_update_check() { echo check >>"$F/order"; }
  rm -f "$F/order"
  : >"$STUB_TMP/docker.log"
  printf 'nousresearch/hermes-agent@sha256:%s\n' "$(printf 'a%.0s' $(seq 64))" >"$F/agent_image"
  run app_update_code "$DATA/.env"
  [ "$status" -eq 1 ]
  [[ "$output" == *"rc update: Hermes Agent runs another image than $DATA/.env names, one whose check has not run on this server, so it is not started from here; the next rc update that can pull checks it first"* ]]
  refute_grep -q ' up -d' "$STUB_TMP/docker.log"
  [ ! -e "$F/order" ]
  grep -qF "hermes: the agent was not made again for this server's code: it runs nousresearch/hermes-agent@sha256:aaaa" "$(p /var/log/vps-apps-install.log)"
  # A stopped agent (its start guard refused, Docker gave up) that ran another image: the same, its
  # image is read from the stopped container, and nothing is made again (the code moved again).
  : >"$F/agent_down"
  : >"$STUB_TMP/docker.log"
  sed -i 's/^HERMES_CODE=.*/HERMES_CODE=old/' "$DATA/.env"
  run app_update_code "$DATA/.env"
  [ "$status" -eq 1 ]
  refute_grep -q ' up -d' "$STUB_TMP/docker.log"
  # A stopped agent that ran the image the .env names comes up as before.
  rm "$F/agent_image"
  sed -i 's/^HERMES_CODE=.*/HERMES_CODE=old/' "$DATA/.env"
  run app_update_code "$DATA/.env"
  [ "$status" -eq 0 ]
  grep -qE -- "--env-file $DATA/.env up -d$" "$STUB_TMP/docker.log"
  # No container of the agent at all: nothing to compare, the stack comes up as before.
  printf 'nousresearch/hermes-agent@sha256:%s\n' "$(printf 'a%.0s' $(seq 64))" >"$F/agent_image"
  : >"$F/agent_gone"
  : >"$STUB_TMP/docker.log"
  sed -i 's/^HERMES_CODE=.*/HERMES_CODE=old/' "$DATA/.env"
  run app_update_code "$DATA/.env"
  [ "$status" -eq 0 ]
  grep -qE -- "--env-file $DATA/.env up -d$" "$STUB_TMP/docker.log"
}

@test "rc update never moves Hermes to v2 on its own; a tag set by hand resolves as it is" {
  prepared
  hub_tags v1.0.8 v2.0.0 v2.1.0
  : >"$STUB_TMP/docker.log"
  run app_update_env "$DATA/.env" "$F/out"
  [ "$status" -eq 0 ]
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.8' "$F/out"
  refute_grep -qE 'hermes-agent:v2' "$STUB_TMP/docker.log"
  for tag in v2.0.0 latest; do
    sed -i "s#^HERMES_IMAGE_REF=.*#HERMES_IMAGE_REF=nousresearch/hermes-agent:$tag#" "$DATA/.env"
    : >"$STUB_TMP/docker.log"
    run app_update_env "$DATA/.env" "$F/out"
    [ "$status" -eq 0 ]
    grep -qxF "HERMES_IMAGE_REF=nousresearch/hermes-agent:$tag" "$F/out"
    want="$(printf '%s' "nousresearch/hermes-agent:$tag" | sha256sum | cut -d' ' -f1)"
    grep -qxF "HERMES_IMAGE=nousresearch/hermes-agent@sha256:$want" "$F/out"
    refute_grep -qE 'hermes-agent:v2\.0\.1|hermes-agent:v2\.1\.0|hermes-agent:v3' "$STUB_TMP/docker.log"
  done
}

@test "app_update_config checks the new release against the agent's own data before anything restarts" {
  prepared
  updated v1.0.8 v1.0.9
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.9' "$DATA/.env"
  rm -f "$F/order"
  : >"$STUB_TMP/docker.log"
  run app_update_config
  [ "$status" -eq 0 ]
  # The backup from the image it replaces, then in throwaway containers of the image the .env names
  # now, the new one, with the agent's volume: the precheck (which writes the lock-down first, as
  # the start does) and describe. No harden of
  # its own after them: the precheck's is the start's (review round 8).
  [ "$(tr '\n' ' ' <"$F/order")" = "backup names precheck " ]
  refute_grep -q 'hermesctl.py harden$' "$STUB_TMP/docker.log"
  for cmd in precheck describe; do
    grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env run --rm --no-deps -T --user 10000:10000 -e HOME=/opt/data --entrypoint /opt/hermes/.venv/bin/python hermes-run -I /opt/vps-apps/hermesctl.py $cmd" "$STUB_TMP/docker.log"
  done
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.9' "$DATA/.env"
  [ ! -e "$DATA/update-previous" ]
  [ ! -e "$DATA/rejected-release" ]
}

@test "a new release that fails its check gets the image it replaced back, is remembered only when the check refused it, and lets rc update go on" {
  for fail in check_fail check_unchecked check_broken check_later describe_fail harden_fail; do
    rm -rf "$DATA" "${F:?}"/*
    prepared
    cp "$DATA/.env" "$F/before"
    updated v1.0.8 v1.0.9
    new="$(grep '^HERMES_IMAGE=' "$DATA/.env")"
    inode="$(stat -c %i "$DATA/.env")"
    rm -f "$F/order"
    : >"$F/$fail"
    # A release whose check could not run before (70): a check that could not run this time (75)
    # says nothing new of it, so its record stays.
    [ "$fail" != check_later ] || hermes_mark_unchecked "${new#HERMES_IMAGE=}" nousresearch/hermes-agent:v1.0.9
    run app_update_config
    [ "$status" -eq "$VA_UPDATE_KEPT" ]
    # The .env back as it was, written whole (a new file renamed into place), 0600.
    cmp "$DATA/.env" "$F/before"
    [ "$(stat -c %a "$DATA/.env")" = 600 ]
    [ "$(stat -c %i "$DATA/.env")" != "$inode" ]
    refute_grep -qx restart "$F/order"
    [ ! -e "$DATA/update-previous" ]
    if [ "$fail" = check_fail ] || [ "$fail" = harden_fail ]; then
      # The check refused this server's settings (78), a config.yaml Hermes's writer refused
      # included: the release is remembered, so the next rc update does not try it again.
      [ "${lines[-1]}" = "rc update: Hermes Agent's new release nousresearch/hermes-agent:v1.0.9 does not pass its check with this server's settings, so it stays on nousresearch/hermes-agent:v1.0.8; rc update tries it again only once a newer release is out. What the check said is in $(p /var/log/vps-apps-install.log)" ]
      [ "$(cat "$DATA/rejected-release")" = "$new
HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.9
HERMES_CHECK_CODE=$(cat "$APP_DIR/hermesctl.py" "$APP_DIR/rules.py" | sha256sum | cut -d' ' -f1)" ]
      [ "$(stat -c %a "$DATA/rejected-release")" = 600 ]
    else
      # Anything else may be the server's, not the release's: tried again at the next update.
      [ "${lines[-1]}" = "rc update: Hermes Agent's new release nousresearch/hermes-agent:v1.0.9 could not be checked against this server's settings, so it stays on nousresearch/hermes-agent:v1.0.8; the next update tries it again. What went wrong is in $(p /var/log/vps-apps-install.log)" ]
      [ ! -e "$DATA/rejected-release" ]
    fi
    # Only a check that could not run against Hermes's code (70) is recorded as unchecked.
    if [ "$fail" = check_unchecked ] || [ "$fail" = check_later ]; then
      [ -e "$DATA/unchecked-release" ]
    else
      [ ! -e "$DATA/unchecked-release" ]
    fi
  done
  # A lock-down that cannot be written fails the precheck (after the backup), which writes it first
  # as the start does, with its reason (78, as the start would refuse it), and nothing runs after it.
  [ "$(tr '\n' ' ' <"$F/order")" = "backup names precheck " ]
  grep -qF 'did not pass: vps-apps: refusing to start Hermes Agent: the lock-down settings could not be written into config.yaml (SystemExit)' "$(p /var/log/vps-apps-install.log)"
  rm -rf "$DATA" "${F:?}"/*
  prepared
  updated v1.0.8 v1.0.9
  rm -f "$F/order"
  : >"$F/check_fail"
  run app_update_config
  [ "$(tr '\n' ' ' <"$F/order")" = "backup names precheck " ]
  grep -qF 'hermes: the new release nousresearch/hermes-agent:v1.0.9 did not pass: vps-apps: refusing to start Hermes Agent: strangers get an answer' "$(p /var/log/vps-apps-install.log)"
}

@test "a lock-down key changed over SSH does not reject a new release: the pre-flight leaves out what the start's harden writes back" {
  # Review, 22 Dec: security.redact_secrets: false set over SSH made the pre-flight (check, 78)
  # reject the release for good, though its start would have written the key back two steps later.
  prepared
  updated v1.0.8 v1.0.9
  rm -f "$F/order"
  : >"$F/lockdown_drift"
  run app_update_config
  [ "$status" -eq 0 ]
  [ "$(tr '\n' ' ' <"$F/order")" = "backup names precheck " ]
  # The precheck's harden wrote the key back before the start.
  [ ! -e "$F/lockdown_drift" ]
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.9' "$DATA/.env"
  [ ! -e "$(hermes_rejected_record)" ]
  [ ! -e "$DATA/update-previous" ]
}

@test "rc update does not try a release this server refused again, only a newer one" {
  prepared
  updated v1.0.8 v1.0.9
  : >"$F/check_fail"
  run app_update_config
  [ "$status" -eq "$VA_UPDATE_KEPT" ]
  rm -f "$F/check_fail" "$F/order"
  cp "$DATA/.env" "$F/before"
  hub_tags v1.0.8 v1.0.9
  run app_update_env "$DATA/.env" "$F/out"
  [ "$status" -eq 0 ]
  [ "$output" = "rc update: Hermes Agent's release nousresearch/hermes-agent:v1.0.9 did not pass its check on this server before, so it stays on nousresearch/hermes-agent:v1.0.8 until a newer release is out" ]
  cmp <(grep HERMES "$DATA/.env") <(grep HERMES "$F/out")
  [ ! -e "$F/order" ]
  [ ! -e "$DATA/update-previous" ]
  # The agent runs another image than the .env names (set by hand): the out file names the one it
  # runs, and that is said once rc update applied it, after its pull, never before (the pull may fail).
  running="nousresearch/hermes-agent@sha256:$(printf 'a%.0s' $(seq 64))"
  printf '%s\n' "$running" >"$F/agent_image"
  echo nousresearch/hermes-agent:v1.0.7 >"$F/agent_ref"
  named="$DATA/.env named nousresearch/hermes-agent:v1.0.8, an image the agent does not run; it now names nousresearch/hermes-agent:v1.0.7, the one it runs"
  run app_update_env "$DATA/.env" "$F/out"
  [ "$status" -eq 0 ]
  grep -qxF "HERMES_IMAGE=$running" "$F/out"
  [[ "$output" != *"an image the agent does not run"* ]]
  refute_grep -qF "an image the agent does not run" "$(p /var/log/vps-apps-install.log)"
  cp "$F/out" "$DATA/.env"
  run app_update_config
  [ "$status" -eq 0 ]
  [[ "$output" == *"rc update: $named"* ]]
  grep -qF "hermes: $named" "$(p /var/log/vps-apps-install.log)"
  run app_update_config
  [[ "$output" != *"an image the agent does not run"* ]]
  # A pull that failed: the next app_update_env drops what the one before had to say.
  run app_update_env "$F/before" "$F/out"
  rm -f "$F/agent_image" "$F/agent_ref"
  cp "$F/before" "$DATA/.env"
  run app_update_env "$DATA/.env" "$F/out"
  run app_update_config
  [[ "$output" != *"an image the agent does not run"* ]]
  # A newer release is tried, and once one passes, the refused one is forgotten.
  updated v1.0.8 v1.0.9 v1.0.10
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.10' "$DATA/.env"
  app_update_config
  [ ! -e "$DATA/rejected-release" ]
}

@test "a release refused by an older check is tried again once the check's code changed (a newer vps-apps)" {
  prepared
  updated v1.0.8 v1.0.9
  : >"$F/check_fail"
  run app_update_config
  [ "$status" -eq "$VA_UPDATE_KEPT" ]
  rm -f "$F/check_fail"
  # The record names the check that refused it; another check's record is dropped, and the release
  # is tried (backed up once pulled, then checked again).
  hermes_env_set "$DATA/rejected-release" HERMES_CHECK_CODE 0000000000000000000000000000000000000000000000000000000000000000
  rm -f "$F/order"
  hub_tags v1.0.8 v1.0.9
  run app_update_env "$DATA/.env" "$F/out"
  [ "$status" -eq 0 ]
  [[ "$output" == "rc update: Hermes Agent moved to nousresearch/hermes-agent:v1.0.9"* ]]
  [ ! -e "$DATA/rejected-release" ]
  [ "$(hermes_env_get "$DATA/update-previous" HERMES_BACKUP_PENDING)" = yes ]
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.9' "$F/out"
  # A record of no check at all (an older release of this code) is another check's too.
  printf 'HERMES_IMAGE=%s\nHERMES_IMAGE_REF=x\n' "$(hermes_env_get "$F/out" HERMES_IMAGE)" >"$DATA/rejected-release"
  run app_update_env "$DATA/.env" "$F/out2"
  [ "$status" -eq 0 ]
  [ ! -e "$DATA/rejected-release" ]
}

@test "without a new image app_update_config runs nothing, and a record of an update that stopped earlier is dropped" {
  prepared
  : >"$STUB_TMP/docker.log"
  app_update_config
  [ ! -s "$STUB_TMP/docker.log" ]
  printf 'HERMES_IMAGE=a\nHERMES_IMAGE_REF=b\nHERMES_IMAGE_NEW=nousresearch/hermes-agent@sha256:%064d\n' 0 >"$DATA/update-previous"
  cp "$DATA/.env" "$F/before"
  app_update_config
  [ ! -s "$STUB_TMP/docker.log" ]
  [ ! -e "$DATA/update-previous" ]
  cmp "$DATA/.env" "$F/before"
}

@test "rc update keeps the agent's settings and secrets: its volume is never removed or recreated" {
  refute_grep -qE 'down -v|down --volumes|volume rm|volume prune|rm -v' "$APP_DIR/app.sh" "$APP_DIR/apply.sh" \
    "$ROOT_DIR/bin/rc.d/update.sh" "$ROOT_DIR/bin/rc.d/restart.sh" "$ROOT_DIR/bin/rc.d/hermes.sh"
  grep -qE '^volumes:$' "$APP_DIR/compose.yml"
  grep -qE '^  data: \{\}$' "$APP_DIR/compose.yml"
  # The project name is fixed, so the volume's name (vps-apps-hermes_data) is the same after rc update.
  grep -qxF 'name: vps-apps-hermes' "$APP_DIR/compose.yml"
}

@test "app_update_host writes the host side again, and app_update_check stops the page when its login cannot be proven" {
  prepared
  rm -f "$(p /etc/systemd/system/vps-apps-hermes-apply.service)"
  app_update_host
  [ -f "$(p /etc/systemd/system/vps-apps-hermes-apply.service)" ]
  ready_curl
  start_auth "$(p /run/vps-apps-auth/auth.sock)"
  export VA_PAGE_CHECK_TRIES=2 VA_PAGE_CHECK_INTERVAL=0
  : >"$DATA/exposed"
  : >"$STUB_TMP/docker.log"
  app_update_check
  refute_grep -q ' stop page' "$STUB_TMP/docker.log"
  READY_HEAD=$'HTTP/2 200 \r\n\r\n' run app_update_check
  [ "$status" -ne 0 ]
  grep -qxF "compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.expose.yml --env-file $DATA/.env stop page" "$STUB_TMP/docker.log"
}

@test "rc status names the model and each chat platform set up, with its number of allowed users" {
  prepared
  # The agent down: what the page last read.
  : >"$F/agent_down"
  hermes_write_status "done" "Saved." '{"provider":{"name":"openrouter","model":"anthropic/claude-sonnet-4"},"platforms":{"telegram":{"token_set":true,"allowed_users":["1","2"]},"discord":{"token_set":false,"allowed_users":[]}}}'
  run app_status
  [ "${lines[0]}" = "Hermes Agent: model anthropic/claude-sonnet-4 (openrouter)" ]
  [ "${lines[1]}" = "  telegram: 2 allowed user(s)" ]
  [ "${lines[2]}" = "  Webapp: public, as configured (the agent's settings cannot be read right now)" ]
  [ "${#lines[@]}" -eq 3 ]
}

@test "rc status takes the Webapp's mode from the .env, as configured, when the agent's settings cannot be read" {
  prepared
  # The page last read public; the .env, which rc and the page write, now says private; the agent is down.
  : >"$F/agent_down"
  hermes_write_status "done" "Saved." '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}'
  hermes_env_set "$DATA/.env" HERMES_WEBAPP private
  run app_status
  [[ "$output" == *"  Webapp: private, through an SSH tunnel to $VA_HERMES_WEB_ADDRESS:9120, as configured (the agent's settings cannot be read right now)"* ]]
  [[ "$output" != *"Webapp: on at"* ]] && [[ "$output" != *"Webapp: public"* ]]
  hermes_env_set "$DATA/.env" HERMES_WEBAPP off
  run app_status
  [[ "$output" == *"  Webapp: off, as configured (the agent's settings cannot be read right now)"* ]]
  # A guard that did not pass is the same: the settings of the running agent are not read.
  rm -f "$F/agent_down"
  printf 'refused\nstrangers get an answer\n' >"$F/guard"
  run app_status
  [[ "$output" == *"  Webapp: off, as configured (the agent's settings cannot be read right now)"* ]]
  # A mode the .env does not name falls back to what the page last read, never a made-up one.
  hermes_env_set "$DATA/.env" HERMES_WEBAPP bogus
  run app_status
  [[ "$output" != *"as configured"* ]]
  # While the watch cannot check the running agent, a public Webapp is still said to be off the internet.
  hermes_env_set "$DATA/.env" HERMES_WEBAPP public
  : >"$(hermes_watch_unchecked_marker)"
  run app_status
  [[ "$output" == *"  Webapp: off the internet, because the settings of the running agent could not be checked; the agent keeps running"* ]]
  # An agent that is not running is never said to keep running (review round 13).
  : >"$F/agent_down"
  run app_status
  [[ "$output" == *"  Webapp: off the internet, because the settings of the agent could not be checked; the agent is not running"* ]]
  [[ "$output" != *"keeps running"* ]]
  rm -f "$F/agent_down"
  # The running agent's own settings, once readable, win over the .env.
  rm -f "$F/guard" "$(hermes_watch_unchecked_marker)"
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  run app_status
  [[ "$output" == *"Webapp: on at https://"* ]] && [[ "$output" != *"as configured"* ]]
}

@test "rc status asks the running agent whether each chat platform is connected, and says why it does not start" {
  prepared
  connections '{"state":"failed","reason":"token","at":"2099-01-01T00:00:00"}' >"$F/describe.json"
  run app_status
  [ "${lines[0]}" = "Hermes Agent: model m (openrouter)" ]
  [ "${lines[1]}" = "  telegram: 1 allowed user(s), could not connect: the token was refused" ]
  for c in connected:', connected' 'connecting:, connecting' 'retrying:, not connected yet, retrying' \
    'failed/missing:, could not connect: a token it needs is not saved' 'failed/other:, could not connect (rc logs hermes says why)'; do
    st="${c%%:*}"
    connections "{\"state\":\"${st%%/*}\",\"reason\":\"$([[ "$st" == */* ]] && echo "${st#*/}")\",\"at\":\"\"}" >"$F/describe.json"
    run app_status
    [ "${lines[1]}" = "  telegram: 1 allowed user(s)${c#*:}" ]
  done
  printf 'refused\n' >"$F/guard"
  printf 'strangers get an answer\nGATEWAY_ALLOW_ALL_USERS is true\n' >"$F/guard_reasons"
  run app_status
  [ "${lines[-3]}" = "Hermes Agent does not start with its settings; change them (rc hermes setup, or the server page), then run rc restart:" ]
  [ "${lines[-2]}" = "  - strangers get an answer" ]
  [ "${lines[-1]}" = "  - GATEWAY_ALLOW_ALL_USERS is true" ]
}

@test "rc status says when the agent or the page runs other code than this server's" {
  prepared
  : >"$STUB_TMP/docker.log"
  run app_status
  refute_grep -q 'Code:' <<<"$output"
  grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env exec -T hermes cat /opt/vps-apps/hermesctl.py /opt/vps-apps/rules.py" "$STUB_TMP/docker.log"
  grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env exec -T page cat /app/hermes/page.py /app/hermes/rules.py /app/_page-common/pagelib.py" "$STUB_TMP/docker.log"
  printf 'old code\n' >"$F/agent_code"
  run app_status
  [ "${lines[-1]}" = "  Code: the agent runs other code than this server's (/opt/vps-apps/current); run rc update" ]
  printf 'old page\n' >"$F/page_code"
  run app_status
  [ "${lines[-1]}" = "  Code: the agent and the server page run other code than this server's (/opt/vps-apps/current); run rc update" ]
  rm "$F/agent_code"
  run app_status
  [ "${lines[-1]}" = "  Code: the server page runs other code than this server's (/opt/vps-apps/current); run rc update" ]
  # Code that cannot be read (a container that does not run, or nothing read) is not reported.
  : >"$F/page_code"
  : >"$F/agent_down"
  run app_status
  refute_grep -q 'Code:' <<<"$output"
}

@test "hermes_setup runs Hermes's setup as hermes, then the lock-down and the check, restarts the agent and reads its settings" {
  prepared
  : >"$STUB_TMP/docker.log"
  hermes_setup
  [ "$(tr '\n' ' ' <"$F/order")" = "setup harden names check restart " ]
  # The names the agent reports now are pinned (a platform the setup turned on); no value of its.
  grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env exec -T --user 10000:10000 -e HOME=/opt/data hermes /opt/hermes/.venv/bin/python -I /opt/vps-apps/hermesctl.py names" "$STUB_TMP/docker.log"
  grep -qxF ZULIP_ALLOWED_USERS= "$DATA/managed/.env"
  grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env run --rm --no-deps --user 10000:10000 -e HOME=/opt/data --entrypoint /opt/hermes/.venv/bin/hermes hermes-run setup" "$STUB_TMP/docker.log"
  [ "$(status_field message)" = "Changed over SSH (rc hermes setup)." ]
  # Settings the agent would not start with: the agent keeps running with the ones it has, and the
  # customer reads what to change (hermesctl.py check's lines, before this one).
  rm -f "$F/order"
  : >"$F/check_fail"
  run hermes_setup
  [ "$status" -ne 0 ]
  [ "${lines[-1]}" = "rc hermes setup: Hermes Agent would not start with these settings, so it was not restarted and keeps running with the ones it had. The lines above say which setting to change and to what; run rc hermes setup again and change it there. Until then it would not start after a reboot either." ]
  [ "$(tr '\n' ' ' <"$F/order")" = "setup harden names check " ]
  [ "$(status_field state)" = failed ]
}

@test "rc hermes setup is Hermes Agent's alone, takes setup only, and needs a terminal" {
  mkdir -p "$(p /etc/vps-apps)" "$(p /opt/vps-apps)" "$(p /var/lib/vps-apps)"
  ln -s "$ROOT_DIR" "$(p /opt/vps-apps/current)"
  printf 'APP=valkey\nMODE=\nVA_HOST=x.example.com\nVA_IP=203.0.113.9\n' >"$(p /etc/vps-apps/app.env)"
  run "$ROOT_DIR/bin/rc" hermes setup
  [ "$status" -eq 2 ]
  [[ "$output" == *"this is Hermes Agent's command, and this server runs valkey"* ]]
  printf 'APP=hermes\nMODE=\nVA_HOST=x.example.com\nVA_IP=203.0.113.9\n' >"$(p /etc/vps-apps/app.env)"
  run "$ROOT_DIR/bin/rc" hermes
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage: rc hermes setup"* ]]
  run "$ROOT_DIR/bin/rc" hermes setup --yes
  [ "$status" -eq 2 ]
  for bad in "webapp" "webapp on" "webapp public now" "update now" "api-server on" "page now" "watch now" "webapp cancel now"; do
    # shellcheck disable=SC2086 # one argument a word
    run "$ROOT_DIR/bin/rc" hermes $bad
    [ "$status" -eq 2 ]
    [[ "$output" == *"usage: rc hermes setup"* ]]
  done
  run "$ROOT_DIR/bin/rc" hermes
  for line in "rc hermes allow" "rc hermes webapp public" "rc hermes webapp private" "rc hermes webapp off" "rc hermes webapp nous" \
    "rc hermes webapp password" "rc hermes webapp sign-out" "rc hermes webapp status" "rc hermes update" \
    "rc hermes page" "rc hermes watch" "rc hermes webapp cancel"; do
    [[ "$output" == *"$line "* ]]
  done
  refute_grep -qi 'api.server' "$ROOT_DIR/bin/rc.d/hermes.sh"
  # The watch's timer runs from boot: before the app serves, it does nothing, and says so in one line.
  run "$ROOT_DIR/bin/rc" hermes watch
  [ "$status" -eq 0 ]
  [ "$output" = "rc hermes watch: the app does not serve yet, so nothing was checked" ]
  printf 'app\n' >"$(p /var/lib/vps-apps/site-mode)"
  run "$ROOT_DIR/bin/rc" hermes setup </dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"asks questions; run it in a terminal"* ]]
  run "$ROOT_DIR/bin/rc"
  [[ "$output" == *"rc hermes setup"* ]]
}

@test "rc hermes webapp status: in public mode, the Webapp's address under /app/ and the callback its sign-in returns to" {
  prepared
  # shellcheck source=../bin/rc.d/hermes.sh
  . "$ROOT_DIR/bin/rc.d/hermes.sh"
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  run rc_hermes_webapp status
  [ "$status" -eq 0 ]
  [ "$output" = "mode: public
on: yes
sign-in: nous
address: https://hermes-ab12cd.example.com/app/
sign-in callback: https://hermes-ab12cd.example.com/app/auth/callback" ]
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"private","enabled":true,"signin":["password"]}}' >"$F/describe.json"
  run rc_hermes_webapp status
  [ "$status" -eq 0 ]
  [ "$output" = "mode: private
on: yes
sign-in: password" ]
}

# --- The Webapp: its network, the proxy, the site's root, the mode, the sign-in ---------------------

@test "the Webapp's network is made once, internal, on its fixed range, on the bridge the firewall seals; one that differs is never changed" {
  prepared
  grep -qxF "network create --internal --subnet 172.30.255.0/29 --gateway 172.30.255.1 -o com.docker.network.bridge.name=vps-hermes1 --label vps-apps=hermes vps-apps-hermes-web" "$STUB_TMP/docker.log"
  grep -qxF vps-hermes1 "$(p /etc/vps-apps/sealed-bridges)"
  refute_grep -qxF vps-hermes1 "$(p /etc/vps-apps/fenced-bridges)"
  # Its members (the agent, and the proxy in public mode) reach each other only: no port of the host,
  # nothing out, nothing in from another interface (tests/firewall.bats tests the rules whole).
  : >"$F/ports"
  rules="$(. "$ROOT_DIR/base/50-firewall.sh" && render_docker_user eth0 "$F/ports")"
  grep -qxF -- '-A DOCKER-USER -i vps-hermes1 ! -o vps-hermes1 -j DROP' <<<"$rules"
  grep -qxF -- '-A DOCKER-USER -o vps-hermes1 ! -i vps-hermes1 -j DROP' <<<"$rules"
  # At rc update: kept as it is.
  : >"$STUB_TMP/docker.log"
  app_update_host
  refute_grep -q 'network create' "$STUB_TMP/docker.log"
  [ "$(grep -cx vps-hermes1 "$(p /etc/vps-apps/sealed-bridges)")" = 1 ]
  # One of that name that is not exactly this: refused, said how to fix it, never changed or removed.
  echo "false 172.30.255.0/29 172.30.255.1 vps-hermes1" >"$F/web_network"
  : >"$STUB_TMP/docker.log"
  run app_update_host
  [ "$status" -ne 0 ]
  grep -qF 'hermes: the network vps-apps-hermes-web exists as "false 172.30.255.0/29 172.30.255.1 vps-hermes1", not "true 172.30.255.0/29 172.30.255.1 vps-hermes1"' "$(p /var/log/vps-apps-install.log)"
  refute_grep -qE 'network (create|rm|disconnect|connect)' "$STUB_TMP/docker.log"
  # Its range taken by another network: refused.
  rm -f "$F/web_network"
  : >"$F/web_create_fail"
  run app_update_host
  [ "$status" -ne 0 ]
  grep -qF 'cannot make the Webapp'"'"'s network vps-apps-hermes-web (172.30.255.0/29)' "$(p /var/log/vps-apps-install.log)"
}

@test "public mode puts the proxy on the Webapp's network at 172.30.255.3, the one address the Webapp trusts; the other modes take it off" {
  prepared
  : >"$STUB_TMP/docker.log"
  hermes_proxy_join public
  grep -qxF "network connect --ip 172.30.255.3 vps-apps-hermes-web 5678ef01" "$STUB_TMP/docker.log"
  # Already there: nothing changes.
  : >"$STUB_TMP/docker.log"
  hermes_proxy_join public
  refute_grep -qE 'network (connect|disconnect)' "$STUB_TMP/docker.log"
  # On it at another address: moved to the trusted one.
  echo 172.30.255.4 >"$F/proxy_ip"
  : >"$STUB_TMP/docker.log"
  hermes_proxy_join public
  [ "$(grep -E '^network (connect|disconnect)' "$STUB_TMP/docker.log" | tr '\n' '|')" = \
    "network disconnect -f vps-apps-hermes-web 5678ef01|network connect --ip 172.30.255.3 vps-apps-hermes-web 5678ef01|" ]
  for mode in private off; do
    echo 172.30.255.3 >"$F/proxy_ip"
    : >"$STUB_TMP/docker.log"
    hermes_proxy_join "$mode"
    grep -qxF "network disconnect -f vps-apps-hermes-web 5678ef01" "$STUB_TMP/docker.log"
    [ ! -e "$F/proxy_ip" ]
  done
  : >"$STUB_TMP/docker.log"
  hermes_proxy_join off
  refute_grep -q 'network disconnect' "$STUB_TMP/docker.log"
  # No proxy running: nothing to take off; public cannot be served. A connect that fails fails.
  : >"$F/proxy_down"
  hermes_proxy_join private
  run hermes_proxy_join public
  [ "$status" -ne 0 ]
  rm -f "$F/proxy_down"
  : >"$F/connect_fail"
  run hermes_proxy_join public
  [ "$status" -ne 0 ]
}

@test "the site's root goes to the Webapp only when it is public, its start guard passed and a sign-in turned it on, by the route's container alone" {
  prepared
  : >"$DATA/exposed"
  env="$DATA/.env"
  marker="$DATA/status/root-login-closed"
  # Public, no sign-in yet (the Webapp stays off): the page keeps the root, no route, and the page's
  # root login stays open.
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":false,"signin":[]}}' >"$F/describe.json"
  : >"$STUB_TMP/docker.log"
  hermes_sync_route
  [ ! -e "$F/route_up" ]
  [ ! -e "$marker" ]
  refute_grep -q ' up -d' "$STUB_TMP/docker.log"
  # A sign-in set up: the page's root login closed first, for good, then the route started. The page
  # itself is never made again (its sessions live in it).
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  hermes_sync_route
  [ -e "$F/route_up" ]
  [ -f "$marker" ]
  [ "$(grep -cxF "compose -f $APP_DIR/compose.yml -f $APP_DIR/compose.expose.yml --env-file $env up -d route" "$STUB_TMP/docker.log")" = 1 ]
  grep -qF "hermes: the site's root goes to the Webapp" "$(p /var/log/vps-apps-install.log)"
  # Running already: up -d route again (made again only when its labels changed), still no page.
  hermes_sync_route
  [ "$(grep -c ' up -d route$' "$STUB_TMP/docker.log")" = 2 ]
  # The start guard refused the settings: the route removed, the page has the root.
  printf 'refused\n' >"$F/guard"
  hermes_sync_route
  [ ! -e "$F/route_up" ]
  grep -qxF 'rm -f 9a8b7c6d' "$STUB_TMP/docker.log"
  rm -f "$F/guard" "$F/guarded"
  hermes_sync_route
  [ -e "$F/route_up" ]
  # The agent down: the page.
  : >"$F/agent_down"
  hermes_sync_route
  [ ! -e "$F/route_up" ]
  rm -f "$F/agent_down"
  # The proxy cannot join the Webapp's network: the page keeps the root, and it fails.
  rm -f "$F/proxy_ip"
  : >"$F/connect_fail"
  run hermes_sync_route
  [ "$status" -ne 0 ]
  [ ! -e "$F/route_up" ]
  rm -f "$F/connect_fail"
  # The route cannot start: the page keeps the root, and it fails.
  : >"$F/route_fail"
  run hermes_sync_route
  [ "$status" -ne 0 ]
  [ ! -e "$F/route_up" ]
  rm -f "$F/route_fail"
  # Private or off: the page, whatever the agent says. The root login stays closed: the Webapp was
  # served here once, and a page it served could still be cached or registered in a browser.
  for mode in private off; do
    hermes_env_set "$env" HERMES_WEBAPP "$mode"
    hermes_sync_route
    [ ! -e "$F/route_up" ]
    [ -f "$marker" ]
  done
  # Before exposure nothing starts.
  hermes_env_set "$env" HERMES_WEBAPP public
  rm -f "$DATA/exposed"
  : >"$STUB_TMP/docker.log"
  hermes_sync_route
  [ ! -e "$F/route_up" ]
  refute_grep -q ' up -d' "$STUB_TMP/docker.log"
  # The page's labels never change with the route: compose up -d page never ran.
  refute_grep -q 'up -d page' "$STUB_TMP/docker.log"
}

@test "a change that puts the Webapp on the internet says done once the Webapp answers, or says truthfully that it is still starting" {
  prepared
  : >"$DATA/exposed"
  env="$DATA/.env"
  echo 172.30.255.3 >"$F/proxy_ip"
  hermes_env_set "$env" HERMES_WEBAPP off
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  # It answers at the third ask: the page says done after that, with nothing more to say.
  echo 2 >"$F/webapp_ready_after"
  rm -f "$F/order" "$F/webapp_asked"
  hermes_set_mode public
  [ "$HERMES_MESSAGE" = "The Webapp is public." ]
  [ "$(grep -c '^webapp-ready$' "$F/order")" = 3 ]
  # The route first, then the wait.
  [ "$(grep -m1 -n '^route$' "$F/order" | cut -d: -f1)" -lt "$(grep -m1 -n '^webapp-ready$' "$F/order" | cut -d: -f1)" ]
  # Not answering when the wait ends: done, and the page says it is still starting.
  echo 1000 >"$F/webapp_ready_after"
  rm -f "$F/webapp_asked"
  VA_HERMES_WEBAPP_WAIT=0 hermes_set_mode public
  [ "$HERMES_MESSAGE" = "The Webapp is public. The Webapp is still starting: it answers in a minute or two." ]
  grep -qF "hermes: the Webapp did not answer within 0 seconds of the agent's start" "$(p /var/log/vps-apps-install.log)"
  # From the page: a sign-in that turns it on says the same.
  queue_request '{"section":"oidc","issuer":"https://id.example.com","client_id":"abc"}'
  rm -f "$F/webapp_asked"
  VA_HERMES_WEBAPP_WAIT=0 hermes_handle_request || true
  [ "$(status_field state)" = done ]
  [[ "$(status_field message)" == *"The agent restarted with it. The Webapp is still starting: it answers in a minute or two." ]]
  # Off the internet: nothing waits for it.
  rm -f "$F/order"
  hermes_set_mode private
  [ "$HERMES_MESSAGE" = "The Webapp is private." ]
  refute_grep -q '^webapp-ready$' "$F/order"
}

@test "the wait for the Webapp stops as soon as the agent is not running, and never starts a container of its image" {
  prepared
  : >"$F/route_up"
  : >"$F/agent_down"
  echo 1000 >"$F/webapp_ready_after"
  rm -f "$F/order"
  : >"$STUB_TMP/docker.log"
  # Each poll's pause counted, never timed (review round 8: a timing bound is not deterministic);
  # with $F/down_after_polls, the agent goes down after that many pauses.
  sleep() {
    echo "$*" >>"$F/polls"
    if [ -e "$F/down_after_polls" ] && [ "$(wc -l <"$F/polls")" -ge "$(cat "$F/down_after_polls")" ]; then
      : >"$F/agent_down"
    fi
  }
  note="$(VA_HERMES_WEBAPP_WAIT=600 VA_HERMES_POLL=1 hermes_webapp_note)"
  # Not one pause: the agent was down at the first look.
  [ ! -e "$F/polls" ]
  [ "$note" = " The agent stopped after its restart: rc status says why." ]
  refute_grep -q '^webapp-ready$' "$F/order"
  refute_grep -qF 'run --rm' "$STUB_TMP/docker.log"
  grep -qF "hermes: the agent stopped while its Webapp was starting" "$(p /var/log/vps-apps-install.log)"
  # It stops when the agent goes down during the wait, too: at the look right after the pause it
  # went down in, long before the wait's end.
  rm -f "$F/agent_down" "$F/order"
  echo 2 >"$F/down_after_polls"
  note="$(VA_HERMES_WEBAPP_WAIT=600 VA_HERMES_POLL=1 hermes_webapp_note)"
  [ "$(cat "$F/polls")" = "1
1" ]
  [ "$note" = " The agent stopped after its restart: rc status says why." ]
  [ "$(grep -cx webapp-ready "$F/order")" = 2 ]
}

@test "the page's root login is never opened again: no request, mode or rc command removes its marker" {
  refute_grep -nE '\b(rm|unlink|remove|rename|mv)\b[^#]*(root-login|ROOT_LOGIN|root_login_marker)' "$APP_DIR/app.sh" "$APP_DIR/page.py" "$ROOT_DIR/bin/rc.d/hermes.sh"
  # Named once (its definition) and used once (hermes_close_root_login, which only writes it).
  [ "$(grep -c 'hermes_root_login_marker)' "$APP_DIR/app.sh")" = 1 ]
  # The page reads it from the status directory it mounts read-only, and cannot remove it.
  grep -qF 'ROOT_LOGIN_CLOSED = "root-login-closed"' "$APP_DIR/page.py"
}

@test "a mode change: a password sign-in taken away before public, the root and the proxy moved before the agent is made again" {
  prepared
  : >"$DATA/exposed"
  env="$DATA/.env"
  hermes_env_set "$env" HERMES_WEBAPP private
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"private","enabled":true,"signin":["password"]}}' >"$F/describe.json"
  : >"$STUB_TMP/docker.log"
  hermes_set_mode public
  [ "$HERMES_MESSAGE" = "The Webapp is public." ]
  [ "$(cat "$F/apply_stdin")" = '{"section":"signin_remove","provider":"password"}' ]
  grep -qxF HERMES_WEBAPP=public "$env"
  apply="$(grep -n 'hermesctl.py apply' "$STUB_TMP/docker.log" | cut -d: -f1)"
  connect="$(grep -n '^network connect' "$STUB_TMP/docker.log" | cut -d: -f1)"
  recreate="$(grep -n ' up -d hermes$' "$STUB_TMP/docker.log" | cut -d: -f1)"
  [ "$apply" -lt "$connect" ] && [ "$connect" -lt "$recreate" ]
  # A password sign-in that cannot be taken away: the mode stays, the agent is not touched.
  hermes_env_set "$env" HERMES_WEBAPP private
  : >"$F/apply_fail"
  : >"$STUB_TMP/docker.log"
  rc=0
  hermes_set_mode public || rc=$?
  [ "$rc" -ne 0 ]
  [ "$HERMES_MESSAGE" = "The password sign-in could not be taken away, so the Webapp stays as it was." ]
  grep -qxF HERMES_WEBAPP=private "$env"
  refute_grep -q ' up -d hermes$' "$STUB_TMP/docker.log"
  rm -f "$F/apply_fail"
  # Leaving public: the route removed and the proxy off the network before the agent is made again.
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  hermes_env_set "$env" HERMES_WEBAPP public
  echo 172.30.255.3 >"$F/proxy_ip"
  : >"$F/route_up"
  : >"$STUB_TMP/docker.log"
  hermes_set_mode private
  [ "$HERMES_MESSAGE" = "The Webapp is private." ]
  [ ! -e "$F/route_up" ]
  route="$(grep -n '^rm -f 9a8b7c6d$' "$STUB_TMP/docker.log" | head -n 1 | cut -d: -f1)"
  disconnect="$(grep -n '^network disconnect' "$STUB_TMP/docker.log" | head -n 1 | cut -d: -f1)"
  recreate="$(grep -n ' up -d hermes$' "$STUB_TMP/docker.log" | cut -d: -f1)"
  [ "$route" -lt "$recreate" ] && [ "$disconnect" -lt "$recreate" ]
  refute_grep -q 'up -d page' "$STUB_TMP/docker.log"
  refute_grep -q 'hermesctl.py apply' "$STUB_TMP/docker.log"
  # Settings the start guard refuses: said with the first reason.
  printf 'refused\n' >"$F/guard"
  printf 'the Webapp is public with a password sign-in only\nGATEWAY_ALLOW_ALL_USERS is true\n' >"$F/guard_reasons"
  rc=0
  hermes_set_mode off || rc=$?
  [ "$rc" -ne 0 ]
  [ "$HERMES_MESSAGE" = "The Webapp is off. Hermes Agent refuses to start with these settings: the Webapp is public with a password sign-in only. rc status lists every reason." ]
  grep -qxF HERMES_WEBAPP=off "$env"
}

@test "the page's webapp and sign-out requests run on the host, never through hermesctl.py apply, and the page gets the outcome" {
  prepared
  queue_request '{"section":"webapp","mode":"off"}'
  : >"$STUB_TMP/docker.log"
  hermes_handle_request
  grep -qxF HERMES_WEBAPP=off "$DATA/.env"
  [ "$(status_field state)" = done ]
  [ "$(status_field message)" = "The Webapp is off." ]
  refute_grep -q 'hermesctl.py apply' "$STUB_TMP/docker.log"
  [ -z "$(ls -A "$RUN/inbox")" ]
  queue_request '{"section":"signout"}'
  : >"$STUB_TMP/docker.log"
  hermes_handle_request
  grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env exec -T --user 10000:10000 -e HOME=/opt/data -e PYTHONUNBUFFERED=1 hermes /opt/hermes/bin/hermes webapp --sign-out" "$STUB_TMP/docker.log"
  [ "$(status_field state)" = done ]
  [ "$(status_field message)" = "Every browser is signed out of the Webapp." ]
  refute_grep -q 'hermesctl.py apply' "$STUB_TMP/docker.log"
}

# stub_nous: the agent's container, with Hermes's "auth add nous" printing F/nous_out (and waiting
# while F/nous_hang exists) and "webapp register" answering F/register_fail when it exists.
stub_nous() {
  stub_agent
  eval "agent_$(declare -f docker)"
  docker() {
    case "$*" in
      *" /opt/hermes/bin/hermes auth add nous --type oauth --no-browser")
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        [ ! -e /dev/fd/8 ] || : >"$F/nous_fd8"
        cat "$F/nous_out" 2>/dev/null
        while [ -e "$F/nous_hang" ]; do sleep 0.2; done 3>&-
        ;;
      *" /opt/hermes/bin/hermes webapp register --public-url "*)
        printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
        if [ -e "$F/register_fail" ]; then
          cat "$F/register_fail"
          return 1
        fi
        echo "Registered https://hermes-ab12cd.example.com/app/auth/callback"
        ;;
      *) agent_docker "$@" ;;
    esac
  }
}

nous_link() {
  printf '\nTo continue:\n  1. Open: %s\n  2. If prompted, enter code: %s\n' "$1" "$2" >"$F/nous_out"
}

@test "Nous Portal: the device link and code reach the page, then the Webapp's sign-in is registered at https://<server>/app/auth/callback" {
  stub_nous
  app_prepare
  nous_link "https://portal.nousresearch.com/device?user_code=ABCD-EFGH" ABCD-EFGH
  : >"$STUB_TMP/docker.log"
  hermes_with_lock hermes_nous_signin
  [ "$HERMES_MESSAGE" = "Sign-in through Nous Portal is set up: open https://hermes-ab12cd.example.com/app/ and sign in." ]
  grep -qxF "compose -f $APP_DIR/compose.yml --env-file $DATA/.env exec -T --user 10000:10000 -e HOME=/opt/data -e PYTHONUNBUFFERED=1 hermes /opt/hermes/bin/hermes webapp register --public-url https://hermes-ab12cd.example.com/app" "$STUB_TMP/docker.log"
  # The sign-in ran without the lock's descriptor: it outlives the lock while it waits.
  [ ! -e "$F/nous_fd8" ]
  register="$(grep -n 'webapp register' "$STUB_TMP/docker.log" | cut -d: -f1)"
  restart="$(grep -n ' restart hermes$' "$STUB_TMP/docker.log" | cut -d: -f1)"
  [ "$register" -lt "$restart" ]
  [ ! -e "$RUN/work/nous" ]
  # Waiting for the customer: the link and the code on the page, nothing else of Hermes's output.
  : >"$F/nous_hang"
  export VA_HERMES_NOUS_WAIT=0
  rc=0
  hermes_with_lock hermes_nous_signin || rc=$?
  rm -f "$F/nous_hang"
  [ "$rc" -ne 0 ]
  [ "$HERMES_MESSAGE" = "The Nous Portal sign-in was not finished in time. Start it again when you are ready." ]
  [ "$(jq -r '.nous.link' "$DATA/status/status.json")" = "https://portal.nousresearch.com/device?user_code=ABCD-EFGH" ]
  [ "$(jq -r '.nous.code' "$DATA/status/status.json")" = ABCD-EFGH ]
  [ "$(status_field message)" = "Waiting for you to sign in to Nous Portal." ]
}

@test "Nous Portal: a link that is not Nous Portal's, or no link, is never shown; the Webapp must be public and the agent running" {
  stub_nous
  app_prepare
  export VA_HERMES_NOUS_LINK_TRIES=2
  for link in "https://evil.example.com/device" "http://portal.nousresearch.com/device" \
    "https://portal.nousresearch.com.evil.example/x" "https://portal.nousresearch.com/\"><script>"; do
    nous_link "$link" ABCD-EFGH
    : >"$STUB_TMP/docker.log"
    rc=0
    hermes_nous_signin || rc=$?
    [ "$rc" -ne 0 ]
    [ "$HERMES_MESSAGE" = "Nous Portal did not start a sign-in. Try again in a few minutes." ]
    refute_grep -q 'webapp register' "$STUB_TMP/docker.log"
    [ "$(jq -r '.nous // empty' "$DATA/status/status.json")" = "" ]
  done
  nous_link "https://portal.nousresearch.com/device" 'AB CD;rm'
  rc=0
  hermes_nous_signin || rc=$?
  [ "$rc" -ne 0 ]
  printf 'Error: Nous Portal is unreachable\n' >"$F/nous_out"
  rc=0
  hermes_nous_signin || rc=$?
  [ "$rc" -ne 0 ]
  grep -qF 'hermes: Nous Portal gave no sign-in link: Error: Nous Portal is unreachable' "$(p /var/log/vps-apps-install.log)"
  hermes_env_set "$DATA/.env" HERMES_WEBAPP private
  rc=0
  hermes_nous_signin || rc=$?
  [ "$rc" -ne 0 ]
  [ "$HERMES_MESSAGE" = "Nous Portal signs you in on the public address only: switch the Webapp to public first." ]
  hermes_env_set "$DATA/.env" HERMES_WEBAPP public
  printf 'refused\n' >"$F/guard"
  rc=0
  hermes_nous_signin || rc=$?
  [ "$rc" -ne 0 ]
  [ "$HERMES_MESSAGE" = "The agent is not running, so it cannot sign in to Nous Portal: rc status says why." ]
}

@test "Nous Portal: a registration that fails is said plainly, and the agent is not restarted" {
  stub_nous
  app_prepare
  nous_link "https://portal.nousresearch.com/device?user_code=ABCD-EFGH" ABCD-EFGH
  for c in "You're not logged into Nous Portal.|The Nous Portal sign-in did not finish. Start it again." \
    "Couldn't register Nous sign-in: 502 Bad Gateway|Nous Portal did not register the Webapp's sign-in. Try again in a few minutes, or use your own OIDC provider."; do
    printf '%s\n' "${c%%|*}" >"$F/register_fail"
    : >"$STUB_TMP/docker.log"
    rc=0
    hermes_with_lock hermes_nous_signin || rc=$?
    [ "$rc" -ne 0 ]
    [ "$HERMES_MESSAGE" = "${c#*|}" ]
    refute_grep -q ' restart hermes$' "$STUB_TMP/docker.log"
  done
  grep -qF "hermes: hermes webapp register (exit 1): Couldn't register Nous sign-in: 502 Bad Gateway" "$(p /var/log/vps-apps-install.log)"
}

@test "rc hermes update: no newer release changes nothing; a newer one is backed up, pulled, checked and started" {
  prepared
  : >"$STUB_TMP/docker.log"
  run hermes_update_image
  [ "$status" -eq 0 ]
  [ "$output" = "rc hermes update: Hermes Agent stays on nousresearch/hermes-agent:v1.0.8" ]
  refute_grep -qE 'pull|backup| up -d' "$STUB_TMP/docker.log"
  grep -qF 'hermes: the daily update: nousresearch/hermes-agent:v1.0.8 is the newest v1 release this server takes' "$(p /var/log/vps-apps-install.log)"
  hub_tags v1.0.8 v1.0.9
  rm -f "$F/order"
  : >"$STUB_TMP/docker.log"
  run hermes_update_image
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "rc hermes update: Hermes Agent moved to nousresearch/hermes-agent:v1.0.9" ]
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.9' "$DATA/.env"
  [ "$(head -n 1 "$F/order")" = backup ]
  [ "$(tail -n 1 "$F/order")" = recreate ]
  pull="$(grep -n ' pull hermes$' "$STUB_TMP/docker.log" | cut -d: -f1)"
  check="$(grep -n 'hermesctl.py precheck$' "$STUB_TMP/docker.log" | head -n 1 | cut -d: -f1)"
  recreate="$(grep -n ' up -d hermes$' "$STUB_TMP/docker.log" | cut -d: -f1)"
  [ "$pull" -lt "$check" ] && [ "$check" -lt "$recreate" ]
  grep -qF 'hermes: the daily update moved Hermes Agent from nousresearch/hermes-agent:v1.0.8 to nousresearch/hermes-agent:v1.0.9 (backed up first)' "$(p /var/log/vps-apps-install.log)"
}

@test "rc hermes update: a pull or a check that fails keeps the release that runs; one that does not start is rolled back and not tried again" {
  prepared
  hub_tags v1.0.8 v1.0.9
  old="$(grep '^HERMES_IMAGE=' "$DATA/.env")"
  : >"$F/pull_fail"
  run hermes_update_image
  [ "$status" -ne 0 ]
  [ "$output" = "rc hermes update: could not pull nousresearch/hermes-agent:v1.0.9; Hermes Agent stays on nousresearch/hermes-agent:v1.0.8" ]
  grep -qxF "$old" "$DATA/.env"
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.8' "$DATA/.env"
  rm -f "$F/pull_fail"
  # The new release fails its check against the agent's data: kept, nothing restarted.
  : >"$F/check_fail"
  rm -f "$F/order"
  run hermes_update_image
  [ "$status" -ne 0 ]
  grep -qxF "$old" "$DATA/.env"
  refute_grep -qx recreate "$F/order"
  rm -f "$F/check_fail" "$(hermes_rejected_record)"
  # It does not start: the old image back, the agent made again with it, the release remembered.
  printf 'checking\nrefused\npassed\n' >"$F/guard"
  printf 'something new the start guard refuses\n' >"$F/guard_reasons"
  rm -f "$F/order" "$F/guarded"
  run hermes_update_image
  [ "$status" -ne 0 ]
  [ "${lines[-1]}" = "rc hermes update: nousresearch/hermes-agent:v1.0.9 did not start with this server's settings, so Hermes Agent is back on nousresearch/hermes-agent:v1.0.8" ]
  grep -qxF "$old" "$DATA/.env"
  [ "$(grep -cx recreate "$F/order")" = 2 ]
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.9' "$(hermes_rejected_record)"
  grep -qF 'hermes: the daily update: nousresearch/hermes-agent:v1.0.9 did not start (guard: something new the start guard refuses); back on nousresearch/hermes-agent:v1.0.8' "$(p /var/log/vps-apps-install.log)"
  # The next day: not tried again.
  rm -f "$F/guard" "$F/guarded" "$F/order"
  : >"$STUB_TMP/docker.log"
  run hermes_update_image
  [ "$status" -eq 0 ]
  [ "$output" = "rc hermes update: Hermes Agent stays on nousresearch/hermes-agent:v1.0.8" ]
  refute_grep -q ' pull hermes' "$STUB_TMP/docker.log"
}

@test "rc hermes update: a release whose start guard could not check the settings (its code moved) is rolled back, not held against it, and tried again" {
  prepared
  hub_tags v1.0.8 v1.0.9
  old="$(grep '^HERMES_IMAGE=' "$DATA/.env")"
  printf 'checking\nrefused\npassed\n' >"$F/guard"
  printf "the settings could not be checked: the check could not run (exit 70); rc logs hermes says why\n" >"$F/guard_reasons"
  rm -f "$F/order"
  run hermes_update_image
  [ "$status" -ne 0 ]
  [ "${lines[-1]}" = "rc hermes update: nousresearch/hermes-agent:v1.0.9 could not check this server's settings, so Hermes Agent is back on nousresearch/hermes-agent:v1.0.8; the next run tries it again" ]
  grep -qxF "$old" "$DATA/.env"
  [ "$(grep -cx recreate "$F/order")" = 2 ]
  [ ! -e "$(hermes_rejected_record)" ]
  grep -qF 'hermes: the daily update: the start guard of nousresearch/hermes-agent:v1.0.9 could not check this server'"'"'s settings (guard: the settings could not be checked: the check could not run (exit 70)' "$(p /var/log/vps-apps-install.log)"
  grep -qxF "HERMES_IMAGE=nousresearch/hermes-agent@sha256:$(printf '%s' nousresearch/hermes-agent:v1.0.9 | sha256sum | cut -d' ' -f1)" "$(hermes_unchecked_record)"
  [ "$(hermes_env_get "$(hermes_unchecked_record)" HERMES_CHECK_CODE)" = "$(hermes_check_code)" ]
  [ "$(grep -cx backup "$F/order")" = 1 ]
  # The next day it is tried again, backed up right before its pre-flight check (before the new
  # release writes the volume, so the backup holds the old release's config untouched), and the same
  # state again does not fail the unit.
  printf 'checking\nrefused\npassed\n' >"$F/guard"
  rm -f "$F/guarded" "$F/order"
  : >"$STUB_TMP/docker.log"
  run hermes_update_image
  [ "$status" -eq 0 ]
  grep -q ' pull hermes' "$STUB_TMP/docker.log"
  [ "$(tr '\n' ' ' <"$F/order")" = "backup names precheck recreate recreate " ]
  grep -qxF "$old" "$DATA/.env"
  grep -qF 'is tried again after its check could not run' "$(p /var/log/vps-apps-install.log)"
  # The day it starts: moved, and the record gone.
  rm -f "$F/guard" "$F/guarded" "$F/order"
  run hermes_update_image
  [ "$status" -eq 0 ]
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.9' "$DATA/.env"
  [ ! -e "$(hermes_unchecked_record)" ]
}

@test "rc hermes update: a pre-flight check that cannot run is retried daily, failing the unit once, backed up before each retry's check" {
  prepared
  hub_tags v1.0.8 v1.0.9
  old="$(grep '^HERMES_IMAGE=' "$DATA/.env")"
  : >"$F/check_unchecked"
  rm -f "$F/order"
  run hermes_update_image
  [ "$status" -ne 0 ]
  [ "$(grep -cx backup "$F/order")" = 1 ]
  [ -e "$(hermes_unchecked_record)" ]
  [ ! -e "$(hermes_rejected_record)" ]
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.9' "$(hermes_unchecked_record)"
  since="$(hermes_env_get "$(hermes_unchecked_record)" HERMES_SINCE)"
  [[ "$since" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
  # rc status names the release held back, and since when.
  run app_status
  [[ "$output" == *"  Update: nousresearch/hermes-agent:v1.0.9 is tried again every day; its check could not run on this server since $since"* ]]
  # The next days: backed up before the check (which writes the volume once Hermes's code resolves),
  # the unit does not fail while the check still cannot run, the date kept.
  rm -f "$F/order"
  sleep 1
  run hermes_update_image
  [ "$status" -eq 0 ]
  [ "$(tr '\n' ' ' <"$F/order")" = "backup names precheck " ]
  grep -qF 'the check of nousresearch/hermes-agent:v1.0.9 still could not run on this server; tried again tomorrow' "$(p /var/log/vps-apps-install.log)"
  [ "$(hermes_env_get "$(hermes_unchecked_record)" HERMES_SINCE)" = "$since" ]
  # A record by another check's code (a newer vps-apps) backs up again, and keeps its date.
  hermes_env_set "$(hermes_unchecked_record)" HERMES_CHECK_CODE 0000
  rm -f "$F/order"
  run hermes_update_image
  [ "$status" -ne 0 ]
  [ "$(grep -cx backup "$F/order")" = 1 ]
  [ "$(hermes_env_get "$(hermes_unchecked_record)" HERMES_SINCE)" = "$since" ]
  # The backup fails: no check runs, nothing moves, the unit fails, and the record stays (its check
  # never ran).
  rm -f "$F/check_unchecked" "$F/order"
  : >"$F/backup_fail"
  run hermes_update_image
  [ "$status" -ne 0 ]
  [ "$(tr '\n' ' ' <"$F/order")" = "backup " ]
  grep -qxF "$old" "$DATA/.env"
  grep -qF 'hermes: the new release nousresearch/hermes-agent:v1.0.9 was not tried again: its backup failed; back on nousresearch/hermes-agent:v1.0.8' "$(p /var/log/vps-apps-install.log)"
  [ -e "$(hermes_unchecked_record)" ]
  # It passes on a retry: the backup before the check, from the image it replaces, before the start.
  rm -f "$F/backup_fail" "$F/order" "$F/backup_image"
  : >"$STUB_TMP/docker.log"
  run hermes_update_image
  [ "$status" -eq 0 ]
  [ "$(tr '\n' ' ' <"$F/order")" = "backup names precheck recreate " ]
  [ "$(cat "$F/backup_image")" = "${old#HERMES_IMAGE=}" ]
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.9' "$DATA/.env"
  [ ! -e "$(hermes_unchecked_record)" ]
  run app_status
  [[ "$output" != *"Update:"* ]]
}

@test "rc hermes update: a release whose check could not run, then refuses (78), is rejected and fails the unit; the record is gone" {
  prepared
  hub_tags v1.0.8 v1.0.9
  : >"$F/check_unchecked"
  run hermes_update_image
  [ "$status" -ne 0 ]
  [ -e "$(hermes_unchecked_record)" ]
  rm -f "$F/check_unchecked" "$F/order"
  : >"$F/check_fail"
  : >"$(p /var/log/vps-apps-install.log)"
  run hermes_update_image
  [ "$status" -ne 0 ]
  [ ! -e "$(hermes_unchecked_record)" ]
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.9' "$(hermes_rejected_record)"
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.8' "$DATA/.env"
  refute_grep -q 'still could not run' "$(p /var/log/vps-apps-install.log)"
  grep -qF 'hermes: the new release nousresearch/hermes-agent:v1.0.9 did not pass: vps-apps: refusing to start Hermes Agent' "$(p /var/log/vps-apps-install.log)"
  # Refused, it is not taken again; the backup was made before its check, as on every retry.
  [ "$(tr '\n' ' ' <"$F/order")" = "backup names precheck " ]
}

@test "rc hermes update: a release whose check could not run, then whose lock-down cannot be written, is refused with that reason (78)" {
  prepared
  hub_tags v1.0.8 v1.0.9
  : >"$F/check_unchecked"
  run hermes_update_image
  [ "$status" -ne 0 ]
  rm -f "$F/check_unchecked" "$F/order"
  # The precheck writes the lock-down first, as the start does: a config.yaml Hermes's writer
  # refuses is a fault of the settings, which the start would refuse too (review round 8: never
  # "the code is not what this check knows", retried in silence every day).
  : >"$F/harden_fail"
  : >"$(p /var/log/vps-apps-install.log)"
  run hermes_update_image
  [ "$status" -ne 0 ]
  [ "$(tr '\n' ' ' <"$F/order")" = "backup names precheck " ]
  [ ! -e "$(hermes_unchecked_record)" ]
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.9' "$(hermes_rejected_record)"
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.8' "$DATA/.env"
  refute_grep -q 'still could not run' "$(p /var/log/vps-apps-install.log)"
  grep -qF 'did not pass: vps-apps: refusing to start Hermes Agent: the lock-down settings could not be written into config.yaml (SystemExit)' "$(p /var/log/vps-apps-install.log)"
}

@test "rc update: a release whose check could not run is backed up right before its check, and the record goes once it passed or the agent started" {
  prepared
  hub_tags v1.0.8 v1.0.9
  old="$(grep '^HERMES_IMAGE=' "$DATA/.env")"
  : >"$F/check_unchecked"
  run hermes_update_image
  [ -e "$(hermes_unchecked_record)" ]
  rm -f "$F/check_unchecked" "$F/order" "$F/backup_image"
  # rc update's hooks, in its order: no backup before the pull, one right before the check.
  run app_update_env "$DATA/.env" "$F/out"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Hermes Agent moved to nousresearch/hermes-agent:v1.0.9; its data was backed up first"* ]]
  [ ! -e "$F/order" ]
  apply_env_images "$DATA/.env" "$F/out"
  run app_update_config
  [ "$status" -eq 0 ]
  [ "$(tr '\n' ' ' <"$F/order")" = "backup names precheck " ]
  [ "$(cat "$F/backup_image")" = "${old#HERMES_IMAGE=}" ]
  [ ! -e "$(hermes_unchecked_record)" ]
  # A record that names the release the agent now runs goes once rc update saw it start.
  hermes_mark_unchecked "$(hermes_env_get "$DATA/.env" HERMES_IMAGE)" nousresearch/hermes-agent:v1.0.9
  app_ready_check() { return 0; }
  run app_update_check
  [ "$status" -eq 0 ]
  [ ! -e "$(hermes_unchecked_record)" ]
  # One that names another release stays.
  hermes_mark_unchecked "nousresearch/hermes-agent@sha256:$(printf '%064d' 7)" nousresearch/hermes-agent:v1.0.10
  run app_update_check
  [ -e "$(hermes_unchecked_record)" ]
}

@test "rc hermes update moves from the image the agent runs, by its own tag: no image the .env names is skipped unchecked or rolled back onto" {
  prepared
  hub_tags v1.0.8
  # The .env names v1.0.8, the newest release, but the agent runs v1.0.7 (an rc update that stopped
  # between its .env and its pull): v1.0.8's check never ran here.
  running="nousresearch/hermes-agent@sha256:$(printf '%s' nousresearch/hermes-agent:v1.0.7 | sha256sum | cut -d' ' -f1)"
  printf '%s\n' "$running" >"$F/agent_image"
  echo nousresearch/hermes-agent:v1.0.7 >"$F/agent_ref"
  updated_env="$(grep '^HERMES_IMAGE=' "$DATA/.env")"
  # v1.0.8 is a move: backed up from the image the agent runs, pulled, checked, then started.
  printf 'checking\nrefused\npassed\n' >"$F/guard"
  printf 'something new the start guard refuses\n' >"$F/guard_reasons"
  rm -f "$F/order"
  run hermes_update_image
  [ "$status" -ne 0 ]
  [ "$(cat "$F/backup_image")" = "$running" ]
  [ "$(tr '\n' ' ' <"$F/order")" = "backup names precheck recreate recreate " ]
  # Its start guard refused: back on the image the agent ran, by its own tag, never on v1.0.8.
  [ "${lines[-1]}" = "rc hermes update: nousresearch/hermes-agent:v1.0.8 did not start with this server's settings, so Hermes Agent is back on nousresearch/hermes-agent:v1.0.7" ]
  # The .env named v1.0.8 before the update; it names v1.0.7 now: said, on screen and in the log.
  [[ "$output" == *"rc hermes update: $DATA/.env named nousresearch/hermes-agent:v1.0.8, an image the agent does not run; it now names nousresearch/hermes-agent:v1.0.7, the one it runs"* ]]
  grep -qF "hermes: $DATA/.env named nousresearch/hermes-agent:v1.0.8, an image the agent does not run; it now names nousresearch/hermes-agent:v1.0.7, the one it runs" "$(p /var/log/vps-apps-install.log)"
  grep -qxF "HERMES_IMAGE=$running" "$DATA/.env"
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.7' "$DATA/.env"
  [ "$(tail -n 1 "$F/up_image")" = "$running" ]
  [ "$updated_env" != "HERMES_IMAGE=$running" ]
}

@test "rc hermes update: the .env that names an image the agent never ran names the one it runs again when that is the newest" {
  prepared
  hub_tags v1.0.8
  running="$(hermes_env_get "$DATA/.env" HERMES_IMAGE)"
  printf '%s\n' "$running" >"$F/agent_image"
  echo nousresearch/hermes-agent:v1.0.8 >"$F/agent_ref"
  # A hand edit names another image by the same tag.
  sed -i "s#^HERMES_IMAGE=.*#HERMES_IMAGE=nousresearch/hermes-agent@sha256:$(printf 'b%.0s' $(seq 64))#" "$DATA/.env"
  : >"$STUB_TMP/docker.log"
  run hermes_update_image
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "rc hermes update: $DATA/.env named another image by nousresearch/hermes-agent:v1.0.8 than the one the agent runs; it now names the one it runs" ]
  [ "${lines[1]}" = "rc hermes update: Hermes Agent stays on nousresearch/hermes-agent:v1.0.8" ]
  grep -qxF "HERMES_IMAGE=$running" "$DATA/.env"
  refute_grep -qE 'pull|backup| up -d' "$STUB_TMP/docker.log"
}

@test "rc domain add and a change of the Webapp's mode start the agent only on the image it runs, never one whose check never ran" {
  with_login
  running="nousresearch/hermes-agent@sha256:$(printf 'a%.0s' $(seq 64))"
  printf '%s\n' "$running" >"$F/agent_image"
  echo nousresearch/hermes-agent:v1.0.7 >"$F/agent_ref"
  mkdir -p "$(p /etc/vps-apps)"
  printf 'agent.example.org\n' >"$(p /etc/vps-apps/domains)"
  : >"$DATA/exposed"
  app_domain_added agent.example.org
  [ "$(cat "$F/up_image")" = "$running" ]
  # The .env keeps naming the image the next update checks.
  [ "$(hermes_env_get "$DATA/.env" HERMES_IMAGE)" != "$running" ]
  rm -f "$F/up_image"
  hermes_set_mode off || true
  [ "$(cat "$F/up_image")" = "$running" ]
  # The agent runs what the .env names: as before.
  rm -f "$F/up_image" "$F/agent_image" "$F/agent_ref"
  app_domain_added agent.example.org
  [ "$(cat "$F/up_image")" = "$(hermes_env_get "$DATA/.env" HERMES_IMAGE)" ]
}

@test "rc hermes update: a check that could not run this time, three runs in a row, is said by rc status; any other outcome clears it" {
  prepared
  hub_tags v1.0.8 v1.0.9
  : >"$F/check_later"
  for i in 1 2 3; do
    run hermes_update_image
    [ "$status" -ne 0 ]
    run app_status
    if [ "$i" -lt 3 ]; then
      [[ "$output" != *"could not run on this server the last"* ]]
    fi
  done
  [[ "$output" == *"  Update: the check of nousresearch/hermes-agent:v1.0.9 could not run on this server the last 3 times (since "*"); rc logs hermes says why"* ]]
  grep -qF 'hermes: the check of nousresearch/hermes-agent:v1.0.9 could not run 3 times in a row; rc status says so' "$(p /var/log/vps-apps-install.log)"
  # It passes: moved, and nothing is said any more.
  rm -f "$F/check_later"
  run hermes_update_image
  [ "$status" -eq 0 ]
  run app_status
  [[ "$output" != *"could not run on this server the last"* ]]
  [ ! -e "$(hermes_later_record)" ]
}

@test "rc hermes update: a release that Docker could not start, or that stopped, is rolled back and tried again the next day" {
  prepared
  hub_tags v1.0.8 v1.0.9
  old="$(grep '^HERMES_IMAGE=' "$DATA/.env")"
  : >"$F/restart_fail"
  rm -f "$F/order"
  run hermes_update_image
  [ "$status" -ne 0 ]
  [ "${lines[-1]}" = "rc hermes update: nousresearch/hermes-agent:v1.0.9 did not keep running, so Hermes Agent is back on nousresearch/hermes-agent:v1.0.8; the next run tries it again" ]
  grep -qxF "$old" "$DATA/.env"
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.8' "$DATA/.env"
  # Made again with the old image, and nothing remembered against the release.
  [ "$(grep -cx recreate "$F/order")" = 2 ]
  [ ! -e "$(hermes_rejected_record)" ]
  grep -qF 'hermes: the daily update: nousresearch/hermes-agent:v1.0.9 did not keep running (restart result 2); back on nousresearch/hermes-agent:v1.0.8, and tried again tomorrow' "$(p /var/log/vps-apps-install.log)"
  # The next day it is tried again, and starts.
  rm -f "$F/restart_fail" "$F/order"
  # Its start guard still checking at the end of the wait: said as such, never as a release that
  # stopped; back on the old one, and tried again the next day.
  printf 'checking\n' >"$F/guard"
  run hermes_update_image
  [ "$status" -ne 0 ]
  [ "${lines[-1]}" = "rc hermes update: the start guard of nousresearch/hermes-agent:v1.0.9 was still checking this server's settings at the end of the wait, so Hermes Agent is back on nousresearch/hermes-agent:v1.0.8; the next run tries it again" ]
  grep -qxF "$old" "$DATA/.env"
  [ ! -e "$(hermes_rejected_record)" ]
  rm -f "$F/guard" "$F/guarded" "$F/order"
  : >"$STUB_TMP/docker.log"
  run hermes_update_image
  [ "$status" -eq 0 ]
  grep -q ' pull hermes' "$STUB_TMP/docker.log"
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.9' "$DATA/.env"
}

@test "Nous Portal: the agent's AI provider is kept before the sign-in and put back after, whatever the outcome" {
  stub_nous
  app_prepare
  nous_link "https://portal.nousresearch.com/device?user_code=ABCD-EFGH" ABCD-EFGH
  # Signed in: model-save before Hermes's own sign-in, model-restore after it and before the
  # registration, and what it put back is in the install log.
  : >"$F/model_changed"
  : >"$STUB_TMP/docker.log"
  rm -f "$F/order"
  hermes_with_lock hermes_nous_signin
  save="$(grep -n 'hermesctl.py model-save$' "$STUB_TMP/docker.log" | cut -d: -f1)"
  nous="$(grep -n 'auth add nous' "$STUB_TMP/docker.log" | cut -d: -f1)"
  restore="$(grep -n 'hermesctl.py model-restore$' "$STUB_TMP/docker.log" | cut -d: -f1)"
  register="$(grep -n 'webapp register' "$STUB_TMP/docker.log" | cut -d: -f1)"
  [ "$save" -lt "$nous" ] && [ "$nous" -lt "$restore" ] && [ "$restore" -lt "$register" ]
  grep -qF "hermes: the Nous Portal sign-in had changed the agent's AI provider; restored the model settings and the active provider" "$(p /var/log/vps-apps-install.log)"
  # Not finished in time, or no link: put back too.
  export VA_HERMES_NOUS_WAIT=0
  : >"$F/nous_hang"
  rm -f "$F/order"
  hermes_with_lock hermes_nous_signin || true
  rm -f "$F/nous_hang"
  grep -qx model-restore "$F/order"
  : >"$F/nous_out"
  rm -f "$F/order"
  VA_HERMES_NOUS_LINK_TRIES=1 hermes_with_lock hermes_nous_signin || true
  grep -qx model-restore "$F/order"
  # When it cannot be kept aside, the sign-in does not start.
  nous_link "https://portal.nousresearch.com/device?user_code=ABCD-EFGH" ABCD-EFGH
  : >"$F/model_save_fail"
  : >"$STUB_TMP/docker.log"
  rc=0
  hermes_with_lock hermes_nous_signin || rc=$?
  [ "$rc" -ne 0 ]
  [ "$HERMES_MESSAGE" = "The agent's AI provider could not be kept aside before the Nous Portal sign-in, so it did not start. Try again in a minute." ]
  refute_grep -q 'auth add nous' "$STUB_TMP/docker.log"
}

@test "hermes_restore_model logs what it put back, and says when it could not (the snapshot stays for the next try)" {
  prepared
  : >"$F/model_changed"
  hermes_restore_model
  grep -qF "hermes: the Nous Portal sign-in had changed the agent's AI provider; restored the model settings and the active provider" "$(p /var/log/vps-apps-install.log)"
  rm -f "$F/model_changed"
  : >"$F/model_restore_fail"
  hermes_restore_model
  grep -qF "hermes: the agent's AI provider could not be put back after the Nous Portal sign-in (exit 1): the AI provider could not be put back (OSError); its snapshot is kept for the next try (the next apply or start)" "$(p /var/log/vps-apps-install.log)"
}

@test "Nous Portal: the wait lasts VA_HERMES_NOUS_WAIT seconds of real time, to the fraction, whatever the poll" {
  stub_nous
  app_prepare
  nous_link "https://portal.nousresearch.com/device?user_code=ABCD-EFGH" ABCD-EFGH
  # 1.5 s: a whole-second clock (SECONDS) cannot even read it, and counting polls of 0.1 s as anything
  # but their real time would end far from it.
  export VA_HERMES_NOUS_WAIT=1.5 VA_HERMES_NOUS_POLL=0.1
  : >"$F/nous_hang"
  started="$(hermes_now_us)"
  rc=0
  hermes_with_lock hermes_nous_signin || rc=$?
  ended="$(hermes_now_us)"
  rm -f "$F/nous_hang"
  [ "$rc" -ne 0 ]
  [ "$HERMES_MESSAGE" = "The Nous Portal sign-in was not finished in time. Start it again when you are ready." ]
  took=$(((ended - started) / 1000))
  [ "$took" -ge 1500 ]
  [ "$took" -lt 5000 ]
}

@test "hermes_us reads seconds, whole or with up to six decimals, and nothing else" {
  [ "$(hermes_us 900)" = 900000000 ]
  [ "$(hermes_us 1.5)" = 1500000 ]
  [ "$(hermes_us 0.000001)" = 1 ]
  [ "$(hermes_us 08.09)" = 8090000 ]
  for bad in "" 1e3 -1 1. .5 1.0000001 abc "1 2"; do
    run hermes_us "$bad"
    [ "$status" -ne 0 ]
  done
  [[ "$(hermes_now_us)" =~ ^[0-9]{16,}$ ]]
}

@test "Nous Portal: the wait holds no lock, and rc hermes webapp cancel or a request from the page stops it" {
  stub_nous
  app_prepare
  nous_link "https://portal.nousresearch.com/device?user_code=ABCD-EFGH" ABCD-EFGH
  # The wait is real time: 30 s, far longer than any stall, so only the cancel ends it.
  export VA_HERMES_NOUS_WAIT=30 VA_HERMES_NOUS_POLL=0.1
  for how in cancel request; do
    : >"$F/nous_hang"
    # Each run's link is its own: no status of the run before.
    rm -f "$F/free" "$RUN/inbox/request" "$DATA/status/status.json"
    (
      for _ in $(seq 1 200); do
        jq -e .nous "$DATA/status/status.json" >/dev/null 2>&1 && break
        sleep 0.1
      done
      # The link is shown only once the lock is let go: another change can take it at once.
      { flock -n 9 && : >"$F/free"; } 9>"$RUN/work/.lock"
      if [ "$how" = cancel ]; then : >"$RUN/work/nous-cancel"; else queue_request '{"section":"nous_cancel"}'; fi
    ) &
    helper=$!
    : >"$STUB_TMP/docker.log"
    rc=0
    SECONDS=0
    hermes_with_lock hermes_nous_signin || rc=$?
    wait "$helper"
    rm -f "$F/nous_hang"
    [ "$rc" -ne 0 ]
    [ "$SECONDS" -lt 20 ]
    [ -e "$F/free" ]
    [ "$HERMES_MESSAGE" = "The Nous Portal sign-in was stopped." ]
    [ ! -e "$RUN/work/nous-cancel" ]
    # Hermes's own sign-in stopped in the agent too, and nothing registered.
    grep -qF 'hermes sh -c ' "$STUB_TMP/docker.log"
    refute_grep -q 'webapp register' "$STUB_TMP/docker.log"
  done
  # The page's request is still in the inbox, for the apply unit's next run.
  [ -e "$RUN/inbox/request" ]
}

@test "the page's nous_cancel request stops the sign-in in the agent and says so" {
  prepared
  queue_request '{"section":"nous_cancel"}'
  : >"$STUB_TMP/docker.log"
  hermes_handle_request
  [ "$(status_field state)" = done ]
  [ "$(status_field message)" = "The Nous Portal sign-in is stopped." ]
  grep -qF "exec -T --user 10000:10000 hermes sh -c " "$STUB_TMP/docker.log"
  refute_grep -q 'hermesctl.py apply' "$STUB_TMP/docker.log"
}

@test "the script that stops Hermes's Nous Portal sign-in stops it, and never the shell that runs it" {
  (exec -a "/opt/hermes/bin/hermes auth add nous --type oauth --no-browser" sleep 60) &
  target=$!
  sleep 60 &
  other=$!
  sleep 0.2
  sh -c "$VA_HERMES_STOP_NOUS_SH"
  sleep 0.2
  ! kill -0 "$target" 2>/dev/null
  kill -0 "$other"
  kill "$other"
  # Its own command line holds the pattern only as [a]uth, which the pattern does not match.
  [[ "$VA_HERMES_STOP_NOUS_SH" != *"auth add nous"* ]]
}

@test "rc hermes page: a single-use link of 32 random bytes, kept only as its SHA-256 with when it expires, the old ones cleared" {
  prepared
  now="$(date +%s)"
  printf '%s\n' "$((now - 5))" >"$RUN/links/expired"
  printf '%s\n' "$((now + 300))" >"$RUN/links/current"
  printf 'secret\n' >"$F/target"
  ln -s "$F/target" "$RUN/links/planted"
  run hermes_page_link
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^https://hermes-ab12cd\.example\.com/_server/link\?t=([A-Za-z0-9_-]{43})$ ]]
  token="${BASH_REMATCH[1]}"
  name="$(printf '%s' "$token" | sha256sum | cut -d' ' -f1)"
  [ -f "$RUN/links/$name" ]
  [ "$(stat -c %a "$RUN/links/$name")" = 644 ]
  expires="$(cat "$RUN/links/$name")"
  [ "$expires" -ge $((now + 600)) ] && [ "$expires" -le $((now + 605)) ]
  # The token itself is nowhere on disk.
  refute_grep -rqF "$token" "$RUN" "$DATA"
  # The expired link and what is not a link of root's are gone; the target of a planted link is not
  # touched; a link still valid stays.
  [ ! -e "$RUN/links/expired" ] && [ ! -L "$RUN/links/planted" ]
  [ "$(cat "$F/target")" = secret ]
  [ -f "$RUN/links/current" ]
  # Each link differs.
  run hermes_page_link
  [[ "$output" != *"$token"* ]]
  [ "$(find "$RUN/links" -type f | wc -l)" = 3 ]
}

@test "rc hermes page: a symlink or a directory the page user plants under the link's name is never written through" {
  prepared
  planted_token=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
  planted_name="$(printf '%s' "$planted_token" | sha256sum | cut -d' ' -f1)"
  printf 'secret\n' >"$F/target"
  # (Not named token or name: hermes_page_link has locals of those names.)
  # Planted after the old links were cleared and before the link is written (the page user's race).
  hermes_new_token() {
    ln -s "$F/target" "$RUN/links/$planted_name"
    printf '%s\n' "$planted_token"
  }
  run hermes_page_link
  [ "$status" -eq 0 ]
  [ "$(cat "$F/target")" = secret ]
  [ ! -L "$RUN/links/$planted_name" ] && [ -f "$RUN/links/$planted_name" ]
  [ "$(stat -c %a "$RUN/links/$planted_name")" = 644 ]
  [ -z "$(find "$RUN/work" -name 'link.*')" ]
  # A directory: no link, nothing left behind, the directory as it was.
  rm -f "$RUN/links/$planted_name"
  hermes_new_token() {
    mkdir "$RUN/links/$planted_name"
    : >"$RUN/links/$planted_name/kept"
    printf '%s\n' "$planted_token"
  }
  run hermes_page_link
  [ "$status" -ne 0 ]
  [[ "$output" == *"rc hermes page: could not make a link"* ]]
  [[ "$output" != *"t=$planted_token"* ]]
  [ -d "$RUN/links/$planted_name" ] && [ "$(ls -A "$RUN/links/$planted_name")" = kept ]
  [ -z "$(find "$RUN/work" -name 'link.*')" ]
}

@test "the watch: settings the agent must not run with take the Webapp off the internet at once and restart the agent; what happened next is what it reports" {
  prepared
  : >"$DATA/exposed"
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  echo 172.30.255.3 >"$F/proxy_ip"
  : >"$F/route_up"
  # The check refuses (78), and after the restart the start guard refuses too.
  : >"$F/check_fail"
  printf 'checking\nrefused\n' >"$F/guard"
  printf 'strangers get an answer (unauthorized_dm_behavior is not ignore)\n' >"$F/guard_reasons"
  : >"$STUB_TMP/docker.log"
  rm -f "$F/order"
  run hermes_watch
  [ "$status" -ne 0 ]
  [ ! -e "$F/route_up" ] && [ ! -e "$F/proxy_ip" ]
  route="$(grep -n '^rm -f 9a8b7c6d$' "$STUB_TMP/docker.log" | cut -d: -f1)"
  disconnect="$(grep -n '^network disconnect' "$STUB_TMP/docker.log" | head -n 1 | cut -d: -f1)"
  restart="$(grep -n ' restart hermes$' "$STUB_TMP/docker.log" | cut -d: -f1)"
  [ "$route" -lt "$restart" ] && [ "$disconnect" -lt "$restart" ]
  grep -qF 'hermes: the watch found settings Hermes Agent must not run with: strangers get an answer (unauthorized_dm_behavior is not ignore); the Webapp is off the internet, and after its restart the start guard refuses them: strangers get an answer' "$(p /var/log/vps-apps-install.log)"
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "The watch found settings the agent must not run with, so the Webapp is off the internet and the agent does not start: strangers get an answer (unauthorized_dm_behavior is not ignore). rc status lists every reason. $VA_HERMES_AGENT_DOWN_NOTE" ]
  # The setting fixed over SSH (or the FIFO removed): the agent's own next try passes its guard. The
  # next watch says so on the page, which said the agent does not start (live test on 433a0a9), once.
  rm -f "$F/check_fail" "$F/guarded"
  printf 'passed\n' >"$F/guard"
  : >"$STUB_TMP/docker.log"
  run hermes_watch
  [ "$status" -eq 0 ]
  refute_grep -q ' restart hermes' "$STUB_TMP/docker.log"
  [ -e "$F/route_up" ]
  [ "$(status_field state)" = done ]
  [ "$(status_field message)" = "The agent's start guard passed on its own next try, and the agent runs again." ]
  grep -qF "hermes: the agent's start guard passed on its own next try, and the agent runs again" "$(p /var/log/vps-apps-install.log)"
  hermes_write_status done "Saved."
  run hermes_watch
  [ "$(status_field message)" = "Saved." ]
  # The check refuses, and the restart's lock-down puts the settings right: the guard passes, the
  # agent runs, the route is back at once, and that is what the log and the page say.
  : >"$F/check_fail"
  rm -f "$F/guarded"
  printf 'checking\npassed\n' >"$F/guard"
  echo 172.30.255.3 >"$F/proxy_ip"
  : >"$F/route_up"
  : >"$STUB_TMP/docker.log"
  run hermes_watch
  [ "$status" -eq 0 ]
  grep -q ' restart hermes$' "$STUB_TMP/docker.log"
  [ -e "$F/route_up" ]
  grep -qF 'hermes: the watch found settings Hermes Agent must not run with: strangers get an answer (unauthorized_dm_behavior is not ignore); the agent restarted, its lock-down put them right, and it runs again' "$(p /var/log/vps-apps-install.log)"
  [ "$(status_field state)" = done ]
  [ "$(status_field message)" = "The watch found settings the agent must not run with; it restarted, its lock-down put them right, and it runs again." ]
}

@test "the watch: a check that cannot run against the code of an agent whose guard passed takes the Webapp off the internet, without a restart, and says so once" {
  prepared
  : >"$DATA/exposed"
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  echo 172.30.255.3 >"$F/proxy_ip"
  : >"$F/route_up"
  : >"$F/check_unchecked"
  : >"$STUB_TMP/docker.log"
  run hermes_watch
  [ "$status" -ne 0 ]
  [ ! -e "$F/route_up" ] && [ ! -e "$F/proxy_ip" ]
  refute_grep -q ' restart hermes' "$STUB_TMP/docker.log"
  grep -qF "hermes: the watch could not check the running agent's settings: the settings could not be checked: Hermes Agent's code is not what this check knows (gateway.config.load_gateway_config is gone); the Webapp is off the internet until a check passes, and the agent keeps running" "$(p /var/log/vps-apps-install.log)"
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "$VA_HERMES_WATCH_UNCHECKED_NOTE $(p /var/log/vps-apps-install.log) says more." ]
  # The next turns: still off, said once.
  : >"$(p /var/log/vps-apps-install.log)"
  run hermes_watch
  [ "$status" -ne 0 ]
  [ ! -e "$F/route_up" ]
  refute_grep -q 'could not check' "$(p /var/log/vps-apps-install.log)"
  # A check that passes again: the route back, and the page says so.
  rm -f "$F/check_unchecked"
  run hermes_watch
  [ "$status" -eq 0 ]
  [ -e "$F/route_up" ]
  [ "$(status_field state)" = done ]
  [ "$(status_field message)" = "The agent's settings can be checked again and pass." ]
  grep -qF "hermes: the watch can check the running agent's settings again, and they pass" "$(p /var/log/vps-apps-install.log)"
  # A guard that refused at the start is the agent's to retry: unchecked or not, nothing more.
  echo refused >"$F/watch_guard"
  : >"$F/check_unchecked"
  run hermes_watch
  [ "$status" -eq 0 ]
  [ "$(status_field state)" = done ]
}

@test "the watch: a check that could not run this time (75, it took too long) is treated as unchecked: the Webapp off, no restart, said plainly" {
  prepared
  : >"$DATA/exposed"
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  echo 172.30.255.3 >"$F/proxy_ip"
  : >"$F/route_up"
  : >"$F/check_later"
  : >"$STUB_TMP/docker.log"
  run hermes_watch
  [ "$status" -ne 0 ]
  [ ! -e "$F/route_up" ] && [ ! -e "$F/proxy_ip" ]
  refute_grep -q ' restart hermes' "$STUB_TMP/docker.log"
  grep -qF "hermes: the watch could not check the running agent's settings: the settings could not be checked this time: the check took longer than 300 seconds and was stopped (a file it reads may never answer); the Webapp is off the internet until a check passes, and the agent keeps running" "$(p /var/log/vps-apps-install.log)"
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "$VA_HERMES_WATCH_UNCHECKED_NOTE $(p /var/log/vps-apps-install.log) says more." ]
  # Neither the page nor rc status names a cause the watch does not know.
  [[ "$VA_HERMES_WATCH_UNCHECKED_NOTE" != *"code"* ]]
  run app_status
  [[ "$output" == *"  Webapp: off the internet, because the settings of the running agent could not be checked; the agent keeps running"* ]]
  [[ "$output" != *"not what the check knows"* ]]
  rm -f "$F/check_later"
  run hermes_watch
  [ "$status" -eq 0 ]
  [ -e "$F/route_up" ]
}

@test "the watch: a check that could not run this time, three turns in a row, restarts the agent so its start guard decides" {
  prepared
  : >"$DATA/exposed"
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  : >"$F/check_later"
  # Two turns, then one that passes, then two more: never three in a row, never a restart.
  for outcome in later later pass later later; do
    if [ "$outcome" = pass ]; then rm -f "$F/check_later"; else : >"$F/check_later"; fi
    run hermes_watch
  done
  refute_grep -qx restart "$F/order"
  # The third in a row: the Webapp off, the agent restarted; its start guard checks the settings.
  echo 172.30.255.3 >"$F/proxy_ip"
  : >"$F/route_up"
  printf 'checking\npassed\n' >"$F/guard"
  rm -f "$F/guarded"
  : >"$STUB_TMP/docker.log"
  run hermes_watch
  [ "$status" -eq 0 ]
  restart="$(grep -n ' restart hermes$' "$STUB_TMP/docker.log" | cut -d: -f1)"
  route="$(grep -n '^rm -f 9a8b7c6d$' "$STUB_TMP/docker.log" | cut -d: -f1)"
  [ -n "$restart" ]
  [ "$route" -lt "$restart" ]
  grep -qF "hermes: the watch could not check the running agent's settings 3 times in a row (the settings could not be checked this time: the check took longer than 300 seconds" "$(p /var/log/vps-apps-install.log)"
  grep -qF "the agent restarted, its start guard checked its settings, and it runs again" "$(p /var/log/vps-apps-install.log)"
  [ "$(status_field state)" = done ]
  [ "$(status_field message)" = "The watch could not check the agent's settings 3 times in a row, so it restarted the agent; its start guard checked them, and it runs again." ]
  [ -e "$F/route_up" ]
  [ ! -e "$(hermes_watch_unchecked_marker)" ]
  # A check that passes, then three more that cannot run (one restart for each such fault), and the
  # guard refuses after the restart: said as the agent being down.
  rm -f "$F/check_later"
  run hermes_watch
  : >"$F/check_later"
  for i in 1 2; do run hermes_watch; done
  printf 'checking\nrefused\n' >"$F/guard"
  printf 'the settings could not be checked within 300 seconds\n' >"$F/guard_reasons"
  rm -f "$F/guarded"
  run hermes_watch
  [ "$status" -ne 0 ]
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "The watch could not check the agent's settings 3 times in a row, so the Webapp is off the internet and the agent was restarted; its start guard refuses them: the settings could not be checked within 300 seconds. rc status lists every reason. $VA_HERMES_AGENT_DOWN_NOTE" ]
  [ -e "$(hermes_agent_down_marker)" ]
}

@test "while the page says the agent does not start, it says what to do: fix the cause, then rc restart, or wait for the next check" {
  prepared
  hermes_status_agent_down "The agent did not restart: rc status and rc logs hermes say why."
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "The agent did not restart: rc status and rc logs hermes say why. $VA_HERMES_AGENT_DOWN_NOTE" ]
  [ "$VA_HERMES_AGENT_DOWN_NOTE" = "Fix the cause, then run rc restart over SSH, or wait: the server checks again within 15 minutes." ]
  # Every path that says the agent is down says it: the page's restart and the watch's.
  : >"$F/restart_fail"
  queue_request "{\"section\":\"remove\",\"platform\":\"slack\"}"
  run hermes_handle_request
  [[ "$(status_field message)" == *" $VA_HERMES_AGENT_DOWN_NOTE" ]]
  rm -f "$F/restart_fail"
  : >"$F/check_fail"
  printf 'checking\nrefused\n' >"$F/guard"
  printf 'strangers get an answer (unauthorized_dm_behavior is not ignore)\n' >"$F/guard_reasons"
  rm -f "$F/guarded"
  run hermes_watch
  [[ "$(status_field message)" == *"rc status lists every reason. $VA_HERMES_AGENT_DOWN_NOTE" ]]
  # A status that says the agent runs again does not carry it.
  rm -f "$F/check_fail" "$F/guarded"
  printf 'passed\n' >"$F/guard"
  run hermes_watch
  [[ "$(status_field message)" != *"$VA_HERMES_AGENT_DOWN_NOTE"* ]]
}

@test "a Webapp mode change whose restart leaves the agent down says so as every agent-down status does, from the page and over SSH; the marker stays" {
  prepared
  # shellcheck source=../bin/rc.d/hermes.sh
  . "$ROOT_DIR/bin/rc.d/hermes.sh"
  printf 'refused\n' >"$F/guard"
  printf 'the Webapp is public with a password sign-in only\nGATEWAY_ALLOW_ALL_USERS is true\n' >"$F/guard_reasons"
  queue_request '{"section":"webapp","mode":"off"}'
  run hermes_handle_request
  [ "$status" -ne 0 ]
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "The Webapp is off. Hermes Agent refuses to start with these settings: the Webapp is public with a password sign-in only. rc status lists every reason. $VA_HERMES_AGENT_DOWN_NOTE" ]
  [ -e "$(hermes_agent_down_marker)" ]
  # Made again, the agent does not start at all: the marker is written again, never left deleted.
  rm -f "$F/guard"
  : >"$F/restart_fail"
  queue_request '{"section":"webapp","mode":"private"}'
  run hermes_handle_request
  [ "$status" -ne 0 ]
  [ "$(status_field message)" = "The Webapp is private. The agent did not restart: rc status and rc logs hermes say why. $VA_HERMES_AGENT_DOWN_NOTE" ]
  [ -e "$(hermes_agent_down_marker)" ]
  # Over SSH, the same.
  run rc_hermes_webapp off
  [ "$status" -ne 0 ]
  [ "$output" = "The Webapp is off. The agent did not restart: rc status and rc logs hermes say why." ]
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "Changed over SSH (rc hermes webapp off). The agent did not restart: rc status and rc logs hermes say why. $VA_HERMES_AGENT_DOWN_NOTE" ]
  [ -e "$(hermes_agent_down_marker)" ]
  rm -f "$F/restart_fail"
  # rc hermes setup, its start guard refusing after the restart.
  printf 'refused\n' >"$F/guard"
  run hermes_setup
  [ "$status" -ne 0 ]
  [ "$(status_field message)" = "Changed over SSH (rc hermes setup). Hermes Agent refuses to start with these settings: the Webapp is public with a password sign-in only. rc status lists every reason. $VA_HERMES_AGENT_DOWN_NOTE" ]
  [ -e "$(hermes_agent_down_marker)" ]
  # A change whose restart passes says so, and the marker goes.
  rm -f "$F/guard" "$F/guarded"
  queue_request '{"section":"webapp","mode":"off"}'
  run hermes_handle_request
  [ "$status" -eq 0 ]
  [ "$(status_field message)" = "The Webapp is off." ]
  [ ! -e "$(hermes_agent_down_marker)" ]
}

@test "a Nous Portal sign-in whose restart leaves the agent down says so as every agent-down status does" {
  stub_nous
  app_prepare
  nous_link "https://portal.nousresearch.com/device?user_code=ABCD-EFGH" ABCD-EFGH
  # The agent runs while the sign-in waits; its start guard refuses after the restart.
  printf 'passed\nrefused\n' >"$F/guard"
  printf 'strangers get an answer\n' >"$F/guard_reasons"
  queue_request '{"section":"nous"}'
  run hermes_handle_request
  [ "$status" -ne 0 ]
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "The sign-in through Nous Portal is registered. Hermes Agent refuses to start with these settings: strangers get an answer. rc status lists every reason. $VA_HERMES_AGENT_DOWN_NOTE" ]
  [ -e "$(hermes_agent_down_marker)" ]
}

@test "a restart whose start guard is still checking at the end of the wait is said truthfully; the watch says what came of it" {
  prepared
  : >"$DATA/exposed"
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  # The watch's refusal restarts the agent, and its start guard is still checking when the wait ends.
  : >"$F/check_fail"
  printf 'checking\n' >"$F/guard"
  run hermes_watch
  [ "$status" -ne 0 ]
  [ "$(status_field state)" = checking ]
  [ "$(status_field message)" = "The watch found settings the agent must not run with, so the Webapp is off the internet and the agent was restarted. $VA_HERMES_STILL_CHECKING" ]
  [[ "$(status_field message)" != *"keep running"* ]]
  grep -qF "the agent's start guard is still checking its settings" "$(p /var/log/vps-apps-install.log)"
  [ -e "$(hermes_agent_pending_marker)" ]
  # The next watch finds it refused: said as the agent being down, with its reason.
  rm -f "$F/check_fail" "$F/guarded"
  printf 'refused\n' >"$F/watch_guard"
  printf 'refused\n' >"$F/guard"
  printf 'strangers get an answer\n' >"$F/guard_reasons"
  run hermes_watch
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "The agent's start guard finished checking its settings and refuses them: strangers get an answer. rc status lists every reason. $VA_HERMES_AGENT_DOWN_NOTE" ]
  [ -e "$(hermes_agent_down_marker)" ]
  [ ! -e "$(hermes_agent_pending_marker)" ]
  # A guard that refused on its own, with nothing pending, is left as it was (nothing said again).
  before="$(cat "$(hermes_status_file)")"
  run hermes_watch
  [ "$(cat "$(hermes_status_file)")" = "$before" ]
  # Or it passes: the agent runs again.
  hermes_status_agent_pending "x."
  rm -f "$F/watch_guard" "$F/guard" "$F/guarded"
  run hermes_watch
  [ "$(status_field state)" = done ]
  [ "$(status_field message)" = "The agent's start guard finished checking its settings, and the agent runs again." ]
  [ ! -e "$(hermes_agent_pending_marker)" ]
  # Or its container is gone by the next watch: said as the agent not running, once.
  hermes_status_agent_pending "x."
  : >"$F/agent_down"
  run hermes_watch
  [ "$status" -eq 0 ]
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "The agent does not run: rc status and rc logs hermes say why. $VA_HERMES_AGENT_GONE_NOTE" ]
  [ -e "$(hermes_agent_down_marker)" ]
  [ ! -e "$(hermes_agent_pending_marker)" ]
  # Waiting does nothing for an agent that does not run (stopped by hand): only rc restart starts it.
  [ "$VA_HERMES_AGENT_GONE_NOTE" = "Run rc restart over SSH to start it." ]
  [[ "$(status_field message)" != *"wait"* ]]
  before="$(cat "$(hermes_status_file)")"
  run hermes_watch
  [ "$(cat "$(hermes_status_file)")" = "$before" ]
  # A page that said it did not start (the down marker alone) is told the same.
  hermes_status_agent_down "Hermes Agent refuses to start."
  run hermes_watch
  [ "$(status_field message)" = "The agent does not run: rc status and rc logs hermes say why. $VA_HERMES_AGENT_GONE_NOTE" ]
  # Nothing said at all while no status said the agent was down.
  hermes_write_status done "Saved."
  run hermes_watch
  [ "$(status_field message)" = "Saved." ]
}

@test "the watch restarts the agent once for a check that cannot run; when that did not cure it, the Webapp stays off, no more restarts, and rc status and the page say so" {
  prepared
  : >"$DATA/exposed"
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  echo 172.30.255.3 >"$F/proxy_ip"
  : >"$F/route_up"
  : >"$F/check_later"
  : >"$STUB_TMP/docker.log"
  for i in 1 2 3; do run hermes_watch; done
  [ "$(grep -c ' restart hermes$' "$STUB_TMP/docker.log")" -eq 1 ]
  [ "$(stat -c '%u %a' "$(hermes_watch_later_restart_record)")" = "$(id -u) 600" ]
  # The restart did not cure it: three more turns, no second restart.
  : >"$STUB_TMP/docker.log"
  for i in 1 2 3; do run hermes_watch; done
  refute_grep -q ' restart hermes$' "$STUB_TMP/docker.log"
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "The watch could not check the agent's settings 3 times in a row, even after it restarted the agent once, so it does not restart it again. $VA_HERMES_WATCH_UNCHECKED_NOTE" ]
  [ ! -e "$F/route_up" ]
  [ -z "$(cat "$F/proxy_ip" 2>/dev/null)" ]
  grep -qF "hermes: the watch could not check the running agent's settings 3 times in a row, even after one restart of the agent; it is not restarted again" "$(p /var/log/vps-apps-install.log)"
  run app_status
  [[ "$output" == *"  Watch: the check could not run 3 times in a row, even after one restart of the agent; it is not restarted again, and the Webapp stays off the internet until a check passes ($(p /var/log/vps-apps-install.log) says why)"* ]]
  # More turns: no restart, nothing said again.
  before="$(cat "$(hermes_status_file)")"
  for i in 1 2 3; do run hermes_watch; done
  refute_grep -q ' restart hermes$' "$STUB_TMP/docker.log"
  [ "$(cat "$(hermes_status_file)")" = "$before" ]
  # A check that passes ends it: the Webapp back, rc status quiet, and the next fault gets its one restart.
  rm -f "$F/check_later"
  run hermes_watch
  [ ! -e "$(hermes_watch_later_restart_record)" ]
  [ -e "$F/route_up" ]
  run app_status
  [[ "$output" != *"  Watch:"* ]]
  : >"$F/check_later"
  for i in 1 2 3; do run hermes_watch; done
  [ "$(grep -c ' restart hermes$' "$STUB_TMP/docker.log")" -eq 1 ]
}

@test "the watch's statuses carry their source, so the page heads them as the server's check, not as a change that failed" {
  prepared
  : >"$DATA/exposed"
  : >"$F/check_unchecked"
  run hermes_watch
  [ "$(status_field state)" = failed ]
  [ "$(jq -r '.source // ""' "$(hermes_status_file)")" = watch ]
  # A change from the page or over SSH has none.
  rm -f "$F/check_unchecked"
  queue_request '{"section":"webapp","mode":"off"}'
  run hermes_handle_request
  [ "$(jq -r '.source // ""' "$(hermes_status_file)")" = "" ]
  hermes_refresh_status "Changed over SSH (rc hermes setup)."
  [ "$(jq -r '.source // ""' "$(hermes_status_file)")" = "" ]
}

@test "the watch never says the agent runs again over a status written after the one that said it was down" {
  prepared
  hermes_status_agent_down "The agent did not restart: rc status and rc logs hermes say why."
  [ -e "$(hermes_agent_down_marker)" ]
  # A later change failed on its own: the page says that, and the watch leaves it.
  hermes_write_status failed "Saved. The settings could not be checked this time, so the agent was not restarted and runs with the ones before."
  [ ! -e "$(hermes_agent_down_marker)" ]
  run hermes_watch
  [ "$status" -eq 0 ]
  [ "$(status_field message)" = "Saved. The settings could not be checked this time, so the agent was not restarted and runs with the ones before." ]
  refute_grep -qF "runs again" "$(p /var/log/vps-apps-install.log)"
}

@test "the watch: while its check cannot run, rc update, rc domain add and every change keep the Webapp off; rc status and the page say why" {
  prepared
  : >"$DATA/exposed"
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  echo 172.30.255.3 >"$F/proxy_ip"
  : >"$F/route_up"
  : >"$F/check_unchecked"
  run hermes_watch
  [ ! -e "$F/route_up" ] && [ ! -e "$F/proxy_ip" ]
  rm -f "$F/order"
  # Every path that puts the route where it belongs keeps the page on the root and the proxy off.
  run hermes_sync_route
  [ "$status" -eq 0 ]
  [ ! -e "$F/route_up" ] && [ ! -e "$F/proxy_ip" ]
  app_ready_check() { return 0; }
  run app_update_check
  [ "$status" -eq 0 ]
  [ ! -e "$F/route_up" ] && [ ! -e "$F/proxy_ip" ]
  run app_domain_added
  [ ! -e "$F/route_up" ] && [ ! -e "$F/proxy_ip" ]
  refute_grep -qx route "$F/order"
  run app_status
  [[ "$output" == *"  Webapp: off the internet, because the settings of the running agent could not be checked; the agent keeps running"* ]]
  [[ "$output" != *"Webapp: on at"* ]]
  # A change from the page or over SSH keeps the page's word that the Webapp is off.
  hermes_refresh_status "Changed over SSH (rc hermes setup)."
  [ "$(status_field state)" = failed ]
  [ "$(status_field message)" = "Changed over SSH (rc hermes setup). $VA_HERMES_WATCH_UNCHECKED_NOTE" ]
  hermes_write_status failed "The agent did not restart."
  [ "$(status_field message)" = "The agent did not restart. $VA_HERMES_WATCH_UNCHECKED_NOTE" ]
  hermes_write_status working "Applying the settings."
  [ "$(status_field state)" = working ]
  [ "$(status_field message)" = "Applying the settings." ]
  # Once the check passes again, everything is back, and nothing more is added.
  rm -f "$F/check_unchecked"
  run hermes_watch
  [ "$status" -eq 0 ]
  [ -e "$F/route_up" ] && [ "$(cat "$F/proxy_ip")" = 172.30.255.3 ]
  [ "$(status_field state)" = done ]
  hermes_refresh_status "Saved."
  [ "$(status_field message)" = "Saved." ]
  run app_status
  [[ "$output" == *"Webapp: on at https://"* ]]
}

# watched <exit> <text>: hermes_watch ran (run), ended with <exit> and printed one line, which starts
# "rc hermes watch: " and holds <text>.
watched() {
  [ "$status" -eq "$1" ]
  [ "${#lines[@]}" -eq 1 ]
  [[ "${lines[0]}" == "rc hermes watch: "*"$2"* ]]
}

@test "every turn of the watch says what it did in one line, the turns that change nothing too" {
  prepared
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  echo 172.30.255.3 >"$F/proxy_ip"
  # No agent running.
  : >"$F/agent_down"
  run hermes_watch
  watched 0 "no container of the agent runs"
  rm -f "$F/agent_down"
  # The start guard still checking, then refused at the agent's start.
  echo checking >"$F/watch_guard"
  run hermes_watch
  watched 0 "still checking"
  echo refused >"$F/watch_guard"
  run hermes_watch
  watched 0 "refused"
  rm -f "$F/watch_guard"
  # A full check that passes, then the timer's routine turn on the same container.
  run hermes_watch
  watched 0 "pass"
  VA_HERMES_WATCH_TIMER=yes run hermes_watch
  watched 0 "nothing the check reads changed"
  # A check that could not run: said once in the install log, and every turn in one line.
  : >"$F/check_later"
  run hermes_watch
  watched 1 "could not check the running agent's settings"
  logged="$(wc -l <"$(p /var/log/vps-apps-install.log)")"
  run hermes_watch
  watched 1 "still cannot run"
  [ "$(wc -l <"$(p /var/log/vps-apps-install.log)")" -eq "$logged" ]
  # Held after one restart that did not cure it (live test 7: such a turn said nothing): the first
  # held turn and each one after it say so.
  printf 'restarted\n' >"$(hermes_watch_later_restart_record)"
  printf '2\n' >"$(hermes_watch_later_record)"
  run hermes_watch
  watched 1 "not restarted again"
  logged="$(wc -l <"$(p /var/log/vps-apps-install.log)")"
  run hermes_watch
  watched 1 "still cannot run"
  [ "$(wc -l <"$(p /var/log/vps-apps-install.log)")" -eq "$logged" ]
  # A check that ends with no outcome (137) is taken as one that could not run, and says so once.
  echo 137 >"$F/watch_exit"
  run hermes_watch
  watched 1 "still cannot run"
  rm -f "$F/watch_exit" "$F/check_later"
  # The check that passes again.
  run hermes_watch
  watched 0 "pass"
  # The check refuses: the agent restarts, and the line says how that ended.
  : >"$F/check_fail"
  run hermes_watch
  [ "${#lines[@]}" -eq 1 ] && [[ "${lines[0]}" == "rc hermes watch: the watch found settings Hermes Agent must not run with"* ]]
  rm -f "$F/check_fail"
}

@test "the watch: a start guard that already refused, or is still checking, is left to the agent: no restart, nothing said again" {
  prepared
  : >"$DATA/exposed"
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  echo 172.30.255.3 >"$F/proxy_ip"
  : >"$F/route_up"
  hermes_write_status failed "refused at its start"
  before="$(cat "$DATA/status/status.json")"
  echo refused >"$F/watch_guard"
  : >"$F/check_fail"
  : >"$STUB_TMP/docker.log"
  rm -f "$F/order"
  run hermes_watch
  [ "$status" -eq 0 ]
  refute_grep -q ' restart hermes' "$STUB_TMP/docker.log"
  [ ! -e "$F/route_up" ]
  [ "$(cat "$DATA/status/status.json")" = "$before" ]
  [ "$(cat "$F/order")" = watch ]
  # Still checking: nothing beyond asking for the agent, when it started (read before the check, to
  # see a restart while it ran) and the one exec.
  echo checking >"$F/watch_guard"
  : >"$F/route_up"
  : >"$STUB_TMP/docker.log"
  run hermes_watch
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$STUB_TMP/docker.log")" = 3 ]
  [ -e "$F/route_up" ]
}

@test "the watch: one docker exec and one Python process while all is well; the route follows the Webapp; a check that ends with no outcome takes the Webapp off and counts toward a restart" {
  prepared
  : >"$DATA/exposed"
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  echo 172.30.255.3 >"$F/proxy_ip"
  : >"$F/route_up"
  : >"$STUB_TMP/docker.log"
  rm -f "$F/order"
  hermes_watch
  [ "$(cat "$F/order")" = watch ]
  [ "$(grep -c '^exec ' "$STUB_TMP/docker.log")" = 1 ]
  grep -qxF 'exec --user 10000:10000 -e HOME=/opt/data 0123abcd /opt/hermes/.venv/bin/python -I /opt/vps-apps/hermesctl.py watch' "$STUB_TMP/docker.log"
  refute_grep -q '^compose ' "$STUB_TMP/docker.log"
  [ -e "$F/route_up" ]
  # Back after a reboot that lost the route.
  rm -f "$F/route_up"
  hermes_watch
  [ -e "$F/route_up" ]
  # The Webapp turned off: the route goes, the page keeps the root.
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"off","enabled":false}}' >"$F/describe.json"
  hermes_watch
  [ ! -e "$F/route_up" ]
  # A check that ends with another exit (1, or 137 when the kernel killed it) and no outcome: taken as
  # a check that could not run this time (75). The Webapp goes off the internet, the agent keeps
  # running, and it counts toward the one restart.
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  : >"$F/route_up"
  : >"$F/check_broken"
  : >"$STUB_TMP/docker.log"
  run hermes_watch
  [ "$status" -ne 0 ]
  [ ! -e "$F/route_up" ]
  grep -q 'network disconnect' "$STUB_TMP/docker.log"
  refute_grep -q 'restart hermes' "$STUB_TMP/docker.log"
  grep -qF "hermes: the watch's check ended with exit 1 and said nothing of the settings; taken as a check that could not run this time" "$(p /var/log/vps-apps-install.log)"
  [ -e "$(hermes_watch_unchecked_marker)" ]
  [ "$(cat "$(hermes_watch_later_record)")" = 1 ]
  [[ "$(status_field message)" == *"$VA_HERMES_WATCH_UNCHECKED_NOTE"* ]]
  rm -f "$F/check_broken"
  echo 137 >"$F/watch_exit"
  run hermes_watch
  [ "$status" -ne 0 ]
  grep -qF "hermes: the watch's check ended with exit 137 and said nothing of the settings" "$(p /var/log/vps-apps-install.log)"
  [ "$(cat "$(hermes_watch_later_record)")" = 2 ]
  run hermes_watch
  grep -qF "the watch could not check the running agent's settings 3 times in a row" "$(p /var/log/vps-apps-install.log)"
  [ -e "$(hermes_watch_later_restart_record)" ]
  # The same forced outcome turn after turn is logged once, when it begins (review round 13).
  [ "$(grep -cF "hermes: the watch's check ended with exit 137" "$(p /var/log/vps-apps-install.log)")" -eq 1 ]
  # A check that passes puts everything back, whatever it printed before its outcome (only the last
  # line is read as the JSON).
  rm -f "$F/watch_exit"
  printf 'a line Hermes printed {"guard":"refused"}\n' >"$F/watch_prefix"
  hermes_watch
  [ -e "$F/route_up" ]
  [ ! -e "$(hermes_watch_unchecked_marker)" ]
  [ ! -e "$(hermes_watch_later_record)" ]
  [ ! -e "$(hermes_watch_later_restart_record)" ]
  rm -f "$F/watch_prefix"
  # The agent's container stopped or restarted while the check ran (docker exec failed with it, or
  # lost it): nothing of the settings is known, and it is no check that could not run, so it does
  # not count toward the restart; the route follows the agent, and the next turn looks again.
  echo 1 >"$F/watch_exit"
  echo "false true 1" >"$F/state_now"
  : >"$STUB_TMP/docker.log"
  run hermes_watch
  [ "$status" -eq 0 ]
  [[ "$output" == *"rc hermes watch: the agent's container stopped or restarted while it was checked, so nothing was checked"* ]]
  [ ! -e "$F/route_up" ]
  [ ! -e "$(hermes_watch_later_record)" ]
  [ ! -e "$(hermes_watch_unchecked_marker)" ]
  refute_grep -q 'restart hermes' "$STUB_TMP/docker.log"
  rm -f "$F/watch_exit" "$F/state_now"
  : >"$F/gone_on_watch"
  run hermes_watch
  [ "$status" -eq 0 ]
  [[ "$output" == *"rc hermes watch: the agent's container stopped or restarted while it was checked"* ]]
  [ ! -e "$(hermes_watch_later_record)" ]
  rm -f "$F/gone_on_watch" "$F/agent_down"
  hermes_watch
  [ -e "$F/route_up" ]
  # The agent down: no check, the route follows (the page keeps the root).
  : >"$F/agent_down"
  : >"$STUB_TMP/docker.log"
  hermes_watch
  [ ! -e "$F/route_up" ]
  refute_grep -q 'hermesctl.py' "$STUB_TMP/docker.log"
}

@test "the watch's routine run: settings unchanged on the same agent are not checked again for a day; a change, another agent, a day, a guard not passed or no fingerprint run the full check" {
  prepared
  : >"$DATA/exposed"
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"public","enabled":true,"signin":["nous"]}}' >"$F/describe.json"
  echo 172.30.255.3 >"$F/proxy_ip"
  : >"$F/route_up"
  rec="$(hermes_watch_record)"
  # What the watch ran in the agent (the route's container, made again, is in the order too).
  checks() { grep -vx route "$F/order"; }
  # The timer's run (its unit sets VA_HERMES_WATCH_TIMER=yes); a run by hand is below.
  export VA_HERMES_WATCH_TIMER=yes
  rm -f "$F/order"
  hermes_watch
  [ "$(checks)" = watch ]
  # The full check that passed is kept, root's alone: what it read, the agent, when, the route.
  [ "$(stat -c %a "$rec")" = 600 ]
  read -r fp id at want <"$rec"
  [ "$fp $id $want" = "$(stub_fingerprint) 0123abcd webapp" ]
  [ $(($(date +%s) - at)) -lt 5 ]
  # Unchanged: one docker exec, of the fingerprint alone (no Hermes code), and the route follows
  # where the full check put it (back after it was lost).
  rm -f "$F/order" "$F/route_up"
  : >"$STUB_TMP/docker.log"
  hermes_watch
  [ "$(checks)" = fingerprint ]
  [ "$(grep -c '^exec ' "$STUB_TMP/docker.log")" = 1 ]
  grep -qxF 'exec --user 10000:10000 -e HOME=/opt/data 0123abcd /opt/hermes/.venv/bin/python -I /opt/vps-apps/hermesctl.py fingerprint' "$STUB_TMP/docker.log"
  [ -e "$F/route_up" ]
  # What the check reads changed (the Webapp turned off): the full check, and the route goes.
  echo '{"provider":{},"platforms":{},"webapp":{"mode":"off","enabled":false}}' >"$F/describe.json"
  rm -f "$F/order"
  hermes_watch
  [ "$(checks)" = $'fingerprint\nwatch' ]
  [ ! -e "$F/route_up" ]
  [ "$(cut -d ' ' -f 4 "$rec")" = page ]
  # A setting the agent must not run with: the full check refuses, and nothing is kept.
  echo 'allow_all' >"$F/settings"
  : >"$F/check_fail"
  run hermes_watch
  [ ! -e "$rec" ]
  rm -f "$F/check_fail" "$F/settings"
  hermes_watch
  [ -e "$rec" ]
  # A day since the last full check: the full check, even with nothing changed.
  read -r fp id at want <"$rec"
  printf '%s %s %s %s\n' "$fp" "$id" "$((at - VA_HERMES_WATCH_FULL_EVERY))" "$want" >"$rec"
  rm -f "$F/order"
  hermes_watch
  [ "$(checks)" = watch ]
  # A record from the future (the clock was set back): the full check.
  read -r fp id at want <"$rec"
  printf '%s %s %s %s\n' "$fp" "$id" "$((at + 3600))" "$want" >"$rec"
  rm -f "$F/order"
  hermes_watch
  [ "$(checks)" = watch ]
  # rc hermes watch run by hand: the full check, whatever the record says.
  rm -f "$F/order"
  VA_HERMES_WATCH_TIMER= hermes_watch
  [ "$(checks)" = watch ]
  rm -f "$F/order"
  hermes_watch
  [ "$(checks)" = fingerprint ]
  # Another container of the agent (a restart, an update, a reboot): the full check.
  read -r fp id at want <"$rec"
  printf '%s %s %s %s\n' "$fp" 4567cdef "$at" "$want" >"$rec"
  rm -f "$F/order"
  hermes_watch
  [ "$(checks)" = watch ]
  # No fingerprint: the full check.
  : >"$F/fingerprint_broken"
  rm -f "$F/order"
  hermes_watch
  [ "$(checks)" = $'fingerprint\nwatch' ]
  rm -f "$F/fingerprint_broken"
  # The guard not passed (the agent restarting in the same container): the full check's answer, and
  # nothing kept.
  echo checking >"$F/watch_guard"
  rm -f "$F/order"
  hermes_watch
  [ "$(checks)" = $'fingerprint\nwatch' ]
  [ ! -e "$rec" ]
  rm -f "$F/watch_guard"
  # While the check cannot run against the agent's code, no routine run brings the route back.
  hermes_watch
  [ -e "$rec" ]
  : >"$(hermes_watch_unchecked_marker)"
  rm -f "$F/order"
  hermes_watch
  [ "$(checks)" = watch ]
  # A full check at least once a day.
  [ "$VA_HERMES_WATCH_FULL_EVERY" = 86400 ]
}

@test "one change at a time: rc update holds the lock until it ends, the page's changes wait or give up, and the watch skips a turn" {
  prepared
  # rc update's lock, in another process.
  (
    app_update_lock
    : >"$F/held"
    while [ ! -e "$F/release" ]; do sleep 0.1; done
  ) &
  holder=$!
  for _ in $(seq 1 50); do [ -e "$F/held" ] && break; sleep 0.1; done
  [ -e "$F/held" ]
  run env VA_HERMES_LOCK_WAIT=1 bash -c '. "$1/lib/common.sh"; . "$1/apps/hermes/app.sh"; hermes_with_lock true' _ "$ROOT_DIR"
  [ "$status" -ne 0 ]
  [[ "$output" == *"another change is being applied"* ]]
  # The watch does not wait. The timer's run skips its turn (0), and says so in one line: it runs again
  # in fifteen minutes.
  : >"$F/watched"
  run env VA_HERMES_WATCH_TIMER=yes bash -c '. "$1/lib/common.sh"; . "$1/apps/hermes/app.sh"; hermes_with_lock_now rm -f "$2"' _ "$ROOT_DIR" "$F/watched"
  [ "$status" -eq 0 ]
  [ "$output" = "rc hermes watch: another change of Hermes Agent is being applied, so this turn was skipped; the next one runs in fifteen minutes" ]
  [ -e "$F/watched" ]
  # Run by hand, it says that nothing was checked, and fails.
  run bash -c '. "$1/lib/common.sh"; . "$1/apps/hermes/app.sh"; hermes_with_lock_now rm -f "$2"' _ "$ROOT_DIR" "$F/watched"
  [ "$status" -eq 1 ]
  [[ "$output" == *"rc hermes watch: another change of Hermes Agent is being applied"*"nothing was checked; run it again when that is done"* ]]
  [ -e "$F/watched" ]
  # And app_update_lock itself gives up with a message.
  run env VA_HERMES_LOCK_WAIT=1 bash -c '. "$1/lib/common.sh"; . "$1/apps/hermes/app.sh"; app_update_lock' _ "$ROOT_DIR"
  [ "$status" -ne 0 ]
  [[ "$output" == *"rc update: another change of Hermes Agent is being applied"* ]]
  # rc restart and rc domain add give up the same way, and change nothing.
  cp -p "$DATA/.env" "$F/env.before"
  : >"$STUB_TMP/docker.log"
  run env VA_HERMES_LOCK_WAIT=1 bash -c '. "$1/lib/common.sh"; . "$1/apps/hermes/app.sh"; app_restart' _ "$ROOT_DIR"
  [ "$status" -ne 0 ]
  [[ "$output" == *"rc restart: another change of Hermes Agent is being applied"* ]]
  run env VA_HERMES_LOCK_WAIT=1 bash -c '. "$1/lib/common.sh"; . "$1/apps/hermes/app.sh"; app_domain_added extra.example.org' _ "$ROOT_DIR"
  [ "$status" -ne 0 ]
  # It says that it waits, and for how long, then that it gave up.
  [[ "$output" == "rc domain add: waiting for another change of Hermes Agent to end"*", up to 1 minutes"*"rc domain add: another change of Hermes Agent is being applied"* ]]
  refute_grep -q '^compose ' "$STUB_TMP/docker.log"
  cmp "$DATA/.env" "$F/env.before"
  : >"$F/release"
  wait "$holder"
  hermes_with_lock_now rm -f "$F/watched"
  [ ! -e "$F/watched" ]
}

@test "rc restart and rc domain add hold the lock until they end (the watch skips its turn); rc hermes setup takes it" {
  prepared
  for hook in app_restart "app_domain_added extra.example.org"; do
    rm -f "$F/held" "$F/release"
    (
      $hook >/dev/null 2>&1
      : >"$F/held"
      while [ ! -e "$F/release" ]; do sleep 0.1; done
    ) &
    holder=$!
    for _ in $(seq 1 50); do [ -e "$F/held" ] && break; sleep 0.1; done
    [ -e "$F/held" ]
    : >"$F/watched"
    VA_HERMES_WATCH_TIMER=yes hermes_with_lock_now rm -f "$F/watched"
    [ -e "$F/watched" ]
    : >"$F/release"
    wait "$holder"
    hermes_with_lock_now rm -f "$F/watched"
    [ ! -e "$F/watched" ]
  done
  # rc restart stops the stack and starts it again, as rc restart does for any app.
  : >"$STUB_TMP/docker.log"
  (app_restart)
  stop="$(grep -n ' stop$' "$STUB_TMP/docker.log" | cut -d: -f1)"
  start="$(grep -n ' start$' "$STUB_TMP/docker.log" | cut -d: -f1)"
  [ -n "$stop" ] && [ -n "$start" ] && [ "$stop" -lt "$start" ]
  grep -qxF '      hermes_with_lock hermes_setup || exit 1' "$ROOT_DIR/bin/rc.d/hermes.sh"
}

@test "rc update writes only the image lines: a mode the page changed while it resolved the images is kept" {
  prepared
  hub_tags v1.0.8 v1.0.9
  app_update_env "$DATA/.env" "$F/resolved"
  # Meanwhile (before rc update had its lock, or an older rc), the Webapp was switched to private.
  hermes_env_set "$DATA/.env" HERMES_WEBAPP private
  app_apply_env "$DATA/.env" "$F/resolved"
  grep -qxF HERMES_WEBAPP=private "$DATA/.env"
  grep -qxF 'HERMES_IMAGE_REF=nousresearch/hermes-agent:v1.0.9' "$DATA/.env"
  [ "$(grep -c '^HERMES_IMAGE=' "$DATA/.env")" = 1 ]
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  # Every image line of the resolved file, and nothing else of it.
  diff <(grep -E '^[A-Z_]+_IMAGE(_REF)?=' "$DATA/.env" | sort) <(grep -E '^[A-Z_]+_IMAGE(_REF)?=' "$F/resolved" | sort)
}

# --- The settings code in the agent's container, and the page (Python) -----------------------------

py_class() {
  command -v python3 >/dev/null || skip "no python3 on this machine"
  run bash -c 'cd "$1" && python3 -B -m unittest "$2"' _ "$ROOT_DIR/tests/py" "$1"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; return 1; }
}

@test "rules.py: the values the page and the agent's container both accept" {
  py_class test_hermes.Rules
}

@test "hermesctl.py: the lock-down settings, written at every start" {
  py_class test_hermes.Harden
}

@test "hermesctl.py: the agent does not start with a web service on, everyone allowed, or answers for strangers" {
  py_class test_hermes.Check
}

@test "rules.py: the Webapp's mode and sign-in, as the page and the agent's container both accept them" {
  py_class test_hermes.WebappRules
}

@test "hermesctl.py: the settings as Hermes's own loader resolves them, every platform and profile" {
  py_class test_hermes.Resolved
}

@test "hermesctl.py: a launch-only key (HERMES_HOME) in the agent's .env never reaches Hermes's loaders in the check" {
  py_class test_hermes.LaunchOnly
}

@test "hermesctl.py: HERMES_IGNORE_USER_CONFIG in the agent's .env is refused, and the check reads config as the gateway does" {
  py_class test_hermes.IgnoredConfig
}

@test "hermesctl.py: a profile that is a link is refused with the way out that works while Hermes's gateway runs" {
  py_class test_hermes.ProfileLinkAdvice
}

@test "hermesctl.py: the environment is built as the gateway builds it (.env, .op.env, top-level config.yaml lines) and judged" {
  py_class test_hermes.LaunchEnv
}

@test "hermesctl.py: another config backend than config.yaml is refused, in every source of the environment" {
  py_class test_hermes.ConfigBackend
}

@test "hermesctl.py: the environment is built by Hermes's own functions, in the gateway's order, without the secrets sources" {
  py_class test_hermes.LaunchEnvUpstream
}

@test "hermesctl.py: the check never imports the gateway's start-up module, which runs the customer's secrets commands" {
  py_class test_hermes.NoGatewayImport
}

@test "hermesctl.py: another config backend is refused before Hermes reads any setting, so no plane is contacted" {
  py_class test_hermes.BackendFirst
}

@test "hermesctl.py: backups go to a folder Hermes leaves out of every backup, and earlier nested ones are moved there" {
  py_class test_hermes.BackupOutside
}

@test "hermesctl.py: the root-written managed .env and config.yaml pin every access setting Hermes reads, whatever a secrets source adds" {
  py_class test_hermes.ManagedLayer
}

@test "hermesctl.py: the Webapp's session token and password sign-in under the managed layer" {
  py_class test_hermes.SessionTokenAndPassword
}

@test "hermesctl.py: pairing is off, its stores emptied and any approval refused" {
  py_class test_hermes.Pairing
}

@test "hermesctl.py: the Webapp public behind the proxy with Nous or OIDC only, private with any sign-in, or off" {
  py_class test_hermes.Webapp
}

@test "hermesctl.py: the API server on loopback with a key of 32 characters only" {
  py_class test_hermes.ApiServer
}

@test "hermesctl.py: the Webapp's sign-in set and taken away, a password in private mode only" {
  py_class test_hermes.SignIn
}

@test "hermesctl.py: whether the running gateway connected each chat platform" {
  py_class test_hermes.Connections
}

@test "hermesctl.py: a request applied through Hermes's own code, nothing of a refused one, no secret printed" {
  py_class test_hermes.Apply
}

@test "hermesctl.py: the settings the page shows, without a secret" {
  py_class test_hermes.Describe
}

@test "hermesctl.py: the request on stdin, the start guard as the user hermes" {
  py_class test_hermes.Main
}

@test "page.py: the login in front of everything" {
  py_class test_hermes_page.TheLogin
}

@test "page.py: what it shows, never a secret" {
  py_class test_hermes_page.WhatItShows
}

@test "page.py: the requests it writes, CSRF, one at a time" {
  py_class test_hermes_page.TheRequests
}

@test "page.py: at /_server/, the Webapp's mode and sign-in, signing everyone out, the SSH login" {
  py_class test_hermes_page.TheWebapp
}

@test "hermesctl.py: the agent's AI provider kept before the Nous Portal sign-in and put back after it" {
  py_class test_hermes.ModelSnapshot
}

@test "hermesctl.py webapp-ready: the Webapp answers below 500 at its own address, a redirect not followed" {
  py_class test_hermes.WebappReady
}

@test "page.py: once the Webapp was served here, the login no longer takes the root password" {
  py_class test_hermes_page.TheClosedLogin
}

@test "page.py: the single-use link from rc hermes page opens one session, once, within ten minutes" {
  py_class test_hermes_page.TheLink
}

@test "page.py: what a script asks of /_server/ (not a navigation in the browser) is refused" {
  py_class test_hermes_page.TheFetchMetadata
}

@test "every Python test class of the app (each with a test of its own) runs here" {
  local f cls missing=""
  for f in test_hermes test_hermes_page; do
    while IFS= read -r cls; do
      grep -q "py_class $f\\.$cls\$" "$BATS_TEST_FILENAME" || missing+=" $f.$cls"
    done < <(awk '/^class /{c=$2; sub(/[(:].*/, "", c)} /^    def test_/{print c}' "$ROOT_DIR/tests/py/$f.py" | uniq)
  done
  [ -z "$missing" ] || { echo "not run:$missing"; return 1; }
}
