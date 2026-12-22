#!/usr/bin/env python3
"""The Hermes Agent setup page: https://<host>/ on a Hermes Agent server.

Hermes Agent (https://github.com/NousResearch/hermes-agent) is an AI agent the customer talks to
from a chat app. It has no web UI here: its own web app and API server stay off (app.sh says why).
This page is where the customer gives it what it needs without SSH: an AI provider's key and model,
and a Telegram, Discord or Slack bot with the users allowed to talk to it.

The login, the sessions and CSRF are the shared server page's (apps/_page-common/pagelib.py):
nothing shows without a session, and a session needs the server's root password. The page runs as
the unprivileged user vps-apps-page on a read-only root filesystem, with no capabilities and no
Docker socket, and does three things only:
  - it shows the settings the root unit on the host last read from the agent (/status/status.json,
    mounted read-only): the provider, the model, which secrets are set (never a secret itself) and
    each allow-list;
  - it shows one form per part (the AI provider, Telegram, Discord, Slack, and a "turn off" button
    per chat platform), each small enough for the shared form parser, and checks each value with
    rules.py;
  - it writes a valid request as one 0600 JSON file, /inbox/request, which a systemd path unit on the
    host picks up (apps/hermes/apply.sh). The agent's container checks it again with the same rules.
A secret goes from the form to that file only: the page never shows one back, not even after an
error. Standard library only. No JavaScript.
"""

import html
import json
import os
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
WARNING = (
    "Everyone you allow can make the agent run commands and programs on this server, inside the agent's "
    "container, and use your AI provider's account. Allow only yourself and people you trust. The agent "
    "answers nobody else: a message from anyone not on the list gets no reply."
)


def empty_settings():
    return {"provider": {"name": "", "model": "", "base_url": "", "key_set": False},
            "platforms": {"telegram": {"token_set": False, "allowed_users": []},
                          "discord": {"token_set": False, "allowed_users": []},
                          "slack": {"bot_token_set": False, "app_token_set": False, "allowed_users": []}}}


def read_status():
    """The status the root unit wrote, with only values of the expected types; a placeholder when it
    cannot be read."""
    unknown = {"state": "unknown", "message": "The status cannot be read right now.", "updated": "",
               "settings": empty_settings()}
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
    out["settings"] = settings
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
    lines += ['<form method="post" action="/provider">', csrf, '<label for="provider">Provider</label>',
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
        lines += [f'<form method="post" action="/{platform}">', csrf]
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
            lines += ['<form method="post" action="/remove">', csrf,
                      f'<input type="hidden" name="platform" value="{platform}">',
                      f'<button type="submit" class="secondary">Turn off {esc(label)}</button></form>']
        lines.append(f"<details><summary>Where to find these</summary>{HELP[platform]}</details></section>")

    lines += [f"<section><h2>Who can use the agent</h2><p>{esc(WARNING)}</p></section>",
              "<section><h2>More settings</h2><p>Other providers, more chat platforms and every other setting: "
              "log in over SSH as root and run <code>rc hermes setup</code>, Hermes Agent's own setup.</p></section>"]
    return "\n".join(lines), state in ("queued", "working")


class Page(pagelib.Handler):
    """The setup page at /, behind the shared login."""

    title = "Hermes Agent"
    post_paths = ("/provider", "/telegram", "/discord", "/slack", "/remove")

    def show(self, code, session, error=None, section=None, form=None):
        body, refresh = render(session, error, section, form)
        self.page(code, body, session, refresh)

    def app_get(self, path, session):
        if path != "/":
            return False
        self.show(200, session)
        return True

    def app_post(self, path, form, session):
        section = path[1:]
        if section not in rules.FIELDS:
            return False
        req, error = rules.from_form(section, form)
        if error:
            self.show(400, session, error, section, form)
        elif not queue(req):
            self.show(409, session, "A change is already being applied. Wait for it to finish.", section, form)
        else:
            self.redirect("/")
        return True


def main():
    pagelib.run(Page, BIND, PORT, auth_socket=AUTH_SOCKET)


if __name__ == "__main__":
    main()
