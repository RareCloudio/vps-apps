#!/usr/bin/env python3
"""hermesctl.py: the vps-apps side of Hermes Agent's settings, run inside the agent's container.

It is mounted read-only at /opt/vps-apps/hermesctl.py, beside rules.py, and run with the image's own
Python (/opt/hermes/.venv/bin/python -I), which has Hermes's code on its path. It changes settings
only through Hermes's own functions (hermes_cli.config: set_config_value, unset_config_value,
load_config, load_env, v1.0.8), so Hermes keeps its files the way it writes them itself: the
secrets in /opt/data/.env (0600), the rest in /opt/data/config.yaml.

Commands:
  start <args...>  The container's entrypoint, as root (PID 1). Runs "harden" then "check" as the
                   user hermes, then hands PID 1 to Hermes's own entrypoint with <args...> (exec).
                   When the check fails, Hermes never starts: the container exits 78 and Docker
                   tries again later. So the agent cannot run with a web UI, an API server, or a
                   door for users nobody allowed, whatever was changed over SSH.
  harden           The lock-down keys (LOCKDOWN) written into config.yaml where they differ.
  check            Exits 0 when the settings are safe to run, else 1 with the reasons on stderr.
  apply            One request from the server page (rules.py), as JSON on stdin, applied. Never
                   from argv: a secret on a command line shows in every process list. Prints one
                   line, "hermesctl: <message>", which the page shows.
  describe         The settings, without any secret, as JSON on stdout, for the page.

Every command but start runs as the user hermes (uid 10000), which owns /opt/data. Nothing here
prints a secret: whatever Hermes's own code prints while it loads or saves goes to /dev/null.
"""

import contextlib
import json
import os
import pwd
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rules  # noqa: E402

# Hermes's own entrypoint (Dockerfile, v1.0.8): it starts s6-overlay as PID 1, which runs the
# image's setup as root and then the gateway as the user hermes.
ENTRYPOINT = "/opt/hermes/docker/entrypoint-dispatch.sh"
HERMES_HOME = os.environ.get("HERMES_HOME", "/opt/data")
# The exit code when the settings are not safe: EX_CONFIG.
EX_CONFIG = 78
# Where Hermes keeps a custom provider's key: config.yaml holds ${HERMES_MODEL_API_KEY}, the .env
# the value (hermes_cli.config, v1.0.8).
CUSTOM_KEY_ENV = "HERMES_MODEL_API_KEY"

# The settings that keep the agent off the internet and stable, with the value each must have.
#   webapp.enabled            the web app on port 9120, whose password login upstream says is not for
#                             the public internet (website/docs/user-guide/features/webapp-auth.md)
#   platforms.api_server.enabled
#                             the OpenAI-compatible API server. The image turns it on by itself
#                             (docker/stage2-hook.sh writes an API_SERVER_KEY, and a key of 16
#                             characters enables it: gateway/config_env.py), on 127.0.0.1:8642 in the
#                             container. Only an explicit false in config.yaml keeps it off.
#   updates.check             Hermes looking for updates: rc update updates the image instead
#   plugins.auto_update_check_hours, plugins.auto_apply
#                             plugins updating themselves from the internet
#   security.allow_lazy_installs
#                             packages installed at start or on first use; the image already has the
#                             Telegram, Discord and Slack libraries
#   security.redact_secrets   API keys and tokens masked in logs and tool output (Hermes's default)
#   gateway.allow_all_users   everyone allowed when no allow-list is set (Hermes's default: false)
#   unauthorized_dm_behavior  "ignore": a stranger's message gets no answer, not even a pairing code
LOCKDOWN = (
    ("webapp.enabled", False),
    ("platforms.api_server.enabled", False),
    ("updates.check", False),
    ("plugins.auto_update_check_hours", 0),
    ("plugins.auto_apply", False),
    ("security.allow_lazy_installs", False),
    ("security.redact_secrets", True),
    ("gateway.allow_all_users", False),
    ("unauthorized_dm_behavior", "ignore"),
)
TRUTHY = ("1", "true", "yes", "on")
ALLOW_ALL = re.compile(r"[A-Z0-9_]*ALLOW_ALL_USERS")
ALLOW_LIST = re.compile(r"[A-Z0-9_]*_ALLOWED_(?:USERS|CHATS|ROLES)")
SHOWN_ID = re.compile(r"[A-Za-z0-9]{1,32}")


class Hermes:
    """Hermes's settings through its own code, as the user hermes."""

    def __init__(self):
        from hermes_cli import config

        self.c = config

    def raw(self):
        """config.yaml as written (no defaults under it), {} when there is none."""
        import yaml

        try:
            with open(os.path.join(HERMES_HOME, "config.yaml"), encoding="utf-8") as f:
                data = yaml.safe_load(f)
        except FileNotFoundError:
            return {}
        return data if isinstance(data, dict) else {}

    def merged(self):
        return self.c.load_config()

    def env(self):
        return dict(self.c.load_env())

    def set(self, key, value):
        self.c.set_config_value(key, value)

    def unset(self, key):
        self.c.unset_config_value(key)


def backend():
    return Hermes()


def get(tree, key):
    node = tree
    for part in key.split("."):
        if not isinstance(node, dict) or part not in node:
            return None
        node = node[part]
    return node


def text(value):
    """A value as set_config_value takes it."""
    if isinstance(value, bool):
        return "true" if value else "false"
    return str(value)


def quiet(fn, *args):
    """fn(*args) with whatever Hermes prints on stdout meanwhile sent nowhere."""
    with open(os.devnull, "w") as null, contextlib.redirect_stdout(null):
        return fn(*args)


def harden(b):
    """Each LOCKDOWN key written into config.yaml unless config.yaml already has that value."""
    raw = b.raw()
    for key, value in LOCKDOWN:
        current = get(raw, key)
        if type(current) is not type(value) or current != value:
            quiet(b.set, key, text(value))


def truthy(value):
    return value is True or (isinstance(value, str) and value.strip().lower() in TRUTHY)


def check(b, environ):
    """The reasons the agent must not start, [] when there is none. environ is the container's
    environment; Hermes's .env overrides it, as Hermes loads it (override=True)."""
    reasons = []
    raw, merged = b.raw(), b.merged()
    env = {k: v for k, v in environ.items() if isinstance(v, str)}
    env.update({k: v for k, v in b.env().items() if isinstance(v, str)})
    if get(raw, "platforms.api_server.enabled") is not False:
        reasons.append("the API server is not turned off (platforms.api_server.enabled: false in config.yaml)")
    if truthy(get(merged, "webapp.enabled")):
        reasons.append("the web app is turned on (webapp.enabled)")
    if truthy(get(merged, "gateway.allow_all_users")):
        reasons.append("everyone is allowed (gateway.allow_all_users)")
    if get(merged, "unauthorized_dm_behavior") != "ignore":
        reasons.append("strangers get an answer (unauthorized_dm_behavior is not ignore)")
    platforms = get(merged, "platforms")
    for name, conf in sorted((platforms if isinstance(platforms, dict) else {}).items()):
        if not isinstance(conf, dict):
            continue
        if conf.get("unauthorized_dm_behavior") not in (None, "ignore"):
            reasons.append(f"strangers get an answer on {name} (platforms.{name}.unauthorized_dm_behavior)")
        if conf.get("dm_policy") in ("pairing", "open"):
            reasons.append(f"strangers can start a chat on {name} (platforms.{name}.dm_policy)")
    for key in sorted(env):
        value = env[key]
        if ALLOW_ALL.fullmatch(key) and truthy(value):
            reasons.append(f"everyone is allowed ({key})")
        elif ALLOW_LIST.fullmatch(key) and "*" in [v.strip() for v in value.split(",")]:
            reasons.append(f"an allow-list lets everyone in ({key} has *)")
        elif key in ("HERMES_DASHBOARD", "API_SERVER_ENABLED") and truthy(value):
            reasons.append(f"{key} turns on a web service")
    return reasons


def key_set(b, env, provider):
    spec = rules.PROVIDERS[provider]
    if spec["key_env"]:
        return bool(env.get(spec["key_env"], "").strip())
    return bool(str(get(b.raw(), "model.api_key") or "").strip())


def page_provider(hermes_name):
    for name, spec in rules.PROVIDERS.items():
        if spec["hermes"] == hermes_name:
            return name
    return None


def apply(b, req):
    """(True, message) once the request is applied, else (False, message). The request is checked
    with rules.check first; a refused one changes nothing. The message never holds a secret."""
    req, err = rules.check(req)
    if err:
        return False, err
    env = b.env()
    section = req["section"]
    if section == "provider":
        name = req["provider"]
        spec = rules.PROVIDERS[name]
        current = page_provider(get(b.merged(), "model.provider"))
        if not req["api_key"]:
            if not key_set(b, env, name):
                return False, f"Paste your {spec['label']} API key: none is saved for it yet."
            # The saved custom key goes only to the address it was saved for.
            if name == "custom" and get(b.merged(), "model.base_url") != req["base_url"]:
                return False, "Paste the API key again: the address changed."
        if name != "custom":
            # The custom address and key go first, so Hermes never sends a named provider's
            # requests, or the custom key, to the custom address.
            raw = b.raw()
            for key in ("model.base_url", "model.api_key"):
                if get(raw, key) is not None and (key == "model.api_key" or current == "custom"):
                    quiet(b.unset, key)
            # Hermes keeps a custom key's value in its .env, under this name.
            if CUSTOM_KEY_ENV in env:
                quiet(b.unset, CUSTOM_KEY_ENV)
        quiet(b.set, "model.provider", spec["hermes"])
        quiet(b.set, "model.default", req["model"])
        if name == "custom":
            quiet(b.set, "model.base_url", req["base_url"])
            if req["api_key"]:
                quiet(b.set, "model.api_key", req["api_key"])
        elif req["api_key"]:
            quiet(b.set, spec["key_env"], req["api_key"])
        return True, f"The agent uses {req['model']} from {spec['label']}."
    if section in rules.PLATFORMS:
        names = rules.PLATFORM_ENV[section]
        fields = ("bot_token", "app_token") if section == "slack" else ("token",)
        for field, var in zip(fields, names["secrets"]):
            if not req[field] and not env.get(var, "").strip():
                return False, f"Paste the {rules.PLATFORM_LABELS[section]} token: none is saved yet."
        for field, var in zip(fields, names["secrets"]):
            if req[field]:
                quiet(b.set, var, req[field])
        quiet(b.set, names["users"], ",".join(req["allowed_users"]))
        return True, f"{rules.PLATFORM_LABELS[section]} is set up for {len(req['allowed_users'])} allowed user(s)."
    # remove
    platform = req["platform"]
    names = rules.PLATFORM_ENV[platform]
    for var in (*names["secrets"], names["users"]):
        if var in env:
            quiet(b.unset, var)
    return True, f"{rules.PLATFORM_LABELS[platform]} is turned off."


def describe(b):
    """The settings the page shows: the provider, the model, the custom address, which secrets are
    set (never their value) and each allow-list. Values that are not of the expected shape are
    left out, so the page has nothing to escape that Hermes did not write."""
    env, merged = b.env(), b.merged()
    name = page_provider(get(merged, "model.provider"))
    model = get(merged, "model.default")
    model = model if isinstance(model, str) and rules.MODEL.fullmatch(model) else ""
    base_url = get(merged, "model.base_url") if name == "custom" else ""
    base_url = base_url if isinstance(base_url, str) and rules.BASE_URL.fullmatch(base_url) else ""
    out = {"provider": {"name": name or ("other" if get(merged, "model.provider") else ""), "model": model,
                        "base_url": base_url, "key_set": bool(name) and key_set(b, env, name)},
           "platforms": {}}
    for platform in rules.PLATFORMS:
        names = rules.PLATFORM_ENV[platform]
        users = [u.strip() for u in env.get(names["users"], "").split(",")]
        entry = {}
        if platform == "slack":
            entry["bot_token_set"] = bool(env.get("SLACK_BOT_TOKEN", "").strip())
            entry["app_token_set"] = bool(env.get("SLACK_APP_TOKEN", "").strip())
        else:
            entry["token_set"] = bool(env.get(names["secrets"][0], "").strip())
        entry["allowed_users"] = [u for u in users if SHOWN_ID.fullmatch(u)][: rules.MAX_USERS * 5]
        out["platforms"][platform] = entry
    return out


def hermes_ids():
    pw = pwd.getpwnam("hermes")
    return pw.pw_uid, pw.pw_gid


def start(args):
    """PID 1: harden and check as hermes, then exec Hermes's entrypoint with args."""
    uid, gid = hermes_ids()
    env = dict(os.environ, HOME=HERMES_HOME, USER="hermes", LOGNAME="hermes")
    me = os.path.abspath(__file__)
    for step in ("harden", "check"):
        r = subprocess.run([sys.executable, "-I", me, step], user=uid, group=gid, extra_groups=[], env=env,
                           stdin=subprocess.DEVNULL)
        if r.returncode != 0:
            print(f"vps-apps: Hermes Agent does not start: the {step} step failed. Fix the settings above "
                  "(rc hermes setup), then run rc restart.", file=sys.stderr)
            return EX_CONFIG
    os.execv(ENTRYPOINT, [ENTRYPOINT, *args])
    return 1


def main(argv):
    cmd = argv[0] if argv else ""
    if cmd == "start":
        return start(argv[1:])
    if cmd == "harden":
        quiet(harden, backend())
        return 0
    if cmd == "check":
        reasons = quiet(check, backend(), dict(os.environ))
        for r in reasons:
            print(f"vps-apps: refusing to start Hermes Agent: {r}", file=sys.stderr)
        return 1 if reasons else 0
    if cmd == "apply":
        data = sys.stdin.read(rules.MAX_REQUEST + 1)
        try:
            req = json.loads(data) if len(data) <= rules.MAX_REQUEST else None
        except ValueError:
            req = None
        if not isinstance(req, dict):
            print(f"hermesctl: {rules.MESSAGES['request']}")
            return 2
        ok, msg = quiet(apply, backend(), req)
        # The one line the root unit shows on the page (app.sh, hermes_message).
        print(f"hermesctl: {msg}")
        return 0 if ok else 1
    if cmd == "describe":
        settings = quiet(describe, backend())
        print(json.dumps(settings, sort_keys=True))
        return 0
    print("usage: hermesctl.py start <args...> | harden | check | apply | describe", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
