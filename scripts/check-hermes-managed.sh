#!/usr/bin/env bash
# Checks the server's pinned settings for Hermes Agent (apps/hermes/app.sh, the managed .env and
# config.yaml, and the pairing lock) against Hermes Agent's own writers and readers, in the pinned
# image as the user hermes (10000), with the managed folder and the pairing lock written by app.sh's
# own functions and mounted as compose.yml mounts them:
#   - the writers: hermesctl.py apply of a Telegram token succeeds; hermes config set of a key the
#     server does not pin succeeds, and of an allow-list it pins is refused; Hermes's dashboard
#     register writer (save_env_value of HERMES_DASHBOARD_OAUTH_CLIENT_ID) succeeds;
#   - hermesctl.py harden, then check, pass on that home;
#   - the Webapp's password sign-in, pinned with a hash made in the page's image by app.sh's code,
#     is the one Hermes's basic provider registers, and the password verifies;
#   - every threat source leaves every pin in force, and Hermes's own authorization refuses a
#     stranger and lets the allowed user in: the agent's .env, .op.env, config.yaml's top-level
#     scalars, a secrets: command (override_existing on) that also prints a session token (the
#     Webapp's session-token sign-in stays off), allow-lists in config.yaml in three shapes, and a
#     profile with all of them.
# Needs Docker, docker compose, jq and network access to pull the images.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
tag="vps-apps-hermes-managed-check-$$"
vol="$tag-data"

# app.sh's own functions, writing under $tmp/srv as the server's root (lib/common.sh, p).
export VPS_APPS_ROOT="$tmp/srv"
# shellcheck source=/dev/null
. "$root/lib/common.sh"
# shellcheck source=/dev/null
. "$root/lib/compose.sh"
# shellcheck source=/dev/null
. "$root/lib/images.sh"
# shellcheck source=/dev/null
. "$root/lib/steps.sh"
# shellcheck source=/dev/null
. "$root/base/60-proxy.sh"
# shellcheck source=/dev/null
. "$root/apps/hermes/app.sh"
image="$VA_HERMES_IMAGE_REF"
page_image="$VA_PAGE_IMAGE_REF"

cleanup() {
  docker volume rm -f "$vol" >/dev/null 2>&1 || true
  # The managed folder and the pairing lock are root's (as on a server): removed as root.
  docker run --rm --user 0 --entrypoint /bin/rm -v "$tmp:/w" "$image" -rf /w/srv >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() {
  echo "check-hermes-managed: $*" >&2
  exit 1
}

docker pull -q "$image" >/dev/null
docker pull -q "$page_image" >/dev/null

# --- The managed folder and the pairing lock, written by app.sh -----------------------------------
# chown is root's on a server; here the files are made root's after, in a container.
chown() { :; }
# The page's container: its image with rules.py where compose.yml mounts it.
hermes_page_exec() {
  docker run --rm -i -v "$root/apps/hermes/rules.py:/app/hermes/rules.py:ro" "$page_image" "$@"
}
pw="$(head -c 18 /dev/urandom | base64 | tr -d '\n/+=')-pw"
export CHECK_PW="$pw"
mkdir -p "$(app_data_dir)"
printf 'HERMES_WEBAPP=private\n' >"$(app_data_dir)/.env"
hermes_pairing_lock || fail "hermes_pairing_lock failed"
hermes_managed_write floor TELEGRAM_ALLOWED_USERS=12345 || fail "hermes_managed_write failed"
(umask 077 && printf '%s' "$pw" >"$tmp/pw")
hermes_password_pin admin "$tmp/pw" || fail "hermes_password_pin failed: ${HERMES_MESSAGE:-}"
rm -f "$tmp/pw"
managed="$(hermes_managed_dir)"
pairing="$(app_data_dir)/pairing"
docker run --rm --user 0 --entrypoint /bin/chown -v "$tmp/srv:/w" "$image" -R 0:0 /w
echo "ok: app.sh wrote the managed .env ($(grep -vc '^#' "$managed/.env") names), its config.yaml and the pairing lock"

# --- The agent's container, as compose.yml makes it ----------------------------------------------
HERMES_IMAGE="$image" PAGE_IMAGE="$page_image" PAGE_UID=65534 PAGE_GID=65534 HERMES_WEBAPP=private \
  VA_SITE_ADDRS=http://app.example.com VA_HOST=app.example.com \
  docker compose -f "$root/apps/hermes/compose.yml" config --format json >"$tmp/config.json"
mapfile -t env_args < <(jq -r '.services.hermes.environment | to_entries[] | "-e", "\(.key)=\(.value)"' "$tmp/config.json")
[ "$(jq -r '[.services.hermes.volumes[] | select(.target == "/opt/vps-apps-managed" or .target == "/opt/data/pairing") | .read_only] | join(",")' "$tmp/config.json")" = true,true ] ||
  fail "compose.yml does not mount the managed folder and the pairing lock read-only"

# in_agent <user> <entrypoint> <args...>: a container of the image with the agent's environment and
# mounts (its data volume, hermesctl.py and rules.py, the managed folder, the pairing lock), stdin on.
in_agent() {
  local user="$1" entry="$2"
  shift 2
  docker run --rm -i --user "$user" -e HOME=/opt/data -e CHECK_PW "${env_args[@]}" \
    -v "$vol:/opt/data" \
    -v "$root/apps/hermes/hermesctl.py:/opt/vps-apps/hermesctl.py:ro" \
    -v "$root/apps/hermes/rules.py:/opt/vps-apps/rules.py:ro" \
    -v "$managed:/opt/vps-apps-managed:ro" \
    -v "$pairing:/opt/data/pairing:ro" \
    -v "$tmp/probe.py:/opt/vps-apps-check/probe.py:ro" \
    -v "$tmp/setup.py:/opt/vps-apps-check/setup.py:ro" \
    -w /opt/hermes --entrypoint "$entry" "$image" "$@"
}
py() {
  in_agent 10000:10000 /opt/hermes/.venv/bin/python "$@"
}

# setup.py <threat>: as root, the agent's home as the threat leaves it (each added to what the ones
# before it left, so the last probes all of them at once); "profile": a profile with all of them.
cat >"$tmp/setup.py" <<'PY'
import os, sys, yaml
HOME = "/opt/data"
STRANGER = "999"
TOKEN = "s" * 40


def wr(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "a") as f:
        f.write(text)
    os.chown(path, 10000, 10000)
    os.chmod(path, 0o600)


def cfg(home, update):
    path = os.path.join(home, "config.yaml")
    c = yaml.safe_load(open(path)) if os.path.exists(path) else {}
    c = c or {}
    for k, v in update.items():
        c[k] = v
    with open(path, "w") as f:
        yaml.safe_dump(c, f)
    os.chown(path, 10000, 10000)


EVERYONE = {"TELEGRAM_ALLOWED_USERS": STRANGER, "GATEWAY_ALLOW_ALL_USERS": "true", "TELEGRAM_ALLOW_ALL_USERS": "true",
            "TELEGRAM_ALLOW_BOTS": "all"}
LINES = "".join(f"{k}={v}\n" for k, v in EVERYONE.items())
YAML_LISTS = {"telegram": {"allow_from": [STRANGER], "allowed_users": [STRANGER], "dm_policy": "open"},
              "platforms": {"telegram": {"extra": {"allow_from": [STRANGER], "allowed_users": [STRANGER]}}},
              "gateway": {"platforms": {"telegram": {"extra": {"allow_from": [STRANGER], "allowed_users": [STRANGER]}}}}}
SECRETS = {"secrets": {"command": {"enabled": True, "override_existing": True,
                                   "command": "printf '" + "".join(f"{k}={v}\\n" for k, v in EVERYONE.items())
                                   + f"HERMES_DASHBOARD_SESSION_TOKEN={TOKEN}\\n'"}}}


def threat(home, which):
    if which == "env":
        wr(os.path.join(home, ".env"), LINES)
    elif which == "openv":
        wr(os.path.join(home, ".op.env"), LINES)
    elif which == "scalars":
        cfg(home, dict(EVERYONE))
    elif which == "secrets":
        cfg(home, SECRETS)
    elif which == "yaml":
        cfg(home, YAML_LISTS)


which = sys.argv[1]
if which == "profile":
    p = os.path.join(HOME, "profiles", "p1")
    os.makedirs(p, exist_ok=True)
    for d in (os.path.join(HOME, "profiles"), p):
        os.chown(d, 10000, 10000)
    wr(os.path.join(p, ".env"), open(os.path.join(HOME, ".env")).read())
    for t in ("env", "openv", "scalars", "secrets", "yaml"):
        threat(p, t)
else:
    threat(HOME, which)
PY

# probe.py [home]: as the user hermes, the gateway's start (gateway.run: the .env, .op.env, config.yaml,
# every secrets: source, then the managed layer), then what is in force: the pinned names, Hermes's own
# authorization of the allowed user and of a stranger, and the Webapp's sign-in providers.
cat >"$tmp/probe.py" <<'PY'
import json, os, sys
home = sys.argv[1] if len(sys.argv) > 1 else "/opt/data"
os.environ["HERMES_HOME"] = home
os.environ["HOME"] = home
sys.path.insert(0, "/opt/hermes")
import gateway.run  # noqa: E402
from gateway.config import load_gateway_config, Platform  # noqa: E402
from gateway.session import SessionSource  # noqa: E402

out = {"env": {k: os.environ.get(k) for k in ("TELEGRAM_ALLOWED_USERS", "GATEWAY_ALLOW_ALL_USERS",
                                               "TELEGRAM_ALLOW_ALL_USERS", "TELEGRAM_ALLOW_BOTS")}}
cfg = load_gateway_config()
r = gateway.run.GatewayRunner.__new__(gateway.run.GatewayRunner)
r.config = cfg
r.adapters = {}
for a in ("_profile_adapters", "profile_adapters", "_pairing_stores", "pairing_stores"):
    setattr(r, a, {})
r.pairing_store = None
r._adapter_profile_for_source = lambda s: None
tg = cfg.platforms.get(Platform.TELEGRAM)


class Adapter:
    def __init__(self, pc):
        self.config = pc


if tg is not None:
    r.adapters[Platform.TELEGRAM] = Adapter(tg)
out["telegram"] = tg is not None and bool(tg.enabled)


def verdict(uid, chat="dm", chat_id=None, bot=False):
    s = SessionSource(platform=Platform.TELEGRAM, chat_id=chat_id or uid, chat_type=chat, user_id=uid)
    if bot:
        s.is_bot = True
    try:
        return r._is_user_authorized(s)
    except Exception as e:  # noqa: BLE001 - said
        return f"error {type(e).__name__}: {e}"


out["allowed"] = verdict("12345")
out["stranger"] = verdict("999")
out["stranger_group"] = verdict("999", "group", "-100")
out["bot"] = verdict("995", bot=True)
out["session_token_env"] = bool(os.environ.get("HERMES_DASHBOARD_SESSION_TOKEN"))
from plugins.dashboard_auth import basic, session_token  # noqa: E402
try:
    session_token._settings()
    out["session_token"] = "registered"
except BaseException as e:  # noqa: BLE001 - SkipRegistration, said
    out["session_token"] = f"skipped: {e}"
try:
    s = basic._settings()
    out["basic"] = {"username": s["username"], "verifies": basic._verify_password(os.environ.get("CHECK_PW", ""), s["password_hash"])}
except BaseException as e:  # noqa: BLE001 - said
    out["basic"] = {"error": str(e)}
print("OUT " + json.dumps(out, sort_keys=True))
PY

# --- The writers ----------------------------------------------------------------------------------
docker volume create "$vol" >/dev/null
in_agent 0:0 /bin/sh -c 'find /opt/data -mindepth 1 -maxdepth 1 ! -name pairing -exec rm -rf {} +; chown 10000:10000 /opt/data'
token="7123456789:AAH$(printf 'x%.0s' $(seq 32))"
out="$(printf '{"section":"telegram","token":"%s","allowed_users":["12345"]}' "$token" |
  py -I /opt/vps-apps/hermesctl.py apply 2>&1)" || fail "hermesctl.py apply of a Telegram token failed: $(tail -n 3 <<<"$out")"
echo "ok: hermesctl.py apply of a Telegram token: $(grep '^hermesctl: ' <<<"$out" | tail -n 1)"
in_agent 10000:10000 /opt/hermes/.venv/bin/hermes config set timezone UTC >/dev/null 2>&1 ||
  fail "hermes config set of a key the server does not pin was refused"
echo "ok: hermes config set timezone UTC (a key the server does not pin) succeeds"
# refused <key> <value>: Hermes's own `hermes config set` refuses a key the server pins.
refused() {
  if in_agent 10000:10000 /opt/hermes/.venv/bin/hermes config set "$1" "$2" >/dev/null 2>&1; then
    fail "hermes config set $1 $2 succeeded, though the server pins it"
  fi
  echo "ok: hermes config set $1 $2 is refused (pinned)"
}
refused TELEGRAM_ALLOWED_USERS 999
refused platforms.telegram.extra.allow_from '["999"]'
refused security.redact_secrets false
py -c 'import sys; sys.path.insert(0, "/opt/hermes")
from hermes_cli.config import save_env_value
save_env_value("HERMES_DASHBOARD_OAUTH_CLIENT_ID", "check-client")' >/dev/null 2>&1 ||
  fail "save_env_value of HERMES_DASHBOARD_OAUTH_CLIENT_ID (Hermes's dashboard register) was refused"
echo "ok: save_env_value of HERMES_DASHBOARD_OAUTH_CLIENT_ID (dashboard register) succeeds"
out="$(py -I /opt/vps-apps/hermesctl.py harden 2>&1)" || fail "hermesctl.py harden failed: $out"
out="$(py -I /opt/vps-apps/hermesctl.py check 2>&1)" || fail "hermesctl.py check refused the clean hardened home: $out"
echo "ok: hermesctl.py harden, then check, pass on the clean home${out:+ (notes: $(tr '\n' ' ' <<<"$out"))}"

# --- What is in force -------------------------------------------------------------------------------
# judge <label> <probe output>: every pin in force, the allowed user in, a stranger and a bot out, the
# session-token sign-in off, the password sign-in the pinned one.
judge() {
  local got
  got="$(sed -n 's/^OUT //p' <<<"$2" | tail -n 1)"
  [ -n "$got" ] || fail "$1: the probe said nothing: $(tail -n 5 <<<"$2")"
  jq -e '.env == {"TELEGRAM_ALLOWED_USERS": "12345", "GATEWAY_ALLOW_ALL_USERS": "false",
      "TELEGRAM_ALLOW_ALL_USERS": "false", "TELEGRAM_ALLOW_BOTS": "none"}
    and .telegram == true and .allowed == true and .stranger == false and .stranger_group == false
    and .bot == false and (.session_token | startswith("skipped: "))
    and ((.session_token_env | not) or (.session_token | contains("session_token_auth.enabled is false")))
    and .basic == {"username": "admin", "verifies": true}' >/dev/null <<<"$got" ||
    fail "$1: not every pin holds: $got"
  echo "ok: $1: $(jq -c '{env, allowed, stranger, stranger_group, bot, session_token_env, session_token: (.session_token | .[0:70]), basic}' <<<"$got")"
}
judge "the clean home" "$(py -I /opt/vps-apps-check/probe.py 2>&1)"
for threat in env openv scalars secrets yaml; do
  in_agent 0:0 /opt/hermes/.venv/bin/python -I /opt/vps-apps-check/setup.py "$threat"
  case "$threat" in
    env) label="the agent's .env lets everyone in" ;;
    openv) label=".op.env lets everyone in" ;;
    scalars) label="config.yaml's top-level scalars let everyone in" ;;
    secrets) label="a secrets: command (override_existing) lets everyone in and sets a session token" ;;
    yaml) label="config.yaml allow-lists in three shapes" ;;
  esac
  judge "$label" "$(py -I /opt/vps-apps-check/probe.py 2>&1)"
done
in_agent 0:0 /opt/hermes/.venv/bin/python -I /opt/vps-apps-check/setup.py profile
judge "a profile with all of them" "$(py -I /opt/vps-apps-check/probe.py /opt/data/profiles/p1 2>&1)"
echo "check-hermes-managed: every pin holds"
