load test_helper

# tests/e2e/vps-smoke.sh talks to a real server; these tests cover only what it decides before it
# reaches the network: the apps and checks it takes. The curl stub fails the codeload probe (exit
# 22), so a run with valid arguments stops there with exit 2 and the codeload message.

SMOKE="$BATS_TEST_DIRNAME/e2e/vps-smoke.sh"

smoke_args() {
  : >"$BATS_TEST_TMPDIR/key"
  printf '%s' 'install-password' >"$BATS_TEST_TMPDIR/pw"
  printf '%s\n' --ssh-key "$BATS_TEST_TMPDIR/key" --ip 203.0.113.10 \
    --version 0123456789abcdef0123456789abcdef01234567 --password-file "$BATS_TEST_TMPDIR/pw"
}

run_smoke() {
  local -a base
  mapfile -t base < <(smoke_args)
  echo 22 >"$STUB_TMP/curl_rc"
  E2E_SSH=/bin/false run bash "$SMOKE" "${base[@]}" "$@"
}

@test "vps-smoke takes --app postgresql and runs its own check 23 by default" {
  run_smoke --app postgresql
  [ "$status" -eq 2 ]
  [[ "$output" == *"checks: 1,2,3,23,7,8,9,10,11,12,13"* ]]
  [[ "$output" == *"codeload answers"* ]]
}

@test "vps-smoke takes --app mariadb and runs its own check 25 by default" {
  run_smoke --app mariadb
  [ "$status" -eq 2 ]
  [[ "$output" == *"checks: 1,2,3,25,7,8,9,10,11,12,13"* ]]
  [[ "$output" == *"codeload answers"* ]]
}

@test "vps-smoke takes --app valkey and runs its own check 26 by default" {
  run_smoke --app valkey
  [ "$status" -eq 2 ]
  [[ "$output" == *"checks: 1,2,3,26,7,8,9,10,11,12,13"* ]]
  [[ "$output" == *"codeload answers"* ]]
}

@test "vps-smoke takes --app nodejs and runs its own check 27 by default" {
  run_smoke --app nodejs
  [ "$status" -eq 2 ]
  [[ "$output" == *"checks: 1,2,3,27,7,8,9,10,11,12,13"* ]]
  [[ "$output" == *"codeload answers"* ]]
}

@test "vps-smoke takes --app python and runs its own check 28 by default" {
  run_smoke --app python
  [ "$status" -eq 2 ]
  [[ "$output" == *"checks: 1,2,3,28,7,8,9,10,11,12,13"* ]]
  [[ "$output" == *"codeload answers"* ]]
}

@test "vps-smoke takes --app coolify and runs its own check 24 by default" {
  run_smoke --app coolify
  [ "$status" -eq 2 ]
  [[ "$output" == *"checks: 1,2,3,24,7,8,9,10,11,12,13"* ]]
  [[ "$output" == *"codeload answers"* ]]
}

@test "vps-smoke takes check numbers up to 29 and refuses 30" {
  run_smoke --app laravel --checks 29
  [ "$status" -eq 2 ]
  [[ "$output" == *"codeload answers"* ]]
  run_smoke --app laravel --checks 30
  [ "$status" -eq 2 ]
  [[ "$output" == *"--checks takes numbers from 1 to 29"* ]]
}

@test "vps-smoke takes --app laravel and runs its own check 29 by default" {
  run_smoke --app laravel
  [ "$status" -eq 2 ]
  [[ "$output" == *"checks: 1,2,3,29,7,8,9,10,11,12,13"* ]]
  [[ "$output" == *"codeload answers"* ]]
}

@test "vps-smoke names postgresql, mariadb, valkey, nodejs and coolify in its usage and its --app error" {
  run_smoke --app nosuchapp
  [ "$status" -eq 2 ]
  [[ "$output" == *"openwebui, qdrant, postgresql, mariadb, valkey, nodejs, python, laravel, ghrunner, glrunner or coolify"* ]]
  [[ "$output" == *"|qdrant|postgresql|mariadb|valkey|nodejs|python|laravel|ghrunner|glrunner|coolify>"* ]]
  [[ "$output" == *"23 postgresql"* ]]
  [[ "$output" == *"24 coolify"* ]]
  [[ "$output" == *"25 mariadb"* ]]
  [[ "$output" == *"26 valkey"* ]]
  [[ "$output" == *"27 nodejs"* ]]
  [[ "$output" == *"28 python"* ]]
  [[ "$output" == *"29 laravel"* ]]
}

@test "check 27 runs in the order after the other apps' checks, under its name and function" {
  grep -qE '^ORDER=\(1 6 2 3 4 5 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 7 ' "$SMOKE"
  grep -qE '27\) echo nodejs ;;' "$SMOKE"
  grep -qE '27\) echo check_27_nodejs ;;' "$SMOKE"
  grep -qE '^check_27_nodejs\(\) \{' "$SMOKE"
}

@test "check 27 proves 3000 closed from outside, on IPv4 and IPv6, after every step, and runs the deploy flow as node" {
  local body served
  body="$(sed -n '/^check_27_nodejs() {/,/^}/p' "$SMOKE")"
  served="$(sed -n '/^nj_served() {/,/^}/p' "$SMOKE")"
  [ -n "$body" ] && [ -n "$served" ]
  # The targets are the server's IPv4 address and, when it can be reached, its IPv6 address.
  grep -qF 'detect_targets' <<<"$body"
  grep -qxF '  unreachable 3000' <<<"$served"
  # The page and the closed port, at the start, after the deploy, the reload, rc restart, rc update,
  # a Docker restart and a reboot.
  [ "$(grep -c 'nj_served ' <<<"$body")" -ge 7 ]
  # Docker's default network is refused, the web network is let in.
  grep -qF -- '--network bridge' <<<"$body"
  grep -qF -- '--network web' <<<"$body"
  # The customer's flow, as node over SSH with root's key, in a login shell.
  grep -qF '"node@$IP" "bash -l -s' "$SMOKE"
  grep -qF 'git clone ~/e2e.git ~/app' <<<"$body"
  grep -qF 'pm2 startOrReload ~/ecosystem.config.cjs --update-env' <<<"$body"
  grep -qF 'pm2 reload ~/ecosystem.config.cjs --update-env' <<<"$body"
  refute_grep -qE 'pm2 (delete|kill)' <<<"$(grep -v '^#' <<<"$body" | sed -n '/nscript <</,/^EOF/p')"
  grep -qF "'rc restart'" <<<"$body"
  grep -qF "'rc update'" <<<"$body"
  grep -qF 'reboot_vps' <<<"$body"
}

@test "check 27's deploy steps fail loudly: a repository whose HEAD is the pushed branch, each guide chain's status checked, and what it made" {
  local body scripts chain
  body="$(sed -n '/^check_27_nodejs() {/,/^}/p' "$SMOKE")"
  scripts="$(sed -n '/nscript <<.EOF/,/^EOF$/p' <<<"$body")"
  # Ubuntu's git names a new repository's branch master; the check pushes main.
  grep -qF 'git init -q --bare -b main ~/e2e.git' <<<"$scripts"
  refute_grep -qF 'git init -q --bare ~/e2e.git' <<<"$scripts"
  grep -qF 'git -C ~/e2e.git rev-parse -q --verify HEAD' <<<"$scripts"
  # set -e does not stop inside an && chain: every chain of the guide ends in its own check.
  [ "$(grep -c 'pm2 save' <<<"$scripts")" -eq 2 ]
  while IFS= read -r chain; do
    [[ "$chain" == *'pm2 save ||' ]] || { echo "unchecked: $chain"; return 1; }
  done < <(grep 'pm2 save' <<<"$scripts")
  # Then what the chain made: a checkout with a package.json, at the commit pushed.
  grep -qF '[ -f ~/app/package.json ] ||' <<<"$scripts"
  grep -qF 'grep -q e2e-deploy-1 ~/app/index.html ||' <<<"$scripts"
  grep -qF 'grep -q e2e-deploy-2 ~/app/index.html ||' <<<"$scripts"
}

@test "check 27 reads the host-app record as data, and checks node's sudo and groups as the app does" {
  local body
  body="$(sed -n '/^check_27_nodejs() {/,/^}/p' "$SMOKE")"
  refute_grep -qE '(^|[;&|] *)(\.|source) +/etc/vps-apps/host-app' <<<"$body"
  grep -qF "sed -n 's/^BRIDGE=//p' /etc/vps-apps/host-app" <<<"$body"
  grep -qF 'LC_ALL=C sudo -n -l -U node' <<<"$body"
  grep -qF 'shadow | disk | adm | kvm | libvirt' <<<"$body"
}

@test "check 27 proves files in node's home are node's, PM2's limits and log rotation, and a stray daemon left by rc status, moved into the unit by rc restart" {
  local body
  body="$(sed -n '/^check_27_nodejs() {/,/^}/p' "$SMOKE")"
  grep -qF '/home/node/ecosystem.config.cjs' <<<"$body"
  grep -qF 'find /home/node' <<<"$body"
  grep -qF '/etc/logrotate.d/vps-apps-pm2' <<<"$body"
  grep -qF 'LimitNOFILE' <<<"$body"
  # The daemon started over SSH as node, outside the unit: rc status only reports it, rc restart moves it.
  grep -qF 'systemctl stop pm2-node.service' <<<"$body"
  grep -qF 'pm2 resurrect' <<<"$body"
  grep -qF 'pm2-node.service' <<<"$body"
  grep -qF 'rc status stopped or started PM2' <<<"$body"
  grep -qF 'after rc restart the PM2 daemon is not the one in pm2-node.service' <<<"$body"
}

@test "the usage text describes check 27 as it runs: the guide's commands, rc status reporting, rc restart moving PM2" {
  local usage
  usage="$(sed -n '/^  27 nodejs /,/^Default checks:/p' "$SMOKE")"
  [ -n "$usage" ]
  grep -qF 'pm2 startOrReload' <<<"$usage"
  grep -qF 'pm2 reload ~/ecosystem.config.cjs' <<<"$usage"
  refute_grep -qE 'pm2 start,|pm2 reload ecosystem' <<<"$usage"
  grep -qF 'rc restart moving it into its unit' <<<"$usage"
}

@test "check 28 runs after check 27, under its name and function" {
  grep -qE '^ORDER=\(.* 27 28 29 7 ' "$SMOKE"
  grep -qE '28\) echo python ;;' "$SMOKE"
  grep -qE '28\) echo check_28_python ;;' "$SMOKE"
  grep -qE '^check_28_python\(\) \{' "$SMOKE"
}

@test "check 28 proves 8000 closed from outside after every step, and runs the deploy flow as python with a second app" {
  local body served
  body="$(sed -n '/^check_28_python() {/,/^}/p' "$SMOKE")"
  served="$(sed -n '/^py_served() {/,/^}/p' "$SMOKE")"
  [ -n "$body" ] && [ -n "$served" ]
  grep -qF 'detect_targets' <<<"$body"
  grep -qxF '  unreachable 8000' <<<"$served"
  # The page and the closed port at the start, after the deploy, the update, rc restart, rc update, a
  # Docker restart and a reboot.
  [ "$(grep -c 'py_served ' <<<"$body")" -ge 7 ]
  grep -qF -- '--network bridge' <<<"$body"
  grep -qF -- '--network web' <<<"$body"
  # The customer's flow, as python over SSH with root's key, in a login shell, with an app of its own.
  grep -qF '"python@$IP" "bash -l -s' "$SMOKE"
  grep -qF 'cat >main.py' <<<"$body"
  grep -qF 'git clone ~/e2e.git ~/app && cd ~/app && uv sync --frozen && systemctl restart app' <<<"$body"
  grep -qF 'cd ~/app && git pull && uv sync --frozen && systemctl restart app' <<<"$body"
  grep -qF "'rc restart'" <<<"$body"
  grep -qF "'rc update'" <<<"$body"
  grep -qF 'reboot_vps' <<<"$body"
}

@test "check 28 reads the host-app record as data, and checks python's user as the app does" {
  local body
  body="$(sed -n '/^check_28_python() {/,/^}/p' "$SMOKE")"
  refute_grep -qE '(^|[;&|] *)(\.|source) +/etc/vps-apps/host-app' <<<"$body"
  grep -qF "sed -n 's/^BRIDGE=//p' /etc/vps-apps/host-app" <<<"$body"
  grep -qF 'LC_ALL=C sudo -n -l -U python' <<<"$body"
  grep -qF 'shadow | disk | adm | kvm | libvirt | systemd-journal' <<<"$body"
  grep -qF 'find /home/python' <<<"$body"
}

@test "check 28 proves the review's fixes on the server: uv's own Pythons only, unbuffered output, the forwarded scheme and address, the requirements.txt path twice, rc status from pyvenv.cfg" {
  local body
  body="$(sed -n '/^check_28_python() {/,/^}/p' "$SMOKE")"
  grep -qF '/etc/uv/uv.toml' <<<"$body"
  grep -qF 'python-preference = "only-managed"' <<<"$body"
  grep -qF 'uv python find 3.12' <<<"$body"
  grep -qF 'PYTHONUNBUFFERED=1' <<<"$body"
  grep -qF 'lxd | incus-admin |' <<<"$body"
  # The home: python's own, written by no one else.
  grep -qF "stat -c '%u %a' /home/python" <<<"$body"
  # The deployed app answers with the scheme and the client address it sees through the proxy.
  grep -qF 'request.url.scheme' <<<"$body"
  grep -qF '"scheme":"https"' <<<"$body"
  grep -qF 'ipaddress.ip_network' <<<"$body"
  # The requirements.txt deploy, its commands run a second time, and its update.
  grep -qF 'rm -rf ~/app && git clone ~/e2e.git ~/app && cd ~/app && uv venv --allow-existing && uv pip install -r requirements.txt && systemctl restart app' <<<"$body"
  grep -qF 'cd ~/app && uv venv --allow-existing && uv pip install -r requirements.txt' <<<"$body"
  grep -qF 'cd ~/app && git pull && uv pip install -r requirements.txt && systemctl restart app' <<<"$body"
  grep -qF 'py_served e2e-deploy-4' <<<"$body"
  # rc status prints the line uv writes (3.15) or a full version (3.15.3).
  grep -qF '"^Python $line\(\.[0-9][^ ]*\)\? (/home/python/app/.venv), uv $uvv"' <<<"$body"
}

@test "check 28's deploy steps fail loudly: a repository whose HEAD is the pushed branch, each guide chain's status checked, and what it made" {
  local body scripts chain
  body="$(sed -n '/^check_28_python() {/,/^}/p' "$SMOKE")"
  scripts="$(sed -n '/pscript <<.EOF/,/^EOF$/p' <<<"$body")"
  # Ubuntu's git names a new repository's branch master; the check pushes main.
  grep -qF 'git init -q --bare -b main ~/e2e.git' <<<"$scripts"
  refute_grep -qF 'git init -q --bare ~/e2e.git' <<<"$scripts"
  grep -qF 'git -C ~/e2e.git rev-parse -q --verify HEAD' <<<"$scripts"
  # set -e does not stop inside an && chain: every chain of the guide ends in its own check.
  [ "$(grep -c '&& systemctl restart app' <<<"$scripts")" -eq 4 ]
  while IFS= read -r chain; do
    [[ "$chain" == *'&& systemctl restart app ||' ]] || { echo "unchecked: $chain"; return 1; }
  done < <(grep '&& systemctl restart app' <<<"$scripts")
  # The second run of the requirements.txt commands is checked too.
  grep -qF 'cd ~/app && uv venv --allow-existing && uv pip install -r requirements.txt ||' <<<"$scripts"
  # Then what each chain made: a checkout at the commit pushed.
  local n
  for n in 1 2 3 4; do
    grep -qF "grep -q e2e-deploy-$n ~/app/main.py ||" <<<"$scripts" || { echo "deploy $n unchecked"; return 1; }
  done
  grep -qF '[ -f ~/app/uv.lock ] ||' <<<"$scripts"
  grep -qF '[ -f ~/app/requirements.txt ] ||' <<<"$scripts"
}

@test "check 28 asks uv for Python 3.12 as python in its own login shell, not through root's runuser" {
  local body scripts
  body="$(sed -n '/^check_28_python() {/,/^}/p' "$SMOKE")"
  scripts="$(sed -n '/pscript <<.EOF/,/^EOF$/p' <<<"$body")"
  grep -qF 'uv python find 3.12' <<<"$scripts"
  refute_grep -qF 'runuser -u python -- env -i HOME=/home/python PATH=/usr/local/bin:/usr/bin:/bin uv python find' <<<"$body"
}

@test "check 28's row in the e2e README and its usage text name the review's additions" {
  local usage row s
  usage="$(sed -n '/^  28 python /,/^Default checks:/p' "$SMOKE" | tr -s ' \n' '  ')"
  row="$(grep '^| 28 | python |' "$BATS_TEST_DIRNAME/e2e/README.md")"
  [ -n "$usage" ] && [ -n "$row" ]
  for s in '/etc/uv/uv.toml' 'PYTHONUNBUFFERED=1' 'requirements.txt' 'X-Forwarded'; do
    grep -qF -- "$s" <<<"$usage" || { echo "usage lacks $s"; return 1; }
    grep -qF -- "$s" <<<"$row" || { echo "README row lacks $s"; return 1; }
  done
  grep -qF 'uv python find 3.12' <<<"$row"
  grep -qF 'incus-admin' <<<"$row"
  grep -qF 'cd && rm -rf ~/app' <<<"$row"
}

@test "check 28 proves app.service's hardening in force, the polkit rule's refusals and the app's logs read by python" {
  local body
  body="$(sed -n '/^check_28_python() {/,/^}/p' "$SMOKE")"
  grep -qF 'ProtectSystem=strict ProtectHome=tmpfs' <<<"$body"
  grep -qF 'nsenter -t "$pid" -m ls -A /root' <<<"$body"
  grep -qF 'nsenter -t "$pid" -m touch /etc/' <<<"$body"
  grep -qF 'systemctl restart cron.service' <<<"$body"
  grep -qF 'systemctl kill app.service' <<<"$body"
  grep -qF 'journalctl -u app --no-pager' <<<"$body"
  grep -qF 'user-$uid.journal' <<<"$body"
  # rc update leaves the app, its .venv and start.sh as they are.
  grep -qF 'py_app_sum' <<<"$body"
  grep -qF '/home/python/start.sh' <<<"$(sed -n '/^py_app_sum() {/,/^}/p' "$SMOKE")"
}

@test "the usage text describes check 28 as it runs" {
  local usage
  usage="$(sed -n '/^  28 python /,/^Default checks:/p' "$SMOKE")"
  [ -n "$usage" ]
  grep -qF 'uv sync --frozen' <<<"$usage"
  grep -qF 'systemctl restart app' <<<"$usage"
  grep -qF 'journalctl -u app as python' <<<"$usage"
  grep -qF 'a restart of another unit' <<<"$usage"
}

# The leak check's script for the server, run here: leak_scan_script, taken from the smoke script,
# with docker and journalctl stubs first on PATH. LEAK holds what the stubs print or how they fail:
# LEAK/journal (journalctl's output; LEAK/journal_rc its exit code), LEAK/ps_<service> (docker ps's
# container id for the service, none when the file is missing; LEAK/ps_rc docker ps's exit code),
# LEAK/logs (docker logs' output; LEAK/logs_rc its exit code).
leak_setup() {
  # Up to the next function: its here-documents hold lines that are a lone }.
  eval "$(sed -n '/^leak_scan_script() {$/,/^leak_scan() {$/p' "$SMOKE" | sed '$d')"
  declare -F leak_scan_script >/dev/null
  LEAK="$BATS_TEST_TMPDIR/leak"
  mkdir -p "$LEAK/bin"
  cat >"$LEAK/bin/journalctl" <<STUB
#!/bin/sh
cat "$LEAK/journal" 2>/dev/null
exit "\$(cat "$LEAK/journal_rc" 2>/dev/null || echo 0)"
STUB
  cat >"$LEAK/bin/docker" <<STUB
#!/bin/sh
case "\$1" in
  ps)
    rc="\$(cat "$LEAK/ps_rc" 2>/dev/null || echo 0)"
    [ "\$rc" -eq 0 ] || exit "\$rc"
    for a in "\$@"; do
      case "\$a" in label=com.docker.compose.service=*) s="\${a#label=com.docker.compose.service=}" ;; esac
    done
    cat "$LEAK/ps_\$s" 2>/dev/null || true
    ;;
  logs)
    cat "$LEAK/logs" 2>/dev/null
    exit "\$(cat "$LEAK/logs_rc" 2>/dev/null || echo 0)"
    ;;
esac
STUB
  chmod +x "$LEAK/bin/journalctl" "$LEAK/bin/docker"
  printf '%s\n' 'the-secret-one' 'the-secret-two' >"$LEAK/pat"
  echo 0123abcd >"$LEAK/ps_page"
  printf 'started\n' >"$LEAK/journal"
  printf 'listening\n' >"$LEAK/logs"
}

# leak_run <reads>: the script with those reads, run by sh with the patterns on stdin, as ssh runs it.
leak_run() {
  run env PATH="$LEAK/bin:$PATH" sh -c "$(leak_scan_script "$1")" <"$LEAK/pat"
}

PAGE_READS='journalctl -u vps-apps-auth --no-pager || unread journalctl
logs_of vps-apps-qdrant page'

@test "the leak check says clean only when every log was read and none holds a secret" {
  leak_setup
  leak_run "$PAGE_READS"
  [ "$status" -eq 0 ]
  [ "$output" = clean ]
  # The patterns reach the script on stdin only: the script itself holds none.
  [[ "$(leak_scan_script "$PAGE_READS")" != *the-secret* ]]
}

@test "the leak check says leak when a journal or a container's log holds a secret" {
  leak_setup
  printf 'x the-secret-two y\n' >>"$LEAK/journal"
  leak_run "$PAGE_READS"
  [ "$output" = leak ]
  printf 'started\n' >"$LEAK/journal"
  printf 'the-secret-one\n' >>"$LEAK/logs"
  leak_run "$PAGE_READS"
  [ "$output" = leak ]
  # A leak is a leak even when another log could not be read.
  echo 1 >"$LEAK/journal_rc"
  leak_run "$PAGE_READS"
  [ "$output" = leak ]
}

@test "the leak check fails closed: a log it cannot read, or a container it cannot find, is never clean" {
  leak_setup
  echo 1 >"$LEAK/journal_rc"
  leak_run "$PAGE_READS"
  [ "$output" = 'unreadable: journalctl; ' ]
  rm -f "$LEAK/journal_rc"
  echo 1 >"$LEAK/logs_rc"
  leak_run "$PAGE_READS"
  [ "$output" = 'unreadable: docker logs page; ' ]
  rm -f "$LEAK/logs_rc"
  # No page container where one is expected.
  rm -f "$LEAK/ps_page"
  leak_run "$PAGE_READS"
  [ "$output" = 'unreadable: no page container; ' ]
  echo 0123abcd >"$LEAK/ps_page"
  echo 1 >"$LEAK/ps_rc"
  leak_run "$PAGE_READS"
  [ "$output" = 'unreadable: docker ps for page; ' ]
  rm -f "$LEAK/ps_rc"
  # grep itself fails.
  printf '#!/bin/sh\nexit 2\n' >"$LEAK/bin/grep"
  chmod +x "$LEAK/bin/grep"
  leak_run "$PAGE_READS"
  [ "$output" = 'unreadable: grep exit 2' ]
}

@test "leak_scan refuses a pattern file that is empty or holds an empty line, before it reaches the server" {
  eval "$(sed -n '/^leak_scan() {$/,/^}$/p' "$SMOKE")"
  SSH_BIN="$BATS_TEST_TMPDIR/ssh"
  printf '#!/bin/sh\necho ran >>"%s/ssh.log"\necho clean\n' "$BATS_TEST_TMPDIR" >"$SSH_BIN"
  chmod +x "$SSH_BIN"
  SSH_OPTS=()
  IP=203.0.113.10
  leak_scan_script() { echo true; }
  : >"$BATS_TEST_TMPDIR/pat"
  [ "$(leak_scan "$BATS_TEST_TMPDIR/pat" true)" = 'unreadable: no secret to look for' ]
  printf 'one\n\ntwo\n' >"$BATS_TEST_TMPDIR/pat"
  [ "$(leak_scan "$BATS_TEST_TMPDIR/pat" true)" = 'unreadable: no secret to look for' ]
  [ ! -e "$BATS_TEST_TMPDIR/ssh.log" ]
  printf 'one\ntwo\n' >"$BATS_TEST_TMPDIR/pat"
  [ "$(leak_scan "$BATS_TEST_TMPDIR/pat" true)" = clean ]
  # No answer over ssh is not clean either.
  printf '#!/bin/sh\nexit 255\n' >"$SSH_BIN"
  [ "$(leak_scan "$BATS_TEST_TMPDIR/pat" true)" = 'unreadable: no answer over ssh' ]
}

@test "the smoke script's six leak checks (Coolify's, MariaDB's and Valkey's among them) go through leak_scan, and none pipes into grep on its own" {
  [ "$(grep -c 'leak_scan "' "$SMOKE")" -eq 6 ]
  refute_grep -qE 'grep -qF -f /dev/fd/3 && echo leak' "$SMOKE"
}

@test "check 26 counts a connection without TLS as closed on a reset, a close or an I/O error, never on refused or a timeout, and sends it no real password" {
  eval "$(sed -n '/^vk_plain_closed() {/,/^}/p' "$SMOKE")"
  fail() { printf 'FAIL %s\n' "$*"; }
  pg_reason() { printf '%s' "$1"; }
  vk_cli() { printf '%s\n' "$*" >>"$BATS_TEST_TMPDIR/calls"; printf '%s\n' "$VK_OUT"; return "$VK_RC"; }
  VK_RC=1
  for VK_OUT in 'Error: Connection reset by peer' 'Error: Server closed the connection' 'Error: I/O error'; do
    run vk_plain_closed - - "a connection without TLS"
    [ "$status" -eq 0 ]
  done
  for VK_OUT in 'Could not connect to Valkey at h:6379: Connection refused' \
    'Could not connect to Valkey at h:6379: Connection timed out' '(error) NOAUTH Authentication required.'; do
    run vk_plain_closed - - "a connection without TLS"
    [ "$status" -ne 0 ]
  done
  VK_OUT=PONG VK_RC=0
  run vk_plain_closed - - "a connection without TLS"
  [ "$status" -ne 0 ]
  # Each probe is a plain valkey-cli PING.
  grep -qx 'plain - - PING' "$BATS_TEST_TMPDIR/calls"
  body="$(sed -n '/^check_26_valkey() {/,/^}/p' "$SMOKE")"
  # The plain probes carry no password, or a throwaway wrong one, never the page's.
  grep -qF 'vk_plain_closed - - ' <<<"$body"
  grep -qF 'vk_plain_closed app "$badf" ' <<<"$body"
  refute_grep -qE 'plain [a-z-]+ "\$(pwf|oldf)"' <<<"$body"
  refute_grep -qF 'Connection reset by peer' <<<"$body"
}

@test "check 26 logs in to the server page again after rc restart, before Make a new password" {
  body="$(sed -n '/^check_26_valkey() {/,/^}/p' "$SMOKE")"
  restart="$(grep -n "vcmd_t 900 'rc restart'" <<<"$body" | cut -d: -f1)"
  login="$(grep -n 'retry [0-9]* [0-9]* page_logged_in ||' <<<"$body" | cut -d: -f1)"
  newpw="$(grep -n 'page_post /_server/new-password "' <<<"$body" | head -n 1 | cut -d: -f1)"
  [ -n "$restart" ] && [ -n "$login" ] && [ -n "$newpw" ]
  [ "$restart" -lt "$login" ]
  [ "$login" -lt "$newpw" ]
}

@test "check 24 runs rc restart and rc update, then checks the proxies and the HTTPS login again, and the IPv6 drop rule" {
  body="$(sed -n '/^check_24_coolify() {/,/^}/p' "$SMOKE")"
  grep -qF "vcmd_t 600 'rc restart'" <<<"$body"
  grep -qF "vcmd_t 1800 'rc update'" <<<"$body"
  [ "$(grep -c 'cl_proxies_ok ||' <<<"$body")" -eq 3 ]
  [ "$(grep -c 'retry [0-9]* 5 cl_login_works' <<<"$body")" -eq 2 ]
  grep -qF 'ip6tables -w -S DOCKER-USER' <<<"$body"
  grep -qF '[ -e /etc/vps-apps/docker-user.v6 ]' <<<"$body"
}

@test "check 24 counts Coolify's dashboard as open on 200, and on the onboarding page Coolify shows after the first login" {
  eval "$(sed -n '/^cl_dashboard_opens() {/,/^}/p' "$SMOKE")"
  declare -F cl_dashboard_opens
  HOST=h.example
  cl_req() {
    case "$2" in
      /) printf '%s' "$ROOT_ANSWER" ;;
      /onboarding) printf '%s' "$ONBOARDING_ANSWER" ;;
      *) printf 000 ;;
    esac
  }
  ROOT_ANSWER='200 '
  cl_dashboard_opens
  ROOT_ANSWER='302 https://h.example/onboarding'
  ONBOARDING_ANSWER='200 '
  cl_dashboard_opens
  # The onboarding page itself sends the visitor back to the login page: not logged in.
  ONBOARDING_ANSWER='302 https://h.example/login'
  run cl_dashboard_opens
  [ "$status" -ne 0 ]
  ONBOARDING_ANSWER='200 '
  for ROOT_ANSWER in '302 https://h.example/login' '302 https://other.example/onboarding' '500 ' '000'; do
    run cl_dashboard_opens
    [ "$status" -ne 0 ]
  done
  # Both places that open the dashboard after a login use it.
  grep -qF 'cl_dashboard_opens ||' <<<"$(sed -n '/^check_24_coolify() {/,/^}/p' "$SMOKE")"
  grep -qF 'cl_dashboard_opens ||' <<<"$(sed -n '/^cl_login_works() {/,/^}/p' "$SMOKE")"
}

@test "check 29 runs after check 28, under its name and function" {
  grep -qE '^ORDER=\(.* 27 28 29 7 ' "$SMOKE"
  grep -qE '29\) echo laravel ;;' "$SMOKE"
  grep -qE '29\) echo check_29_laravel ;;' "$SMOKE"
  grep -qE '^check_29_laravel\(\) \{' "$SMOKE"
}

@test "check 29 proves 8000 closed after every step, nginx kept out of laravel's files, and runs the deploy flow as laravel" {
  local body served scripts
  # The check carries PHP with a line starting '});', so the function ends at a line that is only '}'.
  body="$(sed -n '/^check_29_laravel() {/,/^}$/p' "$SMOKE")"
  served="$(sed -n '/^lv_served() {/,/^}/p' "$SMOKE")"
  scripts="$(sed -n '/lscript <<.EOF/,/^EOF$/p' <<<"$body")"
  [ -n "$body" ] && [ -n "$served" ] && [ -n "$scripts" ]
  grep -qF 'detect_targets' <<<"$body"
  grep -qxF '  unreachable 8000' <<<"$served"
  # The page and the closed port at the start, after the deploy, the update, rc restart, rc update, a
  # Docker restart and a reboot.
  [ "$(grep -c 'lv_served ' <<<"$body")" -ge 8 ]
  grep -qF -- '--network bridge' <<<"$body"
  grep -qF -- '--network web' <<<"$body"
  grep -qF '"laravel@$IP" "bash -l -s' "$SMOKE"
  # What www-data may read, and may not.
  grep -qF 'runuser -u www-data -- test -r /home/laravel/app/public/index.php' <<<"$body"
  grep -qF '/home/laravel/app/.env /home/laravel/app/database/database.sqlite' <<<"$body"
  # The guide, word for word, its chains checked.
  grep -qF 'git init -q --bare -b main ~/e2e.git' <<<"$scripts"
  [ "$(grep -c '&& php artisan queue:restart ||' <<<"$scripts")" -eq 2 ]
  grep -qF 'rsync -a --delete --exclude /.env --exclude /database/database.sqlite ~/new/ ~/app/' <<<"$scripts"
  # The proxy trusted, the worker and the scheduler running, nginx serving public after the deploy.
  grep -qF '"scheme":"https"' <<<"$body"
  grep -qF 'e2e-queue-ran' <<<"$body"
  grep -qF 'e2e-schedule-ran' <<<"$body"
  grep -qF '/build/manifest.json' <<<"$body"
  grep -qF 'systemctl restart laravel-queue' <<<"$scripts"
  grep -qF 'systemctl restart cron.service' <<<"$scripts"
  grep -qF "'rc update'" <<<"$body"
  grep -qF 'lv_app_sum' <<<"$body"
  grep -qF 'reboot_vps' <<<"$body"
  refute_grep -qE '(^|[;&|] *)(\.|source) +/etc/vps-apps/host-app' <<<"$body"
  # The scheduler service, PHP-FPM's drop-in, sury in the automatic updates, the helper run by laravel.
  grep -qF 'laravel-schedule.service' <<<"$body"
  refute_grep -qF 'laravel-schedule.timer' <<<"$body"
  grep -qF 'PrivateTmp=no' <<<"$body"
  grep -qF 'systemctl show -p "${p%%=*}" --value "php$php-fpm.service"' <<<"$body"
  grep -qF 'apt-config dump' <<<"$body"
  grep -qxF 'laravel-nginx-access || { echo "laravel-nginx-access failed as laravel"; exit 1; }' <<<"$scripts"
  # The proxy trusted as any peer, and what a visitor sends in X-Forwarded-* taken for nothing.
  grep -qF "trustProxies(at: '*')" <<<"$body"
  refute_grep -qF "trustProxies(at: ['" <<<"$body"
  grep -qF "X-Forwarded-Port: 8443" <<<"$body"
  grep -qF "X-Forwarded-Prefix: /e2e-prefix" <<<"$body"
  grep -qF '"https://$HOST/x"' <<<"$body"
  # Ctrl-C on rc logs leaves no tail of laravel's.
  grep -qF 'timeout -s INT 5 rc logs' <<<"$body"
  grep -qF 'pgrep -u laravel -x tail' <<<"$body"
  # /tmp and /var/tmp writable for the worker and the scheduler, in their own view and for a job.
  grep -qF 'nsenter -t "$upid" -m touch "$t/vps-smoke-probe-$u"' <<<"$body"
  grep -qF "foreach ([sys_get_temp_dir(), '/var/tmp'] as \$dir) {" <<<"$scripts"
  # PHP-FPM's drop-in in force, its sessions kept.
  grep -qF 'NoNewPrivileges=yes ProtectSystem=full ProtectHome=tmpfs' <<<"$body"
  grep -qF 'nsenter -t "$fpid" -m ls -A /home' <<<"$body"
  grep -qF '/e2e-session' <<<"$body"
  grep -qF 'php-session-ok' <<<"$body"
  # The customer's own upload limit passes nginx -t; a broken setting makes rc restart refuse.
  grep -qF 'client_max_body_size 512m;' <<<"$body"
  grep -qF 'nothing was restarted' <<<"$body"
}

@test "checks 27 and 29 wait for the server's automatic upgrade run before rc update, so they test the update and not the race" {
  local helper f body wait upd
  helper="$(sed -n '/^apt_idle_once() {/,/^}$/p; /^wait_apt_idle() {/,/^}$/p' "$SMOKE")"
  [ -n "$helper" ]
  grep -qF 'fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock /var/cache/apt/archives/lock' <<<"$helper"
  grep -qF 'systemctl is-active --quiet apt-daily-upgrade.service' <<<"$helper"
  grep -qF 'systemctl is-active --quiet apt-daily.service' <<<"$helper"
  grep -qE 'retry 900 15 apt_idle_once' <<<"$helper"
  grep -qF 'first automatic upgrade' <<<"$helper"
  # After 15 minutes the check stops the run and waits for apt's locks once more; the PASS line says so.
  # systemctl stop alone leaves unattended-upgrade running (KillMode=process); its shutdown helper is spared.
  grep -qF 'pkill -TERM -f "^/usr/bin/python3 /usr/bin/unattended-upgrade( |' <<<"$helper"
  ! grep -qE 'pkill[^|]*-x unattended-upgr' <<<"$helper"
  grep -qE 'retry 600 15 apt_idle_once \|\| return 1' <<<"$helper"
  grep -qF 'APT_WAIT_NOTE="the automatic upgrade run was stopped' <<<"$helper"
  for f in check_27_nodejs check_29_laravel; do
    body="$(sed -n "/^$f() {/,/^}\$/p" "$SMOKE")"
    wait="$(grep -n 'wait_apt_idle ' <<<"$body" | cut -d: -f1)"
    upd="$(grep -n "vcmd_t 1800 'rc update'" <<<"$body" | cut -d: -f1)"
    [ -n "$wait" ] && [ -n "$upd" ] && [ "$wait" -lt "$upd" ] || { echo "$f: wait at '$wait', rc update at '$upd'"; return 1; }
    # Nothing else in between that could start apt.
    [ "$((upd - wait))" -le 4 ] || { echo "$f: the wait is $((upd - wait)) lines before rc update"; return 1; }
    grep -qF '${APT_WAIT_NOTE:+; $APT_WAIT_NOTE}' <<<"$body" || { echo "$f: its PASS line does not say when the run was stopped"; return 1; }
  done
}

@test "check 29's row in the e2e README and its usage text describe it" {
  local usage row s
  usage="$(sed -n '/^  29 laravel /,/^Default checks:/p' "$SMOKE" | tr -s ' \n' '  ')"
  row="$(grep '^| 29 | laravel |' "$BATS_TEST_DIRNAME/e2e/README.md")"
  [ -n "$usage" ] && [ -n "$row" ]
  for s in 'packages.sury.org' 'www-data' 'queue:restart' 'rsync' 'laravel-queue' 'laravel-schedule' 'laravel-nginx-access'; do
    grep -qF -- "$s" <<<"$usage" || { echo "usage lacks $s"; return 1; }
    grep -qF -- "$s" <<<"$row" || { echo "README row lacks $s"; return 1; }
  done
}
