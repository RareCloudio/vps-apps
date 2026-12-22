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
                   When the check fails, Hermes never starts: the reasons go to the log and to
                   GUARD_FILE, it waits REFUSED_WAIT seconds, and the container exits 78 for Docker
                   to try again. So the agent cannot run with a web UI, an API server, or a door
                   for users nobody allowed, whatever was changed over SSH. GUARD_FILE, on a tmpfs
                   that starts empty with every start of the container and that only root can write,
                   says "checking", "passed" or "refused" and the reasons: rc restart, rc status and
                   the root unit read it (app.sh, hermes_guard_state).
  harden           The lock-down keys (LOCKDOWN) written into config.yaml where they differ.
  check            Exits 0 when the settings are safe to run, else 1 with the reasons on stderr. Two
                   layers: config.yaml and the .env as written, under every spelling Hermes reads
                   (raw_reasons, env_reasons), then the settings as Hermes's own gateway loader
                   resolves them (Hermes.resolved, resolved_reasons). Each profile under
                   /opt/data/profiles is checked the same way, in a process of its own.
  apply            One request from the server page (rules.py), as JSON on stdin, applied. Never
                   from argv: a secret on a command line shows in every process list. Prints one
                   line, "hermesctl: <message>", which the page shows.
  describe         The settings, without any secret, as JSON on stdout, for the page and rc status,
                   with whether the running gateway connected each chat platform set up
                   (connections; never Hermes's own message, which can quote part of a token).

Every command but start runs as the user hermes (uid 10000), which owns /opt/data. Nothing here
prints a secret: whatever Hermes's own code prints while it loads or saves goes to /dev/null.
"""

import contextlib
import json
import os
import pwd
import re
import signal
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rules  # noqa: E402

# Hermes's own entrypoint (Dockerfile, v1.0.8): it starts s6-overlay as PID 1, which runs the
# image's setup as root and then the gateway as the user hermes.
ENTRYPOINT = "/opt/hermes/docker/entrypoint-dispatch.sh"
HERMES_HOME = os.environ.get("HERMES_HOME", "/opt/data")
# The exit code when the settings are not safe: EX_CONFIG.
EX_CONFIG = 78
# The start guard's state, on a tmpfs of the container's own (compose.yml): "checking", "passed", or
# "refused" and one reason a line.
GUARD_FILE = "/opt/vps-apps-state/guard"
# How long a refused start waits before the container exits 78 and Docker starts it again: the check
# takes about 15 s of CPU, so one after another would keep a small server busy for nothing, and a
# setting fixed by hand is still picked up within this wait without anyone running rc restart.
REFUSED_WAIT = 300
# The reasons kept in GUARD_FILE: at most this many, each at most REASON_LEN characters.
MAX_REASONS = 20
REASON_LEN = 500
# The gateway's own record of its state, platforms included (gateway/status.py, v1.0.8).
GATEWAY_STATE = "gateway_state.json"
# A time as Hermes writes it, to the second.
STAMP = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d")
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
#   gateway.allow_all_users, allow_all_users
#                             everyone allowed when no allow-list is set (Hermes's default: false).
#                             The top-level key wins over gateway's (gateway/config_loader.py,
#                             bridge_core_env_settings), so both are written.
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
    ("allow_all_users", False),
    ("unauthorized_dm_behavior", "ignore"),
)
TRUTHY = ("1", "true", "yes", "on")
ALLOW_ALL = re.compile(r"[A-Z0-9_]*ALLOW_ALL_USERS")
ALLOW_LIST = re.compile(r"[A-Z0-9_]*_ALLOWED_(?:USERS|CHATS|ROLES)")
ALLOW_BOTS = re.compile(r"[A-Z0-9_]*_ALLOW_BOTS")
DM_POLICY = re.compile(r"[A-Z0-9_]*_DM_POLICY")
GROUP_POLICY = re.compile(r"[A-Z0-9_]*_GROUP_POLICY")
DM_BEHAVIOR = re.compile(r"[A-Z0-9_]*UNAUTHORIZED_DM_BEHAVIOR")
WEB_SERVICE = re.compile(r"HERMES_DASHBOARD|[A-Z0-9_]*(?:API_SERVER|WEBHOOK)_ENABLED")
SHOWN_ID = re.compile(r"[A-Za-z0-9]{1,32}")
# The platforms Hermes knows (gateway/config.py, Platform, v1.0.8): each may also have a block of its
# own at the top of config.yaml.
HERMES_PLATFORMS = ("local", "telegram", "discord", "whatsapp", "whatsapp_cloud", "slack", "signal", "mattermost",
                    "matrix", "email", "sms", "api_server", "webhook", "msgraph_webhook", "bluebubbles", "relay")
# The platforms that take requests over HTTP: none may be on. Nothing of the container is published,
# and a webhook platform's requests are authorized without an allow-list (gateway/authz_mixin.py).
WEB_DOORS = ("api_server", "webhook", "msgraph_webhook")
# The platforms whose users are authorized upstream, so Hermes checks no allow-list for them
# (authorization_is_upstream: the relay, gateway/relay/adapter.py, and A2A, plugins/platforms/a2a).
UPSTREAM_AUTHZ = ("relay", "a2a")
# The policies that let strangers in: a DM or group policy of open, or pairing (a code to ask for).
OPEN_POLICIES = ("open", "pairing")
# The allow_bots values that let no other bot in (none|mentions|all, Discord, Slack, Mattermost).
NO_BOTS = ("", "none", "false", "0", "no", "off")
# The settings in a platform block that decide who gets in (gateway/authz_mixin.py).
POLICY_KEYS = ("unauthorized_dm_behavior", "dm_policy", "group_policy", "allow_all_users", "allow_bots",
               "allow_from", "group_allow_from", "allowed_users", "group_allowed_chats")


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

    def resolved(self):
        """The settings as Hermes's gateway resolves them when it starts: its .env loaded into the
        environment (as Hermes does, override=True), then gateway.config.load_gateway_config, which
        merges every spelling (platforms.<p>, its extra, gateway.platforms.<p>, a top-level <p> block,
        the top-level allow_all_users) and bridges some of them into the environment. Returns the
        environment after the load and, for each platform, whether it is on, its unauthorized DM
        behaviour as Hermes resolves it, and its POLICY_KEYS. Raises when Hermes cannot load them."""
        for key, value in self.env().items():
            if isinstance(value, str):
                os.environ[key] = value
        from gateway.authz_mixin import _registry_entry
        from gateway.config import load_gateway_config

        cfg = load_gateway_config(strict=True)
        platforms = {}
        for platform, conf in cfg.platforms.items():
            extra = conf.extra if isinstance(conf.extra, dict) else {}
            entry = {k: extra[k] for k in POLICY_KEYS if k in extra}
            entry["enabled"] = bool(conf.enabled)
            entry["unauthorized_dm_behavior"] = cfg.get_unauthorized_dm_behavior(platform)
            # A plugin platform registered trusted_inbound skips allow-lists and pairing; upstream asks
            # its registry entry the same way (gateway/authz_mixin.py, _registry_entry).
            entry["trusted_inbound"] = getattr(_registry_entry(platform), "trusted_inbound", False) is True
            platforms[str(getattr(platform, "value", platform))] = entry
        from gateway.relay import relay_url

        return {"env": {k: v for k, v in os.environ.items() if isinstance(v, str)}, "platforms": platforms,
                "relay_url": bool(relay_url())}

    def profile_reasons(self):
        """[(profile, reasons)] for each profile under <home>/profiles whose own check fails, each
        checked by this file in a process of its own with that profile as its home (Hermes's gateway
        serves every profile; gateway/config.py, multiplex_profiles)."""
        if os.environ.get("VPS_APPS_PROFILE"):
            return []
        root = os.path.join(HERMES_HOME, "profiles")
        try:
            names = sorted(os.listdir(root))
        except FileNotFoundError:
            return []
        except OSError:
            return [("(all)", [f"the profiles in {root} cannot be read"])]
        out = []
        for name in names:
            path = os.path.join(root, name)
            if name.startswith(".") or not os.path.isdir(path):
                continue
            env = dict(os.environ, HERMES_HOME=path, VPS_APPS_PROFILE=name)
            r = subprocess.run([sys.executable, "-I", os.path.abspath(__file__), "check"], env=env,
                               stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
            if r.returncode != 0:
                lines = [line.split(REFUSING, 1)[1] for line in r.stderr.splitlines() if REFUSING in line]
                out.append((name, lines or ["its settings could not be checked"]))
        return out

    def gateway_state(self):
        """gateway_state.json as the gateway wrote it, None when it cannot be read."""
        try:
            with open(os.path.join(HERMES_HOME, GATEWAY_STATE), encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError):
            return None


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
    return value is True or value == 1 or (isinstance(value, str) and value.strip().lower() in TRUTHY)


def word(value):
    return str(value).strip().lower() if value is not None else ""


def allow_set(value):
    """An allow-list as Hermes parses it (gateway/authz_mixin.py, _coerce_allow_set): a YAML list, a
    JSON list in a string, or text separated by commas."""
    if isinstance(value, str) and value.strip().startswith("["):
        try:
            value = json.loads(value)
        except ValueError:
            pass
    if isinstance(value, (list, tuple, set)):
        return {str(v).strip() for v in value}
    return {v.strip() for v in str(value).split(",")} if value is not None else set()


# The text before each reason on stderr; a profile's check is read back by it.
REFUSING = "vps-apps: refusing to start Hermes Agent: "


def block_reasons(where, conf):
    """The reasons a platform block (as written, or as Hermes resolved it) lets someone in that
    nobody allowed, or answers strangers."""
    reasons = []
    dm = conf.get("unauthorized_dm_behavior")
    if dm is not None and word(dm) != "ignore":
        reasons.append(f"strangers get an answer ({where}: unauthorized_dm_behavior is {word(dm)})")
    if word(conf.get("dm_policy")) in ("open", "pairing"):
        reasons.append(f"strangers can start a chat ({where}: dm_policy is {word(conf.get('dm_policy'))}); "
                       "set it to allowlist, with the allowed users in allow_from, or turn the platform off")
    if word(conf.get("group_policy")) in OPEN_POLICIES:
        reasons.append(f"anyone in a group can use the agent ({where}: group_policy is {word(conf.get('group_policy'))}); "
                       "set it to allowlist, with the allowed users in group_allow_from, or turn the platform off")
    if truthy(conf.get("allow_all_users")):
        reasons.append(f"everyone is allowed ({where}: allow_all_users)")
    if "allow_bots" in conf and word(conf.get("allow_bots")) not in NO_BOTS:
        reasons.append(f"other bots are let in ({where}: allow_bots is {word(conf.get('allow_bots'))})")
    for key in ("allow_from", "group_allow_from", "allowed_users", "group_allowed_chats"):
        if "*" in allow_set(conf.get(key)):
            reasons.append(f"an allow-list lets everyone in ({where}: {key} has *)")
    return reasons


def platform_blocks(raw):
    """(where, block) for every place config.yaml may hold a platform's settings: platforms.<p> and
    gateway.platforms.<p> (any name), the top-level <p> blocks (the names Hermes knows), and the extra
    inside each."""
    blocks = []
    for section in ("platforms", "gateway.platforms"):
        entries = get(raw, section)
        for name, conf in sorted((entries if isinstance(entries, dict) else {}).items(), key=lambda kv: str(kv[0])):
            if isinstance(conf, dict):
                blocks.append((f"{section}.{name}", str(name), conf))
    for name in HERMES_PLATFORMS:
        if isinstance(raw.get(name), dict):
            blocks.append((name, name, raw[name]))
    out = []
    for where, name, conf in blocks:
        out.append((where, name, conf))
        if isinstance(conf.get("extra"), dict):
            out.append((f"{where}.extra", name, conf["extra"]))
    return out


def raw_reasons(raw, merged):
    """config.yaml as written, under every spelling Hermes reads."""
    reasons = []
    if get(raw, "platforms.api_server.enabled") is not False:
        reasons.append("the API server is not turned off (platforms.api_server.enabled: false in config.yaml)")
    if truthy(get(merged, "webapp.enabled")):
        reasons.append("the web app is turned on (webapp.enabled)")
    for key in ("allow_all_users", "gateway.allow_all_users"):
        if truthy(get(merged, key)):
            reasons.append(f"everyone is allowed ({key})")
    if word(get(merged, "unauthorized_dm_behavior")) != "ignore":
        reasons.append("strangers get an answer (unauthorized_dm_behavior is not ignore)")
    if str(get(merged, "gateway.relay_url") or "").strip():
        reasons.append("the gateway relay is set (gateway.relay_url): its users are let in without an allow-list")
    for where, name, conf in platform_blocks(raw):
        if name in WEB_DOORS and truthy(conf.get("enabled")):
            reasons.append(f"a web service is turned on ({where}.enabled)")
        if name in UPSTREAM_AUTHZ and truthy(conf.get("enabled")):
            reasons.append(f"{name} is turned on ({where}.enabled): its users are let in without an allow-list")
        reasons += block_reasons(where, conf)
    return reasons


def env_reasons(env, where=""):
    """The environment Hermes runs with (the container's, then its .env over it)."""
    reasons = []
    for key in sorted(env):
        value = env[key]
        if ALLOW_ALL.fullmatch(key) and truthy(value):
            reasons.append(f"everyone is allowed ({key}{where})")
        elif ALLOW_LIST.fullmatch(key) and "*" in allow_set(value):
            reasons.append(f"an allow-list lets everyone in ({key} has *{where})")
        elif ALLOW_BOTS.fullmatch(key) and word(value) not in NO_BOTS:
            reasons.append(f"other bots are let in ({key}{where})")
        elif DM_POLICY.fullmatch(key) and word(value) in ("open", "pairing"):
            reasons.append(f"strangers can start a chat ({key}{where})")
        elif GROUP_POLICY.fullmatch(key) and word(value) in OPEN_POLICIES:
            reasons.append(f"anyone in a group can use the agent ({key}{where})")
        elif DM_BEHAVIOR.fullmatch(key) and word(value) not in ("", "ignore"):
            reasons.append(f"strangers get an answer ({key}{where})")
        elif WEB_SERVICE.fullmatch(key) and truthy(value):
            reasons.append(f"{key} turns on a web service{where}")
        elif key == "GATEWAY_RELAY_URL" and value.strip():
            reasons.append(f"the gateway relay is set (GATEWAY_RELAY_URL{where}): its users are let in without an allow-list")
    return reasons


def adapter_policies(name, conf, env):
    """(dm_policy, group_policy) as a platform's own adapter resolves them, for the platforms that
    gate chats themselves (v1.0.8), None for every other platform. config.yaml's extra comes first.
    WhatsApp (plugins/platforms/whatsapp/adapter.py): WHATSAPP_DM_POLICY, else pairing;
    WHATSAPP_GROUP_POLICY, else pairing. WhatsApp Cloud (plugins/platforms/whatsapp_cloud/adapter.py):
    WHATSAPP_CLOUD_DM_POLICY, then WHATSAPP_DM_POLICY, else allowlist with an allow_from and open
    without one; WHATSAPP_CLOUD_GROUP_POLICY, then WHATSAPP_GROUP_POLICY, else open."""
    dm, group = word(conf.get("dm_policy")), word(conf.get("group_policy"))
    if name == "whatsapp":
        return (dm or word(env.get("WHATSAPP_DM_POLICY")) or "pairing",
                group or word(env.get("WHATSAPP_GROUP_POLICY")) or "pairing")
    if name == "whatsapp_cloud":
        return (dm or word(env.get("WHATSAPP_CLOUD_DM_POLICY")) or word(env.get("WHATSAPP_DM_POLICY"))
                or ("allowlist" if allow_set(conf.get("allow_from")) - {""} else "open"),
                group or word(env.get("WHATSAPP_CLOUD_GROUP_POLICY")) or word(env.get("WHATSAPP_GROUP_POLICY")) or "open")
    return None


def resolved_reasons(resolved):
    """The settings as Hermes's gateway loader resolved them: what it will really do."""
    where = " as Hermes reads its settings"
    env = resolved.get("env") or {}
    reasons = env_reasons(env, where)
    if resolved.get("relay_url"):
        reasons.append(f"the gateway relay is set{where}: its users are let in without an allow-list")
    for name, conf in sorted((resolved.get("platforms") or {}).items()):
        if not isinstance(conf, dict) or not conf.get("enabled"):
            continue
        if name in WEB_DOORS:
            reasons.append(f"a web service is turned on ({name}{where})")
            continue
        if name in UPSTREAM_AUTHZ or conf.get("trusted_inbound"):
            reasons.append(f"{name} is turned on{where}, and its users are let in without an allow-list; turn {name} off")
            continue
        if name == "local":
            continue
        reasons += block_reasons(f"{name}{where}", conf)
        policies = adapter_policies(name, conf, env)
        if policies and (policies[0] in OPEN_POLICIES or policies[1] in OPEN_POLICIES):
            reasons.append(f"strangers can reach the agent on {name} ({name}{where}: dm_policy is {policies[0]} and "
                           f"group_policy is {policies[1]}, {name}'s own defaults where none is set); set "
                           f"platforms.{name}.extra.dm_policy and platforms.{name}.extra.group_policy to allowlist (or "
                           f"disabled), with the allowed users in platforms.{name}.extra.allow_from and "
                           f"platforms.{name}.extra.group_allow_from, or turn {name} off")
    return reasons


def check(b, environ):
    """The reasons the agent must not start, [] when there is none. environ is the container's
    environment; Hermes's .env overrides it, as Hermes loads it (override=True). The settings as
    written are checked first, then as Hermes's own loader resolves them, then every profile."""
    env = {k: v for k, v in environ.items() if isinstance(v, str)}
    env.update({k: v for k, v in b.env().items() if isinstance(v, str)})
    try:
        reasons = raw_reasons(b.raw(), b.merged())
    except (Exception, SystemExit) as e:  # noqa: BLE001 - a file Hermes would run on defaults
        reasons = [f"config.yaml cannot be read ({type(e).__name__}); Hermes would run on its defaults"]
    reasons += env_reasons(env)
    try:
        reasons += resolved_reasons(b.resolved())
    except (Exception, SystemExit) as e:  # noqa: BLE001 - any failure to load is a refusal
        reasons.append(f"Hermes could not load its gateway settings, so they could not be checked ({type(e).__name__})")
    for name, found in b.profile_reasons():
        reasons += [f"in the profile {name}: {r}" for r in found]
    out = []
    for r in reasons:
        if r not in out:
            out.append(r)
    return out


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
    with rules.check first; a refused one changes nothing. When Hermes's own code fails between two
    writes (it may exit on a value it refuses), the message says the settings may be partly applied.
    The message never holds a secret."""
    req, err = rules.check(req)
    if err:
        return False, err
    try:
        return apply_checked(b, req)
    except (Exception, SystemExit):  # noqa: BLE001 - whatever stopped it, say what it means
        return False, rules.MESSAGES["partial"]


def apply_checked(b, req):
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
    gateway = b.gateway_state()
    out["connections"] = {p: connection(gateway, p) for p, e in out["platforms"].items()
                          if e.get("token_set") or e.get("bot_token_set")}
    return out


def connection(gateway, platform):
    """Whether the running gateway connected the platform: {"state", "reason", "at"}. state is
    connected, failed, retrying or connecting (nothing from this gateway yet); reason is token (the
    token was refused), missing (a token it needs is not saved), other, or empty; at is when the
    gateway wrote it, to the second. The record is merged across the gateway's lives, so only an entry
    the gateway that runs now wrote counts. Hermes's own message is never read: it can quote part of
    a token."""
    none = {"state": "connecting", "reason": "", "at": ""}
    if not isinstance(gateway, dict) or not isinstance(gateway.get("platforms"), dict):
        return none
    entry = gateway["platforms"].get(platform)
    start = gateway.get("start_time")
    if not isinstance(entry, dict) or start is None or entry.get("writer_start_time") != start:
        return none
    at = entry.get("updated_at")
    at = at[:19] if isinstance(at, str) and STAMP.match(at) else ""
    state, code = entry.get("state"), entry.get("error_code")
    code = code if isinstance(code, str) else ""
    if code.endswith("_auth_error"):
        reason = "token"
    elif code.startswith("missing_"):
        reason = "missing"
    else:
        reason = "other"
    if state == "connected":
        return {"state": "connected", "reason": "", "at": at}
    if state == "retrying":
        return {"state": "retrying", "reason": reason, "at": at}
    if state in ("fatal", "disabled", "paused"):
        return {"state": "failed", "reason": reason, "at": at}
    return none


def hermes_ids():
    pw = pwd.getpwnam("hermes")
    return pw.pw_uid, pw.pw_gid


def guard(state, reasons=()):
    """GUARD_FILE replaced whole: the state, then each reason on a line of its own, printable. Best
    effort: a container made before its tmpfs existed still starts (rc update recreates it)."""
    lines = [state] + ["".join(c for c in r if c.isprintable())[:REASON_LEN] for r in reasons][:MAX_REASONS]
    tmp = GUARD_FILE + ".tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")
        os.chmod(tmp, 0o644)
        os.replace(tmp, GUARD_FILE)
    except OSError:
        pass


def refused(_sig, _frame):
    """SIGTERM while a refused start waits: docker stop does not wait out the pause."""
    raise SystemExit(EX_CONFIG)


def start(args):
    """PID 1: harden and check as hermes, then exec Hermes's entrypoint with args."""
    uid, gid = hermes_ids()
    env = dict(os.environ, HOME=HERMES_HOME, USER="hermes", LOGNAME="hermes")
    me = os.path.abspath(__file__)
    guard("checking")
    for step in ("harden", "check"):
        r = subprocess.run([sys.executable, "-I", me, step], user=uid, group=gid, extra_groups=[], env=env,
                           stdin=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, errors="replace")
        sys.stderr.write(r.stderr or "")
        if r.returncode != 0:
            if step == "harden":
                reasons = ["the lock-down settings could not be written into config.yaml"]
            else:
                reasons = [line.split(REFUSING, 1)[1] for line in (r.stderr or "").splitlines() if REFUSING in line]
            guard("refused", reasons or ["the settings could not be checked"])
            print(f"vps-apps: Hermes Agent does not start: the {step} step failed. Fix the settings above "
                  "(rc hermes setup, or the server page); it tries again in a few minutes, or run rc restart.",
                  file=sys.stderr, flush=True)
            signal.signal(signal.SIGTERM, refused)
            time.sleep(REFUSED_WAIT)
            return EX_CONFIG
    guard("passed")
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
            print(f"{REFUSING}{r}", file=sys.stderr)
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
