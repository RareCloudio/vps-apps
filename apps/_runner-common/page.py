#!/usr/bin/env python3
"""The registration page of the CI runner apps (ghrunner, glrunner).

It is what https://<host>/ serves on a runner server. The login, the sessions and CSRF are the
shared server page's (apps/_page-common/pagelib.py): nothing here shows without a session, and a
session needs the server's root password, which the host's password check service verifies. The
page runs as an unprivileged user on a read-only root filesystem, with no Docker socket, and does
three things only:
  - it shows the registration status that the root unit on the host writes (/status/status.json,
    mounted read-only);
  - it shows one form for the GitHub or GitLab address and the token, and validates both;
  - it writes a valid request as one 0600 JSON file, /inbox/request, which a systemd path unit on
    the host picks up (apps/_runner-common/runner.sh, runner_handle_request). The host validates the
    request again: nothing here is trusted there.
Standard library only, so the image needs nothing installed. No JavaScript.

The validation rules here and in runner.sh (runner_valid_url, runner_valid_token) are the same
rules; tests/app_ghrunner.bats and tests/app_glrunner.bats check that both agree.
"""

import html
import json
import os
import re
import sys
import tempfile

# The shared page library, mounted beside this file's directory (apps/_page-common), as in the repo.
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "_page-common"))
import pagelib  # noqa: E402

KIND = os.environ.get("RUNNER_KIND", "")
INBOX = os.environ.get("RUNNER_PAGE_INBOX", "/inbox")
STATUS = os.environ.get("RUNNER_PAGE_STATUS", "/status/status.json")
BIND = os.environ.get("RUNNER_PAGE_BIND", "0.0.0.0")
PORT = int(os.environ.get("RUNNER_PAGE_PORT", "8080"))
AUTH_SOCKET = os.environ.get("PAGE_AUTH_SOCKET", pagelib.AUTH_SOCKET)
# The largest status file this page reads.
MAX_STATUS = 4096

GH_URL = re.compile(r"https://github\.com/[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?(?:/[A-Za-z0-9._-]{1,100})?")
GH_TOKEN = re.compile(r"[A-Za-z0-9_-]{20,255}")
# Personal access and OAuth tokens. config.sh takes only a registration token through --token.
GH_NOT_REGISTRATION = ("ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_")
GL_URL = re.compile(r"https://([^/:]+)(?::([0-9]{1,5}))?((?:/[A-Za-z0-9._~-]+)*)")
GL_HOST = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+")
# A runner authentication token, GitLab 16 and later (https://docs.gitlab.com/security/tokens/).
GL_TOKEN = re.compile(r"glrt-[A-Za-z0-9_.-]{20,250}")


def valid_url(kind, url):
    """The address rule of runner.sh (runner_valid_url), on an already normalized address."""
    if kind == "github":
        if len(url) > 200 or not GH_URL.fullmatch(url):
            return False
        parts = url[len("https://github.com/"):].split("/")
        return len(parts) == 1 or (parts[1] not in (".", "..") and not parts[1].endswith(".git"))
    if kind == "gitlab":
        m = GL_URL.fullmatch(url) if len(url) <= 255 else None
        if not m:
            return False
        host, port, path = m.group(1), m.group(2), m.group(3)
        if len(host) > 253 or not GL_HOST.fullmatch(host):
            return False
        if port is not None and not 1 <= int(port) <= 65535:
            return False
        return all(seg not in (".", "..") for seg in path.split("/")[1:])
    return False


def valid_token(kind, token):
    """The token rule of runner.sh (runner_valid_token)."""
    if kind == "github":
        return bool(GH_TOKEN.fullmatch(token)) and not token.startswith(GH_NOT_REGISTRATION)
    if kind == "gitlab":
        return bool(GL_TOKEN.fullmatch(token))
    return False


def normalize_url(url):
    """Surrounding spaces and one trailing slash go, and the scheme and host are lowercased."""
    url = url.strip()
    if url.endswith("/"):
        url = url[:-1]
    m = re.match(r"(?i)https://([^/]*)", url)
    if m:
        url = "https://" + m.group(1).lower() + url[m.end():]
    return url


def check(kind, url, token):
    """(url, token, None) for a request worth sending, else (url, "", message)."""
    url = normalize_url(url)
    token = token.strip()
    if not valid_url(kind, url):
        return url, "", TEXTS[kind]["bad_url"]
    if kind == "github" and token.startswith(GH_NOT_REGISTRATION):
        return url, "", TEXTS[kind]["pat"]
    if kind == "gitlab" and token.startswith("GR1348941"):
        return url, "", TEXTS[kind]["legacy"]
    if kind == "gitlab" and token.startswith("glpat-"):
        return url, "", TEXTS[kind]["pat"]
    if not valid_token(kind, token):
        return url, "", TEXTS[kind]["bad_token"]
    return url, token, None


TEXTS = {
    "github": {
        "title": "GitHub Actions runner",
        "url_label": "Repository or organization address",
        "url_hint": "https://github.com/your-name/your-repo",
        "token_label": "Registration token",
        "bad_url": "Enter the address of your repository or organization, like https://github.com/your-name/your-repo.",
        "bad_token": "This is not a runner registration token. Copy the value after --token in GitHub's Configure step.",
        "pat": "This is a personal access token. Paste the runner registration token instead: the value after --token in GitHub's Configure step.",
        "help": (
            "<ol>"
            "<li>In GitHub, open your repository, then <b>Settings</b> &gt; <b>Actions</b> &gt; <b>Runners</b> &gt; "
            "<b>New self-hosted runner</b>. For an organization: the organization's <b>Settings</b> &gt; <b>Actions</b> "
            "&gt; <b>Runners</b> &gt; <b>New runner</b> &gt; <b>New self-hosted runner</b>.</li>"
            "<li>Choose <b>Linux</b>. In the <b>Configure</b> step, copy the value after <code>--token</code>. "
            "It is valid for one hour.</li>"
            "<li>Paste the repository (or organization) address and the token here, and select <b>Register</b>.</li>"
            "<li>In your workflows, use <code>runs-on: self-hosted</code>.</li>"
            "</ol>"
            "<p>Registering again replaces this server's runner. If you move it to another repository, remove the old "
            "entry under that repository's <b>Settings</b> &gt; <b>Actions</b> &gt; <b>Runners</b>; GitHub also removes "
            "it by itself after 14 days offline.</p>"
        ),
        "warning": (
            "Jobs run on this server as the user ghrunner and can use Docker, which gives them full control of the "
            "server. The runner keeps running between jobs, so files or programs one job leaves behind are there for the "
            "next. Register it only with repositories whose workflows you trust. GitHub advises against self-hosted "
            "runners on public repositories: a pull request from a fork could run code here."
        ),
    },
    "gitlab": {
        "title": "GitLab Runner",
        "url_label": "GitLab address",
        "url_hint": "https://gitlab.com",
        "token_label": "Runner authentication token",
        "bad_url": "Enter the address of your GitLab, like https://gitlab.com.",
        "bad_token": "This is not a runner authentication token. It starts with glrt-.",
        "pat": "This is a personal access token. Paste the runner authentication token instead, which starts with glrt-.",
        "legacy": "This is a registration token, which GitLab no longer uses by default. Create a runner in GitLab and paste its token, which starts with glrt-.",
        "help": (
            "<ol>"
            "<li>In GitLab, open your project, then <b>Settings</b> &gt; <b>CI/CD</b> &gt; <b>Runners</b> &gt; "
            "<b>Create project runner</b>. For a group: <b>Build</b> &gt; <b>Runners</b> &gt; <b>Create group runner</b>.</li>"
            "<li>Enter the job tags, or select <b>Run untagged jobs</b>, then <b>Create runner</b>.</li>"
            "<li>Copy the runner authentication token, which starts with <code>glrt-</code>. GitLab shows it only "
            "while you register the runner.</li>"
            "<li>Paste your GitLab address (<code>https://gitlab.com</code> for GitLab.com) and the token here, and "
            "select <b>Register</b>.</li>"
            "</ol>"
            "<p>Registering again replaces this server's runner. A runner you no longer use stays listed in GitLab "
            "until you delete it there.</p>"
        ),
        "warning": (
            "Each job runs in its own container, and jobs can use Docker on this server, which gives them full control "
            "of the server. Register this runner only with projects whose pipelines you trust."
        ),
    },
}


def read_status():
    """The status the root unit wrote, each field a string; a placeholder when it cannot be read."""
    try:
        with open(STATUS, "rb") as f:
            raw = f.read(MAX_STATUS + 1)
        if len(raw) > MAX_STATUS:
            raise ValueError("too large")
        status = json.loads(raw.decode("utf-8"))
        if not isinstance(status, dict):
            raise ValueError("not an object")
    except (OSError, ValueError):
        return {"state": "unknown", "message": "The status cannot be read right now.", "url": "", "updated": ""}
    return {k: status[k] if isinstance(status.get(k), str) else "" for k in ("state", "message", "url", "updated")}


def pending():
    return os.path.lexists(os.path.join(INBOX, "request"))


def queue(url, token):
    """Writes the request for the root unit: a 0600 file (mkstemp), renamed into place in one step so
    the unit never sees half of it. False when a request is already waiting (one at a time)."""
    target = os.path.join(INBOX, "request")
    if os.path.lexists(target):
        return False
    fd, tmp = tempfile.mkstemp(prefix=".request-", dir=INBOX)
    try:
        with os.fdopen(fd, "w", encoding="ascii") as f:
            json.dump({"url": url, "token": token}, f)
        os.rename(tmp, target)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return True


def render(kind, session, error=None, url_value=""):
    """The page's body for a logged-in visitor, and whether it reloads itself."""
    t = TEXTS[kind]
    status = read_status()
    state = "queued" if pending() else status["state"]
    if state == "queued":
        message = "Your request is waiting to be processed. This page reloads by itself."
    elif state == "failed":
        message = "Registration failed: " + status["message"]
    else:
        message = status["message"] or "Not registered yet."
    esc = html.escape
    lines = [f'<section class="state-{esc(state)}"><h2>Status</h2><p>{esc(message)}</p>']
    if status["url"]:
        lines.append(f"<p>Registered with <code>{esc(status['url'])}</code>.</p>")
    if status["updated"]:
        lines.append(f"<p>Last change: {esc(status['updated'])}</p>")
    lines.append("</section>")
    if error:
        lines.append(f'<section class="error"><p>{esc(error)}</p></section>')
    lines += [
        '<section><h2>Register</h2><form method="post" action="/">',
        pagelib.Handler.csrf_field(session),
        f'<label for="url">{esc(t["url_label"])}</label>',
        f'<input id="url" name="url" type="url" required maxlength="255" placeholder="{esc(t["url_hint"])}" value="{esc(url_value)}">',
        f'<label for="token">{esc(t["token_label"])}</label>',
        '<input id="token" name="token" type="password" required maxlength="255" autocomplete="off">',
        '<button type="submit">Register</button></form></section>',
        f"<section><h2>Where to find the token</h2>{t['help']}</section>",
        f"<section><h2>Before you register</h2><p>{esc(t['warning'])}</p></section>",
    ]
    return "\n".join(lines), state in ("queued", "working")


class Page(pagelib.Handler):
    """The registration page at /, behind the shared login."""

    post_paths = ("/",)

    def show(self, code, session, error=None, url_value=""):
        body, refresh = render(KIND, session, error, url_value)
        self.page(code, body, session, refresh)

    def app_get(self, path, session):
        if path != "/":
            return False
        self.show(200, session)
        return True

    def app_post(self, path, form, session):
        if path != "/":
            return False
        url, token, error = check(KIND, form.get("url", ""), form.get("token", ""))
        if error:
            self.show(400, session, error, url)
        elif not queue(url, token):
            self.show(409, session, "A registration is already in progress. Wait for it to finish.", url)
        else:
            self.redirect("/")
        return True


def main():
    if KIND not in TEXTS:
        sys.exit("RUNNER_KIND must be github or gitlab")
    Page.title = TEXTS[KIND]["title"]
    pagelib.run(Page, BIND, PORT, auth_socket=AUTH_SOCKET)


if __name__ == "__main__":
    main()
