#!/usr/bin/env bats
load test_helper

# The python app: uv from Astral's GitHub release at a pinned version and checksum, Python itself
# managed by uv for the unprivileged user python, the customer's app in /home/python/app run by the
# hardened system unit app.service (from /home/python/start.sh), a polkit rule that lets python
# restart that one unit, and no container: the proxy reaches the app on the web network's gateway,
# and the firewall lets only that network in on port 8000 (lib/host-app.sh).

setup() {
  ROOT_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  APP_DIR="$ROOT_DIR/apps/python"
  # shellcheck source=../lib/common.sh
  . "$ROOT_DIR/lib/common.sh"
  # shellcheck source=../lib/steps.sh
  . "$ROOT_DIR/lib/steps.sh"
  # shellcheck source=../lib/apt.sh
  . "$ROOT_DIR/lib/apt.sh"
  # shellcheck source=../lib/images.sh
  . "$ROOT_DIR/lib/images.sh"
  # shellcheck source=../lib/compose.sh
  . "$ROOT_DIR/lib/compose.sh"
  # shellcheck source=../base/50-firewall.sh
  . "$ROOT_DIR/base/50-firewall.sh"
  # shellcheck source=../base/60-proxy.sh
  . "$ROOT_DIR/base/60-proxy.sh"
  # shellcheck source=../apps/python/app.sh
  . "$APP_DIR/app.sh"
  VA_HOST=py.example.com
  VA_IP=203.0.113.7
  export VA_HOST VA_IP
  DATA="$(p /opt/vps-apps-data/python)"
  HOME_DIR="$(p /home/python)"
  ETC="$(p /etc/vps-apps)"
  CALLS="$STUB_TMP/calls.log"
  UNIT="$(p /etc/systemd/system/app.service)"
  RULE="$(p /etc/polkit-1/rules.d/50-vps-apps-python.rules)"
  PINNED_AMD64="$VA_PYTHON_UV_SHA256_AMD64"
  # The user python is the test's own user: its home under the test root is owned by that uid, which
  # host_user_safe checks against python's passwd entry.
  TEST_UID="$(/usr/bin/id -u)"
  umask 022
  mkdir -p "$ETC" "$(p /var/lib/vps-apps)" "$(p /root/.ssh)" "$(p /var/log/journal)"
  : >"$ETC/open-ports"
  printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$(p /etc/os-release)"
  BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$BIN"
  stubs
  PATH="$BIN:$PATH"
  # The uv release the tests download: a stand-in with the pinned version, its checksum the one the
  # app checks against (the real ones are pinned in app.sh, see the first tests).
  uv_fixture x86_64-unknown-linux-gnu "$VA_PYTHON_UV_VERSION"
  uv_fixture aarch64-unknown-linux-gnu "$VA_PYTHON_UV_VERSION"
  VA_PYTHON_UV_SHA256_AMD64="$(fixture_sha x86_64-unknown-linux-gnu)"
  VA_PYTHON_UV_SHA256_ARM64="$(fixture_sha aarch64-unknown-linux-gnu)"
  docker() {
    printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
    if [ "$1 $2 $3" = "network inspect web" ]; then
      jq -n '{Id: "0123456789abcdef", Options: {}, IPAM: {Config: [{Subnet: "172.18.0.0/16", Gateway: "172.18.0.1"}]}}'
    fi
  }
  # curl: a download of a uv release gets the fixture its URL names; anything else answers with the
  # page.
  curl() {
    local out="" prev="" a url="${!#}"
    printf '%s\n' "$*" >>"$STUB_TMP/curl.log"
    for a in "$@"; do
      [ "$prev" != -o ] || out="$a"
      prev="$a"
    done
    if [[ "$url" == "$VA_PYTHON_UV_URL/"* ]]; then
      [ ! -e "$STUB_TMP/download_fail" ] || return 22
      cp "$STUB_TMP/fixture/${url##*/}" "$out"
      return
    fi
    [ ! -e "$STUB_TMP/curl_fail" ] || return 7
    printf '%s' "$(cat "$STUB_TMP/page" 2>/dev/null || cat "$APP_DIR/starter/index.html")"
  }
}

# uv_fixture <target> <version> [uv answer] [uvx answer]: a uv release tarball for <target>, as Astral
# packs it (one directory, uv and uvx in it), whose uv says <uv answer> (else "uv <version>
# (<target>)") to --version, and its uvx <uvx answer> (else "uvx <version> (<target>)").
uv_fixture() {
  local d="$STUB_TMP/fixture/src/uv-$1"
  mkdir -p "$d"
  printf '#!/bin/sh\n[ "$1" = --version ] && echo "%s"\nexit 0\n' "${3:-uv $2 ($1)}" >"$d/uv"
  printf '#!/bin/sh\n[ "$1" = --version ] && echo "%s"\nexit 0\n' "${4:-uvx $2 ($1)}" >"$d/uvx"
  chmod 0755 "$d/uv" "$d/uvx"
  tar -C "$STUB_TMP/fixture/src" -czf "$STUB_TMP/fixture/uv-$1.tar.gz" "uv-$1"
}

fixture_sha() {
  sha256sum "$STUB_TMP/fixture/uv-$1.tar.gz" | cut -d' ' -f1
}

# stubs: the system commands the app runs, as stand-ins in $BIN that log to calls.log.
#   getent passwd|shadow python  from $STUB_TMP/passwd_python and shadow_python
#   useradd                      makes the user (the test's own uid): those files, and its home (0755)
#                                under the test root
#   id -nG python                $STUB_TMP/groups_python, else "python"
#   sudo -n -l -U python         not allowed, unless $STUB_TMP/sudo_allowed exists
#   runuser                      logs its argv; a /usr/local/bin/uv command exits with $STUB_TMP/uv_rc,
#                                records its environment in $STUB_TMP/uv_env, and its sync makes a
#                                .venv in ~/app; anything else runs as the test's own user
#   journalctl, systemd-tmpfiles log their argv
#   setsid                       logs its argv, then runs the command after -w
stubs() {
  local root="$VPS_APPS_ROOT"
  cat >"$BIN/getent" <<SH
#!/usr/bin/env bash
printf 'getent %s\n' "\$*" >>"$STUB_TMP/calls.log"
f="$STUB_TMP/\${1}_\${2}"
[ -f "\$f" ] && cat "\$f"
SH
  cat >"$BIN/useradd" <<SH
#!/usr/bin/env bash
printf 'useradd %s\n' "\$*" >>"$STUB_TMP/calls.log"
[ ! -e "$STUB_TMP/useradd_fail" ] || exit 1
printf 'python:x:$TEST_UID:$TEST_UID:Python apps:/home/python:/bin/bash\n' >"$STUB_TMP/passwd_python"
printf 'python:!:20000::::::\n' >"$STUB_TMP/shadow_python"
mkdir -p "$root/home/python" && chmod 0755 "$root/home/python"
SH
  cat >"$BIN/setsid" <<SH
#!/usr/bin/env bash
printf 'setsid %s\n' "\$*" >>"$STUB_TMP/calls.log"
[ "\$1" != -w ] || shift
exec "\$@"
SH
  cat >"$BIN/id" <<SH
#!/usr/bin/env bash
if [ "\$*" = "-nG python" ]; then cat "$STUB_TMP/groups_python" 2>/dev/null || echo python; exit 0; fi
exec /usr/bin/id "\$@"
SH
  cat >"$BIN/sudo" <<SH
#!/usr/bin/env bash
printf 'sudo %s\n' "\$*" >>"$STUB_TMP/calls.log"
printf 'LC_ALL=%s\n' "\${LC_ALL:-}" >>"$STUB_TMP/sudo_env.log"
if [ -e "$STUB_TMP/sudo_allowed" ]; then echo "User python may run the following commands on h:"; echo "    (ALL) ALL"; exit 0; fi
echo "User python is not allowed to run sudo on h."
SH
  cat >"$BIN/chown" <<SH
#!/usr/bin/env bash
printf 'chown %s\n' "\$*" >>"$STUB_TMP/calls.log"
SH
  cat >"$BIN/journalctl" <<SH
#!/usr/bin/env bash
printf 'journalctl %s\n' "\$*" >>"$STUB_TMP/calls.log"
echo "app.service: a journal line"
SH
  cat >"$BIN/systemd-tmpfiles" <<SH
#!/usr/bin/env bash
printf 'systemd-tmpfiles %s\n' "\$*" >>"$STUB_TMP/calls.log"
SH
  cat >"$BIN/runuser" <<SH
#!/usr/bin/env bash
printf 'runuser %s\n' "\$*" >>"$STUB_TMP/calls.log"
case " \$* " in
  *" /usr/local/bin/uv "*)
    printf '%s\n' "\$(readlink /proc/\$\$/fd/0)" >>"$STUB_TMP/uv_stdin.log"
    # What follows -- runs with uv swapped for uvenv, which records the environment uv gets.
    a=() s=0
    for x in "\$@"; do
      if [ "\$s" = 0 ]; then [ "\$x" != -- ] || s=1; continue; fi
      if [ "\$s" = 1 ] && [ "\$x" = /usr/local/bin/uv ]; then a+=("$STUB_TMP/uvenv"); s=2; else a+=("\$x"); fi
    done
    "\${a[@]}" </dev/null >/dev/null 2>&1 || true
    [ ! -f "$STUB_TMP/uv_rc" ] || exit "\$(cat "$STUB_TMP/uv_rc")"
    case " \$* " in
      *" sync "*)
        v="$root/home/python/app/.venv/bin"
        mkdir -p "\$v"
        # A python that leaves a mark when anything runs it, and uv's own pyvenv.cfg.
        printf '#!/bin/sh\n: >"%s/venv_python_ran"\necho "Python 3.15.3"\n' "$STUB_TMP" >"\$v/python"
        printf '#!/bin/sh\nexit 0\n' >"\$v/uvicorn"
        chmod 0755 "\$v/python" "\$v/uvicorn"
        printf 'home = /home/python/.local/share/uv/python/cpython-3.15-linux-x86_64-gnu/bin\nimplementation = CPython\nuv = 0.13.15\nversion_info = 3.15\ninclude-system-site-packages = false\nprompt = app\n' >"\$v/../pyvenv.cfg"
        ;;
    esac
    exit 0
    ;;
esac
# Anything else runs, as the test's own user: what python would do in its home.
while [ "\$#" -gt 0 ] && [ "\$1" != -- ]; do shift; done
shift
exec "\$@"
SH
  chmod +x "$BIN"/*
  # uvenv: in uv's place, the environment uv would get, one variable a line, in uv_env.
  printf '#!/bin/sh\nenv >"%s/uv_env"\n' "$STUB_TMP" >"$STUB_TMP/uvenv"
  chmod +x "$STUB_TMP/uvenv"
}

# root_keys <text>: root's authorized_keys.
root_keys() {
  printf '%s\n' "$1" >"$(p /root/.ssh/authorized_keys)"
}

# installed: the app prepared and started, as the install leaves it before app_expose.
installed() {
  app_prepare
  app_up_setup
}

# uv_lines: every uv command python ran for root, one per line, as "<user> <uv args>".
uv_lines() {
  sed -n 's/^runuser -u \([a-z]*\) -- .* \/usr\/local\/bin\/uv \(.*\)$/\1 \2/p' "$CALLS"
}

# tree_sum <dir>: a checksum of every file's path, mode and content under the directory.
tree_sum() {
  (cd "$1" && find . -printf '%p %m\n' | sort && find . -type f -print0 | sort -z | xargs -0 -r sha256sum)
}

# real_tool <name>: the path of the machine's own <name>, past this file's stubs in $BIN and the shared
# ones in tests/stubs.
real_tool() {
  local d
  while IFS= read -r d; do
    [ "$d" = "$BIN" ] || [ "$d" = "$BATS_TEST_DIRNAME/stubs" ] && continue
    [ -x "$d/$1" ] && { echo "$d/$1"; return 0; }
  done < <(tr ':' '\n' <<<"$PATH")
  return 1
}

# --- uv, pinned by version and checksum ---------------------------------------------------------

@test "uv is pinned to one exact version, with a sha256 for each architecture, from Astral's GitHub releases" {
  [[ "$VA_PYTHON_UV_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
  [ "$(grep -c '^VA_PYTHON_UV_VERSION=' "$APP_DIR/app.sh")" = 1 ]
  [[ "$PINNED_AMD64" =~ ^[0-9a-f]{64}$ ]]
  local arm
  arm="$(sed -n 's/^VA_PYTHON_UV_SHA256_ARM64=//p' "$APP_DIR/app.sh")"
  [[ "$arm" =~ ^[0-9a-f]{64}$ ]]
  [ "$arm" != "$PINNED_AMD64" ]
  [ "$VA_PYTHON_UV_URL" = https://github.com/astral-sh/uv/releases/download ]
}

@test "app_prepare downloads uv over HTTPS only, checks its sha256, and installs uv and uvx as root's files, 0755" {
  app_prepare
  local dl
  dl="$(grep -F "$VA_PYTHON_UV_URL/" "$STUB_TMP/curl.log")"
  [ "$(grep -c . <<<"$dl")" = 1 ]
  [[ "$dl" == *"--proto =https "* ]]
  [[ "$dl" == *" $VA_PYTHON_UV_URL/$VA_PYTHON_UV_VERSION/uv-x86_64-unknown-linux-gnu.tar.gz" ]]
  local f
  for f in uv uvx; do
    cmp "$(p /usr/local/bin/$f)" "$STUB_TMP/fixture/src/uv-x86_64-unknown-linux-gnu/$f"
    [ "$(stat -c %a "$(p /usr/local/bin/$f)")" = 755 ]
  done
  [ "$(python_uv_version)" = "$VA_PYTHON_UV_VERSION" ]
}

@test "a uv download whose sha256 is not the pinned one is refused, and nothing is installed" {
  VA_PYTHON_UV_SHA256_AMD64="$PINNED_AMD64"
  run app_prepare
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not match"* ]]
  [ ! -e "$(p /usr/local/bin/uv)" ] && [ ! -e "$(p /usr/local/bin/uvx)" ]
}

@test "a uv that does not say the pinned version is refused, even with the right checksum" {
  uv_fixture x86_64-unknown-linux-gnu "$VA_PYTHON_UV_VERSION" 'uv 0.0.1 (x86_64-unknown-linux-gnu)'
  VA_PYTHON_UV_SHA256_AMD64="$(fixture_sha x86_64-unknown-linux-gnu)"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$(p /usr/local/bin/uv)" ]
}

@test "a uvx that does not say the pinned version is refused, even with the right checksum, and nothing is installed" {
  uv_fixture x86_64-unknown-linux-gnu "$VA_PYTHON_UV_VERSION" '' 'uvx 0.0.1 (x86_64-unknown-linux-gnu)'
  VA_PYTHON_UV_SHA256_AMD64="$(fixture_sha x86_64-unknown-linux-gnu)"
  run app_prepare
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not hold uv $VA_PYTHON_UV_VERSION"* ]]
  [ ! -e "$(p /usr/local/bin/uv)" ] && [ ! -e "$(p /usr/local/bin/uvx)" ]
}

@test "uv at the pinned version with uvx gone or older is installed again, uvx with it" {
  local uvx
  app_prepare
  uvx="$(p /usr/local/bin/uvx)"
  printf '#!/bin/sh\necho "uvx 0.13.1 (x86_64-unknown-linux-gnu)"\n' >"$uvx"
  : >"$STUB_TMP/curl.log"
  app_prepare
  grep -qF "$VA_PYTHON_UV_URL/" "$STUB_TMP/curl.log"
  cmp "$uvx" "$STUB_TMP/fixture/src/uv-x86_64-unknown-linux-gnu/uvx"
  rm "$uvx"
  : >"$STUB_TMP/curl.log"
  app_prepare
  grep -qF "$VA_PYTHON_UV_URL/" "$STUB_TMP/curl.log"
  cmp "$uvx" "$STUB_TMP/fixture/src/uv-x86_64-unknown-linux-gnu/uvx"
}

@test "a failed uv download fails app_prepare and installs nothing" {
  : >"$STUB_TMP/download_fail"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$(p /usr/local/bin/uv)" ]
}

@test "an arm64 server gets uv's aarch64 build, checked against its own sha256" {
  dpkg() { echo arm64; }
  app_prepare
  grep -qF "/uv-aarch64-unknown-linux-gnu.tar.gz" "$STUB_TMP/curl.log"
  cmp "$(p /usr/local/bin/uv)" "$STUB_TMP/fixture/src/uv-aarch64-unknown-linux-gnu/uv"
  # The aarch64 build checked against the amd64 sum is refused.
  rm -f "$(p /usr/local/bin/uv)" "$(p /usr/local/bin/uvx)"
  VA_PYTHON_UV_SHA256_ARM64="$VA_PYTHON_UV_SHA256_AMD64"
  run app_prepare
  [ "$status" -ne 0 ]
  [ ! -e "$(p /usr/local/bin/uv)" ]
}

@test "an architecture uv has no pinned build for is refused" {
  dpkg() { echo riscv64; }
  run app_prepare
  [ "$status" -ne 0 ]
  [[ "$output" == *"riscv64"* ]]
  [ ! -s "$STUB_TMP/curl.log" ] || refute_grep -qF "$VA_PYTHON_UV_URL" "$STUB_TMP/curl.log"
}

@test "uv is not downloaded again while the pinned version is installed" {
  app_prepare
  : >"$STUB_TMP/curl.log"
  app_prepare
  refute_grep -qF "$VA_PYTHON_UV_URL" "$STUB_TMP/curl.log"
}

@test "app_prepare installs git and polkit from Ubuntu, and leaves Ubuntu's python3 alone" {
  app_prepare
  grep -qxF 'apt-get -o DPkg::Lock::Timeout=600 -y install git polkitd' "$CALLS"
  refute_grep -qE '^apt-get .*(python3|pip)' "$CALLS"
}

@test "uv takes only the Pythons it manages, never Ubuntu's: /etc/uv/uv.toml, 0644, at install and from rc update" {
  # Ubuntu's python3 has no headers: a repository pinned to 3.12 would build its native packages
  # against it and fail. uv reads /etc/uv/uv.toml as its system-wide settings, for python too.
  local conf
  conf="$(p /etc/uv/uv.toml)"
  app_prepare
  [ "$(cat "$conf")" = 'python-preference = "only-managed"' ]
  [ "$(stat -c %a "$conf")" = 644 ]
  app_up_setup
  app_expose
  printf 'python-preference = "system"\n' >"$conf"
  app_update_host
  [ "$(cat "$conf")" = 'python-preference = "only-managed"' ]
  rm "$conf"
  app_update_host
  [ "$(cat "$conf")" = 'python-preference = "only-managed"' ]
}

# --- the user python ----------------------------------------------------------------------------

@test "the user python is a regular user with its own group, a home in /home/python and bash, made once" {
  app_prepare
  # A regular user, not --system: journald keeps the logs of its processes in a journal file it may read.
  grep -qxF 'useradd --user-group --create-home --home-dir /home/python --shell /bin/bash --comment Python-apps python' "$CALLS"
  : >"$CALLS"
  app_prepare
  refute_grep -q '^useradd' "$CALLS"
}

@test "app_prepare refuses a python user with a password, a root or system uid, another home, or rights over the server" {
  local case u="$TEST_UID"
  # ok first: the user as host_user_make leaves it passes, so every refusal below is for its own reason.
  for case in ok password passwd-hash passwd-empty uid0 system-uid nobody home home-link home-file home-owner \
    home-group-write home-world-write sudo-group docker-group adm-sudo sudoers shadow disk adm systemd-journal \
    kvm libvirt incus-admin; do
    rm -rf "$VPS_APPS_ROOT" "$STUB_TMP/sudo_allowed" "$STUB_TMP/groups_python" "$BATS_TEST_TMPDIR/elsewhere"
    mkdir -p "$VPS_APPS_ROOT/root/.ssh" "$VPS_APPS_ROOT/etc"
    printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$(p /etc/os-release)"
    printf 'python:x:%s:%s::/home/python:/bin/bash\n' "$u" "$u" >"$STUB_TMP/passwd_python"
    printf 'python:!:20000::::::\n' >"$STUB_TMP/shadow_python"
    mkdir -p "$(p /home/python)"
    chmod 0750 "$(p /home/python)"
    case "$case" in
      ok) ;;
      password) printf 'python:$6$salt$hash:20000::::::\n' >"$STUB_TMP/shadow_python" ;;
      # A password in /etc/passwd itself, where the shadow file is never read.
      passwd-hash) printf 'python:$6$salt$hash:%s:%s::/home/python:/bin/bash\n' "$u" "$u" >"$STUB_TMP/passwd_python" ;;
      passwd-empty) printf 'python::%s:%s::/home/python:/bin/bash\n' "$u" "$u" >"$STUB_TMP/passwd_python" ;;
      uid0) printf 'python:x:0:0::/home/python:/bin/bash\n' >"$STUB_TMP/passwd_python" ;;
      # A system uid keeps the app's logs in the system journal, where python cannot read them.
      system-uid) printf 'python:x:998:998::/home/python:/bin/bash\n' >"$STUB_TMP/passwd_python" ;;
      nobody) printf 'python:x:65534:65534::/home/python:/bin/bash\n' >"$STUB_TMP/passwd_python" ;;
      home) printf 'python:x:%s:%s::/srv/python:/bin/bash\n' "$u" "$u" >"$STUB_TMP/passwd_python" ;;
      home-link)
        rm -rf "$(p /home/python)"
        mkdir -p "$BATS_TEST_TMPDIR/elsewhere"
        ln -s "$BATS_TEST_TMPDIR/elsewhere" "$(p /home/python)"
        ;;
      home-file) rm -rf "$(p /home/python)" && : >"$(p /home/python)" ;;
      # The home belongs to another uid than python's.
      home-owner) printf 'python:x:%s:%s::/home/python:/bin/bash\n' "$((u + 1))" "$((u + 1))" >"$STUB_TMP/passwd_python" ;;
      home-group-write) chmod 0770 "$(p /home/python)" ;;
      home-world-write) chmod 0757 "$(p /home/python)" ;;
      sudo-group) echo 'python sudo' >"$STUB_TMP/groups_python" ;;
      docker-group) echo 'python docker' >"$STUB_TMP/groups_python" ;;
      adm-sudo) echo 'python admin' >"$STUB_TMP/groups_python" ;;
      sudoers) : >"$STUB_TMP/sudo_allowed" ;;
      shadow | disk | adm | systemd-journal | kvm | libvirt | incus-admin) echo "python $case" >"$STUB_TMP/groups_python" ;;
    esac
    run app_prepare
    if [ "$case" = ok ]; then
      [ "$status" -eq 0 ] || { echo "refused the user as it is made: $output"; return 1; }
      continue
    fi
    [ "$status" -ne 0 ] || { echo "accepted: $case"; return 1; }
    [[ "$output" == *"the user python"* ]] || { echo "$case refused for another reason: $output"; return 1; }
  done
}

@test "the user check reads sudo's answer in the C locale, where its words are the ones it looks for" {
  LC_ALL=de_DE.UTF-8 app_prepare
  [ -s "$STUB_TMP/sudo_env.log" ]
  [ "$(sort -u "$STUB_TMP/sudo_env.log")" = LC_ALL=C ]
}

@test "an empty password field is a password anyone can use: refused" {
  printf 'python:x:%s:%s::/home/python:/bin/bash\n' "$TEST_UID" "$TEST_UID" >"$STUB_TMP/passwd_python"
  printf 'python::20000::::::\n' >"$STUB_TMP/shadow_python"
  mkdir -p "$(p /home/python)"
  run app_prepare
  [ "$status" -ne 0 ]
}

@test "root's SSH keys reach python in the block of its own file, 0600, written by python" {
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  app_prepare
  local keys="$HOME_DIR/.ssh/authorized_keys"
  [ -f "$keys" ] && [ ! -L "$keys" ]
  [ "$(sed -n '/^# BEGIN vps-apps: root keys$/,/^# END vps-apps: root keys$/p' "$keys" | grep -v '^#')" = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop' ]
  [ "$(stat -c %a "$keys")" = 600 ]
  [ "$(stat -c %a "$HOME_DIR/.ssh")" = 700 ]
  grep -qE '^runuser -u python -- env -i .* /bin/sh -c .*authorized_keys' "$CALLS"
  refute_grep -q '^chown' "$CALLS"
}

@test "a key added to root later reaches python: a path unit on root's file runs the sync, installed with the app" {
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  app_prepare
  local d
  d="$(p /usr/local/lib/systemd/system)"
  grep -qxF 'PathChanged=/root/.ssh/authorized_keys' "$d/vps-apps-python-keys.path"
  grep -qxF 'ExecStart=/bin/bash /opt/vps-apps/current/lib/host-user.sh sync-keys python' "$d/vps-apps-python-keys.service"
  grep -qxF 'systemctl enable --now vps-apps-python-keys.path' "$CALLS"
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOther other@host'
  host_user_sync_keys python
  grep -q 'other@host' "$HOME_DIR/.ssh/authorized_keys"
  refute_grep -q 'customer@laptop' "$HOME_DIR/.ssh/authorized_keys"
}

@test "python's own keys are kept beside the block, and nothing is made when root has no keys" {
  app_prepare
  [ ! -e "$HOME_DIR/.ssh/authorized_keys" ]
  mkdir -p "$HOME_DIR/.ssh"
  printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMine deploy@ci\n' >"$HOME_DIR/.ssh/authorized_keys"
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  app_prepare
  [ "$(head -n 1 "$HOME_DIR/.ssh/authorized_keys")" = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMine deploy@ci' ]
  grep -qxF 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop' "$HOME_DIR/.ssh/authorized_keys"
}

@test "a key sync that fails in rc update is reported and does not stop the update" {
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  installed
  app_expose
  rm -rf "$HOME_DIR/.ssh"
  mkdir -p "$BATS_TEST_TMPDIR/elsewhere"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$HOME_DIR/.ssh"
  run app_update_host
  [ "$status" -eq 0 ]
  [[ "$output" == *"root's SSH keys were not synced to python"* ]]
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/elsewhere")" ]
}

@test "rc update writes the key units again and syncs python's block with root's keys" {
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  installed
  app_expose
  rm "$(p /usr/local/lib/systemd/system/vps-apps-python-keys.path)"
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOther other@host'
  app_update_host
  [ -f "$(p /usr/local/lib/systemd/system/vps-apps-python-keys.path)" ]
  # rc update runs the sync bounded (60 seconds), as the unit does.
  grep -qxF '  host_user_keys_setup python bounded ||' <(sed -n '/^app_update_host()/,/^}/p' "$APP_DIR/app.sh" | sed 's/ echo .*$//')
  grep -q 'other@host' "$HOME_DIR/.ssh/authorized_keys"
  refute_grep -q 'customer@laptop' "$HOME_DIR/.ssh/authorized_keys"
}

# --- the starter app and start.sh ---------------------------------------------------------------

@test "the starter app goes to /home/python/app, written by python, and an existing app is kept" {
  app_prepare
  local f
  [ "$(ls -A "$HOME_DIR/app" | sort | tr '\n' ' ')" = ".python-version index.html main.py pyproject.toml uv.lock " ]
  for f in .python-version index.html main.py pyproject.toml uv.lock; do
    cmp "$HOME_DIR/app/$f" "$APP_DIR/starter/$f"
    [ "$(stat -c %a "$HOME_DIR/app/$f")" = 644 ]
  done
  [ "$(stat -c %a "$HOME_DIR/app")" = 755 ]
  # The script python runs spans lines: its call is read as one line.
  tr '\n' ' ' <"$CALLS" | grep -qE 'runuser -u python -- env -i [^;]* /bin/sh -c .*-starter\.XXXXXX.*tar -x.* sh [^ ]*/home/python app '
  refute_grep -q '^chown' "$CALLS"
  [ -z "$(find "$HOME_DIR" -maxdepth 1 -name '.app-starter.*')" ]
  printf 'my app\n' >"$HOME_DIR/app/main.py"
  app_prepare
  [ "$(cat "$HOME_DIR/app/main.py")" = 'my app' ]
}

@test "start.sh goes to /home/python/start.sh once, 0700, written by python: then it is the customer's" {
  app_prepare
  local s="$HOME_DIR/start.sh"
  cmp "$s" "$APP_DIR/start.sh"
  [ "$(stat -c %a "$s")" = 700 ]
  tr '\n' ' ' <"$CALLS" | grep -qE 'runuser -u python -- env -i [^;]* /bin/sh -c .* sh [^ ]*/home/python start\.sh 0700 '
  printf '#!/bin/sh\nexec gunicorn x\n' >"$s"
  app_prepare
  [ "$(cat "$s")" = "$(printf '#!/bin/sh\nexec gunicorn x')" ]
}

@test "start.sh runs uvicorn from the app's venv on PORT and every address, and shows the gunicorn line" {
  local s="$APP_DIR/start.sh"
  sh -n "$s"
  [ "$(head -n 1 "$s")" = '#!/bin/sh' ]
  # The proxy reaches the app from its container, so the app trusts the X-Forwarded-Proto and
  # X-Forwarded-For it sets from any address: only the proxy's network reaches port 8000, and the
  # proxy replaces those headers a visitor sends.
  [ "$(grep -v '^#' "$s" | grep -v '^$')" = "exec /home/python/app/.venv/bin/uvicorn main:app --host 0.0.0.0 --port \"\${PORT:-8000}\" --forwarded-allow-ips '*'" ]
  grep -qxF "#   exec /home/python/app/.venv/bin/gunicorn myproject.wsgi --bind \"0.0.0.0:\${PORT:-8000}\" --workers 2 --forwarded-allow-ips '*' --forwarder-headers ''" "$s"
  # gunicorn comes from the repository's own dependencies, never from a uv add on the server.
  grep -qF 'uv add gunicorn' "$s"
  grep -qiF 'never' "$s"
  refute_grep -qF 'cd ~/app && uv add gunicorn' "$s"
}

@test "root writes nothing through a link planted in python's home" {
  local link target
  for link in .ssh .ssh/authorized_keys app start.sh; do
    rm -rf "$VPS_APPS_ROOT" "$BATS_TEST_TMPDIR/elsewhere"
    mkdir -p "$VPS_APPS_ROOT/root/.ssh" "$VPS_APPS_ROOT/etc" "$VPS_APPS_ROOT/var/log/journal" "$BATS_TEST_TMPDIR/elsewhere"
    printf 'ID=ubuntu\nVERSION_ID="24.04"\n' >"$(p /etc/os-release)"
    root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
    printf 'python:x:%s:%s::/home/python:/bin/bash\n' "$TEST_UID" "$TEST_UID" >"$STUB_TMP/passwd_python"
    printf 'python:!:20000::::::\n' >"$STUB_TMP/shadow_python"
    mkdir -p "$HOME_DIR/$(dirname "$link")"
    chmod 0755 "$HOME_DIR"
    case "$link" in
      .ssh | app) target="$BATS_TEST_TMPDIR/elsewhere" ;;
      *) target="$BATS_TEST_TMPDIR/elsewhere/planted" ;;
    esac
    ln -s "$target" "$HOME_DIR/$link"
    run app_prepare
    [ -z "$(ls -A "$BATS_TEST_TMPDIR/elsewhere")" ] || { echo "written through $link"; ls -la "$BATS_TEST_TMPDIR/elsewhere"; return 1; }
  done
  refute_grep -q '^chown' "$CALLS"
}

@test "the starter pins the current Python line, and its lock holds FastAPI and Uvicorn" {
  local s="$APP_DIR/starter"
  [ "$(cat "$s/.python-version")" = 3.15 ]
  grep -qxF 'requires-python = ">=3.15"' "$s/pyproject.toml"
  grep -qxF 'requires-python = ">=3.15"' "$s/uv.lock"
  grep -qxF 'name = "fastapi"' "$s/uv.lock"
  grep -qxF 'name = "uvicorn"' "$s/uv.lock"
  # A virtual project: uv installs its dependencies and never builds the app itself.
  refute_grep -q 'build-system' "$s/pyproject.toml"
  grep -qxF 'source = { virtual = "." }' "$s/uv.lock"
}

@test "every package in the starter's lock has a wheel for Python 3.15 on Linux x86_64 and aarch64: nothing compiles on the server" {
  local py
  py="$(real_tool python3)" || skip "python3 is not installed"
  "$py" -c 'import tomllib' 2>/dev/null || skip "python3 has no tomllib"
  run "$py" - "$APP_DIR/starter/uv.lock" <<'PY'
import sys, tomllib
lock = tomllib.load(open(sys.argv[1], "rb"))
bad = []
for pkg in lock["package"]:
    if "virtual" in pkg.get("source", {}):
        continue
    names = [w["url"].rsplit("/", 1)[-1] for w in pkg.get("wheels", [])]
    for arch in ("x86_64", "aarch64"):
        def fits(n):
            tags = n[:-4].split("-")[-3:]
            py, abi, plat = tags
            pys = py.split(".")
            if not ({"py3", "cp315"} & set(pys) or ("abi3" in abi and any(p.startswith("cp3") for p in pys))):
                return False
            return plat == "any" or ("manylinux" in plat and plat.endswith(arch))
        if not any(fits(n) for n in names):
            bad.append(f"{pkg['name']} {arch}")
print("\n".join(bad))
sys.exit(1 if bad else 0)
PY
  [ "$status" -eq 0 ] || { echo "no wheel: $output"; return 1; }
}

@test "the starter's main.py serves index.html at / with FastAPI, and binds no port itself" {
  local m="$APP_DIR/starter/main.py"
  grep -qxF 'app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)' "$m"
  grep -qF '"index.html"' "$m"
  refute_grep -qE 'uvicorn\.run|\.bind\(|8000' "$m"
  local py
  py="$(real_tool python3)" || skip "python3 is not installed"
  "$py" -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "$m"
}

@test "the starter answers on PORT with its page, served by the real uvicorn from a real uv sync" {
  local real_uv real_curl port pid body i work
  real_uv="$(real_tool uv)" || skip "uv is not installed"
  real_curl="$(real_tool curl)" || skip "curl is not installed"
  # Only no network skips: a uv sync --frozen that fails with the network there is a failure.
  "$real_curl" -fsS --max-time 10 -o /dev/null https://pypi.org/simple/uvicorn/ 2>/dev/null &&
    "$real_curl" -fsSI --max-time 10 -o /dev/null https://github.com/ 2>/dev/null || skip "no network to PyPI and GitHub"
  work="$BATS_TEST_TMPDIR/starter"
  cp -r "$APP_DIR/starter" "$work"
  (cd "$work" && "$real_uv" sync --frozen -q)
  port=$((20000 + RANDOM % 20000))
  (cd "$work" && exec .venv/bin/uvicorn main:app --host 0.0.0.0 --port "$port") >"$BATS_TEST_TMPDIR/server.log" 2>&1 &
  pid=$!
  for i in $(seq 100); do
    body="$("$real_curl" -fsS --max-time 2 "http://127.0.0.1:$port/" 2>/dev/null)" && break
    sleep 0.1
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  grep -q 'Your Python server is ready' <<<"$body"
  [ "$("$work/.venv/bin/python" -c 'import sys; print("%d.%d" % sys.version_info[:2])')" = 3.15 ]
}

# --- app.service --------------------------------------------------------------------------------

@test "app.service runs start.sh as python from ~/app, hardened, with its logs in the journal" {
  installed
  local d
  [ "$(stat -c %a "$UNIT")" = 644 ]
  for d in 'Type=exec' 'User=python' 'Group=python' 'WorkingDirectory=/home/python/app' \
    'Environment=PORT=8000' 'Environment=PYTHONUNBUFFERED=1' 'ExecStart=/home/python/start.sh' 'Restart=on-failure' 'RestartSec=2' \
    'NoNewPrivileges=yes' 'PrivateTmp=yes' 'ProtectSystem=strict' 'ReadWritePaths=/home/python' \
    'ProtectHome=tmpfs' 'BindPaths=/home/python' 'ProtectKernelTunables=yes' 'ProtectKernelModules=yes' \
    'ProtectControlGroups=yes' 'RestrictSUIDSGID=yes' 'LockPersonality=yes' 'RestrictRealtime=yes' \
    'LimitCORE=0' 'LimitNOFILE=65536' 'StartLimitIntervalSec=0' 'WantedBy=multi-user.target'; do
    grep -qxF "$d" "$UNIT" || { echo "missing: $d"; return 1; }
  done
  # PID 1 reads nothing of python's as root: no environment file and no log file in its home.
  refute_grep -qE '^(EnvironmentFile|StandardOutput|StandardError|LogsDirectory)=' "$UNIT"
  refute_grep -qE '^User=root|^PermissionsStartOnly|^ExecStart=[+!]' "$UNIT"
  refute_grep -q 'infinity' "$UNIT"
}

@test "app_up_setup syncs the starter with uv as python, then enables and starts app.service and waits for it" {
  installed
  [ "$(uv_lines)" = 'python --directory /home/python/app sync --frozen' ]
  grep -qxF 'enable app.service' "$STUB_TMP/systemctl.log"
  grep -qxF 'start app.service' "$STUB_TMP/systemctl.log"
  [ "$(grep -n '^runuser .*/usr/local/bin/uv .* sync' "$CALLS" | cut -d: -f1)" -lt "$(grep -n 'systemctl start app.service' "$CALLS" | cut -d: -f1)" ]
  grep -qF 'http://127.0.0.1:8000/' "$STUB_TMP/curl.log"
  [ -f "$(p /etc/systemd/system/vps-apps-host-app.service)" ]
  [ -f "$(p /etc/systemd/system/vps-apps-host-app.timer)" ]
}

@test "uv runs as python with python's own environment only, its input /dev/null" {
  export VA_ROOT_SECRET=from-root
  installed
  [ -s "$STUB_TMP/uv_env" ]
  refute_grep -q 'VA_ROOT_SECRET\|from-root' "$STUB_TMP/uv_env"
  [ "$(grep -vE '^(PWD|OLDPWD|SHLVL|_)=' "$STUB_TMP/uv_env" | cut -d= -f1 | sort | tr '\n' ' ')" = 'HOME LANG LOGNAME PATH USER ' ]
  grep -qxF 'HOME=/home/python' "$STUB_TMP/uv_env"
  grep -qxF 'USER=python' "$STUB_TMP/uv_env"
  [ "$(sort -u "$STUB_TMP/uv_stdin.log")" = /dev/null ]
  [ "$(uv_lines | cut -d' ' -f1 | sort -u)" = python ]
}

@test "app_up_setup fails when uv sync fails, before app.service starts" {
  app_prepare
  echo 1 >"$STUB_TMP/uv_rc"
  run app_up_setup
  [ "$status" -ne 0 ]
  refute_grep -qxF 'start app.service' "$STUB_TMP/systemctl.log"
}

@test "app_up_setup fails when the app never answers on port 8000" {
  app_prepare
  : >"$STUB_TMP/curl_fail"
  VA_PYTHON_WAIT=1
  run app_up_setup
  [ "$status" -ne 0 ]
}

@test "app_prepare keeps the journal on disk, as Ubuntu does, so python can read its app's logs" {
  # journald splits the journal by user only once it writes to /var/log/journal, which it does after
  # its flush (and then marks /run/systemd/journal/flushed): the directory alone is not enough.
  local flushed
  flushed="$(p /run/systemd/journal/flushed)"
  mkdir -p "$(dirname "$flushed")"
  : >"$flushed"
  app_prepare
  refute_grep -qE '^(systemd-tmpfiles|journalctl)' "$CALLS"
  # The directory is there but journald has not moved to it: set it up and flush.
  rm "$flushed"
  : >"$CALLS"
  app_prepare
  grep -qxF 'systemd-tmpfiles --create --prefix /var/log/journal' "$CALLS"
  grep -qxF 'journalctl --flush' "$CALLS"
  # No directory at all.
  rmdir "$(p /var/log/journal)"
  : >"$CALLS"
  app_prepare
  [ -d "$(p /var/log/journal)" ]
  grep -qxF 'systemd-tmpfiles --create --prefix /var/log/journal' "$CALLS"
  grep -qxF 'journalctl --flush' "$CALLS"
}

# --- the polkit rule ----------------------------------------------------------------------------

@test "the polkit rule is written 0644 to /etc/polkit-1/rules.d, as shipped" {
  installed
  cmp "$RULE" "$APP_DIR/50-vps-apps-python.rules"
  [ "$(stat -c %a "$RULE")" = 644 ]
}

@test "the polkit rule, word for word: python may start, stop, restart, reload and try-restart app.service, nothing else" {
  # polkitd runs rules in its ES5 engine (Duktape): no let, const, arrow functions or template strings.
  local r="$APP_DIR/50-vps-apps-python.rules"
  [ "$(grep -v '^//' "$r")" = "$(cat <<'JS'
polkit.addRule(function (action, subject) {
  var verbs = ["start", "stop", "restart", "reload", "try-restart"];
  if (action.id === "org.freedesktop.systemd1.manage-units" && subject.user === "python" &&
      action.lookup("unit") === "app.service" && verbs.indexOf(action.lookup("verb")) >= 0) {
    return polkit.Result.YES;
  }
});
JS
)" ]
  grep -v '^//' "$r" | refute_grep -qE '\blet\b|\bconst\b|=>|`'
}

@test "the polkit rule, run in a JavaScript engine, says yes only to python's start, stop, restart, reload and try-restart of app.service" {
  local node
  node="$(real_tool node)" || skip "node is not installed"
  run "$node" - "$APP_DIR/50-vps-apps-python.rules" <<'JS'
const fs = require('fs');
const vm = require('vm');
const rules = [];
const polkit = { Result: { YES: 'yes', NO: 'no', AUTH_ADMIN: 'auth_admin' }, addRule: (f) => rules.push(f), log: () => {} };
vm.runInNewContext(fs.readFileSync(process.argv[2], 'utf8'), { polkit });
const decide = (id, user, unit, verb) => {
  const action = { id, lookup: (k) => ({ unit, verb })[k] };
  const subject = { user, isInGroup: () => false };
  for (const rule of rules) {
    const r = rule(action, subject);
    if (r !== undefined && r !== null) return r;
  }
  return 'default';
};
const M = 'org.freedesktop.systemd1.manage-units';
const out = [];
for (const verb of ['start', 'stop', 'restart', 'reload', 'try-restart']) out.push(['yes', M, 'python', 'app.service', verb]);
for (const verb of ['reload-or-restart', 'reload-or-try-restart', 'kill', 'reset-failed', 'set-property', 'ref', undefined]) out.push(['default', M, 'python', 'app.service', verb]);
for (const unit of ['cron.service', 'ssh.service', 'docker.service', 'app.socket', 'app.service.d', 'myapp.service', undefined]) out.push(['default', M, 'python', unit, 'restart']);
for (const user of ['root', 'ubuntu', 'node', 'pythonx', '']) out.push(['default', M, user, 'app.service', 'restart']);
for (const id of ['org.freedesktop.systemd1.manage-unit-files', 'org.freedesktop.systemd1.reload-daemon', 'org.freedesktop.systemd1.set-environment', 'org.freedesktop.login1.reboot']) out.push(['default', id, 'python', 'app.service', 'restart']);
let bad = 0;
for (const [want, id, user, unit, verb] of out) {
  const got = decide(id, user, unit, verb);
  if (got !== want) { bad++; console.log(`${id} ${user} ${unit} ${verb}: ${got}, not ${want}`); }
}
console.log(`${out.length} cases, ${bad} wrong`);
process.exit(bad ? 1 : 0);
JS
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *" 0 wrong"* ]]
}

# --- the guide ----------------------------------------------------------------------------------

# The deploy guide's commands, word for word in the page, the login message, the README and the
# smoke test (there with its own repository).
# cd first: rm -rf ~/app run from inside ~/app leaves the shell in a deleted directory, and the
# clone fails there.
DEPLOY='cd && rm -rf ~/app && git clone <your repository> ~/app && cd ~/app && uv sync --frozen'
# uv venv refuses an existing .venv without --allow-existing: the same command works every time.
REQS='uv venv --allow-existing && uv pip install -r requirements.txt'
RESTART='systemctl restart app'
UPDATE='cd ~/app && git pull && uv sync --frozen && systemctl restart app'
REQS_UPDATE='cd ~/app && git pull && uv pip install -r requirements.txt && systemctl restart app'
FORWARDED="Through the proxy, your app sees https and the visitor's IP address"
# A new Python patch release: the venv and rc status follow it once uv sync has run on it.
UPGRADE='uv python upgrade 3.15 && cd ~/app && uv sync --frozen && systemctl restart app'

# guide_has <file>: the short deploy guide, in the page, the login message and the README alike.
guide_has() {
  local s text
  text="$(sed 's/&lt;/</g; s/&gt;/>/g; s/&amp;/\&/g' "$1")"
  for s in "$DEPLOY" "$REQS" "$RESTART" "$UPDATE" "$REQS_UPDATE" "$FORWARDED" "$UPGRADE" '/home/python/app' '~/start.sh' 'su - python' \
    'listen on PORT (8000)' 'on all interfaces (0.0.0.0), not only on 127.0.0.1' 'gunicorn' \
    'ssh-keygen -t ed25519' '~/.ssh/id_ed25519.pub' 'read-only deploy key' 'rc domain add' \
    'journalctl -u app' 'rc logs' 'while it starts again'; do
    grep -qF -- "$s" <<<"$text" || { echo "missing in $1: $s"; return 1; }
  done
  for s in 'sudo systemctl' 'zero downtime' 'zero-downtime' 'pip install --user' 'EnvironmentFile' \
    'uv venv &&'; do
    refute_grep -qiF -- "$s" <<<"$text" || { echo "$1 says: $s"; return 1; }
  done
}

@test "the README's python section carries the same guide" {
  sed -n '/^### python$/,/^### /p' "$ROOT_DIR/README.md" >"$BATS_TEST_TMPDIR/readme"
  [ -s "$BATS_TEST_TMPDIR/readme" ]
  guide_has "$BATS_TEST_TMPDIR/readme"
}

@test "the starter page says the server is ready and shows the deploy guide, in the Docker page's style" {
  local page="$APP_DIR/starter/index.html"
  grep -qF '<title>Your Python server is ready</title>' "$page"
  grep -qF '<h1>Your Python server is ready</h1>' "$page"
  guide_has "$page"
  grep -qF 'ssh python@' "$page"
  diff <(sed -n '/<style>/,/<\/style>/p' "$page") <(sed -n '/<style>/,/<\/style>/p' "$ROOT_DIR/apps/docker/www/index.html")
  for c in $(grep -oE 'rc [a-z]+' "$page" | sort -u | cut -d' ' -f2); do
    [ -f "$ROOT_DIR/bin/rc.d/$c.sh" ]
  done
}

@test "the login message carries the same guide, so it stays once the starter is replaced" {
  mkdir -p "$ETC"
  printf 'APP=python\nMODE=\nVA_HOST=py.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  "$ROOT_DIR/base/files/99-vps-apps-motd" >"$BATS_TEST_TMPDIR/motd"
  guide_has "$BATS_TEST_TMPDIR/motd"
  refute_grep -q 'password you set' "$BATS_TEST_TMPDIR/motd"
}

@test "the smoke test runs the guide's own commands as python, with its own repository" {
  local smoke="$ROOT_DIR/tests/e2e/vps-smoke.sh"
  # shellcheck disable=SC2088 # the literal ~ of the command python runs
  local repo='~/e2e.git'
  local deploy="${DEPLOY//<your repository>/$repo}"
  grep -qF -- "$deploy && $RESTART" "$smoke"
  grep -qF -- "$UPDATE" "$smoke"
  # The requirements.txt path: its commands in place of uv sync --frozen, and its own update.
  grep -qF -- "${deploy//uv sync --frozen/"$REQS"} && $RESTART" "$smoke"
  grep -qF -- "$REQS_UPDATE" "$smoke"
}

# --- exposure -----------------------------------------------------------------------------------

@test "app_compose_files names no compose file: the app runs on the host" {
  run app_compose_files
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "app_create_admin does nothing: there is no account to make" {
  : >"$BATS_TEST_TMPDIR/password"
  app_create_admin "$BATS_TEST_TMPDIR/password"
  [ ! -s "$CALLS" ]
}

@test "app_expose opens 8000 to the web network only, puts the site in app mode, and proxies the name to the gateway" {
  installed
  app_expose
  [ -f "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = app ]
  grep -qxF 'PORT=8000' "$ETC/host-app"
  grep -qxF '    iifname "br-0123456789ab" ip saddr 172.18.0.0/16 tcp dport 8000 accept' "$ETC/vps-apps.nft"
  [ "$(grep -c 8000 "$ETC/vps-apps.nft")" = 1 ]
  refute_grep -q 8000 "$ETC/open-ports"
  grep -qxF 'py.example.com {' "$ETC/caddy/Caddyfile"
  grep -qxF $'\treverse_proxy 172.18.0.1:8000' "$ETC/caddy/Caddyfile"
}

@test "app_expose refuses while the starter does not answer on loopback, and changes nothing" {
  installed
  : >"$STUB_TMP/curl_fail"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$ETC/host-app" ] && [ ! -e "$DATA/exposed" ]
}

@test "app_expose refuses when the user python has gained a password" {
  installed
  printf 'python:$6$salt$hash:20000::::::\n' >"$STUB_TMP/shadow_python"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$ETC/host-app" ]
}

@test "a failed firewall apply in app_expose takes the rule out, drops the marker and shows the failed page" {
  installed
  : >"$STUB_TMP/fail_nft_load"
  run app_expose
  [ "$status" -ne 0 ]
  [ ! -e "$ETC/host-app" ] && [ ! -e "$DATA/exposed" ]
  [ "$(cat "$(p /var/lib/vps-apps/site-mode)")" = failed ]
  refute_grep -q reverse_proxy "$ETC/caddy/Caddyfile"
}

@test "app_domain_added serves the app on every recorded domain too" {
  installed
  app_expose
  printf 'shop.example.org\n' >"$ETC/domains"
  app_domain_added shop.example.org
  grep -qxF 'py.example.com, shop.example.org {' "$ETC/caddy/Caddyfile"
  grep -qxF $'\treverse_proxy 172.18.0.1:8000' "$ETC/caddy/Caddyfile"
}

# loaded_rules: what nft list chain answers for the input chain once the app is exposed.
loaded_rules() {
  nft() {
    if [ "$*" = "list chain inet vps_apps input" ]; then
      printf '%s\n' 'table inet vps_apps {' '	chain input {' \
        '		type filter hook input priority filter; policy drop;' \
        '		tcp dport { 22, 80, 443 } accept' \
        '		iifname "br-0123456789ab" ip saddr 172.18.0.0/16 tcp dport 8000 accept' \
        "$(cat "$STUB_TMP/extra_rule" 2>/dev/null)" '	}' '}'
    else
      command nft "$@"
    fi
  }
}

@test "app_ready_check needs the starter page over HTTPS on the server's name, and 8000 closed from outside" {
  installed
  app_expose
  loaded_rules
  app_ready_check
  grep -qF -- '--resolve py.example.com:443:127.0.0.1 https://py.example.com/' "$STUB_TMP/curl.log"
  printf 'something else' >"$STUB_TMP/page"
  run app_ready_check
  [ "$status" -ne 0 ]
  rm "$STUB_TMP/page"
  printf '		tcp dport 8000 accept\n' >"$STUB_TMP/extra_rule"
  run app_ready_check
  [ "$status" -ne 0 ]
}

@test "app_restart_check takes any answer of the customer's own app, and no answer or a 5xx is a failure" {
  curl() { printf '%s\n' "$*" >>"$STUB_TMP/curl.log"; cat "$STUB_TMP/code"; }
  printf 404 >"$STUB_TMP/code"
  app_restart_check
  printf 502 >"$STUB_TMP/code"
  run app_restart_check
  [ "$status" -ne 0 ]
  curl() { printf 000; return 7; }
  run app_restart_check
  [ "$status" -ne 0 ]
}

# --- rc -----------------------------------------------------------------------------------------

@test "app_restart restarts app.service, and says where to look when it does not start" {
  installed
  : >"$CALLS"
  app_restart
  grep -qxF 'systemctl restart app.service' "$CALLS"
  systemctl() { printf 'systemctl %s\n' "$*" >>"$CALLS"; return 1; }
  run app_restart
  [ "$status" -ne 0 ]
  [[ "$output" == *"journalctl -u app"* ]]
}

@test "app_logs follows app.service's journal, the last 200 lines first, and takes no name" {
  installed
  : >"$CALLS"
  app_logs
  grep -qxF 'journalctl -u app.service -n 200 -f' "$CALLS"
  run app_logs other
  [ "$status" -ne 0 ]
  [[ "$output" == *"takes no name"* ]]
}

@test "app_status prints the venv's Python from its pyvenv.cfg, read as python, runs nothing of python's, and shows uv and app.service" {
  installed
  : >"$CALLS"
  rm -f "$STUB_TMP/venv_python_ran"
  run app_status
  [ "$status" -eq 0 ]
  [[ "$output" == *"Python 3.15 (/home/python/app/.venv), uv $VA_PYTHON_UV_VERSION"* ]]
  # The file is read by python, and no program from python's home runs, as root or as python.
  grep -qE '^runuser -u python -- env -i .*pyvenv\.cfg' "$CALLS"
  refute_grep -q '\.venv/bin/' "$CALLS"
  [ ! -e "$STUB_TMP/venv_python_ran" ]
  grep -qxF 'systemctl --no-pager --lines=0 status app.service' "$CALLS"
  # A venv made by Python's own venv module has version, not version_info.
  printf 'home = /usr/bin\nversion = 3.12.3\n' >"$HOME_DIR/app/.venv/pyvenv.cfg"
  run app_status
  [[ "$output" == *"Python 3.12.3 (/home/python/app/.venv)"* ]]
  rm -rf "$HOME_DIR/app/.venv"
  run app_status
  [ "$status" -eq 0 ]
  [[ "$output" == *"No virtual environment in /home/python/app/.venv yet (uv sync makes it), uv $VA_PYTHON_UV_VERSION"* ]]
}

@test "app_status prints only a version made of digits and dots from pyvenv.cfg, never what else python wrote there" {
  installed
  local bad
  for bad in $'version_info = 3.15\e]0;owned\a' $'version_info = 3.15\nversion_info = $(id)' 'version_info = 3.15 && rm' \
    $'version_info = \e[2J3.15' 'version_info = ../../etc' 'version_info ='; do
    printf '%s\n' "$bad" >"$HOME_DIR/app/.venv/pyvenv.cfg"
    run app_status
    [ "$status" -eq 0 ]
    [[ "$output" != *$'\e'* ]] && [[ "$output" != *'$(id)'* ]] && [[ "$output" != *'rm'* ]] && [[ "$output" != *'../'* ]] ||
      { echo "printed: $output"; return 1; }
    [[ "$output" == *"No virtual environment in /home/python/app/.venv yet"* ]] || [[ "$output" == *"Python 3.15 ("* ]] ||
      { echo "unexpected: $output"; return 1; }
  done
  # A pre-release or local build stays readable.
  printf 'version_info = 3.16.0a2\n' >"$HOME_DIR/app/.venv/pyvenv.cfg"
  run app_status
  [[ "$output" == *"Python 3.16.0a2 ("* ]]
}

@test "every command python runs for root is in a session of its own (setsid -w), away from root's terminal" {
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  installed
  app_status >/dev/null
  local runs sessions
  runs="$(grep -c '^runuser ' "$CALLS")"
  sessions="$(grep -c '^setsid -w runuser -u python ' "$CALLS")"
  [ "$runs" -ge 5 ]
  [ "$runs" = "$sessions" ] || { echo "runuser $runs, under setsid $sessions"; return 1; }
  # And in the code: no runuser without setsid -w right before it.
  local f
  for f in "$ROOT_DIR/lib/host-user.sh" "$APP_DIR/app.sh"; do
    grep -v '^[[:space:]]*#' "$f" | grep -E '(^|[^-])runuser ' | refute_grep -vE 'setsid -w runuser ' ||
      { echo "a runuser without setsid in $f"; return 1; }
  done
}

@test "app_self_update moves uv to the pinned version and leaves /home/python, the app and its venv, alone" {
  installed
  app_expose
  printf 'print("my app")\n' >"$HOME_DIR/app/main.py"
  tree_sum "$HOME_DIR" >"$BATS_TEST_TMPDIR/home.before"
  # An older uv on the server.
  printf '#!/bin/sh\necho "uv 0.13.1 (x86_64-unknown-linux-gnu)"\n' >"$(p /usr/local/bin/uv)"
  : >"$CALLS"
  : >"$STUB_TMP/curl.log"
  run app_self_update
  [ "$status" -eq 0 ]
  [[ "$output" == *"uv 0.13.1 -> $VA_PYTHON_UV_VERSION"* ]]
  [ "$(python_uv_version)" = "$VA_PYTHON_UV_VERSION" ]
  tree_sum "$HOME_DIR" | diff - "$BATS_TEST_TMPDIR/home.before"
  [ -z "$(uv_lines)" ]
  refute_grep -qE '^systemctl (restart|stop|start) app' "$CALLS"
  refute_grep -q 'git ' "$CALLS"
}

@test "app_self_update with uv current changes nothing and says so" {
  installed
  : >"$STUB_TMP/curl.log"
  run app_self_update
  [ "$status" -eq 0 ]
  [[ "$output" == *"uv $VA_PYTHON_UV_VERSION is up to date"* ]]
  refute_grep -qF "$VA_PYTHON_UV_URL" "$STUB_TMP/curl.log"
}

@test "app_self_update keeps the old uv when the new download does not match its checksum" {
  installed
  printf '#!/bin/sh\necho "uv 0.13.1 (x86_64-unknown-linux-gnu)"\n' >"$(p /usr/local/bin/uv)"
  VA_PYTHON_UV_SHA256_AMD64="$PINNED_AMD64"
  run app_self_update
  [ "$status" -ne 0 ]
  [ "$(python_uv_version)" = 0.13.1 ]
}

@test "app_update_host writes app.service, the polkit rule and the host app's units again, and syncs the host app" {
  installed
  app_expose
  tree_sum "$HOME_DIR" >"$BATS_TEST_TMPDIR/home.before"
  rm "$RULE" "$(p /etc/systemd/system/vps-apps-host-app.timer)"
  : >"$CALLS"
  app_update_host
  cmp "$RULE" "$APP_DIR/50-vps-apps-python.rules"
  [ -f "$(p /etc/systemd/system/vps-apps-host-app.timer)" ]
  grep -q 'network inspect web' "$STUB_TMP/docker.log"
  # The same unit as before: app.service keeps running as it is.
  refute_grep -qE '^systemctl (try-restart|restart) app' "$CALLS"
  tree_sum "$HOME_DIR" | diff - "$BATS_TEST_TMPDIR/home.before"
  [ -z "${FW_LOCKED:-}" ]
  [ ! -e "/proc/$BASHPID/fd/9" ]
}

@test "app_update_host restarts a running app.service when its unit changed, so the new settings apply" {
  installed
  app_expose
  sed -i '/^LockPersonality=yes$/d' "$UNIT"
  : >"$CALLS"
  run app_update_host
  [ "$status" -eq 0 ]
  grep -qxF 'LockPersonality=yes' "$UNIT"
  grep -qxF 'systemctl daemon-reload' "$CALLS"
  grep -qxF 'systemctl try-restart app.service' "$CALLS"
  [ "$(grep -n 'daemon-reload' "$CALLS" | head -n1 | cut -d: -f1)" -lt "$(grep -n 'try-restart app.service' "$CALLS" | cut -d: -f1)" ]
}

# --- the whole install, twice -------------------------------------------------------------------

@test "a second run of every hook changes no file, makes no second user and downloads nothing" {
  root_keys 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample customer@laptop'
  installed
  app_expose
  (cd "$VPS_APPS_ROOT" && tree_sum . | grep -v '/var/log/') >"$BATS_TEST_TMPDIR/first"
  : >"$CALLS"
  : >"$STUB_TMP/curl.log"
  installed
  app_expose
  (cd "$VPS_APPS_ROOT" && tree_sum . | grep -v '/var/log/') | diff - "$BATS_TEST_TMPDIR/first"
  refute_grep -q '^useradd' "$CALLS"
  refute_grep -qF "$VA_PYTHON_UV_URL" "$STUB_TMP/curl.log"
}
