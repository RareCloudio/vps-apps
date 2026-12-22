#!/usr/bin/env bats
# needrestart, apt's hook on Ubuntu 24.04, must never restart a vps-apps unit that runs apt or must
# not be cut short. A restart of the oneshot install unit, asked for by another process's apt run,
# waits for the new run of the installer, which waits for the dpkg lock that apt run still holds.
load test_helper

SHA=0123456789abcdef0123456789abcdef01234567
CONF=/etc/needrestart/conf.d/vps-apps.conf

setup() {
  shopt -u patsub_replacement 2>/dev/null || true
  ROOT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  NR_SRC="$ROOT_DIR/base/files/needrestart-vps-apps.conf"
  export NR_SRC
  # shellcheck source=../lib/common.sh
  . "$ROOT_DIR/lib/common.sh"
}

# The exact bytes of the file needrestart reads. needrestart.conf evaluates every
# /etc/needrestart/conf.d/*.conf as Perl after its own settings.
expected_conf() {
  cat <<'CONF'
# vps-apps: the units needrestart must never restart after a package upgrade.
# Written by vps-apps (the first-boot recipe, install.sh and rc update) and replaced whole each time.
# needrestart evaluates every /etc/needrestart/conf.d/*.conf after needrestart.conf, so these lines
# add keys to its override_rc defaults. A key set to 0 means: do not restart.
#
# The installer runs apt. A restart of this oneshot unit waits until the new run has finished, and
# that run waits for the dpkg lock that the apt run which called needrestart still holds.
$nrconf{override_rc}->{qr(^vps-apps-install\.service$)} = 0;
# A runner registration uses a request the page hands over once; a restart loses it.
$nrconf{override_rc}->{qr(^vps-apps-(ghrunner|glrunner)-register\.service$)} = 0;
# A new Qdrant API key, asked for once from the server page: a restart would cut the change halfway.
$nrconf{override_rc}->{qr(^vps-apps-qdrant-newkey\.service$)} = 0;
# Hermes Agent settings from its setup page, handed over once: a restart loses them.
$nrconf{override_rc}->{qr(^vps-apps-hermes-apply\.service$)} = 0;
# Hermes Agent's daily image update: a restart would cut the move to a new release halfway, and
# the upgrade waits for it.
$nrconf{override_rc}->{qr(^vps-apps-hermes-update\.service$)} = 0;
# Hermes Agent's watch, every fifteen minutes: a restart would cut a change of the site's route
# halfway, and the upgrade waits for it.
$nrconf{override_rc}->{qr(^vps-apps-hermes-watch\.service$)} = 0;
# The PostgreSQL certificate sync, twice a day: a restart only runs it again, and the upgrade waits
# for it.
$nrconf{override_rc}->{qr(^vps-apps-postgresql-cert\.service$)} = 0;
# A new PostgreSQL password, asked for once from the server page: a restart would cut the change
# halfway.
$nrconf{override_rc}->{qr(^vps-apps-postgresql-newpass\.service$)} = 0;
# The check at boot that makes the PostgreSQL password files agree with the password in force: a
# restart would cut it halfway, and the upgrade waits for it.
$nrconf{override_rc}->{qr(^vps-apps-postgresql-recover\.service$)} = 0;
# The MariaDB certificate sync, twice a day: a restart only runs it again, and the upgrade waits for
# it.
$nrconf{override_rc}->{qr(^vps-apps-mariadb-cert\.service$)} = 0;
# A new MariaDB password, asked for once from the server page: a restart would cut the change
# halfway.
$nrconf{override_rc}->{qr(^vps-apps-mariadb-newpass\.service$)} = 0;
# The check at boot that makes the MariaDB password files agree with the password in force: a
# restart would cut it halfway, and the upgrade waits for it.
$nrconf{override_rc}->{qr(^vps-apps-mariadb-recover\.service$)} = 0;
# The Valkey certificate sync, twice a day: a restart only runs it again, and the upgrade waits for
# it.
$nrconf{override_rc}->{qr(^vps-apps-valkey-cert\.service$)} = 0;
# A new Valkey password, asked for once from the server page: a restart would cut the change
# halfway.
$nrconf{override_rc}->{qr(^vps-apps-valkey-newpass\.service$)} = 0;
# The check at boot that makes the Valkey password files agree with the password in force: a
# restart would cut it halfway, and the upgrade waits for it.
$nrconf{override_rc}->{qr(^vps-apps-valkey-recover\.service$)} = 0;
# The weekly Docker prune: a restart only runs it again, and the upgrade waits for it.
$nrconf{override_rc}->{qr(^vps-apps-docker-prune\.service$)} = 0;
# vps-apps-ghrunner.service, the long-running GitHub runner, is restarted as usual: a restart of it
# does not wait on apt, and it is how the runner picks up a patched library.
# vps-apps-auth.service, the server page's password check, is restarted as usual too: it picks up a
# patched libcrypt or Python, and a restart only forgets the locks on wrong passwords.
# pm2-node.service, PM2 for the nodejs app's user node, is restarted as usual too: it brings back
# the apps saved with pm2 save, as a reboot does, and it is how Node.js picks up a patched C library.
# app.service, the python app's own app run as the user python, is restarted as usual too: it comes
# back in about a second, and it is how the app picks up a patched Python or C library.
# vps-apps-hermes-guard.service, which follows the starts of Hermes Agent's container, is restarted as
# usual too: it only listens to Docker, and a start it misses while it restarts is the watch's next.
CONF
}

# Every systemd service this code writes, with what needrestart does with it (0: never restarted,
# 1: restarted as usual). A new unit fails "every systemd service the code writes has a needrestart
# decision" until it is added here.
UNITS=(
  "vps-apps-install.service 0"
  "vps-apps-ghrunner-register.service 0"
  "vps-apps-glrunner-register.service 0"
  "vps-apps-qdrant-newkey.service 0"
  "vps-apps-hermes-apply.service 0"
  "vps-apps-hermes-update.service 0"
  "vps-apps-hermes-watch.service 0"
  "vps-apps-postgresql-cert.service 0"
  "vps-apps-postgresql-newpass.service 0"
  "vps-apps-postgresql-recover.service 0"
  "vps-apps-mariadb-cert.service 0"
  "vps-apps-mariadb-newpass.service 0"
  "vps-apps-mariadb-recover.service 0"
  "vps-apps-valkey-cert.service 0"
  "vps-apps-valkey-newpass.service 0"
  "vps-apps-valkey-recover.service 0"
  "vps-apps-docker-prune.service 0"
  "vps-apps-ghrunner.service 1"
  # Follows the agent's container starts (docker events): a restart misses nothing the watch does not
  # catch.
  "vps-apps-hermes-guard.service 1"
  # The server page's password check: a restart forgets its locks and waits on nothing.
  "vps-apps-auth.service 1"
  # Oneshots that finish in well under a second and leave no process behind. needrestart finds a
  # unit through its running processes, so it never sees them; a restart would apply the same rules
  # again.
  "vps-apps-docker-user-early.service 1"
  "vps-apps-docker-user.service 1"
  "vps-apps-nft.service 1"
  "vps-apps-ipv6-onlink.service 1"
  # The host app's sync (lib/host-app.sh): a oneshot of the same kind, on a timer.
  "vps-apps-host-app.service 1"
  # Root's SSH keys synced to the nodejs and python apps' users (lib/host-user.sh): oneshots of the
  # same kind, started by a path unit.
  "vps-apps-node-keys.service 1"
  "vps-apps-python-keys.service 1"
  # PM2 for the nodejs app's user node: restarted as usual, as a reboot would. It brings back the
  # apps saved with pm2 save, which the guide ends every deploy with, and a restart is how Node.js
  # picks up a patched C library.
  "pm2-node.service 1"
  # The python app's own app, run as the user python: restarted as usual, as a reboot would. It
  # comes back in about a second, and a restart is how it picks up a patched Python or C library.
  "app.service 1"
)

# nr_decide <conf> <unit...>: "<unit> <0|1>" per unit, decided the way Ubuntu 24.04's needrestart
# (3.6-7ubuntu4.x) does: two of the shipped override_rc defaults, then the file evaluated as
# needrestart.conf evaluates a conf.d snippet, then the first override_rc regex that matches the
# unit name wins (/usr/sbin/needrestart); 1 when none matches.
nr_decide() {
  perl -e '
    our %nrconf = (override_rc => { qr(^dbus) => 0, qr(^docker) => 0 });
    my $fn = shift @ARGV;
    eval do { local(@ARGV, $/) = $fn; <> };
    die "Error parsing $fn: $@" if $@;
    foreach my $rc (@ARGV) {
      my $restart = 1;
      foreach my $re (keys %{$nrconf{override_rc}}) {
        next unless $rc =~ /$re/;
        $restart = $nrconf{override_rc}->{$re};
        last;
      }
      print "$rc $restart\n";
    }' "$@"
}

# run_recipe <app>: render the recipe, fill in the Virtualizor tokens as plain text and run it with sh.
run_recipe() {
  local body
  body="$("$ROOT_DIR/bin/render-recipe" --app "$1" --version "$SHA"; printf x)"
  body="${body%x}"
  body="${body//'{{root_pass}}'/Secret9A}"
  body="${body//'{{vps_hostname}}'/h1.example.com}"
  body="${body//'{{username}}'/}"
  printf '%s' "$body" >"$BATS_TEST_TMPDIR/recipe.sh"
  sh "$BATS_TEST_TMPDIR/recipe.sh" >"$BATS_TEST_TMPDIR/recipe.out" 2>&1
}

# The rule the recipe's copy exists for: the installer, which runs apt, is never restarted.
INSTALL_RULE='$nrconf{override_rc}->{qr(^vps-apps-install\.service$)} = 0;'

# A systemctl that also records, at each call, whether the exclusion is in place with the
# installer's rule.
conf_watching_systemctl() {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat >"$BATS_TEST_TMPDIR/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
state=missing
grep -qxF "$INSTALL_RULE" "$VPS_APPS_ROOT/etc/needrestart/conf.d/vps-apps.conf" 2>/dev/null && state=present
printf '%s conf=%s\n' "$*" "$state" >>"$STUB_TMP/systemctl.log"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/systemctl"
  export INSTALL_RULE
  PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

# recipe_copy_ok <file>: the copy the first-boot recipe writes holds what the recipe is there for,
# without being the source's bytes: the recipe is uploaded to the panel on its own, so a unit added
# later (an app's timer, say) reaches the file through install.sh, which rewrites it whole before its
# first step and runs within the same boot, not through a new upload of the recipe. The copy parses
# as Perl, keeps the installer out of needrestart's restarts, has nothing the panel would fill in,
# and every rule in it is one the source has, so it never skips a unit the source would restart.
recipe_copy_ok() {
  local rule
  if command -v perl >/dev/null 2>&1; then
    perl -c "$1" 2>&1 | grep -q 'syntax OK' || { echo "the recipe's copy is not valid Perl"; return 1; }
    [ "$(nr_decide "$1" vps-apps-install.service)" = "vps-apps-install.service 0" ] ||
      { echo "the recipe's copy does not skip vps-apps-install.service"; return 1; }
  fi
  grep -qxF "$INSTALL_RULE" "$1" || { echo "the recipe's copy has no rule for the installer"; return 1; }
  ! grep -qF '{{' "$1" || { echo "the recipe's copy holds {{"; return 1; }
  ! grep -qF '}}' "$1" || { echo "the recipe's copy holds }}"; return 1; }
  while IFS= read -r rule; do
    grep -qxF -- "$rule" "$NR_SRC" || { echo "a rule the source does not have: $rule"; return 1; }
  done < <(grep -F 'nrconf{' "$1")
}

@test "the exclusion is exactly the expected Perl, with nothing the panel would fill in" {
  expected_conf >"$BATS_TEST_TMPDIR/expected"
  cmp "$BATS_TEST_TMPDIR/expected" "$NR_SRC"
  # The panel replaces {{tokens}} anywhere in the recipe, and the recipe carries this file.
  refute_grep -qF '{{' "$NR_SRC"
  refute_grep -qF '}}' "$NR_SRC"
}

@test "the exclusion parses as Perl, alone and the way needrestart evaluates it" {
  command -v perl >/dev/null 2>&1 || skip "perl is not installed"
  run perl -c "$NR_SRC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"syntax OK"* ]]
  run nr_decide "$NR_SRC" vps-apps-install.service
  [ "$status" -eq 0 ]
  [ "$output" = "vps-apps-install.service 0" ]
}

@test "needrestart skips exactly the units that run apt or must not be cut short" {
  command -v perl >/dev/null 2>&1 || skip "perl is not installed"
  local entry names=() want=""
  for entry in "${UNITS[@]}"; do
    names+=("${entry% *}")
    want+="$entry"$'\n'
  done
  # Not ours: still restarted, or still skipped by needrestart's own defaults, which stay in place.
  names+=(fwupd.service upower.service dbus.service docker.service)
  want+=$'fwupd.service 1\nupower.service 1\ndbus.service 0\ndocker.service 0\n'
  # Near misses: the dot is a literal dot and both ends are anchored.
  names+=(vps-apps-installXservice xvps-apps-install.service vps-apps-install.service.bak vps-apps-ghrunner-registerXservice
    vps-apps-qdrant-newkeyXservice vps-apps-postgresql-certXservice vps-apps-postgresql-newpassXservice
    vps-apps-postgresql-recoverXservice vps-apps-mariadb-certXservice vps-apps-mariadb-newpassXservice
    vps-apps-mariadb-recoverXservice vps-apps-valkey-certXservice vps-apps-valkey-newpassXservice
    vps-apps-valkey-recoverXservice vps-apps-hermes-applyXservice vps-apps-hermes-updateXservice vps-apps-hermes-watchXservice)
  want+=$'vps-apps-installXservice 1\nxvps-apps-install.service 1\nvps-apps-install.service.bak 1\nvps-apps-ghrunner-registerXservice 1\n'
  want+=$'vps-apps-qdrant-newkeyXservice 1\nvps-apps-postgresql-certXservice 1\nvps-apps-postgresql-newpassXservice 1\n'
  want+=$'vps-apps-postgresql-recoverXservice 1\n'
  want+=$'vps-apps-mariadb-certXservice 1\nvps-apps-mariadb-newpassXservice 1\nvps-apps-mariadb-recoverXservice 1\n'
  want+=$'vps-apps-valkey-certXservice 1\nvps-apps-valkey-newpassXservice 1\nvps-apps-valkey-recoverXservice 1\n'
  want+=$'vps-apps-hermes-applyXservice 1\nvps-apps-hermes-updateXservice 1\nvps-apps-hermes-watchXservice 1\n'
  run nr_decide "$NR_SRC" "${names[@]}"
  [ "$status" -eq 0 ]
  [ "$output" = "${want%$'\n'}" ]
}

@test "every systemd service the code writes has a needrestart decision" {
  local entry known="" found
  for entry in "${UNITS[@]}"; do known+="${entry% *}"$'\n'; done
  # vps-apps-$app-register.service is written for both runner apps, vps-apps-$user-keys.service for
  # the users node and python.
  # The unit files shipped in base/files count too, so a unit installed only through a loop over
  # those files (base/50-firewall.sh) cannot be missed. A unit of another name counts by the path the
  # code writes it to (pm2-node.service).
  found="$(cd "$ROOT_DIR" && {
    grep -rhoE --exclude=needrestart-vps-apps.conf --exclude='*.md' 'vps-apps-[A-Za-z0-9$_-]+\.service' install.sh lib base apps bin recipe
    grep -rhoE --exclude='*.md' '/etc/systemd/system/[A-Za-z0-9_-]+\.service' install.sh lib base apps bin recipe | sed 's#.*/##'
    for f in base/files/vps-apps-*.service; do basename "$f"; done
  } |
    sed -e 's/^vps-apps-\$app-register\.service$/vps-apps-ghrunner-register.service\nvps-apps-glrunner-register.service/' \
      -e 's/^vps-apps-\$user-keys\.service$/vps-apps-node-keys.service\nvps-apps-python-keys.service/' |
    sort -u)"
  [ "$found" = "$(printf '%s' "$known" | sort -u)" ]
}

@test "the recipe writes the exclusion before it starts the installer's timer" {
  conf_watching_systemctl
  run_recipe docker
  grep -qx 'enable --now vps-apps-install.timer conf=present' "$STUB_TMP/systemctl.log"
  recipe_copy_ok "$VPS_APPS_ROOT$CONF"
  [ "$(stat -c %a "$VPS_APPS_ROOT$CONF")" = 644 ]
  [ "$(stat -c %a "$VPS_APPS_ROOT/etc/needrestart/conf.d")" = 755 ]
  [ "$(stat -c %a "$VPS_APPS_ROOT/etc/needrestart")" = 755 ]
  # Only the file itself: a temp file must not be left where needrestart reads *.conf.
  [ "$(ls -A "$VPS_APPS_ROOT/etc/needrestart/conf.d")" = vps-apps.conf ]
}

@test "the recipe replaces an older copy of the exclusion" {
  mkdir -p "$VPS_APPS_ROOT/etc/needrestart/conf.d"
  printf '# old\n' >"$VPS_APPS_ROOT$CONF"
  run_recipe n8n
  refute_grep -qx '# old' "$VPS_APPS_ROOT$CONF"
  recipe_copy_ok "$VPS_APPS_ROOT$CONF"
}

@test "recipe_copy_ok refuses a copy with a rule the source does not have, and one without the installer's rule" {
  local f="$BATS_TEST_TMPDIR/copy.conf"
  { cat "$NR_SRC"; echo '$nrconf{override_rc}->{qr(^ssh\.service$)} = 0;'; } >"$f"
  run recipe_copy_ok "$f"
  [ "$status" -ne 0 ]
  [[ "$output" == *"a rule the source does not have"* ]]
  grep -vxF "$INSTALL_RULE" "$NR_SRC" >"$f"
  run recipe_copy_ok "$f"
  [ "$status" -ne 0 ]
  cp "$NR_SRC" "$f"
  run recipe_copy_ok "$f"
  [ "$status" -eq 0 ]
}

# install_driver: install.sh with every step replaced by one that records whether the exclusion is in
# place when it runs (the packages step is the first that runs apt).
install_driver() {
  local pwf="$BATS_TEST_TMPDIR/password"
  echo 'Secret123' >"$pwf"
  mkdir -p "$VPS_APPS_ROOT/etc"
  printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$VPS_APPS_ROOT/etc/os-release"
  cat >"$BATS_TEST_TMPDIR/driver.sh" <<DRV
set -euo pipefail
. "$ROOT_DIR/install.sh"
load_code() {
  local f
  for f in network packages swap sysctl docker firewall proxy ssh motd; do
    eval "base_\$f() { cmp -s \"\$NR_SRC\" \"\$VPS_APPS_ROOT$CONF\" && echo \"\$f conf=present\" >>\"$STUB_TMP/steps.log\" || echo \"\$f conf=missing\" >>\"$STUB_TMP/steps.log\"; }"
  done
  app_prepare() { :; }
  app_up_setup() { :; }
  app_create_admin() { :; }
  app_expose() { printf app >"\$VPS_APPS_ROOT/var/lib/vps-apps/site-mode"; }
  app_ready_check() { :; }
}
main --app docker --host a.example.com --ip 1.2.3.4 --password-file "$pwf"
DRV
}

@test "install.sh writes the exclusion before the first step, and a second run leaves the same file" {
  install_driver
  run env VA_READY_TIMEOUT=2 VA_READY_INTERVAL=1 bash "$BATS_TEST_TMPDIR/driver.sh"
  [ "$status" -eq 0 ]
  grep -qx 'network conf=present' "$STUB_TMP/steps.log"
  grep -qx 'packages conf=present' "$STUB_TMP/steps.log"
  cmp "$NR_SRC" "$VPS_APPS_ROOT$CONF"
  [ "$(stat -c %a "$VPS_APPS_ROOT$CONF")" = 644 ]
  [ "$(stat -c %a "$VPS_APPS_ROOT/etc/needrestart/conf.d")" = 755 ]
  run env VA_READY_TIMEOUT=2 VA_READY_INTERVAL=1 bash "$BATS_TEST_TMPDIR/driver.sh"
  [ "$status" -eq 0 ]
  cmp "$NR_SRC" "$VPS_APPS_ROOT$CONF"
  [ "$(ls -A "$VPS_APPS_ROOT/etc/needrestart/conf.d")" = vps-apps.conf ]
}

@test "install.sh on a ready server (one moved to newer code) still writes the exclusion" {
  install_driver
  run env VA_READY_TIMEOUT=2 VA_READY_INTERVAL=1 bash "$BATS_TEST_TMPDIR/driver.sh"
  [ "$status" -eq 0 ]
  printf '# old\n' >"$VPS_APPS_ROOT$CONF"
  : >"$STUB_TMP/steps.log"
  run env VA_READY_TIMEOUT=2 VA_READY_INTERVAL=1 bash "$BATS_TEST_TMPDIR/driver.sh"
  [ "$status" -eq 0 ]
  [ ! -s "$STUB_TMP/steps.log" ]
  cmp "$NR_SRC" "$VPS_APPS_ROOT$CONF"
}

@test "a resumed install writes the exclusion before the steps that are left" {
  install_driver
  mkdir -p "$VPS_APPS_ROOT/var/lib/vps-apps/steps"
  : >"$VPS_APPS_ROOT/var/lib/vps-apps/steps/network.done"
  : >"$VPS_APPS_ROOT/var/lib/vps-apps/steps/packages.done"
  run env VA_READY_TIMEOUT=2 VA_READY_INTERVAL=1 bash "$BATS_TEST_TMPDIR/driver.sh"
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$STUB_TMP/steps.log")" = 'swap conf=present' ]
}

@test "apt_safe runs apt-get with needrestart suspended, so our own apt runs restart nothing" {
  # shellcheck source=../lib/apt.sh
  . "$ROOT_DIR/lib/apt.sh"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat >"$BATS_TEST_TMPDIR/bin/apt-get" <<'STUB'
#!/usr/bin/env bash
printf 'apt-get %s NEEDRESTART_SUSPEND=%s DEBIAN_FRONTEND=%s\n' "$*" "${NEEDRESTART_SUSPEND-unset}" \
  "${DEBIAN_FRONTEND-unset}" >>"$STUB_TMP/apt-env.log"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/apt-get"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH" apt_safe install foo
  grep -qx 'apt-get -o DPkg::Lock::Timeout=600 -y install foo NEEDRESTART_SUSPEND=1 DEBIAN_FRONTEND=noninteractive' \
    "$STUB_TMP/apt-env.log"
  # Only for apt-get: the caller's environment is left as it was.
  [ -z "${NEEDRESTART_SUSPEND+set}" ]
}
