"""Unit tests of apps/hermes/page.py, the Hermes Agent setup page: the login in front of it, what it
shows, and the requests it hands to the host. Run by tests/app_hermes.bats."""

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
        os.mkdir(self.status_dir)
        os.mkdir(self.inbox)
        hpage.STATUS = os.path.join(self.status_dir, "status.json")
        hpage.INBOX = self.inbox
        self.server = pagelib.make_server(hpage.Page, "127.0.0.1", 0, auth_socket=self.sock)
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
        _, page = self.request("GET", "/login")
        resp, _ = self.request("POST", "/login", urlencode({"csrf": self.csrf_of(page), "password": "Root-pass-1"}))
        self.assertEqual(resp.status, 303)

    def page(self):
        resp, page = self.request("GET", "/")
        self.assertEqual(resp.status, 200)
        return page

    def post(self, path, fields, csrf=True):
        page = self.page()
        body = dict(fields)
        if csrf:
            body["csrf"] = self.csrf_of(page)
        return self.request("POST", path, urlencode(body))

    def inbox_files(self):
        return sorted(os.listdir(self.inbox))

    def queued(self):
        with open(os.path.join(self.inbox, "request"), encoding="ascii") as f:
            return json.load(f)


class TheLogin(HermesPageTest):
    def test_nothing_shows_without_a_session_but_the_login_for_the_root_password(self):
        resp, page = self.request("GET", "/")
        self.assertEqual((resp.status, resp.getheader("Location")), (303, "/login"))
        resp, page = self.request("GET", "/login")
        self.assertEqual(resp.status, 200)
        self.assertIn('name="password"', page)
        self.assertNotIn("AI provider", page)
        self.assertNotIn('action="/telegram"', page)

    def test_a_wrong_password_gets_no_session(self):
        _, page = self.request("GET", "/login")
        resp, _ = self.request("POST", "/login", urlencode({"csrf": self.csrf_of(page), "password": "wrong"}))
        self.assertNotEqual(resp.status, 303)
        resp, _ = self.request("GET", "/")
        self.assertEqual(resp.status, 303)

    def test_a_form_without_a_session_is_sent_to_the_login_and_writes_nothing(self):
        resp, _ = self.request("POST", "/telegram", urlencode({"token": TG_TOKEN, "allowed_users": "12345"}))
        self.assertEqual((resp.status, resp.getheader("Location")), (303, "/login"))
        self.assertEqual(self.inbox_files(), [])


class WhatItShows(HermesPageTest):
    def test_the_forms_each_with_the_sessions_csrf_value(self):
        self.login()
        page = self.page()
        csrf = self.csrf_of(page)
        self.assertTrue(csrf)
        for action in ("/provider", "/telegram", "/discord", "/slack"):
            self.assertIn(f'action="{action}"', page)
        self.assertEqual(page.count(f'name="csrf" value="{csrf}"'), 5)
        self.assertIn('<option value="openrouter" selected>OpenRouter</option>', page)
        self.assertIn("Allow only yourself and people you trust", page)
        self.assertIn("rc hermes setup", page)
        # The API address takes https, and http only on a private network.
        self.assertIn("https://, or http:// on a private address (10.x, 172.16 to 172.31, 192.168.x)", page)
        # Nothing set up: no "turn off" button.
        self.assertNotIn('action="/remove"', page)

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

    def test_a_waiting_or_working_change_reloads_the_page(self):
        self.write_status({"state": "working", "message": ""})
        self.login()
        page = self.page()
        self.assertIn("Applying your change", page)
        self.assertIn('http-equiv="refresh"', page)


class TheRequests(HermesPageTest):
    def test_a_telegram_form_writes_one_0600_request_with_the_exact_values(self):
        self.login()
        resp, _ = self.post("/telegram", {"token": TG_TOKEN, "allowed_users": "12345, 67890"})
        self.assertEqual((resp.status, resp.getheader("Location")), (303, "/"))
        self.assertEqual(self.inbox_files(), ["request"])
        st = os.stat(os.path.join(self.inbox, "request"))
        self.assertEqual(stat.S_IMODE(st.st_mode), 0o600)
        self.assertEqual(self.queued(), {"section": "telegram", "token": TG_TOKEN, "allowed_users": ["12345", "67890"]})

    def test_a_provider_and_a_slack_and_a_remove_form(self):
        self.login()
        self.post("/provider", {"provider": "openrouter", "model": "anthropic/claude-sonnet-4", "base_url": "",
                                "api_key": OR_KEY})
        self.assertEqual(self.queued(), {"section": "provider", "provider": "openrouter",
                                         "model": "anthropic/claude-sonnet-4", "base_url": "", "api_key": OR_KEY})
        os.unlink(os.path.join(self.inbox, "request"))
        self.post("/slack", {"bot_token": SLACK_BOT, "app_token": SLACK_APP, "allowed_users": "U012AB3CD4E"})
        self.assertEqual(self.queued()["allowed_users"], ["U012AB3CD4E"])
        os.unlink(os.path.join(self.inbox, "request"))
        self.post("/remove", {"platform": "discord"})
        self.assertEqual(self.queued(), {"section": "remove", "platform": "discord"})

    def test_a_chat_platform_without_an_allowed_user_is_refused(self):
        self.login()
        resp, page = self.post("/telegram", {"token": TG_TOKEN, "allowed_users": ""})
        self.assertEqual(resp.status, 400)
        self.assertIn("Enter your Telegram user id", page)
        resp, page = self.post("/telegram", {"token": TG_TOKEN, "allowed_users": "*"})
        self.assertEqual(resp.status, 400)
        self.assertEqual(self.inbox_files(), [])

    def test_an_invalid_value_is_refused_the_secret_never_echoed_the_rest_kept(self):
        self.login()
        resp, page = self.post("/telegram", {"token": TG_TOKEN, "allowed_users": "12345, nope"})
        self.assertEqual(resp.status, 400)
        self.assertNotIn(TG_TOKEN, page)
        self.assertIn('value="12345, nope"', page)
        resp, page = self.post("/provider", {"provider": "custom", "model": "m", "base_url": "ftp://x", "api_key": OR_KEY})
        self.assertEqual(resp.status, 400)
        self.assertNotIn(OR_KEY, page)
        self.assertIn('<option value="custom" selected>', page)
        self.assertEqual(self.inbox_files(), [])

    def test_a_form_without_the_csrf_value_or_from_another_origin_writes_nothing(self):
        self.login()
        resp, _ = self.post("/telegram", {"token": TG_TOKEN, "allowed_users": "12345"}, csrf=False)
        self.assertEqual(resp.status, 403)
        page = self.page()
        body = urlencode({"csrf": self.csrf_of(page), "token": TG_TOKEN, "allowed_users": "12345"})
        resp, _ = self.request("POST", "/telegram", body, headers={"Origin": "https://evil.example"})
        self.assertEqual(resp.status, 403)
        resp, _ = self.request("POST", "/telegram", body, headers={"Origin": "null", "Sec-Fetch-Site": "cross-site"})
        self.assertEqual(resp.status, 403)
        self.assertEqual(self.inbox_files(), [])

    def test_one_change_at_a_time(self):
        self.login()
        self.post("/remove", {"platform": "discord"})
        resp, page = self.post("/telegram", {"token": TG_TOKEN, "allowed_users": "12345"})
        self.assertEqual(resp.status, 409)
        self.assertNotIn(TG_TOKEN, page)
        self.assertEqual(self.queued(), {"section": "remove", "platform": "discord"})

    def test_a_path_that_is_no_form_is_not_found(self):
        self.login()
        resp, _ = self.post("/webapp", {"enabled": "true"})
        self.assertEqual(resp.status, 404)
        self.assertEqual(self.inbox_files(), [])

    def test_the_log_has_no_secret(self):
        self.login()
        self.post("/telegram", {"token": TG_TOKEN, "allowed_users": "12345"})
        self.post("/provider", {"provider": "openrouter", "model": "x", "base_url": "", "api_key": OR_KEY})
        text = "\n".join(self.server.log_lines)
        self.assertIn("POST /telegram", text)
        self.assertNotIn(TG_TOKEN, text)
        self.assertNotIn(OR_KEY, text)


if __name__ == "__main__":
    unittest.main()
