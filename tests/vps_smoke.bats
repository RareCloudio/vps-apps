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

@test "vps-smoke takes check numbers up to 23 and refuses 24" {
  run_smoke --app postgresql --checks 23
  [ "$status" -eq 2 ]
  [[ "$output" == *"codeload answers"* ]]
  run_smoke --app postgresql --checks 24
  [ "$status" -eq 2 ]
  [[ "$output" == *"--checks takes numbers from 1 to 23"* ]]
}

@test "vps-smoke names postgresql in its usage and its --app error" {
  run_smoke --app nosuchapp
  [ "$status" -eq 2 ]
  [[ "$output" == *"openwebui, qdrant, postgresql, ghrunner or glrunner"* ]]
  [[ "$output" == *"|qdrant|postgresql|ghrunner|glrunner>"* ]]
  [[ "$output" == *"23 postgresql"* ]]
}
