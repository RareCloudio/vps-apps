# Shared setup for every bats file: an isolated root and stub commands first on PATH.
VPS_APPS_ROOT="$BATS_TEST_TMPDIR/root"
export VPS_APPS_ROOT
mkdir -p "$VPS_APPS_ROOT"
PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/stubs:$PATH"
export PATH
export STUB_TMP="$BATS_TEST_TMPDIR"

# refute_grep <grep args>: fails the test when grep finds a match (a bare ! mid-test asserts nothing).
refute_grep() {
  if grep "$@"; then return 1; fi
}

# real_docker: the path of the real docker, when the machine has one (the stub is first on PATH).
real_docker() {
  local d
  while IFS= read -r d; do
    [ "$d" = "$BATS_TEST_DIRNAME/stubs" ] && continue
    [ -x "$d/docker" ] && { echo "$d/docker"; return 0; }
  done < <(tr ':' '\n' <<<"$PATH")
  return 1
}

# need_real_docker: skips the test unless the machine has a real docker (CI has one). Call it in
# the test itself, before "run" or "$(...)": a skip inside those ends only their subshell, and the
# test goes on.
need_real_docker() {
  real_docker >/dev/null || skip "no real docker on this machine"
}
