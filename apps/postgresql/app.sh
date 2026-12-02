#!/usr/bin/env bash
# The "postgresql" app: PostgreSQL with pgvector, reachable on <host>:5432 over TLS only, with the
# certificate the proxy obtains for the server's own name, and the server page that shows the
# connection details. Sourced by install.sh and by rc, never executed. It implements the hook
# contract described in apps/docker/app.sh.
#
# The order that keeps it safe: before exposure PostgreSQL runs with ssl = off, listens on no TCP
# address and publishes no port (compose.setup.yml), so the database and its account are made over
# the socket inside the container, where nobody else can reach. Exposed (compose.expose.yml), it
# runs with ssl = on and publishes 5432: PostgreSQL with ssl = on does not start without its
# certificate and key, so it can never answer on the public port without TLS. Both files carry the
# same hba file (plain TCP refused before a password is asked, the superuser refused over the
# network), the short authentication timeout and SCRAM password hashing.
#
# The image is pgvector's build on top of the official PostgreSQL image, on a tag that pins both the
# PostgreSQL major and the Debian release (pg18-trixie), pinned by digest like every image. A tag
# that moved to a new Debian release could change glibc's collation order under existing text
# indexes; the cluster is also made with the builtin locale provider (compose.yml), which does not
# depend on glibc.

VA_APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The tag this code installs and rc update resolves again: the PostgreSQL major and the Debian
# release in one tag.
# shellcheck disable=SC2034 # read by app_prepare, which resolves it to the digest in the .env
VA_POSTGRESQL_IMAGE_REF="pgvector/pgvector:pg18-trixie"

app_data_dir() {
  p /opt/vps-apps-data/postgresql
}

app_compose_files() {
  printf '%s\n' "$VA_APP_DIR/compose.yml"
  if [ -f "$(app_data_dir)/exposed" ]; then
    printf '%s\n' "$VA_APP_DIR/compose.expose.yml"
  else
    printf '%s\n' "$VA_APP_DIR/compose.setup.yml"
  fi
}

# app_compose <docker compose args...>
app_compose() {
  compose_run "$(app_data_dir)/.env" "$@"
}
