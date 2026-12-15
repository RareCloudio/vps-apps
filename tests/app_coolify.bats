#!/usr/bin/env bats
load test_helper

setup() {
  ROOT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  APP_DIR="$ROOT_DIR/apps/coolify"
  # shellcheck source=../lib/common.sh
  . "$ROOT_DIR/lib/common.sh"
  # shellcheck source=../lib/compose.sh
  . "$ROOT_DIR/lib/compose.sh"
  # shellcheck source=../lib/images.sh
  . "$ROOT_DIR/lib/images.sh"
  # shellcheck source=../lib/apt.sh
  . "$ROOT_DIR/lib/apt.sh"
  # shellcheck source=../lib/steps.sh
  . "$ROOT_DIR/lib/steps.sh"
  # shellcheck source=../base/60-proxy.sh
  . "$ROOT_DIR/base/60-proxy.sh"
  # shellcheck source=../apps/coolify/app.sh
  . "$APP_DIR/app.sh"
  VA_HOST=c.example.com
  VA_ADMIN_EMAIL=owner@example.org
  export VA_HOST VA_ADMIN_EMAIL
  DATA="$(p /opt/vps-apps-data/coolify)"
  SRC="$(p /data/coolify/source)"
  DYN="$(p /data/coolify/proxy/dynamic)"
  PWF="$BATS_TEST_TMPDIR/password"
  printf '%s' 'Secret-123x' >"$PWF"
  # The install's password file, as install.sh exports it: each refusal below is then the check it
  # names, never a missing password.
  export VA_PASSWORD_FILE="$PWF"
  export VA_COOLIFY_WAIT=2 VA_COOLIFY_INTERVAL=0 VA_COOLIFY_UPDATE_WAIT=20 VA_COOLIFY_CHECK_TRIES=3 VA_PROXY_TRIES=2 VA_PROXY_INTERVAL=0 VA_APT_LOCK_WAIT=0
  CURL_ARGV="$BATS_TEST_TMPDIR/curl_argv"
  : >"$CURL_ARGV"
  : >"$STUB_TMP/docker.log"
  # The fake installer: it logs its arguments and environment and makes Coolify's .env, as the real
  # one does.
  INSTALLER_BODY="$BATS_TEST_TMPDIR/installer_body"
  cat >"$INSTALLER_BODY" <<'SH'
#!/usr/bin/env bash
{
  echo "args=$*"
  echo "user=${USER:-} home=${HOME:-}"
  echo "rootpw=${ROOT_USER_PASSWORD:-} rootemail=${ROOT_USER_EMAIL:-}"
} >>"$STUB_TMP/installer.log"
mkdir -p "$VPS_APPS_ROOT/data/coolify/source" "$VPS_APPS_ROOT/data/coolify/proxy/dynamic"
# Coolify's key, made and added the way the real installer (v4.7.10, lines 1074-1081) does it:
# every authorized_keys line whose comment is coolify or root@coolify deleted with its own sed, then
# the public key appended (cat id.pub >> authorized_keys). The private key ends up where Coolify's
# first boot leaves it: its seeders store id.root@host.docker.internal as the localhost server's key
# and write the keys directory again from the database, as ssh_key@<uuid>, so the installer's file is
# gone. STUB_TMP/coolify_key names a key pair the test made.
if [ -e "$STUB_TMP/coolify_key" ]; then
  k="$(cat "$STUB_TMP/coolify_key")"
  mkdir -p "$VPS_APPS_ROOT/data/coolify/ssh/keys" "$VPS_APPS_ROOT/root/.ssh"
  cp "$k" "$VPS_APPS_ROOT/data/coolify/ssh/keys/ssh_key@stub"
  echo "$k" >"$STUB_TMP/localhost_key"
  touch "$VPS_APPS_ROOT/root/.ssh/authorized_keys"
  sed -i -E "/[[:space:]](root@)?coolify[[:space:]]*$/d" "$VPS_APPS_ROOT/root/.ssh/authorized_keys"
  cat "$k.pub" >>"$VPS_APPS_ROOT/root/.ssh/authorized_keys"
fi
printf 'APP_ID=x\nLATEST_IMAGE=%s\n' "$1" >"$VPS_APPS_ROOT/data/coolify/source/.env"
: >"$STUB_TMP/coolify_up"
exit "$(cat "$STUB_TMP/installer_rc" 2>/dev/null || echo 0)"
SH
  VA_COOLIFY_INSTALLER_SHA256="$(sha256sum <"$INSTALLER_BODY" | cut -d' ' -f1)"
  # Docker's settings and the firewall's DOCKER-USER rules, as the base steps leave them.
  mkdir -p "$(p /etc/docker)" "$(p /etc/vps-apps)"
  cp "$ROOT_DIR/base/files/daemon.json" "$(p /etc/docker/daemon.json)"
  printf '*filter\n:DOCKER-USER - [0:0]\n-A DOCKER-USER -i eth0 -j DROP\n-A DOCKER-USER -j RETURN\nCOMMIT\n' >"$(p /etc/vps-apps/docker-user.v4)"
}

LOGIN_PAGE='<form action="/login" method="POST"><input type="hidden" name="_token" value="tok123" autocomplete="off"><input type="password" name="password"></form>'

# A curl that records every argv entry on its own line and plays Coolify on the loopback port:
#   - the installer download writes INSTALLER_BODY (or installer_other) to the -o file;
#   - /api/health answers OK once STUB_TMP/coolify_up exists (but not the next time when
#     STUB_TMP/health_down_once exists);
#   - GET /login answers LOGIN_PAGE; a POST /login is a 302 to / when the password file holds the
#     password the seeder stored (STUB_TMP/root_pw), else to /login;
#   - GET /register is a 302 to /login, and a POST 403, unless STUB_TMP/signup_open exists (the
#     GET shows the form also when STUB_TMP/register_page_open exists, the setting off);
#   - http://127.0.0.1/.well-known/app-status answers unless STUB_TMP/status_down exists, or
#     STUB_TMP/status_down_until_restart until the base proxy is restarted;
#   - https://<host>/login answers LOGIN_PAGE (with --resolve), unless STUB_TMP/https_down exists;
#   - versions.json prints STUB_TMP/versions_json.
stub_curl() {
  curl() {
    local a prev="" out="" url="" pwfile="" post=no
    printf '%s\n' "$@" >>"$CURL_ARGV"
    for a in "$@"; do
      case "$prev" in
        -o) out="$a" ;;
        --data-urlencode)
          post=yes
          [[ "$a" != password@* ]] || pwfile="${a#password@}"
          ;;
      esac
      case "$a" in http://* | https://*) url="$a" ;; esac
      prev="$a"
    done
    case "$url" in
      "$VA_COOLIFY_INSTALLER_URL")
        [ ! -e "$STUB_TMP/download_fail" ] || return 22
        if [ -e "$STUB_TMP/installer_other" ]; then echo tampered >"$out"; else cat "$INSTALLER_BODY" >"$out"; fi
        ;;
      http://127.0.0.1:8000/api/health)
        [ -e "$STUB_TMP/coolify_up" ] || return 7
        if [ -e "$STUB_TMP/health_down_once" ]; then
          rm "$STUB_TMP/health_down_once"
          return 7
        fi
        printf OK
        ;;
      http://127.0.0.1:8000/login)
        if [ "$post" = no ]; then
          printf '%s' "$LOGIN_PAGE"
        elif [ -n "$pwfile" ] && [ -e "$STUB_TMP/root_pw" ] && cmp -s "$pwfile" "$STUB_TMP/root_pw"; then
          echo login-ok >>"$STUB_TMP/coolify.log"
          printf '302 http://127.0.0.1:8000/'
        else
          echo login-refused >>"$STUB_TMP/coolify.log"
          printf '302 http://127.0.0.1:8000/login'
        fi
        ;;
      http://127.0.0.1:8000/register)
        if [ "$post" = no ]; then
          if [ -e "$STUB_TMP/signup_open" ] || [ -e "$STUB_TMP/register_page_open" ]; then
            printf '200 '
          else
            printf '302 http://127.0.0.1:8000/login'
          fi
        else
          echo register-post >>"$STUB_TMP/coolify.log"
          if [ -e "$STUB_TMP/signup_open" ]; then printf 422; else printf 403; fi
        fi
        ;;
      http://127.0.0.1/.well-known/app-status)
        [ ! -e "$STUB_TMP/status_down" ] || return 7
        [ ! -e "$STUB_TMP/status_down_until_restart" ] || return 7
        ;;
      "https://$VA_HOST/login")
        [ ! -e "$STUB_TMP/https_down" ] || return 60
        printf '%s' "$LOGIN_PAGE"
        ;;
      https://*/login | http://*/login)
        # The dashboard on a domain the customer set in Coolify's settings (STUB_TMP/fqdn_now).
        [ ! -e "$STUB_TMP/https_down" ] || return 60
        printf '%s' "$LOGIN_PAGE"
        ;;
      "$VA_COOLIFY_VERSIONS_URL")
        cat "$STUB_TMP/versions_json" 2>/dev/null || return 22
        ;;
    esac
    return 0
  }
}

# A docker that plays Coolify's container and hands every other call to the stub on PATH (which logs
# argv to docker.log). An exec of the root user seeder logs its argv and the environment names it was
# given in docker.log, and keeps what it got in STUB_TMP (root_email, root_pw) unless a root user
# exists already, or the password is in STUB_TMP/refused_pw. A tinker exec is logged as "tinker
# <first 60 characters>" and answers like Coolify:
#   - the running version is STUB_TMP/running_version (4.7.10 by default), the update channel
#     STUB_TMP/channel (stable by default), the instance domain STUB_TMP/fqdn;
#   - UpdateCoolify leaves what Coolify's upgrade.sh leaves before the new container runs: LATEST_IMAGE
#     in the .env and its last status step (6), while the old container keeps running and answering
#     with the old version for STUB_TMP/upgrade_polls more version reads (2 by default); with
#     STUB_TMP/upgrade_error it writes an error status instead, with STUB_TMP/upgrade_step that step
#     (and the upgrade goes no further); with STUB_TMP/status_vanishes the status file is gone at the
#     first version read after it, as upgrade.sh removes it 10 seconds after step 6;
#   - Coolify's own proxy start (dispatched at its first boot) is still running for
#     STUB_TMP/proxy_busy more reads of its state;
#   - every tinker call fails with STUB_TMP/tinker_down; the instance domain reads as
#     STUB_TMP/fqdn_now (https://$VA_HOST by default);
#   - StopProxy stops Coolify's proxy and records force_stop (it fails with STUB_TMP/stop_proxy_fail);
#     StartProxy starts it, and drops force_stop when the code resets it;
#   - docker compose pull of Coolify's proxy file is logged, and fails with STUB_TMP/pull_fail;
#   - docker compose up -d of the base proxy records the site mode at that moment in coolify.log;
#   - docker rm -f coolify-proxy removes Coolify's proxy.
stub_docker() {
  docker() {
    local code n
    if [ "${1:-}" = exec ] && [[ " $* " == *" db:seed --class=RootUserSeeder "* ]]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      printf 'seed email=%s\n' "${ROOT_USER_EMAIL:-}" >>"$STUB_TMP/coolify.log"
      if [ -e "$STUB_TMP/root_email" ]; then
        printf '\n  INFO  Root user already exists. Skipping creation.\n\n'
      elif [ -e "$STUB_TMP/refused_pw" ] && [ "$ROOT_USER_PASSWORD" = "$(cat "$STUB_TMP/refused_pw")" ]; then
        printf '\n  ERROR  Invalid Root User Environment Variables\n  → The given password has appeared in a data leak.\n\n'
      else
        printf '%s' "$ROOT_USER_EMAIL" >"$STUB_TMP/root_email"
        printf '%s' "$ROOT_USER_PASSWORD" >"$STUB_TMP/root_pw"
        rm -f "$STUB_TMP/signup_open"
        printf '\n  SUCCESS  Root user created successfully.\n\n'
      fi
      return 0
    fi
    if [ "${1:-}" = exec ] && [ "${2:-}" = coolify ] && [ "${5:-}" = tinker ]; then
      code="${7:-}"
      printf 'tinker %s\n' "${code:0:60}" >>"$STUB_TMP/docker.log"
      [ ! -e "$STUB_TMP/tinker_down" ] || return 1
      case "$code" in
        *'privateKey?->getPublicKey()'*)
          # The localhost server's key, as Coolify keeps it in its database.
          if [ -e "$STUB_TMP/localhost_key" ] && [ ! -e "$STUB_TMP/no_localhost_key" ]; then
            echo "VA:$(ssh-keygen -y -f "$(cat "$STUB_TMP/localhost_key")" | cut -d' ' -f1,2)"
          else
            echo 'VA:'
          fi
          ;;
        *'(string) instanceSettings()->fqdn'*)
          echo "VA:$(cat "$STUB_TMP/fqdn_now" 2>/dev/null || echo "https://$VA_HOST")"
          ;;
        *'constants.coolify.version'*)
          # upgrade.sh removes its status file 10 seconds after step 6, whether or not anyone read it.
          [ ! -e "$STUB_TMP/status_vanishes" ] || rm -f "$SRC/.upgrade-status"
          if [ -e "$STUB_TMP/upgrade_polls" ]; then
            n="$(cat "$STUB_TMP/upgrade_polls")"
            if [ "$n" -le 0 ]; then
              cp "$STUB_TMP/upgrade_target" "$STUB_TMP/running_version"
              rm "$STUB_TMP/upgrade_polls"
            else
              echo $((n - 1)) >"$STUB_TMP/upgrade_polls"
            fi
          fi
          echo "VA:$(cat "$STUB_TMP/running_version" 2>/dev/null || echo 4.7.10)"
          ;;
        *update_channel*)
          echo "VA:$(cat "$STUB_TMP/channel" 2>/dev/null || echo stable)"
          ;;
        *isProxyTransitionInProgress*)
          n="$(cat "$STUB_TMP/proxy_busy" 2>/dev/null || echo 0)"
          echo proxy-state >>"$STUB_TMP/coolify.log"
          if [ "$n" -gt 0 ]; then
            echo $((n - 1)) >"$STUB_TMP/proxy_busy"
            echo 'VA:busy'
          else
            echo 'VA:idle'
          fi
          ;;
        *StopProxy*)
          echo stop-proxy >>"$STUB_TMP/coolify.log"
          [ ! -e "$STUB_TMP/stop_proxy_fail" ] || return 1
          rm -f "$STUB_TMP/proxy_running"
          : >"$STUB_TMP/force_stop"
          echo 'VA:ok'
          ;;
        *'User::count()'*)
          printf 'VA:{"users":%s,"root":%s,"signup":%s}\n' "${COOLIFY_USERS:-$([ -e "$STUB_TMP/root_email" ] && echo 1 || echo 0)}" \
            "$([ -e "$STUB_TMP/root_email" ] && printf '"%s"' "$(cat "$STUB_TMP/root_email")" || echo null)" \
            "$([ -e "$STUB_TMP/signup_open" ] && echo true || echo false)"
          ;;
        *is_registration_enabled*)
          [ ! -e "$STUB_TMP/settings_fail" ] || return 1
          [ -e "$STUB_TMP/signup_sticks" ] || rm -f "$STUB_TMP/signup_open"
          echo settings >>"$STUB_TMP/coolify.log"
          echo 'VA:ok'
          ;;
        *fqdn*)
          [ ! -e "$STUB_TMP/fqdn_fail" ] || return 1
          echo fqdn >>"$STUB_TMP/coolify.log"
          mkdir -p "$DYN"
          printf 'http:\n  routers:\n    coolify-https:\n      rule: Host(`%s`)\n' "$VA_HOST" >"$DYN/coolify.yaml"
          echo "VA:https://$VA_HOST"
          ;;
        *StartProxy*)
          echo start-proxy >>"$STUB_TMP/coolify.log"
          [[ "$code" != *'force_stop = false'* ]] || rm -f "$STUB_TMP/force_stop"
          [ ! -e "$STUB_TMP/proxy_fail" ] || { echo 'Exception: port is already allocated'; return 1; }
          : >"$STUB_TMP/proxy_running"
          echo 'VA:ok'
          ;;
        *UpdateCoolify*)
          echo update >>"$STUB_TMP/coolify.log"
          jq -r '.stable.coolify.version // .coolify.v4.version' "$STUB_TMP/versions_json" >"$STUB_TMP/upgrade_target"
          sed -i "s/^LATEST_IMAGE=.*/LATEST_IMAGE=$(cat "$STUB_TMP/upgrade_target")/" "$SRC/.env"
          if [ -e "$STUB_TMP/upgrade_error" ]; then
            echo "error|Failed to pull|$(date +%s%N)" >"$SRC/.upgrade-status"
            echo 'VA:started'
            return 0
          fi
          if [ -e "$STUB_TMP/upgrade_step" ]; then
            echo "$(cat "$STUB_TMP/upgrade_step")|Pulling Docker images|$(date +%s%N)" >"$SRC/.upgrade-status"
            echo 'VA:started'
            return 0
          fi
          echo "6|Upgrade complete|$(date +%s%N)" >"$SRC/.upgrade-status"
          [ -e "$STUB_TMP/upgrade_polls" ] || echo 2 >"$STUB_TMP/upgrade_polls"
          echo 'VA:started'
          ;;
      esac
      return 0
    fi
    if [ "${1:-}" = inspect ] && [ "${*: -1}" = coolify-proxy ]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      [ -e "$STUB_TMP/proxy_running" ] && echo true || echo false
      return 0
    fi
    if [ "${1:-}" = compose ] && [ "${3:-}" = "$(p /data/coolify/proxy/docker-compose.yml)" ] && [ "${4:-}" = pull ]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      echo pull-proxy >>"$STUB_TMP/coolify.log"
      [ ! -e "$STUB_TMP/pull_fail" ]
      return
    fi
    if [ "${1:-}" = compose ] && [[ "$*" == *"/opt/vps-apps-data/proxy/compose.yml "* ]] && [ "${*: -1}" = restart ]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      rm -f "$STUB_TMP/status_down_until_restart"
      return 0
    fi
    if [ "${1:-}" = compose ] && [[ "$*" == *"/opt/vps-apps-data/proxy/compose.yml "* ]] && [ "${*: -2}" = "up -d" ]; then
      echo "base-proxy-up mode=$(cat "$(p /var/lib/vps-apps/site-mode)" 2>/dev/null)" >>"$STUB_TMP/coolify.log"
    fi
    if [ "${1:-}" = rm ] && [ "${2:-}" = -f ] && [ "${3:-}" = coolify-proxy ]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      rm -f "$STUB_TMP/proxy_running"
      return 0
    fi
    if [ "${1:-}" = stop ] && [ "${2:-}" = coolify-proxy ]; then
      printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
      rm -f "$STUB_TMP/proxy_running"
      return 0
    fi
    command docker "$@"
  }
}

# installed: app_prepare and app_up_setup done, Coolify answering on loopback. The CDN's stable
# channel names the pinned release unless the test set it already.
installed() {
  stub_curl
  stub_docker
  [ -e "$STUB_TMP/versions_json" ] || stable 4.7.10
  app_prepare
  app_up_setup
}

# a_proxy: the base proxy's files, as base_proxy leaves them.
a_proxy() {
  mkdir -p "$(p /opt/vps-apps-data/proxy)"
  : >"$(p /opt/vps-apps-data/proxy/.env)"
  : >"$(p /opt/vps-apps-data/proxy/compose.yml)"
}

# --- the pinned release and its installer ------------------------------------------------------

@test "Coolify is pinned to 4.7.10 and its installer to that release's tag and sha256, never piped into a shell" {
  # The constants as the app ships them, not the test's fake installer.
  ( . "$APP_DIR/app.sh"
    [ "$VA_COOLIFY_VERSION" = 4.7.10 ]
    [ "$VA_COOLIFY_INSTALLER_URL" = https://raw.githubusercontent.com/coollabsio/coolify/v4.7.10/scripts/install.sh ]
    [ "$VA_COOLIFY_INSTALLER_SHA256" = e882a112d2273794fc25672737ccc1ee8a52079e6a864b503593ca7214324b3a ] )
  refute_grep -qE 'curl[^|]*\|[[:space:]]*(ba)?sh' "$APP_DIR/app.sh"
  refute_grep -qE 'coolify:(latest|nightly|.*-beta)' "$APP_DIR/app.sh" "$APP_DIR/compose.yml"
}

@test "app_prepare downloads the installer, keeps it 0600 only when its sha256 matches, and does not fetch it again" {
  stub_curl
  app_prepare
  cmp "$DATA/coolify-install.sh" "$INSTALLER_BODY"
  [ "$(stat -c %a "$DATA/coolify-install.sh")" = 600 ]
  [ "$(grep -c "^$VA_COOLIFY_INSTALLER_URL\$" "$CURL_ARGV")" -eq 1 ]
  app_prepare
  [ "$(grep -c "^$VA_COOLIFY_INSTALLER_URL\$" "$CURL_ARGV")" -eq 1 ]
}

@test "an installer that does not match its sha256 fails app_prepare and leaves nothing to run" {
  stub_curl
  : >"$STUB_TMP/installer_other"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/coolify-install.sh" ]
  [ -z "$(find "$DATA" -name '.installer.*')" ]
  grep -q 'does not have the pinned sha256' "$(p /var/log/vps-apps-install.log)"
  rm "$STUB_TMP/installer_other"
  : >"$STUB_TMP/download_fail"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/coolify-install.sh" ]
}

# --- Docker's address pools -------------------------------------------------------------------

POOLS='[{"base":"172.16.0.0/12","size":24},{"base":"192.168.0.0/16","size":24}]'

@test "app_prepare gives Docker address pools in the private ranges Coolify's key accepts, before Coolify, once" {
  stub_curl
  sed 's/-A DOCKER-USER -i eth0/-A DOCKER-USER -i ens3/' "$(p /etc/vps-apps/docker-user.v4)" >"$(p /etc/vps-apps/docker-user.v6)"
  app_prepare
  dj="$(p /etc/docker/daemon.json)"
  jq -e --argjson p "$POOLS" '."default-address-pools" == $p' "$dj"
  # The rest of the base settings stays.
  jq -e '."live-restore" == true and ."firewall-backend" == "iptables" and ."log-opts"."max-size" == "10m"' "$dj"
  [ "$(stat -c %a "$dj")" = 644 ]
  [ "$(grep -cx 'restart docker' "$STUB_TMP/systemctl.log")" -eq 1 ]
  # The firewall's drop rule is checked once Docker is back, on both layers.
  grep -qx 'iptables -w -C DOCKER-USER -i eth0 -j DROP' "$STUB_TMP/fw.log"
  grep -qx 'ip6tables -w -C DOCKER-USER -i ens3 -j DROP' "$STUB_TMP/fw.log"
  grep -q "coolify: Docker's address pools set" "$(p /var/log/vps-apps-install.log)"
  # Every range Docker can give a network is one Coolify's SSH key accepts.
  grep -qF '172.16.0.0/12' <<<"$VA_COOLIFY_SSH_OPTS"
  grep -qF '192.168.0.0/16' <<<"$VA_COOLIFY_SSH_OPTS"
  app_prepare
  [ "$(grep -cx 'restart docker' "$STUB_TMP/systemctl.log")" -eq 1 ]
}

@test "app_prepare leaves Docker alone when it has address pools already, or once Coolify is installed" {
  stub_curl
  dj="$(p /etc/docker/daemon.json)"
  jq '. + {"default-address-pools": [{"base": "10.10.0.0/16", "size": 24}]}' "$ROOT_DIR/base/files/daemon.json" >"$dj"
  cp "$dj" "$BATS_TEST_TMPDIR/theirs"
  app_prepare
  cmp "$dj" "$BATS_TEST_TMPDIR/theirs"
  cp "$ROOT_DIR/base/files/daemon.json" "$dj"
  mkdir -p "$SRC"
  app_prepare
  cmp "$dj" "$ROOT_DIR/base/files/daemon.json"
  refute_grep -q 'restart docker' "$STUB_TMP/systemctl.log"
}

@test "app_prepare puts the firewall rules back when Docker's restart dropped them, and fails when they stay away" {
  stub_curl
  iptables() {
    printf 'iptables %s\n' "$*" >>"$STUB_TMP/fw.log"
    [[ " $* " != *" -C "* ]] || [ -e "$STUB_TMP/rules_back" ]
  }
  systemctl() {
    printf '%s\n' "$*" >>"$STUB_TMP/systemctl.log"
    if [ "$*" = "restart vps-apps-docker-user.service" ] && [ ! -e "$STUB_TMP/rules_stay_away" ]; then
      : >"$STUB_TMP/rules_back"
    fi
  }
  : >"$STUB_TMP/rules_stay_away"
  run app_prepare
  [ "$status" -ne 0 ]
  grep -q "coolify: the firewall's DOCKER-USER rules are not back after Docker's restart" "$(p /var/log/vps-apps-install.log)"
  [ ! -e "$DATA/coolify-install.sh" ]
  rm "$STUB_TMP/rules_stay_away"
  cp "$ROOT_DIR/base/files/daemon.json" "$(p /etc/docker/daemon.json)"
  app_prepare
  grep -qx 'restart vps-apps-docker-user.service' "$STUB_TMP/systemctl.log"
}

@test "app_prepare fails, changing nothing, on a daemon.json it cannot read, and when the base proxy does not serve after the restart" {
  stub_curl
  dj="$(p /etc/docker/daemon.json)"
  echo '{ not json' >"$dj"
  run app_prepare
  [ "$status" -ne 0 ]
  [ "$(cat "$dj")" = '{ not json' ]
  refute_grep -q 'restart docker' "$STUB_TMP/systemctl.log"
  cp "$ROOT_DIR/base/files/daemon.json" "$dj"
  : >"$STUB_TMP/status_down"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/coolify-install.sh" ]
  grep -q "coolify: the base proxy does not serve after Docker's restart" "$(p /var/log/vps-apps-install.log)"
}

# restarts: how many times Docker was restarted.
restarts() {
  grep -cx 'restart docker' "$STUB_TMP/systemctl.log" 2>/dev/null || true
}

@test "a second app_prepare redoes Docker's restart and its checks when the first stopped after setting the pools" {
  stub_curl
  stub_docker
  a_proxy
  dj="$(p /etc/docker/daemon.json)"
  # 1. Docker's restart itself fails.
  systemctl() {
    printf '%s\n' "$*" >>"$STUB_TMP/systemctl.log"
    [ "$*" != "restart docker" ] || [ ! -e "$STUB_TMP/docker_restart_fails" ]
  }
  : >"$STUB_TMP/docker_restart_fails"
  run app_prepare
  [ "$status" -ne 0 ]
  jq -e 'has("default-address-pools")' "$dj"
  [ -e "$DATA/.pools-restart-needed" ]
  rm "$STUB_TMP/docker_restart_fails"
  : >"$STUB_TMP/fw.log"
  app_prepare
  [ "$(restarts)" -eq 2 ]
  grep -qx 'iptables -w -C DOCKER-USER -i eth0 -j DROP' "$STUB_TMP/fw.log"
  [ ! -e "$DATA/.pools-restart-needed" ]
  # Done: a third run restarts nothing.
  app_prepare
  [ "$(restarts)" -eq 2 ]
}

@test "a second app_prepare redoes Docker's restart when the firewall rules or the base proxy did not come back the first time" {
  stub_curl
  stub_docker
  a_proxy
  # 2. The DOCKER-USER rules are not back.
  : >"$STUB_TMP/fail_iptables_C"
  run app_prepare
  [ "$status" -ne 0 ]
  [ -e "$DATA/.pools-restart-needed" ]
  rm "$STUB_TMP/fail_iptables_C"
  app_prepare
  [ "$(restarts)" -eq 2 ]
  [ ! -e "$DATA/.pools-restart-needed" ]
  # 3. The base proxy does not serve.
  cp "$ROOT_DIR/base/files/daemon.json" "$(p /etc/docker/daemon.json)"
  : >"$STUB_TMP/status_down"
  run app_prepare
  [ "$status" -ne 0 ]
  [ "$(restarts)" -eq 3 ]
  [ -e "$DATA/.pools-restart-needed" ]
  rm "$STUB_TMP/status_down"
  : >"$STUB_TMP/fw.log"
  app_prepare
  [ "$(restarts)" -eq 4 ]
  grep -qx 'iptables -w -C DOCKER-USER -i eth0 -j DROP' "$STUB_TMP/fw.log"
  [ ! -e "$DATA/.pools-restart-needed" ]
}

@test "a retry that finds the marker but no pools in daemon.json (stopped before it was written) writes them, then restarts and checks" {
  stub_curl
  stub_docker
  a_proxy
  dj="$(p /etc/docker/daemon.json)"
  # The first attempt wrote the marker and stopped before daemon.json: no pools there.
  mkdir -p "$DATA"
  : >"$DATA/.pools-restart-needed"
  systemctl() {
    printf '%s\n' "$*" >>"$STUB_TMP/systemctl.log"
    if [ "$*" = "restart docker" ]; then
      jq -e 'has("default-address-pools")' "$(p /etc/docker/daemon.json)" >/dev/null && : >"$STUB_TMP/pools_at_restart"
      [ -e "$DATA/.pools-restart-needed" ] && : >"$STUB_TMP/marker_at_restart"
    fi
    return 0
  }
  app_prepare
  jq -e --argjson p "$POOLS" '."default-address-pools" == $p' "$dj"
  jq -e '."live-restore" == true' "$dj"
  [ -e "$STUB_TMP/pools_at_restart" ]
  [ -e "$STUB_TMP/marker_at_restart" ]
  [ "$(restarts)" -eq 1 ]
  grep -qx 'iptables -w -C DOCKER-USER -i eth0 -j DROP' "$STUB_TMP/fw.log"
  [ ! -e "$DATA/.pools-restart-needed" ]
  # A marker with no pools is redone even once Coolify exists.
  cp "$ROOT_DIR/base/files/daemon.json" "$dj"
  mkdir -p "$SRC"
  : >"$DATA/.pools-restart-needed"
  app_prepare
  jq -e --argjson p "$POOLS" '."default-address-pools" == $p' "$dj"
  [ "$(restarts)" -eq 2 ]
  [ ! -e "$DATA/.pools-restart-needed" ]
}

@test "app_prepare needs the firewall's IPv4 DOCKER-USER file, and the IPv6 one only when it exists" {
  stub_curl
  rm "$(p /etc/vps-apps/docker-user.v4)"
  run app_prepare
  [ "$status" -ne 0 ]
  grep -q "coolify: the firewall's DOCKER-USER rules are not back after Docker's restart" "$(p /var/log/vps-apps-install.log)"
  [ -e "$DATA/.pools-restart-needed" ]
}

@test "app_prepare sets the pools in an empty daemon.json, and refuses one that is not a single JSON object" {
  stub_curl
  dj="$(p /etc/docker/daemon.json)"
  printf ' \n\t\n' >"$dj"
  app_prepare
  jq -e --argjson p "$POOLS" '. == {"default-address-pools": $p}' "$dj"
  rm -rf "$DATA" && : >"$STUB_TMP/systemctl.log"
  for body in '[]' '"x"' '1' 'null' '{} {}'; do
    printf '%s\n' "$body" >"$dj"
    run app_prepare
    [ "$status" -ne 0 ]
    [ "$(cat "$dj")" = "$body" ]
  done
  grep -q "is not a JSON object" "$(p /var/log/vps-apps-install.log)"
  refute_grep -q 'restart docker' "$STUB_TMP/systemctl.log"
}

@test "app_prepare restarts the base proxy once when it does not serve after Docker's restart" {
  stub_curl
  stub_docker
  a_proxy
  : >"$STUB_TMP/status_down_until_restart"
  app_prepare
  grep -qE 'proxy/compose\.yml --env-file .*/proxy/\.env restart$' "$STUB_TMP/docker.log"
  [ -e "$DATA/coolify-install.sh" ]
}

@test "rc update writes the status server's Caddyfile and the Traefik route again, and restarts the status server only when its Caddyfile changed" {
  installed
  : >"$STUB_TMP/docker.log"
  echo '# old' >"$DATA/status/Caddyfile"
  echo '# old' >"$DYN/vps-apps-status.yaml"
  ino="$(stat -c %i "$DATA/status/Caddyfile")"
  app_update_config
  cmp "$DATA/status/Caddyfile" "$APP_DIR/status.Caddyfile"
  cmp "$DYN/vps-apps-status.yaml" "$APP_DIR/traefik-status.yaml"
  # Written by a rename: a new file, not the old one changed in place.
  [ "$(stat -c %i "$DATA/status/Caddyfile")" != "$ino" ]
  grep -qE "^compose -f $APP_DIR/compose\.yml --env-file $DATA/\.env restart status$" "$STUB_TMP/docker.log"
  : >"$STUB_TMP/docker.log"
  app_update_config
  refute_grep -q 'restart' "$STUB_TMP/docker.log"
}

@test "rc update never restarts Docker" {
  coolify_runs 4.7.10
  mkdir -p "$DATA"
  stable 4.7.11
  app_update_host
  app_self_update
  app_update_check
  refute_grep -q docker "$STUB_TMP/systemctl.log"
  ! jq -e 'has("default-address-pools")' "$(p /etc/docker/daemon.json)"
}

@test "the .env is mode 600, carries the pinned status image and its ref, and a second run keeps it byte-identical" {
  stub_curl
  app_prepare
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  want="$(printf '%s' "caddy:2-alpine" | sha256sum | cut -d' ' -f1)"
  grep -qxF "STATUS_IMAGE=caddy@sha256:$want" "$DATA/.env"
  grep -qxF "STATUS_IMAGE_REF=caddy:2-alpine" "$DATA/.env"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/first"
  : >"$STUB_TMP/docker.log"
  app_prepare
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/first"
  refute_grep -q imagetools "$STUB_TMP/docker.log"
  cmp "$DATA/status/Caddyfile" "$APP_DIR/status.Caddyfile"
}

@test "the status image comes from its tag, never latest" {
  [ "$VA_COOLIFY_STATUS_IMAGE_REF" = caddy:2-alpine ]
  grep -qF 'image: ${STATUS_IMAGE:-caddy:2-alpine}' "$APP_DIR/compose.yml"
  refute_grep -q ':latest' "$APP_DIR/compose.yml" "$APP_DIR/app.sh"
}

@test "app_up_setup runs the checked installer with the stable version as root, with no root user values, then the status route and server" {
  # Root user values in the caller's environment do not reach the installer either.
  export ROOT_USER_PASSWORD=Leaked-123x ROOT_USER_EMAIL=leak@example.org
  stable 4.7.11
  installed
  # The version Coolify's stable channel names now, the one its compose files on the CDN are for.
  grep -qx 'args=4.7.11' "$STUB_TMP/installer.log"
  grep -qx 'https://cdn.coollabs.io/coolify/versions.json' "$CURL_ARGV"
  grep -qx 'user=root home=/root' "$STUB_TMP/installer.log"
  grep -qx 'rootpw= rootemail=' "$STUB_TMP/installer.log"
  grep -qx 'apt-get -o DPkg::Lock::Timeout=600 -y install wget git openssl' "$STUB_TMP/calls.log"
  cmp "$DYN/vps-apps-status.yaml" "$APP_DIR/traefik-status.yaml"
  grep -qE "^compose -f $APP_DIR/compose\.yml --env-file $DATA/\.env up -d$" "$STUB_TMP/docker.log"
}

# --- Coolify's SSH key ---------------------------------------------------------------------------

SSH_OPTS='from="127.0.0.0/8,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,fc00::/7",no-agent-forwarding,no-port-forwarding,no-X11-forwarding'

# keys: /root/.ssh/authorized_keys as Coolify's installer leaves it: the customer's key, Coolify's
# key (comment coolify), and a key Coolify rotated in earlier (it copies the old line's options);
# Coolify names that key as its localhost server's (STUB_TMP/localhost_key, read by the docker stub).
keys() {
  local d
  d="$(p /root/.ssh)"
  mkdir -p "$d"
  chmod 700 "$(p /root)" "$d"
  ssh-keygen -q -t ed25519 -N '' -C customer -f "$BATS_TEST_TMPDIR/customer"
  ssh-keygen -q -t ed25519 -N '' -C coolify -f "$BATS_TEST_TMPDIR/coolify"
  ssh-keygen -q -t ed25519 -N '' -C 'cpk:abc:uuid' -f "$BATS_TEST_TMPDIR/rotated"
  stub_docker
  echo "$BATS_TEST_TMPDIR/coolify" >"$STUB_TMP/localhost_key"
  {
    cat "$BATS_TEST_TMPDIR/customer.pub"
    cat "$BATS_TEST_TMPDIR/coolify.pub"
    printf '%s %s\n' "$SSH_OPTS" "$(cat "$BATS_TEST_TMPDIR/rotated.pub")"
  } >"$d/authorized_keys"
  chmod 600 "$d/authorized_keys"
}

@test "Coolify's SSH key is limited to private addresses with no forwarding, once, and the customer's keys are untouched" {
  keys
  ak="$(p /root/.ssh/authorized_keys)"
  installed
  [ "$(sed -n 1p "$ak")" = "$(cat "$BATS_TEST_TMPDIR/customer.pub")" ]
  [ "$(sed -n 2p "$ak")" = "$SSH_OPTS $(cat "$BATS_TEST_TMPDIR/coolify.pub")" ]
  [ "$(sed -n 3p "$ak")" = "$SSH_OPTS $(cat "$BATS_TEST_TMPDIR/rotated.pub")" ]
  [ "$(wc -l <"$ak")" -eq 3 ]
  [ "$(stat -c %a "$ak")" = 600 ]
  cp "$ak" "$BATS_TEST_TMPDIR/first"
  coolify_restrict_ssh_key
  app_update_host
  cmp "$ak" "$BATS_TEST_TMPDIR/first"
}

@test "rc update limits a Coolify key the installer added again, in the root@coolify form too, and other options are replaced" {
  keys
  ak="$(p /root/.ssh/authorized_keys)"
  key="$(cut -d' ' -f1,2 "$BATS_TEST_TMPDIR/coolify.pub")"
  printf '%s root@coolify\ncommand="/bin/true" %s coolify \n' "$key" "$key" >"$ak"
  app_update_host
  [ "$(sed -n 1p "$ak")" = "$SSH_OPTS $key root@coolify" ]
  [ "$(sed -n 2p "$ak")" = "$SSH_OPTS $key coolify " ]
  # No authorized_keys, or no Coolify key in it: nothing to do.
  rm "$ak"
  app_update_host
  [ ! -e "$ak" ]
}

@test "a customer key with no newline at the end is not joined to the key Coolify's installer appends" {
  for comment in customer ''; do
    rm -rf "$(p /root)" "$STUB_TMP/installer.log" "$DATA" "$SRC" "$STUB_TMP/coolify_up"
    mkdir -p "$(p /root/.ssh)"
    rm -f "$BATS_TEST_TMPDIR"/k "$BATS_TEST_TMPDIR"/k.pub "$BATS_TEST_TMPDIR"/c "$BATS_TEST_TMPDIR"/c.pub
    ssh-keygen -q -t ed25519 -N '' -C "$comment" -f "$BATS_TEST_TMPDIR/k"
    ssh-keygen -q -t ed25519 -N '' -C coolify -f "$BATS_TEST_TMPDIR/c"
    ak="$(p /root/.ssh/authorized_keys)"
    mine="$(cut -d' ' -f1-3 "$BATS_TEST_TMPDIR/k.pub" | sed 's/ *$//')"
    printf '%s' "$mine" >"$ak"
    chmod 600 "$ak"
    echo "$BATS_TEST_TMPDIR/c" >"$STUB_TMP/coolify_key"
    installed
    grep -qx 'args=4.7.10' "$STUB_TMP/installer.log"
    [ "$(sed -n 1p "$ak")" = "$mine" ]
    [ "$(sed -n 2p "$ak")" = "$SSH_OPTS $(cat "$BATS_TEST_TMPDIR/c.pub")" ]
    [ "$(wc -l <"$ak")" -eq 2 ]
  done
}

@test "a line that holds another key before Coolify's is refused loudly and the file is left as it is" {
  keys
  ak="$(p /root/.ssh/authorized_keys)"
  # The customer's key with a comment that ends in a space, and Coolify's key joined to it.
  printf '%s %s\n' "$(cat "$BATS_TEST_TMPDIR/customer.pub")" "$(cat "$BATS_TEST_TMPDIR/coolify.pub")" >"$ak"
  cp "$ak" "$BATS_TEST_TMPDIR/before"
  run coolify_restrict_ssh_key
  [ "$status" -ne 0 ]
  cmp "$ak" "$BATS_TEST_TMPDIR/before"
  grep -q "coolify: a line of $ak holds another key before Coolify's, it was not changed" "$(p /var/log/vps-apps-install.log)"
  [ -z "$(find "$(p /root/.ssh)" -name '.authorized_keys.*')" ]
}

@test "a commented-out Coolify line stays as it is, and a Coolify line with a trailing space is limited" {
  keys
  ak="$(p /root/.ssh/authorized_keys)"
  key="$(cut -d' ' -f1,2 "$BATS_TEST_TMPDIR/coolify.pub")"
  printf '# %s coolify\n  #%s root@coolify\n%s coolify \n' "$key" "$key" "$key" >"$ak"
  coolify_restrict_ssh_key
  [ "$(sed -n 1p "$ak")" = "# $key coolify" ]
  [ "$(sed -n 2p "$ak")" = "  #$key root@coolify" ]
  [ "$(sed -n 3p "$ak")" = "$SSH_OPTS $key coolify " ]
}

@test "a symlinked authorized_keys stays a symlink, its target is rewritten, and its mode is never widened" {
  keys
  d="$(p /root/.ssh)"
  mkdir -p "$(p /root/keys)"
  mv "$d/authorized_keys" "$(p /root/keys/ak)"
  ln -s ../keys/ak "$d/authorized_keys"
  chmod 640 "$(p /root/keys/ak)"
  coolify_restrict_ssh_key
  [ -L "$d/authorized_keys" ]
  [ "$(sed -n 2p "$(p /root/keys/ak)")" = "$SSH_OPTS $(cat "$BATS_TEST_TMPDIR/coolify.pub")" ]
  [ "$(stat -c %a "$(p /root/keys/ak)")" = 640 ]
  # A group- or world-writable file is not copied as such: it comes out without those bits.
  sed -i "s|^$SSH_OPTS ||" "$(p /root/keys/ak)"
  chmod 666 "$(p /root/keys/ak)"
  coolify_restrict_ssh_key
  [ "$(stat -c %a "$(p /root/keys/ak)")" = 644 ]
}

@test "a symlinked authorized_keys keeps its target's owner and group, and its mode" {
  keys
  d="$(p /root/.ssh)"
  mkdir -p "$(p /home/ops/.ssh)"
  mv "$d/authorized_keys" "$(p /home/ops/.ssh/authorized_keys)"
  ln -s "$(p /home/ops/.ssh/authorized_keys)" "$d/authorized_keys"
  t="$(p /home/ops/.ssh/authorized_keys)"
  chmod 640 "$t"
  # A group of ours other than our primary one stands in for the owner's group (only root can give a
  # file to another user); when there is none, the chown call itself is what the test checks.
  g="$(id -G | tr ' ' '\n' | grep -vx "$(id -g)" | head -n 1 || true)"
  [ -z "$g" ] || chgrp "$g" "$t"
  owner="$(stat -c %u:%g "$t")"
  chown() {
    printf '%s\n' "$*" >>"$STUB_TMP/chown.log"
    command chown "$@"
  }
  coolify_restrict_ssh_key
  [ -L "$d/authorized_keys" ]
  [ "$(sed -n 2p "$t")" = "$SSH_OPTS $(cat "$BATS_TEST_TMPDIR/coolify.pub")" ]
  [ "$(stat -c %u:%g "$t")" = "$owner" ]
  [ "$(stat -c %a "$t")" = 640 ]
  grep -qE "^$owner $(p /home/ops/.ssh)/\.authorized_keys\." "$STUB_TMP/chown.log"
}

# a_customer_key <name> <comment>: a key pair of the customer's in BATS_TEST_TMPDIR.
a_customer_key() {
  rm -f "$BATS_TEST_TMPDIR/$1" "$BATS_TEST_TMPDIR/$1.pub"
  ssh-keygen -q -t ed25519 -N '' -C "$2" -f "$BATS_TEST_TMPDIR/$1"
}

# limited_lines <file>: how many lines carry the options Coolify's key gets.
limited_lines() {
  grep -cF "$SSH_OPTS " "$1" || true
}

@test "customer keys whose comment is coolify or root@coolify survive Coolify's installer in their place, and only Coolify's own key is limited" {
  mkdir -p "$(p /root/.ssh)"
  a_customer_key k1 coolify
  a_customer_key k2 root@coolify
  a_customer_key k3 laptop
  a_customer_key c coolify
  ak="$(p /root/.ssh/authorized_keys)"
  {
    cat "$BATS_TEST_TMPDIR/k3.pub"
    cat "$BATS_TEST_TMPDIR/k1.pub"
    printf 'no-pty %s\n' "$(cat "$BATS_TEST_TMPDIR/k2.pub")"
  } >"$ak"
  chmod 600 "$ak"
  cp "$ak" "$BATS_TEST_TMPDIR/before"
  echo "$BATS_TEST_TMPDIR/c" >"$STUB_TMP/coolify_key"
  installed
  # The customer's three lines, byte for byte and in their order, then Coolify's key, limited.
  [ "$(head -n 3 "$ak")" = "$(cat "$BATS_TEST_TMPDIR/before")" ]
  [ "$(sed -n 4p "$ak")" = "$SSH_OPTS $(cat "$BATS_TEST_TMPDIR/c.pub")" ]
  [ "$(wc -l <"$ak")" -eq 4 ]
  [ "$(limited_lines "$ak")" -eq 1 ]
  [ "$(stat -c %a "$ak")" = 600 ]
  grep -q "coolify: Coolify's installer removed 2 of the lines in $ak, they are back" "$(p /var/log/vps-apps-install.log)"
  [ -z "$(find "$DATA" -name '.authorized_keys*')" ]
}

@test "rc update leaves alone a customer key whose comment is coolify, added after the install" {
  mkdir -p "$(p /root/.ssh)"
  a_customer_key c coolify
  echo "$BATS_TEST_TMPDIR/c" >"$STUB_TMP/coolify_key"
  installed
  ak="$(p /root/.ssh/authorized_keys)"
  a_customer_key k1 coolify
  a_customer_key k2 root@coolify
  cat "$BATS_TEST_TMPDIR/k1.pub" "$BATS_TEST_TMPDIR/k2.pub" >>"$ak"
  cp "$ak" "$BATS_TEST_TMPDIR/before"
  app_update_host
  cmp "$ak" "$BATS_TEST_TMPDIR/before"
  [ "$(limited_lines "$ak")" -eq 1 ]
  [ "$(sed -n 1p "$ak")" = "$SSH_OPTS $(cat "$BATS_TEST_TMPDIR/c.pub")" ]
}

@test "the customer's lines come back when Coolify's installer fails after its sed, and from an earlier attempt's copy" {
  mkdir -p "$(p /root/.ssh)"
  a_customer_key k1 coolify
  a_customer_key c coolify
  ak="$(p /root/.ssh/authorized_keys)"
  cat "$BATS_TEST_TMPDIR/k1.pub" >"$ak"
  chmod 600 "$ak"
  echo "$BATS_TEST_TMPDIR/c" >"$STUB_TMP/coolify_key"
  echo 1 >"$STUB_TMP/installer_rc"
  stub_curl
  stub_docker
  stable 4.7.10
  app_prepare
  run app_up_setup
  [ "$status" -ne 0 ]
  [ "$(sed -n 1p "$ak")" = "$(cat "$BATS_TEST_TMPDIR/k1.pub")" ]
  # An attempt stopped between Coolify's installer and the restore: the next attempt, with Coolify
  # already up, puts the lines back from the copy the first one took before the installer.
  rm "$STUB_TMP/installer_rc"
  mkdir -p "$DATA"
  cp "$ak" "$DATA/.authorized_keys.before"
  cat "$BATS_TEST_TMPDIR/c.pub" >"$ak"
  : >"$STUB_TMP/coolify_up"
  app_up_setup
  [ "$(sed -n 1p "$ak")" = "$(cat "$BATS_TEST_TMPDIR/k1.pub")" ]
  [ "$(sed -n 2p "$ak")" = "$SSH_OPTS $(cat "$BATS_TEST_TMPDIR/c.pub")" ]
  [ ! -e "$DATA/.authorized_keys.before" ]
}

@test "the install fails when Coolify's own key cannot be read, and rc update without that key changes nothing" {
  keys
  ak="$(p /root/.ssh/authorized_keys)"
  : >"$STUB_TMP/no_localhost_key"
  cp "$ak" "$BATS_TEST_TMPDIR/before"
  run coolify_restrict_ssh_key
  [ "$status" -ne 0 ]
  grep -q "coolify: cannot read Coolify's SSH key" "$(p /var/log/vps-apps-install.log)"
  app_update_host
  cmp "$ak" "$BATS_TEST_TMPDIR/before"
}

@test "once limited, Coolify's key does not count as the customer's key for turning password login off" {
  # shellcheck source=../base/70-ssh.sh
  . "$ROOT_DIR/base/70-ssh.sh"
  keys
  ak="$(p /root/.ssh/authorized_keys)"
  # Coolify's key alone, as on a server created without a key of the customer's.
  sed -i '1d;3d' "$ak"
  ssh_usable_key "$ak"
  coolify_restrict_ssh_key
  run ssh_usable_key "$ak"
  [ "$status" -ne 0 ]
}

@test "app_up_setup refuses an installer that changed, and does not run Coolify's installer again once it answers" {
  stub_curl
  stub_docker
  stable 4.7.10
  app_prepare
  echo '# changed' >>"$DATA/coolify-install.sh"
  run app_up_setup
  [ "$status" -ne 0 ]
  [ ! -e "$STUB_TMP/installer.log" ]
  cp "$INSTALLER_BODY" "$DATA/coolify-install.sh"
  app_up_setup
  [ "$(grep -c '^args=' "$STUB_TMP/installer.log")" -eq 1 ]
  app_up_setup
  [ "$(grep -c '^args=' "$STUB_TMP/installer.log")" -eq 1 ]
}

@test "app_up_setup refuses a stable version older than the pinned release, or one it cannot read, and runs nothing" {
  stub_curl
  stub_docker
  stable 4.7.10
  app_prepare
  for v in 4.7.9 4.6.99 not-a-version 4.8.0-rc.1; do
    stable "$v"
    run app_up_setup
    [ "$status" -ne 0 ]
    [ ! -e "$STUB_TMP/installer.log" ]
  done
  grep -q "coolify: Coolify's stable channel names 4.7.9, older than 4.7.10: not installed" "$(p /var/log/vps-apps-install.log)"
  rm "$STUB_TMP/versions_json"
  run app_up_setup
  [ "$status" -ne 0 ]
  [ ! -e "$STUB_TMP/installer.log" ]
  grep -q "coolify: cannot read the stable version from https://cdn.coollabs.io/coolify/versions.json" "$(p /var/log/vps-apps-install.log)"
  # The older key, as an older versions.json lays it out.
  printf '{"coolify":{"v4":{"version":"4.7.12"}}}' >"$STUB_TMP/versions_json"
  app_up_setup
  grep -qx 'args=4.7.12' "$STUB_TMP/installer.log"
}

@test "a failed installer fails app_up_setup and starts nothing" {
  stub_curl
  stub_docker
  stable 4.7.10
  app_prepare
  echo 1 >"$STUB_TMP/installer_rc"
  rm -f "$STUB_TMP/coolify_up"
  run app_up_setup
  [ "$status" -ne 0 ]
  refute_grep -q ' up -d$' "$STUB_TMP/docker.log"
}

@test "the status server publishes nothing, joins Coolify's network by its alias, carries no caddy label and runs locked down" {
  need_real_docker
  stub_curl
  app_prepare
  docker="$(real_docker)"
  cfg="$("$docker" compose -f "$APP_DIR/compose.yml" --env-file "$DATA/.env" config --format json)"
  [ "$(jq '[.services[] | .ports // [] | length] | add' <<<"$cfg")" -eq 0 ]
  [ "$(jq -r '.services.status.networks.coolify.aliases[0]' <<<"$cfg")" = vps-apps-status ]
  [ "$(jq -r '.networks.coolify.external' <<<"$cfg")" = true ]
  [ "$(jq '[.services[] | .labels // {} | keys[] | select(startswith("caddy"))] | length' <<<"$cfg")" -eq 0 ]
  [ "$(jq -r '.services.status.read_only' <<<"$cfg")" = true ]
  [ "$(jq -r '.services.status.user' <<<"$cfg")" = 65534:65534 ]
  [ "$(jq -r '.services.status.cap_drop[0]' <<<"$cfg")" = ALL ]
  [ "$(jq -r '[.services.status.volumes[] | select(.target == "/srv/public")][0].read_only' <<<"$cfg")" = true ]
  # The Caddyfile comes through its directory, so a new one written by a rename is the one the
  # container sees.
  [ "$(jq -r '[.services.status.volumes[] | select(.target == "/etc/caddy")][0].source' <<<"$cfg")" = /opt/vps-apps-data/coolify/status ]
  [ "$(jq -r '[.services.status.volumes[] | select(.target == "/etc/caddy")][0].read_only' <<<"$cfg")" = true ]
  [ "$(jq '[.services.status.volumes[] | select(.target == "/etc/caddy/Caddyfile")] | length' <<<"$cfg")" -eq 0 ]
}

@test "the Traefik route sends only the two status paths on port 80 to the status server, ahead of every other route" {
  grep -qF 'rule: "Path(`/.well-known/app-status`) || Path(`/.well-known/rarecloud-app-status`)"' "$APP_DIR/traefik-status.yaml"
  grep -qF -- '- http' "$APP_DIR/traefik-status.yaml"
  refute_grep -q -- '- https' "$APP_DIR/traefik-status.yaml"
  grep -qF 'url: "http://vps-apps-status:8080"' "$APP_DIR/traefik-status.yaml"
  grep -qE '^      priority: [0-9]{6,}$' "$APP_DIR/traefik-status.yaml"
  # The status server reads the old name first, as the base proxy does.
  grep -qF 'try_files /.well-known/rarecloud-app-status /.well-known/app-status' "$APP_DIR/status.Caddyfile"
}

@test "the status server's Caddyfile is valid for Caddy" {
  need_real_docker
  docker="$(real_docker)"
  "$docker" run --rm -v "$APP_DIR/status.Caddyfile:/etc/caddy/Caddyfile:ro" caddy:2-alpine \
    caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
}

# --- the root user ------------------------------------------------------------------------------

@test "app_create_admin makes the root user with Coolify's seeder, the password only in that exec's environment" {
  installed
  app_create_admin "$PWF"
  [ "$(cat "$STUB_TMP/root_email")" = owner@example.org ]
  cmp "$STUB_TMP/root_pw" "$PWF"
  grep -qx 'exec -e ROOT_USER_EMAIL -e ROOT_USER_PASSWORD coolify php artisan db:seed --class=RootUserSeeder --force' "$STUB_TMP/docker.log"
  # The password is in no docker or curl argument, no log, and nowhere under the data dirs.
  refute_grep -qF 'Secret-123x' "$STUB_TMP/docker.log" "$CURL_ARGV" "$(p /var/log/vps-apps-install.log)"
  refute_grep -rqF 'Secret-123x' "$DATA" "$(p /data)"
  # Sign-up off, then a login with the same password.
  [ "$(grep -v '^seed' "$STUB_TMP/coolify.log" | paste -sd ' ' -)" = "settings login-ok" ]
  grep -qxF "password@$PWF" "$CURL_ARGV"
  [ ! -e "$(p /root/vps-apps-credentials.txt)" ]
  [ -z "$(find "$DATA" -name '.admin-pw.*' -o -name '.jar.*')" ]
}

@test "the sign-up and auto-update settings are written through Coolify's instance settings" {
  grep -qF '"is_registration_enabled" => false, "is_auto_update_enabled" => true' "$APP_DIR/app.sh"
}

@test "a retry with the account already made passes only when the password logs in" {
  installed
  app_create_admin "$PWF"
  app_create_admin "$PWF"
  printf '%s' 'Other-456y' >"$BATS_TEST_TMPDIR/other"
  run app_create_admin "$BATS_TEST_TMPDIR/other"
  [ "$status" -ne 0 ]
  grep -q 'does not log in with the password' "$(p /var/log/vps-apps-install.log)"
}

@test "coolify_password_ok follows Coolify's rule on the exact bytes" {
  ok() { printf '%s' "$1" >"$BATS_TEST_TMPDIR/pw"; coolify_password_ok "$BATS_TEST_TMPDIR/pw"; }
  ok 'Secret-123x'
  ok 'Abcdef1!'
  ok 'Abc def 12'
  ok "$(printf 'Aa1-%.0s' $(seq 18))"
  run ok 'Abcde1!'
  [ "$status" -ne 0 ]
  run ok 'Secret123x'
  [ "$status" -ne 0 ]
  run ok 'secret-123x'
  [ "$status" -ne 0 ]
  run ok 'SECRET-123X'
  [ "$status" -ne 0 ]
  run ok 'Secret-abcx'
  [ "$status" -ne 0 ]
  run ok "$(printf 'Aa1-%.0s' $(seq 19))"
  [ "$status" -ne 0 ]
  run ok '"Secret-123x"'
  [ "$status" -ne 0 ]
  run ok "'Secret-123x'"
  [ "$status" -ne 0 ]
  run ok $'Secret-123x\n'
  [ "$status" -ne 0 ]
  run ok 'Sécret-123x'
  [ "$status" -ne 0 ]
}

@test "a password that breaks the rule is replaced by a generated one, saved 0600 with the email, and reused on a retry" {
  installed
  printf '%s' 'weakpassword' >"$PWF"
  app_create_admin "$PWF"
  cred="$(p /root/vps-apps-credentials.txt)"
  [ "$(stat -c %a "$cred")" = 600 ]
  grep -qx 'Email: owner@example.org' "$cred"
  gen="$(sed -n 's/^Password: //p' "$cred")"
  [[ "$gen" =~ ^Rc9-[0-9a-f]{32}$ ]]
  [ "$(cat "$STUB_TMP/root_pw")" = "$gen" ]
  app_create_admin "$PWF"
  [ "$(sed -n 's/^Password: //p' "$cred")" = "$gen" ]
  refute_grep -qF "$gen" "$(p /var/log/vps-apps-install.log)" "$STUB_TMP/docker.log" "$CURL_ARGV"
}

@test "a password Coolify itself refuses (a known breach) is replaced by a generated one" {
  installed
  cp "$PWF" "$STUB_TMP/refused_pw"
  app_create_admin "$PWF"
  gen="$(sed -n 's/^Password: //p' "$(p /root/vps-apps-credentials.txt)")"
  [ "$(cat "$STUB_TMP/root_pw")" = "$gen" ]
  grep -q 'Coolify refused the root user: The given password has appeared in a data leak' "$(p /var/log/vps-apps-install.log)"
  grep -q 'Coolify refused the chosen password, using a generated one' "$(p /var/log/vps-apps-install.log)"
}

@test "app_create_admin fails when sign-up cannot be turned off" {
  installed
  : >"$STUB_TMP/settings_fail"
  run app_create_admin "$PWF"
  [ "$status" -ne 0 ]
}

# --- exposure -----------------------------------------------------------------------------------

@test "app_expose refuses while there is no root user, another account, or another email, and changes nothing" {
  installed
  a_proxy
  run app_expose
  [ "$status" -ne 0 ]
  app_create_admin "$PWF"
  COOLIFY_USERS=2 run app_expose
  [ "$status" -ne 0 ]
  VA_ADMIN_EMAIL=someone@example.org run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  refute_grep -q fqdn "$STUB_TMP/coolify.log"
  refute_grep -q start-proxy "$STUB_TMP/coolify.log"
  refute_grep -q 'proxy/compose.yml' "$STUB_TMP/docker.log"
}

@test "app_expose refuses while sign-up is on, by the setting or by the registration page" {
  installed
  a_proxy
  app_create_admin "$PWF"
  # The setting on.
  : >"$STUB_TMP/signup_open"
  run app_expose
  [ "$status" -ne 0 ]
  rm "$STUB_TMP/signup_open"
  # The setting says off, but the registration page still shows its form.
  : >"$STUB_TMP/register_page_open"
  run app_expose
  [ "$status" -ne 0 ]
  grep -q 'refusing to expose, sign-up is not refused' "$(p /var/log/vps-apps-install.log)"
  [ ! -e "$DATA/exposed" ]
  refute_grep -q fqdn "$STUB_TMP/coolify.log"
}

@test "app_expose refuses when the password does not log in" {
  installed
  a_proxy
  app_create_admin "$PWF"
  printf '%s' 'Other-456y' >"$STUB_TMP/root_pw"
  VA_PASSWORD_FILE="$PWF" run app_expose
  [ "$status" -ne 0 ]
  grep -q 'does not log in with the password' "$(p /var/log/vps-apps-install.log)"
  refute_grep -q fqdn "$STUB_TMP/coolify.log"
}

@test "app_expose sets the instance domain, then hands 80 and 443 from the base proxy to Coolify's Traefik" {
  installed
  a_proxy
  app_create_admin "$PWF"
  # Coolify's own proxy start from its first boot is still running for two more reads, and its proxy
  # file is there to pull.
  echo 2 >"$STUB_TMP/proxy_busy"
  mkdir -p "$(p /data/coolify/proxy)"
  : >"$(p /data/coolify/proxy/docker-compose.yml)"
  : >"$STUB_TMP/docker.log"
  : >"$STUB_TMP/coolify.log"
  VA_PASSWORD_FILE="$PWF" app_expose
  [ -e "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = app ]
  grep -qF 'Host(`c.example.com`)' "$DYN/coolify.yaml"
  cmp "$DYN/vps-apps-status.yaml" "$APP_DIR/traefik-status.yaml"
  # The order: the domain first, Coolify's own proxy start over, the Traefik image pulled while the
  # base proxy still serves, the base proxy down, then Coolify's proxy.
  [ "$(grep -E '^(fqdn|proxy-state|pull-proxy|start-proxy)$' "$STUB_TMP/coolify.log" | uniq | paste -sd ' ' -)" = "fqdn proxy-state pull-proxy start-proxy" ]
  [ "$(grep -c '^proxy-state$' "$STUB_TMP/coolify.log")" -eq 3 ]
  pull="$(grep -n 'docker-compose\.yml pull' "$STUB_TMP/docker.log" | cut -d: -f1)"
  down="$(grep -nE 'proxy/compose\.yml --env-file .*/proxy/\.env down$' "$STUB_TMP/docker.log" | cut -d: -f1)"
  start="$(grep -n '^tinker .*StartProxy' "$STUB_TMP/docker.log" | cut -d: -f1)"
  [ -n "$pull" ] && [ -n "$down" ] && [ -n "$start" ] && [ "$pull" -lt "$down" ] && [ "$down" -lt "$start" ]
  # The install's password file is used where it is, never copied.
  grep -qxF "password@$PWF" "$CURL_ARGV"
  # The proxy's volume (its certificates) is kept.
  refute_grep -q 'down -v' "$STUB_TMP/docker.log"
  [ -e "$STUB_TMP/proxy_running" ]
}

@test "app_expose with a generated password logs in with it, without the install's password file" {
  installed
  a_proxy
  printf '%s' 'weakpassword' >"$PWF"
  app_create_admin "$PWF"
  VA_PASSWORD_FILE="" app_expose
  [ -e "$DATA/exposed" ]
}

@test "a failed handover gives 80 and 443 back to the base proxy, never marked exposed, the failed page up first" {
  installed
  a_proxy
  app_create_admin "$PWF"
  : >"$STUB_TMP/coolify.log"
  : >"$STUB_TMP/proxy_fail"
  VA_PASSWORD_FILE="$PWF" run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = failed ]
  refute_grep -qx 'site mode: app' "$(p /var/log/vps-apps-install.log)"
  # Coolify's proxy stopped through Coolify, so its server check does not start it again, and the
  # base proxy comes back already showing the failed page.
  grep -qx stop-proxy "$STUB_TMP/coolify.log"
  [ -e "$STUB_TMP/force_stop" ]
  grep -qx 'base-proxy-up mode=failed' "$STUB_TMP/coolify.log"
  # The status not served after the handover counts as a failure too; when Coolify cannot stop its
  # proxy, the container is removed.
  rm "$STUB_TMP/proxy_fail"
  : >"$STUB_TMP/status_down"
  : >"$STUB_TMP/stop_proxy_fail"
  VA_PASSWORD_FILE="$PWF" run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  [ ! -e "$STUB_TMP/proxy_running" ]
  grep -qx 'rm -f coolify-proxy' "$STUB_TMP/docker.log"
  # A retry once it works exposes, and lets Coolify keep its proxy up again.
  rm "$STUB_TMP/status_down" "$STUB_TMP/stop_proxy_fail"
  : >"$STUB_TMP/force_stop"
  VA_PASSWORD_FILE="$PWF" app_expose
  [ -e "$DATA/exposed" ]
  [ ! -e "$STUB_TMP/force_stop" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = app ]
}

@test "app_expose leaves the base proxy up while Coolify's own proxy start never ends, or its image cannot be pulled" {
  installed
  a_proxy
  app_create_admin "$PWF"
  echo 1000000 >"$STUB_TMP/proxy_busy"
  : >"$STUB_TMP/docker.log"
  VA_COOLIFY_WAIT=1 VA_PASSWORD_FILE="$PWF" run app_expose
  [ "$status" -ne 0 ]
  grep -q "Coolify's own proxy start is still running" "$(p /var/log/vps-apps-install.log)"
  refute_grep -qE 'proxy/compose\.yml --env-file .*/proxy/\.env down$' "$STUB_TMP/docker.log"
  refute_grep -q '^tinker .*StartProxy' "$STUB_TMP/docker.log"
  rm "$STUB_TMP/proxy_busy"
  mkdir -p "$(p /data/coolify/proxy)"
  : >"$(p /data/coolify/proxy/docker-compose.yml)"
  : >"$STUB_TMP/pull_fail"
  VA_PASSWORD_FILE="$PWF" run app_expose
  [ "$status" -ne 0 ]
  refute_grep -qE 'proxy/compose\.yml --env-file .*/proxy/\.env down$' "$STUB_TMP/docker.log"
  [ ! -e "$DATA/exposed" ]
}

@test "a domain that cannot be set fails app_expose before the base proxy is touched" {
  installed
  a_proxy
  app_create_admin "$PWF"
  : >"$STUB_TMP/fqdn_fail"
  VA_PASSWORD_FILE="$PWF" run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$DATA/exposed" ]
  refute_grep -q 'proxy/compose.yml' "$STUB_TMP/docker.log"
  refute_grep -q start-proxy "$STUB_TMP/coolify.log"
}

@test "app_expose opens no port: Coolify's 8000, 6001, 6002 and Traefik's 8080 stay closed by the firewall" {
  installed
  a_proxy
  app_create_admin "$PWF"
  VA_PASSWORD_FILE="$PWF" app_expose
  [ ! -s "$(p /etc/vps-apps/open-ports)" ]
  # shellcheck source=../base/50-firewall.sh
  . "$ROOT_DIR/base/50-firewall.sh"
  : >"$BATS_TEST_TMPDIR/ports"
  rules="$(render_docker_user eth0 "$BATS_TEST_TMPDIR/ports")"
  for port in 8000 6001 6002 8080; do
    refute_grep -q -- "--ctorigdstport $port " <<<"$rules"
  done
  grep -qF -- '-A DOCKER-USER -i eth0 -j DROP' <<<"$rules"
  refute_grep -q 'firewall_apply\|open-ports' "$APP_DIR/app.sh"
}

# --- ready, domains, status, restart --------------------------------------------------------------

@test "app_ready_check needs the status on port 80 and the login page over HTTPS on the server's name" {
  stub_curl
  app_ready_check
  grep -qxF "c.example.com:443:127.0.0.1" "$CURL_ARGV"
  grep -qxF "https://c.example.com/login" "$CURL_ARGV"
  : >"$STUB_TMP/status_down"
  run app_ready_check
  [ "$status" -ne 0 ]
  rm "$STUB_TMP/status_down"
  : >"$STUB_TMP/https_down"
  run app_ready_check
  [ "$status" -ne 0 ]
  rm "$STUB_TMP/https_down"
  LOGIN_PAGE='<html>Coolify is starting</html>'
  run app_ready_check
  [ "$status" -ne 0 ]
}

@test "rc domain add is refused: domains are set in Coolify's dashboard" {
  run app_domain_check shop.example.com
  [ "$status" -eq 1 ]
  [[ "$output" == *"set domains in Coolify's dashboard"* ]]
  run app_domain_added shop.example.com
  [ "$status" -eq 1 ]
}

@test "coolify brings its own proxy, and no other app does" {
  app_own_proxy
  local app
  for app in docker n8n nextcloud forgejo wordpress uptimekuma grafana openwebui qdrant postgresql ghrunner glrunner; do
    (
      unset -f app_own_proxy
      # shellcheck source=/dev/null
      . "$ROOT_DIR/apps/$app/app.sh"
      ! declare -F app_own_proxy >/dev/null
    ) || { echo "$app defines app_own_proxy" >&2; return 1; }
  done
}

@test "app_status names the Coolify version that runs and the dashboard's current domain, and lists Coolify's containers" {
  coolify_runs 4.7.11
  echo https://dash.example.net >"$STUB_TMP/fqdn_now"
  run app_status
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "Coolify 4.7.11, its dashboard on https://dash.example.net" ]
  grep -qF 'ps -a --filter name=^coolify --format table {{.Names}}' "$STUB_TMP/docker.log"
  # While Coolify does not answer: the version its .env names, and the install's domain.
  printf 'APP_ID=x\nLATEST_IMAGE=4.7.12\n' >"$SRC/.env"
  : >"$STUB_TMP/tinker_down"
  run app_status
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "Coolify 4.7.12 (Coolify does not answer right now), its dashboard on https://c.example.com" ]
}

@test "app_restart_check needs Coolify's API, the status on port 80 and the login page on the dashboard's current domain, and no password" {
  coolify_runs 4.7.10
  unset VA_PASSWORD_FILE
  app_restart_check
  grep -qxF "c.example.com:443:127.0.0.1" "$CURL_ARGV"
  grep -qxF "https://c.example.com/login" "$CURL_ARGV"
  # A domain the customer set in Coolify's settings, over HTTPS or plain HTTP, on any port.
  echo https://dash.example.net/ >"$STUB_TMP/fqdn_now"
  app_restart_check
  grep -qxF "dash.example.net:443:127.0.0.1" "$CURL_ARGV"
  grep -qxF "https://dash.example.net/login" "$CURL_ARGV"
  echo http://dash.example.net:8081 >"$STUB_TMP/fqdn_now"
  app_restart_check
  grep -qxF "dash.example.net:8081:127.0.0.1" "$CURL_ARGV"
  grep -qxF "http://dash.example.net:8081/login" "$CURL_ARGV"
  # No domain, or one that cannot be read: the server's own name.
  : >"$CURL_ARGV"
  echo '' >"$STUB_TMP/fqdn_now"
  app_restart_check
  grep -qxF "https://c.example.com/login" "$CURL_ARGV"
  echo 'https://x.example.net; rm -rf /' >"$STUB_TMP/fqdn_now"
  : >"$CURL_ARGV"
  app_restart_check
  grep -qxF "https://c.example.com/login" "$CURL_ARGV"
  rm "$STUB_TMP/fqdn_now"
  # Each part missing fails it.
  rm "$STUB_TMP/coolify_up"
  run app_restart_check
  [ "$status" -ne 0 ]
  : >"$STUB_TMP/coolify_up"
  : >"$STUB_TMP/status_down"
  run app_restart_check
  [ "$status" -ne 0 ]
  rm "$STUB_TMP/status_down"
  : >"$STUB_TMP/https_down"
  run app_restart_check
  [ "$status" -ne 0 ]
  rm "$STUB_TMP/https_down"
  LOGIN_PAGE='<html>Coolify is starting</html>'
  run app_restart_check
  [ "$status" -ne 0 ]
}

@test "app_logs follows Coolify's app, one of Coolify's own containers by name, or a service of the status stack" {
  stub_docker
  mkdir -p "$DATA"
  : >"$DATA/.env"
  app_logs
  grep -qx 'logs --tail 200 -f coolify' "$STUB_TMP/docker.log"
  for c in coolify-db coolify-redis coolify-proxy coolify-sentinel; do
    app_logs "$c"
    grep -qx "logs --tail 200 -f $c" "$STUB_TMP/docker.log"
  done
  app_logs status
  grep -qE "^compose -f $APP_DIR/compose\.yml --env-file $DATA/\.env logs --tail 200 -f status$" "$STUB_TMP/docker.log"
  # Coolify's realtime server runs inside its app container since Coolify 4.4.
  : >"$STUB_TMP/docker.log"
  app_logs coolify-realtime || true
  refute_grep -qx 'logs --tail 200 -f coolify-realtime' "$STUB_TMP/docker.log"
}

@test "app_restart restarts Coolify's app and the status server, and says what keeps running" {
  run app_restart
  [ "$status" -eq 0 ]
  grep -qx 'restart coolify' "$STUB_TMP/docker.log"
  grep -qE "^compose -f $APP_DIR/compose\.yml --env-file $DATA/\.env restart$" "$STUB_TMP/docker.log"
  [[ "$output" == *"its proxy and the apps you deployed in it were not restarted"* ]]
}

# --- rc update ----------------------------------------------------------------------------------

# coolify_runs <version>: Coolify answering on loopback, running <version>, its .env naming it.
coolify_runs() {
  stub_curl
  stub_docker
  mkdir -p "$SRC"
  : >"$STUB_TMP/coolify_up"
  printf '%s' "$1" >"$STUB_TMP/running_version"
  printf 'APP_ID=x\nLATEST_IMAGE=%s\n' "$1" >"$SRC/.env"
}

# stable <version>: the CDN's versions.json, its stable channel at <version>, as it is laid out now.
stable() {
  printf '{"coolify":{"v4":{"version":"%s"}},"stable":{"coolify":{"version":"%s"}},"nightly":{"coolify":{"version":"9.9.9-nightly"}}}' \
    "$1" "$1" >"$STUB_TMP/versions_json"
}

@test "app_self_update runs Coolify's own upgrade and returns only once the new version runs, not when the .env says so" {
  coolify_runs 4.7.10
  stable 4.7.11
  run app_self_update
  [ "$status" -eq 0 ]
  [[ "$output" == *"updating from 4.7.10 to 4.7.11"* ]]
  grep -q '^tinker \\App\\Actions\\Server\\UpdateCoolify::run(true)' "$STUB_TMP/docker.log"
  # Coolify's upgrade wrote the .env at once, but the hook waited for the running version.
  [ "$(cat "$STUB_TMP/running_version")" = 4.7.11 ]
  [ ! -e "$STUB_TMP/upgrade_polls" ]
  [ "${lines[-1]}" = "Coolify 4.7.11" ]
}

@test "app_self_update reads the stable version, and the older key when that is all there is" {
  coolify_runs 4.7.10
  # The stable channel wins over the older key.
  printf '{"coolify":{"v4":{"version":"4.7.10"}},"stable":{"coolify":{"version":"4.7.11"}}}' >"$STUB_TMP/versions_json"
  run app_self_update
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB_TMP/running_version")" = 4.7.11 ]
  printf '{"coolify":{"v4":{"version":"4.7.12"}}}' >"$STUB_TMP/versions_json"
  run app_self_update
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB_TMP/running_version")" = 4.7.12 ]
}

@test "app_self_update changes nothing when Coolify is up to date or newer, and fails when it cannot tell" {
  coolify_runs 4.7.10
  stable 4.7.10
  run app_self_update
  [ "$status" -eq 0 ]
  [[ "$output" == *"Coolify 4.7.10 is up to date"* ]]
  stable 4.7.9
  run app_self_update
  [ "$status" -eq 0 ]
  refute_grep -q UpdateCoolify "$STUB_TMP/docker.log"
  stable 'latest; rm -rf /'
  run app_self_update
  [ "$status" -ne 0 ]
  rm "$STUB_TMP/versions_json"
  run app_self_update
  [ "$status" -ne 0 ]
  refute_grep -q UpdateCoolify "$STUB_TMP/docker.log"
}

@test "app_self_update leaves a Coolify on another update channel, or on a pre-release, to Coolify" {
  coolify_runs 4.7.10
  stable 4.7.11
  echo nightly >"$STUB_TMP/channel"
  SECONDS=0
  run app_self_update
  [ "$status" -eq 0 ]
  [[ "$output" == *"follows its nightly update channel"* ]]
  rm "$STUB_TMP/channel"
  echo 4.8.0-rc.1 >"$STUB_TMP/running_version"
  run app_self_update
  [ "$status" -eq 0 ]
  [[ "$output" == *"4.8.0-rc.1 is not a stable release"* ]]
  refute_grep -q UpdateCoolify "$STUB_TMP/docker.log"
  [ "$SECONDS" -lt 30 ]
}

@test "app_self_update returns once the new version runs, also when upgrade.sh removed its status file first" {
  coolify_runs 4.7.10
  stable 4.7.11
  : >"$STUB_TMP/status_vanishes"
  VA_COOLIFY_UPDATE_WAIT=5 run app_self_update
  [ "$status" -eq 0 ]
  [ ! -e "$SRC/.upgrade-status" ]
  [ "$(cat "$STUB_TMP/running_version")" = 4.7.11 ]
  [[ "$output" == *"Coolify 4.7.11"* ]]
}

@test "app_self_update does not ask Coolify its version while the upgrade reports steps 1 to 5" {
  coolify_runs 4.7.10
  stable 4.7.11
  echo 3 >"$STUB_TMP/upgrade_step"
  : >"$STUB_TMP/docker.log"
  VA_COOLIFY_UPDATE_WAIT=1 run app_self_update
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not run 4.7.11 yet"* ]]
  # The version was read before the upgrade started, never after.
  [ "$(sed -n '/UpdateCoolify/,$p' "$STUB_TMP/docker.log" | grep -c 'constants.coolify.version')" -eq 0 ]
}

@test "app_self_update is not misled by the error status an earlier upgrade left" {
  coolify_runs 4.7.10
  stable 4.7.11
  echo 'error|Failed to pull|yesterday' >"$SRC/.upgrade-status"
  # Coolify restarts during its upgrade: its health page fails once.
  : >"$STUB_TMP/health_down_once"
  run app_self_update
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB_TMP/running_version")" = 4.7.11 ]
}

@test "app_self_update fails when Coolify's upgrade reports an error, or never brings the new version up" {
  coolify_runs 4.7.10
  stable 4.7.11
  : >"$STUB_TMP/upgrade_error"
  run app_self_update
  [ "$status" -ne 0 ]
  [[ "$output" == *"Coolify's upgrade failed (Failed to pull"* ]]
  [ "$(cat "$STUB_TMP/running_version")" = 4.7.10 ]
  # An upgrade that says done while the old version keeps running: the wait ends with a failure.
  rm "$STUB_TMP/upgrade_error"
  echo 1000000 >"$STUB_TMP/upgrade_polls"
  VA_COOLIFY_UPDATE_WAIT=1 run app_self_update
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not run 4.7.11 yet"* ]]
}

@test "app_update_check turns sign-up off again when it is on, and removes the dashboard route only when it stays on" {
  installed
  app_create_admin "$PWF"
  app_update_check
  : >"$STUB_TMP/signup_open"
  app_update_check
  [ ! -e "$STUB_TMP/signup_open" ]
  mkdir -p "$DYN"
  : >"$DYN/coolify.yaml"
  : >"$STUB_TMP/signup_open"
  : >"$STUB_TMP/signup_sticks"
  VA_COOLIFY_CHECK_TRIES=2 run app_update_check
  [ "$status" -ne 0 ]
  [ ! -e "$DYN/coolify.yaml" ]
}

@test "app_update_check waits for Coolify to answer after its upgrade, and keeps the route while it comes back" {
  installed
  app_create_admin "$PWF"
  mkdir -p "$DYN"
  : >"$DYN/coolify.yaml"
  # Coolify is restarting: its health page fails once, and its first answers are not yet a login page.
  : >"$STUB_TMP/health_down_once"
  : >"$STUB_TMP/register_page_open"
  ( sleep 1; rm -f "$STUB_TMP/register_page_open" ) &
  VA_COOLIFY_CHECK_TRIES=10 VA_COOLIFY_INTERVAL=0.5 run app_update_check
  wait
  [ "$status" -eq 0 ]
  [ -e "$DYN/coolify.yaml" ]
}

# --- temporary files that hold a password or a session ----------------------------------------

# leftovers: a password copy and a cookie jar an interrupted hook left in the data dir.
leftovers() {
  mkdir -p "$DATA"
  printf 'Secret-123x' >"$DATA/.admin-pw.AbC123"
  printf 'session' >"$DATA/.jar.XyZ789"
  : >"$DATA/keep.txt"
}

@test "each hook that writes a password or a session file first removes the ones an interrupted run left" {
  installed
  a_proxy
  leftovers
  app_create_admin "$PWF"
  [ -z "$(find "$DATA" -name '.admin-pw.*' -o -name '.jar.*')" ]
  [ -e "$DATA/keep.txt" ]
  leftovers
  VA_PASSWORD_FILE="$PWF" app_expose
  [ -z "$(find "$DATA" -name '.admin-pw.*' -o -name '.jar.*')" ]
  leftovers
  app_update_check
  [ -z "$(find "$DATA" -name '.admin-pw.*' -o -name '.jar.*')" ]
  [ -e "$DATA/keep.txt" ]
}

@test "a hook killed by TERM, INT or HUP removes its password and session files, and the caller's own traps come back" {
  mkdir -p "$DATA"
  killed() {
    : >"$DATA/.admin-pw.AbC123"
    : >"$DATA/.jar.XyZ789"
    kill "-$1" "$BASHPID"
    sleep 5
  }
  for sig in TERM:143 INT:130 HUP:129; do
    # A signal the shell started with ignored cannot be trapped (bats -j runs tests in the background,
    # where INT is ignored); TERM never is.
    if [ "$sig" != TERM:143 ] && [ -n "$(bash -c "trap -p ${sig%%:*}")" ]; then
      continue
    fi
    run coolify_with_cleanup killed "${sig%%:*}"
    [ "$status" -eq "${sig#*:}" ]
    [ -z "$(find "$DATA" -name '.admin-pw.*' -o -name '.jar.*')" ]
  done
  trap 'echo mine' TERM
  coolify_with_cleanup true
  [ "$(trap -p TERM)" = "trap -- 'echo mine' SIGTERM" ]
  [ -z "$(trap -p HUP)" ]
  trap - TERM
  # The hook's own status comes through.
  run coolify_with_cleanup false
  [ "$status" -eq 1 ]
}

@test "a hook run through coolify_with_cleanup stops at its first failing command" {
  mkdir -p "$DATA"
  half() {
    false
    : >"$BATS_TEST_TMPDIR/went_on"
  }
  # Called as run_step calls a step, not through bats' run or in a condition: bash ignores set -e in
  # everything a condition (||, &&, !, if) runs, subshells included.
  set +e
  coolify_with_cleanup half
  st=$?
  set -e
  [ "$st" -ne 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/went_on" ]
}

@test "when the generated password cannot be saved, the step fails before Coolify gets it" {
  installed
  printf '%s' 'weakpassword' >"$PWF"
  # /root cannot take the credentials file.
  mkdir -p "$(p /root)"
  chmod 555 "$(p /root)"
  step() { app_create_admin "$PWF"; }
  run run_step app_create_admin step
  chmod 755 "$(p /root)"
  [ "$status" -ne 0 ]
  [ ! -e "$(p /var/lib/vps-apps/steps/app_create_admin.done)" ]
  [ ! -e "$STUB_TMP/root_email" ]
  refute_grep -q 'db:seed' "$STUB_TMP/docker.log"
  [ ! -e "$(p /root/vps-apps-credentials.txt)" ]
  [ -z "$(find "$DATA" -name '.admin-pw.*')" ]
}

@test "the whole install path leaves the password in no log, argument or file" {
  installed
  a_proxy
  app_create_admin "$PWF"
  VA_PASSWORD_FILE="$PWF" app_expose
  refute_grep -rqF 'Secret-123x' "$(p /var/log)" "$DATA" "$(p /data)" "$(p /etc)"
  refute_grep -qF 'Secret-123x' "$STUB_TMP/docker.log" "$CURL_ARGV"
}
