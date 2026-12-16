#!/usr/bin/env python3
"""The Valkey server page: https://<host>/_server/ on a Valkey server.

Valkey's password is generated on the server. This page is where the customer finds it, with
everything else a client needs, without SSH. The login, the sessions and CSRF are the shared server
page's (apps/_page-common/pagelib.py): nothing shows without a session, and a session needs the
server's root password. The page has the server's names to itself (compose.expose.yml).

After the login the page shows the host, the port and the user, the password behind a show control
(a closed <details>, so it is on screen only once asked for), a rediss:// URL, the certificate's
expiry, the eviction policy, and examples for valkey-cli, Node.js (ioredis and BullMQ), Python
(redis-py) and Laravel, each with a copy button. The examples read the password from the
environment variable VALKEY_PASSWORD, never from the page. The host is always the server's own
name, read from /status/host: Valkey serves the certificate for that name only.

"Make a new password" only drops an empty request file into the inbox; a root unit on the host
makes the new password, puts it in force and proves it (apps/valkey/newpass.sh). The request
carries nothing the visitor sent.

The page runs as the unprivileged user vps-apps-page on a read-only root filesystem with no
capabilities. It reads the password from /key/password, a copy of the password alone, mounted
read-only from a directory only root and the page user can read; the status, the server's name, the
certificate's expiry and the policy from /status. Every answer carries Cache-Control: no-store
(pagelib). Standard library only. Its one script is the copy buttons, allowed by its hash.
"""

import calendar
import html
import json
import os
import re
import sys
import tempfile
import time

# The shared page library, mounted beside this file's directory (apps/_page-common), as in the repo.
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "_page-common"))
import pagelib  # noqa: E402

PREFIX = "/_server"
PASSWORD_FILE = os.environ.get("VALKEY_PAGE_PASSWORD", "/key/password")
STATUS_DIR = os.environ.get("VALKEY_PAGE_STATUS_DIR", "/status")
STATUS = os.path.join(STATUS_DIR, "status.json")
HOST_FILE = os.path.join(STATUS_DIR, "host")
CERT_EXPIRY = os.path.join(STATUS_DIR, "cert-expiry")
POLICY_FILE = os.path.join(STATUS_DIR, "policy")
INBOX = os.environ.get("VALKEY_PAGE_INBOX", "/inbox")
BIND = os.environ.get("VALKEY_PAGE_BIND", "0.0.0.0")
PORT = int(os.environ.get("VALKEY_PAGE_PORT", "8080"))
AUTH_SOCKET = os.environ.get("PAGE_AUTH_SOCKET", pagelib.AUTH_SOCKET)
DB_PORT = "6379"
USER = "app"
# The password the install and newpass.sh generate: 32 random bytes in hex.
PASSWORD = re.compile(r"[0-9a-f]{64}")
HOST = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+")
DAY = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}")
POLICIES = ("noeviction", "allkeys-lru", "allkeys-lfu", "allkeys-random", "volatile-lru", "volatile-lfu",
            "volatile-random", "volatile-ttl")
# A "working" status older than this is a run that was cut off: the page shows it as failed.
STALE_WORKING = 15 * 60
now = time.time

SCRIPT = (
    "document.querySelectorAll('button[data-copy]').forEach(function(b){var l=b.textContent;"
    "b.addEventListener('click',function(){"
    "var t=document.getElementById(b.getAttribute('data-copy')).textContent;"
    "navigator.clipboard.writeText(t).then(function(){b.textContent='Copied';"
    "setTimeout(function(){b.textContent=l;},2000);});});});"
)


def read_small(path, limit=300):
    """The first line of a small ASCII file, stripped; None when it cannot be read."""
    try:
        with open(path, "rb") as f:
            return f.read(limit).decode("ascii").strip()
    except (OSError, UnicodeDecodeError):
        return None


def read_password():
    raw = read_small(PASSWORD_FILE, 200)
    return raw if raw is not None and PASSWORD.fullmatch(raw) else None


def read_host():
    raw = (read_small(HOST_FILE) or "").lower()
    return raw if len(raw) <= 253 and HOST.fullmatch(raw) else None


def read_cert_expiry():
    raw = read_small(CERT_EXPIRY, 64)
    return raw if raw is not None and DAY.fullmatch(raw) else None


def read_policy():
    """The eviction policy in force; noeviction when the file holds none of Valkey's."""
    raw = read_small(POLICY_FILE, 64)
    return raw if raw in POLICIES else "noeviction"


def parse_time(text):
    try:
        return calendar.timegm(time.strptime(text, "%Y-%m-%dT%H:%M:%SZ"))
    except (TypeError, ValueError):
        return None


def read_status():
    """What newpass.sh last wrote: state (none, working, done or failed) and a message. A "working"
    older than STALE_WORKING, or with no time that can be read, is shown as failed."""
    try:
        with open(STATUS, "rb") as f:
            raw = f.read(4097)
        status = json.loads(raw.decode("utf-8")) if len(raw) <= 4096 else None
    except (OSError, ValueError):
        status = None
    if not isinstance(status, dict):
        return {"state": "none", "message": "", "updated": ""}
    status = {k: status[k] if isinstance(status.get(k), str) else "" for k in ("state", "message", "updated")}
    if status["state"] == "working":
        started = parse_time(status["updated"])
        if started is None or now() - started > STALE_WORKING:
            status["state"] = "failed"
            status["message"] = "Setting the new password was interrupted. Make a new password again."
    return status


def pending():
    return os.path.lexists(os.path.join(INBOX, "request"))


def queue():
    """The request for the root unit: an empty 0600 file (mkstemp), renamed into place in one step.
    False when one is already waiting."""
    target = os.path.join(INBOX, "request")
    if os.path.lexists(target):
        return False
    fd, tmp = tempfile.mkstemp(prefix=".request-", dir=INBOX)
    try:
        os.close(fd)
        os.rename(tmp, target)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return True


def connection_url(host, password):
    """The URL most Redis and Valkey clients take: rediss:// is TLS."""
    return f"rediss://{USER}:{password}@{host}:{DB_PORT}"


# The examples, as (name, a line that says how to get the client, as HTML, the code). Each reads the
# password from VALKEY_PASSWORD and logs in as app over TLS, verifying the certificate against the
# system's CA certificates. ioredis and redis-py also check that the certificate is for the host;
# valkey-cli and redis-cli check the chain but not the name.
EXAMPLES = (
    ("valkey-cli or redis-cli", "On Debian and Ubuntu: <code>sudo apt install valkey-tools</code> (or "
     "<code>redis-tools</code>, whose <code>redis-cli</code> takes the same options). It checks the "
     "certificate against the system's CA certificates, not its name.",
     "REDISCLI_AUTH=\"$VALKEY_PASSWORD\" valkey-cli --tls -h {host} -p 6379 --user app \\\n"
     "  --cacert /etc/ssl/certs/ca-certificates.crt PING"),
    ("Node.js, with ioredis", "Install: <code>npm install ioredis</code>. It is an ES module: save it as a "
     '<code>.mjs</code> file, or set <code>"type": "module"</code> in package.json.',
     "import Redis from 'ioredis';\n\n"
     "// tls: {{ servername }} turns TLS on; Node checks the certificate and its name.\n"
     "const redis = new Redis({{\n"
     "  host: '{host}',\n  port: 6379,\n  username: 'app',\n"
     "  password: process.env.VALKEY_PASSWORD,\n"
     "  tls: {{ servername: '{host}' }},\n}});\n"
     "console.log(await redis.ping());\n"
     "redis.disconnect();"),
    ("Node.js, BullMQ", "Install: <code>npm install bullmq</code>. BullMQ takes the same connection "
     "options as ioredis; workers need <code>maxRetriesPerRequest: null</code>.",
     "import {{ Queue, Worker }} from 'bullmq';\n\n"
     "const connection = {{\n"
     "  host: '{host}',\n  port: 6379,\n  username: 'app',\n"
     "  password: process.env.VALKEY_PASSWORD,\n"
     "  tls: {{ servername: '{host}' }},\n"
     "  maxRetriesPerRequest: null,\n}};\n\n"
     "const queue = new Queue('emails', {{ connection }});\n"
     "await queue.add('welcome', {{ to: 'someone@example.com' }});\n\n"
     "new Worker('emails', async (job) => {{\n"
     "  console.log('sending', job.data.to);\n"
     "}}, {{ connection }});"),
    ("Python, with redis-py", "Install: <code>pip install redis</code>.",
     "import os\n\nimport redis\n\n"
     "# ssl=True verifies the certificate against the system's CA certificates;\n"
     "# ssl_check_hostname=True also checks that it is for the host.\n"
     "r = redis.Redis(\n"
     '    host="{host}",\n    port=6379,\n    username="app",\n'
     '    password=os.environ["VALKEY_PASSWORD"],\n'
     "    ssl=True,\n    ssl_check_hostname=True,\n)\n"
     "print(r.ping())"),
    ("Laravel (.env)", "Laravel's queue, cache and sessions on Valkey, with the phpredis extension. "
     "The <code>tls://</code> scheme turns TLS on; PHP checks the certificate and its name. Laravel "
     "Horizon uses the same connection. Paste the password after <code>VALKEY_PASSWORD=</code> in "
     "your .env.",
     "VALKEY_PASSWORD=\n"
     "REDIS_CLIENT=phpredis\n"
     "REDIS_URL=tls://app:${{VALKEY_PASSWORD}}@{host}:6379\n"
     "QUEUE_CONNECTION=redis\n"
     "CACHE_STORE=redis\n"
     "SESSION_DRIVER=redis"),
)


def copy_button(ident, label="Copy"):
    return f'<button type="button" data-copy="{ident}" class="secondary">{html.escape(label)}</button>'


def pre(ident, text):
    return f'<pre id="{ident}">{html.escape(text, quote=False)}</pre>'


class Page(pagelib.Handler):
    title = "Valkey"
    script = SCRIPT
    post_paths = ("/new-password", "/new-password/confirm")

    def body(self, session, error=None):
        esc = html.escape
        host = read_host()
        shown = host or "<your server name>"
        password = read_password()
        expiry = read_cert_expiry()
        policy = read_policy()
        status = read_status()
        busy = pending() or status["state"] == "working"
        out = []
        if error:
            out.append(f'<section class="error"><p>{esc(error)}</p></section>')
        if pending():
            out.append('<section class="state-working"><p>A new password is being set. This page reloads by '
                       "itself.</p></section>")
        elif status["state"] in ("working", "done", "failed") and status["message"]:
            out.append(f'<section class="state-{esc(status["state"])}"><p>{esc(status["message"])}</p>'
                       + (f"<p>Last change: {esc(status['updated'])}</p>" if status["updated"] else "")
                       + "</section>")

        fields = []
        for label, ident, value in (("Host", "host", shown), ("Port", "port", DB_PORT), ("User", "user", USER)):
            fields.append(f'<p>{label}: <code id="{ident}">{esc(value)}</code> {copy_button(ident)}</p>')
        cert = (f"The certificate is for {esc(shown)}, valid until {esc(expiry)}, and renews by itself."
                if expiry else "The certificate's expiry date is not known yet.")
        out.append("<section><h2>Connection details</h2>" + "".join(fields)
                   + f'<p class="hint">TLS only: a connection without TLS is closed. Log in as '
                   f"<code>{USER}</code> with its password: a client that does not log in can run nothing. "
                   f"{cert}</p></section>")

        if password:
            out.append('<section><h2>Password</h2><details><summary>Show the password</summary>'
                       f'<p><code id="password">{esc(password)}</code></p></details>'
                       f'{copy_button("password", "Copy the password")}'
                       '<p class="hint">Keep it like any password: it opens every key on the server.</p>'
                       "</section>")
            out.append('<section><h2>URL</h2><p class="hint">For a tool or a setting that takes one URL. It '
                       "holds the password. <code>rediss://</code> is TLS.</p>"
                       '<details><summary>Show the URL</summary>'
                       f'{pre("url", connection_url(shown, password))}</details>'
                       f'{copy_button("url", "Copy the URL")}</section>')
        else:
            out.append('<section class="error"><h2>Password</h2><p>The password cannot be read right now.</p>'
                       "</section>")

        out.append('<section><h2>Examples</h2><p class="hint">Each one reads the password from the environment '
                   "variable <code>VALKEY_PASSWORD</code>. In a shell, <code>read -rs VALKEY_PASSWORD &amp;&amp; "
                   "export VALKEY_PASSWORD</code> takes the password you paste without showing it or keeping it "
                   "in the history. <code>/etc/ssl/certs/ca-certificates.crt</code> is the system's CA "
                   "certificates on Debian and Ubuntu; elsewhere, give the path of your system's file.</p>")
        for i, (name, install, code) in enumerate(EXAMPLES):
            out.append(f'<h3>{esc(name)}</h3><p class="hint">{install}</p>'
                       f"{pre(f'example-{i}', code.format(host=shown))}{copy_button(f'example-{i}')}")
        out.append("</section>")

        out.append('<section><h2>Memory and eviction</h2>'
                   f'<p>Eviction policy: <code id="policy">{esc(policy)}</code></p>'
                   '<p class="hint">With <code>noeviction</code>, Valkey never drops a key to make room: once its '
                   "memory is full, a write is refused until keys expire or are deleted. That is what a queue "
                   "needs, so no job is lost: BullMQ and Laravel Horizon expect it. For a pure cache, over SSH, <code>rc valkey policy "
                   "allkeys-lru</code> lets Valkey drop the least recently used keys instead; "
                   "<code>rc valkey policy noeviction</code> goes back. Valkey restarts for a few seconds "
                   "and keeps its data.</p></section>")

        out.append('<section><h2>On the server</h2><p class="hint">Over SSH, <code>rc valkey</code> opens '
                   "valkey-cli on the server, logged in as <code>app</code>, and <code>rc valkey "
                   "&lt;command&gt;</code> runs one command, such as <code>rc valkey INFO memory</code>.</p>"
                   "</section>")
        if not busy:
            out.append('<section><h2>Make a new password</h2><p class="hint">The server makes it, puts it in '
                       "force and checks it.</p>"
                       f'<form method="post" action="{PREFIX}/new-password">{self.csrf_field(session)}'
                       '<button type="submit" class="secondary">Make a new password</button></form></section>')
        return "\n".join(out), busy

    def show(self, code, session, error=None):
        body, busy = self.body(session, error)
        self.page(code, body, session, refresh=busy)

    def app_get(self, path, session):
        if path != PREFIX + "/":
            return False
        self.show(200, session)
        return True

    def app_post(self, path, form, session):
        if path == PREFIX + "/new-password":
            body = (
                '<section class="error"><h2>Make a new password?</h2>'
                "<p>The new password replaces the current one at once, and the current one stops working. "
                "Apps that are connected now keep their session; every new connection needs the new "
                "password, so give it to your apps.</p>"
                f'<form method="post" action="{PREFIX}/new-password/confirm">{self.csrf_field(session)}'
                '<button type="submit">Make the new password</button></form>'
                f'<p><a href="{PREFIX}/">Cancel</a></p></section>'
            )
            self.page(200, body, session)
            return True
        if path == PREFIX + "/new-password/confirm":
            if read_status()["state"] == "working" or not queue():
                self.show(409, session, "A new password is already being set. Wait for it to finish.")
            else:
                self.redirect(PREFIX + "/")
            return True
        return False


def main():
    pagelib.run(Page, BIND, PORT, prefix=PREFIX, auth_socket=AUTH_SOCKET)


if __name__ == "__main__":
    main()
