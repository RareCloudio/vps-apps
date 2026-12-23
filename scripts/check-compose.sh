#!/usr/bin/env bash
# Validates every compose file combination the apps really run, with placeholder values for the
# variables the app .env supplies. An overlay is not valid alone, so each file is checked inside a
# combination. Needs docker compose.
set -euo pipefail
cd "$(dirname "$0")/.."

export VA_SITE_ADDRS=ci.example.com
export POSTGRES_PASSWORD=ci N8N_ENCRYPTION_KEY=ci VALKEY_PASSWORD=ci N8N_HOST=ci.example.com
export WEBHOOK_URL=https://ci.example.com/ N8N_EDITOR_BASE_URL=https://ci.example.com

checked=" "

check() {
  local f label="" args=()
  for f in "$@"; do
    args+=(-f "$f")
    label+=" $f"
    checked+="$f "
  done
  echo "validating$label"
  docker compose "${args[@]}" config -q
}

check base/proxy/compose.yml
check apps/docker/compose.yml
check apps/docker/compose.yml apps/docker/compose.expose.yml
n8n=apps/n8n
check $n8n/compose.yml $n8n/compose.setup.yml
check $n8n/compose.yml $n8n/compose.expose.yml
check $n8n/compose.yml $n8n/compose.pro.yml $n8n/compose.setup.yml
check $n8n/compose.yml $n8n/compose.pro.yml $n8n/compose.expose.yml
# Nextcloud needs only POSTGRES_PASSWORD, VALKEY_PASSWORD and VA_SITE_ADDRS, set above. The other
# apps' variable names do not overlap, so each app's exports sit right before its checks.
nc=apps/nextcloud
check $nc/compose.yml $nc/compose.setup.yml
check $nc/compose.yml $nc/compose.expose.yml
export FORGEJO_SECRET_KEY=ci FORGEJO_DOMAIN=ci.example.com FORGEJO_ROOT_URL=https://ci.example.com/
fj=apps/forgejo
check $fj/compose.yml $fj/compose.setup.yml
check $fj/compose.yml $fj/compose.expose.yml
export DB_PASSWORD=ci DB_ROOT_PASSWORD=ci WP_HOST=ci.example.com
export WORDPRESS_AUTH_KEY=ci WORDPRESS_SECURE_AUTH_KEY=ci WORDPRESS_LOGGED_IN_KEY=ci WORDPRESS_NONCE_KEY=ci
export WORDPRESS_AUTH_SALT=ci WORDPRESS_SECURE_AUTH_SALT=ci WORDPRESS_LOGGED_IN_SALT=ci WORDPRESS_NONCE_SALT=ci
wp=apps/wordpress
check $wp/compose.yml $wp/compose.setup.yml
check $wp/compose.yml $wp/compose.expose.yml
uk=apps/uptimekuma
check $uk/compose.yml $uk/compose.setup.yml
check $uk/compose.yml $uk/compose.expose.yml
# Grafana: its secret key, root URL, and the Loki and Tempo push hashes (single-quoted bcrypt in the
# real .env).
export GRAFANA_SECRET_KEY=ci GRAFANA_ROOT_URL=https://ci.example.com/ LOKI_PUSH_HASH=ci TEMPO_PUSH_HASH=ci
gf=apps/grafana
check $gf/compose.yml $gf/compose.setup.yml
check $gf/compose.yml $gf/compose.expose.yml
# Open WebUI: its session secret and the CORS origins. Qdrant needs VA_SITE_ADDRS and its server
# page's user and group, as the runner apps' page does.
export OPENWEBUI_SECRET_KEY=ci OPENWEBUI_CORS_ORIGINS=https://ci.example.com
export PAGE_UID=999 PAGE_GID=999
ow=apps/openwebui
check $ow/compose.yml $ow/compose.setup.yml
check $ow/compose.yml $ow/compose.expose.yml
qd=apps/qdrant
check $qd/compose.yml $qd/compose.setup.yml
check $qd/compose.yml $qd/compose.expose.yml
# PostgreSQL: its memory settings, besides VA_SITE_ADDRS and the page's user and group set above.
export PG_SHARED_BUFFERS=128MB PG_EFFECTIVE_CACHE_SIZE=384MB
pg=apps/postgresql
check $pg/compose.yml $pg/compose.setup.yml
check $pg/compose.yml $pg/compose.expose.yml
# MariaDB: its InnoDB buffer pool size, besides VA_SITE_ADDRS and the page's user and group.
export MARIADB_BUFFER_POOL=128M
mdb=apps/mariadb
check $mdb/compose.yml $mdb/compose.setup.yml
check $mdb/compose.yml $mdb/compose.expose.yml
# Valkey: its memory limit and eviction policy and the uid and gid its image runs as, besides
# VA_SITE_ADDRS and the page's user and group.
export VALKEY_MAXMEMORY=256mb VALKEY_MAXMEMORY_POLICY=noeviction VALKEY_UID=999 VALKEY_GID=999
vk=apps/valkey
check $vk/compose.yml $vk/compose.setup.yml
check $vk/compose.yml $vk/compose.expose.yml
# The CI runner apps have no setup overlay: before exposure the stack is compose.yml alone. They need
# the page's user and group, set above.
for rn in apps/ghrunner apps/glrunner; do
  check "$rn/compose.yml"
  check "$rn/compose.yml" "$rn/compose.expose.yml"
done
# Hermes Agent: the agent and its setup page from the start (no setup overlay), then the page's labels.
# It needs the page's user and group, set above.
# Hermes Agent: the server's own name, which the Webapp's route serves (compose.expose.yml).
export VA_HOST=app.example.com
check apps/hermes/compose.yml
check apps/hermes/compose.yml apps/hermes/compose.expose.yml
# And with the Webapp's route (its profile), as hermes_sync_route starts it.
COMPOSE_PROFILES=webapp check apps/hermes/compose.yml apps/hermes/compose.expose.yml
# Coolify: its installer runs Coolify itself; the stack here is the status server alone, from start to
# end (no setup or expose overlay).
check apps/coolify/compose.yml

# Every compose file in the repo must be part of at least one combination above, so a new overlay
# cannot ship unvalidated.
missing=0
for f in apps/*/compose*.y*ml base/*/compose*.y*ml; do
  if [[ "$checked" != *" $f "* ]]; then
    echo "check-compose: $f is in no checked combination" >&2
    missing=1
  fi
done
[ "$missing" -eq 0 ]
