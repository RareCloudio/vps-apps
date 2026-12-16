#!/usr/bin/env python3
"""The MariaDB server page: https://<host>/_server/ on a MariaDB server.

The database's password is generated on the server. This page is where the customer finds it, with
everything else a client needs, without SSH. The login, the sessions and CSRF are the shared server
page's (apps/_page-common/pagelib.py): nothing shows without a session, and a session needs the
server's root password. The page has the server's names to itself (compose.expose.yml).

After the login the page shows the host, the port, the database and the user, the password behind
a show control (a closed <details>, so it is on screen only once asked for), the connection string,
the certificate's expiry, and examples for the mariadb and mysql clients, Python and Node.js that read
the password from MYSQL_PWD, each with a copy button. The host is always the server's own name, read
from /status/host: MariaDB serves the certificate for that name only, so a client given an extra
domain the page is also served on would fail to verify it. Every example verifies the certificate
and the name; none offers a TLS mode that skips either check.

"Make a new password" only drops an empty request file into the inbox; a root unit on the host
makes the new password, puts it in force and proves it (apps/mariadb/newpass.sh). The request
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
PASSWORD_FILE = os.environ.get("MARIADB_PAGE_PASSWORD", "/key/password")
STATUS_DIR = os.environ.get("MARIADB_PAGE_STATUS_DIR", "/status")
STATUS = os.path.join(STATUS_DIR, "status.json")
HOST_FILE = os.path.join(STATUS_DIR, "host")
CERT_EXPIRY = os.path.join(STATUS_DIR, "cert-expiry")
INBOX = os.environ.get("MARIADB_PAGE_INBOX", "/inbox")
BIND = os.environ.get("MARIADB_PAGE_BIND", "0.0.0.0")
PORT = int(os.environ.get("MARIADB_PAGE_PORT", "8080"))
AUTH_SOCKET = os.environ.get("PAGE_AUTH_SOCKET", pagelib.AUTH_SOCKET)
DB_PORT = "3306"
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
    """A connection URL for tools that take one, with the TLS mode that verifies the certificate and
    the name, as the MySQL and MariaDB connectors spell it."""
    return f"mysql://{USER}:{password}@{host}:{DB_PORT}/{DATABASE}?ssl-mode=VERIFY_IDENTITY"


# The examples, as (name, a line that says how to get the client, as HTML, the code). Each reads
# the password from MYSQL_PWD, never from the page: the mariadb and mysql clients read it by
# themselves, and the Python and Node.js examples pass it on. Each verifies the certificate against
# the system's CA certificates and checks that it is for the host (checked against MariaDB 12.3.4
# with mariadb 12.3, mysql 8.4 and 9.5, PyMySQL 1.2.4 and mysql2 3.27.0: mysql2 checks the name
# only with verifyIdentity, and PyMySQL verifies nothing unless it is given a CA or a context).
EXAMPLES = (
    ("mariadb", "On Debian and Ubuntu: <code>sudo apt install mariadb-client</code>",
     "mariadb --host={host} --port=3306 --user=admin \\\n"
     "  --ssl-verify-server-cert --ssl-ca=/etc/ssl/certs/ca-certificates.crt app"),
    ("mysql", "The MySQL client, 8.0 or newer. On Debian, <code>mysql</code> is MariaDB's client: use the "
              "mariadb example there. A MySQL 9 client may need its <code>mysql_native_password</code> plugin, "
              "which admin logs in with.",
     "mysql --host={host} --port=3306 --user=admin \\\n"
     "  --ssl-mode=VERIFY_IDENTITY --ssl-ca=/etc/ssl/certs/ca-certificates.crt app"),
    ("Python, with PyMySQL", "Install: <code>pip install PyMySQL</code>",
     "import os\nimport ssl\n\nimport pymysql\n\n"
     "# ssl.create_default_context() verifies the certificate against the system's CA\n"
     "# certificates and checks that it is for the host.\n"
     "conn = pymysql.connect(\n"
     '    host="{host}",\n    port=3306,\n    user="admin",\n'
     '    password=os.environ["MYSQL_PWD"],\n    database="app",\n'
     "    ssl=ssl.create_default_context(),\n)\n"
     "with conn.cursor() as cur:\n"
     '    cur.execute("SELECT VERSION()")\n'
     "    print(cur.fetchone()[0])\n"
     "conn.close()"),
    ("Node.js, with mysql2", "Install: <code>npm install mysql2</code>. It is an ES module: save it as a "
     '<code>.mjs</code> file, or set <code>"type": "module"</code> in package.json.',
     "import mysql from 'mysql2/promise';\n\n"
     "const conn = await mysql.createConnection({{\n"
     "  host: '{host}',\n  port: 3306,\n  database: 'app',\n  user: 'admin',\n"
     "  password: process.env.MYSQL_PWD,\n"
     "  // verifyIdentity: mysql2 checks the certificate's name only with it.\n"
     "  ssl: {{ rejectUnauthorized: true, verifyIdentity: true }},\n}});\n"
     "const [rows] = await conn.query('SELECT VERSION() AS version');\n"
     "console.log(rows[0].version);\n"
     "await conn.end();"),
)


def copy_button(ident, label="Copy"):
    return f'<button type="button" data-copy="{ident}" class="secondary">{html.escape(label)}</button>'


def pre(ident, text):
    # Element text: < > & escaped, quotes kept, so the block copies as it is.
    return f'<pre id="{ident}">{html.escape(text, quote=False)}</pre>'


class Page(pagelib.Handler):
    title = "MariaDB"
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
                       '<p class="hint">Keep it like any password: it opens every database on the server but '
                       "MariaDB's own.</p>"
                       "</section>")
            out.append('<section><h2>Connection string</h2><p class="hint">For a tool or a setting that takes '
                       "one URL. It holds the password.</p>"
                       '<details><summary>Show the connection string</summary>'
                       f'{pre("database-url", connection_url(shown, password))}</details>'
                       f'{copy_button("database-url", "Copy the connection string")}'
                       '<p class="hint">Not every tool reads <code>ssl-mode=VERIFY_IDENTITY</code> from the '
                       "URL: mysql2, PyMySQL and SQLAlchemy ignore it. With those, set TLS in code, as the "
                       "examples below do; for SQLAlchemy with PyMySQL, "
                       '<code>connect_args={"ssl": ssl.create_default_context()}</code>. Whatever the tool, '
                       "make sure it verifies the certificate and the name.</p></section>")
        else:
            out.append('<section class="error"><h2>Password</h2><p>The password cannot be read right now.</p>'
                       "</section>")

        out.append('<section><h2>Examples</h2><p class="hint">Each one reads the password from the environment '
                   "variable <code>MYSQL_PWD</code>. In a shell, <code>read -rs MYSQL_PWD &amp;&amp; export "
                   "MYSQL_PWD</code> takes the password you paste without showing it or keeping it in the "
                   "history. <code>/etc/ssl/certs/ca-certificates.crt</code> is the system's CA certificates on "
                   "Debian and Ubuntu; elsewhere, give the path of your system's file.</p>")
        for i, (name, install, code) in enumerate(EXAMPLES):
            out.append(f'<h3>{esc(name)}</h3><p class="hint">{install}</p>'
                       f"{pre(f'example-{i}', code.format(host=shown))}{copy_button(f'example-{i}')}")
        out.append("</section>")

        out.append('<section><h2>On the server</h2><p class="hint">Over SSH, <code>rc mariadb</code> opens the '
                   "MariaDB client as <code>root</code>, which logs in only there, for what admin cannot do: making "
                   "another account, or giving an account rights on another database than <code>app</code>. "
                   "admin can give an account rights on <code>app</code>. With <code>CREATE USER</code>, give "
                   "a new account the host <code>'%'</code> or a client's IP address, not "
                   "<code>localhost</code> or a host name: MariaDB matches a network connection by its IP "
                   "address alone.</p>"
                   '</section>')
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
