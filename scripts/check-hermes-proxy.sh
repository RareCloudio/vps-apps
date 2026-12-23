#!/usr/bin/env bash
# Runs Hermes Agent's caddy labels (apps/hermes/compose.expose.yml, as docker compose renders them,
# the route's included) in the pinned caddy-docker-proxy, with small stand-ins for the page and the
# Webapp, and checks where each request goes and what reaches the Webapp:
#   - without the route, the site's root is the page;
#   - with it, on the server's own name, / and /app lead to /app/, and /app/* goes to the Webapp
#     without /app (Hermes's notification worker, /app/notification-worker.js, too), while /_server*,
#     every other path (a root-level worker script such as /notification-worker.js or /sw.js
#     included) and an extra domain go to the page; /favicon.ico, which the Webapp's sign-in page
#     has the browser ask for at the root, is answered by the proxy itself (204), so nothing the
#     Webapp serves, a script at /favicon.ico included, sits at a root-level path;
#   - the Webapp never sees the page's cookies (and keeps the others), Forwarded or X-Real-IP, gets
#     X-Forwarded-Prefix: /app whatever the client sent, and cannot set the page's cookies,
#     Service-Worker-Allowed or Cross-Origin-Opener-Policy;
#   - the Webapp never sees a static session token: X-Hermes-Session-Token and the token query
#     parameter are taken off, in any spelling the proxy decodes, while Authorization passes;
#   - while the Webapp cannot answer (it does not listen yet, or it answers 502 or 503 as it starts),
#     a navigation to /app/* gets a small page that says Hermes Agent is starting and reloads itself,
#     with none of what the Webapp sent; a request of the Webapp's own pages (an API call) gets the
#     status as it is, and the page's own 502 and 503, and every other error, pass as they are;
#   - a client inside the Webapp's network (172.30.255.0/29) gets no answer at all;
#   - once the route is removed, the root is the page again.
# Needs Docker, docker compose, jq, curl, and network access to pull the images. The subnet
# 172.30.255.0/29 must be free on this Docker host.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
tag="vps-apps-hermes-proxy-check-$$"
web="$tag-web"
inner="$tag-inner"
cleanup() {
  docker rm -f "$tag-proxy" "$tag-page" "$tag-webapp" "$tag-route" >/dev/null 2>&1 || true
  docker network rm "$web" "$inner" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

caddy_image="$(sed -n 's/^VA_CADDY_IMAGE_REF="\(.*\)"$/\1/p' "$root/base/60-proxy.sh")"
[ -n "$caddy_image" ] || { echo "no VA_CADDY_IMAGE_REF in base/60-proxy.sh" >&2; exit 1; }

VA_SITE_ADDRS="http://app.example.com http://extra.example.org" VA_HOST=app.example.com \
  PAGE_UID=65534 PAGE_GID=65534 \
  docker compose -f "$root/apps/hermes/compose.yml" -f "$root/apps/hermes/compose.expose.yml" \
  --profile webapp config --format json >"$tmp/config.json"
py_image="$(jq -r '.services.route.image' "$tmp/config.json")"
labels() {
  # docker compose config writes a "$" of a value as "$$" (so its output reads back as a compose
  # file); docker compose up gives the container the single "$", so this does too.
  jq -r --arg s "$1" '.services[$s].labels | to_entries[] | "-l", "\(.key)=\(.value | gsub("[$][$]"; "$"))"' "$tmp/config.json"
}
mapfile -t page_labels < <(labels page)
mapfile -t route_labels < <(labels route)
[ "${#route_labels[@]}" -gt 0 ] || { echo "the route has no labels" >&2; exit 1; }

# The stand-ins answer with their name, the path and the request's headers, with the status a path
# ending in /busy502 or /busy503 names. The Webapp's tries to set the page's cookies and a service
# worker scope too, and answers /favicon.ico with a script that would take /_server/ over as a
# service worker.
cat >"$tmp/stub.py" <<'PY'
import http.server, sys
NAME = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = (NAME + " " + self.path + "\n" + "".join(f"{k}: {v}\n" for k, v in self.headers.items())).encode()
        if NAME == "WEBAPP" and self.path == "/favicon.ico":
            body += b"self.addEventListener('fetch', e => e.respondWith(fetch('/_server/')));\n"
        self.send_response(502 if self.path.endswith("/busy502") else 503 if self.path.endswith("/busy503") else 200)
        if NAME == "WEBAPP" and self.path == "/favicon.ico":
            self.send_header("Content-Type", "text/javascript")
        if NAME == "WEBAPP":
            self.send_header("Service-Worker-Allowed", "/")
            self.send_header("Cross-Origin-Opener-Policy", "same-origin")
            self.send_header("Set-Cookie", "__Host-vps_session=planted; Path=/; Secure; HttpOnly")
            self.send_header("Set-Cookie", "hermes_session=ok; Path=/")
            self.send_header("Set-Cookie", "__Host-vps_csrf=planted; Path=/; Secure")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a):
        pass
http.server.ThreadingHTTPServer(("0.0.0.0", int(sys.argv[2])), H).serve_forever()
PY
chmod 0644 "$tmp/stub.py"

docker network create "$web" >/dev/null
docker network create --internal --subnet 172.30.255.0/29 --gateway 172.30.255.1 "$inner" >/dev/null
docker run -d --name "$tag-proxy" --network "$web" -p 127.0.0.1::80 \
  -e CADDY_INGRESS_NETWORKS="$web" -e CADDY_DOCKER_POLLING_INTERVAL=1s \
  -v /var/run/docker.sock:/var/run/docker.sock:ro "$caddy_image" >/dev/null
docker network connect --ip 172.30.255.3 "$inner" "$tag-proxy"
port="$(docker port "$tag-proxy" 80/tcp | head -n 1 | sed 's/.*://')"
docker run -d --name "$tag-webapp" --network "$inner" --ip 172.30.255.2 \
  -v "$tmp/stub.py:/stub.py:ro" "$py_image" python3 -I /stub.py WEBAPP 9120 >/dev/null
docker run -d --name "$tag-page" --network "$web" "${page_labels[@]}" \
  -v "$tmp/stub.py:/stub.py:ro" "$py_image" python3 -I /stub.py PAGE 8080 >/dev/null

# get <host> <path> [<header>...]: the answer's headers and body, the way a browser would send the
# request, with the page's cookies and headers that must not pass, and any header given.
get() {
  local host="$1" path="$2" h
  local -a extra=()
  shift 2
  for h in "$@"; do extra+=(-H "$h"); done
  curl -sS --path-as-is --max-time 5 -D - -H "Host: $host" -H 'X-Real-IP: 203.0.113.9' -H 'Forwarded: for=203.0.113.9' \
    -H 'X-Forwarded-Prefix: /elsewhere' -H 'Cookie: __Host-vps_session=PAGESESSION; other=1; __Host-vps_csrf=PAGECSRF' \
    "${extra[@]}" "http://127.0.0.1:$port$path" 2>/dev/null | tr -d '\r' || true
}
# body_line <answer>: the first line of the answer's body.
body_line() {
  sed -n '/^$/{n;p;q}' <<<"$1"
}
# until_body <host> <path> <first line>: waits, up to 30 s, until the body starts with the line.
until_body() {
  local i
  for ((i = 0; i < 60; i++)); do
    if get "$1" "$2" | grep -qxF "$3"; then
      return 0
    fi
    sleep 0.5
  done
  echo "$1$2 never answered '$3'; last answer:" >&2
  get "$1" "$2" >&2
  exit 1
}
fail() {
  echo "check-hermes-proxy: $*" >&2
  exit 1
}

echo "without the route, the site's root is the page"
until_body app.example.com / "PAGE /"

docker run -d --name "$tag-route" --network none "${route_labels[@]}" "$py_image" \
  python3 -I -c 'import signal, sys; signal.signal(signal.SIGTERM, lambda *a: sys.exit(0)); signal.pause()' >/dev/null
echo "with the route, the server's own name has the Webapp under /app/"
until_body app.example.com /app/ "WEBAPP /"
for path in / /app; do
  out="$(get app.example.com "$path")"
  if ! grep -q '^HTTP/1.1 302' <<<"$out" || ! grep -qi '^Location: /app/$' <<<"$out"; then
    fail "$path did not lead to /app/: $out"
  fi
done
out="$(get app.example.com /app/chat)"
[ "$(body_line "$out")" = "WEBAPP /chat" ] || fail "/app/chat did not reach the Webapp as /chat: $out"
cookie="$(grep -i '^Cookie: ' <<<"$out" || true)"
# Exactly the other cookie: the page's taken out, nothing put in their place ("$1" is the rewrite's
# empty group).
[[ "$cookie" =~ ^Cookie:\ other=1(;\ ?)?$ ]] || fail "the Webapp did not get the customer's other cookies alone: '$cookie'"
[[ "$cookie" != *vps_* && "$cookie" != *PAGE* ]] || fail "the page's cookies reached the Webapp: '$cookie'"
[[ "$cookie" != *'[^;]'* ]] || fail "the Cookie header was replaced by the rewrite's pattern: '$cookie'"
if [ "$(grep -ci '^X-Forwarded-Prefix: ' <<<"$out")" != 1 ] || ! grep -qi '^X-Forwarded-Prefix: /app$' <<<"$out"; then
  fail "the Webapp did not get X-Forwarded-Prefix: /app alone: $(grep -i '^X-Forwarded-Prefix' <<<"$out" | tr '\n' ' ')"
fi
for h in Forwarded X-Real-Ip; do
  ! grep -qi "^$h: " <<<"$out" || fail "$h reached the Webapp"
done
! grep -qi '^Service-Worker-Allowed:' <<<"$out" || fail "Service-Worker-Allowed came back from the Webapp"
! grep -qi '^Cross-Origin-Opener-Policy:' <<<"$out" || fail "Cross-Origin-Opener-Policy came back from the Webapp"
! grep -qi '^Set-Cookie: *__Host-vps_' <<<"$out" || fail "the Webapp set one of the page's cookies"
# shellcheck disable=SC2016 # the literal text $1, not a variable
! grep -qF '$1' <<<"$out" || fail "a rewrite put its replacement text in a header: $(grep -F '$1' <<<"$out" | tr '\n' ' ')"
grep -qi '^Set-Cookie: hermes_session=ok' <<<"$out" || fail "the Webapp's own cookie did not come back"
echo "a static session token never reaches the Webapp: X-Hermes-Session-Token and the token query parameter are taken off, Authorization passes"
# A signed-in browser uses the Webapp's cookies and one-use socket tickets alone; a static token
# (HERMES_DASHBOARD_SESSION_TOKEN) is a spawn credential a secrets: source can set past the pins.
# Authorization stays: Hermes Desktop and the mobile apps send their own sign-in's bearer there.
out="$(get app.example.com '/app/chat?token=T1&a=1&%74oken=T2&TOKEN=T3&token=T4' 'X-Hermes-Session-Token: S1' \
  'x-hermes-session-token: S2' 'Authorization: Bearer KEEP')"
line="$(body_line "$out")"
[[ "$line" == "WEBAPP /chat?"* && "$line" == *"a=1"* ]] || fail "/app/chat with a query did not reach the Webapp as /chat?...a=1: $line"
query="${line#WEBAPP /chat?}"
[[ "$query" != *[Tt][Oo][Kk][Ee][Nn]=T1* && "$query" != *"%74oken"* && "$query" != *"token=T"* ]] ||
  fail "a token query parameter reached the Webapp: $line"
! grep -qi '^X-Hermes-Session-Token:' <<<"$out" || fail "X-Hermes-Session-Token reached the Webapp"
grep -qi '^Authorization: Bearer KEEP$' <<<"$out" || fail "Authorization did not reach the Webapp"

echo "Hermes's notification worker is served under /app/; no other root-level path reaches the Webapp"
out="$(get app.example.com /app/notification-worker.js 'Service-Worker: script')"
[ "$(body_line "$out")" = "WEBAPP /notification-worker.js" ] || fail "/app/notification-worker.js did not reach the Webapp: $out"
for path in /notification-worker.js /sw.js /chat /api/status /auth/callback; do
  out="$(get app.example.com "$path" 'Service-Worker: script')"
  [ "$(body_line "$out")" = "PAGE $path" ] || fail "$path did not stay on the page: $out"
done

echo "/favicon.ico, which the Webapp's sign-in page has the browser ask for at the root, is the proxy's own empty answer: the Webapp's script there never reaches the client"
for accept in 'Accept: */*' 'Sec-Fetch-Dest: serviceworker'; do
  out="$(get app.example.com /favicon.ico "$accept")"
  if ! grep -q '^HTTP/1.1 204' <<<"$out" || grep -qi 'WEBAPP\|addEventListener\|javascript' <<<"$out"; then
    fail "/favicon.ico was not the proxy's own 204 ($accept): $out"
  fi
done
[ "$(body_line "$(get extra.example.org /favicon.ico)")" = "PAGE /favicon.ico" ] || fail "an extra domain's /favicon.ico did not stay on the page"

echo "only a path whose raw form starts with /app/ (or is /app) reaches the Webapp: escaped, cased or doubled spellings stay on the page"
for path in '/app%2fx.js' '/app%2Fx.js' '/_server%2f..%2fapp/x' '/APP/x' '/App/x' '//app/x' '/%61pp/x' '/%2fapp/x' '/app%2f'; do
  out="$(get app.example.com "$path")"
  [[ "$(body_line "$out")" == "PAGE "* ]] || fail "$path did not stay on the page: $out"
done
for path in '/favicon.ico?x' '/FAVICON.ico' '/%66avicon.ico' '/favicon.ico/x' '//favicon.ico'; do
  out="$(get app.example.com "$path")"
  if grep -qi 'WEBAPP\|addEventListener' <<<"$out"; then
    fail "$path reached the Webapp: $out"
  fi
done

echo "while the Webapp cannot answer, /app/* says Hermes Agent is starting and reloads; nothing else does"
# starting <answer>: the answer is the starting page, with nothing the Webapp sent.
starting() {
  grep -q '^HTTP/1.1 503' <<<"$1" &&
    grep -qi '^Content-Type: text/html; charset=utf-8$' <<<"$1" &&
    grep -qi '^Cache-Control: no-store$' <<<"$1" &&
    grep -qF '<meta http-equiv="refresh" content="10">' <<<"$1" &&
    grep -qF '<title>Hermes Agent is starting</title>' <<<"$1" &&
    ! grep -q 'WEBAPP' <<<"$1" &&
    ! grep -qi '^Set-Cookie:' <<<"$1"
}
# A browser's navigation (Sec-Fetch-Mode: navigate, or a GET that accepts HTML) gets the page.
for path in /app/busy502 /app/busy503; do
  for nav in 'Sec-Fetch-Mode: navigate' 'Accept: text/html,application/xhtml+xml'; do
    out="$(get app.example.com "$path" "$nav")"
    starting "$out" || fail "$path ($nav) did not give the starting page: $out"
  done
done
# An API call of the Webapp's own pages gets its status and body as they are, still without the
# page's cookies or a service worker scope.
for path in /app/busy502 /app/busy503; do
  out="$(get app.example.com "$path" 'Accept: application/json' 'Sec-Fetch-Mode: cors')"
  if ! grep -q "^HTTP/1.1 ${path#/app/busy}" <<<"$out" || [ "$(body_line "$out")" != "WEBAPP ${path#/app}" ] ||
    grep -qF 'Hermes Agent is starting' <<<"$out" || grep -qi '^Service-Worker-Allowed:\|^Set-Cookie: __Host-vps_' <<<"$out"; then
    fail "an API call to $path did not pass as the Webapp's, without the page's cookies: $out"
  fi
done
for path in /_server/busy502 /_server/busy503; do
  out="$(get app.example.com "$path" 'Sec-Fetch-Mode: navigate')"
  if [ "$(body_line "$out")" != "PAGE $path" ] || grep -qF 'Hermes Agent is starting' <<<"$out"; then
    fail "the page's own $path did not pass as it is: $out"
  fi
done
[ "$(body_line "$(get extra.example.org /app/busy503 'Sec-Fetch-Mode: navigate')")" = "PAGE /app/busy503" ] ||
  fail "an extra domain's /app/busy503 did not pass as the page's"
docker stop "$tag-webapp" >/dev/null
for path in /app/ /app/chat; do
  out="$(get app.example.com "$path" 'Sec-Fetch-Mode: navigate')"
  starting "$out" || fail "$path, with the Webapp down, did not give the starting page: $out"
done
out="$(get app.example.com /app/api/status 'Accept: application/json' 'Sec-Fetch-Mode: cors')"
if ! grep -q '^HTTP/1.1 502' <<<"$out" || grep -qF 'Hermes Agent is starting' <<<"$out"; then
  fail "an API call with the Webapp down did not get the proxy's 502 as it is: $out"
fi
docker start "$tag-webapp" >/dev/null
until_body app.example.com /app/ "WEBAPP /"

echo "/_server* and an extra domain stay on the page"
for path in /_server/login /_server/ /_server/app/x; do
  [ "$(body_line "$(get app.example.com "$path")")" = "PAGE $path" ] || fail "$path did not reach the page"
done
for path in / /app/ /app/chat; do
  [ "$(body_line "$(get extra.example.org "$path")")" = "PAGE $path" ] || fail "an extra domain's $path did not reach the page"
done
out="$(get app.example.com /_server/login)"
grep -qi '^Cookie: .*__Host-vps_session=PAGESESSION' <<<"$out" || fail "the page lost its own cookie"

echo "a client inside the Webapp's network gets no answer"
for path in / /app /app/ /app/chat /favicon.ico /_server/login /chat; do
  said="$(docker run --rm --network "$inner" --ip 172.30.255.4 "$py_image" python3 -I -c '
import http.client, sys
c = http.client.HTTPConnection("172.30.255.3", 80, timeout=5)
try:
    c.request("GET", sys.argv[1], headers={"Host": "app.example.com"})
    r = c.getresponse()
    print("answered", r.status)
except Exception as e:
    print("cut off", type(e).__name__)
' "$path")"
  [[ "$said" == "cut off"* ]] || fail "from inside the Webapp's network, $path: $said"
done

docker rm -f "$tag-route" >/dev/null
echo "once the route is removed, the site's root and /app/ are the page's again"
until_body app.example.com / "PAGE /"
[ "$(body_line "$(get app.example.com /app/)")" = "PAGE /app/" ] || fail "/app/ did not go back to the page"
[ "$(body_line "$(get app.example.com /favicon.ico)")" = "PAGE /favicon.ico" ] || fail "/favicon.ico did not go back to the page"
echo "the Hermes Agent proxy routes hold"
