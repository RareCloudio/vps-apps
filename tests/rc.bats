#!/usr/bin/env bats
load test_helper

setup() {
  # shellcheck source=../lib/common.sh
  . "$BATS_TEST_DIRNAME/../lib/common.sh"
  # shellcheck source=../lib/images.sh
  . "$BATS_TEST_DIRNAME/../lib/images.sh"
  RC="$BATS_TEST_DIRNAME/../bin/rc"
  ETC="$(p /etc/vps-apps)"
  STATE="$(p /var/lib/vps-apps)"
  APPDIR="$(p /opt/vps-apps/current/apps/n8n)"
  DATA="$(p /opt/vps-apps-data/n8n)"
  PROXY="$(p /opt/vps-apps-data/proxy)"
  mkdir -p "$ETC" "$STATE/public/.well-known" "$APPDIR" "$DATA" "$PROXY"
  printf 'APP=n8n\nMODE=pro\nVERSION=%s\nVA_IP=203.0.113.7\nVA_HOST=app.example.com\n' \
    0123456789abcdef0123456789abcdef01234567 >"$ETC/env"
  printf '%s' ready >"$STATE/public/.well-known/app-status"
  printf '%s' app >"$STATE/site-mode"
  # A stub app: the hooks Tasks 8 and 9 provide.
  cat >"$APPDIR/app.sh" <<'APP'
app_compose_files() {
  printf '%s\n' "$VPS_APPS_ROOT/opt/vps-apps/current/apps/n8n/compose.yml"
  printf '%s\n' "$VPS_APPS_ROOT/opt/vps-apps/current/apps/n8n/compose.expose.yml"
}
app_domain_added() { printf '%s\n' "$1" >>"$STUB_TMP/hook.log"; }
APP
  printf '203.0.113.7\n' >"$STUB_TMP/dig_answer"
  MOTD_SRC="$BATS_TEST_DIRNAME/../base/files/99-vps-apps-motd"
  ZEROS="sha256:$(printf '0%.0s' $(seq 64))"
}

@test "rc domain add refuses an invalid domain" {
  for bad in "" "nodots" "-bad.example.com" "bad_name.example.com" "a..b.com" "x.example.com/path" "a b.com" "bad.example.com;id"; do
    run "$RC" domain add "$bad"
    [ "$status" -eq 2 ]
  done
  run "$RC" domain add
  [ "$status" -eq 2 ]
  [ ! -e "$STUB_TMP/hook.log" ]
  [ ! -e "$ETC/domains" ]
}

@test "rc domain add calls app_domain_added once for a valid domain and records it" {
  run "$RC" domain add Shop.Example.com
  [ "$status" -eq 0 ]
  [[ "$output" == *"Point an A record for shop.example.com to 203.0.113.7"* ]]
  [ "$(cat "$STUB_TMP/hook.log")" = "shop.example.com" ]
  [ "$(cat "$ETC/domains")" = "shop.example.com" ]
  grep -qE '@1\.1\.1\.1 A shop\.example\.com' "$STUB_TMP/dig.log"
}

@test "rc domain add keeps earlier domains and does not list one twice" {
  "$RC" domain add one.example.com
  "$RC" domain add two.example.com
  "$RC" domain add one.example.com
  [ "$(cat "$ETC/domains")" = "$(printf 'one.example.com\ntwo.example.com')" ]
}

@test "rc domain add carries on when DNS does not point here yet" {
  : >"$STUB_TMP/dig_answer"
  RC_DNS_WAIT=1 run "$RC" domain add late.example.com
  [ "$status" -eq 0 ]
  [[ "$output" == *"does not point"* ]]
  [ "$(cat "$STUB_TMP/hook.log")" = "late.example.com" ]
}

@test "rc domain add and rc update refuse while the app is not serving yet" {
  printf '%s' installing >"$STATE/site-mode"
  run "$RC" domain add shop.example.com
  [ "$status" -eq 1 ]
  run "$RC" update
  [ "$status" -eq 1 ]
  [ ! -e "$STUB_TMP/hook.log" ]
}

@test "rc reads the env file as data and never runs it" {
  printf 'APP=n8n\nVA_HOST=app.example.com\nVA_IP=203.0.113.7\n$(touch %s/pwned)\n' "$BATS_TEST_TMPDIR" >"$ETC/env"
  run "$RC" status
  [ ! -e "$BATS_TEST_TMPDIR/pwned" ]
}

@test "rc status prints the status and docker compose ps for the app" {
  : >"$DATA/.env"
  run "$RC" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"ready"* ]]
  grep -qE "^compose -f .*/n8n/compose\.yml -f .*/n8n/compose\.expose\.yml --env-file .*/opt/vps-apps-data/n8n/\.env ps$" "$STUB_TMP/docker.log"
}

@test "rc logs follows the app logs, optionally for one service" {
  run "$RC" logs
  [ "$status" -eq 0 ]
  grep -qE -- ' --env-file .*\.env logs --tail 200 -f$' "$STUB_TMP/docker.log"
  run "$RC" logs n8n
  [ "$status" -eq 0 ]
  grep -qE -- ' logs --tail 200 -f n8n$' "$STUB_TMP/docker.log"
}

@test "rc logs hands a name, or none, to the app's app_logs hook when it has one" {
  cat >>"$APPDIR/app.sh" <<'APP'
app_logs() { echo "app-logs ${1:-none}" >>"$STUB_TMP/hook.log"; }
APP
  run "$RC" logs
  [ "$status" -eq 0 ]
  run "$RC" logs coolify-db
  [ "$status" -eq 0 ]
  [ "$(paste -sd ' ' - <"$STUB_TMP/hook.log")" = "app-logs none app-logs coolify-db" ]
  [ ! -e "$STUB_TMP/docker.log" ]
  run "$RC" logs container:coolify
  [ "$status" -eq 2 ]
  run "$RC" logs --since=1s
  [ "$status" -eq 2 ]
}

@test "rc logs refuses a service name that could be an option" {
  run "$RC" logs --since=1s
  [ "$status" -eq 2 ]
  run "$RC" logs 'a;b'
  [ "$status" -eq 2 ]
}

@test "rc update re-resolves the digests of the app and the proxy, then pulls and brings both up" {
  printf 'N8N_IMAGE=docker.n8n.io/n8nio/n8n@%s\nN8N_IMAGE_REF=docker.n8n.io/n8nio/n8n:1.2.3\nOTHER=keep me\n' "$ZEROS" >"$DATA/.env"
  chmod 600 "$DATA/.env"
  printf 'CADDY_IMAGE=x@%s\nCADDY_IMAGE_REF=lucaslorentz/caddy-docker-proxy:2.13.1-alpine\n' "$ZEROS" >"$PROXY/.env"
  run "$RC" update
  [ "$status" -eq 0 ]
  want="$(printf '%s' docker.n8n.io/n8nio/n8n:1.2.3 | sha256sum | cut -d' ' -f1)"
  grep -qxF "N8N_IMAGE=docker.n8n.io/n8nio/n8n@sha256:$want" "$DATA/.env"
  grep -qxF 'N8N_IMAGE_REF=docker.n8n.io/n8nio/n8n:1.2.3' "$DATA/.env"
  grep -qxF 'OTHER=keep me' "$DATA/.env"
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  refute_grep -qF "$ZEROS" "$PROXY/.env"
  grep -qF 'buildx imagetools inspect docker.n8n.io/n8nio/n8n:1.2.3' "$STUB_TMP/docker.log"
  grep -qF 'buildx imagetools inspect lucaslorentz/caddy-docker-proxy:2.13.1-alpine' "$STUB_TMP/docker.log"
  grep -qE "^compose -f .*/n8n/compose\.yml .* pull$" "$STUB_TMP/docker.log"
  grep -qE "^compose -f .*/n8n/compose\.yml .* up -d$" "$STUB_TMP/docker.log"
  grep -qE "^compose -f .*/proxy/compose\.yml --env-file .*/proxy/\.env pull$" "$STUB_TMP/docker.log"
  grep -qE "^compose -f .*/proxy/compose\.yml --env-file .*/proxy/\.env up -d$" "$STUB_TMP/docker.log"
}

# An app with its own proxy on 80 and 443 (Coolify) keeps the base proxy down: rc update neither
# resolves, pulls nor starts it. Its app_self_update runs once the app's containers are up, before
# app_update_check.
@test "rc update leaves the base proxy alone for an app with its own proxy, and runs the app's own update" {
  cat >>"$APPDIR/app.sh" <<'APP'
app_own_proxy() { return 0; }
app_self_update() { echo self-update >>"$STUB_TMP/hook.log"; echo "Coolify 4.7.10 is up to date"; }
app_update_check() { echo update-check >>"$STUB_TMP/hook.log"; }
APP
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=x@%s\nCADDY_IMAGE_REF=lucaslorentz/caddy-docker-proxy:2.13.1-alpine\n' "$ZEROS" >"$PROXY/.env"
  cp "$PROXY/.env" "$BATS_TEST_TMPDIR/proxy.env"
  run "$RC" update
  [ "$status" -eq 0 ]
  [[ "$output" == *"Coolify 4.7.10 is up to date"* ]]
  [ "${lines[-1]}" = updated ]
  cmp "$PROXY/.env" "$BATS_TEST_TMPDIR/proxy.env"
  refute_grep -q 'caddy-docker-proxy' "$STUB_TMP/docker.log"
  refute_grep -q 'proxy/compose.yml' "$STUB_TMP/docker.log"
  grep -qE "^compose -f .*/n8n/compose\.yml .* up -d$" "$STUB_TMP/docker.log"
  [ "$(paste -sd ' ' - <"$STUB_TMP/hook.log")" = "self-update update-check" ]
}

@test "rc update fails when the app's own update fails, before its check" {
  cat >>"$APPDIR/app.sh" <<'APP'
app_own_proxy() { return 0; }
app_self_update() { echo "Coolify's upgrade failed" >&2; return 1; }
app_update_check() { echo update-check >>"$STUB_TMP/hook.log"; }
APP
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=a@%s\nCADDY_IMAGE_REF=a:1\n' "$ZEROS" >"$PROXY/.env"
  run "$RC" update
  [ "$status" -eq 1 ]
  [[ "$output" == *"Coolify's upgrade failed"* ]]
  [[ "$output" == *"could not update itself"* ]]
  [ ! -e "$STUB_TMP/hook.log" ]
}

# An app that runs on the host (nodejs, lib/host-app.sh) names no compose file: rc status and rc
# update leave compose out for it, and still do the rest.
host_app_stub() {
  cat >"$APPDIR/app.sh" <<'APP'
app_compose_files() { :; }
app_domain_added() { :; }
app_status() { echo "Node.js v26.15.0 (major 26), PM2 7.1.4"; }
app_self_update() { echo self-update >>"$STUB_TMP/hook.log"; echo "Node.js v26.15.0 and PM2 7.1.4 are up to date"; }
APP
  printf 'NODE_MAJOR=26\n' >"$DATA/.env"
}

@test "rc status on an app with no compose file prints the app's own lines and runs no compose for it" {
  host_app_stub
  run "$RC" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"Status: ready"* ]]
  [[ "$output" == *"Node.js v26.15.0 (major 26), PM2 7.1.4"* ]]
  [[ "$output" != *"names no compose file"* ]]
  [ ! -e "$STUB_TMP/docker.log" ] || refute_grep -q '^compose ' "$STUB_TMP/docker.log"
}

@test "rc update on an app with no compose file updates the proxy and runs the app's own update" {
  host_app_stub
  printf 'CADDY_IMAGE=x@%s\nCADDY_IMAGE_REF=lucaslorentz/caddy-docker-proxy:2.13.1-alpine\n' "$ZEROS" >"$PROXY/.env"
  run "$RC" update
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = updated ]
  [[ "$output" == *"are up to date"* ]]
  [ "$(cat "$STUB_TMP/hook.log")" = self-update ]
  [ "$(cat "$DATA/.env")" = NODE_MAJOR=26 ]
  grep -qE "^compose -f .*/proxy/compose\.yml --env-file .*/proxy/\.env up -d$" "$STUB_TMP/docker.log"
  [ "$(grep -c '^compose ' "$STUB_TMP/docker.log")" = "$(grep -c '^compose -f .*/proxy/compose\.yml ' "$STUB_TMP/docker.log")" ]
}

@test "rc update still brings the base proxy up for an app whose app_own_proxy says no" {
  cat >>"$APPDIR/app.sh" <<'APP'
app_own_proxy() { return 1; }
APP
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=a@%s\nCADDY_IMAGE_REF=a:1\n' "$ZEROS" >"$PROXY/.env"
  run "$RC" update
  [ "$status" -eq 0 ]
  grep -qE "^compose -f .*/proxy/compose\.yml --env-file .*/proxy/\.env up -d$" "$STUB_TMP/docker.log"
}

# A server moved to newer code runs rc update, not install.sh: rc update puts the needrestart
# exclusion of that code in place (lib/needrestart.sh).
@test "rc update writes the needrestart exclusion, replacing an older copy" {
  local conf
  conf="$(p /etc/needrestart/conf.d/vps-apps.conf)"
  mkdir -p "$(dirname "$conf")"
  printf '# old\n' >"$conf"
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=a@%s\nCADDY_IMAGE_REF=a:1\n' "$ZEROS" >"$PROXY/.env"
  run "$RC" update
  [ "$status" -eq 0 ]
  cmp "$BATS_TEST_DIRNAME/../base/files/needrestart-vps-apps.conf" "$conf"
  [ "$(stat -c %a "$conf")" = 644 ]
}

@test "rc update that cannot write the needrestart exclusion says so and still updates" {
  mkdir -p "$(p /etc/needrestart)"
  # A file where the directory belongs: the exclusion cannot be written.
  : >"$(p /etc/needrestart/conf.d)"
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=a@%s\nCADDY_IMAGE_REF=a:1\n' "$ZEROS" >"$PROXY/.env"
  run "$RC" update
  [ "$status" -eq 0 ]
  [[ "$output" == *"rc update: could not write $(p /etc/needrestart/conf.d/vps-apps.conf)"* ]]
  [ "${lines[${#lines[@]} - 1]}" = updated ]
}

# older_server: what an earlier release left on the host: the old login message, a Caddyfile that
# serves the status only at its old path, from the file's old name, and the bootstrap's timer, off.
older_server() {
  local well="$STATE/public/.well-known"
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=a@%s\nCADDY_IMAGE_REF=a:1\n' "$ZEROS" >"$PROXY/.env"
  rm -f "$well/app-status"
  printf '%s' ready >"$well/rarecloud-app-status"
  chmod 0644 "$well/rarecloud-app-status"
  chmod 0755 "$STATE/public" "$well"
  mkdir -p "$(p /etc/update-motd.d)" "$ETC/caddy" "$(p /etc/systemd/system)"
  printf '#!/bin/sh\necho "RareCloud app server"\n' >"$(p /etc/update-motd.d/99-vps-apps)"
  chmod 0755 "$(p /etc/update-motd.d/99-vps-apps)"
  printf '{\n\temail abuse@rarecloud.io\n}\n:80 {\n\thandle /.well-known/rarecloud-app-status {\n\t\troot * /srv/public\n\t\tfile_server\n\t}\n}\n' >"$ETC/caddy/Caddyfile"
  : >"$(p /etc/systemd/system/vps-apps-install.timer)"
  printf 'disabled\n' >"$STUB_TMP/systemctl_is-enabled"
  printf 'inactive\n' >"$STUB_TMP/systemctl_is-active"
  # The proxy answers http://127.0.0.1/.well-known/app-status from the Caddyfile on disk
  # (tests/stubs/curl): with the status once the Caddyfile serves that path, else with an empty page.
  : >"$STUB_TMP/curl_proxy"
}

@test "rc update on a server from an older release writes the new login message and Caddyfile, then moves the status to its new name" {
  older_server
  run "$RC" update
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]} - 1]}" = updated ]
  cmp "$MOTD_SRC" "$(p /etc/update-motd.d/99-vps-apps)"
  [ "$(stat -c %a "$(p /etc/update-motd.d/99-vps-apps)")" = 755 ]
  grep -qF '@status path /.well-known/rarecloud-app-status /.well-known/app-status' "$ETC/caddy/Caddyfile"
  [ "$(cat "$STATE/site-mode")" = app ]
  grep -qxF -- '-fsS --max-time 5 http://127.0.0.1/.well-known/app-status' "$STUB_TMP/curl.log"
  [ ! -e "$STATE/public/.well-known/rarecloud-app-status" ]
  [ "$(cat "$STATE/public/.well-known/app-status")" = ready ]
  run "$(p /etc/update-motd.d/99-vps-apps)"
  [[ "$output" == *"Status: ready"* ]]
  # A second rc update has nothing left to move and asks the proxy nothing.
  : >"$STUB_TMP/curl.log"
  run "$RC" update
  [ "$status" -eq 0 ]
  [ ! -s "$STUB_TMP/curl.log" ]
  [ "$(cat "$STATE/public/.well-known/app-status")" = ready ]
}

@test "rc update keeps the old status name while the proxy does not serve the new path yet, and says so" {
  older_server
  # An older Caddyfile still loaded: the new path answers with an empty page.
  rm "$STUB_TMP/curl_proxy"
  printf '' >"$STUB_TMP/curl_body"
  VA_PROXY_TRIES=2 VA_PROXY_INTERVAL=0 run "$RC" update
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]} - 1]}" = updated ]
  [[ "$output" == *"rc update: the status file keeps its old name for now"* ]]
  [ "$(cat "$STATE/public/.well-known/rarecloud-app-status")" = ready ]
  # The new login message reads the old name while it exists.
  run "$(p /etc/update-motd.d/99-vps-apps)"
  [[ "$output" == *"Status: ready"* ]]
}

@test "rc update keeps the old status name while the installer's timer can still run the old bootstrap" {
  older_server
  printf 'enabled\n' >"$STUB_TMP/systemctl_is-enabled"
  run "$RC" update
  [ "$status" -eq 0 ]
  [[ "$output" == *"rc update: the status file keeps its old name for now"* ]]
  [ "$(cat "$STATE/public/.well-known/rarecloud-app-status")" = ready ]
}

@test "rc update keeps the old status name when the login message cannot be written" {
  older_server
  [ "$(id -u)" -ne 0 ] || skip "root writes into a read-only directory"
  chmod 0555 "$(p /etc/update-motd.d)"
  run "$RC" update
  chmod 0755 "$(p /etc/update-motd.d)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"rc update: could not write $(p /etc/update-motd.d/99-vps-apps)"* ]]
  [[ "$output" == *"rc update: the status file keeps its old name for now"* ]]
  [ "$(cat "$STATE/public/.well-known/rarecloud-app-status")" = ready ]
  [ "${lines[${#lines[@]} - 1]}" = updated ]
}

# rc update calls set_site_mode in a condition, where errexit does not apply: every write in it must
# be checked, or a failed write passes as done and rc update waits for a proxy that never changes.
@test "rc update says so when the proxy's Caddyfile cannot be written, and does not wait for the proxy" {
  older_server
  [ "$(id -u)" -ne 0 ] || skip "root writes into a read-only directory"
  chmod 0555 "$ETC/caddy"
  run "$RC" update
  chmod 0755 "$ETC/caddy"
  [ "$status" -eq 0 ]
  [[ "$output" == *"rc update: could not write the proxy's Caddyfile in $ETC/caddy"* ]]
  [[ "$output" == *"rc update: the status file keeps its old name for now"* ]]
  refute_grep -qF '/.well-known/app-status' "$STUB_TMP/curl.log"
  [ "$(cat "$STATE/public/.well-known/rarecloud-app-status")" = ready ]
  [ "${lines[${#lines[@]} - 1]}" = updated ]
}

# A customer turns the login message off with chmod -x (update-motd runs only executable files).
@test "rc update writes the new login message with the mode the old one had" {
  older_server
  chmod 0644 "$(p /etc/update-motd.d/99-vps-apps)"
  run "$RC" update
  [ "$status" -eq 0 ]
  cmp "$MOTD_SRC" "$(p /etc/update-motd.d/99-vps-apps)"
  [ "$(stat -c %a "$(p /etc/update-motd.d/99-vps-apps)")" = 644 ]
  [ ! -e "$STATE/public/.well-known/rarecloud-app-status" ]
}

@test "rc update leaves a login message the customer removed removed" {
  older_server
  rm "$(p /etc/update-motd.d/99-vps-apps)"
  run "$RC" update
  [ "$status" -eq 0 ]
  [ ! -e "$(p /etc/update-motd.d/99-vps-apps)" ]
  [ ! -e "$STATE/public/.well-known/rarecloud-app-status" ]
}

@test "rc update that cannot resolve a digest changes nothing and pulls nothing" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=a@%s\nCADDY_IMAGE_REF=a:1\n' "$ZEROS" >"$PROXY/.env"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cp "$PROXY/.env" "$BATS_TEST_TMPDIR/proxy.env"
  : >"$STUB_TMP/inspect_fail"
  run "$RC" update
  [ "$status" -ne 0 ]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cmp "$PROXY/.env" "$BATS_TEST_TMPDIR/proxy.env"
  refute_grep -q ' pull$' "$STUB_TMP/docker.log"
}

@test "rc update lets the app write its own .env through app_update_env when it has one" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\n' "$ZEROS" >"$DATA/.env"
  chmod 600 "$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_update_env() {
  printf '%s|%s\n' "$1" "$2" >>"$STUB_TMP/hook.log"
  resolve_env_images "$1" "$2" && echo ADDED_BY_APP=1 >>"$2"
}
APP
  run "$RC" update
  [ "$status" -eq 0 ]
  grep -qxF ADDED_BY_APP=1 "$DATA/.env"
  grep -qE '^N8N_IMAGE=app/a@sha256:[0-9a-f]{64}$' "$DATA/.env"
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  grep -qF "$DATA/.env|" "$STUB_TMP/hook.log"
  refute_grep -qF "$ZEROS" "$PROXY/.env"
  grep -qE "^compose -f .*/n8n/compose\.yml .* up -d$" "$STUB_TMP/docker.log"
}

@test "rc update changes nothing and pulls nothing when the app's app_update_env fails" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cp "$PROXY/.env" "$BATS_TEST_TMPDIR/proxy.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_update_env() { echo half >"$2"; return 1; }
APP
  run "$RC" update
  [ "$status" -ne 0 ]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cmp "$PROXY/.env" "$BATS_TEST_TMPDIR/proxy.env"
  refute_grep -q ' pull$' "$STUB_TMP/docker.log"
}

# real_n8n_app: the installed code is the repo's own n8n app instead of the stub hooks.
real_n8n_app() {
  cp "$BATS_TEST_DIRNAME/../apps/n8n/"* "$APPDIR/"
  printf '%s' pro >"$DATA/mode"
  : >"$DATA/exposed"
}

@test "rc update on an n8n server from the previous release adds the new keys and keeps the secrets" {
  real_n8n_app
  pg="$(printf 'a%.0s' $(seq 48))"
  key="$(printf 'b%.0s' $(seq 64))"
  n8n_ref=docker.n8n.io/n8nio/n8n:2.49.8
  n8n_hex="$(printf '%s' "$n8n_ref" | sha256sum | cut -d' ' -f1)"
  printf '%s\n' "N8N_IMAGE=docker.n8n.io/n8nio/n8n@sha256:$n8n_hex" "N8N_IMAGE_REF=$n8n_ref" \
    "POSTGRES_IMAGE=postgres@$ZEROS" POSTGRES_IMAGE_REF=postgres:16-alpine \
    "VALKEY_IMAGE=valkey/valkey@$ZEROS" VALKEY_IMAGE_REF=valkey/valkey:8-alpine POSTGRES_USER=n8n POSTGRES_DB=n8n \
    "POSTGRES_PASSWORD=$pg" "N8N_ENCRYPTION_KEY=$key" 'VA_SITE_ADDRS="app.example.com"' N8N_HOST=app.example.com \
    WEBHOOK_URL=https://app.example.com/ N8N_EDITOR_BASE_URL=https://app.example.com >"$DATA/.env"
  chmod 600 "$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  run "$RC" update
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  grep -qxF "POSTGRES_PASSWORD=$pg" "$DATA/.env"
  grep -qxF "N8N_ENCRYPTION_KEY=$key" "$DATA/.env"
  grep -qxF TZ=UTC "$DATA/.env"
  grep -qxF N8N_BLOCK_ENV_ACCESS_IN_NODE=true "$DATA/.env"
  grep -Eq '^VALKEY_PASSWORD=[0-9a-f]{64}$' "$DATA/.env"
  refute_grep -qF "$ZEROS" "$DATA/.env"
  grep -qE "^compose -f .*/n8n/compose\.yml -f .*/n8n/compose\.pro\.yml -f .*/n8n/compose\.expose\.yml .* up -d$" "$STUB_TMP/docker.log"
}

@test "rc update keeps n8n on its installed major when stable moves to a new one, and says so" {
  real_n8n_app
  repo=docker.n8n.io/n8nio/n8n
  hex() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
  printf '%s\n' "N8N_IMAGE=$repo@sha256:$(hex installed)" "N8N_IMAGE_REF=$repo:stable" \
    "POSTGRES_IMAGE=postgres@$ZEROS" POSTGRES_IMAGE_REF=postgres:16-alpine \
    "VALKEY_IMAGE=valkey/valkey@$ZEROS" VALKEY_IMAGE_REF=valkey/valkey:8-alpine >"$DATA/.env"
  chmod 600 "$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  printf '%s 2.49.8\n%s 3.0.0\n%s 2.50.2\n' "$(hex installed)" "$(hex "$repo:stable")" "$(hex "$repo:2.50.2")" \
    >"$STUB_TMP/registry_versions"
  hex installed >"$STUB_TMP/local_images"
  printf '[{"tag_name":"n8n@3.0.0","prerelease":false,"draft":false},{"tag_name":"n8n@2.50.2","prerelease":false,"draft":false}]' \
    >"$STUB_TMP/curl_body"
  run "$RC" update
  [ "$status" -eq 0 ]
  [[ "$output" == *"n8n 3.0.0 is out, a new major version"* ]]
  [[ "$output" == *"n8n moves to 2.50.2, the newest 2.x release"* ]]
  [[ "$output" == *updated ]]
  grep -qxF "N8N_IMAGE=$repo@sha256:$(hex "$repo:2.50.2")" "$DATA/.env"
  grep -qxF "N8N_IMAGE_REF=$repo:stable" "$DATA/.env"
  grep -qE "^compose -f .*/n8n/compose\.yml .* up -d$" "$STUB_TMP/docker.log"
}

@test "rc update writes the app's app_fill_env first, on its own, and keeps it when an image cannot be resolved" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_fill_env() { echo fill >>"$STUB_TMP/order.log"; echo FILLED=1 >>"$1"; }
app_update_env() { echo update >>"$STUB_TMP/order.log"; resolve_env_images "$1" "$2"; }
APP
  : >"$STUB_TMP/inspect_fail"
  run "$RC" update
  [ "$status" -ne 0 ]
  [ "$(cat "$STUB_TMP/order.log")" = "$(printf 'fill\nupdate')" ]
  grep -qxF FILLED=1 "$DATA/.env"
  grep -qxF "N8N_IMAGE=a@$ZEROS" "$DATA/.env"
  refute_grep -q ' pull$' "$STUB_TMP/docker.log"
}

@test "rc update stops before any image is resolved when the app's app_fill_env fails" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_fill_env() { return 1; }
APP
  run "$RC" update
  [ "$status" -eq 1 ]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  refute_grep -q 'imagetools' "$STUB_TMP/docker.log"
}

@test "rc update runs the app's app_update_host first, and a failure there stops it before anything changes" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_update_host() { echo host >>"$STUB_TMP/order.log"; [ ! -e "$STUB_TMP/host_fail" ]; }
app_fill_env() { echo fill >>"$STUB_TMP/order.log"; }
app_update_check() { echo check >>"$STUB_TMP/order.log"; }
APP
  : >"$STUB_TMP/host_fail"
  run "$RC" update
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not bring the host side of n8n up to date, nothing changed"* ]]
  [ "$(cat "$STUB_TMP/order.log")" = host ]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  refute_grep -q 'imagetools\| pull$\| up -d$' "$STUB_TMP/docker.log"
  rm -f "$STUB_TMP/host_fail" "$STUB_TMP/order.log"
  run "$RC" update
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB_TMP/order.log")" = "$(printf 'host\nfill\ncheck')" ]
  [ "${lines[${#lines[@]} - 1]}" = updated ]
}

@test "rc update takes the app's app_update_lock before anything, and stops when it cannot be had" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_update_lock() { echo lock >>"$STUB_TMP/order.log"; [ ! -e "$STUB_TMP/lock_fail" ]; }
app_update_host() { echo host >>"$STUB_TMP/order.log"; }
APP
  : >"$STUB_TMP/lock_fail"
  run "$RC" update
  [ "$status" -eq 1 ]
  [ "$(cat "$STUB_TMP/order.log")" = lock ]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  refute_grep -q 'imagetools\| pull$\| up -d$' "$STUB_TMP/docker.log"
  rm -f "$STUB_TMP/lock_fail" "$STUB_TMP/order.log"
  run "$RC" update
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB_TMP/order.log")" = "$(printf 'lock\nhost')" ]
}

@test "rc update lets an app with app_apply_env write the resolved images to its .env itself" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_apply_env() { printf '%s|%s\n' "$1" "$(cat "$2" | grep -c '^N8N_IMAGE=app/a@sha256:')" >>"$STUB_TMP/hook.log"; }
APP
  run "$RC" update
  [ "$status" -eq 0 ]
  # The hook had the .env and the resolved file; the .env itself is the hook's to write.
  [ "$(cat "$STUB_TMP/hook.log")" = "$DATA/.env|1" ]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  # The proxy's .env is written as before.
  refute_grep -qF "$ZEROS" "$PROXY/.env"
}

@test "rc update runs app_update_check once the app and the proxy are up, and fails when it fails" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_update_check() { echo "check after: $(tail -n 1 "$STUB_TMP/docker.log")" >>"$STUB_TMP/order.log"; return 1; }
APP
  run "$RC" update
  [ "$status" -eq 1 ]
  [[ "$output" == *"n8n did not pass its check after the update and was left closed"* ]]
  [[ "$output" != *updated ]]
  grep -qE '^check after: compose -f .*/proxy/compose\.yml --env-file .*/proxy/\.env up -d$' "$STUB_TMP/order.log"
}

@test "rc update runs app_update_config once the images are pulled and before they start, never after a failed pull" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_update_config() { echo "config after: $(tail -n 1 "$STUB_TMP/docker.log")" >>"$STUB_TMP/order.log"; [ ! -e "$STUB_TMP/config_fail" ]; }
APP
  # A pull that fails (a Docker Hub limit) stops rc update before the hook and before any start,
  # and both .env files name the images they named before: nothing later (a reboot, rc restart, the
  # next rc update) can start an image whose config was never written.
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cp "$PROXY/.env" "$BATS_TEST_TMPDIR/proxy.env"
  : >"$STUB_TMP/compose_pull_fail"
  run "$RC" update
  [ "$status" -eq 1 ]
  [[ "$output" == *"rc update: the new images could not all be pulled; the .env files name the images they named before and nothing was restarted, run rc update again"* ]]
  [ ! -e "$STUB_TMP/order.log" ]
  refute_grep -q ' up -d$' "$STUB_TMP/docker.log"
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cmp "$PROXY/.env" "$BATS_TEST_TMPDIR/proxy.env"
  rm -f "$STUB_TMP/compose_pull_fail"
  # A hook that fails stops rc update before any start, and says what is left.
  : >"$STUB_TMP/config_fail"
  : >"$STUB_TMP/docker.log"
  run "$RC" update
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not write the new config files of n8n; the new images are pulled and nothing was restarted, run rc update again"* ]]
  [[ "$output" != *updated ]]
  refute_grep -q ' up -d$' "$STUB_TMP/docker.log"
  rm -f "$STUB_TMP/config_fail" "$STUB_TMP/order.log"
  : >"$STUB_TMP/docker.log"
  run "$RC" update
  [ "$status" -eq 0 ]
  # The pulls (the app's, then the proxy's) were the last docker calls when the hook ran; the app's
  # start came next.
  [ "$(wc -l <"$STUB_TMP/order.log")" -eq 1 ]
  grep -qE '^config after: compose -f .*/proxy/compose\.yml .* pull$' "$STUB_TMP/order.log"
  [ "$(grep -A1 -E '^compose -f .*/n8n/compose\.yml .* pull$' "$STUB_TMP/docker.log" | tail -n 1 | grep -cE '/proxy/compose\.yml .* pull$')" -eq 1 ]
  [ "$(grep -A1 -E '^compose -f .*/proxy/compose\.yml .* pull$' "$STUB_TMP/docker.log" | tail -n 1 | grep -cE '/n8n/compose\.yml .* up -d$')" -eq 1 ]
  [ "${lines[${#lines[@]} - 1]}" = updated ]
}

@test "an app_update_config that keeps the app's previous release (VA_UPDATE_KEPT) lets rc update finish the rest, then fails with the app's reason" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_update_config() { echo "rc update: n8n's new release does not pass, it stays on 1" >&2; return "$VA_UPDATE_KEPT"; }
app_update_check() { echo check >>"$STUB_TMP/order.log"; }
APP
  run "$RC" update
  [ "$status" -eq 1 ]
  # Everything else went on: the app's stack and the proxy up, the app's check run.
  grep -qE '^compose -f .*/n8n/compose\.yml .* up -d$' "$STUB_TMP/docker.log"
  grep -qE '^compose -f .*/proxy/compose\.yml --env-file .*/proxy/\.env up -d$' "$STUB_TMP/docker.log"
  [ "$(cat "$STUB_TMP/order.log")" = check ]
  [[ "$output" != *"could not write the new config files"* ]]
  [[ "$output" != *updated ]]
  # The app's own reason comes last, where the customer reads it, and once.
  [ "${lines[${#lines[@]} - 1]}" = "rc update: n8n's new release does not pass, it stays on 1" ]
  [ "$(grep -cxF "rc update: n8n's new release does not pass, it stays on 1" <<<"$output")" -eq 1 ]
  # A later step that stops rc update still leaves the reason last, once: a check that fails...
  cat >>"$APPDIR/app.sh" <<'APP'
app_update_check() { echo "the check failed" >&2; return 1; }
APP
  run "$RC" update
  [ "$status" -eq 1 ]
  [[ "$output" == *"did not pass its check after the update"* ]]
  [ "${lines[${#lines[@]} - 1]}" = "rc update: n8n's new release does not pass, it stays on 1" ]
  [ "$(grep -cxF "rc update: n8n's new release does not pass, it stays on 1" <<<"$output")" -eq 1 ]
  # ...and a start that fails under set -e, with no message of its own.
  : >"$STUB_TMP/compose_up_fail"
  run "$RC" update
  [ "$status" -ne 0 ]
  [ "${lines[${#lines[@]} - 1]}" = "rc update: n8n's new release does not pass, it stays on 1" ]
  [ "$(grep -cxF "rc update: n8n's new release does not pass, it stays on 1" <<<"$output")" -eq 1 ]
}

@test "a pro n8n server from the previous release keeps the Valkey password rc update added, even when an image cannot be resolved" {
  real_n8n_app
  printf '%s\n' "N8N_IMAGE=docker.n8n.io/n8nio/n8n@$ZEROS" N8N_IMAGE_REF=docker.n8n.io/n8nio/n8n:latest \
    "POSTGRES_IMAGE=postgres@$ZEROS" POSTGRES_IMAGE_REF=postgres:16-alpine \
    "VALKEY_IMAGE=valkey/valkey@$ZEROS" VALKEY_IMAGE_REF=valkey/valkey:8-alpine \
    "POSTGRES_PASSWORD=$(printf 'a%.0s' $(seq 48))" "N8N_ENCRYPTION_KEY=$(printf 'b%.0s' $(seq 64))" >"$DATA/.env"
  chmod 600 "$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  : >"$STUB_TMP/inspect_fail"
  run "$RC" update
  [ "$status" -eq 1 ]
  grep -Eq '^VALKEY_PASSWORD=[0-9a-f]{64}$' "$DATA/.env"
  grep -qxF TZ=UTC "$DATA/.env"
  [ "$(stat -c %a "$DATA/.env")" = 600 ]
  grep -qxF "POSTGRES_PASSWORD=$(printf 'a%.0s' $(seq 48))" "$DATA/.env"
  # No image moved.
  grep -qxF "N8N_IMAGE=docker.n8n.io/n8nio/n8n@$ZEROS" "$DATA/.env"
  grep -qxF "POSTGRES_IMAGE=postgres@$ZEROS" "$DATA/.env"
  refute_grep -q ' pull$' "$STUB_TMP/docker.log"
}

@test "rc update prints what the app's app_update_env says only once every image resolved" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=lucaslorentz/caddy-docker-proxy:2.13.1-alpine\n' "$ZEROS" >"$PROXY/.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_update_env() { echo "the app moves to 9.9.9"; resolve_env_images "$1" "$2"; }
APP
  printf 'lucaslorentz' >"$STUB_TMP/inspect_fail_match"
  run "$RC" update
  [ "$status" -eq 1 ]
  refute_grep -qF 'moves to' <<<"$output"
  rm "$STUB_TMP/inspect_fail_match"
  run "$RC" update
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "the app moves to 9.9.9" ]
  [ "${lines[${#lines[@]} - 1]}" = updated ]
}

@test "rc update says what the app's app_update_env said only once the move happened: never after a failed pull or a kept release" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_update_env() {
  echo "the app moves to 9.9.9"
  # Something the hook already did, whatever comes of the move: said on stderr.
  echo "rc update: the app's data was copied first, to /copy" >&2
  resolve_env_images "$1" "$2"
}
app_update_config() {
  [ ! -e "$STUB_TMP/kept" ] && return 0
  echo "rc update: the app stays on 9.9.8" >&2
  return "$VA_UPDATE_KEPT"
}
APP
  : >"$STUB_TMP/compose_pull_fail"
  run "$RC" update
  [ "$status" -eq 1 ]
  [[ "$output" != *"moves to"* ]]
  [ "$(grep -cxF "rc update: the app's data was copied first, to /copy" <<<"$output")" -eq 1 ]
  rm -f "$STUB_TMP/compose_pull_fail"
  : >"$STUB_TMP/kept"
  run "$RC" update
  [ "$status" -eq 1 ]
  [[ "$output" != *"moves to"* ]]
  [[ "$output" == *"rc update: the app stays on 9.9.8"* ]]
  rm -f "$STUB_TMP/kept"
  : >"$STUB_TMP/docker.log"
  run "$RC" update
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]} - 2]}" = "the app moves to 9.9.9" ]
  [ "${lines[${#lines[@]} - 1]}" = updated ]
}

@test "rc update on n8n says nothing about a move when the proxy image cannot be resolved" {
  real_n8n_app
  repo=docker.n8n.io/n8nio/n8n
  hex() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
  printf '%s\n' "N8N_IMAGE=$repo@sha256:$(hex installed)" "N8N_IMAGE_REF=$repo:stable" \
    "POSTGRES_IMAGE=postgres@$ZEROS" POSTGRES_IMAGE_REF=postgres:16-alpine >"$DATA/.env"
  chmod 600 "$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=lucaslorentz/caddy-docker-proxy:2.13.1-alpine\n' "$ZEROS" >"$PROXY/.env"
  printf '%s 2.49.8\n%s 3.0.0\n%s 2.50.2\n' "$(hex installed)" "$(hex "$repo:stable")" "$(hex "$repo:2.50.2")" \
    >"$STUB_TMP/registry_versions"
  hex installed >"$STUB_TMP/local_images"
  printf '[{"tag_name":"n8n@2.50.2","prerelease":false,"draft":false}]' >"$STUB_TMP/curl_body"
  printf 'lucaslorentz' >"$STUB_TMP/inspect_fail_match"
  run "$RC" update
  [ "$status" -eq 1 ]
  refute_grep -qF 'moves to' <<<"$output"
  [[ "$output" == *"no image changed"* ]]
  grep -qxF "N8N_IMAGE=$repo@sha256:$(hex installed)" "$DATA/.env"
}

@test "refresh_image_digests appends a missing image line and leaves other lines alone" {
  printf 'A=1\nB_IMAGE_REF=repo/b:2\n' >"$BATS_TEST_TMPDIR/e.env"
  refresh_image_digests "$BATS_TEST_TMPDIR/e.env"
  grep -qxF 'A=1' "$BATS_TEST_TMPDIR/e.env"
  grep -qE '^B_IMAGE=repo/b@sha256:[0-9a-f]{64}$' "$BATS_TEST_TMPDIR/e.env"
}

@test "resolve_image_digest reads the digest a tag points to from a HEAD with an anonymous token, and GETs no manifest" {
  local hex
  : >"$STUB_TMP/registry"
  hex() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
  run resolve_image_digest python:3.14-alpine
  [ "$status" -eq 0 ]
  [ "$output" = "python@sha256:$(hex registry-1.docker.io/library/python:3.14-alpine)" ]
  run resolve_image_digest nousresearch/hermes-agent:v1.0.8
  [ "$output" = "nousresearch/hermes-agent@sha256:$(hex registry-1.docker.io/nousresearch/hermes-agent:v1.0.8)" ]
  run resolve_image_digest ghcr.io/owner/image:1
  [ "$output" = "ghcr.io/owner/image@sha256:$(hex ghcr.io/owner/image:1)" ]
  run resolve_image_digest docker.io/library/caddy:2
  [ "$output" = "docker.io/library/caddy@sha256:$(hex registry-1.docker.io/library/caddy:2)" ]
  refute_grep -q imagetools "$STUB_TMP/docker.log"
  # Every manifest request is a HEAD (Docker Hub counts GETs of a manifest as pulls, not HEADs), it
  # accepts an index and a single manifest, and the token is asked for the scope the challenge named.
  [ "$(grep -c '/manifests/' "$STUB_TMP/registry.log")" -eq 8 ]
  [ "$(grep -c -- '-I .*/manifests/' "$STUB_TMP/registry.log")" -eq 8 ]
  grep -qF 'application/vnd.oci.image.index.v1+json' "$STUB_TMP/registry.log"
  grep -qF 'application/vnd.docker.distribution.manifest.list.v2+json' "$STUB_TMP/registry.log"
  grep -qF 'application/vnd.docker.distribution.manifest.v2+json' "$STUB_TMP/registry.log"
  grep -qF 'application/vnd.oci.image.manifest.v1+json' "$STUB_TMP/registry.log"
  grep -qF 'https://registry-1.docker.io/v2/library/python/manifests/3.14-alpine' "$STUB_TMP/registry.log"
  grep -qF 'scope=repository:library/python:pull https://auth.example/token' "$STUB_TMP/registry.log"
  [ ! -e "$STUB_TMP/curl.log" ]
}

@test "resolve_image_digest sends a name whose first part has a port to that registry, never to Docker Hub" {
  local hex
  : >"$STUB_TMP/registry"
  hex() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
  run resolve_image_digest myreg:5000/team/img:1
  [ "$status" -eq 0 ]
  [ "$output" = "myreg:5000/team/img@sha256:$(hex myreg:5000/team/img:1)" ]
  run resolve_image_digest localhost:5000/img:2
  [ "$output" = "localhost:5000/img@sha256:$(hex localhost:5000/img:2)" ]
  grep -qF 'https://myreg:5000/v2/team/img/manifests/1' "$STUB_TMP/registry.log"
  grep -qF 'https://localhost:5000/v2/img/manifests/2' "$STUB_TMP/registry.log"
  refute_grep -q 'docker\.io' "$STUB_TMP/registry.log"
}

@test "resolve_image_digest asks nothing of the registry for a ref pinned by digest already" {
  local pinned="ghcr.io/owner/image@sha256:$(printf 'a%.0s' $(seq 64))"
  : >"$STUB_TMP/registry"
  run resolve_image_digest "$pinned"
  [ "$status" -eq 0 ]
  [ "$output" = "$pinned" ]
  [ ! -e "$STUB_TMP/registry.log" ]
  refute_grep -q imagetools "$STUB_TMP/docker.log"
  run resolve_image_digest "python@sha256:short"
  [ "$status" -ne 0 ]
}

@test "resolve_image_digest falls back to buildx when the registry gives no usable digest" {
  local want
  want="python@sha256:$(printf '%s' python:3.14-alpine | sha256sum | cut -d' ' -f1)"
  # The registry cannot be reached.
  run resolve_image_digest python:3.14-alpine
  [ "$status" -eq 0 ]
  [ "$output" = "$want" ]
  [ "$(grep -c 'imagetools inspect python:3.14-alpine' "$STUB_TMP/docker.log")" -eq 1 ]
  # It answers a digest that is not one.
  : >"$STUB_TMP/registry"
  printf 'sha256:nothex' >"$STUB_TMP/registry_digest"
  run resolve_image_digest python:3.14-alpine
  [ "$output" = "$want" ]
  [ "$(grep -c 'imagetools inspect python:3.14-alpine' "$STUB_TMP/docker.log")" -eq 2 ]
  # Its challenge names a token service that is not https: no token is asked for.
  rm "$STUB_TMP/registry_digest"
  printf 'http://auth.example/token' >"$STUB_TMP/registry_realm"
  : >"$STUB_TMP/registry.log"
  run resolve_image_digest python:3.14-alpine
  [ "$output" = "$want" ]
  refute_grep -q 'auth.example/token$' "$STUB_TMP/registry.log"
  [ "$(grep -c 'imagetools inspect python:3.14-alpine' "$STUB_TMP/docker.log")" -eq 3 ]
  # Both fail: so does the resolution.
  : >"$STUB_TMP/inspect_fail"
  run resolve_image_digest python:3.14-alpine
  [ "$status" -ne 0 ]
}

@test "rc update brings the app to this server's code even when no image could be resolved (app_update_code)" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=a@%s\nCADDY_IMAGE_REF=a:1\n' "$ZEROS" >"$PROXY/.env"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cp "$PROXY/.env" "$BATS_TEST_TMPDIR/proxy.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_update_code() { printf '%s\n' "$1" >>"$STUB_TMP/code.log"; [ ! -e "$STUB_TMP/code_fail" ]; }
APP
  : >"$STUB_TMP/inspect_fail"
  run "$RC" update
  [ "$status" -eq 1 ]
  [[ "$output" == *"no image changed"* ]]
  [ "$(cat "$STUB_TMP/code.log")" = "$DATA/.env" ]
  refute_grep -qF 'could not move' <<<"$output"
  cmp "$PROXY/.env" "$BATS_TEST_TMPDIR/proxy.env"
  refute_grep -q ' pull$' "$STUB_TMP/docker.log"
  : >"$STUB_TMP/code_fail"
  run "$RC" update
  [ "$status" -eq 1 ]
  [[ "$output" == *"rc update: n8n could not move to this server's code either; run rc update again"* ]]
  # It runs only when the update cannot go on: an update that resolves leaves it to the app's own
  # hooks.
  rm "$STUB_TMP/inspect_fail" "$STUB_TMP/code.log"
  run "$RC" update
  [ "$status" -eq 0 ]
  [ ! -e "$STUB_TMP/code.log" ]
}

@test "a failed pull puts the image lines back with app_apply_env, so the next rc update that resolves nothing starts no image it never pulled" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\nKEEP=1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_apply_env() {
  printf 'apply %s\n' "$(grep '^N8N_IMAGE=' "$2")" >>"$STUB_TMP/hook.log"
  sed -i "s#^N8N_IMAGE=.*#$(grep '^N8N_IMAGE=' "$2")#" "$1"
}
app_update_code() { printf 'code %s\n' "$(grep '^N8N_IMAGE=' "$1")" >>"$STUB_TMP/hook.log"; }
APP
  # Run 1: the digests resolve, the pull fails.
  : >"$STUB_TMP/compose_pull_fail"
  run "$RC" update
  [ "$status" -eq 1 ]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  # The hook wrote the new image, then the one before.
  [ "$(sed -n 1p "$STUB_TMP/hook.log")" != "apply N8N_IMAGE=a@$ZEROS" ]
  [ "$(sed -n 2p "$STUB_TMP/hook.log")" = "apply N8N_IMAGE=a@$ZEROS" ]
  # Run 2: nothing resolves (Docker Hub's limit): app_update_code sees the image the app runs.
  rm -f "$STUB_TMP/compose_pull_fail"
  : >"$STUB_TMP/inspect_fail"
  : >"$STUB_TMP/hook.log"
  : >"$STUB_TMP/docker.log"
  run "$RC" update
  [ "$status" -eq 1 ]
  [ "$(cat "$STUB_TMP/hook.log")" = "code N8N_IMAGE=a@$ZEROS" ]
  refute_grep -q ' pull$' "$STUB_TMP/docker.log"
}

@test "a failed pull puts back only the image lines of an app without app_apply_env: a line written meanwhile is kept" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\nKEEP=1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cp "$PROXY/.env" "$BATS_TEST_TMPDIR/proxy.env"
  # Another change writes both files while the images are pulled; the pull then fails.
  printf '%s WRITTEN=1\n%s WRITTEN=2\n' "$DATA/.env" "$PROXY/.env" >"$STUB_TMP/pull_appends"
  : >"$STUB_TMP/compose_pull_fail"
  run "$RC" update
  [ "$status" -eq 1 ]
  [[ "$output" == *"the .env files name the images they named before"* ]]
  [ "$(cat "$DATA/.env")" = "$(cat "$BATS_TEST_TMPDIR/app.env")"$'\n'"WRITTEN=1" ]
  [ "$(cat "$PROXY/.env")" = "$(cat "$BATS_TEST_TMPDIR/proxy.env")"$'\n'"WRITTEN=2" ]
}

@test "a proxy image that cannot be pulled puts both .env files' image lines back before anything restarts" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cp "$PROXY/.env" "$BATS_TEST_TMPDIR/proxy.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_update_config() { echo config >>"$STUB_TMP/order.log"; }
APP
  : >"$STUB_TMP/proxy_pull_fail"
  run "$RC" update
  [ "$status" -eq 1 ]
  [[ "$output" == *"rc update: the new images could not all be pulled; the .env files name the images they named before and nothing was restarted, run rc update again"* ]]
  [ ! -e "$STUB_TMP/order.log" ]
  refute_grep -q ' up -d$' "$STUB_TMP/docker.log"
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cmp "$PROXY/.env" "$BATS_TEST_TMPDIR/proxy.env"
}

@test "rc update that can change no image still brings the base files to this code" {
  older_server
  : >"$STUB_TMP/inspect_fail"
  run "$RC" update
  [ "$status" -eq 1 ]
  [[ "$output" == *"no image changed"* ]]
  cmp "$MOTD_SRC" "$(p /etc/update-motd.d/99-vps-apps)"
  grep -qF '@status path /.well-known/rarecloud-app-status /.well-known/app-status' "$ETC/caddy/Caddyfile"
  refute_grep -q ' pull$\| up -d$' "$STUB_TMP/docker.log"
}

@test "the motd reads the status at login: link, status line and login hint" {
  mkdir -p "$(p /etc/update-motd.d)"
  printf 'keep' >"$(p /etc/update-motd.d/50-landscape-sysinfo)"
  # shellcheck source=../lib/steps.sh
  . "$BATS_TEST_DIRNAME/../lib/steps.sh"
  # shellcheck source=../base/80-motd.sh
  . "$BATS_TEST_DIRNAME/../base/80-motd.sh"
  base_motd
  script="$(p /etc/update-motd.d/99-vps-apps)"
  [ -x "$script" ]
  [ "$(cat "$(p /etc/update-motd.d/50-landscape-sysinfo)")" = keep ]
  run "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == *"https://app.example.com"* ]]
  [[ "$output" == *"Status: ready"* ]]
  [[ "$output" == *"password you set when you ordered"* ]]
  set_status installing
  run "$script"
  [[ "$output" == *"Status: installing"* ]]
  set_status failed:docker
  run "$script"
  [[ "$output" == *"Status: failed:docker"* ]]
}

@test "the motd never reads or prints the password file" {
  printf '%s' 'S3cretMarker-PW!9' >"$ETC/password"
  chmod 600 "$ETC/password"
  run "$MOTD_SRC"
  [ "$status" -eq 0 ]
  refute_grep -qF 'S3cretMarker' <<<"$output"
  # The text may name the password you set, the server's root password and where the generated
  # database and Valkey passwords are, never read one.
  refute_grep -q 'password' <(grep -v '^#' "$MOTD_SRC" |
    grep -v "password you set\|server's root password\|with the root password for the \(database\|Valkey\) password\.\"$\|\"  \(Database\|Valkey\) password: generated on this server")
}

@test "the motd prints nothing odd for a missing or hostile status file" {
  rm "$STATE/public/.well-known/app-status"
  run "$MOTD_SRC"
  [[ "$output" == *"Status: unknown"* ]]
  printf '%s' $'ready\e[31m$(id)' >"$STATE/public/.well-known/app-status"
  run "$MOTD_SRC"
  [[ "$output" == *"Status: unknown"* ]]
  refute_grep -q $'\e' <<<"$output"
}

# Servers are sold under other names than the installer's: the login message names no brand.
@test "the motd opens with a plain heading and names no brand, for every app" {
  local app
  for app in docker n8n nextcloud forgejo wordpress uptimekuma grafana openwebui qdrant postgresql mariadb valkey nodejs python ghrunner glrunner coolify hermes; do
    motd_for "$app"
    [ "${lines[0]}" = "App server" ]
    refute_grep -qi 'rare' <<<"$output"
  done
  refute_grep -qi 'rarecloud' <(grep -v 'rarecloud-app-status' "$MOTD_SRC")
}

# An older recipe's bootstrap writes the status under its old name, which then holds the latest
# value (lib/steps.sh).
@test "the motd and rc status read the old status file while it exists" {
  printf '%s' installing >"$STATE/public/.well-known/app-status"
  printf '%s' failed:timeout >"$STATE/public/.well-known/rarecloud-app-status"
  run "$MOTD_SRC"
  [[ "$output" == *"Status: failed:timeout"* ]]
  run "$RC" status
  [ "${lines[0]}" = "Status: failed:timeout" ]
  rm "$STATE/public/.well-known/rarecloud-app-status"
  run "$MOTD_SRC"
  [[ "$output" == *"Status: installing"* ]]
  run "$RC" status
  [ "${lines[0]}" = "Status: installing" ]
}

@test "valid_hostname enforces labels, 63 characters per label and 253 in total" {
  valid_hostname app.example.com
  valid_hostname a-b.c1.example.com
  label63="$(printf 'a%.0s' $(seq 63))"
  label64="$(printf 'a%.0s' $(seq 64))"
  valid_hostname "$label63.example.com"
  run valid_hostname "$label64.example.com"
  [ "$status" -ne 0 ]
  long="$(printf '%s.' $(seq 1 60 | sed 's/.*/abcd/'))com"
  [ "${#long}" -gt 253 ]
  run valid_hostname "$long"
  [ "$status" -ne 0 ]
  ok="$label63.$label63.$label63.example.com"
  [ "${#ok}" -le 253 ]
  valid_hostname "$ok"
  for bad in "" nodots -a.example.com a-.example.com A.example.com a..b.com "a b.example.com"; do
    run valid_hostname "$bad"
    [ "$status" -ne 0 ]
  done
}

@test "valid_ipv4 accepts dotted quads only" {
  valid_ipv4 203.0.113.7
  valid_ipv4 0.0.0.0
  for bad in "" 1.2.3 1.2.3.4.5 256.1.1.1 1.2.3.04x a.b.c.d "1.2.3.4 "; do
    run valid_ipv4 "$bad"
    [ "$status" -ne 0 ]
  done
}

@test "rc domain add refuses a label over 63 characters and a name over 253" {
  run "$RC" domain add "$(printf 'a%.0s' $(seq 64)).example.com"
  [ "$status" -eq 2 ]
  run "$RC" domain add "$(printf 'abcd.%.0s' $(seq 1 60))com"
  [ "$status" -eq 2 ]
  [ ! -e "$STUB_TMP/hook.log" ]
}

@test "rc domain add refuses the server's own host name" {
  run "$RC" domain add App.Example.com
  [ "$status" -eq 2 ]
  [[ "$output" == *"already"* ]]
  [ ! -e "$STUB_TMP/hook.log" ]
}

@test "RC_DNS_WAIT must be a number of seconds" {
  RC_DNS_WAIT=abc run "$RC" domain add late.example.com
  [ "$status" -eq 2 ]
  [ ! -e "$STUB_TMP/hook.log" ]
}

@test "rc status during the install prints the status and exits 0 without compose" {
  printf '%s' installing >"$STATE/public/.well-known/app-status"
  rm -f "$DATA/.env"
  run "$RC" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"Status: installing"* ]]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "rc status without docker installed yet still exits 0" {
  : >"$DATA/.env"
  printf '%s' installing >"$STATE/public/.well-known/app-status"
  # A PATH with the basic tools only: the runner may have a real docker in /usr/bin.
  mkdir -p "$BATS_TEST_TMPDIR/nobin"
  for t in bash env dirname readlink cat id sed grep mktemp date mkdir basename rm; do
    ln -sf "$(command -v "$t")" "$BATS_TEST_TMPDIR/nobin/$t"
  done
  run env PATH="$BATS_TEST_TMPDIR/nobin" "$RC" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"Status: installing"* ]]
}

@test "rc update writes neither .env when the proxy digest cannot be resolved" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=lucaslorentz/caddy-docker-proxy:2.13.1-alpine\n' "$ZEROS" >"$PROXY/.env"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cp "$PROXY/.env" "$BATS_TEST_TMPDIR/proxy.env"
  printf 'lucaslorentz' >"$STUB_TMP/inspect_fail_match"
  run "$RC" update
  [ "$status" -ne 0 ]
  grep -qF 'buildx imagetools inspect app/a:1' "$STUB_TMP/docker.log"
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cmp "$PROXY/.env" "$BATS_TEST_TMPDIR/proxy.env"
  refute_grep -q ' pull$' "$STUB_TMP/docker.log"
}

@test "rc domain add stops before any DNS wait or record when the app refuses the domain" {
  cat >>"$APPDIR/app.sh" <<'APP'
app_domain_check() { echo "this app takes no extra domain" >&2; return 1; }
APP
  run "$RC" domain add www.example.org
  [ "$status" -ne 0 ]
  [[ "$output" == *"this app takes no extra domain"* ]]
  [ ! -e "$ETC/domains" ]
  [ ! -e "$STUB_TMP/hook.log" ]
}

@test "rc reads app.env before the bootstrap's env file, so an empty VA_IP there does no harm" {
  printf 'APP=n8n\nMODE=pro\nVERSION=%s\nVA_IP=\nVA_HOST=app.example.com\n' \
    0123456789abcdef0123456789abcdef01234567 >"$ETC/env"
  printf 'APP=n8n\nMODE=pro\nVA_HOST=app.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  run "$RC" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"Host:   https://app.example.com"* ]]
  run "$RC" domain add shop.example.com
  [ "$status" -eq 0 ]
  [[ "$output" == *"Point an A record for shop.example.com to 203.0.113.7"* ]]
}

@test "rc reads app.env as data and never runs it" {
  printf 'APP=n8n\nVA_HOST=app.example.com\nVA_IP=203.0.113.7\n$(touch %s/pwned)\n' "$BATS_TEST_TMPDIR" >"$ETC/app.env"
  run "$RC" status
  [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/pwned" ]
}

@test "rc refuses an APP it does not know" {
  printf 'APP=foo\nMODE=\nVA_HOST=app.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  run "$RC" status
  [ "$status" -eq 1 ]
  [[ "$output" == *"has no valid APP"* ]]
}

# loads_app <app>: with app.env naming <app>, rc loads that app's own installed hooks (a stub that
# logs its name) and rc domain add reaches its app_domain_added.
loads_app() {
  local dir
  dir="$(p "/opt/vps-apps/current/apps/$1")"
  mkdir -p "$dir" "$(p "/opt/vps-apps-data/$1")"
  printf 'app_compose_files() { printf "%%s\\n" "%s/compose.yml"; }\n' "$dir" >"$dir/app.sh"
  printf 'app_domain_added() { printf "%%s %%s\\n" %s "$1" >>"$STUB_TMP/hook.log"; }\n' "$1" >>"$dir/app.sh"
  printf 'APP=%s\nMODE=\nVA_HOST=app.example.com\nVA_IP=203.0.113.7\n' "$1" >"$ETC/app.env"
  run "$RC" domain add shop.example.com
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB_TMP/hook.log")" = "$1 shop.example.com" ]
}

@test "rc takes APP=nextcloud and loads its hooks" {
  loads_app nextcloud
}

@test "rc takes APP=forgejo and loads its hooks" {
  loads_app forgejo
}

@test "rc takes APP=wordpress and loads its hooks" {
  loads_app wordpress
}

@test "rc takes APP=uptimekuma and loads its hooks" {
  loads_app uptimekuma
}

@test "rc takes APP=coolify and loads its hooks" {
  loads_app coolify
}

@test "rc takes APP=hermes and loads its hooks" {
  loads_app hermes
}

@test "rc takes APP=grafana and loads its hooks" {
  loads_app grafana
}

@test "rc takes APP=openwebui and loads its hooks" {
  loads_app openwebui
}

@test "rc takes APP=qdrant and loads its hooks" {
  loads_app qdrant
}

@test "rc takes APP=postgresql and loads its hooks" {
  loads_app postgresql
}

@test "rc takes APP=mariadb and loads its hooks" {
  loads_app mariadb
}

@test "rc takes APP=valkey and loads its hooks" {
  loads_app valkey
}

@test "rc takes APP=nodejs and loads its hooks" {
  loads_app nodejs
}

@test "rc takes APP=python and loads its hooks" {
  loads_app python
}

@test "rc takes APP=ghrunner and loads its hooks" {
  loads_app ghrunner
}

@test "rc takes APP=glrunner and loads its hooks" {
  loads_app glrunner
}

@test "the motd reads the host from app.env, and from the bootstrap's env file without it" {
  rm "$ETC/env"
  printf 'APP=n8n\nMODE=\nVA_HOST=other.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  run "$MOTD_SRC"
  [[ "$output" == *"Open: https://other.example.com"* ]]
  rm "$ETC/app.env"
  printf 'APP=n8n\nVA_HOST=app.example.com\n' >"$ETC/env"
  run "$MOTD_SRC"
  [[ "$output" == *"Open: https://app.example.com"* ]]
}

@test "the motd names the n8n owner email in the login hint, and only a plain address" {
  printf 'APP=n8n\nMODE=\nVA_HOST=app.example.com\nVA_IP=203.0.113.7\nADMIN_EMAIL=owner@example.org\n' >"$ETC/app.env"
  run "$MOTD_SRC"
  [[ "$output" == *"Login: owner@example.org, with the password you set when you ordered this server"* ]]
  printf 'APP=n8n\nMODE=\nVA_HOST=app.example.com\nVA_IP=203.0.113.7\nADMIN_EMAIL=%s\n' $'a\e[31m@example.org' >"$ETC/app.env"
  run "$MOTD_SRC"
  refute_grep -q $'\e' <<<"$output"
  [[ "$output" == *"Login: use the password you set when you ordered"* ]]
  printf 'APP=docker\nMODE=\nVA_HOST=app.example.com\nVA_IP=203.0.113.7\nADMIN_EMAIL=owner@example.org\n' >"$ETC/app.env"
  run "$MOTD_SRC"
  refute_grep -qF 'owner@example.org' <<<"$output"
}

# motd_for <app>: the login message of a server that runs <app>, with an owner email recorded.
motd_for() {
  printf 'APP=%s\nMODE=\nVA_HOST=app.example.com\nVA_IP=203.0.113.7\nADMIN_EMAIL=owner@example.org\n' "$1" >"$ETC/app.env"
  run "$MOTD_SRC"
  [ "$status" -eq 0 ]
}

@test "the motd names the Nextcloud login" {
  motd_for nextcloud
  [[ "$output" == *"  Login: admin, with the password you set when you ordered this server."* ]]
  refute_grep -qF 'owner@example.org' <<<"$output"
}

@test "the motd names the WordPress login page and login" {
  motd_for wordpress
  [[ "$output" == *"  Login: https://app.example.com/wp-admin/ as admin, with the password you set when you ordered this server."* ]]
  refute_grep -qF 'owner@example.org' <<<"$output"
}

@test "the motd names the Forgejo login and the git SSH port" {
  motd_for forgejo
  [[ "$output" == *"  Login: gitadmin, with the password you set when you ordered this server. Git over SSH: port 2222."* ]]
}

@test "the motd names the Uptime Kuma login" {
  motd_for uptimekuma
  [[ "$output" == *"  Login: admin, with the password you set when you ordered this server."* ]]
}

@test "the motd names the Grafana login and the Loki and Tempo push addresses, and their logins are not a generated one" {
  mkdir -p "$(p /root)"
  printf 'Loki push username: loki\nLoki push password: %s\n' "$(printf 'a%.0s' $(seq 48))" >"$(p /root/vps-apps-credentials.txt)"
  printf 'Tempo push username: tempo\nTempo push password: %s\n' "$(printf 'c%.0s' $(seq 48))" >>"$(p /root/vps-apps-credentials.txt)"
  motd_for grafana
  [[ "$output" == *"  Login: admin, with the password you set when you ordered this server."* ]]
  [[ "$output" == *"  Send logs to Loki: https://app.example.com/loki/api/v1/push, with the login in /root/vps-apps-credentials.txt"* ]]
  [[ "$output" == *"  Send traces to Tempo over OTLP: https://app.example.com/v1/traces, with the login in /root/vps-apps-credentials.txt"* ]]
  refute_grep -qF "$(printf 'c%.0s' $(seq 48))" <<<"$output"
  refute_grep -q "does not meet" <<<"$output"
  refute_grep -qF "$(printf 'a%.0s' $(seq 48))" <<<"$output"
  printf 'Password: %s\n' "$(printf 'b%.0s' $(seq 16))" >>"$(p /root/vps-apps-credentials.txt)"
  motd_for grafana
  [[ "$output" == *"  The password you set does not meet the app's password rules: the generated login is in /root/vps-apps-credentials.txt"* ]]
  refute_grep -q "Login:" <<<"$output"
  refute_grep -qF "$(printf 'b%.0s' $(seq 16))" <<<"$output"
}

@test "the motd names the Coolify login, the owner email" {
  motd_for coolify
  [[ "$output" == *"  Login: owner@example.org, with the password you set when you ordered this server."* ]]
}

@test "the motd names the Open WebUI login, the owner email" {
  motd_for openwebui
  [[ "$output" == *"  Login: owner@example.org, with the password you set when you ordered this server."* ]]
}

@test "the motd names the Qdrant server page and dashboard, and always points to the credentials file for the generated API key" {
  local hint="  API key: generated on this server, on the server page and in /root/vps-apps-credentials.txt"
  motd_for qdrant
  [[ "$output" == *"$hint"* ]]
  [[ "$output" == *"  Server page: https://app.example.com/_server/, log in with the server's root password"* ]]
  [[ "$output" == *"  Dashboard: https://app.example.com/dashboard"* ]]
  refute_grep -q 'Login:' <<<"$output"
  refute_grep -q 'ordered' <<<"$output"
  refute_grep -qF 'owner@example.org' <<<"$output"
  mkdir -p "$(p /root)"
  printf 'Dashboard: https://app.example.com/dashboard\nAPI key: %s\n' "$(printf 'd%.0s' $(seq 64))" >"$(p /root/vps-apps-credentials.txt)"
  motd_for qdrant
  [[ "$output" == *"$hint"* ]]
  [[ "$output" == *"  Dashboard: https://app.example.com/dashboard"* ]]
  refute_grep -q 'does not meet' <<<"$output"
  refute_grep -qF "$(printf 'd%.0s' $(seq 64))" <<<"$output"
}

@test "the motd sends a PostgreSQL customer to the server page for the database password, and never prints it" {
  local hint="  Log in to https://app.example.com/_server/ with the root password for the database password."
  motd_for postgresql
  [[ "$output" == *"$hint"* ]]
  refute_grep -q 'Login:' <<<"$output"
  refute_grep -q 'ordered' <<<"$output"
  refute_grep -qF 'owner@example.org' <<<"$output"
  # The password is always generated, so the credentials file holds it: that is not a password
  # that broke the rules, and the password itself is never printed.
  mkdir -p "$(p /root)"
  printf 'PostgreSQL user: admin\nPassword: %s\n' "$(printf 'e%.0s' $(seq 64))" >"$(p /root/vps-apps-credentials.txt)"
  motd_for postgresql
  [[ "$output" == *"$hint"* ]]
  refute_grep -q 'does not meet' <<<"$output"
  refute_grep -qF "$(printf 'e%.0s' $(seq 64))" <<<"$output"
}

@test "the motd sends a MariaDB customer to the server page for the database password, and never prints it" {
  local hint="  Log in to https://app.example.com/_server/ with the root password for the database password."
  motd_for mariadb
  [[ "$output" == *"$hint"* ]]
  refute_grep -q 'Login:' <<<"$output"
  refute_grep -q 'ordered' <<<"$output"
  refute_grep -qF 'owner@example.org' <<<"$output"
  mkdir -p "$(p /root)"
  printf 'MariaDB user: admin\nPassword: %s\n' "$(printf 'e%.0s' $(seq 64))" >"$(p /root/vps-apps-credentials.txt)"
  motd_for mariadb
  [[ "$output" == *"$hint"* ]]
  refute_grep -q 'does not meet' <<<"$output"
  refute_grep -qF "$(printf 'e%.0s' $(seq 64))" <<<"$output"
}

@test "the motd sends a Valkey customer to the server page for the Valkey password, and never prints it" {
  local hint="  Log in to https://app.example.com/_server/ with the root password for the Valkey password."
  motd_for valkey
  [[ "$output" == *"$hint"* ]]
  refute_grep -q 'Login:' <<<"$output"
  refute_grep -q 'ordered' <<<"$output"
  refute_grep -qF 'owner@example.org' <<<"$output"
  mkdir -p "$(p /root)"
  printf 'User: app\nPassword: %s\n' "$(printf 'e%.0s' $(seq 64))" >"$(p /root/vps-apps-credentials.txt)"
  motd_for valkey
  [[ "$output" == *"$hint"* ]]
  refute_grep -q 'does not meet' <<<"$output"
  refute_grep -qF "$(printf 'e%.0s' $(seq 64))" <<<"$output"
}

@test "the motd names the runner page login, the root password, and where to register, for each runner app" {
  motd_for ghrunner
  [[ "$output" == *"  Login: the server's root password, the one root uses over SSH."* ]]
  [[ "$output" == *"  Register the runner: https://app.example.com/, with a runner registration token from GitHub."* ]]
  refute_grep -qF 'owner@example.org' <<<"$output"
  motd_for glrunner
  [[ "$output" == *"  Login: the server's root password, the one root uses over SSH."* ]]
  [[ "$output" == *"  Register the runner: https://app.example.com/, with a runner authentication token (glrt-) from GitLab."* ]]
  refute_grep -q 'GitHub' <<<"$output"
}

@test "the motd names the Hermes setup page, its root password login, and rc hermes setup for the rest" {
  motd_for hermes
  [[ "$output" == *"  Login: the server's root password, the one root uses over SSH."* ]]
  [[ "$output" == *"  Set up your agent: https://app.example.com/, with an AI provider key and a Telegram, Discord or Slack bot."* ]]
  [[ "$output" == *"  Anything else (other providers, more chat platforms): rc hermes setup"* ]]
  refute_grep -qF 'owner@example.org' <<<"$output"
  mkdir -p "$(p /root)"
  printf 'Username: admin\nPassword: %s\n' "$(printf 'c%.0s' $(seq 35))" >"$(p /root/vps-apps-credentials.txt)"
  motd_for hermes
  [[ "$output" == *"  Login: the server's root password, the one root uses over SSH."* ]]
  refute_grep -q 'does not meet' <<<"$output"
}

@test "on a runner server the motd names the root password even when an earlier release left a generated login" {
  local app
  mkdir -p "$(p /root)"
  printf 'Username: admin\nPassword: %s\n' "$(printf 'c%.0s' $(seq 35))" >"$(p /root/vps-apps-credentials.txt)"
  for app in ghrunner glrunner; do
    motd_for "$app"
    [[ "$output" == *"  Login: the server's root password, the one root uses over SSH."* ]]
    [[ "$output" == *"  Register the runner: https://app.example.com/, with a"* ]]
    refute_grep -q 'does not meet' <<<"$output"
    refute_grep -qF "$(printf 'c%.0s' $(seq 35))" <<<"$output"
  done
}

@test "the motd points to the credentials file before any login hint, for every app" {
  local app
  mkdir -p "$(p /root)"
  : >"$(p /root/vps-apps-credentials.txt)"
  for app in n8n nextcloud forgejo wordpress uptimekuma openwebui coolify; do
    motd_for "$app"
    [[ "$output" == *"  The password you set does not meet the app's password rules: the generated login is in /root/vps-apps-credentials.txt"* ]]
    refute_grep -q 'Login:' <<<"$output"
    refute_grep -q 'n8n' <<<"$output"
  done
}

# docker_server: rc on a Docker server. A docker stand-in first on PATH logs every call like the
# shared stub and answers "ps -a" from $STUB_TMP/ps (one line per container: name, image, state,
# status and compose project, tab separated), "container inspect" for the names in it, and
# "compose ... config --services" with the landing page's service.
docker_server() {
  local dir
  dir="$(p /opt/vps-apps/current/apps/docker)"
  mkdir -p "$dir" "$(p /opt/vps-apps-data/docker)" "$BATS_TEST_TMPDIR/bin"
  : >"$(p /opt/vps-apps-data/docker/.env)"
  printf 'app_compose_files() { printf "%%s\n" "%s/compose.yml"; }\napp_domain_added() { :; }\n' "$dir" >"$dir/app.sh"
  printf 'APP=docker\nMODE=\nVA_HOST=app.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  cat >"$BATS_TEST_TMPDIR/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
case "$1 $2" in
  "ps -a") cat "$STUB_TMP/ps" 2>/dev/null ;;
  "container inspect") cut -f1 "$STUB_TMP/ps" 2>/dev/null | grep -qxF -- "${*: -1}" ;;
  compose*) [[ " $* " != *" config --services"* ]] || echo landing ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  printf '%s\t%s\t%s\t%s\t%s\n' \
    vps-apps-docker-landing-1 caddy:2-alpine running 'Up 3 days' vps-apps-docker \
    vps-apps-proxy-caddy-1 lucaslorentz/caddy-docker-proxy running 'Up 3 days' vps-apps-proxy \
    myapp-app-1 nginx:1 running 'Up 2 hours' myapp \
    worker example/worker:2 exited 'Exited (1) 3 minutes ago' '' >"$STUB_TMP/ps"
}

@test "rc status on a Docker server also lists the customer's containers and marks the stopped ones" {
  docker_server
  run "$RC" status
  [ "$status" -eq 0 ]
  grep -qE "compose -f .*/docker/compose\.yml --env-file .*/opt/vps-apps-data/docker/\.env ps$" "$STUB_TMP/docker.log"
  [[ "$output" == *"Your containers:"* ]]
  grep -qE '^ *myapp-app-1 +nginx:1 +Up 2 hours *$' <<<"$output"
  grep -qE '^ *worker +example/worker:2 +Exited \(1\) 3 minutes ago +stopped$' <<<"$output"
  [[ "$output" == *"rc logs worker"* ]]
  # The stacks the installer runs are not the customer's.
  refute_grep -q 'vps-apps-proxy-caddy-1' <<<"$output"
  refute_grep -q 'vps-apps-docker-landing-1' <<<"$output"
}

@test "rc status on a Docker server without containers of its own says where to start" {
  docker_server
  sed -i '/\tmyapp$/d; /\t$/d' "$STUB_TMP/ps"
  run "$RC" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"Your containers: none yet"* ]]
}

@test "rc status on any other app asks docker only about the app's own stack" {
  : >"$DATA/.env"
  run "$RC" status
  [ "$status" -eq 0 ]
  refute_grep -q '^ps -a' "$STUB_TMP/docker.log"
  [[ "$output" != *"Your containers"* ]]
}

@test "rc logs alone on a Docker server explains the choices and follows nothing" {
  docker_server
  run "$RC" logs
  [ "$status" -eq 0 ]
  [[ "$output" == *"rc logs <container>"* ]]
  [[ "$output" == *"myapp-app-1"* ]]
  [[ "$output" == *"worker"* ]]
  [[ "$output" == *"rc logs landing"* ]]
  refute_grep -q 'logs --tail' "$STUB_TMP/docker.log"
}

@test "rc logs <container> on a Docker server follows that container's logs" {
  docker_server
  run "$RC" logs myapp-app-1
  [ "$status" -eq 0 ]
  grep -qxF 'logs --tail 200 -f myapp-app-1' "$STUB_TMP/docker.log"
}

@test "rc logs landing on a Docker server follows the landing page through compose" {
  docker_server
  run "$RC" logs landing
  [ "$status" -eq 0 ]
  grep -qE -- '--env-file .*/docker/\.env logs --tail 200 -f landing$' "$STUB_TMP/docker.log"
  refute_grep -qx 'logs --tail 200 -f landing' "$STUB_TMP/docker.log"
}

@test "rc logs container:<name> on a Docker server reaches the customer's container even when it is named landing" {
  docker_server
  printf '%s\t%s\t%s\t%s\t%s\n' landing nginx:1 running 'Up 1 hour' '' >>"$STUB_TMP/ps"
  run "$RC" logs container:landing
  [ "$status" -eq 0 ]
  grep -qxF 'logs --tail 200 -f landing' "$STUB_TMP/docker.log"
  refute_grep -q 'compose .* logs' "$STUB_TMP/docker.log"
  run "$RC" logs container:nosuch
  [ "$status" -eq 1 ]
  [[ "$output" == *"no container named nosuch"* ]]
}

@test "rc logs alone on a Docker server says that landing is the installer's page and how to reach a container of that name" {
  docker_server
  run "$RC" logs
  [ "$status" -eq 0 ]
  [[ "$output" == *"rc logs landing"*"the installer's page"* ]]
  [[ "$output" == *"rc logs container:<name>"* ]]
}

@test "rc logs refuses a container: form without a valid name, and on a server that is not a Docker server" {
  docker_server
  for bad in container: container:-x 'container:a;b'; do
    run "$RC" logs "$bad"
    [ "$status" -eq 2 ]
  done
  printf 'APP=n8n\nMODE=\nVA_HOST=app.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  : >"$DATA/.env"
  run "$RC" logs container:x
  [ "$status" -eq 2 ]
  [[ "$output" == *"only on a Docker server"* ]]
  refute_grep -q 'logs' "$STUB_TMP/docker.log"
}

@test "rc logs refuses extra arguments with the usage line" {
  docker_server
  run "$RC" logs myapp-app-1 worker
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage: rc"* ]]
  [[ "$output" == *"rc logs [service]"* ]]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "rc logs on a Docker server says so when no container has that name" {
  docker_server
  run "$RC" logs nosuch
  [ "$status" -eq 1 ]
  [[ "$output" == *"no container or service named nosuch"* ]]
  refute_grep -q 'logs --tail' "$STUB_TMP/docker.log"
}

# ready_hook: the stub app gets a ready check that logs each call and passes unless
# $STUB_TMP/not_ready exists.
ready_hook() {
  cat >>"$APPDIR/app.sh" <<'APP'
app_ready_check() { echo "check $VA_HOST" >>"$STUB_TMP/ready.log"; [ ! -e "$STUB_TMP/not_ready" ]; }
APP
}

@test "rc restart restarts the app's containers, then waits for the app's own ready check" {
  ready_hook
  : >"$DATA/.env"
  run "$RC" restart
  [ "$status" -eq 0 ]
  # stop, then start: the app goes down before its database, and comes up after it.
  grep -qE "^compose -f .*/n8n/compose\.yml -f .*/n8n/compose\.expose\.yml --env-file .*/opt/vps-apps-data/n8n/\.env stop$" "$STUB_TMP/docker.log"
  [ "$(grep -nE ' stop$' "$STUB_TMP/docker.log" | head -n 1 | cut -d: -f1)" -lt "$(grep -nE ' start$' "$STUB_TMP/docker.log" | head -n 1 | cut -d: -f1)" ]
  [ "$(grep -cE ' restart$' "$STUB_TMP/docker.log" || true)" = 0 ]
  grep -qxF 'check app.example.com' "$STUB_TMP/ready.log"
  [ "${lines[-1]}" = ready ]
  # The proxy and the images are left alone.
  refute_grep -qE 'pull|up -d|proxy' "$STUB_TMP/docker.log"
}

@test "rc restart exits 1 and says so when the app does not answer in time" {
  ready_hook
  : >"$STUB_TMP/not_ready"
  run env RC_RESTART_WAIT=1 RC_RESTART_INTERVAL=0 "$RC" restart
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not answer on https://app.example.com"* ]]
  [[ "$output" == *"rc logs"* ]]
  grep -q ' start$' "$STUB_TMP/docker.log"
}

@test "rc restart refuses while the install is still running, and touches nothing" {
  ready_hook
  printf '%s' installing >"$STATE/public/.well-known/app-status"
  printf '%s' installing >"$STATE/site-mode"
  run "$RC" restart
  [ "$status" -eq 1 ]
  [[ "$output" == *"the install is still running"* ]]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "rc restart refuses before the app serves on its domain" {
  ready_hook
  printf '%s' failed:app_expose >"$STATE/public/.well-known/app-status"
  printf '%s' failed >"$STATE/site-mode"
  run "$RC" restart
  [ "$status" -eq 1 ]
  [[ "$output" == *"not serving yet"* ]]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "rc restart after a failed ready check of the install still restarts" {
  ready_hook
  printf '%s' failed:ready-check >"$STATE/public/.well-known/app-status"
  run "$RC" restart
  [ "$status" -eq 0 ]
  grep -q ' start$' "$STUB_TMP/docker.log"
}

@test "rc restart takes no argument and RC_RESTART_WAIT must be a number" {
  run "$RC" restart n8n
  [ "$status" -eq 2 ]
  run env RC_RESTART_WAIT=soon "$RC" restart
  [ "$status" -eq 2 ]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "rc restart prefers the app's app_restart_check over its ready check" {
  ready_hook
  cat >>"$APPDIR/app.sh" <<'APP'
app_restart_check() { echo restart-check >>"$STUB_TMP/ready.log"; }
APP
  : >"$DATA/.env"
  run "$RC" restart
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB_TMP/ready.log")" = restart-check ]
}

@test "rc restart stops waiting at once when the app's check says it will not start (VA_RESTART_REFUSED), with the app's reason" {
  ready_hook
  cat >>"$APPDIR/app.sh" <<'APP'
app_restart_check() {
  echo restart-check >>"$STUB_TMP/ready.log"
  echo "rc restart: the app does not start: its settings are refused" >&2
  return "$VA_RESTART_REFUSED"
}
APP
  : >"$DATA/.env"
  run env RC_RESTART_WAIT=300 RC_RESTART_INTERVAL=5 "$RC" restart
  [ "$status" -eq 1 ]
  [ "$(cat "$STUB_TMP/ready.log")" = restart-check ]
  [ "${lines[-1]}" = "rc restart: the app does not start: its settings are refused" ]
  [[ "$output" != *"does not answer on"* ]]
  # A check that fails otherwise prints nothing while rc restart waits.
  cat >>"$APPDIR/app.sh" <<'APP'
app_restart_check() { echo "a line no one should see" >&2; return 1; }
APP
  run env RC_RESTART_WAIT=0 RC_RESTART_INTERVAL=0 "$RC" restart
  [ "$status" -eq 1 ]
  [[ "$output" != *"a line no one should see"* ]]
  [[ "$output" == *"does not answer on https://app.example.com"* ]]
}

@test "rc restart lets an app with an app_restart hook restart itself, then waits for its check" {
  ready_hook
  cat >>"$APPDIR/app.sh" <<'APP'
app_restart() { echo app-restart >>"$STUB_TMP/ready.log"; echo "its database was not restarted"; }
APP
  : >"$DATA/.env"
  run "$RC" restart
  [ "$status" -eq 0 ]
  [ "$(paste -sd ' ' - <"$STUB_TMP/ready.log")" = "app-restart check app.example.com" ]
  [[ "$output" == *"its database was not restarted"* ]]
  refute_grep -qE ' (stop|start)$' "$STUB_TMP/docker.log"
}

@test "rc restart fails when the app's app_restart hook fails" {
  ready_hook
  cat >>"$APPDIR/app.sh" <<'APP'
app_restart() { return 1; }
APP
  : >"$DATA/.env"
  run "$RC" restart
  [ "$status" -eq 1 ]
  [ ! -e "$STUB_TMP/ready.log" ]
}

# runner_server <ghrunner|glrunner>: rc on a runner server whose ready check could never pass after
# the install (it needs the install's password file), with a curl stand-in first on PATH that logs
# its arguments and answers the HTTP code in $STUB_TMP/page_code (exit 0), or exits with the code in
# $STUB_TMP/page_rc and prints 000, as curl does on a connection error.
runner_server() {
  local dir
  dir="$(p "/opt/vps-apps/current/apps/$1")"
  mkdir -p "$dir" "$(p "/opt/vps-apps-data/$1")" "$BATS_TEST_TMPDIR/bin"
  : >"$(p "/opt/vps-apps-data/$1/.env")"
  cat >"$dir/app.sh" <<APP
app_compose_files() { printf '%s\n' "$dir/compose.yml"; }
app_domain_added() { :; }
app_ready_check() { echo ready-check >>"\$STUB_TMP/ready.log"; return 1; }
APP
  printf 'APP=%s\nMODE=\nVA_HOST=app.example.com\nVA_IP=203.0.113.7\n' "$1" >"$ETC/app.env"
  cat >"$BATS_TEST_TMPDIR/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_TMP/curl.log"
if [ -f "$STUB_TMP/page_rc" ]; then printf 000; exit "$(cat "$STUB_TMP/page_rc")"; fi
printf '%s' "$(cat "$STUB_TMP/page_code" 2>/dev/null || echo 200)"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

@test "rc restart on a GitHub runner server waits for the page alone and names the runner's own unit" {
  runner_server ghrunner
  for code in 401 303 200; do
    printf '%s' "$code" >"$STUB_TMP/page_code"
    run env RC_RESTART_WAIT=2 RC_RESTART_INTERVAL=0 "$RC" restart
    [ "$status" -eq 0 ]
    [ "${lines[-1]}" = ready ]
  done
  [ ! -e "$STUB_TMP/ready.log" ]
  grep -qE -- "--resolve app\.example\.com:443:127\.0\.0\.1 .*https://app\.example\.com/" "$STUB_TMP/curl.log"
  [[ "$output" == *"the runner service itself was not restarted"* ]]
  [[ "$output" == *"systemctl restart vps-apps-ghrunner.service"* ]]
  grep -q ' start$' "$STUB_TMP/docker.log"
}

@test "rc restart on a GitLab runner server restarts the runner's container and needs no unit" {
  runner_server glrunner
  printf 303 >"$STUB_TMP/page_code"
  run env RC_RESTART_WAIT=2 RC_RESTART_INTERVAL=0 "$RC" restart
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = ready ]
  [ ! -e "$STUB_TMP/ready.log" ]
  [[ "$output" != *"systemctl"* ]]
}

@test "rc restart on a runner server fails while the page answers a 5xx or not at all" {
  runner_server ghrunner
  printf 502 >"$STUB_TMP/page_code"
  run env RC_RESTART_WAIT=1 RC_RESTART_INTERVAL=0 "$RC" restart
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not answer on https://app.example.com"* ]]
  printf 7 >"$STUB_TMP/page_rc"
  run env RC_RESTART_WAIT=1 RC_RESTART_INTERVAL=0 "$RC" restart
  [ "$status" -eq 1 ]
  [ ! -e "$STUB_TMP/ready.log" ]
}

@test "the rc usage names rc restart" {
  run "$RC"
  [ "$status" -eq 2 ]
  grep -qE '^  rc restart +restart' <<<"$output"
}

# nextcloud_server: rc on a Nextcloud server, with a docker stand-in first on PATH that writes each
# argument of every call on a line of its own to $STUB_TMP/docker.args, so word boundaries show.
nextcloud_server() {
  local dir
  dir="$(p /opt/vps-apps/current/apps/nextcloud)"
  mkdir -p "$dir" "$(p /opt/vps-apps-data/nextcloud)" "$BATS_TEST_TMPDIR/bin"
  : >"$(p /opt/vps-apps-data/nextcloud/.env)"
  printf 'app_compose_files() { printf "%%s\n" "%s/compose.yml"; }\napp_domain_added() { :; }\n' "$dir" >"$dir/app.sh"
  printf 'APP=nextcloud\nMODE=\nVA_HOST=app.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  cat >"$BATS_TEST_TMPDIR/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
{ printf '%s\n' "$@"; echo ---; } >>"$STUB_TMP/docker.args"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

@test "rc occ runs occ in the Nextcloud container as www-data, with each argument as it was given" {
  nextcloud_server
  run "$RC" occ config:system:get 'a b;c' '$(id)' --output=json
  [ "$status" -eq 0 ]
  # Without a terminal, as here, no TTY is asked for.
  diff <(sed -n '/exec/,/---/p' "$STUB_TMP/docker.args") - <<'WANT'
exec
-T
-u
www-data
nextcloud
php
occ
config:system:get
a b;c
$(id)
--output=json
---
WANT
  grep -qE '^compose -f .*/nextcloud/compose\.yml --env-file .*/opt/vps-apps-data/nextcloud/\.env exec ' "$STUB_TMP/docker.log"
}

@test "rc occ on any other app says it is Nextcloud's command and runs nothing" {
  : >"$DATA/.env"
  run "$RC" occ status
  [ "$status" -eq 2 ]
  [[ "$output" == *"Nextcloud"* ]]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "rc occ refuses while the install is still running" {
  nextcloud_server
  printf '%s' installing >"$STATE/public/.well-known/app-status"
  run "$RC" occ status
  [ "$status" -eq 1 ]
  [[ "$output" == *"the install is still running"* ]]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "the rc usage names rc occ" {
  run "$RC"
  [ "$status" -eq 2 ]
  grep -qE '^  rc occ <args\.\.\.> +Nextcloud' <<<"$output"
}

@test "rc occ ends with occ's own exit code" {
  nextcloud_server
  printf 'exit 3\n' >>"$BATS_TEST_TMPDIR/bin/docker"
  run "$RC" occ status --exit-code
  [ "$status" -eq 3 ]
}

# postgresql_server: rc on a PostgreSQL server, with nextcloud_server's docker stand-in (each
# argument of every call on a line of its own in $STUB_TMP/docker.args).
postgresql_server() {
  local dir
  dir="$(p /opt/vps-apps/current/apps/postgresql)"
  mkdir -p "$dir" "$(p /opt/vps-apps-data/postgresql)" "$BATS_TEST_TMPDIR/bin"
  : >"$(p /opt/vps-apps-data/postgresql/.env)"
  printf 'app_compose_files() { printf "%%s\n" "%s/compose.yml"; }\napp_domain_added() { :; }\n' "$dir" >"$dir/app.sh"
  printf 'APP=postgresql\nMODE=\nVA_HOST=db.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  cat >"$BATS_TEST_TMPDIR/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
{ printf '%s\n' "$@"; echo ---; } >>"$STUB_TMP/docker.args"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

@test "rc psql runs psql in the PostgreSQL container as the superuser, with each argument as it was given" {
  postgresql_server
  run "$RC" psql -d mydb -c 'CREATE EXTENSION vector' '$(id)'
  [ "$status" -eq 0 ]
  # Without a terminal, as here, no TTY is asked for.
  diff <(sed -n '/exec/,/---/p' "$STUB_TMP/docker.args") - <<'WANT'
exec
-T
-u
postgres
postgres
psql
-d
mydb
-c
CREATE EXTENSION vector
$(id)
---
WANT
  grep -qE '^compose -f .*/postgresql/compose\.yml --env-file .*/opt/vps-apps-data/postgresql/\.env exec ' "$STUB_TMP/docker.log"
}

@test "rc psql on any other app says it is PostgreSQL's command and runs nothing" {
  : >"$DATA/.env"
  run "$RC" psql -c 'SELECT 1'
  [ "$status" -eq 2 ]
  [[ "$output" == *"PostgreSQL"* ]]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "rc psql refuses while the install is still running" {
  postgresql_server
  printf '%s' installing >"$STATE/public/.well-known/app-status"
  run "$RC" psql
  [ "$status" -eq 1 ]
  [[ "$output" == *"the install is still running"* ]]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "rc psql ends with psql's own exit code" {
  postgresql_server
  printf 'exit 3\n' >>"$BATS_TEST_TMPDIR/bin/docker"
  run "$RC" psql -c 'SELECT broken'
  [ "$status" -eq 3 ]
}

@test "the rc usage names rc psql" {
  run "$RC"
  [ "$status" -eq 2 ]
  grep -qE '^  rc psql \[args\.\.\.\] +PostgreSQL only' <<<"$output"
}

# postgresql_status_server <days>: a PostgreSQL server with the real app code installed and, for a
# number of days, a certificate in tls/ that expires that many days from now (none for "none").
postgresql_status_server() {
  local apps data
  apps="$(p /opt/vps-apps/current/apps)"
  data="$(p /opt/vps-apps-data/postgresql)"
  mkdir -p "$apps" "$data/tls"
  ln -sfn "$BATS_TEST_DIRNAME/../apps/postgresql" "$apps/postgresql"
  ln -sfn "$BATS_TEST_DIRNAME/../apps/_page-common" "$apps/_page-common"
  : >"$data/.env"
  printf 'APP=postgresql\nMODE=\nVA_HOST=db.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  if [ "$1" != none ]; then
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$data/tls/server.key" \
      -out "$data/tls/server.crt" -subj /CN=db.example.com -days "$1" 2>/dev/null
  fi
}

@test "rc status on a PostgreSQL server prints when the certificate expires, and warns under 14 days" {
  postgresql_status_server 60
  run "$RC" status
  [ "$status" -eq 0 ]
  grep -qxF "TLS certificate: valid until $(date -u -d '+60 days' +%F)" <<<"$output"
  refute_grep -q '^Warning' <<<"$output"
  postgresql_status_server 13
  run "$RC" status
  [ "$status" -eq 0 ]
  grep -qxF "TLS certificate: valid until $(date -u -d '+13 days' +%F)" <<<"$output"
  grep -qxF "Warning: the certificate expires in 13 days; check that the server's name still points here." <<<"$output"
  # After the app's containers.
  grep -qE " ps$" "$STUB_TMP/docker.log"
}

@test "rc status on a PostgreSQL server without a certificate yet says so in one line" {
  postgresql_status_server none
  run "$RC" status
  [ "$status" -eq 0 ]
  grep -qxF 'TLS certificate: not installed yet' <<<"$output"
  refute_grep -q '^Warning' <<<"$output"
}

# mariadb_server: rc on a MariaDB server, with nextcloud_server's docker stand-in (each argument of
# every call on a line of its own in $STUB_TMP/docker.args).
mariadb_server() {
  local dir
  dir="$(p /opt/vps-apps/current/apps/mariadb)"
  mkdir -p "$dir" "$(p /opt/vps-apps-data/mariadb)" "$BATS_TEST_TMPDIR/bin"
  : >"$(p /opt/vps-apps-data/mariadb/.env)"
  printf 'app_compose_files() { printf "%%s\n" "%s/compose.yml"; }\napp_domain_added() { :; }\n' "$dir" >"$dir/app.sh"
  printf 'APP=mariadb\nMODE=\nVA_HOST=db.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  cat >"$BATS_TEST_TMPDIR/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
{ printf '%s\n' "$@"; echo ---; } >>"$STUB_TMP/docker.args"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

@test "rc mariadb runs the client in the MariaDB container as root over the socket, with each argument as it was given" {
  mariadb_server
  run "$RC" mariadb -e 'CREATE DATABASE reports' '$(id)'
  [ "$status" -eq 0 ]
  # Without a terminal, as here, no TTY is asked for. The client logs in as root by unix_socket: no
  # password, no option file, and no TLS on the socket, so an expired certificate never locks root
  # out.
  diff <(sed -n '/exec/,/---/p' "$STUB_TMP/docker.args") - <<'WANT'
exec
-T
mariadb
mariadb
--no-defaults
--protocol=socket
--skip-ssl
-u
root
-e
CREATE DATABASE reports
$(id)
---
WANT
  grep -qE '^compose -f .*/mariadb/compose\.yml --env-file .*/opt/vps-apps-data/mariadb/\.env exec ' "$STUB_TMP/docker.log"
}

@test "rc mariadb on any other app says it is MariaDB's command and runs nothing" {
  : >"$DATA/.env"
  run "$RC" mariadb -e 'SELECT 1'
  [ "$status" -eq 2 ]
  [[ "$output" == *"MariaDB"* ]]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "rc mariadb refuses while the install is still running" {
  mariadb_server
  printf '%s' installing >"$STATE/public/.well-known/app-status"
  run "$RC" mariadb
  [ "$status" -eq 1 ]
  [[ "$output" == *"the install is still running"* ]]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "rc mariadb ends with the client's own exit code" {
  mariadb_server
  printf 'exit 3\n' >>"$BATS_TEST_TMPDIR/bin/docker"
  run "$RC" mariadb -e 'SELECT broken'
  [ "$status" -eq 3 ]
}

@test "the rc usage names rc mariadb" {
  run "$RC"
  [ "$status" -eq 2 ]
  grep -qE '^  rc mariadb \[args\.\.\.\] +MariaDB only' <<<"$output"
}

# valkey_server: rc on a Valkey server with the real app code installed, the generated password in
# the credentials file, the policy in the .env, and nextcloud_server's docker stand-in (each argument
# of every call on a line of its own in $STUB_TMP/docker.args, and its environment's REDISCLI_AUTH in
# $STUB_TMP/docker.auth).
VK_PW="$(printf 'a%.0s' $(seq 64))"
valkey_server() {
  local apps data
  apps="$(p /opt/vps-apps/current/apps)"
  data="$(p /opt/vps-apps-data/valkey)"
  mkdir -p "$apps" "$data" "$(p /root)" "$BATS_TEST_TMPDIR/bin"
  ln -sfn "$BATS_TEST_DIRNAME/../apps/valkey" "$apps/valkey"
  ln -sfn "$BATS_TEST_DIRNAME/../apps/_page-common" "$apps/_page-common"
  printf 'VALKEY_MAXMEMORY=350mb\nVALKEY_MAXMEMORY_POLICY=noeviction\n' >"$data/.env"
  printf 'Host: db.example.com\nPort: 6379\nUser: app\nPassword: %s\n' "$VK_PW" >"$(p /root/vps-apps-credentials.txt)"
  printf 'APP=valkey\nMODE=\nVA_HOST=db.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  cat >"$BATS_TEST_TMPDIR/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
{ printf '%s\n' "$@"; echo ---; } >>"$STUB_TMP/docker.args"
printf '%s\n' "${REDISCLI_AUTH:-}" >>"$STUB_TMP/docker.auth"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

@test "rc valkey runs valkey-cli as app over the socket, the password in its environment only, each argument as given, with -e so a refusal exits non-zero" {
  valkey_server
  run "$RC" valkey SET greeting '$(id)'
  [ "$status" -eq 0 ]
  diff <(sed -n '/exec/,/---/p' "$STUB_TMP/docker.args") - <<'WANT'
exec
-T
-e
REDISCLI_AUTH
valkey
valkey-cli
-s
/run/valkey/valkey.sock
--user
app
-e
SET
greeting
$(id)
---
WANT
  grep -qE '^compose -f .*/valkey/compose\.(setup\.)?yml .*--env-file .*/opt/vps-apps-data/valkey/\.env exec ' "$STUB_TMP/docker.log"
  # The password reached docker in its environment, and is on no command line.
  grep -qxF "$VK_PW" "$STUB_TMP/docker.auth"
  refute_grep -qF "$VK_PW" "$STUB_TMP/docker.log"
}

@test "rc valkey on any other app says it is Valkey's command and runs nothing" {
  : >"$DATA/.env"
  run "$RC" valkey PING
  [ "$status" -eq 2 ]
  [[ "$output" == *"Valkey"* ]]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "rc valkey refuses while the install is still running" {
  valkey_server
  printf '%s' installing >"$STATE/public/.well-known/app-status"
  run "$RC" valkey
  [ "$status" -eq 1 ]
  [[ "$output" == *"the install is still running"* ]]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "rc valkey refuses when the credentials file holds no generated password" {
  valkey_server
  printf 'User: app\nPassword: short\n' >"$(p /root/vps-apps-credentials.txt)"
  run "$RC" valkey PING
  [ "$status" -eq 1 ]
  [[ "$output" == *"holds no generated password"* ]]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "rc valkey ends with valkey-cli's own exit code" {
  valkey_server
  printf 'exit 3\n' >>"$BATS_TEST_TMPDIR/bin/docker"
  run "$RC" valkey PING
  [ "$status" -eq 3 ]
}

@test "rc valkey with no argument and no terminal (a script's stdin) still passes -e" {
  valkey_server
  run "$RC" valkey </dev/null
  [ "$status" -eq 0 ]
  sed -n '/exec/,/---/p' "$STUB_TMP/docker.args" | grep -qxF -- '-e'
  [ "$(sed -n '/exec/,/---/p' "$STUB_TMP/docker.args" | grep -cxF -- '-e')" -eq 2 ]
}

@test "rc valkey policy <policy> refuses before the app serves (a failed install, no .env) and writes no .env" {
  valkey_server
  rm "$(p /opt/vps-apps-data/valkey/.env)"
  mkdir -p "$(p /var/lib/vps-apps)"
  printf 'failed\n' >"$(p /var/lib/vps-apps/site-mode)"
  run "$RC" valkey policy allkeys-lru
  [ "$status" -eq 1 ]
  [[ "$output" == *"not serving yet"* ]]
  [ ! -e "$(p /opt/vps-apps-data/valkey/.env)" ]
  [ ! -e "$STUB_TMP/docker.log" ]
  # Serving, but the .env is gone: valkey_set_policy refuses, and still writes none.
  printf 'app\n' >"$(p /var/lib/vps-apps/site-mode)"
  run "$RC" valkey policy allkeys-lru
  [ "$status" -eq 1 ]
  [ ! -e "$(p /opt/vps-apps-data/valkey/.env)" ]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "rc valkey policy prints the policy in force and refuses a name Valkey does not have, changing nothing" {
  valkey_server
  run "$RC" valkey policy
  [ "$status" -eq 0 ]
  [ "$output" = noeviction ]
  cp "$(p /opt/vps-apps-data/valkey/.env)" "$BATS_TEST_TMPDIR/env.before"
  run "$RC" valkey policy allkeys-everything
  [ "$status" -eq 2 ]
  [[ "$output" == *"noeviction allkeys-lru"* ]]
  run "$RC" valkey policy allkeys-lru extra
  [ "$status" -eq 2 ]
  cmp "$(p /opt/vps-apps-data/valkey/.env)" "$BATS_TEST_TMPDIR/env.before"
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "the rc usage names rc valkey and rc valkey policy" {
  run "$RC"
  [ "$status" -eq 2 ]
  grep -qE '^  rc valkey \[args\.\.\.\] +Valkey only' <<<"$output"
  grep -qE '^  rc valkey policy \[<policy>\] +Valkey only' <<<"$output"
}

# mariadb_status_server <days>: a MariaDB server with the real app code installed and, for a number
# of days, a certificate in tls/ that expires that many days from now (none for "none").
mariadb_status_server() {
  local apps data
  apps="$(p /opt/vps-apps/current/apps)"
  data="$(p /opt/vps-apps-data/mariadb)"
  mkdir -p "$apps" "$data/tls"
  ln -sfn "$BATS_TEST_DIRNAME/../apps/mariadb" "$apps/mariadb"
  ln -sfn "$BATS_TEST_DIRNAME/../apps/_page-common" "$apps/_page-common"
  : >"$data/.env"
  printf 'APP=mariadb\nMODE=\nVA_HOST=db.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  if [ "$1" != none ]; then
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$data/tls/server.key" \
      -out "$data/tls/server.crt" -subj /CN=db.example.com -days "$1" 2>/dev/null
  fi
}

@test "rc status on a MariaDB server prints when the certificate expires, and warns under 14 days" {
  mariadb_status_server 60
  run "$RC" status
  [ "$status" -eq 0 ]
  grep -qxF "TLS certificate: valid until $(date -u -d '+60 days' +%F)" <<<"$output"
  refute_grep -q '^Warning' <<<"$output"
  mariadb_status_server 13
  run "$RC" status
  [ "$status" -eq 0 ]
  grep -qxF "TLS certificate: valid until $(date -u -d '+13 days' +%F)" <<<"$output"
  grep -qxF "Warning: the certificate expires in 13 days; check that the server's name still points here." <<<"$output"
  grep -qE " ps$" "$STUB_TMP/docker.log"
}

@test "rc status on a MariaDB server without a certificate yet says so in one line" {
  mariadb_status_server none
  run "$RC" status
  [ "$status" -eq 0 ]
  grep -qxF 'TLS certificate: not installed yet' <<<"$output"
  refute_grep -q '^Warning' <<<"$output"
}

@test "rc status on a Valkey server prints the memory limit, the policy and when the certificate expires" {
  valkey_server
  run "$RC" status
  [ "$status" -eq 0 ]
  grep -qxF 'Memory limit: 350mb, eviction policy: noeviction (rc valkey policy changes it)' <<<"$output"
  grep -qxF 'TLS certificate: not installed yet' <<<"$output"
  mkdir -p "$(p /opt/vps-apps-data/valkey/tls)"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -keyout "$(p /opt/vps-apps-data/valkey/tls/server.key)" -out "$(p /opt/vps-apps-data/valkey/tls/server.crt)" \
    -subj /CN=db.example.com -days 13 2>/dev/null
  run "$RC" status
  [ "$status" -eq 0 ]
  grep -qxF "TLS certificate: valid until $(date -u -d '+13 days' +%F)" <<<"$output"
  grep -qxF "Warning: the certificate expires in 13 days; check that the server's name still points here." <<<"$output"
  refute_grep -qF "$VK_PW" <<<"$output"
}

@test "rc status on an app without app_status prints nothing about a certificate" {
  : >"$DATA/.env"
  run "$RC" status
  [ "$status" -eq 0 ]
  refute_grep -q 'TLS certificate' <<<"$output"
  refute_grep -q '^Warning' <<<"$output"
}

@test "rc update ends with the app's own reason when its app_update_env refuses the update" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  cp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_update_env() { echo "rc update: the app refuses, for this reason" >&2; return 1; }
APP
  run "$RC" update
  [ "$status" -eq 1 ]
  [ "$(tail -n 1 <<<"$output")" = "rc update: the app refuses, for this reason" ]
  [[ "$output" == *"no image changed"* ]]
  cmp "$DATA/.env" "$BATS_TEST_TMPDIR/app.env"
  refute_grep -q ' pull$' "$STUB_TMP/docker.log"
}

@test "rc update passes on what the app's app_update_env says on stderr when it succeeds" {
  printf 'N8N_IMAGE=a@%s\nN8N_IMAGE_REF=app/a:1\n' "$ZEROS" >"$DATA/.env"
  printf 'CADDY_IMAGE=c@%s\nCADDY_IMAGE_REF=c/c:1\n' "$ZEROS" >"$PROXY/.env"
  cat >>"$APPDIR/app.sh" <<'APP'
app_update_env() { echo "a note from the app" >&2; resolve_env_images "$1" "$2"; }
APP
  run "$RC" update
  [ "$status" -eq 0 ]
  [[ "$output" == *"a note from the app"* ]]
}

# status_migrate renames the old status file over the current one at any moment: a reader that
# looked for the old file first and then read it would find nothing and say unknown.
@test "the motd and rc status find the status when it moves to its current name as they read it" {
  printf '%s' installing >"$STATE/public/.well-known/app-status"
  printf '%s' ready >"$STATE/public/.well-known/rarecloud-app-status"
  race_bin "$BATS_TEST_TMPDIR/race" head
  PATH="$BATS_TEST_TMPDIR/race:$PATH" run "$MOTD_SRC"
  [[ "$output" == *"Status: ready"* ]]
  [ ! -e "$STATE/public/.well-known/rarecloud-app-status" ]
  printf '%s' installing >"$STATE/public/.well-known/app-status"
  printf '%s' ready >"$STATE/public/.well-known/rarecloud-app-status"
  race_bin "$BATS_TEST_TMPDIR/race" cat
  PATH="$BATS_TEST_TMPDIR/race:$PATH" run "$RC" status
  [ "${lines[0]}" = "Status: ready" ]
}

@test "every reader of the install status reads it in one go through status_read" {
  local f root="$BATS_TEST_DIRNAME/.."
  for f in install.sh bin/rc.d/status.sh bin/rc.d/occ.sh bin/rc.d/psql.sh bin/rc.d/mariadb.sh bin/rc.d/valkey.sh bin/rc.d/restart.sh \
    bin/rc.d/vectordb.sh base/60-proxy.sh; do
    grep -qw 'status_read' "$root/$f"
  done
  refute_grep -rnw 'status_file' "$root/install.sh" "$root/bin" "$root/lib" "$root/base"
}
