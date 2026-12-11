#!/usr/bin/env bats
load test_helper

# rc vectordb on an Open WebUI server: the real app code is installed (a link to apps/openwebui), with
# stand-ins first on PATH for curl (the Qdrant probe and Open WebUI's HTTPS health) and docker.

KEY='k3y.Abc_9-0~+/='
URL_OK='https://qdrant.example.net'

setup() {
  # shellcheck source=../lib/common.sh
  . "$BATS_TEST_DIRNAME/../lib/common.sh"
  RC="$BATS_TEST_DIRNAME/../bin/rc"
  ETC="$(p /etc/vps-apps)"
  STATE="$(p /var/lib/vps-apps)"
  APPS="$(p /opt/vps-apps/current/apps)"
  DATA="$(p /opt/vps-apps-data/openwebui)"
  ENV_FILE="$DATA/.env"
  mkdir -p "$ETC" "$STATE/public/.well-known" "$APPS" "$DATA" "$BATS_TEST_TMPDIR/bin"
  ln -sfn "$BATS_TEST_DIRNAME/../apps/openwebui" "$APPS/openwebui"
  printf 'APP=openwebui\nMODE=\nVA_HOST=w.example.com\nVA_IP=203.0.113.7\nADMIN_EMAIL=owner@example.org\n' >"$ETC/app.env"
  printf '%s' ready >"$STATE/public/.well-known/rarecloud-app-status"
  printf '%s' app >"$STATE/site-mode"
  : >"$DATA/exposed"
  printf '%s\n' 'OPENWEBUI_IMAGE=ghcr.io/open-webui/open-webui@sha256:0000' \
    'OPENWEBUI_IMAGE_REF=ghcr.io/open-webui/open-webui:0.13' \
    'OPENWEBUI_SECRET_KEY=s3cr3t' \
    'OPENWEBUI_CORS_ORIGINS="https://w.example.com"' \
    'VA_SITE_ADDRS="w.example.com"' >"$ENV_FILE"
  chmod 600 "$ENV_FILE"
  cp "$ENV_FILE" "$BATS_TEST_TMPDIR/env.before"
  printf '%s\n' "$KEY" >"$BATS_TEST_TMPDIR/key"
  export RC_VECTORDB_WAIT=2 RC_VECTORDB_INTERVAL=0

  # curl: every argument on a line of its own in curl.args. Open WebUI's health over HTTPS answers
  # {"status":true}, or fails with STUB_TMP/not_ready, or until the "up" numbered in
  # STUB_TMP/ready_from_up has run; with STUB_TMP/signal_on_wait, the first health check sends rc
  # the signal it names and fails. Any other address is the Qdrant probe (which sends rc the signal
  # in STUB_TMP/signal_on_probe first, when there is one): the
  # header file named by -H @<file> is copied to STUB_TMP/probe_header (its mode and its directory's
  # in STUB_TMP/probe_modes), and the answer is the HTTP
  # code in STUB_TMP/qdrant_code (200) with the body in STUB_TMP/qdrant_body (a collection list), or
  # a connection error with STUB_TMP/qdrant_down.
  cat >"$BATS_TEST_TMPDIR/signal_rc.bash" <<'STUB'
# signal_rc <signal>: send it to rc vectordb itself, the outermost process above this one whose
# arguments are .../bin/rc vectordb after the interpreter (its subshells have the same ones; a shell
# that only names rc further on, as bash -c does, is not it).
signal_rc() {
  local pid=$PPID target="" argv
  while [ "$pid" -gt 1 ]; do
    mapfile -d '' -t argv <"/proc/$pid/cmdline"
    if [[ "${argv[1]:-}" == */bin/rc && "${argv[2]:-}" == vectordb ]]; then target="$pid"; fi
    pid="$(awk '/^PPid:/ {print $2}' "/proc/$pid/status")"
  done
  kill -s "$1" "$target"
}
STUB
  cat >"$BATS_TEST_TMPDIR/bin/curl" <<'STUB'
#!/usr/bin/env bash
{ printf '%s\n' "$@"; echo ---; } >>"$STUB_TMP/curl.args"
. "$STUB_TMP/signal_rc.bash"
out="" url="" prev=""
for a in "$@"; do
  case "$prev" in
    -o) out="$a" ;;
    -H)
      if [[ "$a" == @* ]]; then
        cat "${a#@}" >>"$STUB_TMP/probe_header"
        printf '%s %s' "$(stat -c %a "${a#@}")" "$(stat -c %a "$(dirname "${a#@}")")" >>"$STUB_TMP/probe_modes"
      fi
      ;;
  esac
  case "$a" in https://*) url="$a" ;; esac
  prev="$a"
done
if [ "$url" = https://w.example.com/health ]; then
  if [ -f "$STUB_TMP/signal_on_wait" ] && [ ! -e "$STUB_TMP/signalled" ]; then
    : >"$STUB_TMP/signalled"
    signal_rc "$(cat "$STUB_TMP/signal_on_wait")"
    exit 22
  fi
  [ ! -e "$STUB_TMP/not_ready" ] || exit 22
  if [ -f "$STUB_TMP/ready_from_up" ]; then
    [ "$(ls "$STUB_TMP"/env.at-up.* 2>/dev/null | wc -l)" -ge "$(cat "$STUB_TMP/ready_from_up")" ] || exit 22
  fi
  printf '{"status":true}'
  exit 0
fi
[ ! -f "$STUB_TMP/signal_on_probe" ] || signal_rc "$(cat "$STUB_TMP/signal_on_probe")"
if [ -e "$STUB_TMP/qdrant_down" ]; then
  echo "curl: (7) Failed to connect to qdrant.example.net port 443 after 3 ms: Could not connect to server" >&2
  printf 000
  exit 7
fi
body='{"result":{"collections":[]},"status":"ok","time":0.000004}'
[ ! -f "$STUB_TMP/qdrant_body" ] || body="$(cat "$STUB_TMP/qdrant_body")"
if [ -n "$out" ]; then printf '%s' "$body" >"$out"; else printf '%s' "$body"; fi
printf '%s' "$(cat "$STUB_TMP/qdrant_code" 2>/dev/null || echo 200)"
STUB
  # docker: every argument on a line of its own in docker.args, each call in docker.log, and the
  # .env as it was at each "up" in env.at-up.<n>, and any probe header file still beside the .env in
  # header.at-up. "up" fails while STUB_TMP/up_fail holds a number above 0 (one less per call). With
  # STUB_TMP/break_restore, the first "up" puts a directory where rc vectordb writes the next .env
  # (env.new in its work directory), so the previous one cannot be written back.
  cat >"$BATS_TEST_TMPDIR/bin/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_TMP/docker.log"
{ printf '%s\n' "$@"; echo ---; } >>"$STUB_TMP/docker.args"
if [[ " $* " == *" up -d "* ]]; then
  n=$(($(ls "$STUB_TMP"/env.at-up.* 2>/dev/null | wc -l) + 1))
  env_file=""
  prev=""
  for a in "$@"; do
    [ "$prev" != --env-file ] || env_file="$a"
    prev="$a"
  done
  cp "$env_file" "$STUB_TMP/env.at-up.$n"
  find "$(dirname "$env_file")" -name header >>"$STUB_TMP/header.at-up"
  if [ -e "$STUB_TMP/break_restore" ]; then
    for d in "$(dirname "$env_file")"/.vectordb.*; do mkdir -p "$d/env.new"; done
  fi
  f="$STUB_TMP/up_fail"
  if [ -f "$f" ] && [ "$(cat "$f")" -gt 0 ]; then
    echo $(($(cat "$f") - 1)) >"$f"
    exit 1
  fi
fi
exit 0
STUB
  # mv: the real one, except that with STUB_TMP/signal_on_mv the first move onto the .env is cut short
  # as an interrupt cuts it: the shell running it is killed, and rc gets the signal named.
  cat >"$BATS_TEST_TMPDIR/bin/mv" <<'STUB'
#!/usr/bin/env bash
if [ -f "$STUB_TMP/signal_on_mv" ] && [[ "${*: -1}" == */openwebui/.env ]] && [ ! -e "$STUB_TMP/mv_signalled" ]; then
  : >"$STUB_TMP/mv_signalled"
  . "$STUB_TMP/signal_rc.bash"
  signal_rc "$(cat "$STUB_TMP/signal_on_mv")"
  kill -KILL "$PPID"
  exit 1
fi
exec /usr/bin/mv "$@"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/curl" "$BATS_TEST_TMPDIR/bin/docker" "$BATS_TEST_TMPDIR/bin/mv"
  PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

# others_kept: every line of the .env but the three vector database lines is the one it was, in the
# same order, byte for byte.
others_kept() {
  diff <(grep -vE '^OPENWEBUI_(VECTOR_DB|QDRANT_URI|QDRANT_API_KEY)=' "$BATS_TEST_TMPDIR/env.before") \
    <(grep -vE '^OPENWEBUI_(VECTOR_DB|QDRANT_URI|QDRANT_API_KEY)=' "$ENV_FILE")
}

# nothing_changed: the .env is the one from before, still 0600, and Open WebUI was not touched.
nothing_changed() {
  cmp "$ENV_FILE" "$BATS_TEST_TMPDIR/env.before"
  [ "$(stat -c %a "$ENV_FILE")" = 600 ]
  [ ! -e "$STUB_TMP/docker.log" ]
}

UP_LINE_RE='^compose -f .*/openwebui/compose\.yml -f .*/openwebui/compose\.expose\.yml --env-file .*/opt/vps-apps-data/openwebui/\.env up -d openwebui$'

@test "rc vectordb qdrant proves the key on the Qdrant first, then stores the three settings and recreates Open WebUI" {
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 0 ]
  # The probe: the collection list over HTTPS only, with the key in a header file, never on the line.
  grep -qxF 'https://qdrant.example.net:443/collections' "$STUB_TMP/curl.args"
  grep -qxF -- '--proto' "$STUB_TMP/curl.args"
  grep -qxF '=https' "$STUB_TMP/curl.args"
  [ "$(cat "$STUB_TMP/probe_header")" = "api-key: $KEY" ]
  # Only root reads the header file and its work directory.
  [ "$(cat "$STUB_TMP/probe_modes")" = "600 700" ]
  # The .env: the three lines, every other line byte for byte, still 0600.
  grep -qxF 'OPENWEBUI_VECTOR_DB=qdrant' "$ENV_FILE"
  grep -qxF 'OPENWEBUI_QDRANT_URI=https://qdrant.example.net:443' "$ENV_FILE"
  grep -qxF "OPENWEBUI_QDRANT_API_KEY=$KEY" "$ENV_FILE"
  others_kept
  [ "$(stat -c %a "$ENV_FILE")" = 600 ]
  # Only Open WebUI is recreated, with the compose files in use and the new .env, then waited for.
  [ "$(wc -l <"$STUB_TMP/docker.log")" -eq 1 ]
  grep -qE "$UP_LINE_RE" "$STUB_TMP/docker.log"
  grep -qxF "OPENWEBUI_VECTOR_DB=qdrant" "$STUB_TMP/env.at-up.1"
  # The header file with the key is gone before Open WebUI is recreated.
  [ -f "$STUB_TMP/header.at-up" ] && [ ! -s "$STUB_TMP/header.at-up" ]
  grep -qxF 'https://w.example.com/health' "$STUB_TMP/curl.args"
  [[ "$output" == *"Qdrant at https://qdrant.example.net:443"* ]]
  [[ "$output" == *"Admin Panel > Settings > Documents"* ]]
  [[ "$output" == *"Reindex"* ]]
  [[ "$output" == *"upload them again"* ]]
  # The work files are gone.
  [ -z "$(find "$DATA" -name '.vectordb.*')" ]
}

@test "rc vectordb qdrant stores the port with the address: 443 unless given, a given one kept" {
  run "$RC" vectordb qdrant 'HTTPS://Qdrant.Example.NET/' <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 0 ]
  grep -qxF 'OPENWEBUI_QDRANT_URI=https://qdrant.example.net:443' "$ENV_FILE"
  run "$RC" vectordb qdrant 'https://vectors.example.net:8443' <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 0 ]
  grep -qxF 'https://vectors.example.net:8443/collections' "$STUB_TMP/curl.args"
  grep -qxF 'OPENWEBUI_QDRANT_URI=https://vectors.example.net:8443' "$ENV_FILE"
  # A second switch replaces the lines, it adds none.
  [ "$(grep -c '^OPENWEBUI_QDRANT_URI=' "$ENV_FILE")" -eq 1 ]
  [ "$(grep -c '^OPENWEBUI_VECTOR_DB=' "$ENV_FILE")" -eq 1 ]
  [ "$(grep -c '^OPENWEBUI_QDRANT_API_KEY=' "$ENV_FILE")" -eq 1 ]
  others_kept
}

@test "the API key is in no argument of curl or docker, in no output and in no log line" {
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 0 ]
  refute_grep -qF "$KEY" "$STUB_TMP/curl.args"
  refute_grep -qF "$KEY" "$STUB_TMP/docker.args"
  [[ "$output" != *"$KEY"* ]]
  # The log directory exists, so the search below can find something.
  mkdir -p "$(p /var/log)"
  [ -d "$(p /var/log)" ]
  refute_grep -rqF "$KEY" "$(p /var/log)"
  # Also when the key is refused.
  printf 401 >"$STUB_TMP/qdrant_code"
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 1 ]
  [[ "$output" != *"$KEY"* ]]
  refute_grep -qF "$KEY" "$STUB_TMP/curl.args"
}

@test "rc vectordb qdrant refuses an address that is not https:// and a host name with an optional port" {
  for bad in 'http://qdrant.example.net' 'qdrant.example.net' 'https://qdrant.example.net/collections' \
    'https://qdrant.example.net?x=1' 'https://qdrant.example.net#x' 'https://user:pw@qdrant.example.net' \
    'https://qdrant.example.net:0' 'https://qdrant.example.net:65536' 'https://qdrant.example.net:44a' \
    'https://nodots' 'https://-bad.example.net' 'https://a..b.net' 'https://qdrant.example.net:' \
    'https://qdrant example.net' 'grpc://qdrant.example.net:6334' ''; do
    run "$RC" vectordb qdrant "$bad" <"$BATS_TEST_TMPDIR/key"
    [ "$status" -eq 2 ]
    [[ "$output" == *"https://"* ]]
    # The address given is not printed back: it could hold a secret, as user:pw does.
    [[ "$output" != *"user:pw"* ]]
  done
  [ ! -e "$STUB_TMP/curl.args" ]
  nothing_changed
}

@test "rc vectordb qdrant refuses an empty key and a key it cannot store as it is" {
  run "$RC" vectordb qdrant "$URL_OK" </dev/null
  [ "$status" -eq 2 ]
  [[ "$output" == *"no API key"* ]]
  for bad in 'has space' 'dollar$x' 'hash#x' 'quote"x' "quote'x" 'back\slash'; do
    printf '%s\n' "$bad" >"$BATS_TEST_TMPDIR/bad"
    run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/bad"
    [ "$status" -eq 2 ]
    [[ "$output" != *"$bad"* ]]
  done
  [ ! -e "$STUB_TMP/curl.args" ]
  nothing_changed
}

# b64url <text>: the text in base64url without padding, as a JWT carries each part.
b64url() {
  printf '%s' "$1" | base64 -w0 | tr '+/' '-_' | tr -d '='
}

# jwt <payload>: an access token shaped as Qdrant makes them, with that payload (the signature is
# not checked here; the Qdrant probe is the stub).
jwt() {
  printf '%s.%s.%s' "$(b64url '{"alg":"HS256","typ":"JWT"}')" "$(b64url "$1")" 'c2lnbmF0dXJlX2J5dGVz'
}

@test "an access token with manage access is taken, and one without an access claim, which Qdrant reads as manage" {
  for payload in '{"access":"m"}' '{"exp":4102444800}' '{"access":"m","exp":4102444800}'; do
    token="$(jwt "$payload")"
    printf '%s\n' "$token" >"$BATS_TEST_TMPDIR/token"
    run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/token"
    [ "$status" -eq 0 ]
    grep -qxF "OPENWEBUI_QDRANT_API_KEY=$token" "$ENV_FILE"
  done
}

@test "a read-only or collection-limited access token is refused before any call, and changes nothing" {
  for payload in '{"access":"r"}' '{"access":[{"collection":"open-webui_files","access":"rw"}]}' \
    '{"access":[]}' '{"access":"rw"}' '{"access":null}' '["m"]'; do
    token="$(jwt "$payload")"
    printf '%s\n' "$token" >"$BATS_TEST_TMPDIR/token"
    run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/token"
    [ "$status" -eq 2 ]
    [[ "$output" == *"manage access"* ]]
    [[ "$output" == *"creates its own collections"* ]]
    [[ "$output" == *"nothing changed"* ]]
    [[ "$output" != *"$token"* ]]
  done
  [ ! -e "$STUB_TMP/curl.args" ]
  nothing_changed
}

@test "a key shaped as an access token whose payload cannot be read is refused, and changes nothing" {
  for token in "$(b64url '{"alg":"HS256"}').$(b64url 'not json').c2ln" "$(b64url '{"alg":"HS256"}').x.c2ln" \
    "$(b64url '{"alg":"HS256"}')..c2ln"; do
    printf '%s\n' "$token" >"$BATS_TEST_TMPDIR/token"
    run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/token"
    [ "$status" -eq 2 ]
    [[ "$output" == *"manage access"* ]]
    [[ "$output" == *"nothing changed"* ]]
  done
  [ ! -e "$STUB_TMP/curl.args" ]
  nothing_changed
}

@test "a plain key in three dotted parts is not taken for a token unless its first part is a JWT header" {
  for plain in 'abc.def.ghi' "$(b64url '{"typ":"JWT"}').$(b64url '{"access":"r"}').c2ln" \
    "$(b64url 'not json').$(b64url '{"access":"r"}').c2ln" "$(b64url '["alg"]').$(b64url '{"access":"r"}').c2ln"; do
    rm -f "$STUB_TMP/curl.args"
    printf '%s\n' "$plain" >"$BATS_TEST_TMPDIR/plain"
    run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/plain"
    [ "$status" -eq 0 ]
    grep -qxF 'https://qdrant.example.net:443/collections' "$STUB_TMP/curl.args"
    grep -qxF "OPENWEBUI_QDRANT_API_KEY=$plain" "$ENV_FILE"
  done
}

@test "a plain API key, as the qdrant app makes them, is taken as before" {
  hex="$(printf 'a1%.0s' {1..32})"
  printf '%s\n' "$hex" >"$BATS_TEST_TMPDIR/hex"
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/hex"
  [ "$status" -eq 0 ]
  grep -qxF "OPENWEBUI_QDRANT_API_KEY=$hex" "$ENV_FILE"
}

@test "a key of 4096 characters is taken, and one longer is refused before any call" {
  printf '%s\n' "$(printf 'a%.0s' {1..4097})" >"$BATS_TEST_TMPDIR/long"
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/long"
  [ "$status" -eq 2 ]
  [[ "$output" == *"up to 4096 characters"* ]]
  [ ! -e "$STUB_TMP/curl.args" ]
  nothing_changed
  printf '%s\n' "$(printf 'a%.0s' {1..4096})" >"$BATS_TEST_TMPDIR/long"
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/long"
  [ "$status" -eq 0 ]
  [ "$(sed -n 's/^OPENWEBUI_QDRANT_API_KEY=//p' "$ENV_FILE" | tr -d '\n' | wc -c)" -eq 4096 ]
}

@test "a key piped without a trailing newline is read whole" {
  printf '%s' "$KEY" >"$BATS_TEST_TMPDIR/nonl"
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/nonl"
  [ "$status" -eq 0 ]
  grep -qxF "OPENWEBUI_QDRANT_API_KEY=$KEY" "$ENV_FILE"
}

@test "a key piped from a file with a Windows line ending is read without the carriage return" {
  printf '%s\r\n' "$KEY" >"$BATS_TEST_TMPDIR/crlf"
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/crlf"
  [ "$status" -eq 0 ]
  grep -qxF "OPENWEBUI_QDRANT_API_KEY=$KEY" "$ENV_FILE"
}

@test "a Qdrant that cannot be reached changes nothing, and says it cannot connect" {
  : >"$STUB_TMP/qdrant_down"
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot connect to https://qdrant.example.net:443"* ]]
  [[ "$output" == *"Failed to connect"* ]]
  [[ "$output" == *"nothing changed"* ]]
  nothing_changed
  [ -z "$(find "$DATA" -name '.vectordb.*')" ]
}

@test "a key the Qdrant refuses changes nothing, and says the key was refused" {
  for code in 401 403; do
    printf '%s' "$code" >"$STUB_TMP/qdrant_code"
    run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
    [ "$status" -eq 1 ]
    [[ "$output" == *"refused the API key (HTTP $code)"* ]]
    [[ "$output" == *"nothing changed"* ]]
  done
  nothing_changed
}

@test "an address that does not answer as Qdrant does changes nothing, and says so" {
  printf '%s' '<html>hello</html>' >"$STUB_TMP/qdrant_body"
  for code in 200 404 500 302; do
    printf '%s' "$code" >"$STUB_TMP/qdrant_code"
    run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
    [ "$status" -eq 1 ]
    [[ "$output" == *"does not answer as Qdrant does (HTTP $code from /collections)"* ]]
    [[ "$output" == *"nothing changed"* ]]
  done
  nothing_changed
}

@test "a 200 answer in JSON that is not Qdrant's collection list changes nothing" {
  for body in '{"status":"ok"}' '{"status":"ok","result":{}}' '{"status":"ok","result":{"collections":{}}}'     '{"status":"error","result":{"collections":[]}}' '[]'; do
    printf '%s' "$body" >"$STUB_TMP/qdrant_body"
    run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
    [ "$status" -eq 1 ]
    [[ "$output" == *"does not answer as Qdrant does (HTTP 200 from /collections)"* ]]
  done
  nothing_changed
}

@test "rc vectordb refuses when the .env of Open WebUI is missing, and makes none" {
  rm -f "$ENV_FILE"
  for args in "" "chroma" "qdrant $URL_OK"; do
    # shellcheck disable=SC2086 # the words are the arguments
    run "$RC" vectordb $args <"$BATS_TEST_TMPDIR/key"
    [ "$status" -eq 1 ]
    [[ "$output" == *"$ENV_FILE is missing"* ]]
  done
  [ ! -e "$ENV_FILE" ]
  [ ! -e "$STUB_TMP/curl.args" ]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "a recreate that fails puts the previous .env back, brings Open WebUI up with it and fails" {
  echo 1 >"$STUB_TMP/up_fail"
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 1 ]
  cmp "$ENV_FILE" "$BATS_TEST_TMPDIR/env.before"
  [ "$(stat -c %a "$ENV_FILE")" = 600 ]
  # Two ups: the new settings, then the previous ones.
  [ "$(grep -cE "$UP_LINE_RE" "$STUB_TMP/docker.log")" -eq 2 ]
  grep -qxF 'OPENWEBUI_VECTOR_DB=qdrant' "$STUB_TMP/env.at-up.1"
  cmp "$STUB_TMP/env.at-up.2" "$BATS_TEST_TMPDIR/env.before"
  [[ "$output" == *"runs again with the previous setting"* ]]
  # The recreate removed the failed container and its log, so rc logs is not offered.
  [[ "$output" != *"rc logs"* ]]
  [[ "$output" != *"$KEY"* ]]
  [ -z "$(find "$DATA" -name '.vectordb.*')" ]
}

@test "an Open WebUI that does not answer in time with the new settings, and does with the previous ones, runs again with them" {
  echo 2 >"$STUB_TMP/ready_from_up"
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 1 ]
  cmp "$ENV_FILE" "$BATS_TEST_TMPDIR/env.before"
  [ "$(grep -cE "$UP_LINE_RE" "$STUB_TMP/docker.log")" -eq 2 ]
  [[ "$output" == *"does not answer with the new setting"* ]]
  [[ "$output" == *"runs again with the previous setting"* ]]
  [[ "$output" != *"either"* ]]
}

@test "an Open WebUI that answers with neither setting gets the previous .env back and points at rc logs" {
  : >"$STUB_TMP/not_ready"
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 1 ]
  cmp "$ENV_FILE" "$BATS_TEST_TMPDIR/env.before"
  [ "$(grep -cE "$UP_LINE_RE" "$STUB_TMP/docker.log")" -eq 2 ]
  [[ "$output" == *"does not answer with the previous setting either"* ]]
  [[ "$output" == *"rc logs shows why"* ]]
  [[ "$output" != *"runs again"* ]]
}

@test "two recreates that both fail leave the previous .env in place and say Open WebUI does not answer with it either" {
  echo 2 >"$STUB_TMP/up_fail"
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 1 ]
  cmp "$ENV_FILE" "$BATS_TEST_TMPDIR/env.before"
  [ "$(stat -c %a "$ENV_FILE")" = 600 ]
  [ "$(grep -cE "$UP_LINE_RE" "$STUB_TMP/docker.log")" -eq 2 ]
  [[ "$output" == *"does not answer with the previous setting either"* ]]
  [[ "$output" == *"rc logs shows why"* ]]
  [ -z "$(find "$DATA" -name '.vectordb.*')" ]
}

@test "a previous .env that cannot be written back is kept, 0600, beside the .env, and the message names it" {
  echo 1 >"$STUB_TMP/up_fail"
  : >"$STUB_TMP/break_restore"
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not be put back"* ]]
  [[ "$output" == *"$DATA/.env.vectordb-before"* ]]
  [[ "$output" != *"$KEY"* ]]
  cmp "$DATA/.env.vectordb-before" "$BATS_TEST_TMPDIR/env.before"
  [ "$(stat -c %a "$DATA/.env.vectordb-before")" = 600 ]
  # No second recreate: the .env still names the setting that did not start.
  [ "$(grep -cE "$UP_LINE_RE" "$STUB_TMP/docker.log")" -eq 1 ]
}

@test "a second rc vectordb while one runs is refused, and touches nothing, not even a leftover work directory" {
  mkdir -p "$DATA/.vectordb.Left01"
  exec {lockfd}>"$DATA/.vectordb-lock"
  flock -n "$lockfd"
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 1 ]
  [[ "$output" == *"another rc vectordb is running"* ]]
  run "$RC" vectordb chroma
  [ "$status" -eq 1 ]
  [[ "$output" == *"another rc vectordb is running"* ]]
  # Saying which database is in use changes nothing, so it needs no lock.
  run "$RC" vectordb
  [ "$status" -eq 0 ]
  exec {lockfd}>&-
  [ -d "$DATA/.vectordb.Left01" ]
  [ ! -e "$STUB_TMP/curl.args" ]
  nothing_changed
}

@test "the lock file is 0600 and stays; a work directory a killed run left is removed" {
  mkdir -p "$DATA/.vectordb.Left01"
  : >"$DATA/.vectordb.Left01/header"
  run "$RC" vectordb chroma
  [ "$status" -eq 0 ]
  [ ! -e "$DATA/.vectordb.Left01" ]
  [ "$(stat -c %a "$DATA/.vectordb-lock")" = 600 ]
  [ -z "$(find "$DATA" -name '.vectordb.*')" ]
}

@test "an interrupt while Open WebUI starts with the new setting puts the previous .env back and starts it with that" {
  for sig in INT:130 TERM:143 HUP:129; do
    cp "$BATS_TEST_TMPDIR/env.before" "$ENV_FILE"
    rm -f "$STUB_TMP/docker.log" "$STUB_TMP"/env.at-up.* "$STUB_TMP/signalled" "$STUB_TMP/curl.args"
    printf '%s' "${sig%%:*}" >"$STUB_TMP/signal_on_wait"
    run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
    [ "$status" -eq "${sig#*:}" ]
    [[ "$output" == *"interrupted"* ]]
    [[ "$output" == *"previous setting"* ]]
    cmp "$ENV_FILE" "$BATS_TEST_TMPDIR/env.before"
    [ "$(stat -c %a "$ENV_FILE")" = 600 ]
    # Two ups: the new setting, then the previous one, which is not waited for.
    [ "$(grep -cE "$UP_LINE_RE" "$STUB_TMP/docker.log")" -eq 2 ]
    grep -qxF 'OPENWEBUI_VECTOR_DB=qdrant' "$STUB_TMP/env.at-up.1"
    cmp "$STUB_TMP/env.at-up.2" "$BATS_TEST_TMPDIR/env.before"
    [ "$(grep -cxF 'https://w.example.com/health' "$STUB_TMP/curl.args")" -eq 1 ]
    [ -z "$(find "$DATA" -name '.vectordb.*')" ]
  done
}

# rc_stderr_full <rc args...>: rc with stdin from the key file and stderr on /dev/full, where every
# write fails as it does on the terminal of an SSH session that has dropped; stdout is captured.
rc_stderr_full() {
  bash -c '"$@" <"$KEY_FILE" 2>/dev/full' _ "$RC" "$@"
}

@test "an interrupt rolls back even when stderr is gone, as after a dropped SSH session" {
  printf '%s' HUP >"$STUB_TMP/signal_on_wait"
  KEY_FILE="$BATS_TEST_TMPDIR/key" run rc_stderr_full vectordb qdrant "$URL_OK"
  [ "$status" -eq 129 ]
  cmp "$ENV_FILE" "$BATS_TEST_TMPDIR/env.before"
  [ "$(grep -cE "$UP_LINE_RE" "$STUB_TMP/docker.log")" -eq 2 ]
  cmp "$STUB_TMP/env.at-up.2" "$BATS_TEST_TMPDIR/env.before"
  [ -z "$(find "$DATA" -name '.vectordb.*')" ]
}

@test "a failed recreate rolls back even when stderr is gone" {
  echo 1 >"$STUB_TMP/up_fail"
  KEY_FILE="$BATS_TEST_TMPDIR/key" run rc_stderr_full vectordb qdrant "$URL_OK"
  [ "$status" -eq 1 ]
  cmp "$ENV_FILE" "$BATS_TEST_TMPDIR/env.before"
  [ "$(grep -cE "$UP_LINE_RE" "$STUB_TMP/docker.log")" -eq 2 ]
  cmp "$STUB_TMP/env.at-up.2" "$BATS_TEST_TMPDIR/env.before"
}

@test "an interrupt while the new .env is written leaves no copy of it, with the key, beside the .env" {
  printf '%s' TERM >"$STUB_TMP/signal_on_mv"
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  [ "$status" -ne 0 ]
  [ -e "$STUB_TMP/mv_signalled" ]
  cmp "$ENV_FILE" "$BATS_TEST_TMPDIR/env.before"
  [ -z "$(find "$DATA" -mindepth 1 -maxdepth 1 ! -name .env ! -name .vectordb-lock ! -name exposed)" ]
  refute_grep -rqF "$KEY" "$DATA"
}

@test "an interrupt before the .env is written only cleans up" {
  printf '%s' TERM >"$STUB_TMP/signal_on_probe"
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 143 ]
  nothing_changed
  [ -z "$(find "$DATA" -name '.vectordb.*')" ]
}

@test "rc vectordb chroma goes back to the built-in database: the Qdrant lines go, Open WebUI is recreated" {
  "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  rm -f "$STUB_TMP/curl.args" "$STUB_TMP/docker.log" "$STUB_TMP"/env.at-up.*
  run "$RC" vectordb chroma
  [ "$status" -eq 0 ]
  grep -qxF 'OPENWEBUI_VECTOR_DB=chroma' "$ENV_FILE"
  refute_grep -qE '^OPENWEBUI_QDRANT_(URI|API_KEY)=' "$ENV_FILE"
  refute_grep -qF "$KEY" "$ENV_FILE"
  others_kept
  [ "$(stat -c %a "$ENV_FILE")" = 600 ]
  grep -qE "$UP_LINE_RE" "$STUB_TMP/docker.log"
  # No Qdrant is asked anything; only Open WebUI's health is waited for.
  refute_grep -q 'collections' "$STUB_TMP/curl.args"
  [[ "$output" == *"built-in database"* ]]
  [[ "$output" == *"Admin Panel > Settings > Documents"* ]]
}

@test "rc vectordb alone says which database is in use, and never prints the key" {
  run "$RC" vectordb
  [ "$status" -eq 0 ]
  [[ "$output" == *"built-in database"* ]]
  "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  rm -f "$STUB_TMP/docker.log"
  run "$RC" vectordb
  [ "$status" -eq 0 ]
  [[ "$output" == *"Qdrant at https://qdrant.example.net:443"* ]]
  [[ "$output" != *"$KEY"* ]]
  [ ! -e "$STUB_TMP/docker.log" ]
}

@test "rc vectordb on any other app says it is Open WebUI's and runs nothing" {
  printf 'APP=n8n\nMODE=pro\nVA_HOST=w.example.com\nVA_IP=203.0.113.7\n' >"$ETC/app.env"
  mkdir -p "$APPS/n8n"
  printf 'app_compose_files() { :; }\napp_domain_added() { :; }\n' >"$APPS/n8n/app.sh"
  for args in "" "chroma" "qdrant $URL_OK"; do
    # shellcheck disable=SC2086 # the words are the arguments
    run "$RC" vectordb $args <"$BATS_TEST_TMPDIR/key"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Open WebUI"* ]]
  done
  [ ! -e "$STUB_TMP/curl.args" ]
  nothing_changed
}

@test "rc vectordb refuses while the install is still running, and before Open WebUI serves on its domain" {
  printf '%s' installing >"$STATE/public/.well-known/rarecloud-app-status"
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 1 ]
  [[ "$output" == *"the install is still running"* ]]
  printf '%s' failed:app_expose >"$STATE/public/.well-known/rarecloud-app-status"
  printf '%s' failed >"$STATE/site-mode"
  run "$RC" vectordb chroma
  [ "$status" -eq 1 ]
  [[ "$output" == *"not serving yet"* ]]
  [ ! -e "$STUB_TMP/curl.args" ]
  nothing_changed
}

@test "rc vectordb takes no other words, and RC_VECTORDB_WAIT and RC_VECTORDB_INTERVAL must be numbers" {
  for args in "mysql" "qdrant" "chroma extra" "qdrant $URL_OK extra"; do
    # shellcheck disable=SC2086 # the words are the arguments
    run "$RC" vectordb $args <"$BATS_TEST_TMPDIR/key"
    [ "$status" -eq 2 ]
  done
  run env RC_VECTORDB_WAIT=soon "$RC" vectordb chroma
  [ "$status" -eq 2 ]
  [[ "$output" == *"RC_VECTORDB_WAIT"* ]]
  run env RC_VECTORDB_INTERVAL=soon "$RC" vectordb chroma
  [ "$status" -eq 2 ]
  [[ "$output" == *"RC_VECTORDB_INTERVAL"* ]]
  [ ! -e "$STUB_TMP/curl.args" ]
  nothing_changed
}

@test "a wait with a leading zero is read in base 10, not as octal" {
  run env RC_VECTORDB_WAIT=08 RC_VECTORDB_INTERVAL=00 "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 0 ]
  grep -qxF 'OPENWEBUI_VECTOR_DB=qdrant' "$ENV_FILE"
}

@test "a VECTORDB_WORK inherited from the caller is not used: the work directory is made and removed as always" {
  mkdir -p "$BATS_TEST_TMPDIR/inherited"
  run env VECTORDB_WORK="$BATS_TEST_TMPDIR/inherited" "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/inherited")" ]
  [ -z "$(find "$DATA" -name '.vectordb.*')" ]
}

@test "the probe takes at most 1 MiB from the Qdrant" {
  run "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 0 ]
  grep -qxF -- '--max-filesize' "$STUB_TMP/curl.args"
  grep -qxF '1048576' "$STUB_TMP/curl.args"
}

# has_locale <name>: the test machine can run in that locale.
has_locale() {
  locale -a 2>/dev/null | grep -qixF "$1"
}

@test "the key check is ASCII-only in a UTF-8 locale: a key with an accented letter is refused" {
  has_locale en_US.utf8 || skip "no en_US.UTF-8 locale on this machine"
  printf 'k\303\251y\n' >"$BATS_TEST_TMPDIR/accent"
  run env LC_ALL=en_US.UTF-8 "$RC" vectordb qdrant "$URL_OK" <"$BATS_TEST_TMPDIR/accent"
  [ "$status" -eq 2 ]
  [ ! -e "$STUB_TMP/curl.args" ]
  nothing_changed
}

@test "an address in capitals is lowercased as ASCII in a Turkish locale, where I is not i" {
  has_locale tr_TR.utf8 || skip "no tr_TR.UTF-8 locale on this machine"
  run env LC_ALL=tr_TR.UTF-8 "$RC" vectordb qdrant 'https://QDRANT.INFRA.EXAMPLE.NET' <"$BATS_TEST_TMPDIR/key"
  [ "$status" -eq 0 ]
  grep -qxF 'OPENWEBUI_QDRANT_URI=https://qdrant.infra.example.net:443' "$ENV_FILE"
}

@test "the rc usage names rc vectordb as Open WebUI's" {
  run "$RC"
  [ "$status" -eq 2 ]
  grep -qE '^  rc vectordb +Open WebUI only' <<<"$output"
  grep -qE '^  rc vectordb qdrant <url> +Open WebUI only' <<<"$output"
  grep -qE '^  rc vectordb chroma +Open WebUI only' <<<"$output"
}
