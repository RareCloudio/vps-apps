"""Unit tests of apps/hermes/page.py, the Hermes Agent setup page: the login in front of it, what it
shows, and the requests it hands to the host. Run by tests/app_hermes.bats."""

import hashlib
import http.client
import importlib.util
import json
import os
import re
import socket
import stat
import sys
import tempfile
import threading
import time
import unittest
from urllib.parse import urlencode

HERE = os.path.dirname(os.path.abspath(__file__))
APPS = os.path.join(HERE, "..", "..", "apps")


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


auth = load("auth", os.path.join(APPS, "_page-common", "auth.py"))
hpage = load("hpage", os.path.join(APPS, "hermes", "page.py"))
pagelib = hpage.pagelib
CRYPT = auth.Crypt()
HOST = "hermes.example.com"
# Fixtures built at run time, so no scanner reads them as real credentials.
TG_TOKEN = "7123456789:" + "AAH" + "x" * 32
OR_KEY = "sk-" + "or-v1-" + "c" * 40
SLACK_BOT = "xo" + "xb-" + "1234-5678-" + "a" * 24
SLACK_APP = "xa" + "pp-" + "1-A1B2-" + "b" * 24
OIDC_SECRET = "GOCSPX-" + "s" * 28
# The page's path on the server: the Webapp has the rest of the site.
P = "/_server"
WEBAPP_URL = "https://" + HOST + "/app"


class HermesPageTest(unittest.TestCase):
    def setUp(self):
        d = tempfile.mkdtemp()
        shadow = os.path.join(d, "shadow")
        with open(shadow, "w", encoding="ascii") as f:
            f.write(f"root:{CRYPT.hash(b'Root-pass-1')}:19000:0:99999:7:::\n")
        self.sock = os.path.join(d, "auth.sock")
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.listener.bind(self.sock)
        self.listener.listen(8)
        svc = auth.Service(auth.Checker(CRYPT, shadow, os.path.join(d, "none"), seen=os.path.join(d, "seen")),
                           auth.Limiter(), log=lambda a, r: None)
        threading.Thread(target=auth.serve, args=(self.listener, svc), daemon=True).start()
        self.status_dir = os.path.join(d, "status")
        self.inbox = os.path.join(d, "inbox")
        self.links = os.path.join(d, "links")
        os.mkdir(self.status_dir)
        os.mkdir(self.inbox)
        os.mkdir(self.links, 0o700)
        hpage.STATUS = os.path.join(self.status_dir, "status.json")
        hpage.INBOX = self.inbox
        hpage.LINKS = self.links
        hpage.WEBAPP_URL = WEBAPP_URL
        self.server = pagelib.make_server(hpage.Page, "127.0.0.1", 0, prefix=hpage.PREFIX, auth_socket=self.sock)
        self.server.log_lines = []
        self.server.log = lambda line: self.server.log_lines.append(line)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.cookies = {}

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.listener.close()

    def write_status(self, status):
        with open(hpage.STATUS, "w", encoding="utf-8") as f:
            json.dump(status, f)

    def request(self, method, path, body=None, host=HOST, headers=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        h = {"Host": host}
        if body is not None:
            h["Content-Type"] = "application/x-www-form-urlencoded"
            h["Origin"] = "https://" + host
        if self.cookies:
            h["Cookie"] = "; ".join(f"{k}={v}" for k, v in self.cookies.items())
        h.update(headers or {})
        conn.request(method, path, body=body.encode() if body else None, headers=h)
        resp = conn.getresponse()
        data = resp.read().decode("utf-8", "replace")
        for raw in resp.headers.get_all("Set-Cookie") or []:
            name, value = raw.split(";", 1)[0].split("=", 1)
            self.cookies[name] = value
        conn.close()
        return resp, data

    @staticmethod
    def csrf_of(page):
        m = re.search(r'name="csrf" value="([^"]*)"', page)
        return m.group(1) if m else ""

    def login(self):
        _, page = self.request("GET", P + "/login")
        resp, _ = self.request("POST", P + "/login", urlencode({"csrf": self.csrf_of(page), "password": "Root-pass-1"}))
        self.assertEqual(resp.status, 303)

    def page(self):
        resp, page = self.request("GET", P + "/")
        self.assertEqual(resp.status, 200)
        return page

    def post(self, path, fields, csrf=True):
        page = self.page()
        body = dict(fields)
        if csrf:
            body["csrf"] = self.csrf_of(page)
        return self.request("POST", path, urlencode(body))

    def close_root_login(self):
        """What the root unit does the first time the site's root goes to the Webapp."""
        with open(os.path.join(self.status_dir, "root-login-closed"), "w", encoding="ascii") as f:
            f.write("2026-12-22T00:00:00Z\n")

    def make_link(self, ttl=600, token=None):
        """A link as rc hermes page makes it (app.sh, hermes_page_link): its token's SHA-256 names a
        file holding when it expires."""
        token = token or pagelib.secrets.token_urlsafe(32)
        with open(os.path.join(self.links, hashlib.sha256(token.encode()).hexdigest()), "w", encoding="ascii") as f:
            f.write(f"{int(time.time()) + ttl}\n")
        return token

    def open_link(self, token):
        """A browser following the link: the page with its button, then the button's POST."""
        resp, page = self.request("GET", f"{P}/link?t={token}")
        if resp.status != 200:
            return resp, page
        return self.request("POST", P + "/link", urlencode({"csrf": self.csrf_of(page), "t": token}))

    def inbox_files(self):
        return sorted(os.listdir(self.inbox))

    def queued(self):
        with open(os.path.join(self.inbox, "request"), encoding="ascii") as f:
            return json.load(f)


class TheLogin(HermesPageTest):
    def test_nothing_shows_without_a_session_but_the_login_for_the_root_password(self):
        resp, page = self.request("GET", P + "/")
        self.assertEqual((resp.status, resp.getheader("Location")), (303, P + "/login"))
        resp, page = self.request("GET", P + "/login")
        self.assertEqual(resp.status, 200)
        self.assertIn('name="password"', page)
        self.assertNotIn("AI provider", page)
        self.assertNotIn(f'action="{P}/telegram"', page)

    def test_a_wrong_password_gets_no_session(self):
        _, page = self.request("GET", P + "/login")
        resp, _ = self.request("POST", P + "/login", urlencode({"csrf": self.csrf_of(page), "password": "wrong"}))
        self.assertNotEqual(resp.status, 303)
        resp, _ = self.request("GET", P + "/")
        self.assertEqual(resp.status, 303)

    def test_a_form_without_a_session_is_sent_to_the_login_and_writes_nothing(self):
        resp, _ = self.request("POST", P + "/telegram", urlencode({"token": TG_TOKEN, "allowed_users": "12345"}))
        self.assertEqual((resp.status, resp.getheader("Location")), (303, P + "/login"))
        self.assertEqual(self.inbox_files(), [])


class WhatItShows(HermesPageTest):
    def test_the_forms_each_with_the_sessions_csrf_value(self):
        self.login()
        page = self.page()
        csrf = self.csrf_of(page)
        self.assertTrue(csrf)
        for action in ("/provider", "/telegram", "/discord", "/slack"):
            self.assertIn(f'action="{P}{action}"', page)
        # The AI provider, three chat platforms, and the Webapp's mode, Nous and OIDC forms (the
        # server's mode, public, while the status does not say).
        self.assertEqual(page.count(f'name="csrf" value="{csrf}"'), 8)
        self.assertIn('<option value="openrouter" selected>OpenRouter</option>', page)
        self.assertIn("Allow only yourself and people you trust", page)
        self.assertIn("rc hermes setup", page)
        # Allow-lists are the server's: set here or with rc hermes allow, never in Hermes's own setup.
        self.assertIn("<code>rc hermes allow &lt;platform&gt; &lt;ids&gt;</code>", page)
        self.assertIn("Allow-lists are set here or with rc hermes allow; Hermes Agent's own setup does not set them.", page)
        # The API address takes https, and http only on a private network.
        self.assertIn("https://, or http:// on a private address (10.x, 172.16 to 172.31, 192.168.x)", page)
        # Nothing set up: no "turn off" button.
        self.assertNotIn(f'action="{P}/remove"', page)

    def test_every_form_fits_the_shared_parser(self):
        self.login()
        page = self.page()
        for form in re.findall(r"<form .*?</form>", page, re.S):
            names = set(re.findall(r'name="([^"]+)"', form))
            self.assertLessEqual(len(names), 8, form)

    def test_the_settings_show_with_no_secret_and_a_secret_in_the_status_is_never_shown(self):
        self.write_status({"state": "done", "message": "Telegram is set up for 1 allowed user(s).",
                           "updated": "2026-12-21T10:00:00Z",
                           "settings": {"provider": {"name": "openrouter", "model": "anthropic/claude-sonnet-4",
                                                     "base_url": "", "key_set": True, "api_key": OR_KEY},
                                        "platforms": {"telegram": {"token_set": True, "allowed_users": ["12345", "67890"],
                                                                   "token": TG_TOKEN}}},
                           "token": TG_TOKEN})
        self.login()
        page = self.page()
        self.assertNotIn(TG_TOKEN, page)
        self.assertNotIn(OR_KEY, page)
        self.assertIn("<code>anthropic/claude-sonnet-4</code> from OpenRouter, with its API key saved", page)
        self.assertIn("Telegram is set up. Allowed users: 12345, 67890.", page)
        self.assertIn('value="12345, 67890"', page)
        self.assertIn('placeholder="Saved. Leave empty to keep it."', page)
        self.assertIn('<input type="hidden" name="platform" value="telegram">', page)
        self.assertIn("Discord is not set up.", page)
        # No secret field ever carries a value.
        for field in re.findall(r'<input[^>]*type="password"[^>]*>', page):
            self.assertNotIn("value=", field)

    def test_the_status_is_escaped_and_a_broken_status_file_is_tolerated(self):
        self.write_status({"state": "failed", "message": "<script>x</script>",
                           "settings": {"provider": {"model": "<b>m</b>", "name": "openrouter"},
                                        "platforms": {"telegram": {"token_set": True, "allowed_users": ["<i>1</i>"]}}}})
        self.login()
        page = self.page()
        self.assertNotIn("<script>x", page)
        self.assertNotIn("<b>m</b>", page)
        self.assertNotIn("<i>1</i>", page)
        self.assertIn("The last change failed: &lt;script&gt;", page)
        with open(hpage.STATUS, "w", encoding="ascii") as f:
            f.write("{not json")
        page = self.page()
        self.assertIn("The status cannot be read right now.", page)
        with open(hpage.STATUS, "w", encoding="ascii") as f:
            f.write(json.dumps({"state": "done", "message": "x" * (hpage.MAX_STATUS + 10)}))
        self.assertIn("The status cannot be read right now.", self.page())

    def test_a_status_the_servers_check_wrote_is_headed_as_such_never_as_a_failed_change(self):
        self.write_status({"state": "failed", "source": "watch",
                           "message": "The Webapp is off the internet: the running agent's settings could not be checked."})
        self.login()
        page = self.page()
        self.assertIn("The server&#x27;s check: The Webapp is off the internet", page)
        self.assertNotIn("The last change failed", page)
        self.write_status({"state": "done", "source": "watch", "message": "The agent runs again."})
        self.assertIn("The server&#x27;s check: The agent runs again.", self.page())
        # A change's own status, or a source the page does not know, keeps the change's heading.
        for source in (None, "page", 5):
            st = {"state": "failed", "message": "x"}
            if source is not None:
                st["source"] = source
            self.write_status(st)
            self.assertIn("The last change failed: x", self.page())

    def test_a_change_whose_check_is_still_running_has_its_own_heading_never_a_failed_change(self):
        msg = "Saved. The agent restarted, and its start guard is still checking its settings."
        self.write_status({"state": "checking", "message": msg})
        self.login()
        page = self.page()
        self.assertIn("Still checking: " + msg, page)
        self.assertNotIn("The last change failed", page)
        self.assertNotIn('http-equiv="refresh"', page)
        self.write_status({"state": "checking", "source": "watch", "message": "The agent was restarted."})
        self.assertIn("The server&#x27;s check: The agent was restarted.", self.page())

    def test_a_waiting_or_working_change_reloads_the_page(self):
        self.write_status({"state": "working", "message": ""})
        self.login()
        page = self.page()
        self.assertIn("Applying your change", page)
        self.assertIn('http-equiv="refresh"', page)


class TheRequests(HermesPageTest):
    def test_a_telegram_form_writes_one_0600_request_with_the_exact_values(self):
        self.login()
        resp, _ = self.post(P + "/telegram", {"token": TG_TOKEN, "allowed_users": "12345, 67890"})
        self.assertEqual((resp.status, resp.getheader("Location")), (303, P + "/"))
        self.assertEqual(self.inbox_files(), ["request"])
        st = os.stat(os.path.join(self.inbox, "request"))
        self.assertEqual(stat.S_IMODE(st.st_mode), 0o600)
        self.assertEqual(self.queued(), {"section": "telegram", "token": TG_TOKEN, "allowed_users": ["12345", "67890"]})

    def test_a_provider_and_a_slack_and_a_remove_form(self):
        self.login()
        self.post(P + "/provider", {"provider": "openrouter", "model": "anthropic/claude-sonnet-4", "base_url": "",
                                "api_key": OR_KEY})
        self.assertEqual(self.queued(), {"section": "provider", "provider": "openrouter",
                                         "model": "anthropic/claude-sonnet-4", "base_url": "", "api_key": OR_KEY})
        os.unlink(os.path.join(self.inbox, "request"))
        self.post(P + "/slack", {"bot_token": SLACK_BOT, "app_token": SLACK_APP, "allowed_users": "U012AB3CD4E"})
        self.assertEqual(self.queued()["allowed_users"], ["U012AB3CD4E"])
        os.unlink(os.path.join(self.inbox, "request"))
        self.post(P + "/remove", {"platform": "discord"})
        self.assertEqual(self.queued(), {"section": "remove", "platform": "discord"})

    def test_a_chat_platform_without_an_allowed_user_is_refused(self):
        self.login()
        resp, page = self.post(P + "/telegram", {"token": TG_TOKEN, "allowed_users": ""})
        self.assertEqual(resp.status, 400)
        self.assertIn("Enter your Telegram user id", page)
        resp, page = self.post(P + "/telegram", {"token": TG_TOKEN, "allowed_users": "*"})
        self.assertEqual(resp.status, 400)
        self.assertEqual(self.inbox_files(), [])

    def test_an_invalid_value_is_refused_the_secret_never_echoed_the_rest_kept(self):
        self.login()
        resp, page = self.post(P + "/telegram", {"token": TG_TOKEN, "allowed_users": "12345, nope"})
        self.assertEqual(resp.status, 400)
        self.assertNotIn(TG_TOKEN, page)
        self.assertIn('value="12345, nope"', page)
        resp, page = self.post(P + "/provider", {"provider": "custom", "model": "m", "base_url": "ftp://x", "api_key": OR_KEY})
        self.assertEqual(resp.status, 400)
        self.assertNotIn(OR_KEY, page)
        self.assertIn('<option value="custom" selected>', page)
        self.assertEqual(self.inbox_files(), [])

    def test_a_form_without_the_csrf_value_or_from_another_origin_writes_nothing(self):
        self.login()
        resp, _ = self.post(P + "/telegram", {"token": TG_TOKEN, "allowed_users": "12345"}, csrf=False)
        self.assertEqual(resp.status, 403)
        page = self.page()
        body = urlencode({"csrf": self.csrf_of(page), "token": TG_TOKEN, "allowed_users": "12345"})
        resp, _ = self.request("POST", P + "/telegram", body, headers={"Origin": "https://evil.example"})
        self.assertEqual(resp.status, 403)
        resp, _ = self.request("POST", P + "/telegram", body, headers={"Origin": "null", "Sec-Fetch-Site": "cross-site"})
        self.assertEqual(resp.status, 403)
        self.assertEqual(self.inbox_files(), [])

    def test_one_change_at_a_time(self):
        self.login()
        self.post(P + "/remove", {"platform": "discord"})
        resp, page = self.post(P + "/telegram", {"token": TG_TOKEN, "allowed_users": "12345"})
        self.assertEqual(resp.status, 409)
        self.assertNotIn(TG_TOKEN, page)
        self.assertEqual(self.queued(), {"section": "remove", "platform": "discord"})

    def test_a_path_that_is_no_form_is_not_found(self):
        self.login()
        resp, _ = self.post(P + "/api_server", {"enabled": "true"})
        self.assertEqual(resp.status, 404)
        self.assertEqual(self.inbox_files(), [])

    def test_the_log_has_no_secret(self):
        self.login()
        self.post(P + "/telegram", {"token": TG_TOKEN, "allowed_users": "12345"})
        self.post(P + "/provider", {"provider": "openrouter", "model": "x", "base_url": "", "api_key": OR_KEY})
        text = "\n".join(self.server.log_lines)
        self.assertIn(f"POST {P}/telegram", text)
        self.assertNotIn(TG_TOKEN, text)
        self.assertNotIn(OR_KEY, text)


def webapp_status(mode="public", enabled=False, signin=(), issuer="", client_id="", **extra):
    return dict({"state": "done", "message": "", "updated": "",
                 "settings": {"webapp": {"mode": mode, "enabled": enabled, "signin": list(signin),
                                         "oidc_issuer": issuer, "oidc_client_id": client_id}}}, **extra)


class TheWebapp(HermesPageTest):
    """The page at /_server/, the Webapp at the rest of the site, and the page's part in it: its mode,
    the sign-in, signing everyone out."""

    def test_the_site_root_sends_a_visitor_to_the_page(self):
        resp, _ = self.request("GET", "/")
        self.assertEqual((resp.status, resp.getheader("Location")), (302, P + "/"))
        self.login()
        resp, _ = self.request("GET", "/")
        self.assertEqual((resp.status, resp.getheader("Location")), (302, P + "/"))
        resp, _ = self.request("GET", "/other")
        self.assertEqual(resp.status, 404)

    def test_public_without_a_sign_in_says_what_opens_it(self):
        self.write_status(webapp_status())
        self.login()
        page = self.page()
        self.assertIn("needs a way to sign in", page)
        self.assertIn(f'action="{P}/nous"', page)
        self.assertIn(f'action="{P}/oidc"', page)
        # The callback the customer gives their OIDC provider, and the warning about who it lets in.
        self.assertIn(f"<code>{WEBAPP_URL}/auth/callback</code>", page)
        # Under /app, where the proxy serves the Webapp (compose.expose.yml), never the site's root.
        self.assertIn(f"<code>https://{HOST}/app/auth/callback</code>", page)
        self.assertNotIn(f"https://{HOST}/auth/callback", page)
        self.assertIn("only your own account", page)
        # No password on the public address.
        self.assertNotIn(f'action="{P}/password"', page)
        self.assertIn('<option value="public" selected>', page)

    def test_public_and_on_says_where_and_offers_sign_out_and_each_removal(self):
        self.write_status(webapp_status(enabled=True, signin=["nous", "oidc"], issuer="https://auth.example.com/realms/home",
                                        client_id="hermes-webapp"))
        self.login()
        page = self.page()
        self.assertIn(f'<a href="{WEBAPP_URL}/">{WEBAPP_URL}/</a>', page)
        self.assertIn(f'action="{P}/signout"', page)
        self.assertIn('<input type="hidden" name="provider" value="nous">', page)
        self.assertIn('<input type="hidden" name="provider" value="oidc">', page)
        self.assertIn('value="https://auth.example.com/realms/home"', page)
        self.assertIn('value="hermes-webapp"', page)

    def test_private_offers_the_tunnel_and_a_password(self):
        self.write_status(webapp_status(mode="private", enabled=True, signin=["password"]))
        self.login()
        page = self.page()
        self.assertIn("ssh -N -L 9120:172.30.255.2:9120 root@" + HOST, page)
        self.assertIn("http://localhost:9120", page)
        self.assertIn(f'action="{P}/password"', page)
        self.assertIn('<input type="hidden" name="provider" value="password">', page)
        self.assertIn("or over SSH with <code>rc hermes webapp password</code>", page)

    def test_a_nous_sign_in_waiting_shows_its_link_and_code_only_when_they_are_nous_portals(self):
        link = "https://portal.nousresearch.com/device?user_code=ABCD-1234"
        self.write_status(webapp_status(state="working", nous={"link": link, "code": "ABCD-1234"}))
        self.login()
        page = self.page()
        self.assertIn(f'<a href="{link}"', page)
        self.assertIn("<code>ABCD-1234</code>", page)
        self.write_status(webapp_status(state="working", nous={"link": "https://evil.example/x", "code": "<b>"}))
        page = self.page()
        self.assertNotIn("evil.example", page)
        self.assertNotIn("<code><b></code>", page)

    def test_the_webapp_forms_write_their_requests(self):
        self.login()
        for path, fields, want in (
                ("/webapp", {"mode": "private"}, {"section": "webapp", "mode": "private"}),
                ("/nous", {}, {"section": "nous"}),
                ("/signout", {}, {"section": "signout"}),
                ("/oidc", {"issuer": "https://auth.example.com/realms/home", "client_id": "hermes-webapp",
                           "client_secret": OIDC_SECRET, "restricted": "yes"},
                 {"section": "oidc", "issuer": "https://auth.example.com/realms/home",
                  "client_id": "hermes-webapp", "client_secret": OIDC_SECRET, "restricted": "yes"}),
                ("/oidc", {"issuer": "https://accounts.google.com", "client_id": "123-abc.apps.googleusercontent.com",
                           "client_secret": OIDC_SECRET, "restricted": "yes"},
                 {"section": "oidc", "issuer": "https://accounts.google.com",
                  "client_id": "123-abc.apps.googleusercontent.com", "client_secret": OIDC_SECRET, "restricted": "yes"}),
                ("/nous_cancel", {}, {"section": "nous_cancel"}),
                ("/password", {"username": "admin", "password": "correct horse battery"},
                 {"section": "password", "username": "admin", "password": "correct horse battery"}),
                ("/signin_remove", {"provider": "oidc"}, {"section": "signin_remove", "provider": "oidc"})):
            resp, _ = self.post(P + path, fields)
            self.assertEqual((resp.status, resp.getheader("Location")), (303, P + "/"), path)
            self.assertEqual(self.queued(), want)
            os.unlink(os.path.join(self.inbox, "request"))
        resp, page = self.post(P + "/oidc", {"issuer": "http://auth.example.com", "client_id": "x", "client_secret": OIDC_SECRET})
        self.assertEqual(resp.status, 400)
        self.assertNotIn(OIDC_SECRET, page)
        self.assertEqual(self.inbox_files(), [])

    def test_any_issuer_is_refused_until_the_box_says_the_client_is_restricted(self):
        self.login()
        for issuer in ("https://accounts.google.com", "https://login.microsoftonline.com/common/v2.0",
                       "https://auth.example.com/realms/home"):
            resp, page = self.post(P + "/oidc", {"issuer": issuer, "client_id": "123-abc", "client_secret": OIDC_SECRET})
            self.assertEqual(resp.status, 400, issuer)
            self.assertIn("most public identity providers sign in anyone with an account", page)
            self.assertNotIn(OIDC_SECRET, page)
            # What was typed stays, the box unticked, so the customer only ticks it.
            self.assertIn(f'value="{issuer}"', page)
            self.assertIn('name="restricted" type="checkbox" value="yes">', page)
            self.assertEqual(self.inbox_files(), [])

    def test_the_oidc_form_shows_a_provider_of_your_own_and_how_to_restrict_google_or_microsoft(self):
        self.write_status(webapp_status())
        self.login()
        page = self.page()
        self.assertIn("Authentik, Keycloak", page)
        self.assertNotIn("accounts.google.com", page)
        self.assertIn('placeholder="https://auth.example.com/realms/home"', page)
        self.assertIn("I restricted this client to my own account(s)", page)
        self.assertIn("Most public identity providers sign in anyone with an account", page)
        self.assertIn("Testing with only your own accounts as test users", page)
        self.assertIn("Assignment required", page)

    def test_a_nous_sign_in_waiting_can_be_stopped_from_the_page(self):
        link = "https://portal.nousresearch.com/device?user_code=ABCD-1234"
        self.write_status(webapp_status(state="working", nous={"link": link, "code": "ABCD-1234"}))
        self.login()
        self.assertIn(f'action="{P}/nous_cancel"', self.page())
        self.write_status(webapp_status())
        self.assertNotIn(f'action="{P}/nous_cancel"', self.page())

    def test_the_ssh_section_says_how_and_changes_nothing(self):
        self.login()
        page = self.page()
        self.assertIn("ssh-copy-id root@" + HOST, page)
        self.assertIn("PasswordAuthentication no", page)
        self.assertIn("PermitRootLogin prohibit-password", page)
        self.assertIn("sshd -t &amp;&amp; systemctl try-reload-or-restart ssh", page)
        self.assertIn("this page takes the server's root password too", page)
        self.assertIn("<code>rc hermes page</code>", page)


class TheClosedLogin(HermesPageTest):
    """Once the Webapp was served at this address (the root unit's marker), the page never takes the
    root password again: a page in the Webapp, on the same origin, could fake this login."""

    def test_the_login_shows_how_to_open_the_page_and_no_password_field(self):
        self.close_root_login()
        resp, page = self.request("GET", P + "/")
        self.assertEqual((resp.status, resp.getheader("Location")), (303, P + "/login"))
        resp, page = self.request("GET", P + "/login")
        self.assertEqual(resp.status, 200)
        self.assertIn('id="root-login-closed"', page)
        self.assertIn("<code>rc hermes page</code>", page)
        self.assertNotIn('name="password"', page)
        self.assertNotIn("<form", page)

    def test_the_root_password_is_refused_unread_even_with_a_valid_form(self):
        _, page = self.request("GET", P + "/login")
        csrf = self.csrf_of(page)
        self.close_root_login()
        resp, page = self.request("POST", P + "/login", urlencode({"csrf": csrf, "password": "Root-pass-1"}))
        self.assertEqual(resp.status, 403)
        self.assertIn('id="root-login-closed"', page)
        self.assertNotIn("__Host-vps_session", self.cookies)
        self.assertEqual(self.request("GET", P + "/")[0].status, 303)

    def test_a_status_directory_that_cannot_be_read_closes_the_login(self):
        hpage.STATUS = os.path.join(self.status_dir, "gone", "status.json")
        self.assertTrue(hpage.root_login_closed())
        resp, page = self.request("GET", P + "/login")
        self.assertIn('id="root-login-closed"', page)
        hpage.STATUS = os.path.join(self.status_dir, "status.json")
        self.assertFalse(hpage.root_login_closed())

    def test_a_session_from_before_stays_until_it_ends(self):
        self.login()
        self.close_root_login()
        self.assertIn("AI provider", self.page())


class TheLink(HermesPageTest):
    """The single-use link rc hermes page prints: it opens one session, once, within ten minutes."""

    def test_a_link_opens_one_session_once(self):
        self.close_root_login()
        token = self.make_link()
        resp, page = self.request("GET", f"{P}/link?t={token}")
        self.assertEqual(resp.status, 200)
        # The GET alone uses nothing up (a link preview leaves it working).
        self.assertEqual(len(os.listdir(self.links)), 1)
        self.assertIn(f'action="{P}/link"', page)
        resp, _ = self.request("POST", P + "/link", urlencode({"csrf": self.csrf_of(page), "t": token}))
        self.assertEqual((resp.status, resp.getheader("Location")), (303, P + "/"))
        self.assertIn("AI provider", self.page())
        self.assertEqual(os.listdir(self.links), [])
        # Used up: a second visit with it opens nothing.
        self.cookies.pop("__Host-vps_session")
        resp, page = self.open_link(token)
        self.assertEqual(resp.status, 403)
        self.assertIn("used already or has expired", page)
        self.assertNotIn("__Host-vps_session", self.cookies)

    def test_an_expired_a_made_up_or_a_too_long_link_opens_nothing_and_is_used_up(self):
        for token, expect in ((self.make_link(ttl=-1), 403), (pagelib.secrets.token_urlsafe(32), 403),
                              (self.make_link(ttl=3600), 403)):
            resp, _ = self.open_link(token)
            self.assertEqual(resp.status, expect)
            self.assertNotIn("__Host-vps_session", self.cookies)
        self.assertEqual(os.listdir(self.links), [])
        resp, page = self.request("GET", f"{P}/link?t=short")
        self.assertEqual(resp.status, 400)
        self.assertNotIn("<form", page)

    def test_the_link_form_needs_its_csrf_value_and_this_origin(self):
        token = self.make_link()
        resp, page = self.request("GET", f"{P}/link?t={token}")
        csrf = self.csrf_of(page)
        resp, _ = self.request("POST", P + "/link", urlencode({"csrf": "x" * 43, "t": token}))
        self.assertEqual(resp.status, 403)
        resp, _ = self.request("POST", P + "/link", urlencode({"csrf": csrf, "t": token}),
                               headers={"Origin": "https://evil.example.com"})
        self.assertEqual(resp.status, 403)
        # Neither used the link up.
        self.assertEqual(len(os.listdir(self.links)), 1)
        resp, _ = self.request("POST", P + "/link", urlencode({"csrf": csrf, "t": token}))
        self.assertEqual(resp.status, 303)

    def test_a_link_session_does_not_ask_the_password_check_and_logs_out(self):
        self.close_root_login()
        self.open_link(self.make_link())
        self.listener.close()
        page = self.page()
        resp, _ = self.request("POST", P + "/logout", urlencode({"csrf": self.csrf_of(page)}))
        self.assertEqual((resp.status, resp.getheader("Location")), (303, P + "/login"))
        self.assertEqual(self.request("GET", P + "/")[0].status, 303)

    def test_two_visits_with_one_link_get_one_session(self):
        token = self.make_link()
        results = []
        pages = [self.request("GET", f"{P}/link?t={token}")[1] for _ in range(2)]

        def go(page):
            conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
            conn.request("POST", P + "/link", body=urlencode({"csrf": self.csrf_of(page), "t": token}).encode(),
                         headers={"Host": HOST, "Content-Type": "application/x-www-form-urlencoded",
                                  "Origin": "https://" + HOST,
                                  "Cookie": f"__Host-vps_csrf={self.csrf_of(page)}"})
            results.append(conn.getresponse().status)
            conn.close()
        threads = [threading.Thread(target=go, args=(p,)) for p in pages]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        self.assertEqual(sorted(results), [303, 403])


class TheFetchMetadata(HermesPageTest):
    """A request the browser marks as a script's, a frame's or anything but a page of its own is
    refused before anything else, logged in or not: a script in the Webapp cannot read the page or
    send its forms."""

    def test_a_scripts_request_or_a_frame_is_refused_and_a_navigation_is_not(self):
        self.login()
        for headers in ({"Sec-Fetch-Mode": "cors", "Sec-Fetch-Dest": "empty"},
                        {"Sec-Fetch-Mode": "same-origin", "Sec-Fetch-Dest": "empty"},
                        {"Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "iframe"},
                        {"Sec-Fetch-Mode": "no-cors", "Sec-Fetch-Dest": "image"},
                        {"Sec-Fetch-Dest": "serviceworker"}):
            for path in (P + "/", P + "/login", P + "/link?t=" + "a" * 43, "/"):
                resp, page = self.request("GET", path, headers=headers)
                self.assertEqual(resp.status, 403, (path, headers))
                self.assertNotIn("AI provider", page)
        resp, page = self.request("GET", P + "/", headers={"Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"})
        self.assertEqual(resp.status, 200)
        self.assertIn("AI provider", page)

    def test_a_scripts_post_is_refused_and_queues_nothing(self):
        self.login()
        csrf = self.csrf_of(self.page())
        body = urlencode({"csrf": csrf, "mode": "off"})
        resp, _ = self.request("POST", P + "/webapp", body, headers={"Sec-Fetch-Mode": "cors", "Sec-Fetch-Dest": "empty"})
        self.assertEqual(resp.status, 403)
        self.assertEqual(self.inbox_files(), [])
        resp, _ = self.request("POST", P + "/webapp", body, headers={"Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"})
        self.assertEqual(resp.status, 303)
        self.assertEqual(self.queued(), {"section": "webapp", "mode": "off"})

    def test_two_values_of_a_header_are_refused(self):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        conn.putrequest("GET", P + "/healthz", skip_host=True)
        conn.putheader("Host", HOST)
        conn.putheader("Sec-Fetch-Mode", "navigate")
        conn.putheader("Sec-Fetch-Mode", "cors")
        conn.endheaders()
        self.assertEqual(conn.getresponse().status, 403)
        conn.close()
        # The container's health check sends neither.
        self.assertEqual(self.request("GET", P + "/healthz")[0].status, 200)


if __name__ == "__main__":
    unittest.main()
