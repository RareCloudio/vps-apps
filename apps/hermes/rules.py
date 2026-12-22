"""The settings the Hermes Agent page takes, and the rule each value must meet.

Shared by page.py (the form, in the page's container) and hermesctl.py (inside the agent's
container, where a request is applied), so both judge every value the same way: the root unit
between them trusts nothing the page wrote, and hermesctl.py checks the request again with these
rules before it changes anything. Standard library only.

A request is one JSON object with a "section" and the fields of that section, nothing else:
  provider   provider, model, base_url, api_key   the AI provider the agent talks to
  telegram   token, allowed_users                 the Telegram bot and who may talk to it
  discord    token, allowed_users                 the Discord bot and who may talk to it
  slack      bot_token, app_token, allowed_users  the Slack app (Socket Mode) and who may use it
  remove     platform                             one chat platform turned off again
  webapp     mode                                 the Webapp public, private or off (the root unit)
  nous       (none)                               sign-in through Nous Portal registered (the root unit)
  nous_cancel  (none)                             the Nous Portal sign-in that waits, stopped (the root unit)
  signout    (none)                               every browser signed out of the Webapp (the root unit)
  oidc       issuer, client_id, client_secret,    sign-in through the customer's own OIDC provider;
             restricted                           restricted is "yes" when the customer says the
                                                  client signs in only their own accounts, which an
                                                  open provider's issuer needs (OPEN_ISSUERS)
  password   username, password                   a password sign-in, for private mode only
  signin_remove  provider                         one way to sign in taken away (nous, oidc, password)
An empty secret means "keep the one that is set" (the page never shows a secret back). A chat
platform always comes with at least one allowed user: the agent answers nobody else.
"""

import re

# The AI providers the page offers, with the name Hermes gives each (model.provider) and the
# variable its key is kept in (Hermes's own .env). "custom" is any OpenAI-compatible API: its
# address and key go in config.yaml (model.base_url, model.api_key), as Hermes documents for it
# (https://github.com/NousResearch/hermes-agent/blob/v1.0.8/website/docs/user-guide/docker.md).
PROVIDERS = {
    "openrouter": {"label": "OpenRouter", "hermes": "openrouter", "key_env": "OPENROUTER_API_KEY"},
    "openai": {"label": "OpenAI", "hermes": "openai-api", "key_env": "OPENAI_API_KEY"},
    "anthropic": {"label": "Anthropic", "hermes": "anthropic", "key_env": "ANTHROPIC_API_KEY"},
    "custom": {"label": "Any OpenAI-compatible API", "hermes": "custom", "key_env": None},
}
PLATFORMS = ("telegram", "discord", "slack")
PLATFORM_LABELS = {"telegram": "Telegram", "discord": "Discord", "slack": "Slack"}
# The variables Hermes reads for each chat platform (gateway/platform_env.py, v1.0.8): the secrets,
# then the allow-list.
PLATFORM_ENV = {
    "telegram": {"secrets": ("TELEGRAM_BOT_TOKEN",), "users": "TELEGRAM_ALLOWED_USERS"},
    "discord": {"secrets": ("DISCORD_BOT_TOKEN",), "users": "DISCORD_ALLOWED_USERS"},
    "slack": {"secrets": ("SLACK_BOT_TOKEN", "SLACK_APP_TOKEN"), "users": "SLACK_ALLOWED_USERS"},
}

# The largest request, in bytes (the page's form is at most 4096 bytes too).
MAX_REQUEST = 4096
# The most users one allow-list takes on the page. More can be added over SSH (rc hermes setup).
MAX_USERS = 20

MODEL = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:/@+-]{0,127}")
# What Hermes's "config set" would store as something other than the text typed: a boolean, null, a
# number (hermes_cli/config.py, _coerce_config_set_value, v1.0.8). Such a model name is refused, so the
# model Hermes reads is the one the page showed.
COERCED = re.compile(r"(?i:true|false|yes|no|on|off|null|none|nil|inf|infinity|nan)"
                     r"|[0-9][0-9_]*(?:\.[0-9_]*)?(?:[eE][+-]?[0-9]+)?|0[xXoObB][0-9A-Fa-f_]+")
# An API key: printable ASCII without spaces. Providers' keys differ too much for more.
API_KEY = re.compile(r"[\x21-\x7e]{8,512}")
BASE_URL = re.compile(r"https?://[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?(?:/[A-Za-z0-9._~%/-]*)?")
# http:// is taken only for an address on a private network or this machine, where there may be no
# certificate to check; anywhere else the key would cross the internet in clear text.
PRIVATE_HOST = re.compile(r"localhost|127(?:\.[0-9]{1,3}){3}|10(?:\.[0-9]{1,3}){3}"
                          r"|172\.(?:1[6-9]|2[0-9]|3[01])(?:\.[0-9]{1,3}){2}|192\.168(?:\.[0-9]{1,3}){2}")
# A bot token from BotFather: the bot's numeric id, a colon, and 35 characters today.
TELEGRAM_TOKEN = re.compile(r"[0-9]{8,15}:[A-Za-z0-9_-]{30,64}")
# A Telegram user id, the number @userinfobot shows.
TELEGRAM_USER = re.compile(r"[1-9][0-9]{4,14}")
# A Discord bot token: three base64url parts separated by dots.
DISCORD_TOKEN = re.compile(r"[A-Za-z0-9_-]{20,40}\.[A-Za-z0-9_-]{4,10}\.[A-Za-z0-9_-]{20,64}")
# A Discord user id (a snowflake), from Developer Mode's "Copy User ID".
DISCORD_USER = re.compile(r"[1-9][0-9]{16,19}")
SLACK_BOT = re.compile(r"xoxb-[A-Za-z0-9-]{20,250}")
SLACK_APP = re.compile(r"xapp-[A-Za-z0-9-]{20,250}")
# A Slack member id, from the profile's "Copy member ID".
SLACK_USER = re.compile(r"[UW][A-Z0-9]{8,12}")
USER_RULES = {"telegram": TELEGRAM_USER, "discord": DISCORD_USER, "slack": SLACK_USER}

# The Webapp's modes (app.sh, HERMES_WEBAPP): public at the server's HTTPS name behind its proxy,
# private (no route from the proxy: an SSH tunnel), or off.
WEBAPP_MODES = ("public", "private", "off")
# The ways to sign in to the Webapp the page sets up and takes away.
SIGNINS = ("nous", "oidc", "password")
# An OIDC issuer: https only, a name (not this machine), an optional port and path, no query.
ISSUER = re.compile(r"https://[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?(?:/[A-Za-z0-9._~%/-]*)?")
LOCAL_HOST = re.compile(r"(?i:localhost)|127(?:\.[0-9]{1,3}){3}|0\.0\.0\.0")
CLIENT_ID = re.compile(r"[A-Za-z0-9._:@/+=-]{1,256}")
# The issuers that sign in anyone with an account unless the customer restricts their client: Google's,
# and Microsoft Entra's multi-tenant ones (common, organizations, consumers, and the consumers
# tenant's own id). Such an issuer is taken only with restricted set: everyone the provider signs in
# gets the Webapp, and the agent runs commands for them. A provider of the customer's own (Authentik,
# Keycloak, an Okta or Auth0 tenant) signs in only the accounts it holds.
OPEN_ISSUER_HOSTS = ("accounts.google.com",)
ENTRA_HOST = "login.microsoftonline.com"
ENTRA_OPEN_TENANTS = ("common", "organizations", "consumers", "9188040d-6c67-4c5b-b112-36a304b66dad")
USERNAME = re.compile(r"[A-Za-z0-9._-]{1,32}")
# A password for the Webapp's password sign-in: printable ASCII, spaces too, 12 to 128 characters.
PASSWORD = re.compile(r"[\x20-\x7e]{12,128}")

FIELDS = {
    "provider": ("provider", "model", "base_url", "api_key"),
    "telegram": ("token", "allowed_users"),
    "discord": ("token", "allowed_users"),
    "slack": ("bot_token", "app_token", "allowed_users"),
    "remove": ("platform",),
    "webapp": ("mode",),
    "nous": (),
    "nous_cancel": (),
    "signout": (),
    "oidc": ("issuer", "client_id", "client_secret", "restricted"),
    "password": ("username", "password"),
    "signin_remove": ("provider",),
}
# The sections the root unit runs itself (app.sh); hermesctl.py applies every other one.
HOST_SECTIONS = ("webapp", "nous", "nous_cancel", "signout")

MESSAGES = {
    "provider": "Choose an AI provider.",
    "model": "Enter the model's name as your provider writes it, like anthropic/claude-sonnet-4.",
    "base_url": "Enter the API's address, like https://llm.example.com/v1. http:// works only for a private "
                "address (10.x, 172.16 to 172.31, 192.168.x).",
    "no_base_url": "Only a custom provider takes an address.",
    "api_key": "This is not an API key: paste the key your provider gave you.",
    "telegram_token": "This is not a Telegram bot token. BotFather gives it as digits, a colon and 35 characters.",
    "discord_token": "This is not a Discord bot token. Copy it from the Bot page of your Discord application.",
    "slack_bot": "This is not a Slack bot token. It starts with xoxb-.",
    "slack_app": "This is not a Slack app-level token. It starts with xapp-.",
    "telegram_users": "Enter your Telegram user id: the number @userinfobot shows. Separate more than one with commas.",
    "discord_users": "Enter your Discord user id: a number of 17 to 20 digits. Separate more than one with commas.",
    "slack_users": "Enter your Slack member id, like U012AB3CD4E. Separate more than one with commas.",
    "too_many_users": f"The page takes at most {MAX_USERS} users. Add more over SSH with rc hermes setup.",
    "platform": "Choose a chat platform.",
    "mode": "Choose public, private or off.",
    "issuer": "Enter your provider's issuer, an https:// address like https://auth.example.com/realms/home.",
    "open_issuer": "Google and Microsoft sign in anyone with an account unless you restrict this client to your own "
                   "accounts. Restrict it with your provider first (the steps are under the form), then tick the box "
                   "that says so.",
    "client_id": "Enter the client ID your provider gave you for this app.",
    "client_secret": "This is not a client secret: paste the one your provider gave you, or leave it empty.",
    "username": "Enter a user name: letters, digits, dots, dashes or underscores, at most 32.",
    "password": "Enter a password of 12 to 128 characters.",
    "signin": "Choose a way to sign in.",
    "request": "The request is not valid.",
    "partial": "The settings could not all be saved, so they may be partly applied. Send the form again.",
}


def parse_users(platform, text):
    """The user ids in text (separated by commas or spaces), in order, each once; None when any is
    not an id of the platform, there is none, or there are more than MAX_USERS."""
    rule = USER_RULES[platform]
    ids = []
    for part in re.split(r"[\s,]+", text.strip()):
        if not part:
            continue
        if not rule.fullmatch(part):
            return None
        if part not in ids:
            ids.append(part)
    if not ids or len(ids) > MAX_USERS:
        return None
    return ids


def users_error(platform, text):
    ids = [p for p in re.split(r"[\s,]+", text.strip()) if p]
    if len(set(ids)) > MAX_USERS and all(USER_RULES[platform].fullmatch(p) for p in ids):
        return MESSAGES["too_many_users"]
    return MESSAGES[platform + "_users"]


def open_issuer(issuer):
    """Whether issuer is one of a provider that signs in anyone with an account (OPEN_ISSUER_HOSTS,
    and Microsoft Entra's multi-tenant issuers)."""
    m = re.match(r"https://([^/:]+)(?::[0-9]+)?(/[^?#]*)?", issuer)
    if not m:
        return False
    host = m.group(1).lower().rstrip(".")
    if host in OPEN_ISSUER_HOSTS:
        return True
    tenant = (m.group(2) or "/").split("/")[1].lower()
    return host == ENTRA_HOST and tenant in ENTRA_OPEN_TENANTS


def _valid_base_url(url):
    m = BASE_URL.fullmatch(url) if len(url) <= 300 else None
    if not m:
        return False
    host = re.match(r"https?://([^/:]+)(?::([0-9]+))?", url)
    if host.group(2) is not None and not 1 <= int(host.group(2)) <= 65535:
        return False
    if url.startswith("http://"):
        name = host.group(1)
        if not PRIVATE_HOST.fullmatch(name) or any(int(o) > 255 for o in re.findall(r"[0-9]+", name)):
            return False
    return True


def check(req):
    """(request, None) when req is a request this app applies, with every value checked, else
    (None, message). req must have exactly the section's fields, each a string, or for
    allowed_users a list of strings."""
    if not isinstance(req, dict) or not isinstance(req.get("section"), str):
        return None, MESSAGES["request"]
    section = req["section"]
    if section not in FIELDS or set(req) != {"section", *FIELDS[section]}:
        return None, MESSAGES["request"]
    for field in FIELDS[section]:
        value = req[field]
        if field == "allowed_users":
            if not isinstance(value, list) or not all(isinstance(v, str) for v in value):
                return None, MESSAGES["request"]
        elif not isinstance(value, str):
            return None, MESSAGES["request"]
    if section == "provider":
        if req["provider"] not in PROVIDERS:
            return None, MESSAGES["provider"]
        if not MODEL.fullmatch(req["model"]) or COERCED.fullmatch(req["model"]):
            return None, MESSAGES["model"]
        if req["provider"] == "custom":
            if not _valid_base_url(req["base_url"]):
                return None, MESSAGES["base_url"]
        elif req["base_url"]:
            return None, MESSAGES["no_base_url"]
        if req["api_key"] and not API_KEY.fullmatch(req["api_key"]):
            return None, MESSAGES["api_key"]
    elif section in PLATFORMS:
        ids = req["allowed_users"]
        if not ids or len(ids) > MAX_USERS or len(set(ids)) != len(ids) or \
                not all(USER_RULES[section].fullmatch(i) for i in ids):
            return None, MESSAGES[section + "_users"]
        if section == "telegram" and req["token"] and not TELEGRAM_TOKEN.fullmatch(req["token"]):
            return None, MESSAGES["telegram_token"]
        if section == "discord" and req["token"] and not DISCORD_TOKEN.fullmatch(req["token"]):
            return None, MESSAGES["discord_token"]
        if section == "slack":
            if req["bot_token"] and not SLACK_BOT.fullmatch(req["bot_token"]):
                return None, MESSAGES["slack_bot"]
            if req["app_token"] and not SLACK_APP.fullmatch(req["app_token"]):
                return None, MESSAGES["slack_app"]
    elif section == "remove":
        if req["platform"] not in PLATFORMS:
            return None, MESSAGES["platform"]
    elif section == "webapp":
        if req["mode"] not in WEBAPP_MODES:
            return None, MESSAGES["mode"]
    elif section == "oidc":
        issuer = req["issuer"]
        host = re.match(r"https://([^/:]+)", issuer)
        if len(issuer) > 300 or not ISSUER.fullmatch(issuer) or LOCAL_HOST.fullmatch(host.group(1)):
            return None, MESSAGES["issuer"]
        if not CLIENT_ID.fullmatch(req["client_id"]) or COERCED.fullmatch(req["client_id"]):
            return None, MESSAGES["client_id"]
        if req["client_secret"] and not API_KEY.fullmatch(req["client_secret"]):
            return None, MESSAGES["client_secret"]
        if req["restricted"] not in ("", "yes"):
            return None, MESSAGES["request"]
        if open_issuer(issuer) and req["restricted"] != "yes":
            return None, MESSAGES["open_issuer"]
    elif section == "password":
        if not USERNAME.fullmatch(req["username"]):
            return None, MESSAGES["username"]
        if not PASSWORD.fullmatch(req["password"]):
            return None, MESSAGES["password"]
    elif section == "signin_remove":
        if req["provider"] not in SIGNINS:
            return None, MESSAGES["signin"]
    return dict(req), None


def from_form(section, form):
    """(request, None) from a page form of the section, else (None, message). Surrounding spaces
    go; the allow-list text becomes a list of ids."""
    if section not in FIELDS:
        return None, MESSAGES["request"]
    req = {"section": section}
    for field in FIELDS[section]:
        req[field] = form.get(field, "").strip()
    if section == "provider" and req["provider"] != "custom":
        req["base_url"] = ""
    if section == "provider" and req["provider"] == "custom" and req["base_url"].endswith("/"):
        req["base_url"] = req["base_url"].rstrip("/")
    if section in PLATFORMS:
        ids = parse_users(section, req["allowed_users"])
        if ids is None:
            return None, users_error(section, req["allowed_users"])
        req["allowed_users"] = ids
    return check(req)
