#!/usr/bin/env python3
"""The Qdrant server page: https://<host>/_server/ on a Qdrant server.

Qdrant has no user accounts, only its API key, which is generated on the server. This page is where
the customer finds it without SSH. The login, the sessions and CSRF are the shared server page's
(apps/_page-common/pagelib.py): nothing shows without a session, and a session needs the server's
root password. Every route is under /_server, a path Qdrant has no route under (its routes are /,
/collections, /aliases, /cluster, /snapshots, /telemetry, /metrics, /healthz, /livez, /readyz,
/issues, /dashboard and the like: src/actix/mod.rs and docs/redoc/master/openapi.json, v1.20.2), so
the proxy sends /_server* here and everything else to Qdrant (compose.expose.yml).

After the login the page shows the REST address, the API key with a copy button, three short
examples (the key in them is an environment variable, never the key itself), a link to Qdrant's own
dashboard, and "Make a new API key". That last one only drops an empty request file into the inbox;
a root unit on the host makes the new key, puts it in force and proves it (apps/qdrant/newkey.sh).
The request carries nothing the visitor sent.

The page runs as the unprivileged user vps-apps-page on a read-only root filesystem with no
capabilities. It reads the key from /key/api-key, a copy of the key alone (not the credentials
file), mounted read-only from a directory only root and the page user can read. Standard library
only. Its one script is the copy button, allowed by its hash; without it the key is plain text to
select.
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
KEY_FILE = os.environ.get("QDRANT_PAGE_KEY", "/key/api-key")
STATUS = os.environ.get("QDRANT_PAGE_STATUS", "/status/status.json")
INBOX = os.environ.get("QDRANT_PAGE_INBOX", "/inbox")
BIND = os.environ.get("QDRANT_PAGE_BIND", "0.0.0.0")
PORT = int(os.environ.get("QDRANT_PAGE_PORT", "8080"))
AUTH_SOCKET = os.environ.get("PAGE_AUTH_SOCKET", pagelib.AUTH_SOCKET)
# The key the install and newkey.sh generate: 32 random bytes in hex.
KEY = re.compile(r"[0-9a-f]{64}")
HOST = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+")
# A "working" status older than this is a run that was cut off (a crash, a reboot): the page shows it
# as failed, so nobody waits for ever and a new key can be asked for. A new key takes a minute or two.
STALE_WORKING = 15 * 60
# The wall clock the status times are compared with (tests replace it).
now = time.time

# The copy button: the text of the element its data-copy names, to the clipboard.
SCRIPT = (
    "document.querySelectorAll('button[data-copy]').forEach(function(b){b.addEventListener('click',function(){"
    "var t=document.getElementById(b.getAttribute('data-copy')).textContent;"
    "navigator.clipboard.writeText(t).then(function(){b.textContent='Copied';});});});"
)


def read_key():
    """The API key, or None when the file cannot be read or holds no key of the generated shape."""
    try:
        with open(KEY_FILE, "rb") as f:
            raw = f.read(200).decode("ascii").strip()
    except (OSError, UnicodeDecodeError):
        return None
    return raw if KEY.fullmatch(raw) else None


def parse_time(text):
    """Seconds since 1970 of a status time ("2026-11-28T10:00:00Z"), None when it is not one."""
    try:
        return calendar.timegm(time.strptime(text, "%Y-%m-%dT%H:%M:%SZ"))
    except (TypeError, ValueError):
        return None


def read_status():
    """What newkey.sh last wrote: state (none, working, done or failed) and a message. A "working"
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
            status["message"] = "Making the new key was cut off before it finished. Make a new API key again."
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


EXAMPLES = (
    ("curl", 'curl -H "api-key: $QDRANT_API_KEY" https://{host}/collections'),
    ("Python, with qdrant-client", 'import os\nfrom qdrant_client import QdrantClient\n\n'
     'client = QdrantClient(url="https://{host}:443", api_key=os.environ["QDRANT_API_KEY"])\n'
     "print(client.get_collections())"),
    ("JavaScript, with @qdrant/js-client-rest", "import {{QdrantClient}} from '@qdrant/js-client-rest';\n\n"
     "const client = new QdrantClient({{url: 'https://{host}', port: 443, apiKey: process.env.QDRANT_API_KEY}});\n"
     "console.log(await client.getCollections());"),
)


class Page(pagelib.Handler):
    title = "Qdrant"
    script = SCRIPT
    post_paths = ("/new-key", "/new-key/confirm")

    def host(self):
        """The name this page was asked for (one of the server's names: the proxy serves no other),
        when it has the shape of one; else None."""
        h = (self.headers.get("Host") or "").lower()
        return h if len(h) <= 253 and HOST.fullmatch(h) else None

    def body(self, session, error=None):
        esc = html.escape
        host = self.host()
        shown = esc(host) if host else "&lt;your host&gt;"
        key = read_key()
        status = read_status()
        busy = pending() or status["state"] == "working"
        out = []
        if error:
            out.append(f'<section class="error"><p>{esc(error)}</p></section>')
        if pending():
            out.append('<section class="state-working"><p>A new API key is being made. This page reloads by '
                       "itself.</p></section>")
        elif status["state"] in ("working", "done", "failed") and status["message"]:
            out.append(f'<section class="state-{esc(status["state"])}"><p>{esc(status["message"])}</p>'
                       + (f"<p>Last change: {esc(status['updated'])}</p>" if status["updated"] else "")
                       + "</section>")
        out.append(f"<section><h2>REST address</h2><p><code>https://{shown}:443</code></p>"
                   "<p class=\"hint\">Give clients the port with the address: they use 6333 when none is given. "
                   "gRPC is not served.</p></section>")
        if key:
            out.append('<section><h2>API key</h2><p><code id="api-key">' + esc(key) + "</code></p>"
                       '<button type="button" data-copy="api-key" class="secondary">Copy</button>'
                       '<p class="hint">Send it in the <code>api-key</code> header. Keep it like a password: '
                       "it opens every collection.</p></section>")
        else:
            out.append('<section class="error"><h2>API key</h2><p>The API key cannot be read right now.</p>'
                       "</section>")
        out.append("<section><h2>Examples</h2><p class=\"hint\">Each one reads the key from the environment "
                   "variable <code>QDRANT_API_KEY</code>.</p>")
        for name, code in EXAMPLES:
            # Element text: < > & escaped, quotes kept, so the example copies as it is.
            out.append(f"<h3>{esc(name)}</h3><pre>{esc(code.format(host=host or '<your host>'), quote=False)}</pre>")
        out.append("</section>")
        out.append('<section><h2>Dashboard</h2><p><a href="/dashboard">Open the Qdrant dashboard</a>. '
                   "It asks for the API key.</p></section>")
        if not busy:
            out.append(f'<section><h2>Make a new API key</h2><form method="post" action="{PREFIX}/new-key">'
                       f'{self.csrf_field(session)}<button type="submit" class="secondary">Make a new API key</button>'
                       "</form></section>")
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
        if path == PREFIX + "/new-key":
            body = (
                '<section class="error"><h2>Make a new API key?</h2>'
                "<p>The new key replaces the current one at once. Every app that uses the current key, and every "
                "access token (JWT) made with it, will stop working until you give it the new key. Qdrant "
                "restarts, which takes a moment.</p>"
                f'<form method="post" action="{PREFIX}/new-key/confirm">{self.csrf_field(session)}'
                '<button type="submit">Make the new key</button></form>'
                f'<p><a href="{PREFIX}/">Cancel</a></p></section>'
            )
            self.page(200, body, session)
            return True
        if path == PREFIX + "/new-key/confirm":
            if read_status()["state"] == "working" or not queue():
                self.show(409, session, "A new key is already being made. Wait for it to finish.")
            else:
                self.redirect(PREFIX + "/")
            return True
        return False


def main():
    pagelib.run(Page, BIND, PORT, prefix=PREFIX, auth_socket=AUTH_SOCKET)


if __name__ == "__main__":
    main()
