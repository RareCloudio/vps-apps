#!/usr/bin/env python3
"""The Hermes Agent setup page: https://<host>/_server/ on a Hermes Agent server.

Hermes Agent (https://github.com/NousResearch/hermes-agent) is an AI agent the customer talks to
from a chat app and from its own Webapp, which the server serves at https://<host>/ once a way to sign
in to it is set up (app.sh says how). This page is where the customer sets it up without SSH, and gets
back in when the Webapp does not let them: an AI provider's key and model, a Telegram, Discord or
Slack bot with the users allowed to talk to it, the Webapp's mode (public, private or off) and its
sign-in (Nous Portal, their own OIDC provider, or a password in private mode), signing every browser
out of it, and how to tighten the server's own SSH login.

The login, the sessions and CSRF are the shared server page's (apps/_page-common/pagelib.py):
nothing shows without a session, and a session needs the server's root password. The page runs as
the unprivileged user vps-apps-page on a read-only root filesystem, with no capabilities and no
Docker socket, and does three things only:
  - it shows the settings the root unit on the host last read from the agent (/status/status.json,
    mounted read-only): the provider, the model, which secrets are set (never a secret itself) and
    each allow-list;
  - it shows one form per part (the AI provider, Telegram, Discord, Slack, a "turn off" button per
    chat platform, the Webapp's mode and each way to sign in), each small enough for the shared form
    parser, and checks each value with rules.py;
  - it writes a valid request as one 0600 JSON file, /inbox/request, which a systemd path unit on the
    host picks up (apps/hermes/apply.sh). The agent's container checks it again with the same rules.
A secret goes from the form to that file only: the page never shows one back, not even after an
error. Standard library only. No JavaScript.
"""

import html
import json
import os
import re
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
# The shared page library, mounted beside this file's directory (apps/_page-common), as in the repo,
# and the rules, mounted beside this file.
sys.path.insert(0, os.path.join(HERE, "..", "_page-common"))
sys.path.insert(0, HERE)
import pagelib  # noqa: E402
import rules  # noqa: E402

INBOX = os.environ.get("HERMES_PAGE_INBOX", "/inbox")
STATUS = os.environ.get("HERMES_PAGE_STATUS", "/status/status.json")
BIND = os.environ.get("HERMES_PAGE_BIND", "0.0.0.0")
# The page's path: the Webapp has the rest of the site (app.sh, hermes_sync_route).
PREFIX = "/_server"
# The Webapp's address, https://<the server's own name> (compose.yml).
WEBAPP_URL = os.environ.get("VPS_APPS_WEBAPP_URL", "")
# Where the Webapp listens on its network (app.sh, VA_HERMES_WEB_ADDRESS): the SSH tunnel of private
# mode goes there.
WEBAPP_ADDRESS = "172.30.255.2"
WEBAPP_PORT = 9120
HTTPS_URL = re.compile(r"https://[A-Za-z0-9.-]{1,253}")
# Nous Portal's device sign-in, while the root unit waits for it: the link to open and the code.
NOUS_LINK = re.compile(r"https://portal\.nousresearch\.com/[A-Za-z0-9/?=&._%-]{0,300}")
NOUS_CODE = re.compile(r"[A-Za-z0-9-]{4,16}")
PORT = int(os.environ.get("HERMES_PAGE_PORT", "8080"))
AUTH_SOCKET = os.environ.get("PAGE_AUTH_SOCKET", pagelib.AUTH_SOCKET)
# The largest status file this page reads.
MAX_STATUS = 8192
STATES = ("none", "working", "done", "failed")

HELP = {
    "telegram": (
        "<ol><li>In Telegram, talk to <b>@BotFather</b>, send <code>/newbot</code> and follow the steps. "
        "Copy the token it gives you.</li>"
        "<li>Talk to <b>@userinfobot</b> to get your own user id, a number.</li>"
        "<li>Paste both here and save. Then open your bot in Telegram and say hello.</li></ol>"
    ),
    "discord": (
        "<ol><li>In the <a href=\"https://discord.com/developers/applications\">Discord Developer Portal</a>, create "
        "an application, open <b>Bot</b>, select <b>Reset Token</b> and copy the token. Turn on "
        "<b>Message Content Intent</b> on the same page.</li>"
        "<li>Under <b>OAuth2</b> &gt; <b>URL Generator</b>, choose <b>bot</b>, then the permissions to read and send "
        "messages, and open the link to add the bot to your server.</li>"
        "<li>In Discord, turn on <b>Developer Mode</b> (Settings &gt; Advanced), right-click your name and choose "
        "<b>Copy User ID</b>.</li></ol>"
    ),
    "slack": (
        "<ol><li>At <a href=\"https://api.slack.com/apps\">api.slack.com/apps</a>, create an app. Turn on "
        "<b>Socket Mode</b>, which gives you an app-level token (<code>xapp-</code>).</li>"
        "<li>Under <b>OAuth &amp; Permissions</b>, add the bot scopes <code>chat:write</code>, "
        "<code>app_mentions:read</code> and <code>im:history</code>, install the app to your workspace and copy "
        "the bot token (<code>xoxb-</code>).</li>"
        "<li>Under <b>Event Subscriptions</b>, subscribe to <code>app_mention</code> and <code>message.im</code>.</li>"
        "<li>In Slack, open your profile, select the three dots and <b>Copy member ID</b>.</li></ol>"
    ),
}
SIGNIN_LABELS = {"nous": "Nous Portal", "oidc": "your OIDC provider", "password": "a password"}
SSH_HOW = (
    "<ol><li>On your own computer, copy your SSH key to the server (make one first with "
    "<code>ssh-keygen -t ed25519</code> if you have none):<pre>ssh-copy-id root@{host}</pre></li>"
    "<li>Check that <code>ssh root@{host}</code> logs you in without asking for the password.</li>"
    "<li>Then, logged in as root, turn the password login off:<pre>"
    "cat &gt;/etc/ssh/sshd_config.d/10-vps-apps.conf &lt;&lt;'EOF'\n"
    "PasswordAuthentication no\nKbdInteractiveAuthentication no\nPermitRootLogin prohibit-password\nEOF\n"
    "sshd -t &amp;&amp; systemctl try-reload-or-restart ssh</pre></li></ol>"
    "<p>Keep this terminal open and try a new login before you close it; <code>sshd -T | grep -i "
    "password</code> shows what applies. If you gave an SSH key when you ordered the server, password "
    "login is off already. This page still takes the server's root password: it checks it against the "
    "server, so keep that password long and unique.</p>"
)
WARNING = (
    "Everyone you allow can make the agent run commands and programs on this server, inside the agent's "
    "container, and use your AI provider's account. Allow only yourself and people you trust. The agent "
    "answers nobody else: a message from anyone not on the list gets no reply."
)


def empty_settings():
    return {"provider": {"name": "", "model": "", "base_url": "", "key_set": False},
            "platforms": {"telegram": {"token_set": False, "allowed_users": []},
                          "discord": {"token_set": False, "allowed_users": []},
                          "slack": {"bot_token_set": False, "app_token_set": False, "allowed_users": []}},
            "webapp": {"mode": "", "enabled": False, "signin": [], "oidc_issuer": "", "oidc_client_id": ""}}


def read_status():
    """The status the root unit wrote, with only values of the expected types; a placeholder when it
    cannot be read."""
    unknown = {"state": "unknown", "message": "The status cannot be read right now.", "updated": "",
               "settings": empty_settings(), "nous": None}
    try:
        with open(STATUS, "rb") as f:
            raw = f.read(MAX_STATUS + 1)
        if len(raw) > MAX_STATUS:
            raise ValueError("too large")
        status = json.loads(raw.decode("utf-8"))
        if not isinstance(status, dict):
            raise ValueError("not an object")
    except (OSError, ValueError):
        return unknown
    out = {k: status[k] if isinstance(status.get(k), str) else "" for k in ("state", "message", "updated")}
    settings = empty_settings()
    got = status.get("settings") if isinstance(status.get("settings"), dict) else {}
    prov = got.get("provider") if isinstance(got.get("provider"), dict) else {}
    for k, v in settings["provider"].items():
        if isinstance(prov.get(k), type(v)):
            settings["provider"][k] = prov[k]
    plats = got.get("platforms") if isinstance(got.get("platforms"), dict) else {}
    for name, entry in settings["platforms"].items():
        have = plats.get(name) if isinstance(plats.get(name), dict) else {}
        for k, v in entry.items():
            if k == "allowed_users":
                users = have.get(k)
                entry[k] = [u for u in users if isinstance(u, str)] if isinstance(users, list) else []
            elif isinstance(have.get(k), bool):
                entry[k] = have[k]
    web = got.get("webapp") if isinstance(got.get("webapp"), dict) else {}
    mine = settings["webapp"]
    mine["mode"] = web.get("mode") if web.get("mode") in rules.WEBAPP_MODES else ""
    mine["enabled"] = web.get("enabled") is True
    signin = web.get("signin") if isinstance(web.get("signin"), list) else []
    mine["signin"] = [p for p in rules.SIGNINS if p in signin]
    issuer, client_id = web.get("oidc_issuer"), web.get("oidc_client_id")
    mine["oidc_issuer"] = issuer if isinstance(issuer, str) and rules.ISSUER.fullmatch(issuer) else ""
    mine["oidc_client_id"] = client_id if isinstance(client_id, str) and rules.CLIENT_ID.fullmatch(client_id) else ""
    out["settings"] = settings
    nous = status.get("nous") if isinstance(status.get("nous"), dict) else {}
    link, code = nous.get("link"), nous.get("code")
    out["nous"] = {"link": link, "code": code} if isinstance(link, str) and NOUS_LINK.fullmatch(link) and \
        isinstance(code, str) and NOUS_CODE.fullmatch(code) else None
    return out


def pending():
    return os.path.lexists(os.path.join(INBOX, "request"))


def queue(req):
    """Writes the request for the root unit: a 0600 file (mkstemp), renamed into place in one step so
    the unit never sees half of it. False when a request is already waiting (one at a time)."""
    target = os.path.join(INBOX, "request")
    if os.path.lexists(target):
        return False
    fd, tmp = tempfile.mkstemp(prefix=".request-", dir=INBOX)
    try:
        with os.fdopen(fd, "w", encoding="ascii") as f:
            json.dump(req, f)
        os.rename(tmp, target)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return True


def configured(entry):
    return any(v for k, v in entry.items() if k.endswith("_set"))


def render(session, error=None, section=None, form=None):
    """The page's body for a logged-in visitor, and whether it reloads itself. After an error, the
    form that failed keeps what was typed in it, except every secret."""
    esc = html.escape
    status = read_status()
    settings = status["settings"]
    state = "queued" if pending() else status["state"]
    if state == "queued":
        message = "Your change is waiting to be applied. This page reloads by itself."
    elif state == "working":
        message = "Applying your change and restarting the agent. This page reloads by itself."
    elif state == "failed":
        message = "The last change failed: " + status["message"]
    elif state in ("none", "done"):
        message = status["message"] or "Nothing is set up yet."
    else:
        message = status["message"]
    typed = form if form is not None else {}

    def value(sec, field, current):
        return typed.get(field, "") if sec == section else current

    csrf = pagelib.Handler.csrf_field(session)
    prov = settings["provider"]
    lines = [f'<section class="state-{esc(state)}"><h2>Status</h2><p>{esc(message)}</p>']
    if status["updated"]:
        lines.append(f"<p>Last change: {esc(status['updated'])}</p>")
    lines.append("</section>")
    if error:
        lines.append(f'<section class="error"><p>{esc(error)}</p></section>')

    # The AI provider.
    chosen = value("provider", "provider", prov["name"] if prov["name"] in rules.PROVIDERS else "openrouter")
    lines += ['<section><h2>AI provider</h2>']
    if prov["model"]:
        label = rules.PROVIDERS.get(prov["name"], {}).get("label", "another provider")
        lines.append(f"<p>The agent uses <code>{esc(prov['model'])}</code> from {esc(label)}"
                     f"{', with its API key saved' if prov['key_set'] else ', without an API key'}.</p>")
    lines += [f'<form method="post" action="{PREFIX}/provider">', csrf, '<label for="provider">Provider</label>',
              '<select id="provider" name="provider">']
    for name, spec in rules.PROVIDERS.items():
        sel = " selected" if name == chosen else ""
        lines.append(f'<option value="{esc(name)}"{sel}>{esc(spec["label"])}</option>')
    key_hint = "Saved. Leave empty to keep it." if prov["key_set"] else ""
    lines += ["</select>",
              '<label for="model">Model</label>',
              f'<input id="model" name="model" required maxlength="128" placeholder="anthropic/claude-sonnet-4" '
              f'value="{esc(value("provider", "model", prov["model"]))}">',
              '<label for="base_url">API address (only for an OpenAI-compatible API): https://, or http:// on a '
              'private address (10.x, 172.16 to 172.31, 192.168.x)</label>',
              f'<input id="base_url" name="base_url" type="url" maxlength="300" placeholder="https://llm.example.com/v1" '
              f'value="{esc(value("provider", "base_url", prov["base_url"]))}">',
              '<label for="api_key">API key</label>',
              f'<input id="api_key" name="api_key" type="password" maxlength="512" autocomplete="off" '
              f'placeholder="{esc(key_hint)}">',
              '<button type="submit">Save</button></form></section>']

    # The chat platforms.
    for platform in rules.PLATFORMS:
        entry = settings["platforms"][platform]
        label = rules.PLATFORM_LABELS[platform]
        users = ", ".join(entry["allowed_users"])
        lines.append(f"<section><h2>{esc(label)}</h2>")
        if configured(entry):
            lines.append(f"<p>{esc(label)} is set up. Allowed users: "
                         f"{esc(users) if users else 'none, so the agent answers nobody there'}.</p>")
        else:
            lines.append(f"<p>{esc(label)} is not set up.</p>")
        lines += [f'<form method="post" action="{PREFIX}/{platform}">', csrf]
        secret_fields = (("bot_token", "Bot token (xoxb-)", "bot_token_set"), ("app_token", "App-level token (xapp-)", "app_token_set")) \
            if platform == "slack" else (("token", "Bot token", "token_set"),)
        for field, flabel, flag in secret_fields:
            hint = "Saved. Leave empty to keep it." if entry[flag] else ""
            fid = f"{platform}-{field}"
            lines += [f'<label for="{fid}">{esc(flabel)}</label>',
                      f'<input id="{fid}" name="{field}" type="password" maxlength="300" autocomplete="off" '
                      f'placeholder="{esc(hint)}">']
        fid = f"{platform}-users"
        lines += [f'<label for="{fid}">Allowed users (ids, separated by commas)</label>',
                  f'<input id="{fid}" name="allowed_users" required maxlength="1000" '
                  f'value="{esc(value(platform, "allowed_users", users))}">',
                  '<button type="submit">Save</button></form>']
        if configured(entry):
            lines += [f'<form method="post" action="{PREFIX}/remove">', csrf,
                      f'<input type="hidden" name="platform" value="{platform}">',
                      f'<button type="submit" class="secondary">Turn off {esc(label)}</button></form>']
        lines.append(f"<details><summary>Where to find these</summary>{HELP[platform]}</details></section>")

    lines += webapp_section(settings["webapp"], status["nous"], csrf, value)
    lines += [f"<section><h2>Who can use the agent</h2><p>{esc(WARNING)}</p></section>",
              "<section><h2>More settings</h2><p>Other providers, more chat platforms and every other setting: "
              "log in over SSH as root and run <code>rc hermes setup</code>, Hermes Agent's own setup.</p></section>",
              ssh_section()]
    return "\n".join(lines), state in ("queued", "working")


def webapp_url():
    return WEBAPP_URL if HTTPS_URL.fullmatch(WEBAPP_URL) else ""


def server_name():
    return webapp_url()[len("https://"):] or "your-server"


def webapp_section(web, nous, csrf, value):
    """The Webapp: where it is, its mode, each way to sign in and signing everyone out."""
    esc = html.escape
    url = webapp_url()
    mode = web["mode"] or "public"
    signin = web["signin"]
    lines = ["<section><h2>Webapp</h2>"]
    if mode == "public" and web["enabled"]:
        lines.append(f'<p>The Webapp is on at <a href="{esc(url)}/">{esc(url)}/</a>. Sign in there with '
                     f'{esc(" or ".join(SIGNIN_LABELS[p] for p in signin if p in ("nous", "oidc")))}.</p>')
    elif mode == "public":
        lines.append(f"<p>The Webapp needs a way to sign in before it opens at {esc(url or 'this server')}/: "
                     "Nous Portal, or your own OIDC provider. A password is not taken on the public address.</p>")
    elif mode == "private":
        state = "on" if web["enabled"] else "off until a way to sign in is set up"
        lines.append(f"<p>The Webapp is private ({state}): nothing on the internet reaches it. Open it through an "
                     f"SSH tunnel from your computer:</p><pre>ssh -N -L {WEBAPP_PORT}:{WEBAPP_ADDRESS}:{WEBAPP_PORT} "
                     f"root@{esc(server_name())}</pre><p>then open <code>http://localhost:{WEBAPP_PORT}</code>. Over "
                     "Tailscale, use the server's tailnet address in the same command.</p>")
    else:
        lines.append("<p>The Webapp is off. The agent still answers on the chat platforms set up above.</p>")
    lines += [f'<form method="post" action="{PREFIX}/webapp">', csrf, '<label for="webapp-mode">Mode</label>',
              '<select id="webapp-mode" name="mode">']
    for m, label in (("public", f"Public, at {url or 'this server'}/"), ("private", "Private, through an SSH tunnel"),
                     ("off", "Off")):
        lines.append(f'<option value="{m}"{" selected" if m == mode else ""}>{esc(label)}</option>')
    lines += ["</select>", '<button type="submit">Save</button></form>']

    if mode == "public":
        if nous:
            lines.append(f'<p>To sign in with Nous Portal, open <a href="{esc(nous["link"])}">{esc(nous["link"])}</a> '
                         f'and enter the code <code>{esc(nous["code"])}</code>. This page reloads by itself.</p>')
        lines += ["<h3>Nous Portal</h3>",
                  "<p>Sign in to the Webapp with your Nous Portal account: this registers the Webapp's address there.</p>",
                  f'<form method="post" action="{PREFIX}/nous">', csrf,
                  f'<button type="submit">{"Register again" if "nous" in signin else "Sign in with Nous Portal"}</button></form>']
        lines += ["<h3>Your own OIDC provider</h3>",
                  f"<p>Create a web application with your provider (Google, Microsoft Entra, Okta, Authentik, Keycloak) "
                  f"and give it this redirect address: <code>{esc(url)}/auth/callback</code>. Let it sign in only your "
                  "own account, or the people you trust: everyone it signs in gets the Webapp, and the agent runs "
                  "commands for them.</p>",
                  f'<form method="post" action="{PREFIX}/oidc">', csrf,
                  '<label for="oidc-issuer">Issuer</label>',
                  f'<input id="oidc-issuer" name="issuer" type="url" required maxlength="300" '
                  f'placeholder="https://accounts.google.com" value="{esc(value("oidc", "issuer", web["oidc_issuer"]))}">',
                  '<label for="oidc-client">Client ID</label>',
                  f'<input id="oidc-client" name="client_id" required maxlength="256" '
                  f'value="{esc(value("oidc", "client_id", web["oidc_client_id"]))}">',
                  '<label for="oidc-secret">Client secret (empty for a public client)</label>',
                  f'<input id="oidc-secret" name="client_secret" type="password" maxlength="512" autocomplete="off" '
                  f'placeholder="{"Saved. Leave empty to keep it." if "oidc" in signin else ""}">',
                  '<button type="submit">Save</button></form>']
    if mode == "private":
        lines += ["<h3>Password</h3>",
                  "<p>A password sign-in for the tunnel only: the public address never takes one.</p>",
                  f'<form method="post" action="{PREFIX}/password">', csrf,
                  '<label for="pw-user">User name</label>',
                  f'<input id="pw-user" name="username" required maxlength="32" value="{esc(value("password", "username", "admin"))}">',
                  '<label for="pw-pass">Password (12 characters or more)</label>',
                  '<input id="pw-pass" name="password" type="password" required minlength="12" maxlength="128" '
                  'autocomplete="new-password">',
                  '<button type="submit">Save</button></form>']
    for p in signin:
        lines += [f'<form method="post" action="{PREFIX}/signin_remove">', csrf,
                  f'<input type="hidden" name="provider" value="{p}">',
                  f'<button type="submit" class="secondary">Remove the sign-in through {esc(SIGNIN_LABELS[p])}</button></form>']
    if signin or web["enabled"]:
        lines += [f'<form method="post" action="{PREFIX}/signout">', csrf,
                  '<button type="submit" class="secondary">Sign every browser out of the Webapp</button></form>']
    lines.append("</section>")
    return lines


def ssh_section():
    host = html.escape(server_name())
    return ("<section><h2>Your SSH login</h2><p>The server takes the root password over SSH until you change it. "
            "An SSH key instead is safer: nobody can guess it.</p>"
            f"<details><summary>How</summary>{SSH_HOW.format(host=host)}</details></section>")


class Page(pagelib.Handler):
    """The setup page at /_server/, behind the shared login. The site's own root sends a visitor
    here while the Webapp is not served there (app.sh, hermes_sync_route)."""

    title = "Hermes Agent"
    post_paths = tuple("/" + s for s in rules.FIELDS)

    def do_GET(self):
        if self.path.split("?", 1)[0] == "/":
            self.send(302, "", "text/plain; charset=utf-8", headers=[("Location", PREFIX + "/")])
            return
        super().do_GET()

    def show(self, code, session, error=None, section=None, form=None):
        body, refresh = render(session, error, section, form)
        self.page(code, body, session, refresh)

    def app_get(self, path, session):
        if path != PREFIX + "/":
            return False
        self.show(200, session)
        return True

    def app_post(self, path, form, session):
        section = path[len(PREFIX) + 1:]
        if section not in rules.FIELDS:
            return False
        req, error = rules.from_form(section, form)
        if error:
            self.show(400, session, error, section, form)
        elif not queue(req):
            self.show(409, session, "A change is already being applied. Wait for it to finish.", section, form)
        else:
            self.redirect(PREFIX + "/")
        return True


def main():
    pagelib.run(Page, BIND, PORT, prefix=PREFIX, auth_socket=AUTH_SOCKET)


if __name__ == "__main__":
    main()
