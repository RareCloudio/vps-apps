"""Unit tests of apps/qdrant/page.py, the Qdrant server page: what it shows after the login, and the
"Make a new API key" request it hands to the host. Run by tests/app_qdrant.bats."""

import hashlib
import http.client
import importlib.util
import json
import os
import re
import socket
import stat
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
qpage = load("qpage", os.path.join(APPS, "qdrant", "page.py"))
pagelib = qpage.pagelib
CRYPT = auth.Crypt()
HOST = "qdrant.example.com"
# The key the page shows, made at run time so no scanner reads a fixture as a real key.
HEX64 = "".join(f"{i:x}" for i in range(16)) * 4


class QdrantPageTest(unittest.TestCase):
    def setUp(self):
        d = tempfile.mkdtemp()
        self.dir = d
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

        self.key_dir = os.path.join(d, "key")
        self.status_dir = os.path.join(d, "status")
        self.inbox = os.path.join(d, "inbox")
        for x in (self.key_dir, self.status_dir, self.inbox):
            os.mkdir(x)
        self.write_key(HEX64)
        qpage.KEY_FILE = os.path.join(self.key_dir, "api-key")
        qpage.STATUS = os.path.join(self.status_dir, "status.json")
        qpage.INBOX = self.inbox
        self.server = pagelib.make_server(qpage.Page, "127.0.0.1", 0, prefix=qpage.PREFIX, auth_socket=self.sock)
        self.server.log = lambda line: self.server.log_lines.append(line)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.cookies = {}

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.listener.close()

    def write_key(self, key):
        with open(os.path.join(self.key_dir, "api-key"), "w", encoding="ascii") as f:
            f.write(key + "\n")

    def write_status(self, **status):
        with open(os.path.join(self.status_dir, "status.json"), "w", encoding="utf-8") as f:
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
    def csrf_of(html):
        m = re.search(r'name="csrf" value="([^"]*)"', html)
        return m.group(1) if m else ""

    def login(self):
        _, html = self.request("GET", "/_server/login")
        resp, _ = self.request("POST", "/_server/login", urlencode({"csrf": self.csrf_of(html), "password": "Root-pass-1"}))
        self.assertEqual(resp.status, 303)

    def page(self):
        resp, html = self.request("GET", "/_server/")
        self.assertEqual(resp.status, 200)
        return resp, html


class WhatItShows(QdrantPageTest):
    def test_nothing_without_the_login(self):
        resp, html = self.request("GET", "/_server/")
        self.assertEqual((resp.status, resp.getheader("Location")), (303, "/_server/login"))
        self.assertNotIn(HEX64, html)
        _, html = self.request("GET", "/_server/login")
        self.assertNotIn(HEX64, html)

    def test_the_address_the_key_with_a_copy_button_and_the_dashboard_link(self):
        self.login()
        resp, html = self.page()
        self.assertIn(f"<code>https://{HOST}:443</code>", html)
        self.assertIn(f'<code id="api-key">{HEX64}</code>', html)
        self.assertIn('<button type="button" data-copy="api-key"', html)
        self.assertIn('<a href="/dashboard">Open the Qdrant dashboard</a>', html)
        self.assertIn('action="/_server/new-key"', html)
        # The key is on the page once: never inside an example.
        self.assertEqual(html.count(HEX64), 1)

    def test_the_examples_use_the_host_and_a_placeholder_for_the_key(self):
        self.login()
        _, html = self.page()
        self.assertIn(f'curl -H "api-key: $QDRANT_API_KEY" https://{HOST}/collections', html)
        self.assertIn(f'QdrantClient(url="https://{HOST}:443", api_key=os.environ["QDRANT_API_KEY"])', html)
        self.assertIn("import {QdrantClient} from '@qdrant/js-client-rest';", html)
        self.assertIn(f"new QdrantClient({{url: 'https://{HOST}', port: 443, apiKey: process.env.QDRANT_API_KEY}})", html)

    def test_the_copy_script_is_the_only_script_and_the_policy_allows_it_by_hash(self):
        self.login()
        resp, html = self.page()
        scripts = re.findall(r"<script>(.*?)</script>", html, re.S)
        self.assertEqual(len(scripts), 1)
        want = "'sha256-" + __import__("base64").b64encode(hashlib.sha256(scripts[0].encode()).digest()).decode() + "'"
        csp = resp.getheader("Content-Security-Policy")
        self.assertIn("script-src " + want, csp)
        self.assertNotIn("unsafe-inline", csp)
        # The login page has no script.
        self.cookies.clear()
        resp, html = self.request("GET", "/_server/login")
        self.assertNotIn("<script", html)
        self.assertNotIn("script-src", resp.getheader("Content-Security-Policy"))

    def test_another_site_name_shows_that_name_and_a_host_that_is_no_name_is_not_echoed(self):
        self.login()
        _, html = self.request("GET", "/_server/", host="db.example.org")
        self.assertIn("<code>https://db.example.org:443</code>", html)
        _, html = self.request("GET", "/_server/", host='x"><b>.example.com')
        self.assertNotIn("<b>", html)
        self.assertIn("https://&lt;your host&gt;:443", html)

    def test_a_key_that_cannot_be_read_says_so(self):
        self.login()
        os.unlink(os.path.join(self.key_dir, "api-key"))
        _, html = self.page()
        self.assertIn("The API key cannot be read right now.", html)
        self.write_key("not a key")
        _, html = self.page()
        self.assertIn("The API key cannot be read right now.", html)
        self.assertNotIn("not a key", html)

    def test_a_new_key_shows_at_once(self):
        self.login()
        self.write_key("f" * 64)
        _, html = self.page()
        self.assertIn("f" * 64, html)
        self.assertNotIn(HEX64, html)


class TheNewKey(QdrantPageTest):
    def test_the_first_step_asks_to_confirm_and_says_what_stops_working(self):
        self.login()
        _, html = self.page()
        resp, html = self.request("POST", "/_server/new-key", urlencode({"csrf": self.csrf_of(html)}))
        self.assertEqual(resp.status, 200)
        self.assertIn("every access token (JWT) made with it", html)
        self.assertIn("stop working", html)
        self.assertIn('action="/_server/new-key/confirm"', html)
        self.assertEqual(os.listdir(self.inbox), [])

    def test_the_confirmation_drops_one_empty_0600_request_and_the_page_shows_it_waiting(self):
        self.login()
        _, html = self.page()
        resp, _ = self.request("POST", "/_server/new-key/confirm", urlencode({"csrf": self.csrf_of(html)}))
        self.assertEqual((resp.status, resp.getheader("Location")), (303, "/_server/"))
        self.assertEqual(os.listdir(self.inbox), ["request"])
        st = os.stat(os.path.join(self.inbox, "request"))
        self.assertEqual(stat.S_IMODE(st.st_mode), 0o600)
        # The request carries nothing the visitor sent.
        self.assertEqual(st.st_size, 0)
        _, html = self.page()
        self.assertIn("A new API key is being made", html)
        self.assertIn('<meta http-equiv="refresh" content="5">', html)
        self.assertNotIn('action="/_server/new-key"', html)
        # One at a time.
        resp, _ = self.request("POST", "/_server/new-key/confirm", urlencode({"csrf": self.csrf_of(html)}))
        self.assertEqual(resp.status, 409)
        self.assertEqual(os.listdir(self.inbox), ["request"])

    def test_extra_fields_change_nothing_in_the_request(self):
        self.login()
        _, html = self.page()
        self.request("POST", "/_server/new-key/confirm", urlencode({"csrf": self.csrf_of(html), "key": "mine"}))
        self.assertEqual(os.path.getsize(os.path.join(self.inbox, "request")), 0)

    def test_without_the_session_csrf_value_or_a_session_nothing_is_requested(self):
        self.login()
        resp, _ = self.request("POST", "/_server/new-key/confirm", urlencode({"csrf": "x"}))
        self.assertEqual(resp.status, 403)
        self.cookies.pop("__Host-vps_session")
        resp, _ = self.request("POST", "/_server/new-key/confirm", urlencode({"csrf": "x"}))
        self.assertEqual(resp.status, 303)
        self.assertEqual(os.listdir(self.inbox), [])

    def test_the_page_shows_what_the_host_wrote(self):
        self.login()
        self.write_status(state="working", message="Qdrant restarts with the new key.", updated=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))
        _, html = self.page()
        self.assertIn("Qdrant restarts with the new key.", html)
        self.assertIn('http-equiv="refresh"', html)
        self.write_status(state="done", message="A new API key is in force. <b>", updated="2026-11-28T10:00:00Z")
        _, html = self.page()
        self.assertIn("A new API key is in force. &lt;b&gt;", html)
        self.assertNotIn('http-equiv="refresh"', html)
        self.write_status(state="failed", message="Qdrant did not take the new key. The old key still works.", updated="")
        _, html = self.page()
        self.assertIn('class="state-failed"', html)
        with open(os.path.join(self.status_dir, "status.json"), "w") as f:
            f.write("not json")
        _, html = self.page()
        self.assertIn(f'<code id="api-key">{HEX64}</code>', html)
    def test_a_working_status_older_than_15_minutes_shows_as_failed_and_a_new_key_can_be_asked(self):
        self.login()
        stamp = lambda t: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))
        self.write_status(state="working", message="Qdrant restarts with the new key.", updated=stamp(1_800_000_000))
        old = qpage.now
        try:
            qpage.now = lambda: 1_800_000_000 + qpage.STALE_WORKING - 1
            _, html = self.page()
            self.assertIn('class="state-working"', html)
            self.assertNotIn('action="/_server/new-key"', html)
            qpage.now = lambda: 1_800_000_000 + qpage.STALE_WORKING + 1
            _, html = self.page()
            self.assertIn('class="state-failed"', html)
            self.assertIn("cut off before it finished", html)
            self.assertNotIn('http-equiv="refresh"', html)
            self.assertIn('action="/_server/new-key"', html)
        finally:
            qpage.now = old
        # A working status with no time that can be read is not trusted either.
        self.write_status(state="working", message="x", updated="soon")
        _, html = self.page()
        self.assertIn('class="state-failed"', html)

    def test_the_confirmation_is_refused_while_a_new_key_is_being_made(self):
        self.login()
        self.write_status(state="working", message="Qdrant restarts with the new key.",
                          updated=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))
        _, html = self.page()
        resp, html = self.request("POST", "/_server/new-key/confirm", urlencode({"csrf": self.csrf_of(html)}))
        self.assertEqual(resp.status, 409)
        self.assertIn("A new key is already being made.", html)
        self.assertEqual(os.listdir(self.inbox), [])


if __name__ == "__main__":
    unittest.main()
