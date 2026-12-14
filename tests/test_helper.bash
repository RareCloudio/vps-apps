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

# race_bin <dir> <tool>: a <tool> first on PATH that, given the status file's old name, renames it
# over the current one just before it reads (status_migrate landing between a reader's look and its
# read), then runs the real <tool>. The real tools are the ones on PATH when it is called, so call it
# before putting <dir> first on PATH.
race_bin() {
  local tool mv
  tool="$(command -v "$2")"
  mv="$(command -v mv)"
  mkdir -p "$1"
  cat >"$1/$2" <<SH
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in */rarecloud-app-status) [ ! -e "\$a" ] || "$mv" -f "\$a" "\${a%/*}/app-status" ;; esac
done
exec "$tool" "\$@"
SH
  chmod 0755 "$1/$2"
}
