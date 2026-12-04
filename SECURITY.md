# Security policy

Thank you for looking at vps-apps with an attacker's eyes. A report that keeps one server safe
keeps all of them safe, because every server runs the same code.

## Report a vulnerability privately

Use GitHub's private vulnerability reporting: open the **Security** tab of this repository and
choose **Report a vulnerability**, or go straight to
[the form](https://github.com/RareCloudio/vps-apps/security/advisories/new). Only you and the
maintainers see the report and the conversation that follows.

Please never open a public issue, pull request or discussion about a vulnerability, and keep the
details to yourself until a fix is out.

A useful report says:

- the commit you tested (`readlink /opt/vps-apps/current` on the server shows it, for an install at first boot and an install by hand alike);
- the app, and the mode for n8n;
- the steps that reproduce it, and what an attacker gets;
- a proof of concept, if you have one.

Test only on servers you own or are allowed to test, and leave other people's data alone.

## What is in scope

The code in this repository:

- the installer (`install.sh`, `lib/`) and the base layer it sets up (`base/`): the firewall, SSH,
  the HTTPS proxy, Docker, swap, the kernel settings and the login message;
- the `rc` command (`bin/rc`, `bin/rc.d/`);
- each app's setup (`apps/`): how it creates the admin account, keeps sign-up closed, stores its
  secrets and is put on the internet, its compose files, and the server page (`apps/_page-common/`:
  its login, the root password check and its limit on wrong passwords, and the pages of the runner
  apps, Qdrant and PostgreSQL);
- the first-boot recipe (`recipe/`, `bin/render-recipe`) and the bootstrap it installs;
- this repository's CI (`.github/workflows/`), since its code runs as root on servers.

For example: a way to reach an app before its admin account exists, a port that should be closed
and is not, a password or token on a command line, in a log or in a file others can read, a way to
open sign-up, a way around the server page's login, its limit on wrong passwords or the runner
page's token checks, or a way for the page to read more than it should (a password hash, root's
files).

## What is not

The apps and tools we install are their own projects: n8n, Nextcloud, Forgejo, WordPress, Uptime
Kuma, Grafana, Loki, Prometheus, Open WebUI, Qdrant, PostgreSQL and pgvector, the GitHub Actions
runner, GitLab Runner, Docker, Caddy, Ubuntu and the rest. Please report their vulnerabilities to them.

If an upstream problem can only be reached because of how we set the app up, for example a setting
we turn on or a port we open, that part is ours. Tell us.

This policy covers this repository only. RareCloud's hosted services (the website, the client area
and the API) are not in its scope.

## What happens next

- We confirm in the advisory that we got your report.
- We work out the impact with you, and keep you posted in the advisory as we go.
- The fix lands on `main`, with a test that fails without it. Fixes go to the newest code only. A
  server keeps the code it was installed with, so the advisory says how to move a server to the
  fixed code ("Move a server to newer code" in the [README](README.md)).
- Once the fix is out, we publish the advisory. With your OK, we credit you there and add you to the
  Contributors section of the README.

We read every report and reply in the advisory. We cannot promise a fixed response time, so if
something is urgent, say why in the report.
