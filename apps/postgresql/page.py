#!/usr/bin/env python3
"""The PostgreSQL server page: https://<host>/_server/ on a PostgreSQL server.

The database's password is generated on the server. This page is where the customer finds it, with
everything else a client needs, without SSH. The login, the sessions and CSRF are the shared server
page's (apps/_page-common/pagelib.py): nothing shows without a session, and a session needs the
server's root password. The page has the server's names to itself (compose.expose.yml).

After the login the page shows the host, the port, the database and the user, the password behind
a show control (a closed <details>, so it is on screen only once asked for), the connection string,
the certificate's expiry, three examples that read the password from PGPASSWORD, and a pgvector
example, each with a copy button. The host is always the server's own name, read from /status/host: PostgreSQL serves
the certificate for that name only, so a client given an extra domain the page is also served on
would fail to verify it. No example offers a TLS mode that skips the certificate check.

"Make a new password" only drops an empty request file into the inbox; a root unit on the host
makes the new password, puts it in force and proves it (apps/postgresql/newpass.sh). The request
carries nothing the visitor sent.

The page runs as the unprivileged user vps-apps-page on a read-only root filesystem with no
capabilities. It reads the password from /key/password, a copy of the password alone (not the
credentials file), mounted read-only from a directory only root and the page user can read; the
status, the server's name and the certificate's expiry from /status. Every answer carries
Cache-Control: no-store (pagelib). Standard library only. Its one script is the copy buttons,
allowed by its hash; without it everything is plain text to select.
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
PASSWORD_FILE = os.environ.get("POSTGRESQL_PAGE_PASSWORD", "/key/password")
STATUS_DIR = os.environ.get("POSTGRESQL_PAGE_STATUS_DIR", "/status")
STATUS = os.path.join(STATUS_DIR, "status.json")
HOST_FILE = os.path.join(STATUS_DIR, "host")
CERT_EXPIRY = os.path.join(STATUS_DIR, "cert-expiry")
INBOX = os.environ.get("POSTGRESQL_PAGE_INBOX", "/inbox")
BIND = os.environ.get("POSTGRESQL_PAGE_BIND", "0.0.0.0")
PORT = int(os.environ.get("POSTGRESQL_PAGE_PORT", "8080"))
AUTH_SOCKET = os.environ.get("PAGE_AUTH_SOCKET", pagelib.AUTH_SOCKET)
DB_PORT = "5432"
DATABASE = "app"
USER = "admin"
# The password the install and newpass.sh generate: 32 random bytes in hex.
PASSWORD = re.compile(r"[0-9a-f]{64}")
HOST = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+")
DAY = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}")
# A "working" status older than this is a run that was cut off (a crash, a reboot): the page shows it
# as failed, so nobody waits for ever and a new password can be asked for. A change takes seconds.
STALE_WORKING = 15 * 60
# The wall clock the status times are compared with (tests replace it).
now = time.time

# The copy buttons: the text of the element a button's data-copy names, to the clipboard; the
# button says so for two seconds. The text is read from the element even while it is hidden.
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
    """The password, or None when the file cannot be read or holds none of the generated shape."""
    raw = read_small(PASSWORD_FILE, 200)
    return raw if raw is not None and PASSWORD.fullmatch(raw) else None


def read_host():
    """The server's own name, or None when the file holds no name."""
    raw = (read_small(HOST_FILE) or "").lower()
    return raw if len(raw) <= 253 and HOST.fullmatch(raw) else None


def read_cert_expiry():
    """The installed certificate's expiry day (YYYY-MM-DD), or None."""
    raw = read_small(CERT_EXPIRY, 64)
    return raw if raw is not None and DAY.fullmatch(raw) else None


def parse_time(text):
    """Seconds since 1970 of a status time ("2026-12-02T10:00:00Z"), None when it is not one."""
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
    """The libpq connection string: the certificate verified for the host against the system's CA
    store."""
    return (f"postgresql://{USER}:{password}@{host}:{DB_PORT}/{DATABASE}"
            "?sslmode=verify-full&sslrootcert=system")


# The examples, as (name, a line that says how to get the client, as HTML, the code). Each reads
# the password from PGPASSWORD, never from the page: libpq (psql, psycopg) reads it by itself, and
# the pg example passes it on.
EXAMPLES = (
    ("psql", "On Debian and Ubuntu: <code>sudo apt install postgresql-client</code>",
     'psql "postgresql://admin@{host}:5432/app?sslmode=verify-full&sslrootcert=system"'),
    ("Python, with psycopg", 'Install: <code>pip install "psycopg[binary]"</code>',
     "import psycopg\n\n"
     'URL = "postgresql://admin@{host}:5432/app?sslmode=verify-full&sslrootcert=system"\n'
     "with psycopg.connect(URL) as conn:\n"
     '    print(conn.execute("SELECT version()").fetchone()[0])'),
    ("Node.js, with pg", "Install: <code>npm install pg</code>. It is an ES module: save it as a "
     '<code>.mjs</code> file, or set <code>"type": "module"</code> in package.json.',
     "import pg from 'pg';\n\n"
     "const client = new pg.Client({{\n"
     "  host: '{host}',\n  port: 5432,\n  database: 'app',\n  user: 'admin',\n"
     "  password: process.env.PGPASSWORD,\n  ssl: {{ rejectUnauthorized: true }},\n}});\n"
     "await client.connect();\n"
     "console.log((await client.query('SELECT version()')).rows[0].version);\n"
     "await client.end();"),
)

# pgvector, already enabled in app: a table with a vector column, two rows, the nearest first.
PGVECTOR = (
    "CREATE TABLE items (id bigserial PRIMARY KEY, embedding vector(3));\n"
    "INSERT INTO items (embedding) VALUES ('[1,2,3]'), ('[4,5,6]');\n"
    "SELECT id FROM items ORDER BY embedding <-> '[1,2,3]' LIMIT 5;"
)


def copy_button(ident, label="Copy"):
    return f'<button type="button" data-copy="{ident}" class="secondary">{html.escape(label)}</button>'


def pre(ident, text):
    # Element text: < > & escaped, quotes kept, so the block copies as it is.
    return f'<pre id="{ident}">{html.escape(text, quote=False)}</pre>'


class Page(pagelib.Handler):
    title = "PostgreSQL"
    script = SCRIPT
    post_paths = ("/new-password", "/new-password/confirm")

    def body(self, session, error=None):
        esc = html.escape
        host = read_host()
        shown = host or "<your server name>"
        password = read_password()
        expiry = read_cert_expiry()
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
        for label, ident, value in (("Host", "host", shown), ("Port", "port", DB_PORT),
                                    ("Database", "database", DATABASE), ("User", "user", USER)):
            fields.append(f'<p>{label}: <code id="{ident}">{esc(value)}</code> {copy_button(ident)}</p>')
        cert = (f"The certificate is for {esc(shown)}, valid until {esc(expiry)}, and renews by itself."
                if expiry else "The certificate's expiry date is not known yet.")
        out.append("<section><h2>Connection details</h2>" + "".join(fields)
                   + f'<p class="hint">TLS only: a connection without TLS is refused. {cert}</p></section>')

        if password:
            out.append('<section><h2>Password</h2><details><summary>Show the password</summary>'
                       f'<p><code id="password">{esc(password)}</code></p></details>'
                       f'{copy_button("password", "Copy the password")}'
                       '<p class="hint">Keep it like any password: it opens every database admin owns.</p>'
                       "</section>")
            out.append('<section><h2>Connection string</h2><p class="hint">For a tool or a setting that takes '
                       "one URL. It holds the password.</p>"
                       '<details><summary>Show the connection string</summary>'
                       f'{pre("database-url", connection_url(shown, password))}</details>'
                       f'{copy_button("database-url", "Copy the connection string")}'
                       '<p class="hint"><code>sslrootcert=system</code> needs libpq 16 or newer. With an older '
                       "client, or one built without the system's certificates, point <code>sslrootcert</code> "
                       "at the system's CA bundle file instead, such as "
                       "<code>/etc/ssl/certs/ca-certificates.crt</code> on Debian and Ubuntu.</p></section>")
        else:
            out.append('<section class="error"><h2>Password</h2><p>The password cannot be read right now.</p>'
                       "</section>")

        out.append('<section><h2>Examples</h2><p class="hint">Each one reads the password from the environment '
                   "variable <code>PGPASSWORD</code>. In a shell, <code>read -rs PGPASSWORD &amp;&amp; export "
                   "PGPASSWORD</code> takes the password you paste without showing it or keeping it in the "
                   "history.</p>")
        for i, (name, install, code) in enumerate(EXAMPLES):
            out.append(f'<h3>{esc(name)}</h3><p class="hint">{install}</p>'
                       f"{pre(f'example-{i}', code.format(host=shown))}{copy_button(f'example-{i}')}")
        out.append("</section>")

        out.append('<section><h2>pgvector is ready</h2><p class="hint">The <code>vector</code> extension is '
                   "already enabled in the database <code>app</code>. Try it in psql:</p>"
                   f'{pre("pgvector", PGVECTOR)}{copy_button("pgvector")}'
                   '<p class="hint">In another database admin creates, enable it over SSH with '
                   "<code>rc psql -d &lt;database&gt; -c 'CREATE EXTENSION vector;'</code>: the extension is "
                   "not trusted in this image, so admin cannot enable it itself.</p></section>")

        out.append('<section><h2>On the server</h2><p class="hint">Over SSH, <code>rc psql</code> opens psql '
                   "as the superuser <code>postgres</code>, for what admin cannot do, such as an extension "
                   "that is not trusted.</p></section>")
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
