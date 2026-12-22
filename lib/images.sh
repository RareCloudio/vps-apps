#!/usr/bin/env bash
# Container image helpers. Sourced after lib/common.sh, never executed.

# resolve_image_digest <repo:tag>: echo repo@sha256:<64 hex> for the manifest the tag points to
# today. Used at install and by rc update. The ref must not contain a registry port. The registry is
# asked first with a HEAD (registry_head_digest); buildx, which GETs the manifests, only when that
# gives no digest. A ref pinned by digest already (repo@sha256:<64 hex>, a _REF line set by hand) is
# what it names: nothing is asked.
resolve_image_digest() {
  local ref="$1" digest
  if [[ "$ref" =~ ^[^@]+@sha256:[0-9a-f]{64}$ ]]; then
    printf '%s\n' "$ref"
    return 0
  elif [[ "$ref" == *@* ]]; then
    log "cannot resolve a digest for $ref: a digest after @ is sha256: and 64 hex digits"
    return 1
  fi
  digest="$(registry_head_digest "$ref" 2>/dev/null)" ||
    digest="$(docker buildx imagetools inspect "$ref" --format '{{json .Manifest}}' | jq -r '.digest')"
  if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    log "cannot resolve a digest for $ref"
    return 1
  fi
  printf '%s@%s\n' "${ref%:*}" "$digest"
}

# The media types a manifest request accepts: an index (several platforms) or a single manifest, in
# the OCI and Docker formats. The digest the registry answers is the one of what the tag names, as
# buildx's .Manifest.digest.
VA_MANIFEST_ACCEPT="application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json"

# registry_head_digest <repo:tag>: echo sha256:<64 hex>, the digest of the manifest the tag points
# to, from the registry's Docker-Content-Digest header on a HEAD of the manifest; when the registry
# asks for a token (401 and a Bearer challenge on an https realm), an anonymous one first. Docker Hub
# counts every GET of a manifest as a pull (100 an hour for one IP without an account), and never a
# HEAD: buildx imagetools inspect GETs the index and each platform's manifest, about nine for
# python:3.14-alpine, so four rc updates in an hour reached the limit. A name without a registry is
# Docker Hub's (registry-1.docker.io, library/ before a name without a slash). Fails when no valid
# digest comes back, for resolve_image_digest to ask buildx. curl is always the command, never a
# shell function of the same name.
registry_head_digest() {
  local ref="$1" name tag host path url headers challenge realm service="" scope="" token digest
  local -a auth=()
  name="${ref%:*}" tag="${ref##*:}"
  [ "$name" != "$ref" ] && [[ "$tag" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || return 1
  [[ "$name" =~ ^[A-Za-z0-9._:/-]+$ ]] || return 1
  host="${name%%/*}" path="${name#*/}"
  # Docker's rule: the first part names a registry when it has a dot, a port or is localhost; any
  # other name is Docker Hub's, so a private registry's name never goes to Docker Hub or its auth.
  if [[ "$name" != */* ]] || [[ "$host" != *.* && "$host" != *:* && "$host" != localhost ]]; then
    host=docker.io path="$name"
  fi
  if [ "$host" = docker.io ]; then
    host=registry-1.docker.io
    [[ "$path" == */* ]] || path="library/$path"
  fi
  url="https://$host/v2/$path/manifests/$tag"
  headers="$(command curl -sS -I --max-time 20 -H "Accept: $VA_MANIFEST_ACCEPT" "$url" | tr -d '\r')" || return 1
  if [[ "$(head -n 1 <<<"$headers")" =~ ^HTTP/[0-9.]+\ 401 ]]; then
    challenge="$(registry_header "$headers" www-authenticate)"
    [[ "$challenge" =~ ^[Bb]earer\ (.*)$ ]] || return 1
    challenge="${BASH_REMATCH[1]}"
    [[ "$challenge" =~ realm=\"(https://[^\"]+)\" ]] || return 1
    realm="${BASH_REMATCH[1]}"
    [[ ! "$challenge" =~ service=\"([^\"]*)\" ]] || service="${BASH_REMATCH[1]}"
    [[ ! "$challenge" =~ scope=\"([^\"]*)\" ]] || scope="${BASH_REMATCH[1]}"
    token="$(command curl -fsS --max-time 20 -G --data-urlencode "service=$service" --data-urlencode "scope=$scope" "$realm" |
      jq -r '.token // .access_token // empty')" || return 1
    [ -n "$token" ] || return 1
    auth=(-H "Authorization: Bearer $token")
    headers="$(command curl -sS -I --max-time 20 -H "Accept: $VA_MANIFEST_ACCEPT" "${auth[@]}" "$url" | tr -d '\r')" || return 1
  fi
  [[ "$(head -n 1 <<<"$headers")" =~ ^HTTP/[0-9.]+\ 200 ]] || return 1
  digest="$(registry_header "$headers" docker-content-digest)"
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$digest"
}

# registry_header <headers> <name>: the value of the first header of that name (any case).
registry_header() {
  awk -v n="$2" '{ i = index($0, ":") } i && tolower(substr($0, 1, i - 1)) == n {
    v = substr($0, i + 1); sub(/^[ \t]+/, "", v); print v; exit }' <<<"$1"
}

# Image convention for every .env under /opt/vps-apps-data/<stack>/ (the proxy and each app):
#   <NAME>_IMAGE=repo@sha256:<64 hex>   what compose runs (digest pinned)
#   <NAME>_IMAGE_REF=repo:tag           the tag that digest was resolved from
# Compose files only read <NAME>_IMAGE. The REF line is what lets rc update find the digest the tag
# points to today. App tasks write both lines at install: the IMAGE line from resolve_image_digest,
# the REF line with the tag they resolved it from.

# resolve_env_images <env-file> <out-file>: write to <out-file> the content <env-file> would have
# with every <NAME>_IMAGE line re-resolved from its <NAME>_IMAGE_REF (the IMAGE line is appended
# when missing). Other lines are kept. Nothing is written to <env-file>; fails when any ref cannot
# be resolved, so a caller can resolve every file first and only then write.
resolve_env_images() {
  local file="$1" out="$2" line key name content=""
  local -A refs=() digest=() seen=()
  [ -f "$file" ] || {
    log "resolve_env_images: $file does not exist"
    return 1
  }
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" =~ ^([A-Za-z0-9_]+_IMAGE)_REF=(.+)$ ]]; then
      refs["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    fi
  done <"$file"
  for name in "${!refs[@]}"; do
    digest["$name"]="$(resolve_image_digest "${refs[$name]}")" || return 1
  done
  while IFS= read -r line || [ -n "$line" ]; do
    key="${line%%=*}"
    if [[ "$line" == *=* && -n "${digest[$key]+x}" ]]; then
      content+="$key=${digest[$key]}"$'\n'
      seen["$key"]=1
    else
      content+="$line"$'\n'
    fi
  done <"$file"
  for name in "${!digest[@]}"; do
    [ -n "${seen[$name]+x}" ] || content+="$name=${digest[$name]}"$'\n'
  done
  printf '%s' "$content" >"$out"
}

# apply_env_images <env-file> <resolved-file>: replace <env-file> by the resolved content, keeping
# its mode, by rename.
apply_env_images() {
  write_atomic "$1" "$(stat -c %a "$1")" <"$2"
}

# put_env_images <env-file> <from-file>: the image lines of <from-file> (<NAME>_IMAGE and
# <NAME>_IMAGE_REF) into <env-file>, by rename with its mode, and every other line of <env-file> kept
# as it is now; an image line <from-file> does not have is dropped. rc update puts the images back
# with it after a failed pull, so a setting another change wrote meanwhile is not lost.
put_env_images() {
  local line key content=""
  local -A from=() done=()
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" =~ ^([A-Za-z0-9_]+_IMAGE(_REF)?)= ]]; then
      from["${BASH_REMATCH[1]}"]="$line"
    fi
  done <"$2" || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" =~ ^([A-Za-z0-9_]+_IMAGE(_REF)?)= ]]; then
      key="${BASH_REMATCH[1]}"
      if [ -n "${from[$key]+x}" ] && [ -z "${done[$key]+x}" ]; then
        content+="${from[$key]}"$'\n'
        done["$key"]=1
      fi
    else
      content+="$line"$'\n'
    fi
  done <"$1" || return 1
  for key in "${!from[@]}"; do
    [ -n "${done[$key]+x}" ] || content+="${from[$key]}"$'\n'
  done
  printf '%s' "$content" | write_atomic "$1" "$(stat -c %a "$1")"
}

# refresh_image_digests <env-file>: resolve and apply one file.
refresh_image_digests() {
  local tmp rc=0
  tmp="$(mktemp)"
  resolve_env_images "$1" "$tmp" && apply_env_images "$1" "$tmp" || rc=$?
  rm -f "$tmp"
  return "$rc"
}
