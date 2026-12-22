"""The server page library: the login, the sessions, CSRF, form parsing and the page layout shared by
the pages vps-apps serves itself (the runner registration page, apps/_runner-common/page.py, and the
Qdrant page, apps/qdrant/page.py).

A page runs as an unprivileged user in a container on a read-only root filesystem with no
capabilities, behind the proxy, which reaches it alone. It never sees a password hash: a login asks
the host's password check service (auth.py) over the unix socket mounted at /auth/auth.sock, which
answers whether this is the server's root password, and keeps the limit on wrong passwords.

  - Every route but <prefix>/login and <prefix>/healthz needs a session; without one, a visitor is
    sent to the login form, so nothing of the page shows.
  - The login form takes one field, the server's root password, and is POSTed with a CSRF value
    (double submit: a random value in a cookie and in the form) and checked for its origin.
  - A session is a random token (32 bytes) in a cookie that is HttpOnly, Secure and
    SameSite=Strict, kept in memory only: it ends after SESSION_IDLE without a request, after
    SESSION_MAX in all, at Log out, or when the page restarts. Every form of a logged-in page carries
    the session's own CSRF value.
  - A session also ends when root's password changes: the login keeps the fingerprint the password
    check gave for the hash that opened it, and at most every SESSION_RECHECK seconds a request asks
    the check whether it still holds (auth.py, the session op). Anything but "valid" ends the
    session, so a restart of the password check ends every session at its next check, and so does
    a check that does not answer. A session a page opens without the password has no fingerprint
    (the Hermes Agent page's single-use link from rc hermes page, apps/hermes/page.py): root's
    password did not open it, so its change does not end it; the other limits do.
  - A request body is read within one deadline for the whole request, BODY_DEADLINE seconds on the
    monotonic clock, so a client that trickles its body cannot hold one of the MAX_CLIENTS slots for
    long. The proxy in front buffers small bodies whole before it passes them on (request_buffers
    in the caddy labels), so this deadline is the second line.
  - The client address the password check counts is the last one in X-Forwarded-For, which the
    proxy sets to the address it sees and never takes from a client (Caddy's reverse_proxy ignores
    an incoming X-Forwarded-For from a client it does not trust:
    https://caddyserver.com/docs/caddyfile/directives/reverse_proxy#defaults).
  - No JavaScript is needed. A page may add a small script, which the policy allows by its hash.
  - Every answer carries Cross-Origin-Opener-Policy and Cross-Origin-Resource-Policy same-origin:
    a window another origin opens gets no handle on the page, and no other origin can load its
    answers. On Qdrant the page shares its origin with Qdrant's own dashboard, which these do not
    keep out (the README says what that means).
Standard library only.
"""

import base64
import hashlib
import hmac
import html
import http.server
import json
import math
import re
import secrets
import socket
import sys
import threading
import time
import urllib.parse

AUTH_SOCKET = "/auth/auth.sock"
# A session ends after this long without a request, and after SESSION_MAX in all.
SESSION_IDLE = 30 * 60
SESSION_MAX = 12 * 3600
# The most sessions kept; a new login past it ends the oldest.
MAX_SESSIONS = 32
# The most requests handled at once; a connection past it is closed at once. Each takes a thread,
# and the container allows 32 processes and threads.
MAX_CLIENTS = 16
# The largest form this library reads.
MAX_BODY = 4096
# The longest password the login form takes, auth.py's MAX_PASSWORD (what libxcrypt takes). The
# browser counts characters, auth.py bytes: a longer one in bytes is a wrong password there.
MAX_PASSWORD = 511
# How long a login waits for the password check. It answers one request after another and never
# waits on purpose (auth.py), so an answer comes within a few crypt calls.
AUTH_TIMEOUT = 20
# How often, at most, a session asks the password check whether root's hash is still the one that
# opened it.
SESSION_RECHECK = 5 * 60
# The time a request's body may take to arrive, in all.
BODY_DEADLINE = 10
FINGERPRINT = re.compile(r"[0-9a-f]{64}")
SESSION_COOKIE = "__Host-vps_session"
CSRF_COOKIE = "__Host-vps_csrf"
TOKEN = re.compile(r"[A-Za-z0-9_-]{43}")
# A cookie name: an RFC 6265 token (RFC 2616 2.2), any CHAR but controls and separators.
COOKIE_NAME = re.compile(r"[!#$%&'*+.^_`|~0-9A-Za-z-]+")
COOKIE_FLAGS = "Path=/; Secure; HttpOnly; SameSite=Strict"

STYLE = (
    "body{font-family:system-ui,sans-serif;margin:0;background:#f4f6fb;color:#0b1120}"
    "main{max-width:44rem;margin:0 auto;padding:1.5rem 1rem}"
    "section{background:#fff;border-radius:8px;padding:1rem 1.25rem;margin:1rem 0;overflow-wrap:anywhere}"
    "h1{font-size:1.5rem}h2{font-size:1.1rem;margin-top:0}"
    "label{display:block;font-weight:600;margin-top:.75rem}"
    "input{width:100%;box-sizing:border-box;padding:.5rem;font:inherit;margin-top:.25rem}"
    "input[type=checkbox]{width:auto;margin:0 .5rem 0 0}"
    "button{margin-top:1rem;padding:.5rem 1.25rem;font:inherit;background:#8b5cf6;color:#fff;border:0;border-radius:6px}"
    "button.secondary{background:#fff;color:#0b1120;border:1px solid #c7cbd6}"
    "header{display:flex;justify-content:space-between;align-items:center;gap:1rem}"
    "header form button{margin:0}"
    ".error{border-left:4px solid #dc2626}.state-registered,.state-done{border-left:4px solid #16a34a}"
    ".state-failed{border-left:4px solid #dc2626}.state-working,.state-queued{border-left:4px solid #8b5cf6}"
    "code,pre{background:#eef0f6;padding:0 .2rem}pre{padding:.5rem;overflow-x:auto;white-space:pre-wrap}"
    ".hint{color:#374151;font-size:.95rem}"
)


def sha256_source(text):
    return "'sha256-" + base64.b64encode(hashlib.sha256(text.encode()).digest()).decode() + "'"


def csp(script=None):
    """The page's Content-Security-Policy: nothing but its own style, and its own script when it
    has one, both allowed by hash; forms post only to this origin; no framing."""
    policy = "default-src 'none'; style-src " + sha256_source(STYLE)
    if script:
        policy += "; script-src " + sha256_source(script)
    return policy + "; form-action 'self'; frame-ancestors 'none'; base-uri 'none'"


def minutes(seconds):
    n = max(1, math.ceil(seconds / 60))
    return "1 minute" if n == 1 else f"{n} minutes"


def seconds(n):
    n = max(1, math.ceil(n))
    return "1 second" if n == 1 else f"{n} seconds"


class Sessions:
    """Session tokens in memory, each with its CSRF value and the password check's fingerprint of
    the hash that opened it. Thread-safe."""

    def __init__(self, clock):
        self.clock = clock
        self.lock = threading.Lock()
        self.items = {}

    def create(self, fingerprint):
        token, csrf = secrets.token_urlsafe(32), secrets.token_urlsafe(32)
        now = self.clock()
        with self.lock:
            self._expire(now)
            while len(self.items) >= MAX_SESSIONS:
                oldest = min(self.items, key=lambda t: self.items[t]["created"])
                del self.items[oldest]
            self.items[token] = {"created": now, "seen": now, "checked": now, "csrf": csrf,
                                 "fingerprint": fingerprint}
        return token

    def get(self, token):
        """The session of token, touched, or None."""
        if not isinstance(token, str) or not TOKEN.fullmatch(token):
            return None
        now = self.clock()
        with self.lock:
            self._expire(now)
            s = self.items.get(token)
            if s is not None:
                s["seen"] = now
                s = dict(s, token=token)
            return s

    def checked(self, token):
        """Records that the password check confirmed the session now."""
        with self.lock:
            s = self.items.get(token)
            if s is not None:
                s["checked"] = self.clock()

    def end(self, token):
        with self.lock:
            self.items.pop(token, None)

    def _expire(self, now):
        for t in [t for t, s in self.items.items()
                  if now - s["seen"] >= SESSION_IDLE or now - s["created"] >= SESSION_MAX]:
            del self.items[t]


def ask(path, request):
    """The password check's answer to one request, None when it cannot be had."""
    req = json.dumps(request).encode("utf-8") + b"\n"
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(AUTH_TIMEOUT)
            s.connect(path)
            s.sendall(req)
            data = b""
            while b"\n" not in data and len(data) < 4096:
                chunk = s.recv(4096)
                if not chunk:
                    break
                data += chunk
        answer = json.loads(data.split(b"\n", 1)[0].decode("ascii"))
        return answer if isinstance(answer, dict) else None
    except (OSError, ValueError):
        return None
    finally:
        req = b""


def ask_auth(path, address, password):
    """The password check's answer for this address and password, None when it cannot be had."""
    return ask(path, {"op": "check", "address": address, "password": password})


def parse_cookies(headers):
    """The cookies of the Cookie headers, name to value, the first of a name kept. Parsed by hand,
    as browsers send them (RFC 6265, 5.4): pairs split on ";", then on the first "=", both sides
    trimmed of spaces and tabs only, and a value in double quotes taken without them. A pair this
    cannot read is skipped alone: http.cookies.SimpleCookie drops every cookie of a header that
    holds one value it does not like, so one odd cookie a parent domain set would end the login. A
    name that is not a token is skipped too: trimmed of other whitespace (str.strip takes U+0085 and
    U+00A0), a cookie another host set could take our name and come first."""
    jar = {}
    for header in headers:
        for pair in header.split(";"):
            name, sep, value = pair.partition("=")
            name, value = name.strip(" \t"), value.strip(" \t")
            if not sep or not COOKIE_NAME.fullmatch(name):
                continue
            if len(value) >= 2 and value[0] == value[-1] == '"':
                value = value[1:-1]
            jar.setdefault(name, value)
    return jar


class Server(http.server.ThreadingHTTPServer):
    """One thread per request, at most MAX_CLIENTS at once."""

    daemon_threads = True

    def __init__(self, addr, handler, prefix, auth_socket, clock):
        super().__init__(addr, handler)
        self.prefix = prefix
        self.auth_socket = auth_socket
        self.clock = clock
        self.sessions = Sessions(clock)
        self.slots = threading.BoundedSemaphore(MAX_CLIENTS)
        self.log_lines = []
        self.log_lock = threading.Lock()

    def process_request(self, request, client_address):
        if not self.slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()

    def log(self, line):
        with self.log_lock:
            self.log_lines.append(line)
            del self.log_lines[:-200]
        sys.stderr.write(line + "\n")
        sys.stderr.flush()


def make_server(handler, bind, port, prefix="", auth_socket=AUTH_SOCKET, clock=time.monotonic):
    if prefix and (not prefix.startswith("/") or prefix.endswith("/")):
        raise ValueError("the prefix starts with / and does not end with one")
    return Server((bind, port), handler, prefix, auth_socket, clock)


class Handler(http.server.BaseHTTPRequestHandler):
    """The routes every page has; a page subclasses it and defines title, app_get and app_post.

    app_get(path, session) and app_post(path, form, session) run only with a session; they answer
    through page, redirect or send and return True, or return False for a path they do not have (a
    404). post_paths names the paths, under the prefix, that take a form: a POST anywhere else is a
    404 before anything is read. The form of app_post is ASCII only, its CSRF value already checked.
    script, when a page sets it, is added to every logged-in page and allowed by its hash."""

    server_version = "vps-apps-page"
    sys_version = ""
    # A client that stalls is dropped.
    timeout = 15
    title = "Server page"
    script = None
    post_paths = ()

    @property
    def prefix(self):
        return self.server.prefix

    def parse_request(self):
        # The request line has been read; its body must arrive within BODY_DEADLINE from here.
        self.deadline = time.monotonic() + BODY_DEADLINE
        return super().parse_request()

    # --- Logging: method, path without its query, and status; never a header or a body. The
    # container's own health check every 30 seconds is left out.
    def log_request(self, code="-", size="-"):
        path = urllib.parse.urlsplit(self.path).path if isinstance(getattr(self, "path", None), str) else "-"
        if path == self.prefix + "/healthz" and code == 200:
            return
        self.server.log(f"{getattr(self, 'command', '-')} {path[:100]} {code}")

    def log_error(self, format, *args):
        code = args[0] if args and isinstance(args[0], int) else "-"
        self.server.log(f"rejected a request ({code})")

    def log_message(self, format, *args):
        pass

    # --- Answers
    def send(self, code, body, ctype="text/html; charset=utf-8", headers=(), script=None):
        data = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Security-Policy", csp(script))
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("X-Content-Type-Options", "nosniff")
        # same-origin, not no-referrer: under no-referrer browsers send "Origin: null" with a form's
        # POST (Fetch standard, "append a request Origin header"), which same_origin() refuses.
        self.send_header("Referrer-Policy", "same-origin")
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        for name, value in headers:
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)

    def text(self, code, body):
        self.send(code, body, "text/plain; charset=utf-8")

    def redirect(self, location, headers=()):
        self.send(303, "", "text/plain; charset=utf-8", headers=[("Location", location), *headers])

    def layout(self, body, session=None, refresh=False, title=None):
        esc = html.escape
        title = title or self.title
        lines = ["<!doctype html>", '<html lang="en"><head><meta charset="utf-8">',
                 '<meta name="viewport" content="width=device-width, initial-scale=1">']
        if refresh:
            lines.append('<meta http-equiv="refresh" content="5">')
        lines.append(f"<title>{esc(title)}</title><style>{STYLE}</style></head><body><main>")
        if session is not None:
            lines.append(f'<header><h1>{esc(title)}</h1><form method="post" action="{esc(self.prefix)}/logout">'
                         f'{self.csrf_field(session)}<button type="submit" class="secondary">Log out</button>'
                         "</form></header>")
        else:
            lines.append(f"<h1>{esc(title)}</h1>")
        lines.append(body)
        if session is not None and self.script:
            lines.append(f"<script>{self.script}</script>")
        lines.append("</main></body></html>")
        return "\n".join(lines) + "\n"

    def page(self, code, body, session, refresh=False, headers=()):
        """A logged-in page: the title, a Log out button, the body."""
        self.send(code, self.layout(body, session, refresh), headers=headers, script=self.script)

    @staticmethod
    def csrf_field(session):
        return f'<input type="hidden" name="csrf" value="{html.escape(session["csrf"])}">'

    # --- Cookies and the session
    def cookies(self):
        return parse_cookies(self.headers.get_all("Cookie") or [])

    def session(self):
        """The visitor's session, or None. Once SESSION_RECHECK has passed since the password check
        last confirmed it, it asks again; any answer but "valid" ends the session."""
        s = self.server.sessions.get(self.cookies().get(SESSION_COOKIE))
        if s is None:
            return None
        if s["fingerprint"] is not None and self.server.clock() - s["checked"] >= SESSION_RECHECK:
            answer = ask(self.server.auth_socket, {"op": "session", "fingerprint": s["fingerprint"]})
            if (answer or {}).get("result") != "valid":
                self.server.sessions.end(s["token"])
                return None
            self.server.sessions.checked(s["token"])
        return s

    def client_address_for_auth(self):
        """The last address in X-Forwarded-For (the one the proxy added), else the peer's."""
        values = self.headers.get_all("X-Forwarded-For") or []
        if values:
            last = values[-1].split(",")[-1].strip()
            if last:
                return last
        return self.client_address[0]

    def same_origin(self):
        """The browser's own Origin and Sec-Fetch-Site headers, when sent, say the form came from
        this page."""
        origins = self.headers.get_all("Origin") or []
        sites = self.headers.get_all("Sec-Fetch-Site") or []
        if len(origins) > 1 or len(sites) > 1:
            return False
        if origins and origins[0] != "https://" + (self.headers.get("Host") or ""):
            return False
        return not sites or sites[0] == "same-origin"

    # --- Reading a form
    def read_body(self, length, deadline):
        """Up to length bytes of the body, read before deadline (monotonic); None when the deadline
        passes or the client hangs up first. The connection then closes after the answer."""
        data = b""
        try:
            while len(data) < length:
                left = deadline - time.monotonic()
                if left <= 0:
                    return None
                self.connection.settimeout(left)
                chunk = self.rfile.read1(length - len(data))
                if not chunk:
                    return None
                data += chunk
            return data
        except OSError:
            return None
        finally:
            if len(data) < length:
                self.close_connection = True
            self.connection.settimeout(self.timeout)

    def discard(self, length):
        """Reads and drops what a refused request sent, up to 64 KiB, within the request's deadline
        and one second at most, and closes the connection after the answer: a socket closed with
        unread data resets, and the client could lose the answer."""
        self.close_connection = True
        deadline = min(self.deadline, time.monotonic() + 1)
        try:
            left = min(length, 65536) if length is not None else 65536
            while left > 0:
                wait = deadline - time.monotonic()
                if wait <= 0:
                    break
                self.connection.settimeout(wait)
                chunk = self.rfile.read1(left)
                if not chunk or length is None:
                    break
                left -= len(chunk)
        except OSError:
            pass

    def content_length(self):
        """The declared body length, None when there is none or it is not a plain number."""
        length = self.headers.get("Content-Length")
        # isascii too: isdigit takes Unicode digits ("²"), which int() then refuses.
        if length is None or self.headers.get("Transfer-Encoding") or not (length.isascii() and length.isdigit()):
            return None
        return int(length)

    def read_form(self, encoding="ascii"):
        """The form fields, or an HTTP status for a body that is not one small urlencoded form. The
        body and, once percent-decoded, every value must be in encoding."""
        length = self.content_length()
        if length is None:
            self.discard(None)
            return 411
        if length > MAX_BODY:
            self.discard(length)
            return 413
        ctype = (self.headers.get("Content-Type") or "").split(";")[0].strip().lower()
        if ctype != "application/x-www-form-urlencoded":
            self.discard(length)
            return 415
        body = self.read_body(length, self.deadline)
        if body is None:
            return 408
        try:
            pairs = urllib.parse.parse_qsl(body.decode("ascii"), keep_blank_values=True, strict_parsing=True,
                                           encoding=encoding, errors="strict", max_num_fields=8)
        except (UnicodeDecodeError, ValueError):
            return 400
        form = {}
        for key, value in pairs:
            if key in form:
                return 400
            form[key] = value
        return form

    # --- The routes
    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        p = self.prefix
        if p and path == p:
            self.redirect(p + "/")
            return
        if not (path + "/").startswith(p + "/"):
            self.text(404, "not found")
            return
        if path == p + "/healthz":
            self.text(200, "ok")
            return
        session = self.session()
        if path == p + "/login":
            if session is not None:
                self.redirect(p + "/")
            else:
                self.login_form(200)
            return
        if session is None:
            self.redirect(p + "/login")
            return
        if not self.app_get(path, session):
            self.text(404, "not found")

    def do_POST(self):
        split = urllib.parse.urlsplit(self.path)
        p = self.prefix
        known = {p + "/login", p + "/logout"} | {p + path for path in self.post_paths}
        if split.query or split.path not in known:
            self.discard(self.content_length())
            self.text(404, "not found")
            return
        if split.path == p + "/login":
            self.login()
            return
        session = self.session()
        if session is None:
            self.discard(self.content_length())
            self.redirect(p + "/login")
            return
        form = self.read_form()
        if isinstance(form, int):
            self.text(form, "The form could not be read.")
            return
        if not (self.same_origin() and hmac.compare_digest(form.get("csrf", "").encode(), session["csrf"].encode())):
            self.page(403, '<section class="error"><p>The form has expired. Reload this page and send it again.'
                      "</p></section>", session)
            return
        if split.path == p + "/logout":
            self.server.sessions.end(session["token"])
            self.redirect(p + "/login", headers=[("Set-Cookie", f"{SESSION_COOKIE}=; {COOKIE_FLAGS}; Max-Age=0")])
            return
        if not self.app_post(split.path, form, session):
            self.text(404, "not found")

    def login_form(self, code, error=None):
        """The login form, with a fresh CSRF value in a cookie and in the form unless the visitor
        already holds a valid one."""
        csrf = self.cookies().get(CSRF_COOKIE, "")
        if not TOKEN.fullmatch(csrf):
            csrf = secrets.token_urlsafe(32)
        esc = html.escape
        body = []
        if error:
            body.append(f'<section class="error"><p>{esc(error)}</p></section>')
        body += [
            f'<section><h2>Log in</h2><form method="post" action="{esc(self.prefix)}/login">',
            f'<input type="hidden" name="csrf" value="{esc(csrf)}">',
            '<label for="password">The server\'s root password</label>',
            f'<input id="password" name="password" type="password" required maxlength="{MAX_PASSWORD}" '
            'autocomplete="current-password" autofocus>',
            '<button type="submit">Log in</button></form>',
            '<p class="hint">The password root logs in with over SSH. It changes when you change root\'s '
            "password, over SSH or from your hosting panel. On a server whose root account has no password, "
            "it is the password you chose when you ordered the server.</p></section>",
        ]
        self.send(code, self.layout("\n".join(body)), headers=[("Set-Cookie", f"{CSRF_COOKIE}={csrf}; {COOKIE_FLAGS}")])

    def login(self):
        form = self.read_form("utf-8")
        if isinstance(form, int):
            self.text(form, "The form could not be read.")
            return
        if set(form) - {"csrf", "password"}:
            self.text(400, "The form could not be read.")
            return
        sent = self.cookies().get(CSRF_COOKIE, "")
        if not (TOKEN.fullmatch(sent) and self.same_origin()
                and hmac.compare_digest(form.get("csrf", "").encode(), sent.encode())):
            self.login_form(403, "The form has expired. Send it again.")
            return
        password = form.pop("password", "")
        if not password:
            self.login_form(400, "Enter the password.")
            return
        answer = ask_auth(self.server.auth_socket, self.client_address_for_auth(), password)
        password = ""
        result = (answer or {}).get("result")
        retry = (answer or {}).get("retry_after")
        retry = retry if isinstance(retry, int) and retry > 0 else 0
        fingerprint = (answer or {}).get("fingerprint")
        if result == "ok" and isinstance(fingerprint, str) and FINGERPRINT.fullmatch(fingerprint):
            token = self.server.sessions.create(fingerprint)
            self.redirect(self.prefix + "/", headers=[("Set-Cookie", f"{SESSION_COOKIE}={token}; {COOKIE_FLAGS}")])
        elif result == "locked" or (result == "failed" and retry):
            self.login_form(429, f"Too many wrong passwords from your address. Try again in {minutes(retry or 60)}.")
        elif result == "busy":
            self.login_form(429, "Many wrong passwords are being tried on this server right now, so it checks one "
                                 f"password at a time. Try again in {seconds(retry or 30)}.")
        elif result == "failed":
            self.login_form(401, "This is not the password.")
        elif result == "expired":
            self.login_form(503, "The server's root password has expired. Log in over SSH once to set a new one, then "
                                 "log in here with it.")
        elif result == "unavailable":
            self.login_form(503, "This server's root account has no password the page can check: none is set, or it "
                                 "is locked. Set one over SSH with passwd, or reset it from your hosting panel, then "
                                 "log in with it.")
        else:
            self.login_form(503, "The password check is not available right now. Try again in a minute.")

    def app_get(self, path, session):
        return False

    def app_post(self, path, form, session):
        return False


def run(handler, bind="0.0.0.0", port=8080, prefix="", auth_socket=AUTH_SOCKET):
    """Serves the page for ever, inside its container on 0.0.0.0:8080. It prints the port it took
    (tests pass port 0)."""
    import signal

    # As PID 1 in its container, Python would ignore SIGTERM without a handler of its own.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    server = make_server(handler, bind, port, prefix=prefix, auth_socket=auth_socket)
    sys.stderr.write(f"listening on {server.server_address[1]}\n")
    sys.stderr.flush()
    server.serve_forever()
