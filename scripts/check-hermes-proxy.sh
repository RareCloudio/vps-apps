#!/usr/bin/env bash
# Runs Hermes Agent's caddy labels (apps/hermes/compose.expose.yml, as docker compose renders them,
# the route's included) in the pinned caddy-docker-proxy, with small stand-ins for the page and the
# Webapp, and checks where each request goes and what reaches the Webapp:
#   - without the route, the site's root is the page;
#   - with it, the server's own name goes to the Webapp, /_server* and an extra domain to the page;
#   - the Webapp never sees the page's cookies (and keeps the others), X-Forwarded-Prefix,
#     Forwarded or X-Real-IP, and cannot set the page's cookies or Service-Worker-Allowed;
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
  jq -r --arg s "$1" '.services[$s].labels | to_entries[] | "-l", "\(.key)=\(.value)"' "$tmp/config.json"
}
mapfile -t page_labels < <(labels page)
mapfile -t route_labels < <(labels route)
[ "${#route_labels[@]}" -gt 0 ] || { echo "the route has no labels" >&2; exit 1; }

# The stand-ins answer with their name, the path and the request's headers. The Webapp's tries to set
# the page's cookies and a service worker scope too.
cat >"$tmp/stub.py" <<'PY'
import http.server, sys
NAME = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = (NAME + " " + self.path + "\n" + "".join(f"{k}: {v}\n" for k, v in self.headers.items())).encode()
        self.send_response(200)
        if NAME == "WEBAPP":
            self.send_header("Service-Worker-Allowed", "/")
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

# get <host> <path>: the answer's headers and body, the way a browser would send the request, with
# the page's cookies and headers that must not pass.
get() {
  curl -sS --max-time 5 -D - -H "Host: $1" -H 'X-Real-IP: 203.0.113.9' -H 'Forwarded: for=203.0.113.9' \
    -H 'X-Forwarded-Prefix: /elsewhere' -H 'Cookie: __Host-vps_session=PAGESESSION; other=1; __Host-vps_csrf=PAGECSRF' \
    "http://127.0.0.1:$port$2" 2>/dev/null | tr -d '\r' || true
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
echo "with the route, the server's own name goes to the Webapp"
until_body app.example.com / "WEBAPP /"
out="$(get app.example.com /chat)"
grep -qxF "WEBAPP /chat" <<<"$out" || fail "/chat did not reach the Webapp: $out"
cookie="$(grep -i '^Cookie: ' <<<"$out" || true)"
[[ "$cookie" == *"other=1"* ]] || fail "the Webapp lost the customer's other cookies: '$cookie'"
[[ "$cookie" != *vps_* && "$cookie" != *PAGE* ]] || fail "the page's cookies reached the Webapp: '$cookie'"
[[ "$cookie" != *'[^;]'* ]] || fail "the Cookie header was replaced by the rewrite's pattern: '$cookie'"
for h in X-Forwarded-Prefix Forwarded X-Real-Ip; do
  ! grep -qi "^$h: " <<<"$out" || fail "$h reached the Webapp"
done
! grep -qi '^Service-Worker-Allowed:' <<<"$out" || fail "Service-Worker-Allowed came back from the Webapp"
! grep -qi '^Set-Cookie: *__Host-vps_' <<<"$out" || fail "the Webapp set one of the page's cookies"
grep -qi '^Set-Cookie: hermes_session=ok' <<<"$out" || fail "the Webapp's own cookie did not come back"

echo "/_server* and an extra domain stay on the page"
grep -qxF "PAGE /_server/login" <<<"$(get app.example.com /_server/login)" || fail "/_server/login did not reach the page"
grep -qxF "PAGE /_server/" <<<"$(get app.example.com /_server/)" || fail "/_server/ did not reach the page"
grep -qxF "PAGE /" <<<"$(get extra.example.org /)" || fail "an extra domain's / did not reach the page"
out="$(get app.example.com /_server/login)"
grep -qi '^Cookie: .*__Host-vps_session=PAGESESSION' <<<"$out" || fail "the page lost its own cookie"

echo "a client inside the Webapp's network gets no answer"
for path in / /_server/login /chat; do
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
echo "once the route is removed, the site's root is the page again"
until_body app.example.com / "PAGE /"
echo "the Hermes Agent proxy routes hold"
