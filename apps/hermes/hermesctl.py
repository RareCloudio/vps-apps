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
                   to try again. So the agent cannot run with its Webapp open to anyone but the
                   way this server serves it (webapp_reasons), an API server beyond loopback, or a
                   door for users nobody allowed, whatever was changed over SSH. GUARD_FILE, on a tmpfs
                   that starts empty with every start of the container and that only root can write,
                   says "checking", "passed" or "refused" and the reasons: rc restart, rc status and
                   the root unit read it (app.sh, hermes_guard_state).
  harden           The API server's off switch while nothing is set and the Webapp's settings for the
                   server's mode (webapp_target), written into config.yaml where they differ; every
                   file of the pairing store removed (clear_pairing), in the home and in each profile
                   (harden_profiles). The lock-down keys (LOCKDOWN) are the managed config.yaml's,
                   which root writes (app.sh), so harden writes none of them.
  check            Exits 0 when the settings are safe to run, else 78 (EX_CONFIG) with the reasons on
                   stderr, so a caller tells a refusal from a check that could not run. Two
                   layers: config.yaml and the .env as written, under every spelling Hermes reads
                   (raw_reasons, env_reasons), then the settings as Hermes's own gateway loader
                   resolves them (Hermes.resolved, resolved_reasons). Each profile under
                   /opt/data/profiles is checked the same way, in a process of its own. A file it
                   reads that is not a regular file (a FIFO, a device), a link at config.yaml, a
                   profile or a profiles folder that is a link is refused before any of it is read,
                   or any of Hermes's code loaded (file_reasons). Every command but start stops
                   itself after its time (time_limit); for check that is a refusal.
  precheck         As the next start: harden, then the check, in this home and (each in a process
                   of its own) in every profile, the lock-down keys left out of the check; a harden
                   that failed is a refusal with its reason (78), as the start would refuse it, and
                   only a name of Hermes's code that does not resolve is 70 (unchecked), and a fault of
                   the moment (time, disk, memory: transient) is 75, try again. For the update's
                   pre-flight and the page's check before a restart (app.sh), so a lock-down key
                   changed over SSH, which that start writes back, never refuses a release or a
                   change.
  watch            The check for rc hermes watch, once the start guard passed, as JSON on stdout:
                   the reasons, the Webapp's mode and, when it passes, the fingerprint below; 70 or
                   75 with "unchecked" when it could not run, as precheck.
  fingerprint      The start guard's state and the SHA-256 of what the check reads (fingerprint),
                   as JSON, without Hermes's code: the watch's routine run (app.sh, hermes_watch).
  webapp-ready     Exits 0 when the Webapp answers at its address (webapp_ready), else 1: the page
                   says done once a visitor gets the Webapp (app.sh, hermes_webapp_note).
  apply            One request from the server page (rules.py), as JSON on stdin, applied. Never
                   from argv: a secret on a command line shows in every process list. Prints one
                   line, "hermesctl: <message>", which the page shows.
  names            The access names Hermes's own registry declares (Hermes.access_names), one a line,
                   then each platform it knows as "platform:<name>" (Hermes.platform_names): root
                   pins the ones it takes (app.sh, hermes_managed_write). Never a value.
  describe         The settings, without any secret, as JSON on stdout, for the page and rc status,
                   with whether the running gateway connected each chat platform set up
                   (connections; never Hermes's own message, which can quote part of a token).
  model-save       The agent's AI provider as it is now (config.yaml's model block and the auth
  model-restore    store's active provider) kept in MODEL_SNAPSHOT, then put back as it was: a Nous
                   Portal sign-in for the Webapp ("hermes auth add nous") may switch the agent to
                   Nous Portal's models, and the Webapp's sign-in must not change who answers the
                   chat platforms (app.sh, hermes_nous_signin). model-restore prints
                   "hermesctl: restored <what>" when it changed something, and drops the snapshot.

Every command but start runs as the user hermes (uid 10000), which owns /opt/data. Nothing here
prints a secret: whatever Hermes's own code prints while it loads or saves goes to /dev/null.
"""

import contextlib
import errno
import hashlib
import importlib
import io
import json
import os
import pathlib
import pwd
import re
import signal
import stat
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rules  # noqa: E402

# Hermes's own entrypoint (Dockerfile, v1.0.8): it starts s6-overlay as PID 1, which runs the
# image's setup as root and then the gateway as the user hermes.
ENTRYPOINT = "/opt/hermes/docker/entrypoint-dispatch.sh"
HERMES_HOME = os.environ.get("HERMES_HOME", "/opt/data")
# The exit code when the settings are not safe: EX_CONFIG.
EX_CONFIG = 78
# The exit code when the settings could not be checked at all: EX_SOFTWARE. Hermes's own code is not
# what this file knows (a name it imports moved or went), so a refusal would say nothing about the
# customer's settings. The start guard still does not start Hermes, but its first reason then begins
# with UNCHECKED, and rc update and rc hermes update go back to the image before without holding it
# against the release: they try it again later (app.sh, app_update_config, hermes_restart_agent).
EX_SOFTWARE = 70
# The exit code when the settings could not be checked this time, for a reason that says nothing of
# them and may be gone at the next try: EX_TEMPFAIL. A full disk, an I/O error, no memory (transient),
# a check that took too long, a profile not checked in its time. Only the precheck and the watch say
# it (CHECK_LATER): the update tries the release again, the page asks to send the form again, and the
# watch takes the Webapp off the internet without restarting the agent (app.sh). The start's check
# refuses then, as before: it tries again by itself.
EX_TEMPFAIL = 75
# How long one run of this file may take, in seconds (VPS_APPS_CHECK_TIMEOUT overrides it), and
# PROFILE_TIMEOUT more for each profile, which is checked in a process of its own; never more than
# CHECK_TIMEOUT_MAX, under the watch unit's 15 minutes (time_limit). An alarm stops it then. docker
# exec does not pass a kill on to the process it started, so a check held by something that never
# answers outlived the watch's unit (live test 3); this bound is the process's own. The alarm fires
# again every ALARM_AGAIN seconds, in case an except of Hermes's code swallowed it, and the third time
# the process says its outcome and ends at once (main).
CHECK_TIMEOUT = 300
CHECK_TIMEOUT_MAX = 780
PROFILE_TIMEOUT = 120
# A profile's process is killed this many seconds after its own bound, if it did not stop itself.
PROFILE_KILL_AFTER = 10
ALARM_AGAIN = 5
# Set by "precheck" and "watch" for their whole run, their profiles' included: a fault of the moment
# (transient) ends the run with EX_TEMPFAIL instead of becoming a refusal.
CHECK_LATER = "VPS_APPS_CHECK_LATER"
LATER = "the settings could not be checked this time"
# This file's own settings, from the environment it was started with. Hermes's loaders copy the
# agent's .env into os.environ (Hermes.resolved, and load_env with override=True), and the agent
# writes its .env, so they are read once when main starts, before any of Hermes's code runs, and
# kept here (flag), never read from os.environ afterwards; the flags a run sets go here too, and
# each profile's process gets them from its parent explicitly (profile_env).
FLAG_KEYS = ("VPS_APPS_PROFILE", "VPS_APPS_BEFORE_HARDEN", CHECK_LATER, "VPS_APPS_CHECK_TIMEOUT")
_START = None
_FLAGS = {}


def start_env():
    """The environment as main found it (os.environ when main is not running: a test's own call)."""
    return dict(os.environ if _START is None else _START)


def flag(name):
    """One of FLAG_KEYS: set by this run, else as main found it."""
    if name in _FLAGS:
        return _FLAGS[name]
    return (os.environ if _START is None else _START).get(name)
# The errors that say nothing of the settings: the disk, the memory, the process table, a device.
TRANSIENT_ERRNOS = frozenset({errno.ENOSPC, errno.EDQUOT, errno.EIO, errno.ENOMEM, errno.EMFILE, errno.ENFILE,
                              errno.EAGAIN, errno.EBUSY, errno.ETIMEDOUT})
# Set by "precheck" for its whole run, its profiles' included: the check as the next start sees it,
# after harden wrote the lock-down keys back (lockdown_reasons is left out).
BEFORE_HARDEN = "VPS_APPS_BEFORE_HARDEN"
# The environment as the container started this process, before Hermes's code changed it: reading
# the home's config.yaml bridges its security.redact_secrets into HERMES_REDACT_SECRETS (v1.0.8,
# hermes_cli/cli_config_load.py). A profile's check gets that key from here (Hermes.profile_reasons),
# since a profile the gateway serves follows its own (agent/redact.py, _redact_enabled); the home's
# own value is the home's check's to judge.
START_ENV = dict(os.environ)
BRIDGED_ENV = ("HERMES_REDACT_SECRETS",)
UNCHECKED = "the settings could not be checked"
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
# model-save's snapshot of the agent's AI provider, in its data volume, the user hermes's only.
MODEL_SNAPSHOT = os.path.join(HERMES_HOME, ".vps-apps-model.json")
# The AI provider a Nous Portal sign-in sets, in config.yaml's model block and as the auth store's
# active provider (hermes_cli/auth.py, _update_config_for_provider, v1.0.8).
NOUS_PROVIDER = "nous"
# The gateway's own record of its state, platforms included (gateway/status.py, v1.0.8).
GATEWAY_STATE = "gateway_state.json"
# A time as Hermes writes it, to the second.
STAMP = re.compile(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d")
# Where Hermes keeps a custom provider's key: config.yaml holds ${HERMES_MODEL_API_KEY}, the .env
# the value (hermes_cli.config, v1.0.8).
CUSTOM_KEY_ENV = "HERMES_MODEL_API_KEY"

# The settings that keep the agent stable and its doors closed, with the value each must have: the
# managed config.yaml pins them (MANAGED_CONFIG), and the check reads them as Hermes merges them.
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
# HERMES_DASHBOARD starts the image's own dashboard (port 9119) beside the gateway; the webhook
# platforms take requests authorized without an allow-list.
WEB_SERVICE = re.compile(r"HERMES_DASHBOARD|[A-Z0-9_]*WEBHOOK_ENABLED")
SHOWN_ID = re.compile(r"[A-Za-z0-9]{1,32}")
# The platforms Hermes knows (gateway/config.py, Platform, v1.0.8): each may also have a block of its
# own at the top of config.yaml.
HERMES_PLATFORMS = ("local", "telegram", "discord", "whatsapp", "whatsapp_cloud", "slack", "signal", "mattermost",
                    "matrix", "email", "sms", "api_server", "webhook", "msgraph_webhook", "bluebubbles", "relay")
# The platforms that take requests over HTTP and may not be on: a webhook platform's requests are
# authorized without an allow-list (gateway/authz_mixin.py). The API server (api_server) may be, on
# loopback with a key of API_KEY_MIN characters (api_server_reasons).
WEB_DOORS = ("webhook", "msgraph_webhook")
# The API server (8642): the image turns it on by itself (docker/stage2-hook.sh writes a random
# API_SERVER_KEY of 64 hex characters, and a usable key enables it: gateway/config_env.py), on
# 127.0.0.1 in the container, where nothing outside the container reaches it. harden writes
# platforms.api_server.enabled: false while nothing is set; a customer who turns it on over SSH keeps
# it on loopback (extra.host or API_SERVER_HOST), with a key of at least this many characters.
API_KEY_MIN = 32
LOOPBACK = re.compile(r"127(?:\.[0-9]{1,3}){3}|localhost|::1|\[::1\]")

# The server's pinned settings (the managed layer, review rounds 14 and 15): a managed .env and a
# managed config.yaml that root writes on the host (/opt/vps-apps-data/hermes/managed, app.sh
# hermes_managed_write) from values it decides itself, never from this file's output, and compose.yml
# mounts read-only at MANAGED_DIR, named by HERMES_MANAGED_DIR in the container's environment. Hermes
# reads the .env last (hermes_cli/managed_scope.py, env_loader._apply_managed_env), over the agent's
# .env, its .op.env, config.yaml's top-level scalars and every secrets: source, and deep-merges the
# config.yaml over the agent's at every load (lists replaced), for each profile's own scope too.
# HERMES_MANAGED_DIR is a launch-only key: Hermes takes it from no .env, .op.env, config.yaml line or
# secrets source (hermes_constants.LAUNCH_ONLY_ENV_KEYS). Hermes's writers refuse a managed name or key
# ("it is managed by your administrator"), so nothing here writes one. Checked on the real v1.0.8 image.
MANAGED_DIR = "/opt/vps-apps-managed"
MANAGED_ENV = "HERMES_MANAGED_DIR"
# The first line of the managed .env root writes; a file without it is one an earlier version wrote.
MANAGED_MARKER = "# vps-apps managed v2"
# The keys this app owns, pinned to one value (app.sh, VA_HERMES_PINNED, the same list). Not among
# them: the Nous Portal client id and the portal and public addresses, which Hermes's own "dashboard
# register" writes into the .env (a pin would make that writer fail), and the session token, a spawn
# credential that a secrets: source sets past any pin (hermes_cli/env_loader.py); the managed
# config.yaml turns its sign-in off instead (MANAGED_CONFIG). The OIDC client secret is not among them
# either: the page keeps it in the .env, and another value only breaks that sign-in.
MANAGED_FIXED = {
    "GATEWAY_ALLOW_ALL_USERS": "false",
    "GATEWAY_RELAY_URL": "",
    "HERMES_IGNORE_USER_CONFIG": "",
    "HERMES_CONFIG_BACKEND": "file",
    "HERMES_REDACT_SECRETS": "true",
    "HERMES_DISABLE_LAZY_INSTALLS": "1",
    "API_SERVER_HOST": "127.0.0.1",
    "WEBHOOK_ENABLED": "false",
    "MSGRAPH_WEBHOOK_ENABLED": "false",
    "HERMES_DASHBOARD": "",
    "HERMES_DASHBOARD_WS_HOST": "",
    "HERMES_DASHBOARD_FILES_ROOT": "",
    "HERMES_DASHBOARD_OIDC_ISSUER": "",
    "HERMES_DASHBOARD_OIDC_CLIENT_ID": "",
    "HERMES_DASHBOARD_DRAIN_SECRET": "",
}
# The Webapp's password sign-in, pinned by root (rc hermes webapp password, the page's form): all four
# empty, or in private mode a user name (rules.USERNAME), the scrypt hash of the password as Hermes's
# basic provider checks it (plugins/dashboard_auth/basic, hash_password), no plain password, and a
# session secret of 64 hex characters.
MANAGED_PASSWORD = ("HERMES_DASHBOARD_BASIC_AUTH_USERNAME", "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD",
                    "HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH", "HERMES_DASHBOARD_BASIC_AUTH_SECRET")
PASSWORD_HASH = re.compile(r"scrypt\$16384\$8\$1\$[A-Za-z0-9+/]{22}==\$[A-Za-z0-9+/]{43}=")
PASSWORD_SECRET = re.compile(r"[0-9a-f]{64}")
# The names root pins as access names (app.sh, VA_HERMES_ACCESS_NAME, the same pattern): a name the
# agent reports (names) is kept only when it matches, and its value is decided by its kind alone
# (managed_kind).
ACCESS_NAME = re.compile(r"[A-Z][A-Z0-9_]{0,63}_(ALLOWED_USERS|ALLOWED_CHATS|ALLOWED_ROLES|ALLOW_ALL_USERS|ALLOW_BOTS"
                         r"|ALLOW_FROM|DM_POLICY|GROUP_POLICY)")
# A pinned allow-list (app.sh, VA_HERMES_LIST_VALUE): 1 to 100 entries of PIN_ITEM, comma-separated.
LIST_VALUE = re.compile(r"[A-Za-z0-9@:.+_=/-]{1,256}(,[A-Za-z0-9@:.+_=/-]{1,256}){0,99}")
# The platforms the managed config.yaml pins under platforms.<p>.extra (app.sh,
# VA_HERMES_PINNED_PLATFORMS): every platform Hermes v1.0.8 knows but whatsapp, which any managed block
# turns on (it needs no token); checked on the real image. Hermes applies platforms.<p>.extra over the
# user's top-level <p> block, platforms.<p>.extra and gateway.platforms.<p>.extra.
MANAGED_PLATFORMS = ("a2a", "api_server", "bluebubbles", "buzz", "discord", "email", "google_chat", "irc", "line", "local",
                     "matrix", "mattermost", "msgraph_webhook", "ntfy", "photon", "raft", "relay", "signal", "simplex",
                     "slack", "sms", "teams", "telegram", "webhook", "whatsapp_cloud")
# The managed config.yaml's fixed keys: every LOCKDOWN key, and the session-token sign-in turned off
# (dashboard.session_token_auth.enabled), so a token set past the pins (a secrets: source can set
# HERMES_DASHBOARD_SESSION_TOKEN, which no pin holds) opens nothing.
MANAGED_CONFIG = LOCKDOWN + (("dashboard.session_token_auth.enabled", False),)
# The access names Hermes v1.0.8 reads, found in its sources: who may use the agent on a platform (an
# allow-list, an allow-all switch, other bots, a platform's own DM and group policy). The floor under
# Hermes.access_names, which asks Hermes's own registry: a platform whose plugin is off or does not
# load (qq, weixin, yuanbao, the ones without a registry entry here) is pinned all the same. The lists
# that only narrow where the agent answers (*_ALLOWED_CHANNELS, _ROOMS, _TOPICS, _GROUPS) are not
# access and stay the customer's.
MANAGED_FLOOR = tuple(sorted(
    [f"{p}_ALLOWED_USERS" for p in ("A2A", "BLUEBUBBLES", "BUZZ", "DINGTALK", "DISCORD", "EMAIL", "FEISHU", "GATEWAY",
                                    "GOOGLE_CHAT", "IRC", "LINE", "MATRIX", "MATTERMOST", "NTFY", "PHOTON", "QQ", "SIGNAL",
                                    "SIMPLEX", "SLACK", "SMS", "TEAMS", "TELEGRAM", "WECOM", "WEIXIN", "WHATSAPP",
                                    "WHATSAPP_CLOUD", "YUANBAO")]
    + [f"{p}_ALLOW_ALL_USERS" for p in ("A2A", "BLUEBUBBLES", "BUZZ", "DISCORD", "EMAIL", "FEISHU", "GOOGLE_CHAT", "IRC",
                                        "LINE", "MATRIX", "MATTERMOST", "NTFY", "PHOTON", "QQ", "SIGNAL", "SIMPLEX", "SLACK",
                                        "SMS", "TEAMS", "TELEGRAM", "WEIXIN", "WHATSAPP", "WHATSAPP_CLOUD", "YUANBAO")]
    + ["DISCORD_ALLOW_BOTS", "MATTERMOST_ALLOW_BOTS", "SLACK_ALLOW_BOTS", "TELEGRAM_ALLOW_BOTS",
       "DISCORD_ALLOWED_ROLES", "TELEGRAM_ALLOWED_CHATS", "TELEGRAM_GROUP_ALLOWED_CHATS", "TELEGRAM_GROUP_ALLOWED_USERS",
       "QQ_GROUP_ALLOWED_USERS", "SIGNAL_GROUP_ALLOWED_USERS", "WEIXIN_GROUP_ALLOWED_USERS", "WHATSAPP_GROUP_ALLOWED_USERS",
       "WHATSAPP_ALLOW_FROM", "WHATSAPP_GROUP_ALLOW_FROM", "WHATSAPP_CLOUD_ALLOW_FROM", "WHATSAPP_CLOUD_GROUP_ALLOW_FROM",
       "YUANBAO_DM_ALLOW_FROM", "YUANBAO_GROUP_ALLOW_FROM",
       "WHATSAPP_DM_POLICY", "WHATSAPP_GROUP_POLICY", "WHATSAPP_CLOUD_DM_POLICY", "WHATSAPP_CLOUD_GROUP_POLICY",
       "WEIXIN_DM_POLICY", "WEIXIN_GROUP_POLICY", "YUANBAO_DM_POLICY", "YUANBAO_GROUP_POLICY"]))
# The authorization env fields of a platform (gateway/platform_registry.py, PlatformEntry, and each
# bundled plugin's gateway_env.AUTHZ, read by gateway.platform_env.authz_field).
AUTHZ_FIELDS = ("allowed_users_env", "allow_all_env", "allow_bots_env", "group_allowed_chats_env", "own_policy_env")
ENV_NAME = re.compile(r"[A-Z][A-Z0-9_]{0,127}")
# A platform name the agent reports (names) that the managed config.yaml may pin.
PLATFORM_NAME = re.compile(r"[a-z][a-z0-9_]{0,31}")
# One entry of a pinned allow-list (a Telegram or Discord id, a Slack member, a phone number, a Matrix
# or email address, a WhatsApp JID), and one line of the managed .env: nothing Hermes's dotenv parser
# would expand or unquote, no space, no quote, no $, no #. The password hash alone holds a $, never
# followed by a brace (python-dotenv expands ${NAME} only), and is read by its own pattern.
PIN_ITEM = re.compile(r"[A-Za-z0-9@:.+_=/-]{1,256}")
PIN_LINE = re.compile(r"([A-Z][A-Z0-9_]{0,127})=([A-Za-z0-9@:.+_,=/-]{0,8192})")
HASH_LINE = re.compile(r"(HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH)=(" + PASSWORD_HASH.pattern + ")")
# The keys of a platform block that list who may use the agent (gateway/authz_mixin.py, each adapter):
# the managed config.yaml pins them for MANAGED_PLATFORMS, and the check refuses them for any other.
YAML_LISTS = ("allow_from", "group_allow_from", "group_allowed_chats", "allowed_chats", "allowed_users")
FROM_MANAGED = " in the server's pinned settings"
# What the check says of an allow-list the agent's own settings hold: it has no effect.
LIST_HOME = "allow-lists are set on the server page or with rc hermes allow"
LIST_NOTE = "{name} in .env has no effect: " + LIST_HOME + " <platform> <ids>"
NOTE = "vps-apps: note: "
# The Webapp (gateway/webapp_listener.py, v1.0.8): served by the gateway on webapp.host:webapp.port
# from config.yaml. This server serves it one of three ways, which compose.yml gives the container
# (app.sh, HERMES_WEBAPP):
#   public   at https://<server>/app (VPS_APPS_WEBAPP_URL) through the server's proxy, which alone
#            reaches it, on a network of their own (VPS_APPS_WEBAPP_ADDRESS, the proxy at
#            VPS_APPS_WEBAPP_PROXY, the only trusted proxy). Signing in is through Nous Portal or the
#            customer's own OIDC provider only: upstream says its password sign-in is not for the
#            public internet (website/docs/user-guide/features/webapp-auth.md), and a bearer token
#            (HERMES_DASHBOARD_SESSION_TOKEN, HERMES_DASHBOARD_DRAIN_SECRET) is no sign-in for people.
#   private  on the same address, without the proxy (an SSH tunnel to it), with any sign-in.
#   off      not served.
WEBAPP_PORT = 9120
WEBAPP_MODES = ("public", "private", "off")
# A specific IPv4 address (not 0.0.0.0, not loopback: webapp_mode).
IPV4 = re.compile(r"(?:(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\.){3}(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])")
# The path the server's proxy serves the Webapp under (apps/hermes/compose.expose.yml): its public
# address is https://<server>/app, which the Webapp's sign-in callback is registered under.
WEBAPP_PATH = "/app"
HTTPS_URL = re.compile(r"https://[A-Za-z0-9.-]{1,253}" + WEBAPP_PATH)
# The sign-in registration "hermes webapp register" writes (hermes_cli/webapp_access.py).
REGISTRATION = os.path.join("webapp", "sign-in-registration.json")
# Each way to sign in: the .env name and the config.yaml key upstream reads it from (the .env wins
# when not empty: plugins/dashboard_auth/_shared.py, resolve_env_or_cfg).
NOUS_SETTINGS = (("HERMES_DASHBOARD_OAUTH_CLIENT_ID", "dashboard.oauth.client_id"),)
OIDC_SETTINGS = (("HERMES_DASHBOARD_OIDC_ISSUER", "dashboard.oauth.self_hosted.issuer"),
                 ("HERMES_DASHBOARD_OIDC_CLIENT_ID", "dashboard.oauth.self_hosted.client_id"),
                 ("HERMES_DASHBOARD_OIDC_CLIENT_SECRET", "dashboard.oauth.self_hosted.client_secret"),
                 ("HERMES_DASHBOARD_OIDC_SCOPES", "dashboard.oauth.self_hosted.scopes"))
PASSWORD_SETTINGS = (("HERMES_DASHBOARD_BASIC_AUTH_USERNAME", "dashboard.basic_auth.username"),
                     ("HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH", "dashboard.basic_auth.password_hash"),
                     ("HERMES_DASHBOARD_BASIC_AUTH_PASSWORD", "dashboard.basic_auth.password"),
                     ("HERMES_DASHBOARD_BASIC_AUTH_SECRET", "dashboard.basic_auth.secret"),
                     ("HERMES_DASHBOARD_BASIC_AUTH_TTL_SECONDS", "dashboard.basic_auth.session_ttl_seconds"))
# Hermes's own command line (hermes backup).
HERMES_BIN = "/opt/hermes/bin/hermes"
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


# Every name of Hermes's own code (and of the YAML library in its venv) that this file uses, by module.
# The check resolves them all (Hermes.resolve_all) before it reads any setting: a module that does not
# import, or a name that is gone, says Hermes's code is not what this file knows (Unchecked). Anything
# raised after that, while Hermes's code reads the settings, says something of the settings (a refusal).
UPSTREAM = {
    "yaml": ("safe_load",),
    "hermes_cli.config": ("load_config", "load_env", "set_config_value", "unset_config_value"),
    "hermes_cli.auth": ("_auth_store_lock", "_load_auth_store", "_save_auth_store", "read_raw_config",
                        "atomic_config_replace", "get_config_path"),
    "gateway.authz_mixin": ("_registry_entry", "_GROUP_USER_ENV"),
    "gateway.config": ("load_gateway_config", "Platform"),
    # The access names every platform declares (Hermes.access_names, the managed .env's names).
    "hermes_cli.plugins": ("discover_plugins", "get_bundled_plugins_dir"),
    "gateway.platform_registry": ("platform_registry",),
    "gateway.platform_env": ("authz_field",),
    "hermes_constants": ("is_launch_only_env_key",),
    # The environment as the gateway builds it at import (gateway/run.py): Hermes.launch_env.
    "hermes_cli.env_loader": ("load_hermes_dotenv", "bridge_config_scalars", "selected_config_backend_name"),
    "hermes_cli.config_effective": ("load_user_config_effective",),
    "hermes_cli._startup_fast": ("project_root_str",),
}

# Where a key of the environment the gateway builds came from, said in a reason (env_reasons), for the
# sources a customer would not think of; a key of the .env or the container is named alone.
FROM_OP_ENV = " in .op.env"
FROM_CONFIG_SCALAR = ", a top-level line of config.yaml"
# The reason another config backend is refused (check, env_reasons).
CONFIG_BACKEND_REASON = ("Hermes would take its settings from another config backend (HERMES_CONFIG_BACKEND), not "
                         "from config.yaml; remove it")


class Unchecked(Exception):
    """The check could not run: Hermes's own code is not what this file knows (EX_SOFTWARE)."""


class ForeignBackend(Exception):
    """Hermes would take its settings from another config backend than config.yaml: refused by name
    (CONFIG_BACKEND_REASON) before any module of Hermes that reads them is imported (Hermes)."""


class BackupRefused(Exception):
    """The backup was not made: its text says why (backup_prepare)."""


class CheckLater(Exception):
    """A part of the check could not run this time (a profile not checked in its time): its text says
    which. EX_TEMPFAIL for the precheck and the watch, a refusal for the start's check."""


def transient(e):
    """e says nothing of the settings: no memory, a full disk, an I/O error, a part not checked in its
    time. A file hermes may not read (EACCES) is the settings' own fault, not this."""
    if isinstance(e, (MemoryError, CheckLater, subprocess.TimeoutExpired)):
        return True
    return isinstance(e, OSError) and e.errno in TRANSIENT_ERRNOS


def later_if_transient(e):
    """Raise e again when this run says EX_TEMPFAIL for it (CHECK_LATER), so it never becomes a
    refusal; called first in each except that turns an error into a refusal."""
    if flag(CHECK_LATER) and transient(e):
        raise e


def resolve_module(module, importer=None):
    """{"<module>.<name>": object} for each name UPSTREAM lists for module. Raises Unchecked when the
    module does not import (whatever it raises) or one of its names is gone."""
    try:
        mod = (importer or importlib.import_module)(module)
    except Exception as e:  # noqa: BLE001 - the import boundary: any failure here is Hermes's code
        raise Unchecked(f"{module} does not import ({type(e).__name__}: {e})") from e
    out = {}
    for name in UPSTREAM[module]:
        if not hasattr(mod, name):
            raise Unchecked(f"{module}.{name} is gone")
        out[f"{module}.{name}"] = getattr(mod, name)
    return out


class Hermes:
    """Hermes's settings through its own code, as the user hermes. Each upstream name is resolved
    once, when first used (n), or all at once (resolve_all), always before a setting is read."""

    def __init__(self):
        # gateway.run, at its import, builds the gateway's environment the way it starts: it runs
        # every enabled secrets: source (a secrets.command included) and spawns its own helpers.
        # The check must never run the customer's commands, so that import fails here (ImportError,
        # a refusal), whatever Hermes module asks for it; launch_env builds the same environment
        # without the secrets sources.
        sys.modules.setdefault("gateway.run", None)
        self.names = {}
        # hermes_cli.config reads the settings at its import, through the config backend Hermes
        # selects; a remote one boots and fetches them from its plane. So the backend is decided
        # first (hermes_cli.env_loader, whose import reads nothing) and another one stops here.
        if word(self.config_backend()) not in ("", "file"):
            raise ForeignBackend(CONFIG_BACKEND_REASON)
        self.n("hermes_cli.config.load_config")

    def n(self, dotted):
        """The upstream name <module>.<name> (UPSTREAM), its module resolved on first use."""
        if dotted not in self.names:
            self.names.update(resolve_module(dotted.rsplit(".", 1)[0]))
        return self.names[dotted]

    def resolve_all(self):
        for module in UPSTREAM:
            self.names.update(resolve_module(module))

    def raw(self):
        """config.yaml as written (no defaults under it), {} when there is none. Read as the
        fingerprint reads (read_regular): a FIFO, a device or a file over FINGERPRINT_MAX raises
        Unstable, never blocks or fills the memory."""
        safe_load = self.n("yaml.safe_load")
        try:
            data = read_regular(os.path.join(HERMES_HOME, "config.yaml"))
        except FileNotFoundError:
            return {}
        data = safe_load(data.decode("utf-8"))
        return data if isinstance(data, dict) else {}

    def merged(self):
        return self.n("hermes_cli.config.load_config")()

    def env(self):
        """The agent's .env as Hermes's loaders take it: without a launch-only key (HERMES_HOME,
        HERMES_MANAGED_DIR and the others hermes_constants names), which only the container's own
        environment may set. The agent writes its .env; a HERMES_HOME= there, copied into the
        environment (resolved), would point Hermes's loaders in this process at a home of the agent's
        choosing while the gateway, which skips it, reads the real one."""
        launch_only = self.n("hermes_constants.is_launch_only_env_key")
        return {k: v for k, v in self.n("hermes_cli.config.load_env")().items() if not launch_only(k)}

    def config_backend(self):
        """The config backend Hermes selects for this home, as load_hermes_dotenv selects it (its
        .env, its .op.env, the managed .env, the environment; stripped and lowered, "file" when
        empty), decided without loading or booting anything: a remote backend fetches its settings
        from a plane as soon as it boots."""
        return self.n("hermes_cli.env_loader.selected_config_backend_name")(pathlib.Path(HERMES_HOME))

    def launch_env(self, environ=None):
        """The environment Hermes's gateway builds at import (gateway/run.py, v1.0.8), built here by
        the same functions in the same order, into this process's environment (os.environ, the
        container's as main found it): load_hermes_dotenv (the .env over the environment, then the
        .op.env filling gaps, the project .env, the managed .env; launch-only keys skipped as Hermes
        skips them), then every top-level scalar of config.yaml where the environment has none
        (bridge_config_scalars, over load_user_config_effective, as the gateway reads it). Never a
        secrets: source (load_external_secrets=False): the check runs no command of the customer's.
        The gateway's other bridges write fixed names (terminal, auxiliary models, max turns,
        display, timezone, HERMES_REDACT_SECRETS from security.redact_secrets, media), none an access
        setting the check would miss. Returns that environment and, for each key the .op.env or
        config.yaml put there, FROM_OP_ENV or FROM_CONFIG_SCALAR; built once per run. environ is
        unused: the test double takes the container's environment from it."""
        if getattr(self, "_launched", None) is not None:
            return self._launched
        home = pathlib.Path(HERMES_HOME)
        project = pathlib.Path(self.n("hermes_cli._startup_fast.project_root_str")()) / ".env"
        dotenv = set(self.n("hermes_cli.config.load_env")())
        before = dict(os.environ)
        self.n("hermes_cli.env_loader.load_hermes_dotenv")(hermes_home=home, project_env=project,
                                                           load_external_secrets=False)
        loaded = dict(os.environ)
        managed = set(read_managed(before, load_yaml=self.n("yaml.safe_load"))[0] or ())
        whence = {k: FROM_MANAGED if k in managed else FROM_OP_ENV
                  for k, v in loaded.items() if before.get(k) != v and (k not in dotenv or k in managed)}
        config = home / "config.yaml"
        if os.path.exists(config):
            cfg = self.n("hermes_cli.config_effective.load_user_config_effective")(config)
            self.n("hermes_cli.env_loader.bridge_config_scalars")(cfg if isinstance(cfg, dict) else {}, os.environ)
        env = {k: v for k, v in os.environ.items() if isinstance(v, str)}
        whence.update({k: FROM_CONFIG_SCALAR for k in env if k not in loaded})
        self._launched = (env, whence)
        return self._launched

    def set(self, key, value):
        self.n("hermes_cli.config.set_config_value")(key, value)

    def unset(self, key):
        self.n("hermes_cli.config.unset_config_value")(key)

    def resolved(self):
        """The settings as Hermes's gateway resolves them when it starts: its .env loaded into the
        environment (as Hermes does, override=True), then gateway.config.load_gateway_config, which
        merges every spelling (platforms.<p>, its extra, gateway.platforms.<p>, a top-level <p> block,
        the top-level allow_all_users) and bridges some of them into the environment. Returns the
        environment after the load and, for each platform, whether it is on, its unauthorized DM
        behaviour as Hermes resolves it, and its POLICY_KEYS. Raises when Hermes cannot load them."""
        _registry_entry = self.n("gateway.authz_mixin._registry_entry")
        self.launch_env()
        cfg = self.n("gateway.config.load_gateway_config")(strict=True)
        platforms = {}
        for platform, conf in cfg.platforms.items():
            extra = conf.extra if isinstance(conf.extra, dict) else {}
            entry = {k: extra[k] for k in POLICY_KEYS if k in extra}
            entry["enabled"] = bool(conf.enabled)
            entry["unauthorized_dm_behavior"] = cfg.get_unauthorized_dm_behavior(platform)
            # A plugin platform registered trusted_inbound skips allow-lists and pairing; upstream asks
            # its registry entry the same way (gateway/authz_mixin.py, _registry_entry).
            entry["trusted_inbound"] = getattr(_registry_entry(platform), "trusted_inbound", False) is True
            name = str(getattr(platform, "value", platform))
            if name == "api_server":
                # Where it listens and how long its key is, as gateway/platforms/api_server.py reads
                # them (extra first, then the environment); never the key itself.
                entry["host"] = str(extra.get("host") or os.environ.get("API_SERVER_HOST") or "127.0.0.1")
                entry["key_len"] = len(str(extra.get("key") or os.environ.get("API_SERVER_KEY") or "").strip())
            platforms[name] = entry
        return {"env": {k: v for k, v in os.environ.items() if isinstance(v, str)}, "platforms": platforms,
                "relay_url": self.relay_set()}

    def relay_set(self):
        """Whether a relay connector is set, from what gateway.relay.relay_url reads (GATEWAY_RELAY_URL,
        then gateway.relay_url of config.yaml), never through it: its config read imports gateway.run.
        Its veto (a platform explicitly disabled) is not honoured: a set URL is refused either way."""
        env = str(os.environ.get("GATEWAY_RELAY_URL") or "").strip()
        return bool(env or str(get(self.merged(), "gateway.relay_url") or "").strip())

    def profile_reasons(self):
        return profiles_reasons()

    def platforms(self):
        """({platform name}, {name: registry entry}): each platform of the Platform enum, of the registry
        (bundled and user plugins, discovered first, as gateway/authz_mixin.py's _registry_entry does)
        and of the bundled plugins' folder."""
        self.n("hermes_cli.plugins.discover_plugins")()
        registry = self.n("gateway.platform_registry.platform_registry")
        entries = {}
        for entry in registry.all_entries():
            entries.setdefault(str(getattr(entry, "name", "")), entry)
        names = set(entries) | {str(p.value) for p in self.n("gateway.config.Platform")} | set(registry.registered_names())
        bundled = pathlib.Path(str(self.n("hermes_cli.plugins.get_bundled_plugins_dir")())) / "platforms"
        if bundled.is_dir():
            names |= {d.name for d in bundled.iterdir() if d.is_dir() and not d.name.startswith(("_", "."))}
        return {n for n in names if n}, entries

    def platform_names(self):
        """Every platform Hermes knows (platforms), sorted: root pins the ones of MANAGED_PLATFORMS."""
        return sorted(self.platforms()[0])

    def access_names(self):
        """{env name: authz field} for every access name Hermes's own registry declares: each platform
        (platforms) asked through gateway.platform_env.authz_field (the entry's field, else the bundled
        plugin's AUTHZ), plus the Telegram group allow-list (_GROUP_USER_ENV). A platform whose plugin
        does not load gives what its bundled declaration says; MANAGED_FLOOR covers the rest."""
        names, entries = self.platforms()
        field_of = self.n("gateway.platform_env.authz_field")
        out = {}
        for name in sorted(names):
            for field in AUTHZ_FIELDS:
                value = field_of(name, field, entries.get(name))
                for env in (value if isinstance(value, (tuple, list)) else (value,)):
                    if isinstance(env, str) and ENV_NAME.fullmatch(env):
                        out.setdefault(env, field)
        for env in self.n("gateway.authz_mixin._GROUP_USER_ENV").values():
            if isinstance(env, str) and ENV_NAME.fullmatch(env):
                out.setdefault(env, "group_user_env")
        return out

    def managed_file(self, environ=None):
        """The server's pinned settings as the check reads them: (pins, faults, config) (read_managed)."""
        return read_managed(start_env() if environ is None else environ, load_yaml=self.n("yaml.safe_load"))

    def pairing_reasons(self):
        return pairing_reasons()

    def gateway_state(self):
        """gateway_state.json as the gateway wrote it, None when it cannot be read."""
        try:
            return json.loads(read_regular(os.path.join(HERMES_HOME, GATEWAY_STATE)))
        except (OSError, ValueError, Unstable):
            return None

    def registration(self):
        """The Webapp's sign-in registration as "hermes webapp register" wrote it, None without one."""
        try:
            return json.loads(read_regular(os.path.join(HERMES_HOME, REGISTRATION)))
        except (OSError, ValueError, Unstable):
            return None

    def remove_registration(self):
        with contextlib.suppress(FileNotFoundError):
            os.unlink(os.path.join(HERMES_HOME, REGISTRATION))

    def model_state(self):
        """The agent's AI provider: config.yaml's model block as written (None without one) and the
        auth store's active provider (None without one)."""
        with self.n("hermes_cli.auth._auth_store_lock")():
            active = self.n("hermes_cli.auth._load_auth_store")().get("active_provider")
        return {"model": self.raw().get("model"), "active_provider": active}

    def restore_model_state(self, state):
        """config.yaml's model block and the auth store's active provider put back to state, through
        Hermes's own writers, each only when state names it and it differs. Returns what changed."""
        a = "hermes_cli.auth."
        changed = []
        config = self.n(a + "read_raw_config")()
        if "model" in state and config.get("model") != state.get("model"):
            if state.get("model") is None:
                config.pop("model", None)
            else:
                config["model"] = state["model"]
            self.n(a + "atomic_config_replace")(self.n(a + "get_config_path")(), config)
            changed.append("the model settings")
        with self.n(a + "_auth_store_lock")():
            store = self.n(a + "_load_auth_store")()
            if "active_provider" in state and store.get("active_provider") != state.get("active_provider"):
                if state.get("active_provider"):
                    store["active_provider"] = state["active_provider"]
                else:
                    store.pop("active_provider", None)
                self.n(a + "_save_auth_store")(store)
                changed.append("the active provider")
        return changed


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


def same(current, value):
    return type(current) is type(value) and current == value


def harden(b, environ=None):
    """The API server's off switch while config.yaml has none, then the Webapp's settings for the
    server's mode (webapp_target): turned off before it moves, turned on only after every other key is
    written. Main home only: a profile has neither. No LOCKDOWN key: the managed config.yaml pins them
    all (MANAGED_CONFIG), and Hermes's writer refuses a managed key, so writing one would fail; harden
    keeps only what the managed config.yaml cannot hold, the Webapp's mode being the server's and the
    API server's switch the customer's to turn on."""
    environ = environ or {}
    if file_reasons():
        # A home the check refuses before it reads it (a link, a FIFO): nothing is written there,
        # through a link least of all, and the check says why the agent does not start.
        return
    try:
        _harden(b, environ)
    except Moved:
        # config.yaml (or a profile's home) became a link while harden ran: the check refuses it.
        return


class Moved(Exception):
    """config.yaml, or a profile's home, became a link after harden looked (put)."""


def put(b, key, value):
    """b.set(key, value), once config.yaml and a profile's home are looked at again: Hermes's writer
    follows a link (utils/files.py, atomic_replace, v1.0.8), and the agent runs as the same user, so
    one may appear after file_reasons looked. A link made between this look and the write is still
    written through: harden runs as the user hermes, so that write reaches only a file that user can
    write anyway."""
    if os.path.islink(os.path.join(HERMES_HOME, "config.yaml")) or \
            flag("VPS_APPS_PROFILE") and os.path.islink(HERMES_HOME):
        raise Moved(key)
    quiet(b.set, key, value)


def _harden(b, environ):
    if flag("VPS_APPS_PROFILE"):
        # The Webapp and the API server are the main home's.
        return
    raw = b.raw()
    if get(raw, "platforms.api_server.enabled") is None:
        put(b, "platforms.api_server.enabled", "false")
    target = webapp_target(environ, signins(b, merged_env(b, environ)))
    raw = b.raw()
    enabled = target.pop("webapp.enabled")
    changes = [(k, v) for k, v in target.items() if not same(get(raw, k), v)]
    on = same(get(raw, "webapp.enabled"), True)
    if on and (changes or not enabled) or not enabled and get(raw, "webapp.enabled") is not False:
        put(b, "webapp.enabled", "false")
        on = False
    for key, value in changes:
        put(b, key, json.dumps(value) if isinstance(value, list) else text(value))
    if enabled and not on:
        put(b, "webapp.enabled", "true")


# The pairing store (gateway/pairing.py, v1.0.8): an approval in <home>/platforms/pairing or the legacy
# <home>/pairing lets its user in past every allow-list, and no setting turns pairing off. The server's
# lock is a read-only folder of root's mounted at <home>/pairing in the main home (compose.yml), which
# Hermes then takes as its store: every write there fails. Harden empties the stores the lock does not
# cover (clear_pairing) and the check refuses any approval left (pairing_reasons). Checked on the real
# image (review round 15).
PAIRING_STORES = (("platforms", "pairing"), ("pairing",))
PAIRING_LOCK = "the server's pairing lock is not in place; run rc update"


def open_store(sub):
    """A file descriptor of the folder <home>/<sub>, every part of it opened without following a link.
    Raises FileNotFoundError when it is not there, another OSError when a part is a link or not a
    folder."""
    fd = os.open(HERMES_HOME, os.O_RDONLY | os.O_DIRECTORY)
    try:
        for part in sub:
            nxt = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd)
            fd = nxt
    except BaseException:
        os.close(fd)
        raise
    return fd


def clear_pairing():
    """Every file of <home>/platforms/pairing removed (pending codes, rate limits, approvals: none can
    grant on this server, and a store with files would not open over the lock), and in a profile those
    of its legacy <home>/pairing too; the main home's <home>/pairing is the server's lock, never
    touched. Never through a link: a link there is left for the check to refuse, a link inside is
    removed itself, a folder inside is left. Says each file it removed on stderr."""
    if flag("VPS_APPS_PROFILE") and os.path.islink(HERMES_HOME):
        return
    for sub in PAIRING_STORES if flag("VPS_APPS_PROFILE") else PAIRING_STORES[:1]:
        rel = "/".join(sub)
        try:
            fd = open_store(sub)
        except OSError:
            continue
        try:
            for entry in sorted(os.listdir(fd)):
                try:
                    if stat.S_ISDIR(os.lstat(entry, dir_fd=fd).st_mode):
                        continue
                    os.unlink(entry, dir_fd=fd)
                except FileNotFoundError:
                    continue
                print(f"vps-apps: removed {entry} from {rel}: pairing is off on this server", file=sys.stderr)
        finally:
            os.close(fd)


def pairing_reasons(lock_owner=0, read_only=None):
    """The reasons a pairing store of this home lets someone in: an approval (<platform>-approved.json,
    not one starting with _) that is not exactly {}, unreadable or malformed included, in
    <home>/platforms/pairing or <home>/pairing; a store that is a link or not a folder; in the main home,
    the server's lock not in place (<home>/pairing a folder of root's, lock_owner, on a read-only mount).
    The precheck (BEFORE_HARDEN) leaves out what the next start's harden removes."""
    reasons = []
    profile = bool(flag("VPS_APPS_PROFILE"))
    if profile and os.path.islink(HERMES_HOME):
        return reasons
    for sub in PAIRING_STORES:
        if flag(BEFORE_HARDEN) and (sub == PAIRING_STORES[0] or profile):
            continue
        rel = "/".join(sub)
        try:
            fd = open_store(sub)
        except FileNotFoundError:
            continue
        except OSError:
            reasons.append(f"{rel} is a link or not a folder, so its pairing approvals cannot be judged; pairing is off "
                           f"on this server: remove it, and set allow-lists on the server page or with rc hermes allow")
            continue
        try:
            for entry in sorted(os.listdir(fd)):
                if not entry.endswith("-approved.json") or entry.startswith("_"):
                    continue
                try:
                    data = os.open(entry, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=fd)
                    try:
                        st = os.fstat(data)
                        if not stat.S_ISREG(st.st_mode) or st.st_size > FINGERPRINT_MAX:
                            raise Unstable(entry)
                        with os.fdopen(data, "rb", closefd=False) as f:
                            empty = json.loads(f.read(FINGERPRINT_MAX + 1)) == {}
                    finally:
                        os.close(data)
                except FileNotFoundError:
                    continue
                except (OSError, ValueError, Unstable) as e:
                    later_if_transient(e)
                    empty = False
                if not empty:
                    reasons.append(f"a pairing approval lets someone in past the allow-lists ({rel}/{entry}); pairing is "
                                   "off on this server: remove it, and set allow-lists on the server page or with rc "
                                   "hermes allow")
        finally:
            os.close(fd)
    if not profile:
        lock = os.path.join(HERMES_HOME, "pairing")
        if read_only is None:
            def read_only(p):
                return bool(os.statvfs(p).f_flag & os.ST_RDONLY)
        try:
            st = os.lstat(lock)
            placed = stat.S_ISDIR(st.st_mode) and st.st_uid == lock_owner and read_only(lock)
        except OSError:
            placed = False
        if not placed:
            reasons.append(PAIRING_LOCK)
    return reasons


def profile_env(path, name):
    """The environment of a profile's own process: the one this run started with, without this
    file's flags, then the flags this run has (flag), that profile as the home."""
    env = {k: v for k, v in start_env().items() if k not in FLAG_KEYS}
    for key in (BEFORE_HARDEN, CHECK_LATER):
        if flag(key):
            env[key] = "1"
    env.update(HERMES_HOME=path, VPS_APPS_PROFILE=name)
    return env


def profile_run(cmd, name, env):
    """This file's cmd in a process of its own for the profile name, bounded: it stops itself after
    PROFILE_TIMEOUT seconds (its own alarm) and is killed PROFILE_KILL_AFTER seconds later. Raises
    CheckLater when it took longer."""
    env = dict(env, VPS_APPS_CHECK_TIMEOUT=str(PROFILE_TIMEOUT))
    try:
        r = subprocess.run([sys.executable, "-I", os.path.abspath(__file__), cmd], env=env,
                           stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False,
                           timeout=PROFILE_TIMEOUT + PROFILE_KILL_AFTER)
    except subprocess.TimeoutExpired as e:
        raise CheckLater(f"the profile {name} was not checked within {PROFILE_TIMEOUT} seconds") from e
    if r.returncode < 0:
        # Killed by a signal (the OOM killer's SIGKILL): nothing said of its settings.
        raise CheckLater(f"the profile {name} was not checked: its process was stopped by signal {-r.returncode}")
    return r


def profiles_reasons():
    """[(profile, reasons)] for each profile under <home>/profiles whose own check fails, each
    checked by this file in a process of its own with that profile as its home (Hermes's gateway
    serves every profile; gateway/config.py, multiplex_profiles). Nothing when profiles itself is a
    link: file_reasons refuses it, and nothing is checked through it. Raises Unchecked when a
    profile's check could not run at all, CheckLater when it could not run this time."""
    root = os.path.join(HERMES_HOME, "profiles")
    if flag("VPS_APPS_PROFILE") or os.path.islink(root):
        return []
    try:
        names = sorted(os.listdir(root))
    except FileNotFoundError:
        return []
    except OSError as e:
        later_if_transient(e)
        return [("(all)", [f"the profiles in {root} cannot be read"])]
    out = []
    for name in names:
        path = os.path.join(root, name)
        if name.startswith(".") or not os.path.isdir(path):
            continue
        if os.path.islink(path):
            # Hermes's gateway serves it as a profile; harden_profiles never writes through it.
            out.append((name, [PROFILE_LINK]))
            continue
        env = profile_env(path, name)
        cmd = "precheck" if flag(BEFORE_HARDEN) else "check"
        for key in BRIDGED_ENV:
            if key in START_ENV:
                env[key] = START_ENV[key]
            else:
                env.pop(key, None)
        r = profile_run(cmd, name, env)
        # The profile's notes (an allow-list in its .env that has no effect) said here, with its name.
        for line in (r.stderr or "").splitlines():
            if line.startswith(NOTE):
                print(f"{NOTE}in the profile {name}: {line[len(NOTE):]}", file=sys.stderr)
        if r.returncode == EX_SOFTWARE:
            raise Unchecked(f"the profile {name}")
        if r.returncode == EX_TEMPFAIL:
            raise CheckLater(f"the profile {name} could not be checked this time")
        if r.returncode != 0:
            lines = [line.split(REFUSING, 1)[1] for line in r.stderr.splitlines() if REFUSING in line]
            out.append((name, lines or ["its settings could not be checked"]))
    return out


def harden_profiles():
    """harden in each profile under <home>/profiles, in a process of its own with that profile as its
    home: a profile has pairing stores of its own (clear_pairing), consulted for the chats of the
    profile the gateway serves. 0, EX_SOFTWARE when Hermes's code is not what harden knows in one of
    them, 1 when another one failed (or took longer than its bound). Nothing is written through a
    profiles folder that is a link: the check refuses it (file_reasons)."""
    root = os.path.join(HERMES_HOME, "profiles")
    if os.path.islink(root):
        return 0
    try:
        names = sorted(os.listdir(root))
    except FileNotFoundError:
        return 0
    except OSError:
        print(f"vps-apps: the profiles in {root} cannot be read, so their lock-down was not written", file=sys.stderr)
        return 1
    rc = 0
    for name in names:
        path = os.path.join(root, name)
        if name.startswith(".") or not os.path.isdir(path) or os.path.islink(path):
            # A profile that is a link is never written through: the check refuses it (PROFILE_LINK).
            continue
        env = profile_env(path, name)
        try:
            r = profile_run("harden", name, env)
        except CheckLater:
            r = subprocess.CompletedProcess([], 1)
        if r.returncode != 0:
            print(f"vps-apps: the lock-down settings could not be written in the profile {name}", file=sys.stderr)
            rc = EX_SOFTWARE if r.returncode == EX_SOFTWARE or rc == EX_SOFTWARE else 1
    return rc


def merged_env(b, environ):
    """The environment Hermes runs with: the container's, then its .env over it (override=True), then
    the server's pinned settings over both (read_managed), as Hermes applies them last."""
    env = {k: v for k, v in environ.items() if isinstance(v, str)}
    env.update({k: v for k, v in b.env().items() if isinstance(v, str)})
    env.update(b.managed_file(environ)[0] or {})
    return env


def setting(env, name, cfg):
    """A sign-in setting as upstream reads it: the environment when not empty, else config.yaml."""
    value = env.get(name, "")
    return value.strip() if isinstance(value, str) and value.strip() else str(cfg if cfg is not None else "").strip()


def signins(b, env):
    """The ways to sign in to the Webapp the settings register: nous (the registration "hermes webapp
    register" wrote, or a Nous client id), oidc (an issuer and a client id), password (any part of
    the password sign-in) and token (a bearer token for scripts: the drain secret, or a session token
    while Hermes's session-token sign-in is on, which the managed config.yaml turns off)."""
    merged = b.merged()
    found = set()
    reg = b.registration()
    if (isinstance(reg, dict) and reg.get("own_client") is True and isinstance(reg.get("client_id"), str)
            and reg["client_id"].startswith("agent:") and isinstance(reg.get("portal"), str) and reg["portal"]):
        found.add("nous")
    if any(setting(env, name, get(merged, key)) for name, key in NOUS_SETTINGS):
        found.add("nous")
    if all(setting(env, name, get(merged, key)) for name, key in OIDC_SETTINGS[:2]):
        found.add("oidc")
    if any(setting(env, name, get(merged, key)) for name, key in PASSWORD_SETTINGS[:4]):
        found.add("password")
    if str(env.get("HERMES_DASHBOARD_DRAIN_SECRET", "")).strip() or \
            str(env.get("HERMES_DASHBOARD_SESSION_TOKEN", "")).strip() and \
            get(merged, "dashboard.session_token_auth.enabled") is not False:
        found.add("token")
    return found


def webapp_mode(environ):
    """The server's Webapp mode, (mode, address, proxy, url); mode is "invalid" when the server gave
    one this file does not know, or a public mode without a valid address, proxy or https URL."""
    mode = environ.get("VPS_APPS_WEBAPP", "off") or "off"
    address = environ.get("VPS_APPS_WEBAPP_ADDRESS", "")
    proxy = environ.get("VPS_APPS_WEBAPP_PROXY", "")
    url = environ.get("VPS_APPS_WEBAPP_URL", "")
    def specific(ip):
        return bool(IPV4.fullmatch(ip)) and ip != "0.0.0.0" and not ip.startswith("127.")

    if mode not in WEBAPP_MODES:
        return "invalid", address, proxy, url
    if mode in ("public", "private") and not specific(address):
        return "invalid", address, proxy, url
    if mode == "public" and (not specific(proxy) or proxy == address or not HTTPS_URL.fullmatch(url)):
        return "invalid", address, proxy, url
    return mode, address, proxy, url


def webapp_target(environ, found):
    """The Webapp's settings for the server's mode, with webapp.enabled: on in public mode only with
    Nous Portal or OIDC and neither a password nor a token, on in private mode with any sign-in, off
    otherwise. Off alone for an off (or invalid) mode: the rest is left as it is."""
    mode, address, proxy, url = webapp_mode(environ)
    if mode == "public":
        return {"webapp.host": address, "webapp.port": WEBAPP_PORT, "webapp.public_url": url,
                "dashboard.trusted_proxies": [proxy],
                "webapp.enabled": bool(found & {"nous", "oidc"}) and not found & {"password", "token"}}
    if mode == "private":
        return {"webapp.host": address, "webapp.port": WEBAPP_PORT, "webapp.public_url": "",
                "dashboard.trusted_proxies": [], "webapp.enabled": bool(found & {"nous", "oidc", "password"})}
    return {"webapp.enabled": False}


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def webapp_ready(environ):
    """True when the Webapp answers at its own address on the Webapp's network (webapp_mode) with
    any HTTP status below 500: a redirect to its sign-in is an answer, and is not followed (it
    points at the server's public name, which this container may not reach). No proxy is used."""
    address = webapp_mode(environ)[1]
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirect)
    try:
        with opener.open(f"http://{address}:{WEBAPP_PORT}/", timeout=3) as r:
            return r.status < 500
    except urllib.error.HTTPError as e:
        return e.code < 500
    except (OSError, ValueError):
        return False


def truthy(value):
    return value is True or value == 1 or (isinstance(value, str) and value.strip().lower() in TRUTHY)


def redact_on(value):
    """Secret redaction on, as Hermes v1.0.8 reads it: agent/redact.py takes
    os.getenv("HERMES_REDACT_SECRETS", "true").lower() in {"1", "true", "yes", "on"}, with no strip, and
    the bridge from config.yaml's security.redact_secrets sets that variable to str(value).lower()
    (hermes_cli/main.py, cli_config_load.py, gateway/run.py). So "true " or " 1" runs with redaction
    off, and is off here too; truthy() strips, which is right only for switches that turn something
    on."""
    return value is True or (not isinstance(value, bool) and str(value).lower() in TRUTHY)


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
        if name == "api_server" and conf.get("host") is not None and not LOOPBACK.fullmatch(str(conf.get("host")).strip()):
            reasons.append(f"the API server would listen beyond loopback ({where}.host); remove it, or set it to 127.0.0.1")
        if name in UPSTREAM_AUTHZ and truthy(conf.get("enabled")):
            reasons.append(f"{name} is turned on ({where}.enabled): its users are let in without an allow-list")
        reasons += block_reasons(where, conf)
        if name not in MANAGED_PLATFORMS:
            reasons += yaml_list_reasons(where, conf)
    return reasons


def yaml_list_reasons(where, conf):
    """An allow-list in a block of a platform the managed config.yaml does not pin (whatsapp, which a
    managed block would turn on, and any platform this file does not know): refused, since only the
    server's lists hold on this server. Empty lists say nothing."""
    reasons = []
    found = [(key, conf.get(key)) for key in YAML_LISTS]
    groups = conf.get("groups")
    for gid, group in sorted((groups if isinstance(groups, dict) else {}).items(), key=lambda kv: str(kv[0])):
        if isinstance(group, dict):
            shown = str(gid) if PIN_ITEM.fullmatch(str(gid)) and len(str(gid)) <= 64 else "<a group>"
            found.append((f"groups.{shown}.allow_from", group.get("allow_from")))
    for key, value in found:
        if allow_set(value) - {""}:
            reasons.append(f"an allow-list is set in config.yaml ({where}.{key}); {LIST_HOME}, so remove it")
    return reasons


def lockdown_reasons(merged):
    """Every LOCKDOWN key holding its value as Hermes merges the settings, the managed config.yaml's
    over the agent's: it holds whatever the agent writes, so a key off here says the managed file is
    not what root writes (managed_reasons names it). Nothing writes them back at the next start, so
    the precheck judges them too."""
    reasons = []
    for key, value in LOCKDOWN:
        current = get(merged, key)
        if key == "security.redact_secrets":
            if redact_on(current):
                continue
        elif same(current, value) or word(current) == text(value):
            continue
        if key in ("allow_all_users", "gateway.allow_all_users") and truthy(current) or key == "unauthorized_dm_behavior":
            continue  # raw_reasons says it, in words of its own
        reasons.append(f"a lock-down setting was changed: {key} is not {text(value)} (each start sets it back)")
    return reasons


def env_reasons(env, where="", whence=None):
    """The environment Hermes runs with, as its gateway builds it (Hermes.launch_env); whence says
    where a key came from when it was not the .env or the container (FROM_OP_ENV, FROM_CONFIG_SCALAR)."""
    reasons = []
    outer = where
    for key in sorted(env):
        value = env[key]
        where = (whence or {}).get(key, outer)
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
        elif key == "HERMES_REDACT_SECRETS" and not redact_on(value):
            # Hermes reads it before security.redact_secrets (agent/redact.py), so harden cannot win.
            reasons.append(f"secrets are not redacted (HERMES_REDACT_SECRETS{where} is not true); remove it")
        elif key == "HERMES_IGNORE_USER_CONFIG" and truthy(value):
            # hermes_cli/config_backend.py (user_config_ignored) takes "1"; every truthy spelling is refused.
            reasons.append(f"config.yaml is ignored (HERMES_IGNORE_USER_CONFIG{where}): Hermes would run on its "
                           "defaults, with updates and plugin updates on; remove it")
        elif key == "HERMES_CONFIG_BACKEND" and word(value) not in ("", "file"):
            # hermes_cli/config_backend.py reads it stripped and lowered; empty is the file backend.
            reasons.append(f"Hermes would take its settings from another config backend (HERMES_CONFIG_BACKEND{where}), "
                           "not from config.yaml; remove it")
        elif key == "GATEWAY_RELAY_URL" and value.strip():
            reasons.append(f"the gateway relay is set (GATEWAY_RELAY_URL{where}): its users are let in without an allow-list")
        elif key == "API_SERVER_HOST" and value.strip() and not LOOPBACK.fullmatch(value.strip()):
            reasons.append(f"the API server would listen beyond loopback (API_SERVER_HOST{where}); remove it, or set it to 127.0.0.1")
    return reasons


def managed_kind(name):
    """How root pins an access name (ACCESS_NAME), decided by the name alone: "allow_all" (false), "bots"
    (none), "policy" (empty) or "list" (the customer's ids, or empty)."""
    if name.endswith("_ALLOW_ALL_USERS"):
        return "allow_all"
    if name.endswith("_ALLOW_BOTS"):
        return "bots"
    if name.endswith(("_DM_POLICY", "_GROUP_POLICY")):
        return "policy"
    return "list"


def pinned_ids(pins, name):
    """The ids of a pinned allow-list, in order, [] when it is empty or not pinned."""
    return [i for i in str((pins or {}).get(name) or "").split(",") if i]


def managed_extra(platform, pins):
    """platforms.<platform>.extra as root writes it in the managed config.yaml (app.sh,
    hermes_managed_config): its allow-lists from the managed .env's (<P> the platform upper-cased), no
    other bot, no answer to a stranger. Never dm_policy or group_policy: an adapter may drop the DMs of
    allowed users with them."""
    up = platform.upper()
    return {"allow_from": pinned_ids(pins, f"{up}_ALLOWED_USERS"),
            "group_allow_from": pinned_ids(pins, f"{up}_GROUP_ALLOWED_USERS"),
            "group_allowed_chats": pinned_ids(pins, f"{up}_GROUP_ALLOWED_CHATS"),
            "allowed_chats": pinned_ids(pins, f"{up}_ALLOWED_CHATS"),
            "allowed_users": pinned_ids(pins, f"{up}_ALLOWED_USERS"),
            "allow_bots": "none",
            "unauthorized_dm_behavior": "ignore"}


def managed_config(pins):
    """The managed config.yaml as root writes it, as Hermes reads it."""
    cfg = {}
    for key, value in MANAGED_CONFIG:
        node = cfg
        parts = key.split(".")
        for part in parts[:-1]:
            node = node.setdefault(part, {})
        node[parts[-1]] = value
    cfg["platforms"] = {p: {"extra": managed_extra(p, pins)} for p in MANAGED_PLATFORMS}
    return cfg


def parse_pins(text):
    """{name: value} of a managed .env as root writes it (app.sh, hermes_managed_compose): MANAGED_MARKER
    first, then NAME=value lines. ValueError on any other line; Stale when the marker is missing."""
    lines = text.splitlines()
    if not lines or lines[0] != MANAGED_MARKER:
        raise Stale()
    out = {}
    for number, line in enumerate(lines[1:], 2):
        if not line.strip() or line.startswith("#"):
            continue
        m = PIN_LINE.fullmatch(line) or HASH_LINE.fullmatch(line)
        if not m:
            raise ValueError(f"line {number}")
        out[m.group(1)] = m.group(2)
    return out


class Stale(ValueError):
    """A managed .env without MANAGED_MARKER: one an earlier version wrote."""


def read_managed(environ, base=None, owner=0, read_only=None, load_yaml=None):
    """(pins, faults, config) of the server's pinned settings: HERMES_MANAGED_DIR in the container's
    environment names MANAGED_DIR, a folder holding a .env and a config.yaml, each a regular file (no
    link) of root's (owner) that no one else may write, on a read-only mount; the .env in parse_pins's
    format, the config.yaml a mapping (load_yaml, YAML's safe_load). pins or config is None when that
    file could not be read; faults say each fault, with what to do."""
    base = MANAGED_DIR if base is None else base
    where = str(environ.get(MANAGED_ENV) or "")
    if where != base:
        said = "not set" if not where else f"not {base}"
        return None, [f"the server's pinned settings are not in place (HERMES_MANAGED_DIR is {said} in the agent's "
                      "container); run rc update"], None
    if load_yaml is None:
        load_yaml = importlib.import_module("yaml").safe_load
    faults = []
    try:
        folder = os.lstat(base)
    except FileNotFoundError:
        return None, [f"the server's pinned settings ({base} in the agent's container) are missing; run rc update"], None
    if not stat.S_ISDIR(folder.st_mode) or folder.st_uid != owner or folder.st_mode & 0o022:
        faults.append("the server's pinned settings folder is not root's alone; run rc update")
    out = {}
    for name in (".env", "config.yaml"):
        path = os.path.join(base, name)
        out[name] = None
        try:
            st = os.lstat(path)
        except FileNotFoundError:
            faults.append(f"the server's pinned settings ({path} in the agent's container) are missing; run rc update")
            continue
        if not stat.S_ISREG(st.st_mode) or st.st_uid != owner or st.st_mode & 0o022:
            faults.append(f"the server's pinned settings file {name} is not root's alone; run rc update")
            continue
        try:
            data = read_regular(path).decode("utf-8")
            if name == ".env":
                out[name] = parse_pins(data)
            else:
                cfg = load_yaml(data)
                if not isinstance(cfg, dict):
                    raise ValueError("not a mapping")
                out[name] = cfg
        except Stale:
            faults.append(f"the server's pinned settings ({name}) were written by an earlier version; run rc update")
        except (OSError, ValueError, Unstable) as e:
            later_if_transient(e)
            faults.append(f"the server's pinned settings ({name}) cannot be read ({type(e).__name__}); run rc update")
        except Exception as e:  # noqa: BLE001 - a YAML error: a file root did not write
            faults.append(f"the server's pinned settings ({name}) cannot be read ({type(e).__name__}); run rc update")
    if read_only is None:
        def read_only(p):
            return bool(os.statvfs(p).f_flag & os.ST_RDONLY)
    if not faults and not read_only(base):
        faults.append("the server's pinned settings are not read-only in the agent's container; run rc update")
    return out[".env"], faults, out["config.yaml"]


def pinned_value_ok(name, value, pins):
    """Whether value is one root writes for name in the managed .env."""
    if name in MANAGED_FIXED:
        return value == MANAGED_FIXED[name]
    if name in MANAGED_PASSWORD:
        password = [pins.get(n, "") for n in MANAGED_PASSWORD]
        if not any(password):
            return True
        user, plain, hashed, secret = password
        return bool(rules.USERNAME.fullmatch(user) and not plain and PASSWORD_HASH.fullmatch(hashed)
                    and PASSWORD_SECRET.fullmatch(secret))
    if not ACCESS_NAME.fullmatch(name):
        return False
    kind = managed_kind(name)
    if kind == "allow_all":
        return value == "false"
    if kind == "bots":
        return value == "none"
    if kind == "policy":
        return value == ""
    return value == "" or bool(LIST_VALUE.fullmatch(value))


def managed_reasons(b, environ):
    """The reasons the server's pinned settings are not what root writes, judged by the main home's
    check: read_managed's faults, a name of MANAGED_FIXED, MANAGED_PASSWORD, MANAGED_FLOOR or Hermes's
    registry (ACCESS_NAME) the .env misses, a value root does not write, and a managed config.yaml other
    than managed_config's for the .env's lists. Then every home's check, its profiles' too, reads its own
    .env against the pins: an access name there has no effect (the pin wins) and gets a note on stderr,
    never a refusal, unless env_reasons says it opens a door (an allow-all, other bots, a policy that
    lets strangers in), which is refused as before; a fixed key keeps the reason env_reasons gives it."""
    pins, faults, cfg = b.managed_file(environ)
    profile = bool(flag("VPS_APPS_PROFILE"))
    reasons = [] if profile else list(faults)
    if pins is None:
        return reasons
    if not profile:
        names = set(MANAGED_FIXED) | set(MANAGED_PASSWORD) | set(MANAGED_FLOOR)
        names |= {n for n in b.access_names() if ACCESS_NAME.fullmatch(n)}
        missing = sorted(names - set(pins))
        if missing:
            more = f" and {len(missing) - 5} more" if len(missing) > 5 else ""
            reasons.append(f"the server's pinned settings miss {', '.join(missing[:5])}{more}, which Hermes Agent reads; "
                           "run rc update")
        for name in sorted(pins):
            if not pinned_value_ok(name, pins[name], pins):
                reasons.append(f"the server's pinned settings set {name} to a value the server does not write; run rc update")
        if cfg is not None:
            want = managed_config(pins)
            said = len(reasons)
            for key, value in MANAGED_CONFIG:
                if not same(get(cfg, key), value):
                    reasons.append(f"the server's pinned settings do not pin {key} to {text(value)}; run rc update")
            for platform in MANAGED_PLATFORMS:
                if get(cfg, f"platforms.{platform}") != want["platforms"][platform]:
                    reasons.append(f"the server's pinned settings do not pin platforms.{platform} as the server writes it; "
                                   "run rc update")
            if len(reasons) == said and cfg != want:
                reasons.append("the server's pinned settings hold a config.yaml the server does not write; run rc update")
    env = b.env()
    for name in sorted(pins):
        raw = env.get(name)
        if not isinstance(raw, str) or not raw.strip():
            continue
        if ACCESS_NAME.fullmatch(name):
            said = [] if managed_kind(name) == "list" else env_reasons({name: raw})
            if said:
                reasons += said
            elif allow_set(raw) - {""} != allow_set(pins[name]) - {""}:
                print(NOTE + LIST_NOTE.format(name=name), file=sys.stderr)
            continue
        if word(raw) != word(pins[name]):
            reasons += env_reasons({name: raw})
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
        if name == "api_server":
            reasons += api_server_reasons(conf, where)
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


def api_server_reasons(conf, where):
    """The API server turned on: on loopback in the container, with a key of API_KEY_MIN characters."""
    reasons = []
    if not LOOPBACK.fullmatch(str(conf.get("host", "127.0.0.1")).strip()):
        reasons.append(f"the API server would listen beyond loopback (api_server{where}); set its host to 127.0.0.1 "
                       "(platforms.api_server.extra.host or API_SERVER_HOST)")
    if not isinstance(conf.get("key_len"), int) or conf["key_len"] < API_KEY_MIN:
        reasons.append(f"the API server's key is shorter than {API_KEY_MIN} characters (API_SERVER_KEY{where}); "
                       "set one with openssl rand -hex 32")
    return reasons


def webapp_reasons(merged, env, environ, found):
    """The Webapp turned on, as this server serves it (webapp_mode): its own address and port, in
    public mode its public URL, the proxy as its only trusted proxy and Nous Portal or OIDC alone to
    sign in; in private mode no public URL and no trusted proxy."""
    if not truthy(get(merged, "webapp.enabled")):
        return []
    mode, address, proxy, url = webapp_mode(environ)
    if mode in ("off", "invalid"):
        return ["the Webapp is turned on (webapp.enabled), and this server serves it neither public nor private; "
                "turn it on from the server page or with rc hermes webapp public, or set webapp.enabled to false"]
    reasons = []
    if str(get(merged, "webapp.host") or "").strip() != address:
        reasons.append(f"the Webapp listens on another address than its network's (webapp.host must be {address})")
    if str(get(merged, "webapp.port")).strip() != str(WEBAPP_PORT):
        reasons.append(f"the Webapp listens on another port (webapp.port must be {WEBAPP_PORT})")
    public_url = str(get(merged, "webapp.public_url") or "").strip().rstrip("/")
    proxies = get(merged, "dashboard.trusted_proxies")
    if mode == "public":
        if public_url != url:
            reasons.append(f"the Webapp's public address is not this server's (webapp.public_url must be {url})")
        if proxies != [proxy]:
            reasons.append(f"the Webapp trusts other proxies than this server's (dashboard.trusted_proxies must be [{proxy}])")
        if not found & {"nous", "oidc"}:
            reasons.append("the Webapp is on the public address without a sign-in through Nous Portal or your own "
                           "OIDC provider; set one up on the server page")
        if "password" in found:
            reasons.append("a password sign-in is set (dashboard.basic_auth or HERMES_DASHBOARD_BASIC_AUTH_*), and the "
                           "public address takes only Nous Portal or your own OIDC provider; remove it, or use the "
                           "Webapp in private mode")
        if "token" in found:
            reasons.append("a token sign-in is set (HERMES_DASHBOARD_SESSION_TOKEN or HERMES_DASHBOARD_DRAIN_SECRET), and "
                           "the public address takes only Nous Portal or your own OIDC provider; remove it")
    else:
        if public_url:
            reasons.append("the Webapp has a public address in private mode (webapp.public_url must be empty)")
        if proxies not in (None, []):
            reasons.append("the Webapp trusts a proxy in private mode (dashboard.trusted_proxies must be empty)")
    return reasons


def read_snapshot():
    """MODEL_SNAPSHOT as model_save wrote it, None when there is none or it is of another shape."""
    try:
        state = json.loads(read_regular(MODEL_SNAPSHOT))
    except (OSError, ValueError, Unstable):
        return None
    return state if isinstance(state, dict) and set(state) == {"model", "active_provider"} else None


def model_save(b):
    """The agent's AI provider (Hermes.model_state) kept in MODEL_SNAPSHOT, 0600, written whole. A
    snapshot already there is kept: a sign-in before this one was cut off before it put the provider
    back (the root unit stopped, or the agent restarted), so it holds the provider from before both."""
    if read_snapshot() is not None:
        return
    state = b.model_state()
    tmp = MODEL_SNAPSHOT + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(state, f)
    os.replace(tmp, MODEL_SNAPSHOT)


def model_restore(b):
    """The AI provider model_save kept, put back where the Nous Portal sign-in set it (NOUS_PROVIDER)
    since: config.yaml's model block only while its provider is still Nous Portal's, the auth store's
    active provider only while it is still Nous Portal. A change made by hand meanwhile (rc hermes
    setup over SSH, during the sign-in's wait) is kept. The snapshot is dropped once that is done; when
    reading or writing the provider raised, it is kept (and the error raised), so the next apply or
    start tries again. Returns what changed, [] when nothing did or there is no snapshot. Run after
    every sign-in and at every start of the agent (start), so a sign-in that was cut off is put back
    too."""
    state = read_snapshot()
    if state is None:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(MODEL_SNAPSHOT)
        return []
    now = b.model_state()
    put = {}
    model = now.get("model")
    if isinstance(model, dict) and model.get("provider") == NOUS_PROVIDER and model != state["model"]:
        put["model"] = state["model"]
    if now.get("active_provider") == NOUS_PROVIDER and state["active_provider"] != NOUS_PROVIDER:
        put["active_provider"] = state["active_provider"]
    changed = b.restore_model_state(put) if put else []
    with contextlib.suppress(FileNotFoundError):
        os.unlink(MODEL_SNAPSHOT)
    return changed


def check(b, environ):
    """The reasons the agent must not start, [] when there is none. environ is the container's
    environment; Hermes's .env overrides it, as Hermes loads it (override=True). The settings as
    written are checked first, then as Hermes's own loader resolves them, then every profile. Run with
    every upstream name resolved (main: Hermes.resolve_all), so whatever Hermes's code raises while it
    reads the settings (an AttributeError on "security: 5" included) is a refusal; so is an ImportError
    raised inside one of Hermes's own functions (a lazy import in load_gateway_config): that fails
    closed. Raises Unchecked when a name it uses is gone, or a profile's own check could not run.
    A home whose files the check will not read (file_reasons: a FIFO, a device, a link at
    config.yaml) is refused for them, with no code of Hermes run on it; its profiles are still
    checked."""
    reasons = file_reasons()
    if reasons:
        for name, found in b.profile_reasons():
            reasons += [f"in the profile {name}: {r}" for r in found]
        return reasons
    try:
        backend = word(b.config_backend())
    except Unchecked:
        raise
    except (Exception, SystemExit) as e:  # noqa: BLE001 - a .env Hermes cannot load is a refusal
        later_if_transient(e)
        return [f"Hermes's .env cannot be read ({type(e).__name__}), so the settings could not be checked"]
    if backend not in ("", "file"):
        # Nothing more is loaded: a remote backend fetches its settings as soon as it boots.
        reasons = [CONFIG_BACKEND_REASON]
        for name, found in b.profile_reasons():
            reasons += [f"in the profile {name}: {r}" for r in found]
        return reasons
    try:
        env, whence = b.launch_env(environ)
    except Unchecked:
        raise
    except (Exception, SystemExit) as e:  # noqa: BLE001 - an environment Hermes cannot build is a refusal
        later_if_transient(e)
        return [f"Hermes's .env, .op.env or config.yaml cannot be read ({type(e).__name__}), so the settings could "
                "not be checked"]
    try:
        pinned = b.managed_file(environ)[0] or {}
        # The pinned allow-lists as Hermes applies them, last: one in the agent's own settings has no
        # effect, and managed_reasons notes it.
        env = dict(env, **{k: v for k, v in pinned.items() if ACCESS_NAME.fullmatch(k) and managed_kind(k) == "list"})
        reasons = raw_reasons(b.raw(), b.merged())
        reasons += lockdown_reasons(b.merged())
        reasons += webapp_reasons(b.merged(), env, environ, signins(b, {**env, **pinned}))
    except Unchecked:
        raise
    except (Exception, SystemExit) as e:  # noqa: BLE001 - a file Hermes would run on defaults
        later_if_transient(e)
        reasons = [f"config.yaml cannot be read ({type(e).__name__}); Hermes would run on its defaults"]
    reasons += env_reasons(env, whence=whence)
    try:
        reasons += managed_reasons(b, environ)
    except Unchecked:
        raise
    except (Exception, SystemExit) as e:  # noqa: BLE001 - pins that cannot be judged are no pins
        later_if_transient(e)
        reasons.append(f"the server's pinned settings could not be checked ({type(e).__name__})")
    try:
        reasons += b.pairing_reasons()
    except Unchecked:
        raise
    except (Exception, SystemExit) as e:  # noqa: BLE001 - a store that cannot be judged may let someone in
        later_if_transient(e)
        reasons.append(f"the pairing stores could not be checked ({type(e).__name__})")
    try:
        reasons += resolved_reasons(b.resolved())
    except Unchecked:
        raise
    except (Exception, SystemExit) as e:  # noqa: BLE001 - any failure to load is a refusal
        later_if_transient(e)
        reasons.append(f"Hermes could not load its gateway settings, so they could not be checked ({type(e).__name__})")
    for name, found in b.profile_reasons():
        reasons += [f"in the profile {name}: {r}" for r in found]
    out = []
    for r in reasons:
        if r not in out:
            out.append(r)
    return out


# The files of a home the check reads, through Hermes's own code or this file's (its settings, its
# keys, its providers' sign-ins, the Webapp's sign-in registration, the AI provider kept for a Nous
# Portal sign-in), relative to the home. The watch's routine run (fingerprint) compares these with
# those of its last full check that passed, so a file the check reads belongs here. Not covered
# between two full checks (one a day, and at every start and apply): what the check reads outside
# these files and the managed layer and pairing stores it adds (_fingerprint), such as plugins/ and its
# code, or the image's own files. The watch catches settings that drifted, not an agent that turned hostile: the
# agent can change anything in its container, this file's reading of it included.
CHECKED_FILES = ("config.yaml", ".env", ".op.env", "auth.json", "gateway.json", REGISTRATION, ".vps-apps-model.json")
# The largest file the fingerprint reads; a larger one, or one that is not a regular file (a FIFO, a
# device, a directory), makes it empty, so the watch runs the full check.
FINGERPRINT_MAX = 4 * 1024 * 1024


class Unstable(Exception):
    """A file the fingerprint (and Hermes.raw) will not read."""


def read_regular(path, limit=None):
    """The bytes of path, opened without blocking (a FIFO) and read only when it is a regular file of
    limit bytes at most (FINGERPRINT_MAX; never /dev/zero). Raises FileNotFoundError, OSError, or
    Unstable for a file of another kind or a larger one."""
    limit = FINGERPRINT_MAX if limit is None else limit
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOCTTY)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size > limit:
            raise Unstable(path)
        with os.fdopen(fd, "rb", closefd=False) as f:
            data = f.read(limit + 1)
    finally:
        os.close(fd)
    if len(data) > limit:
        raise Unstable(path)
    return data


# The reason a profiles folder that is a link is refused: every profile in what it points to is one
# Hermes's gateway serves, and neither the check nor harden goes through it. The way out works with
# Hermes v1.0.8's gateway, which builds a profile removed while it runs again within seconds, and
# whose `hermes profile delete` does not take a link (checked on the real image): the link removed
# while the agent is stopped, then the agent started again.
PROFILES_LINK = ("profiles is a link to another folder: Hermes serves the profiles there, and their "
                 "lock-down is never written through a link; remove the link while the agent is stopped "
                 "(docker stop vps-apps-hermes-hermes-1, then rc restart), or put a real folder there")
# The reason a profile that is a link is refused: Hermes's gateway serves what it points to, and
# harden never writes through it. The way out as for PROFILES_LINK.
PROFILE_LINK = ("the profile is a link to another folder: Hermes serves what it points to, and its "
                "lock-down is never written through a link; remove the link while the agent is stopped "
                "(docker stop vps-apps-hermes-hermes-1, then rc restart), or put a real folder there")


def file_reasons():
    """Refusals for the files of this home the check reads (CHECKED_FILES) that it will not hand to
    Hermes's code: one that is not a regular file (a FIFO would block the check, a device fill its
    memory), and a link at config.yaml, the file harden writes; in a profile's own process, a home
    that is itself a link, and in the home's, a profiles folder that is a link; and one over
    FINGERPRINT_MAX. Run before any code of Hermes is loaded
    (main), since Hermes's own loaders open these files plainly: a FIFO at gateway.json held the
    watch in fifo_open for the unit's 15 minutes (live test 3). A link to a regular file elsewhere
    is read as Hermes reads it. A file that is missing or cannot be looked at is left to Hermes's own
    reading, which says it."""
    if flag("VPS_APPS_PROFILE") and os.path.islink(HERMES_HOME):
        return [PROFILE_LINK]
    reasons = []
    if not flag("VPS_APPS_PROFILE") and os.path.islink(os.path.join(HERMES_HOME, "profiles")):
        reasons.append(PROFILES_LINK)
    for rel in CHECKED_FILES:
        path = os.path.join(HERMES_HOME, rel)
        try:
            if rel == "config.yaml" and os.path.islink(path):
                reasons.append("config.yaml is a link to another file: the lock-down is written into "
                               "config.yaml itself, never through a link; put the file itself there")
                continue
            st = os.stat(path)
        except OSError:
            continue
        mode, size = st.st_mode, st.st_size
        if not stat.S_ISREG(mode):
            reasons.append(f"{rel} is not a regular file (a FIFO, a device or a folder), so it was not "
                           "read and the settings could not be checked; put the file there, or remove it")
        elif size > FINGERPRINT_MAX:
            reasons.append(f"{rel} is larger than {FINGERPRINT_MAX} bytes, more than any setting needs, so it "
                           "was not read and the settings could not be checked; make it smaller")
    return reasons


def fingerprint():
    """The SHA-256 of what the check reads: CHECKED_FILES in the home and in each profile, the list
    of profiles, this file and rules.py, and the container's environment. Reads no code of Hermes,
    so it costs a fraction of a second where the check costs many (app.sh, hermes_watch). "" when a
    file is one it does not read (Unstable): then the watch runs the full check."""
    try:
        return _fingerprint()
    except Unstable:
        return ""


def _fingerprint():
    h = hashlib.sha256()

    def add(label, data):
        label = label.encode("utf-8", "surrogateescape")
        h.update(len(label).to_bytes(4, "big") + label + len(data).to_bytes(8, "big") + data)

    def content(path):
        # read_regular: the watch holds the lock meanwhile, so nothing may block or fill the memory.
        try:
            return b"file\0" + read_regular(path)
        except FileNotFoundError:
            return b"missing"
        except OSError as e:
            return b"unreadable\0" + type(e).__name__.encode()

    for path in (os.path.abspath(__file__), os.path.abspath(rules.__file__)):
        add(path, content(path))
    # The environment as the container gives it: CHECK_LATER is the watch's own flag, which the
    # routine run (the fingerprint command) does not have.
    environ = sorted((k, v) for k, v in start_env().items() if k != CHECK_LATER)
    add("environ", json.dumps(environ).encode("utf-8", "surrogateescape"))
    homes = [("", HERMES_HOME)]
    root = os.path.join(HERMES_HOME, "profiles")
    try:
        names = sorted(os.listdir(root))
    except FileNotFoundError:
        names = []
    except OSError as e:
        names = [f"unreadable {type(e).__name__}"]
    add("profiles", "\0".join(names).encode("utf-8", "surrogateescape"))
    homes += [(f"profiles/{name}/", os.path.join(root, name)) for name in names]
    for prefix, home in homes:
        for rel in CHECKED_FILES:
            add(prefix + rel, content(os.path.join(home, rel)))
        # The pairing stores (pairing_reasons): an approval written while the agent runs.
        for sub in PAIRING_STORES:
            store = os.path.join(home, *sub)
            try:
                entries = sorted(os.listdir(store)) if not os.path.islink(store) else ["link"]
            except FileNotFoundError:
                entries = ["missing"]
            except OSError as e:
                entries = [f"unreadable {type(e).__name__}"]
            rel = prefix + "/".join(sub)
            add(rel, "\0".join(entries).encode("utf-8", "surrogateescape"))
            for entry in entries:
                if entry.endswith("-approved.json") and not os.path.islink(os.path.join(store, entry)):
                    add(f"{rel}/{entry}", content(os.path.join(store, entry)))
    # The server's pinned settings: root rewrites them when the page or rc changes an allow-list.
    add("managed", content(os.path.join(MANAGED_DIR, ".env")))
    add("managed config", content(os.path.join(MANAGED_DIR, "config.yaml")))
    return h.hexdigest()


def guard_state():
    """The start guard's state, the first line of GUARD_FILE ("" when there is none)."""
    try:
        return read_regular(GUARD_FILE).decode("utf-8", "replace").split("\n", 1)[0].strip()
    except (OSError, Unstable):
        return ""


def watch(b, environ):
    """rc hermes watch's one question to the running agent (app.sh, hermes_watch), in one process,
    once the start guard passed (main asks guard_state first): the check's reasons and whether the
    Webapp is public and on, which the site's route follows."""
    out = {"guard": "passed", "reasons": [], "webapp": {"mode": "", "enabled": False}}
    out["reasons"] = check(b, environ)
    if not out["reasons"]:
        # Refused settings take the route down whatever the Webapp's state; read only once they pass,
        # and a read that fails now is a refusal, as in check.
        try:
            enabled = truthy(get(b.merged(), "webapp.enabled"))
        except Unchecked:
            raise
        except (Exception, SystemExit) as e:  # noqa: BLE001 - as check: a refusal
            later_if_transient(e)
            out["reasons"] = [f"config.yaml cannot be read ({type(e).__name__}); Hermes would run on its defaults"]
        else:
            out["webapp"] = {"mode": webapp_mode(environ)[0], "enabled": enabled}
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


def apply(b, req, environ=None):
    """(True, message) once the request is applied, else (False, message). The request is checked
    with rules.check first; a refused one changes nothing, and so does one of the sections the root
    unit runs itself (rules.HOST_SECTIONS). environ is the container's (the Webapp's mode). When Hermes's own code fails between two
    writes (it may exit on a value it refuses), the message says the settings may be partly applied.
    The message never holds a secret."""
    req, err = rules.check(req)
    if err:
        return False, err
    if req["section"] in rules.HOST_SECTIONS:
        return False, rules.MESSAGES["request"]
    try:
        return apply_checked(b, req, environ or {})
    except (Exception, SystemExit):  # noqa: BLE001 - whatever stopped it, say what it means
        return False, rules.MESSAGES["partial"]


def unset_present(b, env, pairs, environ=None):
    """Each (.env name, config.yaml key) of pairs taken away where it is set. A name the server pins is
    left: Hermes's writer refuses it, and the pin already overrides it (root empties a pinned sign-in
    itself, app.sh)."""
    raw = b.raw()
    pinned = b.managed_file(environ)[0] or {}
    for name, key in pairs:
        if name in env and name not in pinned:
            quiet(b.unset, name)
        if get(raw, key) is not None:
            quiet(b.unset, key)


# The sign-ins the public address takes, and what the page says when the last one would be taken
# away while the Webapp is public.
PUBLIC_SIGNINS = {
    "nous": "Sign-in through Nous Portal is the Webapp's only way in on its public address, so it stays. "
            "Switch the Webapp to private or off first, or set up sign-in through your own OIDC provider, "
            "then take this one away.",
    "oidc": "Sign-in through your OIDC provider is the Webapp's only way in on its public address, so it stays. "
            "Switch the Webapp to private or off first, or set up sign-in through Nous Portal, "
            "then take this one away.",
}


def apply_signin(b, req, env, environ):
    section = req["section"]
    if section == "oidc":
        saved = setting(env, OIDC_SETTINGS[1][0], get(b.merged(), OIDC_SETTINGS[1][1]))
        keep_secret = not req["client_secret"] and saved == req["client_id"]
        secret = env.get("HERMES_DASHBOARD_OIDC_CLIENT_SECRET", "") or str(get(b.raw(), OIDC_SETTINGS[2][1]) or "")
        # The .env's own spelling wins over config.yaml upstream, so it goes first; the secret is kept
        # in the .env only.
        unset_present(b, env, OIDC_SETTINGS, environ)
        quiet(b.set, OIDC_SETTINGS[0][1], req["issuer"])
        quiet(b.set, OIDC_SETTINGS[1][1], req["client_id"])
        secret = req["client_secret"] or (secret if keep_secret else "")
        if secret:
            quiet(b.set, "HERMES_DASHBOARD_OIDC_CLIENT_SECRET", secret)
        return True, "Sign-in through your OIDC provider is set up."
    provider = req["provider"]
    if provider in PUBLIC_SIGNINS and webapp_mode(environ)[0] == "public" and \
            signins(b, merged_env(b, environ)) & set(PUBLIC_SIGNINS) == {provider}:
        # The Webapp's only way in on its public address: taking it away would leave the running
        # Webapp on with a sign-in the agent no longer starts with. Nothing changes.
        return False, PUBLIC_SIGNINS[provider]
    if provider == "nous":
        b.remove_registration()
        unset_present(b, env, NOUS_SETTINGS, environ)
        return True, "Sign-in through Nous Portal is taken away."
    if provider == "oidc":
        unset_present(b, env, OIDC_SETTINGS, environ)
        return True, "Sign-in through your OIDC provider is taken away."
    # The pinned password (the managed .env) is root's to empty (app.sh, hermes_handle_locked); this
    # takes away one config.yaml or the .env still holds from before.
    unset_present(b, env, PASSWORD_SETTINGS, environ)
    return True, "The password sign-in is taken away."


def apply_checked(b, req, environ=None):
    env = b.env()
    section = req["section"]
    if section in ("oidc", "signin_remove"):
        return apply_signin(b, req, env, environ or {})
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
        # The token(s) alone: the allow-list is the managed .env's, which root wrote before this ran
        # (app.sh, hermes_handle_locked), and Hermes's writer refuses a managed name.
        for field, var in zip(fields, names["secrets"]):
            if req[field]:
                quiet(b.set, var, req[field])
        return True, f"{rules.PLATFORM_LABELS[section]} is set up for {len(req['allowed_users'])} allowed user(s)."
    # remove
    platform = req["platform"]
    names = rules.PLATFORM_ENV[platform]
    # The token(s) alone: root emptied the allow-list in the managed .env.
    for var in names["secrets"]:
        if var in env:
            quiet(b.unset, var)
    return True, f"{rules.PLATFORM_LABELS[platform]} is turned off."


def describe(b, environ=None):
    """The settings the page shows: the provider, the model, the custom address, which secrets are
    set (never their value), each allow-list, and the Webapp: its mode, whether it is on, the ways to
    sign in and the OIDC issuer and client id. Values that are not of the expected shape are left
    out, so the page has nothing to escape that Hermes did not write."""
    environ = environ or {}
    env, merged = b.env(), b.merged()
    # The allow-lists Hermes uses: the server's pinned ones (read_managed), the .env's without a file.
    pinned = b.managed_file(environ)[0]
    lists = pinned if pinned is not None else env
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
        users = [u.strip() for u in lists.get(names["users"], "").split(",")]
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
    full = merged_env(b, environ)
    issuer = setting(full, OIDC_SETTINGS[0][0], get(merged, OIDC_SETTINGS[0][1]))
    client_id = setting(full, OIDC_SETTINGS[1][0], get(merged, OIDC_SETTINGS[1][1]))
    out["webapp"] = {"mode": webapp_mode(environ)[0], "enabled": truthy(get(merged, "webapp.enabled")),
                     "signin": sorted(signins(b, full)),
                     "oidc_issuer": issuer if len(issuer) <= 300 and rules.ISSUER.fullmatch(issuer) else "",
                     "oidc_client_id": client_id if rules.CLIENT_ID.fullmatch(client_id) else ""}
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


def harden_reason(e):
    """The refusal for a harden that failed: the exception's type and, for a YAML error, its line;
    never its text, which can quote a value."""
    mark = getattr(e, "problem_mark", None)
    line = f", line {mark.line + 1}" if isinstance(getattr(mark, "line", None), int) else ""
    return (f"the lock-down settings could not be written into config.yaml ({type(e).__name__}{line}); "
            "Hermes would refuse to start on it too: fix config.yaml with rc hermes setup or over SSH")


def refused(_sig, _frame):
    """SIGTERM while a refused start waits: docker stop does not wait out the pause."""
    raise SystemExit(EX_CONFIG)


def start(args):
    """PID 1: as hermes, the AI provider a cut-off Nous Portal sign-in changed put back (model-restore,
    best effort), then harden and check; then exec Hermes's entrypoint with args. A check that refused
    the settings (EX_CONFIG) leaves its reasons in GUARD_FILE; a harden or a check that could not run
    leaves one that begins with UNCHECKED."""
    uid, gid = hermes_ids()
    env = dict(os.environ, HOME=HERMES_HOME, USER="hermes", LOGNAME="hermes")
    me = os.path.abspath(__file__)
    guard("checking")
    for step in ("model-restore", "harden", "check"):
        r = subprocess.run([sys.executable, "-I", me, step], user=uid, group=gid, extra_groups=[], env=env,
                           stdin=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, errors="replace")
        sys.stderr.write(r.stderr or "")
        if r.returncode != 0 and step != "model-restore":
            if step == "harden" and r.returncode == EX_SOFTWARE:
                reasons = [f"{UNCHECKED}: Hermes Agent's code is not what the lock-down knows"]
            elif step == "harden":
                reasons = ["the lock-down settings could not be written into config.yaml or a profile's "
                           "(Hermes's own writer failed on it; rc logs hermes names it): fix that config.yaml "
                           "with rc hermes setup or over SSH"]
            elif r.returncode == EX_CONFIG:
                reasons = [line.split(REFUSING, 1)[1] for line in (r.stderr or "").splitlines() if REFUSING in line]
            else:
                reasons = [f"{UNCHECKED}: the check could not run (exit {r.returncode}); rc logs hermes says why"]
            guard("refused", reasons or [UNCHECKED])
            print(f"vps-apps: Hermes Agent does not start: the {step} step failed. Fix the settings above "
                  "(rc hermes setup, or the server page); it tries again in a few minutes, or run rc restart.",
                  file=sys.stderr, flush=True)
            signal.signal(signal.SIGTERM, refused)
            time.sleep(REFUSED_WAIT)
            return EX_CONFIG
    guard("passed")
    os.execv(ENTRYPOINT, [ENTRYPOINT, *args])
    return 1


class TookTooLong(BaseException):
    """The alarm of time_limit: a BaseException, so no "except Exception" on the way swallows it."""


def time_limit(cmd="check"):
    """The seconds this run may take: VPS_APPS_CHECK_TIMEOUT (else CHECK_TIMEOUT), and PROFILE_TIMEOUT
    more for each profile the home has (each is checked in a process of its own), never more than
    CHECK_TIMEOUT_MAX unless VPS_APPS_CHECK_TIMEOUT alone says more. A profile's own process has no
    profiles of its own, and a command that checks no profile (fingerprint, describe, apply...)
    gets the base alone."""
    try:
        base = int(flag("VPS_APPS_CHECK_TIMEOUT") or CHECK_TIMEOUT)
    except ValueError:
        base = CHECK_TIMEOUT
    base = max(base, 1)
    if flag("VPS_APPS_PROFILE") or cmd not in ("check", "watch", "precheck", "harden"):
        return base
    root = os.path.join(HERMES_HOME, "profiles")
    count = 0
    try:
        if not os.path.islink(root):
            with os.scandir(root) as entries:
                count = sum(1 for e in entries if not e.name.startswith(".") and e.is_dir(follow_symlinks=False))
    except OSError:
        pass
    return min(base + PROFILE_TIMEOUT * count, max(base, CHECK_TIMEOUT_MAX))


def timed_out(cmd, limit, out=None, err=None):
    """The outcome of a run stopped after limit seconds: a refusal for the start's check, a try
    again (EX_TEMPFAIL) for the precheck and the watch, 1 for any other command."""
    why = f"the check took longer than {limit} seconds and was stopped (a file it reads may never answer)"
    if cmd == "check":
        return refuse(cmd, [f"{why}, so the settings are not known to be safe"], out, err)
    if cmd in ("watch", "precheck"):
        return later(cmd, f": {why}", out, err)
    print(f"hermesctl: {cmd} took longer than {limit} seconds and was stopped", file=err or sys.stderr)
    return 1


# Where hermes backup writes (backup): a folder Hermes leaves out of every archive (hermes_cli/backup.py,
# _EXCLUDED_DIRS, "backups"), so no backup holds an earlier one; -k keeps the newest BACKUP_KEEP there.
BACKUP_DIR = "backups"
BACKUP_KEEP = 3
BACKUP_NAME = re.compile(r"hermes-backup-[A-Za-z0-9._-]+\.zip")


def backup_prepare():
    """The folder the backups go to (HERMES_HOME/backups, 0700), made when missing, and the zips an
    earlier version left at the top of HERMES_HOME moved into it: each of those held every earlier one
    (live test 8), so an older one that the newest holds as an entry is removed, and every other one
    moved, the newest included (-k then keeps the newest BACKUP_KEEP). Returns what it did, a line
    each. Raises BackupRefused when backups is not a folder (a link, a file)."""
    import zipfile
    out = os.path.join(HERMES_HOME, BACKUP_DIR)
    try:
        os.mkdir(out, 0o700)
    except FileExistsError:
        pass
    st = os.lstat(out)
    if not stat.S_ISDIR(st.st_mode):
        raise BackupRefused(f"{out} is not a folder (a link or a file), so no backup was made; remove it")
    said = []
    top = sorted(n for n in os.listdir(HERMES_HOME) if BACKUP_NAME.fullmatch(n)
                 and stat.S_ISREG(os.lstat(os.path.join(HERMES_HOME, n)).st_mode))
    if not top:
        return said
    newest = top[-1]
    try:
        with zipfile.ZipFile(os.path.join(HERMES_HOME, newest)) as z:
            held = set(z.namelist())
    except (OSError, zipfile.BadZipFile):
        held = set()
    for name in top[:-1]:
        if name in held:
            os.unlink(os.path.join(HERMES_HOME, name))
            said.append(f"removed {name} (the newest backup holds it)")
        else:
            os.replace(os.path.join(HERMES_HOME, name), os.path.join(out, name))
            said.append(f"moved {name} into {BACKUP_DIR}")
    os.replace(os.path.join(HERMES_HOME, newest), os.path.join(out, newest))
    said.append(f"moved {newest} into {BACKUP_DIR}")
    return said


def backup():
    """hermes backup into HERMES_HOME/backups (backup_prepare first), the newest BACKUP_KEEP kept: this
    process becomes it (exec), so what it prints and its exit are hermes backup's own."""
    try:
        said = backup_prepare()
    except (BackupRefused, OSError) as e:
        print(f"Error: {e}")
        return 1
    for line in said:
        print(f"vps-apps: an earlier backup at the top of {HERMES_HOME}: {line}")
    sys.stdout.flush()
    os.execv(HERMES_BIN, [HERMES_BIN, "backup", "-o", os.path.join(HERMES_HOME, BACKUP_DIR), "-k", str(BACKUP_KEEP)])
    return 1


def main(argv):
    """_main with this file's settings read once, from the environment as it is now (flag)."""
    global _START
    _START = dict(os.environ)
    _FLAGS.clear()
    try:
        return _main(argv)
    finally:
        _START = None
        _FLAGS.clear()


def _main(argv):
    cmd = argv[0] if argv else ""
    if cmd == "start":
        # Never an alarm here: it would outlive the exec into Hermes's entrypoint. Each step it runs
        # is a process of this file with its own.
        return start(argv[1:])
    if cmd == "backup":
        # No alarm either: it would outlive the exec into hermes backup, which may take long.
        return backup()
    limit = time_limit(cmd)
    fired = []

    def alarm(_sig, _frame):
        fired.append(1)
        if len(fired) >= 3:
            # Swallowed twice by the code it interrupted: the outcome on the process's own streams
            # (Hermes's prints may be sent nowhere meanwhile), then the end, whatever is running.
            signal.setitimer(signal.ITIMER_REAL, 0)
            code = timed_out(cmd, limit, sys.__stdout__, sys.__stderr__)
            with contextlib.suppress(Exception):
                sys.__stdout__.flush()
                sys.__stderr__.flush()
            os._exit(code)
        raise TookTooLong

    # A signal handler can only be set in the main thread, which is where this file always runs; a
    # caller in another thread (a test) runs without the alarm.
    armed = threading.current_thread() is threading.main_thread()
    if armed:
        old = signal.signal(signal.SIGALRM, alarm)
        signal.setitimer(signal.ITIMER_REAL, limit, ALARM_AGAIN)
    # What a check says on stdout (the watch's JSON) is held until it is known the alarm never
    # fired: a run stopped part way says only that it was stopped.
    held = io.StringIO() if cmd in ("check", "watch", "precheck") else None
    try:
        with contextlib.redirect_stdout(held) if held is not None else contextlib.nullcontext():
            rc = run(cmd, argv)
        if fired:
            # The alarm fired and something swallowed it: whatever the run went on to say, it was
            # stopped, so it never passes.
            if armed:
                signal.setitimer(signal.ITIMER_REAL, 0)
            return timed_out(cmd, limit)
        if held is not None:
            sys.stdout.write(held.getvalue())
        return rc
    except TookTooLong:
        if armed:
            signal.setitimer(signal.ITIMER_REAL, 0)
        return timed_out(cmd, limit)
    finally:
        if armed:
            signal.setitimer(signal.ITIMER_REAL, 0)
            signal.signal(signal.SIGALRM, old)


def refuse(cmd, reasons, out=None, err=None):
    """The refusal of check, watch or precheck: each reason on stderr, the watch's JSON on stdout."""
    for r in reasons:
        print(f"{REFUSING}{r}", file=err or sys.stderr)
    if cmd == "watch":
        print(json.dumps({"guard": "passed", "reasons": reasons, "webapp": {"mode": "", "enabled": False}},
                         sort_keys=True), file=out or sys.stdout)
    return EX_CONFIG


def later(cmd, detail, out=None, err=None):
    """The precheck's or the watch's run that could not check the settings this time (EX_TEMPFAIL):
    LATER and detail on stderr, and for the watch its JSON with no reason and "unchecked" saying it."""
    said = f"{LATER}{detail}"
    print(f"vps-apps: {said}; try again", file=err or sys.stderr)
    if cmd == "watch":
        print(json.dumps({"guard": "passed", "reasons": [], "unchecked": said,
                          "webapp": {"mode": "", "enabled": False}}, sort_keys=True), file=out or sys.stdout)
    return EX_TEMPFAIL


def run(cmd, argv):
    """_run with the flags it sets (flag) gone again after it."""
    saved = dict(_FLAGS)
    try:
        return _run(cmd, argv)
    finally:
        _FLAGS.clear()
        _FLAGS.update(saved)


def _run(cmd, argv):
    if cmd in ("describe", "apply", "model-save", "model-restore") and (faults := file_reasons()):
        # As the check: no code of Hermes loaded on a file its loaders would block on (rc status
        # reads describe). apply's line goes to stdout, where the page reads it.
        print(f"hermesctl: {faults[0]}", file=sys.stdout if cmd == "apply" else sys.stderr)
        return 1
    if cmd in ("watch", "precheck"):
        _FLAGS[CHECK_LATER] = "1"
        return run_check(cmd)
    if cmd == "check":
        return run_check(cmd)
    return run_other(cmd)


def run_check(cmd):
    """check, watch or precheck."""
    if cmd == "precheck":
        _FLAGS[BEFORE_HARDEN] = "1"
    if cmd == "watch" and (state := guard_state()) != "passed":
        # Nothing to check: the agent's own start has not passed (yet).
        print(json.dumps({"guard": state, "reasons": [], "webapp": {"mode": "", "enabled": False}}, sort_keys=True))
        return 0
    # What the check reads, taken before it reads it: a change in between makes the next
    # routine run check again.
    seen = fingerprint() if cmd == "watch" else ""
    faults = file_reasons()
    if faults:
        # Before any code of Hermes is imported: its loaders open these files plainly.
        try:
            found = profiles_reasons()
        except (Unchecked, CheckLater):
            found = []
        return refuse(cmd, faults + [f"in the profile {n}: {r}" for n, rs in found for r in rs])
    try:
        # The import boundary: every upstream name, before any setting is read.
        try:
            b = backend()
        except ForeignBackend as e:
            # Nothing of Hermes's settings loaded (Hermes): the profiles are still checked, each in
            # its own process.
            try:
                found = profiles_reasons()
            except (Unchecked, CheckLater):
                found = []
            return refuse(cmd, [str(e)] + [f"in the profile {n}: {r}" for n, rs in found for r in rs])
        b.resolve_all()
        unwritten = []
        if cmd == "precheck":
            # As the start does: harden first, here (a profile's precheck runs its own). A harden
            # that fails is a fault of the settings (Hermes's writer refused a value, or config.yaml
            # does not parse), refused with its reason beside the check's: the start would refuse it
            # too.
            try:
                quiet(harden, b, start_env())
            except (Unchecked, ImportError):
                raise
            except (Exception, SystemExit) as e:  # noqa: BLE001 - said, as the start says it
                later_if_transient(e)
                unwritten = [harden_reason(e)]
        out = quiet(watch if cmd == "watch" else check, b, start_env())
        if unwritten:
            out = unwritten + [r for r in out if r not in unwritten]
    except (Unchecked, ImportError) as e:
        said = f"{UNCHECKED}: Hermes Agent's code is not what this check knows ({e})"
        print(f"vps-apps: {said}", file=sys.stderr)
        if cmd == "watch":
            print(json.dumps({"guard": "passed", "reasons": [], "unchecked": said,
                              "webapp": {"mode": "", "enabled": False}}, sort_keys=True))
        return EX_SOFTWARE
    except (Exception, SystemExit) as e:  # noqa: BLE001 - never a traceback the watch reads as "nothing changed"
        # A fault of the moment is a try again for the precheck and the watch (CHECK_LATER); anything
        # else a refusal with its reason, the precheck's included: only a name of Hermes's code that
        # does not resolve (above) is unchecked.
        if flag(CHECK_LATER) and transient(e):
            return later(cmd, f": {e}" if isinstance(e, CheckLater) else f" ({type(e).__name__})")
        if isinstance(e, CheckLater):
            reasons = [f"{e}, so the settings are not known to be safe"]
        else:
            reasons = [f"the check failed ({type(e).__name__}), so the settings are not known to be safe"]
        out = {"guard": "passed", "reasons": reasons, "webapp": {"mode": "", "enabled": False}} if cmd == "watch" else reasons
    reasons = out["reasons"] if cmd == "watch" else out
    for r in reasons:
        print(f"{REFUSING}{r}", file=sys.stderr)
    if cmd == "watch":
        if not reasons:
            out["fingerprint"] = seen
        print(json.dumps(out, sort_keys=True))
    return EX_CONFIG if reasons else 0


def run_names():
    """names: each access name Hermes's registry declares (Hermes.access_names), sorted, then each
    platform it knows as "platform:<name>", on stdout, nothing else: root keeps the ones of its own
    patterns and decides every value itself (app.sh, hermes_managed_write)."""
    try:
        b = backend()
        b.resolve_all()
        names = sorted(quiet(b.access_names))
        platforms = sorted(quiet(b.platform_names))
    except ForeignBackend:
        # No settings of Hermes's loaded (another config backend, which the check refuses): nothing
        # reported, so root pins its floor and the names already in its file.
        print("vps-apps: Hermes's settings use another config backend, so no names were read", file=sys.stderr)
        return 0
    except (Unchecked, ImportError) as e:
        print(f"vps-apps: {UNCHECKED}: Hermes Agent's code is not what this file knows ({e})", file=sys.stderr)
        return EX_SOFTWARE
    sys.stdout.write("".join(f"{n}\n" for n in names) + "".join(f"platform:{p}\n" for p in platforms))
    return 0


def run_other(cmd):
    if cmd == "harden":
        if file_reasons():
            # Nothing written in this home (the check refuses it, by name), and no code of Hermes
            # loaded; the profiles are still hardened, each in its own process.
            return 0 if flag("VPS_APPS_PROFILE") else harden_profiles()
        # Before the gateway starts (the start's harden, rc hermes setup): no approval, pending code or
        # rate limit is left in a store, without any code of Hermes's. The precheck does not remove
        # them (it runs beside the running agent); its check leaves out what this removes.
        clear_pairing()
        try:
            b = backend()
            b.resolve_all()
        except ForeignBackend:
            # Nothing written in this home (the check refuses it, by name), and no settings of
            # Hermes's loaded; the profiles are still hardened.
            return 0 if flag("VPS_APPS_PROFILE") else harden_profiles()
        except (Unchecked, ImportError) as e:
            print(f"vps-apps: {UNCHECKED}: Hermes Agent's code is not what the lock-down knows ({e})", file=sys.stderr)
            return EX_SOFTWARE
        quiet(harden, b, start_env())
        if flag("VPS_APPS_PROFILE"):
            return 0
        return harden_profiles()
    if cmd == "webapp-ready":
        return 0 if webapp_ready(start_env()) else 1
    if cmd == "names":
        return run_names()
    if cmd == "fingerprint":
        # The watch's routine run: the guard's state and what the check reads, without Hermes's code.
        print(json.dumps({"guard": guard_state(), "fingerprint": fingerprint()}, sort_keys=True))
        return 0
    if cmd == "apply":
        data = sys.stdin.read(rules.MAX_REQUEST + 1)
        try:
            req = json.loads(data) if len(data) <= rules.MAX_REQUEST else None
        except ValueError:
            req = None
        if not isinstance(req, dict):
            print(f"hermesctl: {rules.MESSAGES['request']}")
            return 2
        try:
            b = backend()
        except ForeignBackend as e:
            print(f"hermesctl: {e}")
            return 1
        ok, msg = quiet(apply, b, req, start_env())
        # The one line the root unit shows on the page (app.sh, hermes_message).
        print(f"hermesctl: {msg}")
        return 0 if ok else 1
    if cmd in ("describe", "model-save", "model-restore"):
        try:
            b = backend()
        except ForeignBackend as e:
            print(f"hermesctl: {e}", file=sys.stderr)
            return 1
    if cmd == "describe":
        settings = quiet(describe, b, start_env())
        print(json.dumps(settings, sort_keys=True))
        return 0
    if cmd == "model-save":
        quiet(model_save, b)
        return 0
    if cmd == "model-restore":
        try:
            changed = quiet(model_restore, b)
        except Exception as e:  # noqa: BLE001 - said, and the snapshot kept for the next try
            print(f"hermesctl: the AI provider could not be put back ({type(e).__name__}); its snapshot is kept for "
                  "the next try (the next apply or start)", file=sys.stderr)
            return 1
        if changed:
            print(f"hermesctl: restored {' and '.join(changed)}")
        return 0
    print("usage: hermesctl.py start <args...> | backup | harden | check | precheck | watch | fingerprint | webapp-ready | apply | describe | "
          "model-save | model-restore | names", file=sys.stderr)
    return 2


if __name__ == "__main__":
    code = main(sys.argv[1:])
    with contextlib.suppress(Exception):
        sys.stdout.flush()
        sys.stderr.flush()
    # os._exit, not sys.exit: a thread Hermes's code started and never ended must not hold the exit.
    os._exit(code)
