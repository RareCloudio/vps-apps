"""Unit tests of apps/_page-common/pagelib.py, the login, sessions and CSRF shared by the server pages.

A small demo page is built on the library and served on a free loopback port, with the real password
check service (auth.py) on a unix socket in a temp dir. Run by tests/page_common.bats.
"""

import http.client
import importlib.util
import json
import os
import re
import socket
import sys
import tempfile
import threading
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
COMMON = os.path.join(HERE, "..", "..", "apps", "_page-common")


def load(name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(COMMON, name + ".py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


auth = load("auth")
pagelib = load("pagelib")
CRYPT = auth.Crypt()
HOST = "page.example.com"


class Clock:
    def __init__(self):
        self.now = 5000.0

    def __call__(self):
        return self.now


class Demo(pagelib.Handler):
    """A protected page at <prefix>/ with one form, the way the runner and Qdrant pages use the library."""

    title = "Demo page"
    post_paths = ("/do",)

    def app_get(self, path, session):
        if path != self.prefix + "/":
            return False
        body = (f'<section><p>secret content</p><form method="post" action="{self.prefix}/do">'
                f'{self.csrf_field(session)}<button>Do</button></form></section>')
        self.page(200, body, session)
        return True

    def app_post(self, path, form, session):
        if path != self.prefix + "/do":
            return False
        self.server.done.append(form)
        self.redirect(self.prefix + "/")
        return True


class PageTest(unittest.TestCase):
    prefix = ""

    def setUp(self):
        d = tempfile.mkdtemp()
        self.shadow = os.path.join(d, "shadow")
        with open(self.shadow, "w", encoding="ascii") as f:
            f.write(f"root:{CRYPT.hash(b'Root-pass-1')}:19000:0:99999:7:::\n")
        self.sock = os.path.join(d, "auth.sock")
        self.none = os.path.join(d, "none")
        self.auth_clock = Clock()
        self.auth_log = []
        self.start_auth()

        self.clock = Clock()
        self.server = pagelib.make_server(Demo, "127.0.0.1", 0, prefix=self.prefix, auth_socket=self.sock,
                                          clock=self.clock)
        self.server.done = []
        # The page's log, kept for the tests and not printed.
        self.server.log = lambda line: self.server.log_lines.append(line)
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.cookies = {}

    def start_auth(self):
        """The real password check on self.sock, a new process's worth: a new fingerprint key."""
        self.auth_listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.auth_listener.bind(self.sock)
        self.auth_listener.listen(16)
        svc = auth.Service(auth.Checker(CRYPT, self.shadow, self.none, seen=self.none + ".seen"),
                           auth.Limiter(self.auth_clock),
                           self.auth_clock, lambda a, r: self.auth_log.append(f"{a} {r}"))
        threading.Thread(target=auth.serve, args=(self.auth_listener, svc), daemon=True).start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.auth_listener.close()

    def request(self, method, path, body=None, headers=None, origin=True, cookies=True):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        h = {"Host": HOST}
        if body is not None:
            h["Content-Type"] = "application/x-www-form-urlencoded"
            if origin:
                h["Origin"] = "https://" + HOST
        if cookies and self.cookies:
            h["Cookie"] = "; ".join(f"{k}={v}" for k, v in self.cookies.items())
        h.update(headers or {})
        if isinstance(body, str):
            body = body.encode("utf-8")
        conn.request(method, path, body=body, headers=h)
        resp = conn.getresponse()
        data = resp.read().decode("utf-8", "replace")
        for raw in resp.headers.get_all("Set-Cookie") or []:
            name, value = raw.split(";", 1)[0].split("=", 1)
            if "Max-Age=0" in raw:
                self.cookies.pop(name, None)
            else:
                self.cookies[name] = value
        conn.close()
        return resp, data

    @staticmethod
    def csrf_of(html):
        m = re.search(r'name="csrf" value="([^"]*)"', html)
        return m.group(1) if m else ""

    def form(self, **fields):
        from urllib.parse import urlencode

        return urlencode(fields)

    def login(self, password="Root-pass-1", **extra):
        _, html = self.request("GET", self.prefix + "/login")
        return self.request("POST", self.prefix + "/login", self.form(csrf=self.csrf_of(html), password=password),
                            **extra)


class TheLogin(PageTest):
    def test_every_route_but_login_and_healthz_sends_a_visitor_without_a_session_to_the_login(self):
        for path in ("/", "/do", "/anything", "/login/../", "/healthz/x"):
            resp, html = self.request("GET", path)
            self.assertEqual(resp.status, 303, path)
            self.assertEqual(resp.getheader("Location"), "/login", path)
            self.assertNotIn("secret content", html)
        resp, html = self.request("GET", "/healthz")
        self.assertEqual((resp.status, html), (200, "ok"))
        resp, html = self.request("POST", "/do", self.form(csrf="x"))
        self.assertEqual(resp.status, 303)
        self.assertEqual(self.server.done, [])
        # A POST to a path that takes no form is a 404, logged in or not, and nothing is read.
        self.assertEqual(self.request("POST", "/other", self.form(csrf="x"))[0].status, 404)
        self.assertEqual(self.request("POST", "/?x=1", self.form(csrf="x"))[0].status, 404)

    def test_the_login_form_has_one_password_field_a_csrf_value_and_strict_headers(self):
        resp, html = self.request("GET", "/login")
        self.assertEqual(resp.status, 200)
        self.assertIn('<form method="post" action="/login">', html)
        self.assertIn('type="password"', html)
        self.assertIn("root password", html)
        self.assertEqual(html.count("<form"), 1)
        self.assertNotIn("<script", html)
        csrf = self.csrf_of(html)
        self.assertRegex(csrf, r"^[A-Za-z0-9_-]{43}$")
        cookie = [c for c in resp.headers.get_all("Set-Cookie") if c.startswith("__Host-vps_csrf=")][0]
        self.assertEqual(cookie, f"__Host-vps_csrf={csrf}; Path=/; Secure; HttpOnly; SameSite=Strict")
        csp = resp.getheader("Content-Security-Policy")
        self.assertTrue(csp.startswith("default-src 'none'; style-src 'sha256-"), csp)
        self.assertIn("frame-ancestors 'none'", csp)
        self.assertIn("form-action 'self'", csp)
        self.assertNotIn("script-src", csp)
        self.assertEqual(resp.getheader("X-Frame-Options"), "DENY")
        self.assertEqual(resp.getheader("Cache-Control"), "no-store")
        self.assertEqual(resp.getheader("Referrer-Policy"), "same-origin")
        # The longest password the check takes (auth.py MAX_PASSWORD, what libxcrypt takes).
        self.assertEqual(pagelib.MAX_PASSWORD, 511)
        self.assertIn('maxlength="511"', html)

    def test_every_answer_keeps_other_origins_out_of_the_window_and_the_response(self):
        # Qdrant's own dashboard shares the page's address: a window it opens gets no handle on the
        # page, and nothing of the page loads into another site.
        self.login()
        for method, path in (("GET", "/login"), ("GET", "/"), ("GET", "/healthz"), ("GET", "/nothing"),
                             ("POST", "/nothing")):
            resp, _ = self.request(method, path)
            self.assertEqual(resp.getheader("Cross-Origin-Opener-Policy"), "same-origin", path)
            self.assertEqual(resp.getheader("Cross-Origin-Resource-Policy"), "same-origin", path)
        resp, _ = self.request("GET", "/", cookies=False)
        self.assertEqual(resp.status, 303)
        self.assertEqual(resp.getheader("Cross-Origin-Opener-Policy"), "same-origin")

    def test_the_root_password_logs_in_with_a_strict_session_cookie_and_shows_the_page(self):
        resp, _ = self.login()
        self.assertEqual(resp.status, 303)
        self.assertEqual(resp.getheader("Location"), "/")
        cookie = [c for c in resp.headers.get_all("Set-Cookie") if c.startswith("__Host-vps_session=")][0]
        self.assertRegex(cookie, r"^__Host-vps_session=[A-Za-z0-9_-]{43}; Path=/; Secure; HttpOnly; SameSite=Strict$")
        resp, html = self.request("GET", "/")
        self.assertEqual(resp.status, 200)
        self.assertIn("secret content", html)
        self.assertIn('action="/logout"', html)
        # Logged in, the login page sends the visitor to the page.
        resp, _ = self.request("GET", "/login")
        self.assertEqual((resp.status, resp.getheader("Location")), (303, "/"))

    def test_a_wrong_password_is_refused_and_opens_nothing(self):
        resp, html = self.login("Root-pass-2")
        self.assertEqual(resp.status, 401)
        self.assertIn("This is not the password.", html)
        self.assertNotIn("__Host-vps_session", self.cookies)
        resp, _ = self.request("GET", "/")
        self.assertEqual(resp.status, 303)

    def test_the_address_the_proxy_reports_is_the_one_counted_and_locked(self):
        xff = {"X-Forwarded-For": "198.51.100.23"}
        for _ in range(auth.MAX_FAILURES - 1):
            resp, html = self.login("wrong", headers=xff)
            self.assertEqual(resp.status, 401)
        resp, html = self.login("wrong", headers=xff)
        self.assertEqual(resp.status, 429)
        self.assertIn("Too many wrong passwords from your address. Try again in 1 minute.", html)
        resp, html = self.login(headers=xff)
        self.assertEqual(resp.status, 429)
        self.assertNotIn("__Host-vps_session", self.cookies)
        self.assertEqual(self.auth_log[-1], "198.51.100.23 locked")
        # Another address still logs in.
        resp, _ = self.login(headers={"X-Forwarded-For": "198.51.100.24"})
        self.assertEqual(resp.status, 303)
        # After the lock, the right password works again from the locked address.
        self.cookies.clear()
        self.auth_clock.now += 60
        resp, _ = self.login(headers=xff)
        self.assertEqual(resp.status, 303)

    def test_the_last_forwarded_address_is_taken_and_without_one_the_peer(self):
        self.login("wrong", headers={"X-Forwarded-For": "203.0.113.1, 198.51.100.77"})
        self.assertEqual(self.auth_log[-1], "198.51.100.77 failed")
        self.login("wrong")
        self.assertEqual(self.auth_log[-1], "127.0.0.1 failed")

    def test_without_the_service_the_login_is_closed(self):
        self.auth_listener.close()
        os.unlink(self.sock)
        resp, html = self.login()
        self.assertEqual(resp.status, 503)
        self.assertIn("The password check is not available right now.", html)
        resp, _ = self.request("GET", "/")
        self.assertEqual(resp.status, 303)

    def test_a_root_without_a_password_says_so(self):
        with open(self.shadow, "w", encoding="ascii") as f:
            f.write("root:!:19000:0:99999:7:::\n")
        resp, html = self.login()
        self.assertEqual(resp.status, 503)
        self.assertIn("passwd", html)

    def test_a_password_with_non_ascii_characters_logs_in(self):
        with open(self.shadow, "w", encoding="ascii") as f:
            f.write(f"root:{CRYPT.hash('Pässwörd-1'.encode())}:19000:0:99999:7:::\n")
        resp, _ = self.login("Pässwörd-1")
        self.assertEqual(resp.status, 303)

    def test_the_password_reaches_no_log_line(self):
        self.login("Leaky-pass-42")
        self.login()
        log = self.server.log_lines
        self.assertTrue(log)
        self.assertFalse([line for line in log + self.auth_log if "pass" in line.lower()])
        self.assertIn("POST /login 401", log)


class TheCsrf(PageTest):
    def test_a_login_without_the_csrf_value_and_cookie_or_from_another_origin_is_refused(self):
        _, html = self.request("GET", "/login")
        csrf = self.csrf_of(html)
        self.assertEqual(self.request("POST", "/login", self.form(password="Root-pass-1"))[0].status, 403)
        # A wrong value: the first character changed. It must differ from the real one, or the "wrong"
        # value is the right one whenever the token happens to start with that character (1 in 64).
        wrong = ("y" if csrf[0] == "x" else "x") + csrf[1:]
        self.assertNotEqual(wrong, csrf)
        self.assertEqual(self.request("POST", "/login", self.form(csrf=wrong, password="Root-pass-1"))[0].status, 403)
        self.assertEqual(self.request("POST", "/login", self.form(csrf=csrf, password="Root-pass-1"), cookies=False)[0].status, 403)
        for headers in ({"Origin": "https://evil.example.com"}, {"Origin": "null"}, {"Sec-Fetch-Site": "cross-site"}):
            resp, _ = self.request("POST", "/login", self.form(csrf=csrf, password="Root-pass-1"), headers=headers)
            self.assertEqual(resp.status, 403, headers)
        self.assertNotIn("__Host-vps_session", self.cookies)
        # None of them reached the password check.
        self.assertEqual(self.auth_log, [])

    def test_a_form_needs_the_session_csrf_value(self):
        self.login()
        _, html = self.request("GET", "/")
        csrf = self.csrf_of(html)
        self.assertEqual(self.request("POST", "/do", self.form(csrf="x"))[0].status, 403)
        self.assertEqual(self.request("POST", "/do", self.form(csrf=csrf), headers={"Origin": "https://evil.example.com"})[0].status, 403)
        # The login form's value is not the session's.
        self.assertEqual(self.request("POST", "/do", self.form(csrf=self.cookies["__Host-vps_csrf"]))[0].status, 403)
        self.assertEqual(self.server.done, [])
        resp, _ = self.request("POST", "/do", self.form(csrf=csrf), headers={"Sec-Fetch-Site": "same-origin"})
        self.assertEqual(resp.status, 303)
        self.assertEqual(len(self.server.done), 1)

    def test_bodies_that_are_too_large_not_a_form_or_of_unknown_length_are_refused(self):
        _, html = self.request("GET", "/login")
        csrf = self.csrf_of(html)
        big = self.form(csrf=csrf, password="a" * 5000)
        self.assertEqual(self.request("POST", "/login", big)[0].status, 413)
        self.assertEqual(self.request("POST", "/login", "{}", headers={"Content-Type": "application/json"})[0].status, 415)
        self.assertEqual(self.request("POST", "/login", "a=1&a=2")[0].status, 400)
        self.assertEqual(self.request("POST", "/login", self.form(csrf=csrf, password="x", other="y"))[0].status, 400)
        self.assertEqual(self.request("POST", "/login", "csrf=%ff")[0].status, 400)
        self.assertEqual(self.auth_log, [])


class TheSession(PageTest):
    def test_a_session_ends_after_30_idle_minutes(self):
        self.login()
        self.clock.now += pagelib.SESSION_IDLE - 1
        self.assertEqual(self.request("GET", "/")[0].status, 200)
        self.clock.now += pagelib.SESSION_IDLE - 1
        self.assertEqual(self.request("GET", "/")[0].status, 200)
        self.clock.now += pagelib.SESSION_IDLE + 1
        resp, _ = self.request("GET", "/")
        self.assertEqual((resp.status, resp.getheader("Location")), (303, "/login"))

    def test_a_session_ends_after_12_hours_however_busy(self):
        self.login()
        for _ in range(pagelib.SESSION_MAX // 600):
            self.clock.now += 600
            self.request("GET", "/")
        resp, _ = self.request("GET", "/")
        self.assertEqual(resp.status, 303)

    def test_log_out_ends_the_session_and_needs_its_csrf_value(self):
        self.login()
        token = self.cookies["__Host-vps_session"]
        _, html = self.request("GET", "/")
        csrf = self.csrf_of(html)
        self.assertEqual(self.request("POST", "/logout", self.form(csrf="x"))[0].status, 403)
        resp, _ = self.request("POST", "/logout", self.form(csrf=csrf))
        self.assertEqual((resp.status, resp.getheader("Location")), (303, "/login"))
        self.assertNotIn("__Host-vps_session", self.cookies)
        self.cookies["__Host-vps_session"] = token
        self.assertEqual(self.request("GET", "/")[0].status, 303)

    def test_a_made_up_session_token_opens_nothing(self):
        self.cookies["__Host-vps_session"] = "A" * 43
        self.assertEqual(self.request("GET", "/")[0].status, 303)
        self.cookies["__Host-vps_session"] = ""
        self.assertEqual(self.request("GET", "/")[0].status, 303)

    def test_the_number_of_sessions_is_bounded(self):
        for _ in range(pagelib.MAX_SESSIONS + 5):
            self.cookies.clear()
            self.assertEqual(self.login()[0].status, 303)
        self.assertLessEqual(len(self.server.sessions.items), pagelib.MAX_SESSIONS)
        # The newest one still works.
        self.assertEqual(self.request("GET", "/")[0].status, 200)

    def test_a_new_login_gets_a_new_token(self):
        self.login()
        first = self.cookies.pop("__Host-vps_session")
        self.login()
        self.assertNotEqual(first, self.cookies["__Host-vps_session"])


class UnderAPrefix(PageTest):
    prefix = "/_server"

    def test_every_route_lives_under_the_prefix(self):
        resp, _ = self.request("GET", "/_server/")
        self.assertEqual((resp.status, resp.getheader("Location")), (303, "/_server/login"))
        resp, _ = self.request("GET", "/_server")
        self.assertEqual((resp.status, resp.getheader("Location")), (303, "/_server/"))
        resp, html = self.request("GET", "/_server/healthz")
        self.assertEqual((resp.status, html), (200, "ok"))
        resp, html = self.request("GET", "/_server/login")
        self.assertIn('action="/_server/login"', html)
        resp, _ = self.login()
        self.assertEqual(resp.getheader("Location"), "/_server/")
        resp, html = self.request("GET", "/_server/")
        self.assertIn("secret content", html)
        self.assertIn('action="/_server/logout"', html)
        # Outside the prefix there is nothing, logged in or not.
        self.assertEqual(self.request("GET", "/")[0].status, 404)
        self.assertEqual(self.request("GET", "/login")[0].status, 404)


class TheServer(PageTest):
    def test_a_client_that_stalls_does_not_hold_the_page(self):
        s = socket.create_connection(("127.0.0.1", self.port))
        try:
            s.sendall(b"GET / HTTP/1.1\r\nHost: x\r\n")
            start = time.monotonic()
            resp, html = self.request("GET", "/healthz")
            self.assertEqual(html, "ok")
            self.assertLess(time.monotonic() - start, 5)
        finally:
            s.close()

    def test_past_the_client_limit_new_connections_are_dropped_and_the_page_recovers(self):
        held = []
        try:
            for _ in range(pagelib.MAX_CLIENTS):
                s = socket.create_connection(("127.0.0.1", self.port))
                s.sendall(b"GET / HTTP/1.1\r\n")
                held.append(s)
            time.sleep(0.3)
            with self.assertRaises((ConnectionError, http.client.HTTPException, OSError)):
                self.request("GET", "/healthz")
        finally:
            for s in held:
                s.close()
        for _ in range(50):
            try:
                if self.request("GET", "/healthz")[1] == "ok":
                    break
            except (ConnectionError, http.client.HTTPException, OSError):
                time.sleep(0.1)
        self.assertEqual(self.request("GET", "/healthz")[1], "ok")

class TheCookies(PageTest):
    def test_an_odd_cookie_from_a_parent_domain_before_ours_does_not_break_the_login(self):
        _, html = self.request("GET", "/login")
        csrf = self.csrf_of(html)
        ours = self.cookies["__Host-vps_csrf"]
        odd = 'tracking="a b [c] \\"d\\""; ga=GA1.2.3; x=[1,2]; bare; =nameless; q="quoted value"'
        resp, _ = self.request("POST", "/login", self.form(csrf=csrf, password="Root-pass-1"), cookies=False,
                               headers={"Cookie": f"{odd}; __Host-vps_csrf={ours}"})
        self.assertEqual(resp.status, 303)
        token = self.cookies["__Host-vps_session"]
        resp, html = self.request("GET", "/", cookies=False, headers={"Cookie": f"{odd}; __Host-vps_session={token}"})
        self.assertEqual(resp.status, 200)
        self.assertIn("secret content", html)

    def test_parse_cookies_splits_on_semicolons_then_the_first_equals_sign(self):
        jar = pagelib.parse_cookies(['a=1; b = x=y ; c="q v"; d; =e; a=2', "f=[g]", "\tg\t=\t1\t"])
        self.assertEqual(jar, {"a": "1", "b": "x=y", "c": "q v", "f": "[g]", "g": "1"})

    def test_a_cookie_whose_name_is_ours_only_once_trimmed_of_other_whitespace_never_shadows_ours(self):
        # A sibling host can set a cookie on the parent domain whose name ends in ours after a Unicode
        # whitespace character. Only spaces and tabs are trimmed, and a name that is not an RFC 6265
        # token is skipped, so the real session cookie wins.
        for ws in ("\x85", "\xa0", "\u2028", "\x0b", "\x0c", "\x1c"):
            for name in (ws + "__Host-vps_session", "__Host-vps_session" + ws):
                jar = pagelib.parse_cookies([f"{name}=evil; __Host-vps_session=real"])
                self.assertEqual(jar.get("__Host-vps_session"), "real", repr(name))
                self.assertNotIn(name, jar)
                self.assertNotIn(name.strip(), [k for k in jar if k != "__Host-vps_session"])
        jar = pagelib.parse_cookies(["a b=1; (x)=2; y\"=3; z/=4; ok=5"])
        self.assertEqual(jar, {"ok": "5"})


class TheSessionCheck(PageTest):
    """A session asks the password check again at most every SESSION_RECHECK seconds."""

    def test_a_session_goes_on_while_root_password_stays_the_same(self):
        self.login()
        for _ in range(3):
            self.clock.now += pagelib.SESSION_RECHECK + 1
            self.assertEqual(self.request("GET", "/")[0].status, 200)

    def test_a_changed_root_password_ends_the_session_at_the_next_check(self):
        self.login()
        with open(self.shadow, "w", encoding="ascii") as f:
            f.write(f"root:{CRYPT.hash(b'Root-pass-2')}:19000:0:99999:7:::\n")
        # Before the next check is due, the session still holds.
        self.clock.now += pagelib.SESSION_RECHECK - 1
        self.assertEqual(self.request("GET", "/")[0].status, 200)
        self.clock.now += 2
        resp, html = self.request("GET", "/")
        self.assertEqual((resp.status, resp.getheader("Location")), (303, "/login"))
        self.assertNotIn("secret content", html)
        # The session is gone for good.
        self.assertEqual(self.request("GET", "/")[0].status, 303)

    def test_a_restart_of_the_password_check_ends_the_session_at_the_next_check(self):
        self.login()
        self.auth_listener.close()
        os.unlink(self.sock)
        self.start_auth()
        self.clock.now += pagelib.SESSION_RECHECK + 1
        self.assertEqual(self.request("GET", "/")[0].status, 303)

    def test_a_password_check_that_does_not_answer_ends_the_session(self):
        self.login()
        self.auth_listener.close()
        os.unlink(self.sock)
        self.clock.now += pagelib.SESSION_RECHECK + 1
        self.assertEqual(self.request("GET", "/")[0].status, 303)

    def test_a_session_opened_without_the_password_is_never_rechecked_and_still_expires(self):
        # A session a page opened without root's password (the Hermes page's link): the password
        # check is never asked about it, and the idle limit still ends it.
        token = self.server.sessions.create(None)
        self.cookies["__Host-vps_session"] = token
        self.auth_listener.close()
        os.unlink(self.sock)
        for _ in range(3):
            self.clock.now += pagelib.SESSION_RECHECK + 1
            self.assertEqual(self.request("GET", "/")[0].status, 200)
        self.clock.now += pagelib.SESSION_IDLE
        self.assertEqual(self.request("GET", "/")[0].status, 303)


class TheAnswers(PageTest):
    def fake_answer(self, answer):
        """The password check replaced by one that gives this answer to everything."""
        self.auth_listener.close()
        os.unlink(self.sock)
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(self.sock)
        listener.listen(4)
        self.addCleanup(listener.close)

        def fake():
            while True:
                try:
                    conn, _ = listener.accept()
                except OSError:
                    return
                with conn:
                    conn.recv(4096)
                    conn.sendall(json.dumps(answer).encode() + b"\n")

        threading.Thread(target=fake, daemon=True).start()

    def test_busy_says_how_long_to_wait(self):
        self.fake_answer({"result": "busy", "retry_after": 12})
        resp, html = self.login()
        self.assertEqual(resp.status, 429)
        self.assertIn("Try again in 12 seconds.", html)

    def test_expired_says_to_log_in_over_ssh(self):
        self.fake_answer({"result": "expired"})
        resp, html = self.login()
        self.assertEqual(resp.status, 503)
        self.assertIn("root password has expired. Log in over SSH once", html)

    def test_unavailable_names_a_locked_password_too(self):
        self.fake_answer({"result": "unavailable"})
        resp, html = self.login()
        self.assertEqual(resp.status, 503)
        self.assertIn("none is set, or it is locked", html)

    def test_an_ok_without_a_fingerprint_logs_nobody_in(self):
        self.fake_answer({"result": "ok"})
        resp, _ = self.login()
        self.assertEqual(resp.status, 503)
        self.assertNotIn("__Host-vps_session", self.cookies)


class TheBodyDeadline(PageTest):
    def setUp(self):
        super().setUp()
        self.old = pagelib.BODY_DEADLINE
        pagelib.BODY_DEADLINE = 1.5

    def tearDown(self):
        pagelib.BODY_DEADLINE = self.old
        super().tearDown()

    def trickle(self, path, length, pause):
        """A POST whose body comes one byte every pause seconds; returns (the status line, seconds)."""
        s = socket.create_connection(("127.0.0.1", self.port))
        start = time.monotonic()
        answer = b""
        try:
            s.sendall((f"POST {path} HTTP/1.1\r\nHost: {HOST}\r\nContent-Type: application/x-www-form-urlencoded\r\n"
                       f"Content-Length: {length}\r\n\r\n").encode())
            for _ in range(length):
                try:
                    s.sendall(b"a")
                except OSError:
                    break
                time.sleep(pause)
                s.setblocking(False)
                try:
                    answer += s.recv(4096)
                except BlockingIOError:
                    pass
                finally:
                    s.setblocking(True)
                if answer:
                    break
            if not answer:
                s.settimeout(10)
                answer = s.recv(4096)
            return answer.split(b"\r\n", 1)[0], time.monotonic() - start
        finally:
            s.close()

    def test_a_login_body_that_trickles_is_cut_off_at_the_deadline(self):
        line, took = self.trickle("/login", 100, 0.2)
        self.assertEqual(line, b"HTTP/1.0 408 Request Timeout")
        self.assertLess(took, 4)
        self.assertEqual(self.auth_log, [])

    def test_the_deadline_is_for_the_whole_body_not_each_byte(self):
        # Each byte comes well within the socket's own 15-second timeout; the whole body does not
        # come within the deadline.
        line, took = self.trickle("/login", 50, 0.5)
        self.assertEqual(line, b"HTTP/1.0 408 Request Timeout")
        self.assertLess(took, 4)

    def test_the_page_answers_others_while_one_trickles(self):
        done = []
        t = threading.Thread(target=lambda: done.append(self.trickle("/login", 100, 0.2)))
        t.start()
        time.sleep(0.3)
        self.assertEqual(self.request("GET", "/healthz")[1], "ok")
        t.join(10)
        self.assertEqual(done[0][0], b"HTTP/1.0 408 Request Timeout")

    def test_a_refused_body_is_discarded_within_a_second(self):
        line, took = self.trickle("/other", 100, 0.2)
        self.assertEqual(line, b"HTTP/1.0 404 Not Found")
        self.assertLess(took, 3)


if __name__ == "__main__":
    unittest.main()
