#!/usr/bin/env bats
load test_helper

SHA=0123456789abcdef0123456789abcdef01234567
STATE=/var/lib/vps-apps
STATUS=/var/lib/vps-apps/public/.well-known/app-status

setup() {
  shopt -u patsub_replacement 2>/dev/null || true
  RENDER="$BATS_TEST_DIRNAME/../bin/render-recipe"
}

# run_recipe <password> [app args...]: render, substitute the Virtualizor tokens by plain
# text replace, and run with sh.
run_recipe() {
  local pw="$1" body
  shift
  body="$("$RENDER" "$@" --version "$SHA"; printf x)"
  body="${body%x}"
  body="${body//'{{root_pass}}'/"$pw"}"
  body="${body//'{{vps_hostname}}'/"${HOSTVAL:-h1.example.com}"}"
  body="${body//'{{username}}'/"${EMAILVAL-}"}"
  printf '%s' "$body" >"$BATS_TEST_TMPDIR/recipe.sh"
  sh "$BATS_TEST_TMPDIR/recipe.sh" >"$BATS_TEST_TMPDIR/recipe.out" 2>&1
}

bootstrap() { bash "$VPS_APPS_ROOT/usr/local/sbin/vps-apps-bootstrap"; }
status_now() { cat "$VPS_APPS_ROOT$STATUS"; }
pw_file="/etc/vps-apps/password"


install_recipe() {
  run_recipe 'Secret9A' --app docker
}

@test "the password file holds the exact bytes" {
  local pw
  for pw in 'a$b"c' 'x`id`y' "q'w\e r" '-dash' 'Ünï€ode9A'; do
    rm -rf "$VPS_APPS_ROOT"
    mkdir -p "$VPS_APPS_ROOT"
    run_recipe "$pw" --app docker
    printf '%s' "$pw" >"$BATS_TEST_TMPDIR/expected"
    cmp "$BATS_TEST_TMPDIR/expected" "$VPS_APPS_ROOT$pw_file"
    [ "$(stat -c %a "$VPS_APPS_ROOT$pw_file")" = 600 ]
  done
}

@test "the recipe runs under sh" {
  "$RENDER" --app docker --version "$SHA" >"$BATS_TEST_TMPDIR/r.sh"
  sh -n "$BATS_TEST_TMPDIR/r.sh"
  install_recipe
  grep -q '^APP=docker$' "$VPS_APPS_ROOT/etc/vps-apps/env"
  grep -q "^VERSION=$SHA\$" "$VPS_APPS_ROOT/etc/vps-apps/env"
  grep -q '^VA_HOST=h1.example.com$' "$VPS_APPS_ROOT/etc/vps-apps/env"
}

@test "the recipe never prints the password" {
  run_recipe 'Zz9Secret' --app docker
  refute_grep -q 'Zz9Secret' "$BATS_TEST_TMPDIR/recipe.out"
}

@test "VA_IP is the address on the default route's interface" {
  install_recipe
  grep -q '^VA_IP=192.0.2.207$' "$VPS_APPS_ROOT/etc/vps-apps/env"
}

# ip_fixture <route default> <addr lines> <route get>: what `ip` answers, as on a real server.
ip_fixture() {
  printf '%s\n' "$1" >"$STUB_TMP/ip_route_default"
  printf '%s\n' "$2" >"$STUB_TMP/ip_addr"
  printf '%s\n' "$3" >"$STUB_TMP/ip_route_get"
}

two_nics_host_route_via_private() {
  ip_fixture 'default via 203.0.113.1 dev eth0 proto dhcp src 203.0.113.10 metric 100' \
    '2: eth0    inet 203.0.113.10/24 metric 100 brd 203.0.113.255 scope global dynamic eth0\       valid_lft 86313sec preferred_lft 86313sec
3: eth1    inet 10.0.0.5/24 metric 200 brd 10.0.0.255 scope global dynamic eth1\       valid_lft 86313sec preferred_lft 86313sec' \
    '1.1.1.1 via 10.0.0.1 dev eth1 src 10.0.0.5 uid 0'
}

@test "one NIC with a public address: VA_IP is that address" {
  ip_fixture 'default via 198.51.100.1 dev ens3 proto static' \
    '2: ens3    inet 198.51.100.7/24 brd 198.51.100.255 scope global ens3\       valid_lft forever preferred_lft forever' \
    '1.1.1.1 via 198.51.100.1 dev ens3 src 198.51.100.7 uid 0'
  install_recipe
  grep -qx 'VA_IP=198.51.100.7' "$VPS_APPS_ROOT/etc/vps-apps/env"
}

@test "two NICs, the 1.1.1.1 host route via the private one: VA_IP is still the public address" {
  two_nics_host_route_via_private
  install_recipe
  grep -qx 'VA_IP=203.0.113.10' "$VPS_APPS_ROOT/etc/vps-apps/env"
}

@test "a public address off the default route's interface is preferred to a private one on it" {
  ip_fixture 'default via 172.16.0.1 dev eth1 proto dhcp' \
    '2: eth0    inet 203.0.113.10/24 brd 203.0.113.255 scope global eth0\       valid_lft forever preferred_lft forever
3: eth1    inet 172.16.0.9/16 brd 172.16.255.255 scope global eth1\       valid_lft forever preferred_lft forever
4: docker0    inet 172.17.0.1/16 brd 172.17.255.255 scope global docker0\       valid_lft forever preferred_lft forever' \
    '1.1.1.1 via 172.16.0.1 dev eth1 src 172.16.0.9 uid 0'
  install_recipe
  grep -qx 'VA_IP=203.0.113.10' "$VPS_APPS_ROOT/etc/vps-apps/env"
}

@test "only private addresses: VA_IP is the source of the route to 1.1.1.1, as before" {
  local a
  for a in 10.0.0.5 172.31.4.4 192.168.1.20 100.64.3.3 169.254.9.9; do
    rm -rf "$VPS_APPS_ROOT"
    mkdir -p "$VPS_APPS_ROOT"
    ip_fixture 'default via 10.0.0.1 dev eth0 proto dhcp' \
      "2: eth0    inet $a/16 brd 10.0.255.255 scope global eth0\\       valid_lft forever preferred_lft forever" \
      "1.1.1.1 via 10.0.0.1 dev eth0 src $a uid 0"
    install_recipe
    grep -qx "VA_IP=$a" "$VPS_APPS_ROOT/etc/vps-apps/env"
  done
}

@test "the bootstrap's own IPv4 pick prefers the public address too" {
  two_nics_host_route_via_private
  install_recipe
  sed -i 's/^VA_IP=.*/VA_IP=/' "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 0 ]
  grep -q -- "--ip 203.0.113.10 " "$STUB_TMP/install.log"
}

@test "the recipe and the bootstrap pick the IPv4 address with the same function" {
  local tmpl="$BATS_TEST_DIRNAME/../recipe/recipe.sh.tmpl" n
  n="$(grep -c '^va_public_ipv4() {$' "$tmpl")"
  [ "$n" -eq 2 ]
  awk '/^va_public_ipv4\(\) \{$/ { on = 1; n++ } on { print > (dir "/fn" n) } on && /^}$/ { on = 0 }' \
    dir="$BATS_TEST_TMPDIR" "$tmpl"
  [ -s "$BATS_TEST_TMPDIR/fn1" ]
  cmp "$BATS_TEST_TMPDIR/fn1" "$BATS_TEST_TMPDIR/fn2"
}

@test "only the timer is enabled, with --now" {
  install_recipe
  grep -qx 'enable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
  refute_grep -q 'enable.*vps-apps-install.service' "$STUB_TMP/systemctl.log"
  local svc="$VPS_APPS_ROOT/etc/systemd/system/vps-apps-install.service"
  local tmr="$VPS_APPS_ROOT/etc/systemd/system/vps-apps-install.timer"
  grep -q '^Type=oneshot$' "$svc"
  grep -q '^After=network-online.target$' "$svc"
  grep -q '^Wants=network-online.target$' "$svc"
  refute_grep -q '^\[Install\]' "$svc"
  grep -q '^OnBootSec=30$' "$tmr"
  grep -q '^OnUnitInactiveSec=60$' "$tmr"
  grep -q '^AccuracySec=1s$' "$tmr"
  grep -q '^WantedBy=timers.target$' "$tmr"
}

@test "a VERSION that is not 40 hex or stable is refused" {
  run "$RENDER" --app docker --version main
  [ "$status" -eq 2 ]
  run "$RENDER" --app docker --version v1.0
  [ "$status" -eq 2 ]
  run "$RENDER" --app docker --version Stable
  [ "$status" -eq 2 ]
}

# The release channel: one recipe per app, the same text across releases.

STABLE=fedcba9876543210fedcba9876543210fedcba98

# run_stable_recipe [app args...]: render with no --version (the stable channel) and run it.
run_stable_recipe() {
  local body
  body="$("$RENDER" "$@"; printf x)"
  body="${body%x}"
  body="${body//'{{root_pass}}'/Secret9A}"
  body="${body//'{{vps_hostname}}'/h1.example.com}"
  body="${body//'{{username}}'/}"
  printf '%s' "$body" >"$BATS_TEST_TMPDIR/recipe.sh"
  sh "$BATS_TEST_TMPDIR/recipe.sh" >"$BATS_TEST_TMPDIR/recipe.out" 2>&1
}

@test "render-recipe defaults to the stable channel and still takes a commit" {
  "$RENDER" --app docker >"$BATS_TEST_TMPDIR/a.sh"
  grep -qx 'VERSION=stable' "$BATS_TEST_TMPDIR/a.sh"
  "$RENDER" --app docker --version stable | cmp - "$BATS_TEST_TMPDIR/a.sh"
  "$RENDER" --app docker --version "$SHA" | grep -qx "VERSION=$SHA"
}

@test "two releases render the same recipe text" {
  "$RENDER" --app n8n --mode pro >"$BATS_TEST_TMPDIR/a.sh"
  refute_grep -qE '[0-9a-f]{40}' "$BATS_TEST_TMPDIR/a.sh"
}

REFS_URL='https://github.com/RareCloudio/vps-apps.git/info/refs?service=git-upload-pack'

# refs_body <lines...>: an advertisement in GitHub's format with these ref lines ("<sha> <ref>"); the
# first one carries the capabilities after a NUL, as the first ref line of a real one does.
refs_body() {
  local line first=1 caps='multi_ack thin-pack side-band ofs-delta agent=git/github-0000'
  {
    printf '001e# service=git-upload-pack\n0000'
    for line in "$@"; do
      if [ "$first" = 1 ]; then
        printf '%04x%s\0%s\n' $((${#line} + ${#caps} + 6)) "$line" "$caps"
        first=0
      else
        printf '%04x%s\n' $((${#line} + 5)) "$line"
      fi
    done
    printf '0000'
  } >"$STUB_TMP/refs_body"
}

@test "stable: the bootstrap resolves the branch once, keeps the commit and installs that commit" {
  run_stable_recipe --app docker
  grep -qx 'VERSION=stable' "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 0 ]
  grep -qF "$REFS_URL" "$STUB_TMP/curl.log"
  refute_grep -q 'api.github.com' "$STUB_TMP/curl.log"
  grep -q "codeload.github.com/RareCloudio/vps-apps/tar.gz/$STABLE\$" "$STUB_TMP/curl.log"
  [ "$(cat "$VPS_APPS_ROOT$STATE/commit")" = "$STABLE" ]
  [ "$(stat -c %a "$VPS_APPS_ROOT$STATE/commit")" = 644 ]
  [ "$(readlink "$VPS_APPS_ROOT/opt/vps-apps/current")" = "$VPS_APPS_ROOT/opt/vps-apps/$STABLE" ]
  grep -q -- "--app docker --host h1.example.com " "$STUB_TMP/install.log"
}

@test "stable: both downloads refuse anything but HTTPS, redirects included" {
  run_stable_recipe --app docker
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(grep -cF "$REFS_URL" "$STUB_TMP/curl.log")" -eq 1 ]
  [ "$(grep -c 'codeload.github.com' "$STUB_TMP/curl.log")" -eq 1 ]
  [ "$(grep -c -- '--proto =https ' "$STUB_TMP/curl.log")" -eq 2 ]
}

@test "stable: the branch is found as the first ref line too, with the capabilities after it" {
  run_stable_recipe --app docker
  refs_body "$STABLE refs/heads/stable" "1111111111111111111111111111111111111111 refs/heads/main"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(cat "$VPS_APPS_ROOT$STATE/commit")" = "$STABLE" ]
  grep -q "tar.gz/$STABLE\$" "$STUB_TMP/curl.log"
}

@test "stable: only refs/heads/stable counts, never a branch or tag that starts with stable" {
  run_stable_recipe --app docker
  refs_body "1111111111111111111111111111111111111111 HEAD" \
    "2222222222222222222222222222222222222222 refs/heads/stable-old" \
    "3333333333333333333333333333333333333333 refs/heads/stable/next" \
    "4444444444444444444444444444444444444444 refs/tags/stable" \
    "5555555555555555555555555555555555555555 refs/heads/unstable" \
    "6666666666666666666666666666666666666666 refs/remotes/origin/stable"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = "failed:download" ]
  [ ! -e "$VPS_APPS_ROOT$STATE/commit" ]
  refute_grep -q 'codeload' "$STUB_TMP/curl.log"
  [ -f "$VPS_APPS_ROOT$pw_file" ]
}

@test "stable: a later attempt reuses the commit of the first, even when the branch moved" {
  run_stable_recipe --app docker
  echo 7 >"$STUB_TMP/curl_tar_rc"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = "failed:download" ]
  [ "$(cat "$VPS_APPS_ROOT$STATE/commit")" = "$STABLE" ]
  rm "$STUB_TMP/curl_tar_rc"
  printf '%s' 1111111111111111111111111111111111111111 >"$STUB_TMP/stable_sha"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(grep -cF "$REFS_URL" "$STUB_TMP/curl.log")" -eq 1 ]
  [ "$(grep -c "tar.gz/$STABLE\$" "$STUB_TMP/curl.log")" -eq 2 ]
  refute_grep -q 'tar.gz/1111111111111111111111111111111111111111' "$STUB_TMP/curl.log"
  [ "$(readlink "$VPS_APPS_ROOT/opt/vps-apps/current")" = "$VPS_APPS_ROOT/opt/vps-apps/$STABLE" ]
}

@test "stable: a failed lookup (network) is a retryable download failure and stores nothing" {
  run_stable_recipe --app docker
  echo 22 >"$STUB_TMP/curl_refs_rc"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = "failed:download" ]
  [ "$(cat "$VPS_APPS_ROOT$STATE/attempts")" = 1 ]
  [ ! -e "$VPS_APPS_ROOT$STATE/commit" ]
  refute_grep -q 'codeload' "$STUB_TMP/curl.log"
  [ -f "$VPS_APPS_ROOT$pw_file" ]
  refute_grep -q 'disable' "$STUB_TMP/systemctl.log"
}

@test "stable: an answer without a 40 character commit for the branch is a retryable download failure" {
  local bad
  for bad in 'main' "${STABLE}0" "${STABLE:1}" 'FEDCBA9876543210FEDCBA9876543210FEDCBA98' ''; do
    rm -rf "$VPS_APPS_ROOT" "$STUB_TMP/curl.log"
    mkdir -p "$VPS_APPS_ROOT"
    run_stable_recipe --app docker
    printf '%s' "$bad" >"$STUB_TMP/stable_sha"
    run bootstrap
    [ "$status" -eq 0 ]
    [ "$(status_now)" = "failed:download" ]
    [ ! -e "$VPS_APPS_ROOT$STATE/commit" ]
    refute_grep -q 'codeload' "$STUB_TMP/curl.log"
  done
}

@test "stable: an HTML page or garbage instead of the advertisement is a retryable download failure" {
  local bad
  for bad in '<html><body>rate limited</body></html>' "$STABLE" "$STABLE refs/heads/stable" \
    "$(printf '0000%s refs/heads/stable\n0000%s refs/heads/stable' "$STABLE" "$STABLE")" ''; do
    rm -rf "$VPS_APPS_ROOT" "$STUB_TMP/curl.log"
    mkdir -p "$VPS_APPS_ROOT"
    run_stable_recipe --app docker
    printf '%s' "$bad" >"$STUB_TMP/refs_body"
    run bootstrap
    [ "$status" -eq 0 ]
    [ "$(status_now)" = "failed:download" ]
    [ ! -e "$VPS_APPS_ROOT$STATE/commit" ]
    refute_grep -q 'codeload' "$STUB_TMP/curl.log"
  done
}

@test "stable: a stored commit that is not 40 hex is looked up again" {
  run_stable_recipe --app docker
  mkdir -p "$VPS_APPS_ROOT$STATE"
  printf 'junk' >"$VPS_APPS_ROOT$STATE/commit"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(cat "$VPS_APPS_ROOT$STATE/commit")" = "$STABLE" ]
  grep -q "tar.gz/$STABLE\$" "$STUB_TMP/curl.log"
}

@test "stable: the lookup failing until the budget ends is final as failed:download" {
  run_stable_recipe --app docker
  echo 22 >"$STUB_TMP/curl_refs_rc"
  echo 29 >"$VPS_APPS_ROOT$STATE/attempts"
  date +%s >"$VPS_APPS_ROOT$STATE/first-attempt"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = "failed:download" ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
}

@test "a pinned commit never asks GitHub which commit is stable" {
  install_recipe
  run bootstrap
  [ "$status" -eq 0 ]
  refute_grep -q 'info/refs' "$STUB_TMP/curl.log"
  refute_grep -q 'api.github.com' "$STUB_TMP/curl.log"
  [ ! -e "$VPS_APPS_ROOT$STATE/commit" ]
}

@test "a successful run installs, shreds the password and disables the timer" {
  install_recipe
  run bootstrap
  [ "$status" -eq 0 ]
  grep -q -- "--app docker --host h1.example.com --ip 192.0.2.207 --password-file $VPS_APPS_ROOT$pw_file\$" "$STUB_TMP/install.log"
  grep -q "codeload.github.com/RareCloudio/vps-apps/tar.gz/$SHA" "$STUB_TMP/curl.log"
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
  [ "$(readlink "$VPS_APPS_ROOT/opt/vps-apps/current")" = "$VPS_APPS_ROOT/opt/vps-apps/$SHA" ]
}

@test "the README's move to newer code leaves the code directory root's alone (0700), as the recipe does" {
  local new=89abcdef0123456789abcdef0123456789abcdef block
  install_recipe
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$VPS_APPS_ROOT/opt/vps-apps/$SHA")" = 700 ]
  # The README's steps, run against this test's root: git names the new commit, curl hands over its
  # tarball (a top directory of mode 0775, as GitHub's), rc logs.
  mkdir -p "$BATS_TEST_TMPDIR/bin" "$BATS_TEST_TMPDIR/tar/vps-apps-$new"
  printf '#!/bin/sh\nprintf "%%s\\trefs/heads/stable\\n" %s\n' "$new" >"$BATS_TEST_TMPDIR/bin/git"
  printf '#!/bin/sh\necho "$*" >>"%s/rc.log"\n' "$BATS_TEST_TMPDIR" >"$BATS_TEST_TMPDIR/bin/rc"
  chmod +x "$BATS_TEST_TMPDIR/bin/git" "$BATS_TEST_TMPDIR/bin/rc"
  touch "$BATS_TEST_TMPDIR/tar/vps-apps-$new/install.sh"
  chmod 0775 "$BATS_TEST_TMPDIR/tar/vps-apps-$new"
  tar -C "$BATS_TEST_TMPDIR/tar" -czf "$STUB_TMP/curl_body" "vps-apps-$new"
  block="$(sed -n '/^## Move a server to newer code$/,/^## /p' "$BATS_TEST_DIRNAME/../README.md" | sed -n '/^```bash$/,/^```$/p' | sed '1d;$d')"
  [ -n "$block" ]
  block="${block//\/opt\/vps-apps/$VPS_APPS_ROOT/opt/vps-apps}"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run bash -c "$block"
  [ "$status" -eq 0 ]
  [ "$(readlink "$VPS_APPS_ROOT/opt/vps-apps/current")" = "$VPS_APPS_ROOT/opt/vps-apps/$new" ]
  [ "$(stat -c %a "$VPS_APPS_ROOT/opt/vps-apps/$new")" = 700 ]
  [ "$(cat "$BATS_TEST_TMPDIR/rc.log")" = update ]
}

@test "n8n mode is passed through to install.sh" {
  run_recipe 'Secret9A' --app n8n --mode pro
  run bootstrap
  [ "$status" -eq 0 ]
  grep -q -- '--mode pro$' "$STUB_TMP/install.log"
}

@test "render-recipe names every app when --app is unknown, and takes --mode with n8n only" {
  run "$RENDER" --app foo --version "$SHA"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--app must be docker, n8n, nextcloud, forgejo, wordpress, uptimekuma, grafana, openwebui, qdrant, postgresql, mariadb, valkey, nodejs, python, ghrunner, glrunner, coolify or hermes"* ]]
  [[ "$output" == *"--app <docker|n8n|nextcloud|forgejo|wordpress|uptimekuma|grafana|openwebui|qdrant|postgresql|mariadb|valkey|nodejs|python|ghrunner|glrunner|coolify|hermes>"* ]]
  local app
  for app in docker nextcloud forgejo wordpress uptimekuma grafana openwebui qdrant postgresql mariadb valkey nodejs python ghrunner glrunner coolify hermes; do
    run "$RENDER" --app "$app" --mode pro --version "$SHA"
    [ "$status" -eq 2 ]
    [[ "$output" == *"--mode is only valid with --app n8n"* ]]
  done
}

# renders_and_installs <app>: render-recipe takes --app <app>, and the bootstrap accepts the APP it
# wrote and passes it on to install.sh.
renders_and_installs() {
  run_recipe 'Secret9A' --app "$1"
  grep -qx "APP=$1" "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 0 ]
  grep -q -- "--app $1 --host h1.example.com " "$STUB_TMP/install.log"
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
}

@test "a nextcloud recipe renders and its bootstrap runs install.sh --app nextcloud" {
  renders_and_installs nextcloud
}

@test "a forgejo recipe renders and its bootstrap runs install.sh --app forgejo" {
  renders_and_installs forgejo
}

@test "a wordpress recipe renders and its bootstrap runs install.sh --app wordpress" {
  renders_and_installs wordpress
}

@test "an uptimekuma recipe renders and its bootstrap runs install.sh --app uptimekuma" {
  renders_and_installs uptimekuma
}

@test "a grafana recipe renders and its bootstrap runs install.sh --app grafana" {
  renders_and_installs grafana
}

@test "a coolify recipe renders and its bootstrap runs install.sh --app coolify" {
  renders_and_installs coolify
}

@test "a hermes recipe renders and its bootstrap runs install.sh --app hermes" {
  renders_and_installs hermes
}

@test "an openwebui recipe renders and its bootstrap runs install.sh --app openwebui" {
  renders_and_installs openwebui
}

@test "a qdrant recipe renders and its bootstrap runs install.sh --app qdrant" {
  renders_and_installs qdrant
}

@test "a postgresql recipe renders and its bootstrap runs install.sh --app postgresql" {
  renders_and_installs postgresql
}

@test "a mariadb recipe renders and its bootstrap runs install.sh --app mariadb" {
  renders_and_installs mariadb
}

@test "a valkey recipe renders and its bootstrap runs install.sh --app valkey" {
  renders_and_installs valkey
}

@test "a nodejs recipe renders and its bootstrap runs install.sh --app nodejs" {
  renders_and_installs nodejs
}

@test "a python recipe renders and its bootstrap runs install.sh --app python" {
  renders_and_installs python
}

@test "a ghrunner recipe renders and its bootstrap runs install.sh --app ghrunner" {
  renders_and_installs ghrunner
}

@test "a glrunner recipe renders and its bootstrap runs install.sh --app glrunner" {
  renders_and_installs glrunner
}

@test "the bootstrap refuses an APP that is not a plain name before any download: failed:args" {
  local app
  for app in '' Foo '../x' 'a b' '-x' 'a_b' 'a.b' "$(printf 'a%.0s' {1..33})"; do
    rm -rf "$VPS_APPS_ROOT" "$STUB_TMP/curl.log"
    mkdir -p "$VPS_APPS_ROOT"
    install_recipe
    sed -i "s|^APP=.*|APP=$app|" "$VPS_APPS_ROOT/etc/vps-apps/env"
    run bootstrap
    [ "$status" -eq 2 ]
    [ ! -e "$STUB_TMP/curl.log" ]
    [ "$(status_now)" = "failed:args" ]
  done
}

@test "the bootstrap has no app list: a new app's name reaches install.sh, which decides" {
  install_recipe
  sed -i 's/^APP=.*/APP=newapp-2/' "$VPS_APPS_ROOT/etc/vps-apps/env"
  echo 2 >"$STUB_TMP/install_rc"
  run bootstrap
  [ "$status" -eq 2 ]
  grep -q -- '--app newapp-2 ' "$STUB_TMP/install.log"
  [ "$(status_now)" = "failed:args" ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
}

@test "the bootstrap takes MODE as a plain name or empty, and refuses anything else" {
  install_recipe
  sed -i 's/^MODE=.*/MODE=lite-2/' "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 0 ]
  grep -q -- '--mode lite-2$' "$STUB_TMP/install.log"
  rm -rf "$VPS_APPS_ROOT" "$STUB_TMP/curl.log"
  mkdir -p "$VPS_APPS_ROOT"
  install_recipe
  sed -i 's/^MODE=.*/MODE=pro;x/' "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 2 ]
  [ ! -e "$STUB_TMP/curl.log" ]
  [ "$(status_now)" = "failed:args" ]
}

@test "the real install.sh refuses an app it does not have with exit 2, which the bootstrap makes failed:args" {
  mkdir -p "$VPS_APPS_ROOT/etc"
  printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$VPS_APPS_ROOT/etc/os-release"
  printf 'x' >"$BATS_TEST_TMPDIR/pw"
  run "$BATS_TEST_DIRNAME/../install.sh" --app newapp --host h1.example.com --ip 198.51.100.7 \
    --password-file "$BATS_TEST_TMPDIR/pw"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--app must be"* ]]
}

@test "a download failure counts an attempt and exits 0" {
  install_recipe
  echo 7 >"$STUB_TMP/curl_rc"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(cat "$VPS_APPS_ROOT$STATE/attempts")" = 1 ]
  [ -f "$VPS_APPS_ROOT$STATE/first-attempt" ]
  [ -f "$VPS_APPS_ROOT$pw_file" ]
  refute_grep -q 'disable' "$STUB_TMP/systemctl.log"
  [ "$(status_now)" = "failed:download" ]
}

@test "a download failure does not overwrite an existing failed step" {
  install_recipe
  seed_failed
  echo 7 >"$STUB_TMP/curl_rc"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = "failed:docker" ]
}

@test "a failing install.sh counts an attempt and keeps the timer" {
  install_recipe
  echo 1 >"$STUB_TMP/install_rc"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(cat "$VPS_APPS_ROOT$STATE/attempts")" = 1 ]
  [ -f "$VPS_APPS_ROOT$pw_file" ]
  refute_grep -q 'disable' "$STUB_TMP/systemctl.log"
}

seed_failed() {
  mkdir -p "$VPS_APPS_ROOT$STATE/public/.well-known"
  printf 'failed:docker' >"$VPS_APPS_ROOT$STATUS"
}

assert_finished() {
  [ ! -e "$STUB_TMP/install.log" ]
  [ ! -e "$STUB_TMP/curl.log" ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
  [ "$(status_now)" = "failed:docker" ]
}

@test "the budget ends after 30 attempts" {
  install_recipe
  seed_failed
  echo 30 >"$VPS_APPS_ROOT$STATE/attempts"
  date +%s >"$VPS_APPS_ROOT$STATE/first-attempt"
  run bootstrap
  [ "$status" -eq 0 ]
  assert_finished
}

@test "the budget ends after 45 minutes" {
  install_recipe
  seed_failed
  echo 3 >"$VPS_APPS_ROOT$STATE/attempts"
  echo $(($(date +%s) - 2701)) >"$VPS_APPS_ROOT$STATE/first-attempt"
  run bootstrap
  [ "$status" -eq 0 ]
  assert_finished
}

@test "the 30th failed attempt ends the budget at once" {
  install_recipe
  echo 1 >"$STUB_TMP/install_rc"
  echo 29 >"$VPS_APPS_ROOT$STATE/attempts"
  date +%s >"$VPS_APPS_ROOT$STATE/first-attempt"
  run bootstrap
  [ "$status" -eq 0 ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
}

@test "exit 2 from install.sh is final at once" {
  install_recipe
  echo 2 >"$STUB_TMP/install_rc"
  run bootstrap
  [ "$status" -eq 2 ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
}

@test "exit 3 from install.sh is final at once" {
  install_recipe
  echo 3 >"$STUB_TMP/install_rc"
  run bootstrap
  [ "$status" -eq 3 ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
}

@test "ready ends the timer and shreds the password but calls neither curl nor install.sh" {
  install_recipe
  mkdir -p "$VPS_APPS_ROOT$STATE/public/.well-known"
  printf 'ready' >"$VPS_APPS_ROOT$STATUS"
  run bootstrap
  [ "$status" -eq 0 ]
  [ ! -e "$STUB_TMP/curl.log" ]
  [ ! -e "$STUB_TMP/install.log" ]
  [ "$(status_now)" = ready ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
}

@test "a tampered VERSION is final: failed:args, password shredded, timer disabled" {
  install_recipe
  sed -i 's/^VERSION=.*/VERSION=main/' "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 2 ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
  [ "$(status_now)" = "failed:args" ]
}

@test "a hostname with a dollar sign cannot abort the recipe, and the bootstrap refuses it" {
  HOSTVAL='a$b.example.com' run_recipe 'Secret9A' --app docker
  [ -f "$VPS_APPS_ROOT$pw_file" ]
  grep -qx 'enable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
  grep -qxF 'VA_HOST=a$b.example.com' "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 2 ]
  [ ! -e "$STUB_TMP/curl.log" ]
  [ "$(status_now)" = "failed:args" ]
}

@test "a hostname with backticks runs nothing and is refused" {
  HOSTVAL='`touch '"$BATS_TEST_TMPDIR"'/pwned`.example.com' run_recipe 'Secret9A' --app docker
  [ ! -e "$BATS_TEST_TMPDIR/pwned" ]
  run bootstrap
  [ "$status" -eq 2 ]
  [ ! -e "$BATS_TEST_TMPDIR/pwned" ]
  [ ! -e "$STUB_TMP/curl.log" ]
}

@test "a hostname with a newline makes the env invalid: failed:args" {
  HOSTVAL=$'h2.example.com
VERSION=main
APP=n8n' run_recipe 'Secret9A' --app docker
  run bootstrap
  [ "$status" -eq 2 ]
  [ ! -e "$STUB_TMP/curl.log" ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
  [ "$(status_now)" = "failed:args" ]
}

@test "an uppercase hostname is lowercased before install.sh" {
  HOSTVAL=H3.Example.COM run_recipe 'Secret9A' --app docker
  run bootstrap
  [ "$status" -eq 0 ]
  grep -q -- "--host h3.example.com " "$STUB_TMP/install.log"
}

@test "an empty VA_IP is detected again by the bootstrap" {
  install_recipe
  sed -i 's/^VA_IP=.*/VA_IP=/' "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 0 ]
  grep -q -- "--ip 192.0.2.207 " "$STUB_TMP/install.log"
}

@test "no IP at all is a retryable attempt and does not end the budget" {
  install_recipe
  sed -i 's/^VA_IP=.*/VA_IP=junk/' "$VPS_APPS_ROOT/etc/vps-apps/env"
  : >"$STUB_TMP/ip_empty"
  run bootstrap
  [ "$status" -eq 0 ]
  [ ! -e "$STUB_TMP/install.log" ]
  [ "$(cat "$VPS_APPS_ROOT$STATE/attempts")" = 1 ]
  [ -f "$VPS_APPS_ROOT$pw_file" ]
  refute_grep -q 'disable' "$STUB_TMP/systemctl.log"
}

@test "a hung install.sh is killed at the end of the budget and the final status is failed:timeout" {
  install_recipe
  echo 600 >"$STUB_TMP/install_sleep"
  echo 3 >"$VPS_APPS_ROOT$STATE/attempts"
  echo $(($(date +%s) - 2698)) >"$VPS_APPS_ROOT$STATE/first-attempt"
  run timeout 60 bash "$VPS_APPS_ROOT/usr/local/sbin/vps-apps-bootstrap"
  [ "$status" -eq 0 ]
  [ -s "$STUB_TMP/install.log" ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
  [ "$(status_now)" = "failed:timeout" ]
}

@test "exit 2 and exit 3 from install.sh write failed:args and failed:os" {
  install_recipe
  echo 2 >"$STUB_TMP/install_rc"
  run bootstrap
  [ "$(status_now)" = "failed:args" ]
  echo 3 >"$STUB_TMP/install_rc"
  rm -f "$VPS_APPS_ROOT$STATUS"
  run bootstrap
  [ "$status" -eq 3 ]
  [ "$(status_now)" = "failed:os" ]
}

@test "the budget ending replaces installing with a failed status" {
  install_recipe
  mkdir -p "$VPS_APPS_ROOT$STATE/public/.well-known"
  printf 'installing' >"$VPS_APPS_ROOT$STATUS"
  echo 30 >"$VPS_APPS_ROOT$STATE/attempts"
  date +%s >"$VPS_APPS_ROOT$STATE/first-attempt"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = "failed:timeout" ]
}

@test "exit 137 from install.sh is a retryable timeout; on the last attempt it ends as failed:timeout" {
  install_recipe
  echo 137 >"$STUB_TMP/install_rc"
  echo 29 >"$VPS_APPS_ROOT$STATE/attempts"
  date +%s >"$VPS_APPS_ROOT$STATE/first-attempt"
  run bootstrap
  [ "$status" -eq 0 ]
  [ -s "$STUB_TMP/install.log" ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
  [ "$(status_now)" = "failed:timeout" ]
}

@test "a plain install.sh failure that wrote no step ends as failed:install" {
  install_recipe
  echo 1 >"$STUB_TMP/install_rc"
  echo 29 >"$VPS_APPS_ROOT$STATE/attempts"
  date +%s >"$VPS_APPS_ROOT$STATE/first-attempt"
  run bootstrap
  [ "$status" -eq 0 ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
  [ "$(status_now)" = "failed:install" ]
}

@test "a transient failed:download does not mask a later final reason" {
  install_recipe
  echo 7 >"$STUB_TMP/curl_rc"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = "failed:download" ]
  rm "$STUB_TMP/curl_rc"
  echo 3 >"$STUB_TMP/install_rc"
  run bootstrap
  [ "$status" -eq 3 ]
  [ "$(status_now)" = "failed:os" ]
}

@test "a failed:<step> written by install.sh is kept by a later final reason" {
  install_recipe
  mkdir -p "$VPS_APPS_ROOT$STATE/public/.well-known"
  printf 'failed:docker' >"$STUB_TMP/install_status"
  echo 1 >"$STUB_TMP/install_rc"
  echo 29 >"$VPS_APPS_ROOT$STATE/attempts"
  date +%s >"$VPS_APPS_ROOT$STATE/first-attempt"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = "failed:docker" ]
}

OLD_STATUS=/var/lib/vps-apps/public/.well-known/rarecloud-app-status

@test "the bootstrap writes the status under its current name only, and never creates the old one" {
  install_recipe
  echo 1 >"$STUB_TMP/install_rc"
  echo 29 >"$VPS_APPS_ROOT$STATE/attempts"
  date +%s >"$VPS_APPS_ROOT$STATE/first-attempt"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = failed:install ]
  [ "$(ls -A "$VPS_APPS_ROOT$STATE/public/.well-known")" = app-status ]
  refute_grep -q 'rarecloud-app-status' <(grep -v '^ *#' "$VPS_APPS_ROOT/usr/local/sbin/vps-apps-bootstrap" | grep -v 'STATUS_FILE_OLD=')
}

# Code from a release before the status file got its current name (a recipe that pins such a commit,
# or a release taken back) writes the old name. The bootstrap then reads it and writes it too.
@test "with an install.sh that writes the old name, the bootstrap keeps its failed:<step> and its ready" {
  install_recipe
  printf '%s' rarecloud-app-status >"$STUB_TMP/install_status_name"
  printf 'failed:docker' >"$STUB_TMP/install_status"
  echo 1 >"$STUB_TMP/install_rc"
  echo 29 >"$VPS_APPS_ROOT$STATE/attempts"
  date +%s >"$VPS_APPS_ROOT$STATE/first-attempt"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(cat "$VPS_APPS_ROOT$OLD_STATUS")" = failed:docker ]
  # The bootstrap wrote installing to the current name; that code never does, so finish copies the
  # final value there too, and both names agree.
  [ "$(status_now)" = failed:docker ]
  # And a good install: ready under both names.
  rm -rf "$VPS_APPS_ROOT"
  mkdir -p "$VPS_APPS_ROOT"
  install_recipe
  printf 'ready' >"$STUB_TMP/install_status"
  rm -f "$STUB_TMP/install_rc"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(cat "$VPS_APPS_ROOT$OLD_STATUS")" = ready ]
  [ "$(status_now)" = ready ]
  [ "$(stat -c %a "$VPS_APPS_ROOT$STATUS")" = 644 ]
}

@test "with ready under the old name, the bootstrap only finishes" {
  install_recipe
  mkdir -p "$VPS_APPS_ROOT$STATE/public/.well-known"
  printf 'ready' >"$VPS_APPS_ROOT$OLD_STATUS"
  printf 'installing' >"$VPS_APPS_ROOT$STATUS"
  run bootstrap
  [ "$status" -eq 0 ]
  [ ! -e "$STUB_TMP/curl.log" ]
  [ ! -e "$STUB_TMP/install.log" ]
  [ "$(cat "$VPS_APPS_ROOT$OLD_STATUS")" = ready ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
}

@test "with an old status file, the bootstrap's own failure goes to both names" {
  install_recipe
  mkdir -p "$VPS_APPS_ROOT$STATE/public/.well-known"
  printf 'installing' >"$VPS_APPS_ROOT$OLD_STATUS"
  echo 1 >"$STUB_TMP/install_rc"
  echo 29 >"$VPS_APPS_ROOT$STATE/attempts"
  date +%s >"$VPS_APPS_ROOT$STATE/first-attempt"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(cat "$VPS_APPS_ROOT$OLD_STATUS")" = failed:install ]
  [ "$(status_now)" = failed:install ]
}

# The bootstrap calls write_status under `|| true`, where errexit does not apply: a write that fails
# (a full disk) must leave the status as it was, never replace it with a file half written.
@test "a status write that fails leaves the status as it was, and no temp file" {
  install_recipe
  mkdir -p "$VPS_APPS_ROOT$STATE/public/.well-known" "$BATS_TEST_TMPDIR/bin"
  printf 'failed:download' >"$VPS_APPS_ROOT$STATUS"
  chmod 0644 "$VPS_APPS_ROOT$STATUS"
  # chmod fails on the status temp file, as the next step after a short write would.
  cat >"$BATS_TEST_TMPDIR/bin/chmod" <<'SH'
#!/usr/bin/env bash
case "$*" in *.status.*) exit 1 ;; esac
exec /bin/chmod "$@"
SH
  chmod 0755 "$BATS_TEST_TMPDIR/bin/chmod"
  echo 1 >"$STUB_TMP/install_rc"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = failed:download ]
  [ "$(stat -c %a "$VPS_APPS_ROOT$STATUS")" = 644 ]
  [ -z "$(find "$VPS_APPS_ROOT$STATE" -name '.status.*')" ]
}

# status_migrate (after_finish, rc update) renames the old status file over the current one at any
# moment: a look for the old file first and then a read of it would miss ready.
@test "the bootstrap finds ready when the status moves to its current name as it reads it" {
  install_recipe
  mkdir -p "$VPS_APPS_ROOT$STATE/public/.well-known"
  printf 'installing' >"$VPS_APPS_ROOT$STATUS"
  printf 'ready' >"$VPS_APPS_ROOT$OLD_STATUS"
  race_bin "$BATS_TEST_TMPDIR/race" cat
  PATH="$BATS_TEST_TMPDIR/race:$PATH" run bootstrap
  [ "$status" -eq 0 ]
  [ ! -e "$STUB_TMP/install.log" ]
  [ ! -e "$VPS_APPS_ROOT$OLD_STATUS" ]
  [ "$(status_now)" = ready ]
}

# The bootstrap runs under umask 077 until it starts install.sh: a first download that fails must not
# leave the status directories closed to everyone but root.
@test "a first failed download leaves the status directories 0755 and the file 0644" {
  install_recipe
  echo 7 >"$STUB_TMP/curl_tar_rc"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = failed:download ]
  [ "$(stat -c %a "$VPS_APPS_ROOT$STATE/public")" = 755 ]
  [ "$(stat -c %a "$VPS_APPS_ROOT$STATE/public/.well-known")" = 755 ]
  [ "$(stat -c %a "$VPS_APPS_ROOT$STATUS")" = 644 ]
}

@test "ready is never overwritten, even by a bad env" {
  install_recipe
  mkdir -p "$VPS_APPS_ROOT$STATE/public/.well-known"
  printf 'ready' >"$VPS_APPS_ROOT$STATUS"
  sed -i 's/^VERSION=.*/VERSION=main/' "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = ready ]
}

@test "an env file with an unknown line or a repeated key is failed:args" {
  install_recipe
  echo 'EXTRA=1' >>"$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 2 ]
  [ "$(status_now)" = "failed:args" ]
  [ ! -e "$STUB_TMP/curl.log" ]
  install_recipe
  echo 'APP=n8n' >>"$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 2 ]
  [ ! -e "$STUB_TMP/curl.log" ]
}

@test "the password is shredded and the timer disabled even when the status cannot be written" {
  install_recipe
  sed -i 's/^VERSION=.*/VERSION=main/' "$VPS_APPS_ROOT/etc/vps-apps/env"
  mkdir -p "$VPS_APPS_ROOT$STATE/public"
  : >"$VPS_APPS_ROOT$STATE/public/.well-known"
  run bootstrap
  [ "$status" -eq 2 ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
}

@test "finishing also shreds the password copy install.sh keeps, in case install.sh was killed" {
  install_recipe
  mkdir -p "$VPS_APPS_ROOT$STATE/public/.well-known"
  printf 'Secret9A' >"$VPS_APPS_ROOT$STATE/.admin-password"
  printf 'ready' >"$VPS_APPS_ROOT$STATUS"
  run bootstrap
  [ "$status" -eq 0 ]
  [ ! -e "$VPS_APPS_ROOT$STATE/.admin-password" ]
  rm -f "$VPS_APPS_ROOT$STATUS"
  install_recipe
  printf 'Secret9A' >"$VPS_APPS_ROOT$STATE/.admin-password"
  echo 2 >"$STUB_TMP/install_rc"
  run bootstrap
  [ "$status" -eq 2 ]
  [ ! -e "$VPS_APPS_ROOT$STATE/.admin-password" ]
}

@test "after a recipe env with an empty VA_IP, rc works from install.sh's app.env and the bootstrap still parses its env" {
  install_recipe
  sed -i 's/^VA_IP=.*/VA_IP=/' "$VPS_APPS_ROOT/etc/vps-apps/env"
  cp "$VPS_APPS_ROOT/etc/vps-apps/env" "$BATS_TEST_TMPDIR/env.before"
  printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$VPS_APPS_ROOT/etc/os-release"
  # The real install.sh as the bootstrap runs it, with the IP the bootstrap detected in memory. The
  # first step is stubbed to fail, so nothing else runs.
  run bash -c '. "$1"; load_code() { base_network() { return 1; }; }; main --app docker --host h1.example.com --ip 192.0.2.207 --password-file "$2"' \
    _ "$BATS_TEST_DIRNAME/../install.sh" "$VPS_APPS_ROOT$pw_file"
  [ "$status" -eq 1 ]
  cmp "$VPS_APPS_ROOT/etc/vps-apps/env" "$BATS_TEST_TMPDIR/env.before"
  run "$BATS_TEST_DIRNAME/../bin/rc" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"Host:   https://h1.example.com"* ]]
  run bootstrap
  [ "$status" -eq 0 ]
  grep -q -- "--ip 192.0.2.207 " "$STUB_TMP/install.log"
}

@test "a final failure asks install.sh to show the failed page; a retryable one does not" {
  install_recipe
  echo 1 >"$STUB_TMP/install_rc"
  run bootstrap
  [ "$status" -eq 0 ]
  refute_grep -qx -- '--site-failed' "$STUB_TMP/install.log"
  echo 29 >"$VPS_APPS_ROOT$STATE/attempts"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(tail -n 1 "$STUB_TMP/install.log")" = "--site-failed" ]
  [ "$(grep -cx -- '--site-failed' "$STUB_TMP/install.log")" -eq 1 ]
}

@test "exit 2 and exit 3 from install.sh are final failures that show the failed page too" {
  install_recipe
  echo 3 >"$STUB_TMP/install_rc"
  run bootstrap
  [ "$status" -eq 3 ]
  [ "$(tail -n 1 "$STUB_TMP/install.log")" = "--site-failed" ]
}

@test "a success never shows the failed page" {
  install_recipe
  run bootstrap
  [ "$status" -eq 0 ]
  refute_grep -qx -- '--site-failed' "$STUB_TMP/install.log"
}

@test "a failing --site-failed never stops the password shred or the timer disable" {
  install_recipe
  echo 2 >"$STUB_TMP/install_rc"
  echo 1 >"$STUB_TMP/site_failed_rc"
  run bootstrap
  [ "$status" -eq 2 ]
  grep -qx -- '--site-failed' "$STUB_TMP/install.log"
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
  [ "$(status_now)" = "failed:args" ]
}

@test "a missing env file is final: failed:args, password shredded, timer disabled" {
  install_recipe
  rm "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 2 ]
  [ "$(status_now)" = "failed:args" ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
  grep -qx 'disable --now vps-apps-install.timer' "$STUB_TMP/systemctl.log"
  [ ! -e "$STUB_TMP/curl.log" ]
}

@test "an env path that cannot be read as a file is final too" {
  install_recipe
  rm "$VPS_APPS_ROOT/etc/vps-apps/env"
  mkdir "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 2 ]
  [ "$(status_now)" = "failed:args" ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
}

@test "the owner email from the panel reaches install.sh, lowercased" {
  EMAILVAL='Owner.Name@Example.COM' run_recipe 'Secret9A' --app n8n --mode starter
  grep -qxF 'ADMIN_EMAIL=Owner.Name@Example.COM' "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 0 ]
  grep -q -- '--mode starter --admin-email owner.name@example.com$' "$STUB_TMP/install.log"
}

@test "an owner email with a dollar sign or backticks runs nothing and is not passed on" {
  local email
  for email in 'a$x@example.com' '`touch '"$BATS_TEST_TMPDIR"'/pwned`@example.com' '$(touch '"$BATS_TEST_TMPDIR"'/pwned)@x.io'; do
    rm -rf "$VPS_APPS_ROOT" "$STUB_TMP/install.log" "$STUB_TMP/curl.log"
    mkdir -p "$VPS_APPS_ROOT"
    EMAILVAL="$email" run_recipe 'Secret9A' --app n8n
    [ ! -e "$BATS_TEST_TMPDIR/pwned" ]
    [ -f "$VPS_APPS_ROOT$pw_file" ]
    grep -qxF "ADMIN_EMAIL=$email" "$VPS_APPS_ROOT/etc/vps-apps/env"
    run bootstrap
    [ "$status" -eq 0 ]
    [ ! -e "$BATS_TEST_TMPDIR/pwned" ]
    [ -s "$STUB_TMP/install.log" ]
    refute_grep -q -- '--admin-email' "$STUB_TMP/install.log"
  done
}

@test "an owner email with a newline makes the env invalid: failed:args" {
  EMAILVAL=$'o@example.com\nVERSION=main' run_recipe 'Secret9A' --app n8n
  run bootstrap
  [ "$status" -eq 2 ]
  [ ! -e "$STUB_TMP/curl.log" ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
  [ "$(status_now)" = "failed:args" ]
}

@test "ADMIN_EMAIL is optional, may be empty, and may appear only once" {
  install_recipe
  grep -qx 'ADMIN_EMAIL=' "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 0 ]
  refute_grep -q -- '--admin-email' "$STUB_TMP/install.log"
  rm -f "$VPS_APPS_ROOT$STATUS" "$STUB_TMP/install.log"
  install_recipe
  sed -i '/^ADMIN_EMAIL=/d' "$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 0 ]
  [ -s "$STUB_TMP/install.log" ]
  rm -f "$VPS_APPS_ROOT$STATUS"
  install_recipe
  echo 'ADMIN_EMAIL=x@example.com' >>"$VPS_APPS_ROOT/etc/vps-apps/env"
  run bootstrap
  [ "$status" -eq 2 ]
  [ "$(status_now)" = "failed:args" ]
}

@test "the bootstrap and install.sh check the owner email with the same rule" {
  local boot lib
  boot="$(grep "^  email_re='" "$BATS_TEST_DIRNAME/../recipe/recipe.sh.tmpl" || grep "^email_re='" "$BATS_TEST_DIRNAME/../recipe/recipe.sh.tmpl")"
  lib="$(grep "^  local email_re='" "$BATS_TEST_DIRNAME/../lib/common.sh")"
  [ -n "$boot" ]
  [ "${boot#*email_re=}" = "${lib#*email_re=}" ]
}

@test "every panel token sits alone in a quoted heredoc, never in a comment or a command" {
  local tmpl="$BATS_TEST_DIRNAME/../recipe/recipe.sh.tmpl" n=0 prev="" line
  while IFS= read -r line; do
    if [[ "$line" == *'{{'* ]]; then
      n=$((n + 1))
      [[ "$prev" =~ \<\<\'[A-Za-z0-9_]+\'$ ]]
    fi
    prev="$line"
  done <"$tmpl"
  [ "$n" -eq 3 ]
}

# The optional step after finish, from the downloaded code (lib/after-finish.sh).

# with_hook <body>: the tarball's lib/after-finish.sh runs <body> after it records, in
# $VPS_APPS_ROOT/af.log, what it was given and what it could reach.
with_hook() {
  cat >"$STUB_TMP/after_finish_hook" <<HOOK
#!/usr/bin/env bash
{
  echo "status=\${VPS_APPS_FINAL_STATUS-unset}"
  if [ -e "\$VPS_APPS_ROOT/etc/vps-apps/password" ]; then echo pw=present; else echo pw=gone; fi
  if grep -qx 'disable --now vps-apps-install.timer' "\$(dirname "\$VPS_APPS_ROOT")/systemctl.log"; then echo timer=off; else echo timer=on; fi
  echo "stub_tmp=\${STUB_TMP-unset} email=\${ADMIN_EMAIL-unset}"
  echo "umask=\$(umask)"
} >>"\$VPS_APPS_ROOT/af.log"
$1
HOOK
}
af_log() { cat "$VPS_APPS_ROOT/af.log"; }

@test "after a ready install the hook runs once the password is gone and the timer is off, with status ready" {
  with_hook 'exit 0'
  install_recipe
  run bootstrap
  [ "$status" -eq 0 ]
  printf 'ready' >"$VPS_APPS_ROOT$STATUS"
  rm -f "$VPS_APPS_ROOT/af.log"
  # install.sh writes ready itself; the stub does not, so the status is seeded and the run repeated.
  install_recipe
  run bootstrap
  [ "$status" -eq 0 ]
  grep -qx 'status=ready' "$VPS_APPS_ROOT/af.log"
  grep -qx 'pw=gone' "$VPS_APPS_ROOT/af.log"
  grep -qx 'timer=off' "$VPS_APPS_ROOT/af.log"
  grep -qx 'stub_tmp=unset email=unset' "$VPS_APPS_ROOT/af.log"
  grep -qx 'umask=0022' "$VPS_APPS_ROOT/af.log"
}

@test "after install.sh succeeds the hook runs with the status install.sh wrote" {
  with_hook 'exit 0'
  printf 'ready' >"$STUB_TMP/install_status"
  install_recipe
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(grep -c '^status=' "$VPS_APPS_ROOT/af.log")" -eq 1 ]
  grep -qx 'status=ready' "$VPS_APPS_ROOT/af.log"
  grep -qx 'pw=gone' "$VPS_APPS_ROOT/af.log"
}

@test "after a final failure the hook runs with the failed status" {
  with_hook 'exit 0'
  install_recipe
  echo 3 >"$STUB_TMP/install_rc"
  run bootstrap
  [ "$status" -eq 3 ]
  grep -qx 'status=failed:os' "$VPS_APPS_ROOT/af.log"
  grep -qx 'pw=gone' "$VPS_APPS_ROOT/af.log"
  grep -qx 'timer=off' "$VPS_APPS_ROOT/af.log"
}

@test "a retryable failure does not run the hook" {
  with_hook 'exit 0'
  install_recipe
  echo 1 >"$STUB_TMP/install_rc"
  run bootstrap
  [ "$status" -eq 0 ]
  [ ! -e "$VPS_APPS_ROOT/af.log" ]
}

@test "a failing hook changes nothing: same exit, password gone, timer off" {
  with_hook 'exit 9'
  install_recipe
  echo 2 >"$STUB_TMP/install_rc"
  run bootstrap
  [ "$status" -eq 2 ]
  grep -qx 'status=failed:args' "$VPS_APPS_ROOT/af.log"
  [ "$(status_now)" = "failed:args" ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
}

@test "a hook that hangs is stopped by its timeout" {
  with_hook 'exec sleep 60'
  install_recipe
  echo 2 >"$STUB_TMP/install_rc"
  local start
  start="$(date +%s)"
  VPS_APPS_AFTER_FINISH_TIMEOUT=2 run bootstrap
  [ "$status" -eq 2 ]
  [ $(($(date +%s) - start)) -lt 30 ]
  grep -qx 'status=failed:args' "$VPS_APPS_ROOT/af.log"
}

@test "no hook in the code, or no code at all, is fine" {
  install_recipe
  echo 7 >"$STUB_TMP/curl_rc"
  echo 29 >"$VPS_APPS_ROOT$STATE/attempts"
  date +%s >"$VPS_APPS_ROOT$STATE/first-attempt"
  run bootstrap
  [ "$status" -eq 0 ]
  [ "$(status_now)" = "failed:download" ]
  [ ! -e "$VPS_APPS_ROOT$pw_file" ]
}

# log_timeout: a timeout first on PATH that logs its arguments and runs the real one.
log_timeout() {
  local real
  real="$(command -v timeout)"
  mkdir -p "$BATS_TEST_TMPDIR/tbin"
  cat >"$BATS_TEST_TMPDIR/tbin/timeout" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$BATS_TEST_TMPDIR/timeout.log"
exec "$real" "\$@"
SH
  chmod +x "$BATS_TEST_TMPDIR/tbin/timeout"
  PATH="$BATS_TEST_TMPDIR/tbin:$PATH"
}

@test "the hook timeout takes only a positive whole number of seconds, else 60" {
  local v
  log_timeout
  for v in 0 -1 abc 5s 07 ' 7' '7 ' 1e3 '7;id' ''; do
    rm -rf "$VPS_APPS_ROOT" "$BATS_TEST_TMPDIR/timeout.log" "$STUB_TMP/systemctl.log"
    mkdir -p "$VPS_APPS_ROOT"
    with_hook 'exit 0'
    install_recipe
    echo 2 >"$STUB_TMP/install_rc"
    VPS_APPS_AFTER_FINISH_TIMEOUT="$v" run bootstrap
    [ "$status" -eq 2 ]
    grep -qx 'status=failed:args' "$VPS_APPS_ROOT/af.log"
    grep -q -- '^--kill-after=5 60 bash ' "$BATS_TEST_TMPDIR/timeout.log"
  done
  rm -rf "$VPS_APPS_ROOT" "$BATS_TEST_TMPDIR/timeout.log"
  mkdir -p "$VPS_APPS_ROOT"
  install_recipe
  VPS_APPS_AFTER_FINISH_TIMEOUT=7 run bootstrap
  [ "$status" -eq 2 ]
  grep -q -- '^--kill-after=5 7 bash ' "$BATS_TEST_TMPDIR/timeout.log"
}
