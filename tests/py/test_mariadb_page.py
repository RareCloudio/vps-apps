"""Unit tests of apps/mariadb/page.py, the MariaDB server page: the connection details it shows
after the login, and the "Make a new password" request it hands to the host. Run by
tests/app_mariadb.bats."""

import ast
import hashlib
import html as htmllib
import http.client
import importlib.util
import json
import os
import re
import shutil
import socket
import stat
import subprocess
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
ppage = load("ppage", os.path.join(APPS, "mariadb", "page.py"))
pagelib = ppage.pagelib
CRYPT = auth.Crypt()
# The server's own name, the one MariaDB's certificate is for; the page is also served on an
# extra domain.
HOST = "db.example.com"
EXTRA = "db.example.org"
# The password the page shows, made at run time so no scanner reads a fixture as a real one.
HEX64 = "".join(f"{i:x}" for i in range(16)) * 4
URL = f"mysql://admin:{HEX64}@{HOST}:3306/app?ssl-mode=VERIFY_IDENTITY"


class MariadbPageTest(unittest.TestCase):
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
        self.write_password(HEX64)
        self.write_file("host", HOST + "\n")
        self.write_file("cert-expiry", "2027-02-28\n")
        ppage.PASSWORD_FILE = os.path.join(self.key_dir, "password")
        ppage.STATUS = os.path.join(self.status_dir, "status.json")
        ppage.HOST_FILE = os.path.join(self.status_dir, "host")
        ppage.CERT_EXPIRY = os.path.join(self.status_dir, "cert-expiry")
        ppage.INBOX = self.inbox
        self.server = pagelib.make_server(ppage.Page, "127.0.0.1", 0, prefix=ppage.PREFIX, auth_socket=self.sock)
        self.server.log = lambda line: self.server.log_lines.append(line)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.cookies = {}

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.listener.close()

    def write_password(self, pw):
        with open(os.path.join(self.key_dir, "password"), "w", encoding="ascii") as f:
            f.write(pw + "\n")

    def write_file(self, name, text):
        with open(os.path.join(self.status_dir, name), "w", encoding="utf-8") as f:
            f.write(text)

    def write_status(self, **status):
        self.write_file("status.json", json.dumps(status))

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

    def login(self, host=HOST):
        _, html = self.request("GET", "/_server/login", host=host)
        resp, _ = self.request("POST", "/_server/login", urlencode({"csrf": self.csrf_of(html), "password": "Root-pass-1"}),
                               host=host)
        self.assertEqual(resp.status, 303)

    def page(self, host=HOST):
        resp, html = self.request("GET", "/_server/", host=host)
        self.assertEqual(resp.status, 200)
        return resp, html

    @staticmethod
    def element(html, ident):
        """The text of the element with this id, unescaped as the browser reads it, or None."""
        m = re.search(r'<(\w+) id="' + re.escape(ident) + r'">(.*?)</\1>', html, re.S)
        return htmllib.unescape(m.group(2)) if m else None


class WhatItShows(MariadbPageTest):
    def test_nothing_without_the_login(self):
        resp, html = self.request("GET", "/_server/")
        self.assertEqual((resp.status, resp.getheader("Location")), (303, "/_server/login"))
        self.assertNotIn(HEX64, html)
        self.assertNotIn("3306", html)
        _, html = self.request("GET", "/_server/login")
        self.assertNotIn(HEX64, html)
        self.assertNotIn(HOST + ":3306", html)
        self.assertNotIn("<script", html)

    def test_the_connection_details(self):
        self.login()
        _, html = self.page()
        self.assertEqual(self.element(html, "host"), HOST)
        self.assertEqual(self.element(html, "port"), "3306")
        self.assertEqual(self.element(html, "database"), "app")
        self.assertEqual(self.element(html, "user"), "admin")
        for ident in ("host", "port", "database", "user"):
            self.assertIn(f'<button type="button" data-copy="{ident}"', html)
        # The certificate's expiry, from the file certsync writes.
        self.assertIn("2027-02-28", html)

    def test_the_password_is_behind_a_show_control_with_a_copy_button(self):
        self.login()
        resp, html = self.page()
        self.assertEqual(self.element(html, "password"), HEX64)
        # Hidden until shown: inside a closed <details>, and copied without being shown.
        m = re.search(r"<details>\s*<summary>([^<]*)</summary>(.*?)</details>", html, re.S)
        self.assertIsNotNone(m)
        self.assertIn("Show", m.group(1))
        self.assertIn('id="password"', m.group(2))
        self.assertNotIn("<details open", html)
        self.assertIn('<button type="button" data-copy="password"', html)
        # Never kept by a browser or a proxy cache.
        self.assertEqual(resp.getheader("Cache-Control"), "no-store")

    def test_the_connection_string_is_hidden_too_and_copied_whole(self):
        self.login()
        _, html = self.page()
        self.assertEqual(self.element(html, "database-url"), URL)
        self.assertIn('<button type="button" data-copy="database-url"', html)
        hidden = "".join(re.findall(r"<details>(.*?)</details>", html, re.S))
        self.assertIn('id="database-url"', hidden)
        # The password is on the page in those two places only, both behind a show control: never in
        # an example, a link or a form.
        self.assertEqual(html.count(HEX64), 2)
        self.assertEqual(hidden.count(HEX64), 2)
        self.assertNotIn(HEX64, "".join(re.findall(r'(?:href|action|value)="[^"]*"', html)))

    def test_the_examples_read_the_password_from_mysql_pwd(self):
        self.login()
        _, html = self.page()
        examples = [self.element(html, f"example-{i}") for i in range(4)]
        for b in examples:
            self.assertIsNotNone(b)
            self.assertNotIn(HEX64, b)
            self.assertNotIn("DATABASE_URL", b)
        self.assertIsNone(self.element(html, "example-4"))
        mariadb, mysql, python, node = examples
        ca = "/etc/ssl/certs/ca-certificates.crt"
        # The mariadb and mysql clients read MYSQL_PWD themselves, which the hint shows how to set
        # without echoing it. Each verifies the certificate against the system's CA certificates and
        # checks the name: mariadb with --ssl-verify-server-cert and --ssl-ca (without --ssl-ca a
        # client of 11.4 or newer may accept a certificate by the password's fingerprint instead),
        # mysql with VERIFY_IDENTITY.
        self.assertEqual(mariadb, f"mariadb --host={HOST} --port=3306 --user=admin \\\n"
                                  f"  --ssl-verify-server-cert --ssl-ca={ca} app")
        self.assertEqual(mysql, f"mysql --host={HOST} --port=3306 --user=admin \\\n"
                                f"  --ssl-mode=VERIFY_IDENTITY --ssl-ca={ca} app")
        self.assertIn("<code>read -rs MYSQL_PWD &amp;&amp; export MYSQL_PWD</code>", html)
        # PyMySQL verifies nothing without a CA or a context: the example gives the default context,
        # which checks the chain and the name.
        self.assertIn("ssl=ssl.create_default_context()", python)
        self.assertIn('password=os.environ["MYSQL_PWD"]', python)
        self.assertIn(f'host="{HOST}"', python)
        # mysql2 checks the name only with verifyIdentity.
        self.assertIn("ssl: { rejectUnauthorized: true, verifyIdentity: true }", node)
        self.assertIn("password: process.env.MYSQL_PWD", node)
        self.assertIn(f"host: '{HOST}'", node)
        for i in range(4):
            self.assertIn(f'<button type="button" data-copy="example-{i}"', html)
        self.assertIn("<code>sudo apt install mariadb-client</code>", html)
        self.assertIn("<code>pip install PyMySQL</code>", html)
        self.assertIn("<code>npm install mysql2</code>", html)
        self.assertIn("It is an ES module", html)
        self.assertIn("<code>.mjs</code>", html)
        self.assertIn('<code>"type": "module"</code>', html)

    def test_the_python_example_parses_and_the_node_one_too_when_node_is_here(self):
        # What a customer copies must run: a typo in the template would break it for everyone.
        self.login()
        _, html = self.page()
        ast.parse(self.element(html, "example-2"))
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is not installed")
        path = os.path.join(self.dir, "example.mjs")
        with open(path, "w", encoding="utf-8") as f:
            f.write(self.element(html, "example-3"))
        run = subprocess.run([node, "--check", path], capture_output=True, text=True, timeout=60)
        self.assertEqual(run.returncode, 0, run.stderr)

    def test_the_connection_string_hint_gives_each_tool_its_own_tls_setting(self):
        # Some connectors ignore ssl-mode in a URL (mysql2, PyMySQL, SQLAlchemy): the hint must not
        # promise that the URL alone verifies, and it says how those tools take TLS.
        self.login()
        _, html = self.page()
        text = htmllib.unescape(re.sub(r"<[^>]+>", "", html))
        self.assertNotIn("asks the MySQL and MariaDB connectors to", text)
        self.assertIn("mysql2, PyMySQL and SQLAlchemy ignore it", text)
        self.assertIn('connect_args={"ssl": ssl.create_default_context()}', text)
        self.assertIn("verifies the certificate and the name", text)

    def test_the_mysql_hint_names_debian_and_mysql_9(self):
        # On Debian, mysql is MariaDB's client, which takes no --ssl-mode; a MySQL 9 client may need
        # its mysql_native_password plugin, which admin logs in with.
        self.login()
        _, html = self.page()
        text = htmllib.unescape(re.sub(r"<[^>]+>", "", html))
        self.assertIn("On Debian, mysql is MariaDB's client: use the mariadb example there.", text)
        self.assertIn("A MySQL 9 client may need its mysql_native_password plugin", text)

    def test_tls_only_is_said(self):
        self.login()
        _, html = self.page()
        text = htmllib.unescape(re.sub(r"<[^>]+>", "", html))
        self.assertIn("TLS only: a connection without TLS is refused.", text)

    def test_no_weaker_tls_setting_is_ever_offered(self):
        self.login()
        _, html = self.page()
        for weak in ("ssl-mode=REQUIRED", "ssl-mode=PREFERRED", "ssl-mode=DISABLED", "VERIFY_CA", "--skip-ssl",
                     "--ssl-verify-server-cert=0", "rejectUnauthorized: false", "verifyIdentity: false",
                     "check_hostname = False", "CERT_NONE"):
            self.assertNotIn(weak, html)
        with open(os.path.join(APPS, "mariadb", "page.py"), encoding="utf-8") as f:
            source = f.read()
        self.assertNotIn("rejectUnauthorized: false", source)

    def test_the_hint_names_rc_mariadb(self):
        self.login()
        _, html = self.page()
        self.assertIn("<code>rc mariadb</code>", html)

    def test_the_hint_says_root_gives_rights_beyond_app(self):
        # admin has the grant option on app alone, so the page must not promise that admin gives
        # another account rights on its other databases: root does that, next to CREATE USER.
        self.login()
        _, html = self.page()
        self.assertNotIn("rights on its databases", html)
        self.assertIn("rights on another database", html)
        self.assertIn("rights on <code>app</code>", html)

    def test_the_hint_says_new_accounts_match_by_ip(self):
        # skip_name_resolve: an account for localhost or a host name never matches a network client
        # (checked on 12.3.4), so the page says which hosts to give a new account.
        self.login()
        _, html = self.page()
        text = htmllib.unescape(re.sub(r"<[^>]+>", "", html))
        self.assertIn("give a new account the host '%' or a client's IP address, not localhost or a "
                      "host name: MariaDB matches a network connection by its IP address alone.", text)

    def test_an_extra_domain_still_shows_the_server_name_the_certificate_is_for(self):
        self.login(host=EXTRA)
        _, html = self.page(host=EXTRA)
        self.assertEqual(self.element(html, "host"), HOST)
        self.assertNotIn(EXTRA + ":3306", html)
        self.assertEqual(self.element(html, "database-url"), URL)

    def test_a_host_file_that_is_no_name_is_not_echoed(self):
        self.login()
        self.write_file("host", 'x"><b>.example.com\n')
        _, html = self.page()
        self.assertNotIn("<b>", html)
        self.assertIn("&lt;your server name&gt;", html)

    def test_a_password_that_cannot_be_read_says_so(self):
        self.login()
        os.unlink(os.path.join(self.key_dir, "password"))
        _, html = self.page()
        self.assertIn("The password cannot be read right now.", html)
        self.assertIsNone(self.element(html, "database-url"))
        self.write_password("not a password")
        _, html = self.page()
        self.assertIn("The password cannot be read right now.", html)
        self.assertNotIn("not a password", html)

    def test_an_unknown_certificate_expiry_says_so(self):
        self.login()
        os.unlink(os.path.join(self.status_dir, "cert-expiry"))
        _, html = self.page()
        self.assertIn("The certificate's expiry date is not known yet.", html)
        self.write_file("cert-expiry", "<b>soon</b>\n")
        _, html = self.page()
        self.assertNotIn("soon", html)

    def test_a_new_password_shows_at_once(self):
        self.login()
        self.write_password("f" * 64)
        _, html = self.page()
        self.assertEqual(self.element(html, "password"), "f" * 64)
        self.assertNotIn(HEX64, html)

    def test_the_copy_script_is_the_only_script_and_the_policy_allows_it_by_hash(self):
        self.login()
        resp, html = self.page()
        scripts = re.findall(r"<script>(.*?)</script>", html, re.S)
        self.assertEqual(len(scripts), 1)
        want = "'sha256-" + __import__("base64").b64encode(hashlib.sha256(scripts[0].encode()).digest()).decode() + "'"
        csp = resp.getheader("Content-Security-Policy")
        self.assertIn("script-src " + want, csp)
        self.assertNotIn("unsafe-inline", csp)
        # Every copy button names an element that exists.
        for ident in re.findall(r'data-copy="([^"]+)"', html):
            self.assertIsNotNone(self.element(html, ident), ident)


class TheNewPassword(MariadbPageTest):
    def test_the_first_step_asks_to_confirm_and_says_what_happens(self):
        self.login()
        _, html = self.page()
        self.assertIn('action="/_server/new-password"', html)
        resp, html = self.request("POST", "/_server/new-password", urlencode({"csrf": self.csrf_of(html)}))
        self.assertEqual(resp.status, 200)
        self.assertIn("keep their session", html)
        self.assertIn('action="/_server/new-password/confirm"', html)
        self.assertNotIn(HEX64, html)
        self.assertEqual(os.listdir(self.inbox), [])

    def test_the_confirmation_drops_one_empty_0600_request_and_the_page_shows_it_waiting(self):
        self.login()
        _, html = self.page()
        resp, _ = self.request("POST", "/_server/new-password/confirm", urlencode({"csrf": self.csrf_of(html)}))
        self.assertEqual((resp.status, resp.getheader("Location")), (303, "/_server/"))
        self.assertEqual(os.listdir(self.inbox), ["request"])
        st = os.stat(os.path.join(self.inbox, "request"))
        self.assertEqual(stat.S_IMODE(st.st_mode), 0o600)
        # The request carries nothing the visitor sent: the host makes the password.
        self.assertEqual(st.st_size, 0)
        _, html = self.page()
        self.assertIn("A new password is being set", html)
        self.assertIn('<meta http-equiv="refresh" content="5">', html)
        self.assertNotIn('action="/_server/new-password"', html)
        # One at a time.
        resp, _ = self.request("POST", "/_server/new-password/confirm", urlencode({"csrf": self.csrf_of(html)}))
        self.assertEqual(resp.status, 409)
        self.assertEqual(os.listdir(self.inbox), ["request"])

    def test_extra_fields_change_nothing_in_the_request(self):
        self.login()
        _, html = self.page()
        self.request("POST", "/_server/new-password/confirm", urlencode({"csrf": self.csrf_of(html), "password": "mine"}))
        self.assertEqual(os.path.getsize(os.path.join(self.inbox, "request")), 0)

    def test_without_the_session_csrf_value_or_a_session_nothing_is_requested(self):
        self.login()
        resp, _ = self.request("POST", "/_server/new-password/confirm", urlencode({"csrf": "x"}))
        self.assertEqual(resp.status, 403)
        self.cookies.pop("__Host-vps_session")
        resp, _ = self.request("POST", "/_server/new-password/confirm", urlencode({"csrf": "x"}))
        self.assertEqual(resp.status, 303)
        self.assertEqual(os.listdir(self.inbox), [])

    def test_a_confirmation_from_another_origin_is_refused_and_requests_nothing(self):
        self.login()
        _, html = self.page()
        csrf = self.csrf_of(html)
        for origin in ("https://evil.example.com", "http://" + HOST, "null"):
            resp, _ = self.request("POST", "/_server/new-password/confirm", urlencode({"csrf": csrf}),
                                   headers={"Origin": origin})
            self.assertEqual(resp.status, 403, origin)
        self.assertEqual(os.listdir(self.inbox), [])
        # The same form from the page's own origin goes through.
        resp, _ = self.request("POST", "/_server/new-password/confirm", urlencode({"csrf": csrf}))
        self.assertEqual(resp.status, 303)
        self.assertEqual(os.listdir(self.inbox), ["request"])

    def test_paths_outside_the_prefix_show_nothing_even_logged_in(self):
        self.login()
        for path in ("/", "/new-password", "/new-password/confirm", "/_serverx/", "/x/_server/",
                     "/_server/../new-password"):
            for method in ("GET", "POST"):
                body = urlencode({"csrf": "x"}) if method == "POST" else None
                resp, html = self.request(method, path, body)
                self.assertEqual(resp.status, 404, (method, path))
                self.assertNotIn(HEX64, html)
                self.assertNotIn(HOST + ":3306", html)
        self.assertEqual(os.listdir(self.inbox), [])

    def test_the_page_shows_what_the_host_wrote(self):
        self.login()
        now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        self.write_status(state="working", message="The new password is being set and checked.", updated=now)
        _, html = self.page()
        self.assertIn("The new password is being set and checked.", html)
        self.assertIn('http-equiv="refresh"', html)
        self.write_status(state="done", message="The new password is in force. <b>", updated="2026-12-02T10:00:00Z")
        _, html = self.page()
        self.assertIn("The new password is in force. &lt;b&gt;", html)
        self.assertNotIn('http-equiv="refresh"', html)
        self.write_status(state="failed", message="The password was not changed. The old one still works.", updated="")
        _, html = self.page()
        self.assertIn('class="state-failed"', html)
        self.write_file("status.json", "not json")
        _, html = self.page()
        self.assertEqual(self.element(html, "password"), HEX64)

    def test_a_working_status_older_than_15_minutes_shows_as_failed_and_a_new_password_can_be_asked(self):
        self.login()
        stamp = lambda t: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))
        self.write_status(state="working", message="x", updated=stamp(1_800_000_000))
        old = ppage.now
        try:
            ppage.now = lambda: 1_800_000_000 + ppage.STALE_WORKING - 1
            _, html = self.page()
            self.assertIn('class="state-working"', html)
            self.assertNotIn('action="/_server/new-password"', html)
            ppage.now = lambda: 1_800_000_000 + ppage.STALE_WORKING + 1
            _, html = self.page()
            self.assertIn('class="state-failed"', html)
            # The same words the host writes for a run that was cut.
            self.assertIn("Setting the new password was interrupted. Make a new password again.", html)
            self.assertNotIn('http-equiv="refresh"', html)
            self.assertIn('action="/_server/new-password"', html)
        finally:
            ppage.now = old
        self.write_status(state="working", message="x", updated="soon")
        _, html = self.page()
        self.assertIn('class="state-failed"', html)

    def test_the_confirmation_is_refused_while_a_new_password_is_being_set(self):
        self.login()
        self.write_status(state="working", message="x", updated=time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))
        _, html = self.page()
        resp, html = self.request("POST", "/_server/new-password/confirm", urlencode({"csrf": self.csrf_of(html)}))
        self.assertEqual(resp.status, 409)
        self.assertIn("A new password is already being set.", html)
        self.assertEqual(os.listdir(self.inbox), [])


if __name__ == "__main__":
    unittest.main()
